import AppKit
import FilmSimCore
import Metal
import QuartzCore
import SwiftUI
import simd

enum Microscope3DStage: Int, CaseIterable, Identifiable, Sendable {
    case latent = 0
    case crystalsAndDye = 1
    case developed = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .latent: return "Latent AgX"
        case .crystalsAndDye: return "Crystals + Dye"
        case .developed: return "Developed"
        }
    }
}

enum Microscope3DCameraPreset: String, CaseIterable, Identifiable {
    case isometric = "Isometric"
    case crossSection = "Cross-Section"
    case topDown = "Top-Down"

    var id: String { rawValue }
}

private typealias CrystalMeshVertex = Microscope3DCrystalVertex
private typealias SlabVertex = Microscope3DSlabVertex
private typealias LineVertex = Microscope3DLineVertex
private typealias Scene3DUniforms = Microscope3DSceneUniforms
private typealias LayerStackLayout = Microscope3DLayerLayout

// MARK: - 3D Metal Cutaway NSView

final class Microscope3DNSView: NSView {
    private var metalContext: MetalContext?
    private var crystalPSO: MTLRenderPipelineState?
    private var cloudPSO: MTLRenderPipelineState?
    private var slabPSO: MTLRenderPipelineState?
    private var linePSO: MTLRenderPipelineState?
    private var rayPSO: MTLRenderPipelineState?
    private var depthWriteState: MTLDepthStencilState?
    private var depthReadOnlyState: MTLDepthStencilState?

    private struct SlabCacheKey: Equatable {
        let fovUm: Float
        let explode: Float
        let isBW: Bool
        let hasRemjet: Bool
        let halationR: Float
    }

    private var crystalMeshBuffer: MTLBuffer?
    private var crystalMeshVertexCount: Int = 0
    private var slabCacheKey: SlabCacheKey?
    private var opaqueBackSlabBuffer: MTLBuffer?
    private var opaqueBackSlabVertexCount: Int = 0
    private var translucentSlabBuffer: MTLBuffer?
    private var translucentSlabVertexCount: Int = 0
    private var slabEdgesBuffer: MTLBuffer?
    private var slabEdgesVertexCount: Int = 0
    private var msaaColorTex: MTLTexture?
    private var depthTex: MTLTexture?

    /// Inputs that fully determine the halation ray ribbons and the projected layer labels. While only the
    /// animation clock advances (the camera is static), both are reused instead of rebuilt every frame.
    private struct FrameGeometryKey: Equatable {
        let data: ObjectIdentifier
        let explode: Float
        let viewProj: simd_float4x4
        let eye: SIMD3<Float>
        let boundsSize: CGSize
        let showLabels: Bool
    }
    private var rayCacheKey: FrameGeometryKey?
    private var rayBuffer: MTLBuffer?
    private var rayVertexCount: Int = 0
    private var labelCacheKey: FrameGeometryKey?
    private var occlusionObserver: NSObjectProtocol?

    private let msaaSampleCount = 4

    // Scene state driven by SwiftUI representable
    var sceneData: Microscope3DData?
    var stage: Microscope3DStage = .crystalsAndDye
    var explode: Float = 0.0
    var showRays: Bool = true
    var showUndeveloped: Bool = true
    var showLabels: Bool = true
    /// Edges covered by the toolbar and inspector; the scene and its callouts are centred in what is left.
    var insets = ViewportLayout.Insets()

    // Interactive orbit camera
    private var yaw: Float = 0.62
    private var pitch: Float = 0.34
    private var zoomFactor: Float = 1.0
    private var isDragging = false
    private var lastDragPoint: CGPoint = .zero

    // Animation timer (only active while window is visible and showRays == true)
    private var animTimer: Timer?
    private let startTime = CFAbsoluteTimeGetCurrent()

    // CoreAnimation overlay for crisp 0-overhead 3D projected layer labels
    private let leaderShapeLayer = CAShapeLayer()
    private var labelLayers: [CATextLayer] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        configureOverlayLayers()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func makeBackingLayer() -> CALayer {
        let metalLayer = CAMetalLayer()
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.presentsWithTransaction = false
        metalLayer.backgroundColor = NSColor(red: 0.055, green: 0.058, blue: 0.070, alpha: 1.0).cgColor
        return metalLayer
    }

    private var metalLayer: CAMetalLayer? {
        layer as? CAMetalLayer
    }

    private func configureOverlayLayers() {
        leaderShapeLayer.fillColor = NSColor.clear.cgColor
        leaderShapeLayer.strokeColor = NSColor(white: 1.0, alpha: 0.42).cgColor
        leaderShapeLayer.lineWidth = 1.0
        leaderShapeLayer.zPosition = 20
        layer?.addSublayer(leaderShapeLayer)

        for _ in 0..<6 {
            let tl = CATextLayer()
            tl.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)
            tl.fontSize = 10.5
            tl.alignmentMode = .left
            tl.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
            tl.backgroundColor = NSColor(red: 0.07, green: 0.075, blue: 0.095, alpha: 0.80).cgColor
            tl.cornerRadius = 4.0
            tl.borderWidth = 0.75
            tl.borderColor = NSColor(white: 1.0, alpha: 0.16).cgColor
            tl.zPosition = 25
            tl.isHidden = true
            layer?.addSublayer(tl)
            labelLayers.append(tl)
        }
    }

    func configure(context: MetalContext) {
        if metalContext === context && crystalPSO != nil { return }
        self.metalContext = context
        metalLayer?.device = context.device

        do {
            let colorFmt: MTLPixelFormat = .bgra8Unorm
            let depthFmt: MTLPixelFormat = .depth32Float
            crystalPSO = try context.makeRenderPipeline(
                vertexFunction: "m3d_crystal_vert",
                fragmentFunction: "m3d_crystal_frag",
                colorPixelFormat: colorFmt,
                depthPixelFormat: depthFmt,
                blendMode: .alpha,
                sampleCount: msaaSampleCount,
                serialize: false
            )
            cloudPSO = try context.makeRenderPipeline(
                vertexFunction: "m3d_cloud_vert",
                fragmentFunction: "m3d_cloud_frag",
                colorPixelFormat: colorFmt,
                depthPixelFormat: depthFmt,
                blendMode: .premultipliedAlpha,
                sampleCount: msaaSampleCount,
                serialize: false
            )
            slabPSO = try context.makeRenderPipeline(
                vertexFunction: "m3d_slab_vert",
                fragmentFunction: "m3d_slab_frag",
                colorPixelFormat: colorFmt,
                depthPixelFormat: depthFmt,
                blendMode: .alpha,
                sampleCount: msaaSampleCount,
                serialize: false
            )
            linePSO = try context.makeRenderPipeline(
                vertexFunction: "m3d_line_vert",
                fragmentFunction: "m3d_line_frag",
                colorPixelFormat: colorFmt,
                depthPixelFormat: depthFmt,
                blendMode: .alpha,
                sampleCount: msaaSampleCount,
                serialize: false
            )
            rayPSO = try context.makeRenderPipeline(
                vertexFunction: "m3d_line_vert",
                fragmentFunction: "m3d_line_frag",
                colorPixelFormat: colorFmt,
                depthPixelFormat: depthFmt,
                blendMode: .additive,
                sampleCount: msaaSampleCount,
                serialize: false
            )
            context.flushBinaryArchive()

            let dwDesc = MTLDepthStencilDescriptor()
            dwDesc.depthCompareFunction = .less
            dwDesc.isDepthWriteEnabled = true
            depthWriteState = context.device.makeDepthStencilState(descriptor: dwDesc)

            let drDesc = MTLDepthStencilDescriptor()
            drDesc.depthCompareFunction = .less
            drDesc.isDepthWriteEnabled = false
            depthReadOnlyState = context.device.makeDepthStencilState(descriptor: drDesc)

            buildCrystalMeshAtlas(device: context.device)
        } catch {
            NSLog("Microscope3D pipeline init error: \(error)")
        }
        updateDrawableSize()
        updateAnimationTimer()
        renderFrame()
    }

    func applyPreset(_ preset: Microscope3DCameraPreset) {
        switch preset {
        case .isometric:
            yaw = 0.62
            pitch = 0.34
            zoomFactor = 1.0
        case .crossSection:
            yaw = 0.0
            pitch = 0.04
            zoomFactor = 0.96
        case .topDown:
            yaw = 0.0
            pitch = 1.42
            zoomFactor = 1.02
        }
        renderFrame()
    }

    func updateAnimationTimer() {
        let isVisible = window?.occlusionState.contains(.visible) ?? false
        let shouldAnimate = showRays && isVisible && sceneData != nil
        if shouldAnimate {
            if animTimer == nil {
                animTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
                    guard let self else {
                        timer.invalidate()
                        return
                    }
                    MainActor.assumeIsolated {
                        self.renderFrame()
                    }
                }
            }
        } else {
            animTimer?.invalidate()
            animTimer = nil
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        if let window {
            // Pause the 60 fps ray animation while the window is hidden, occluded, or minimized.
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updateAnimationTimer()
                    if self.window?.occlusionState.contains(.visible) == true {
                        self.renderFrame()
                    }
                }
            }
        }
        updateDrawableSize()
        updateAnimationTimer()
        if window != nil {
            renderFrame()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2.0
        for tl in labelLayers { tl.contentsScale = scale }
        updateDrawableSize()
        renderFrame()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
        renderFrame()
    }

    override func layout() {
        super.layout()
        leaderShapeLayer.frame = bounds
        updateDrawableSize()
        renderFrame()
    }

    private func updateDrawableSize() {
        guard let metalLayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        let w = max(1, Int((bounds.width * scale).rounded()))
        let h = max(1, Int((bounds.height * scale).rounded()))
        if Int(metalLayer.drawableSize.width) != w || Int(metalLayer.drawableSize.height) != h
            || msaaColorTex?.width != w || msaaColorTex?.height != h
            || depthTex?.width != w || depthTex?.height != h {
            metalLayer.drawableSize = CGSize(width: w, height: h)
            rebuildAttachments(width: w, height: h)
        }
    }

    private func rebuildAttachments(width: Int, height: Int) {
        guard let device = metalContext?.device,
              let attachments = Microscope3DGeometry.makeAttachments(
                device: device,
                width: width,
                height: height,
                sampleCount: msaaSampleCount
              ) else {
            msaaColorTex = nil
            depthTex = nil
            return
        }
        msaaColorTex = attachments.msaaColor
        depthTex = attachments.depth
    }

    // MARK: - Procedural Crystal Mesh Atlas (tabular / cubic / octahedral AgX habits)

    private func buildCrystalMeshAtlas(device: MTLDevice) {
        let verts = Microscope3DGeometry.buildCrystalMeshAtlas()
        // Each instance draws one atlas slot; m3d_crystal_vert offsets into the slot for its shape.
        crystalMeshVertexCount = Microscope3DGeometry.crystalVertsPerShape
        crystalMeshBuffer = verts.withUnsafeBytes { ptr in
            device.makeBuffer(bytes: ptr.baseAddress!, length: verts.count * MemoryLayout<CrystalMeshVertex>.stride, options: .storageModeShared)
        }
    }

    // MARK: - Slab, Wireframe & Halation Ray Geometry Builders

    private func buildSlabGeometry(
        halfFov: Float,
        layout: LayerStackLayout,
        isBW: Bool,
        hasRemjet: Bool,
        halationR: Float
    ) -> Microscope3DSlabGeometry {
        Microscope3DGeometry.buildSlabGeometry(
            halfFov: halfFov,
            layout: layout,
            isBW: isBW,
            hasRemjet: hasRemjet,
            halationR: halationR
        )
    }

    private func buildHalationRayRibbons(
        data: Microscope3DData,
        layout: LayerStackLayout,
        cameraPos: SIMD3<Float>
    ) -> [LineVertex] {
        var tris: [LineVertex] = []
        guard !data.rayGridSamples.isEmpty else { return tris }
        let n = max(1, data.rayGridRes)
        let halfFov = 0.5 * data.fovUm
        let topSkyY = layout.totalTopY + max(data.fovUm * 0.24, 6.5)
        let bounceY = layout.baseMinY + 0.15

        let haloR = min(data.halationStrength.x, 1.2)
        let haloG = min(data.halationStrength.y, 1.0)
        let haloMax = max(haloR, haloG)

        func appendRibbon(
            from a: SIMD3<Float>,
            to b: SIMD3<Float>,
            widthA: Float,
            widthB: Float,
            colorA: SIMD4<Float>,
            colorB: SIMD4<Float>,
            phaseA: Float,
            phaseB: Float
        ) {
            let dir = b - a
            let len = simd_length(dir)
            if len < 1e-4 { return }
            let mid = 0.5 * (a + b)
            let viewDir = simd_normalize(cameraPos - mid)
            var side = simd_cross(dir / len, viewDir)
            if simd_length_squared(side) < 1e-5 {
                side = SIMD3<Float>(1, 0, 0)
            } else {
                side = simd_normalize(side)
            }

            let a0 = a - side * widthA
            let a1 = a + side * widthA
            let b0 = b - side * widthB
            let b1 = b + side * widthB

            tris.append(LineVertex(posAndPhase: SIMD4<Float>(a0, phaseA), color: colorA))
            tris.append(LineVertex(posAndPhase: SIMD4<Float>(a1, phaseA), color: colorA))
            tris.append(LineVertex(posAndPhase: SIMD4<Float>(b1, phaseB), color: colorB))
            tris.append(LineVertex(posAndPhase: SIMD4<Float>(a0, phaseA), color: colorA))
            tris.append(LineVertex(posAndPhase: SIMD4<Float>(b1, phaseB), color: colorB))
            tris.append(LineVertex(posAndPhase: SIMD4<Float>(b0, phaseB), color: colorB))
        }

        // Use a clean sparse subset of the ray grid (3x3 or 4x4) so rays read clearly without clutter.
        let strideStep = (n >= 5) ? 1 : 1
        for gy in stride(from: 0, to: n, by: strideStep) {
            for gx in stride(from: 0, to: n, by: strideStep) {
                // Checkerboard filter on 5x5 -> 13 well-spaced shafts (including center & corners)
                if n == 5 && ((gx + gy) % 2 != 0) { continue }

                let sample = data.rayGridSamples[min(gy * n + gx, data.rayGridSamples.count - 1)]
                let lum = sample.w
                // Keep even shadows faintly visible so optical paths are educational everywhere
                let intensity = max(0.14, min(1.0, lum * 1.15))

                let fx = (Float(gx) + 0.5) / Float(n)
                let fz = (Float(gy) + 0.5) / Float(n)
                let rx = (fx - 0.5) * data.fovUm * 0.80
                let rz = (fz - 0.5) * data.fovUm * 0.80

                let beamWidth = max(0.12, data.fovUm * 0.0042) * (0.65 + 1.15 * intensity)
                let incidentRGB = data.isBW
                    ? SIMD3<Float>(0.88, 0.91, 0.98)
                    : SIMD3<Float>(0.55 + 0.45 * sample.x, 0.55 + 0.45 * sample.y, 0.55 + 0.45 * sample.z)

                let pTop = SIMD3<Float>(rx, topSkyY, rz)
                let pEntry = SIMD3<Float>(rx, layout.totalTopY, rz)
                let pBase = SIMD3<Float>(rx, bounceY, rz)

                // Segment 1: Incident light ray descending onto emulsion
                appendRibbon(
                    from: pTop, to: pEntry,
                    widthA: beamWidth * 0.85, widthB: beamWidth,
                    colorA: SIMD4<Float>(incidentRGB, 0.08 * intensity),
                    colorB: SIMD4<Float>(incidentRGB, 0.46 * intensity),
                    phaseA: 0.0, phaseB: 0.45
                )

                // Segment 2: Penetrating through emulsion layers down to base interface
                let deepRGB = data.isBW
                    ? SIMD3<Float>(0.78, 0.82, 0.90)
                    : SIMD3<Float>(0.98, 0.58, 0.36) // Longer red wavelengths penetrate deepest!
                appendRibbon(
                    from: pEntry, to: pBase,
                    widthA: beamWidth, widthB: beamWidth * 0.72,
                    colorA: SIMD4<Float>(incidentRGB, 0.40 * intensity),
                    colorB: SIMD4<Float>(deepRGB, (0.18 + 0.36 * haloMax) * intensity),
                    phaseA: 0.45, phaseB: 1.0
                )

                // Segment 3: Halation scatter cone bouncing back into the Red-sensitive layer!
                let bounceEnergy = intensity * haloMax
                if bounceEnergy > 0.012 {
                    let bounceTargetY = data.isBW ? layout.redMaxY : layout.redMaxY
                    let scatterRadius = min(halfFov * 0.42, max(2.6, data.fovUm * (0.11 + 0.16 * haloMax)))
                    let spokeCount = (bounceEnergy > 0.16) ? 6 : 4
                    let bounceRGB = data.isBW
                        ? SIMD3<Float>(0.92, 0.92, 0.95)
                        : SIMD3<Float>(1.0, 0.24 + 0.35 * (haloG / max(haloR, 0.05)), 0.09)
                    let bounceAlpha = min(0.88, 0.28 + 1.65 * bounceEnergy)
                    let bounceW = beamWidth * (0.65 + 0.85 * min(1.0, haloMax * 2.2))

                    for s in 0..<spokeCount {
                        let ang = (Float(s) / Float(spokeCount)) * 2.0 * .pi + Float(gx + gy) * 0.4
                        let tx = min(max(rx + cos(ang) * scatterRadius, -halfFov * 0.95), halfFov * 0.95)
                        let tz = min(max(rz + sin(ang) * scatterRadius, -halfFov * 0.95), halfFov * 0.95)
                        let pBounce = SIMD3<Float>(tx, bounceTargetY, tz)

                        appendRibbon(
                            from: pBase, to: pBounce,
                            widthA: bounceW * 0.95, widthB: bounceW * 0.35,
                            colorA: SIMD4<Float>(bounceRGB, bounceAlpha),
                            colorB: SIMD4<Float>(bounceRGB, 0.04),
                            phaseA: 1.0, phaseB: 1.65
                        )
                    }
                }
            }
        }
        return tris
    }

    /// The part of the view no panel covers, in view coordinates (origin bottom left).
    private var clearArea: CGRect {
        let area = ViewportLayout(canvasSize: bounds.size, insets: insets, imageSize: bounds.size, zoom: 1, pan: .zero).clearArea
        return CGRect(x: area.minX, y: bounds.height - area.maxY, width: area.width, height: area.height)
    }

    /// Clip-space transform that squeezes a full-view projection into `clearArea`.
    private func clearAreaTransform() -> simd_float4x4 {
        let area = clearArea
        var m = matrix_identity_float4x4
        m.columns.0.x = Float(area.width / bounds.width)
        m.columns.1.y = Float(area.height / bounds.height)
        // The offset multiplies w, so it is constant on screen after the perspective divide.
        m.columns.3.x = Float(2 * area.midX / bounds.width - 1)
        m.columns.3.y = Float(2 * area.midY / bounds.height - 1)
        return m
    }

    // MARK: - Projected 3D Layer Labels

    private func updateLayerLabels(
        viewProj: simd_float4x4,
        halfFov: Float,
        layout: LayerStackLayout,
        data: Microscope3DData
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let w = bounds.width
        let h = bounds.height
        let area = clearArea

        guard showLabels, area.width > 120, area.height > 120 else {
            leaderShapeLayer.path = nil
            for tl in labelLayers { tl.isHidden = true }
            return
        }

        struct LayerSpec {
            let text: String
            let y: Float
            let tint: NSColor
        }

        var specs: [LayerSpec] = []
        if data.isBW {
            specs = [
                LayerSpec(text: " Gelatin + AgX Emulsion ", y: 0.5 * (layout.redMinY + layout.redMaxY), tint: NSColor(red: 0.88, green: 0.90, blue: 0.94, alpha: 1)),
                LayerSpec(text: " Celluloid Base (~125 µm) ", y: 0.5 * (layout.baseMinY + layout.baseMaxY), tint: NSColor(red: 0.72, green: 0.76, blue: 0.84, alpha: 1)),
                LayerSpec(text: " Anti-Halation Coat ", y: 0.5 * (layout.backMinY + layout.backMaxY), tint: NSColor(red: 0.65, green: 0.65, blue: 0.68, alpha: 1))
            ]
        } else {
            let backTitle: String
            let backTint: NSColor
            if data.hasRemjet {
                backTitle = " Carbon Remjet Coat "
                backTint = NSColor(red: 0.72, green: 0.74, blue: 0.78, alpha: 1)
            } else if data.halationStrength.x > 0.12 {
                backTitle = " Remjet Removed (Halation) "
                backTint = NSColor(red: 1.0, green: 0.45, blue: 0.28, alpha: 1)
            } else {
                backTitle = " Anti-Halation Backing "
                backTint = NSColor(red: 0.72, green: 0.70, blue: 0.70, alpha: 1)
            }
            specs = [
                LayerSpec(text: " Blue-Sens → Yellow Dye ", y: 0.5 * (layout.blueMinY + layout.blueMaxY), tint: NSColor(red: 0.48, green: 0.76, blue: 1.0, alpha: 1)),
                LayerSpec(text: " Yellow Filter ", y: 0.5 * (layout.yFilterMinY + layout.yFilterMaxY), tint: NSColor(red: 1.0, green: 0.86, blue: 0.30, alpha: 1)),
                LayerSpec(text: " Green-Sens → Magenta ", y: 0.5 * (layout.greenMinY + layout.greenMaxY), tint: NSColor(red: 0.46, green: 0.94, blue: 0.56, alpha: 1)),
                LayerSpec(text: " Red-Sens → Cyan Dye ", y: 0.5 * (layout.redMinY + layout.redMaxY), tint: NSColor(red: 1.0, green: 0.46, blue: 0.40, alpha: 1)),
                LayerSpec(text: " Celluloid Base (~125 µm) ", y: 0.5 * (layout.baseMinY + layout.baseMaxY), tint: NSColor(red: 0.82, green: 0.74, blue: 0.66, alpha: 1)),
                LayerSpec(text: backTitle, y: 0.5 * (layout.backMinY + layout.backMaxY), tint: backTint)
            ]
        }

        // Anchor on whichever corner of the block faces right in screen space
        let corners = [
            SIMD2<Float>( halfFov,  halfFov),
            SIMD2<Float>( halfFov, -halfFov),
            SIMD2<Float>(-halfFov,  halfFov),
            SIMD2<Float>(-halfFov, -halfFov)
        ]
        var bestCorner = corners[0]
        var bestScreenX: Float = -1e9
        for c in corners {
            let clip = viewProj * SIMD4<Float>(c.x, 0, c.y, 1)
            if clip.w > 1e-4 {
                let sx = clip.x / clip.w
                if sx > bestScreenX {
                    bestScreenX = sx
                    bestCorner = c
                }
            }
        }

        let path = CGMutablePath()

        // Sort top-to-bottom in screen space so we can de-overlap vertically cleanly
        struct ProjectedItem {
            let idx: Int
            let spec: LayerSpec
            let anchor: CGPoint
            var labelY: CGFloat
        }
        var projected: [ProjectedItem] = []
        for (i, sp) in specs.enumerated() {
            let clip = viewProj * SIMD4<Float>(bestCorner.x, sp.y, bestCorner.y, 1.0)
            guard clip.w > 1e-4 else { continue }
            let ndcX = clip.x / clip.w
            let ndcY = clip.y / clip.w
            // NSView default coordinates: y = 0 at bottom, h at top
            let px = CGFloat(ndcX * 0.5 + 0.5) * w
            let py = CGFloat(ndcY * 0.5 + 0.5) * h
            projected.append(ProjectedItem(idx: i, spec: sp, anchor: CGPoint(x: px, y: py), labelY: py))
        }

        // De-overlap label Y positions (highest Y first)
        projected.sort { $0.labelY > $1.labelY }
        let minSpacing: CGFloat = 22.0
        for i in 1..<projected.count {
            if projected[i - 1].labelY - projected[i].labelY < minSpacing {
                projected[i].labelY = projected[i - 1].labelY - minSpacing
            }
        }

        for tl in labelLayers { tl.isHidden = true }

        let rightMargin: CGFloat = 14.0
        for item in projected {
            guard item.idx < labelLayers.count else { continue }
            let tl = labelLayers[item.idx]
            tl.string = item.spec.text
            tl.foregroundColor = item.spec.tint.cgColor

            let textSize = (item.spec.text as NSString).size(withAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)
            ])
            let boxW = ceil(textSize.width) + 8.0
            let boxH: CGFloat = 18.0
            let lx = min(area.maxX - boxW - rightMargin, max(item.anchor.x + 26.0, area.minX + area.width * 0.68))
            let ly = min(max(item.labelY - boxH * 0.5, area.minY + 42.0), area.maxY - boxH - 42.0)

            tl.frame = CGRect(x: lx, y: ly, width: boxW, height: boxH)
            tl.isHidden = false

            let elbowX = lx - 10.0
            path.move(to: item.anchor)
            path.addLine(to: CGPoint(x: elbowX, y: ly + boxH * 0.5))
            path.addLine(to: CGPoint(x: lx, y: ly + boxH * 0.5))
        }
        leaderShapeLayer.path = path
    }

    private func ensureSlabBuffers(
        device: MTLDevice,
        fovUm: Float,
        layout: LayerStackLayout,
        isBW: Bool,
        hasRemjet: Bool,
        halationR: Float
    ) {
        let key = SlabCacheKey(
            fovUm: fovUm,
            explode: explode,
            isBW: isBW,
            hasRemjet: hasRemjet,
            halationR: halationR
        )
        if slabCacheKey == key { return }

        let slabs = buildSlabGeometry(
            halfFov: 0.5 * fovUm,
            layout: layout,
            isBW: isBW,
            hasRemjet: hasRemjet,
            halationR: halationR
        )

        func makeVertexBuffer<T>(_ verts: [T]) -> MTLBuffer? {
            guard !verts.isEmpty else { return nil }
            let length = verts.count * MemoryLayout<T>.stride
            return verts.withUnsafeBytes { ptr in
                device.makeBuffer(bytes: ptr.baseAddress!, length: length, options: .storageModeShared)
            }
        }

        opaqueBackSlabBuffer = makeVertexBuffer(slabs.opaqueBack)
        opaqueBackSlabVertexCount = opaqueBackSlabBuffer != nil ? slabs.opaqueBack.count : 0
        translucentSlabBuffer = makeVertexBuffer(slabs.translucent)
        translucentSlabVertexCount = translucentSlabBuffer != nil ? slabs.translucent.count : 0
        slabEdgesBuffer = makeVertexBuffer(slabs.edges)
        slabEdgesVertexCount = slabEdgesBuffer != nil ? slabs.edges.count : 0
        slabCacheKey = key
    }

    // MARK: - Core 3D Metal Render Pass

    func renderFrame() {
        guard metalContext != nil, metalLayer != nil, crystalPSO != nil,
              bounds.width > 1, bounds.height > 1 else {
            return
        }
        updateDrawableSize()
        guard let drawable = metalLayer?.nextDrawable(),
              let cmdBuf = encodeScene(resolveTo: drawable.texture) else { return }
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    /// Encodes one frame of the scene, resolving into `target` (the drawable, or an offscreen texture for Capture).
    /// Returns the uncommitted command buffer.
    private func encodeScene(resolveTo target: MTLTexture) -> MTLCommandBuffer? {
        guard let context = metalContext,
              let crystalPSO, let cloudPSO, let slabPSO, let linePSO, let rayPSO,
              let depthWriteState, let depthReadOnlyState,
              let crystalMeshBuffer else {
            return nil
        }

        let texW = target.width
        let texH = target.height
        if msaaColorTex?.width != texW || msaaColorTex?.height != texH
            || depthTex?.width != texW || depthTex?.height != texH {
            rebuildAttachments(width: texW, height: texH)
        }
        guard let msaaColorTex, let depthTex else { return nil }

        let area = clearArea
        let aspect = Float(area.width / area.height)

        guard let cmdBuf = context.commandQueue.makeCommandBuffer() else { return nil }

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = msaaColorTex
        rp.colorAttachments[0].resolveTexture = target
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].storeAction = .multisampleResolve
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0.055, green: 0.058, blue: 0.072, alpha: 1.0)
        rp.depthAttachment.texture = depthTex
        rp.depthAttachment.loadAction = .clear
        rp.depthAttachment.storeAction = .dontCare
        rp.depthAttachment.clearDepth = 1.0

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rp) else { return nil }

        if let data = sceneData {
            let fovUm = data.fovUm
            let halfFov = 0.5 * fovUm
            let layout = LayerStackLayout.compute(isBW: data.isBW, explode: explode, fovUm: fovUm)

            // Fit camera cleanly to the block + exploded height
            let stackH = layout.totalTopY - layout.totalBottomY
            let boundingRadius = max(fovUm * 0.88, stackH * 0.85)
            let camDist = boundingRadius * 1.92 * zoomFactor

            let eye = SIMD3<Float>(
                camDist * cos(pitch) * sin(yaw),
                camDist * sin(pitch),
                camDist * cos(pitch) * cos(yaw)
            )
            let target = SIMD3<Float>(0, 0, 0)
            let worldUp = SIMD3<Float>(0, 1, 0)
            let forward = simd_normalize(target - eye)
            let right = simd_normalize(simd_cross(forward, worldUp))
            let up = simd_normalize(simd_cross(right, forward))

            let view = makeLookAtMatrix(eye: eye, target: target, up: worldUp)
            let proj = makePerspectiveMatrix(fovYRadians: 38.0 * .pi / 180.0, aspect: aspect, nearZ: 0.5, farZ: camDist * 8.0)
            let viewProj = clearAreaTransform() * proj * view

            let timeSec = Float(CFAbsoluteTimeGetCurrent() - startTime)
            // Automatically adjust crystal visual scale slightly with FOV so tiny Portra crystals stay crisp
            let crystalScale: Float = (fovUm > 55.0) ? 1.15 : 1.0
            // Automatically balance cloud opacity for high-density stocks like Portra 400
            let densityFactor = Float(max(1, data.developedCrystalsInPatch)) / max(fovUm * fovUm, 1.0)
            let cloudOpacity = min(max(1.35 / sqrtf(max(densityFactor, 1.0)), 0.16), 0.72)

            var uniforms = Scene3DUniforms(
                viewProj: viewProj,
                cameraPos: SIMD4<Float>(eye, 1.0),
                cameraRight: SIMD4<Float>(right, 0.0),
                cameraUp: SIMD4<Float>(up, 0.0),
                layerMinY: SIMD4<Float>(layout.redMinY, layout.greenMinY, layout.blueMinY, layout.baseMinY),
                layerMaxY: SIMD4<Float>(layout.redMaxY, layout.greenMaxY, layout.blueMaxY, layout.baseMaxY),
                backingY: SIMD4<Float>(layout.backMinY, layout.backMaxY, layout.yFilterMinY, layout.yFilterMaxY),
                halation: SIMD4<Float>(data.halationStrength, timeSec),
                fovUm: fovUm,
                crystalScale: crystalScale,
                cloudOpacity: cloudOpacity,
                isBW: data.isBW ? 1 : 0,
                stage: UInt32(stage.rawValue),
                showUndeveloped: showUndeveloped ? 1 : 0,
                hasRemjet: data.hasRemjet ? 1 : 0,
                rayGridRes: UInt32(data.rayGridRes),
                grainHabit: data.grainHabit.gpuCode,
                isReversal: data.isReversal ? 1 : 0
            )

            ensureSlabBuffers(
                device: context.device,
                fovUm: fovUm,
                layout: layout,
                isBW: data.isBW,
                hasRemjet: data.hasRemjet,
                halationR: data.halationStrength.x
            )

            // 1. Opaque back coat / remjet slab (depth write ON)
            if let opaqueBuf = opaqueBackSlabBuffer, opaqueBackSlabVertexCount > 0 {
                enc.setRenderPipelineState(slabPSO)
                enc.setDepthStencilState(depthWriteState)
                enc.setVertexBuffer(opaqueBuf, offset: 0, index: 0)
                enc.setVertexBytes(&uniforms, length: MemoryLayout<Scene3DUniforms>.stride, index: 1)
                enc.setFragmentBytes(&uniforms, length: MemoryLayout<Scene3DUniforms>.stride, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: opaqueBackSlabVertexCount)
            }

            // 2. Instanced 3D Silver Halide Crystals (depth write ON).
            // Instances are partitioned (developed first, undeveloped at the back), so each range is drawn only
            // when m3d_crystal_vert would show it: undeveloped needs showUndeveloped; developed is hidden only
            // in the color Developed stage without showUndeveloped. In the latent stage of slide film the two swap.
            let swapped = data.isReversal && stage == .latent
            let drawDeveloped = data.developedInstanceCount > 0
                && (showUndeveloped || !(swapped || (!data.isBW && stage == .developed)))
            let drawUndeveloped = data.undevelopedInstanceCount > 0 && (showUndeveloped || swapped)
            if drawDeveloped || drawUndeveloped {
                enc.setRenderPipelineState(crystalPSO)
                enc.setDepthStencilState(depthWriteState)
                enc.setVertexBuffer(crystalMeshBuffer, offset: 0, index: 0)
                enc.setVertexBuffer(data.instanceBuffer, offset: 0, index: 1)
                enc.setVertexBytes(&uniforms, length: MemoryLayout<Scene3DUniforms>.stride, index: 2)
                enc.setFragmentBytes(&uniforms, length: MemoryLayout<Scene3DUniforms>.stride, index: 2)
                if drawDeveloped {
                    enc.drawPrimitives(
                        type: .triangle,
                        vertexStart: 0,
                        vertexCount: crystalMeshVertexCount,
                        instanceCount: data.developedInstanceCount,
                        baseInstance: 0
                    )
                }
                if drawUndeveloped {
                    enc.drawPrimitives(
                        type: .triangle,
                        vertexStart: 0,
                        vertexCount: crystalMeshVertexCount,
                        instanceCount: data.undevelopedInstanceCount,
                        baseInstance: data.undevelopedInstanceStart
                    )
                }
            }

            // 3. Instanced Jarvis Dye Clouds (soft premultiplied alpha, depth read-only); developed crystals only.
            if data.developedInstanceCount > 0 && !data.isBW && stage != .latent {
                enc.setRenderPipelineState(cloudPSO)
                enc.setDepthStencilState(depthReadOnlyState)
                enc.setVertexBuffer(data.instanceBuffer, offset: 0, index: 0)
                enc.setVertexBytes(&uniforms, length: MemoryLayout<Scene3DUniforms>.stride, index: 1)
                enc.drawPrimitives(
                    type: .triangle,
                    vertexStart: 0,
                    vertexCount: 6,
                    instanceCount: data.developedInstanceCount,
                    baseInstance: 0
                )
            }

            let geometryKey = FrameGeometryKey(
                data: ObjectIdentifier(data),
                explode: explode,
                viewProj: viewProj,
                eye: eye,
                boundsSize: bounds.size,
                showLabels: showLabels
            )

            // 4. Animated Halation Optical Rays (additive glow ribbons, depth read-only).
            // The animation runs in the shader off uniforms.halation.w, so the ribbon geometry is only
            // rebuilt when the camera or scene changes.
            if showRays {
                if rayCacheKey != geometryKey {
                    let rayVerts = buildHalationRayRibbons(data: data, layout: layout, cameraPos: eye)
                    rayBuffer = rayVerts.isEmpty ? nil : context.device.makeBuffer(
                        bytes: rayVerts,
                        length: rayVerts.count * MemoryLayout<LineVertex>.stride,
                        options: .storageModeShared
                    )
                    rayVertexCount = rayBuffer == nil ? 0 : rayVerts.count
                    rayCacheKey = geometryKey
                }
                if let rayBuf = rayBuffer, rayVertexCount > 0 {
                    enc.setRenderPipelineState(rayPSO)
                    enc.setDepthStencilState(depthReadOnlyState)
                    enc.setVertexBuffer(rayBuf, offset: 0, index: 0)
                    enc.setVertexBytes(&uniforms, length: MemoryLayout<Scene3DUniforms>.stride, index: 1)
                    enc.setFragmentBytes(&uniforms, length: MemoryLayout<Scene3DUniforms>.stride, index: 1)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: rayVertexCount)
                }
            }

            // 5. Translucent Gelatin / Yellow Filter / Celluloid Base Slabs (depth read-only)
            if let transBuf = translucentSlabBuffer, translucentSlabVertexCount > 0 {
                enc.setRenderPipelineState(slabPSO)
                enc.setDepthStencilState(depthReadOnlyState)
                enc.setVertexBuffer(transBuf, offset: 0, index: 0)
                enc.setVertexBytes(&uniforms, length: MemoryLayout<Scene3DUniforms>.stride, index: 1)
                enc.setFragmentBytes(&uniforms, length: MemoryLayout<Scene3DUniforms>.stride, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: translucentSlabVertexCount)
            }

            // 6. Crisp Cutaway Slab Wireframe Edges
            if let edgesBuf = slabEdgesBuffer, slabEdgesVertexCount > 0 {
                enc.setRenderPipelineState(linePSO)
                enc.setDepthStencilState(depthReadOnlyState)
                enc.setVertexBuffer(edgesBuf, offset: 0, index: 0)
                enc.setVertexBytes(&uniforms, length: MemoryLayout<Scene3DUniforms>.stride, index: 1)
                enc.setFragmentBytes(&uniforms, length: MemoryLayout<Scene3DUniforms>.stride, index: 1)
                enc.drawPrimitives(type: .line, vertexStart: 0, vertexCount: slabEdgesVertexCount)
            }

            if labelCacheKey != geometryKey {
                updateLayerLabels(viewProj: viewProj, halfFov: halfFov, layout: layout, data: data)
                labelCacheKey = geometryKey
            }
        } else {
            // The next data may get the address of the old one, which the keys identify it by.
            labelCacheKey = nil
            rayCacheKey = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            leaderShapeLayer.path = nil
            for tl in labelLayers { tl.isHidden = true }
            CATransaction.commit()
        }

        enc.endEncoding()
        return cmdBuf
    }

    // MARK: - Capture

    /// Renders the current view offscreen at the drawable's size, then draws the leader lines and callout labels
    /// on top (they are CoreAnimation layers, not part of the Metal pass), and crops to the area no panel covers.
    /// Returns nil if nothing can be rendered.
    func captureImage() -> CGImage? {
        guard let device = metalContext?.device, let metalLayer, bounds.width > 1, bounds.height > 1 else { return nil }
        updateDrawableSize()
        let w = Int(metalLayer.drawableSize.width), h = Int(metalLayer.drawableSize.height)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let target = device.makeTexture(descriptor: desc),
              let cmdBuf = encodeScene(resolveTo: target) else { return nil }
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        let bytesPerRow = w * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * h)
        target.getBytes(&pixels, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        let colorSpace = metalLayer.colorspace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                  space: colorSpace, bitmapInfo: info.rawValue) else { return nil }

        // Metal's first row is the top row, which is also how a bitmap context stores memory, so the pixels are
        // already upright. The view is not flipped, so its layers share CoreGraphics' bottom-left origin: draw the
        // overlays in view points scaled to pixels.
        let scale = CGFloat(w) / bounds.width
        ctx.saveGState()
        ctx.scaleBy(x: scale, y: scale)
        for overlay in [leaderShapeLayer as CALayer] + labelLayers.map({ $0 as CALayer }) where !overlay.isHidden {
            ctx.saveGState()
            ctx.translateBy(x: overlay.frame.minX, y: overlay.frame.minY)
            overlay.render(in: ctx)
            ctx.restoreGState()
        }
        ctx.restoreGState()
        let area = clearArea
        // CGImage rows start at the top.
        return ctx.makeImage()?.cropping(to: CGRect(
            x: area.minX * scale,
            y: (bounds.height - area.maxY) * scale,
            width: area.width * scale,
            height: area.height * scale
        ).integral)
    }

    // MARK: - Orbit & Zoom Input

    override var acceptsFirstResponder: Bool { true }

    /// Called on any orbit / zoom input (hides the window's "Drag to orbit" hint).
    var onInteraction: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onInteraction?()
        if event.clickCount == 2 {
            applyPreset(.isometric)
            return
        }
        isDragging = true
        lastDragPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let p = convert(event.locationInWindow, from: nil)
        let dx = Float(p.x - lastDragPoint.x)
        let dy = Float(p.y - lastDragPoint.y)
        lastDragPoint = p

        yaw -= dx * 0.0085
        pitch = min(max(pitch - dy * 0.0085, -1.42), 1.46)
        renderFrame()
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
    }

    override func scrollWheel(with event: NSEvent) {
        onInteraction?()
        let delta = Float(event.scrollingDeltaY)
        let factor: Float = event.hasPreciseScrollingDeltas ? expf(delta * 0.004) : expf(delta * 0.06)
        zoomFactor = min(max(zoomFactor / factor, 0.38), 2.8)
        renderFrame()
    }

    override func magnify(with event: NSEvent) {
        onInteraction?()
        let factor = Float(1.0 + event.magnification)
        if factor > 0.05 {
            zoomFactor = min(max(zoomFactor / factor, 0.38), 2.8)
            renderFrame()
        }
    }

    // MARK: - Matrix Helpers (Metal Z in [0, 1])

    private func makeLookAtMatrix(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        Microscope3DGeometry.makeLookAtMatrix(eye: eye, target: target, up: up)
    }

    private func makePerspectiveMatrix(fovYRadians: Float, aspect: Float, nearZ: Float, farZ: Float) -> simd_float4x4 {
        Microscope3DGeometry.makePerspectiveMatrix(fovYRadians: fovYRadians, aspect: aspect, nearZ: nearZ, farZ: farZ)
    }
}

// MARK: - SwiftUI Bridge

private struct Microscope3DCanvasRepresentable: NSViewRepresentable {
    let context: MetalContext?
    let data: Microscope3DData?
    let stage: Microscope3DStage
    let explode: Float
    let showRays: Bool
    let showUndeveloped: Bool
    let showLabels: Bool
    let insets: ViewportLayout.Insets
    let presetNonce: Int
    let activePreset: Microscope3DCameraPreset
    let captureNonce: Int
    let onCapture: (CGImage?) -> Void
    let onInteraction: () -> Void

    final class Coordinator {
        var lastPresetNonce: Int = 0
        var lastCaptureNonce: Int = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context ctx: Context) -> Microscope3DNSView {
        let view = Microscope3DNSView(frame: .zero)
        ctx.coordinator.lastCaptureNonce = captureNonce
        if let metal = self.context {
            view.configure(context: metal)
        }
        return view
    }

    func updateNSView(_ nsView: Microscope3DNSView, context ctx: Context) {
        if let metal = self.context {
            nsView.configure(context: metal)
        }
        nsView.sceneData = data
        nsView.stage = stage
        nsView.explode = explode
        nsView.showRays = showRays
        nsView.showUndeveloped = showUndeveloped
        nsView.showLabels = showLabels
        nsView.insets = insets
        nsView.onInteraction = onInteraction
        nsView.updateAnimationTimer()

        if ctx.coordinator.lastPresetNonce != presetNonce {
            ctx.coordinator.lastPresetNonce = presetNonce
            nsView.applyPreset(activePreset)
        } else {
            nsView.renderFrame()
        }

        if ctx.coordinator.lastCaptureNonce != captureNonce {
            ctx.coordinator.lastCaptureNonce = captureNonce
            let image = nsView.captureImage()
            // Present the save panel after this view update finishes.
            DispatchQueue.main.async { onCapture(image) }
        }
    }
}

// MARK: - Dedicated 3D Emulsion Cutaway Window View

struct Microscope3DWindowView: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        canvas
            .inspector(isPresented: $model.cutawayInspectorVisible) {
                CutawayInspector(model: model)
                    .inspectorColumnWidth(min: 260, ideal: 280, max: 340)
            }
        .navigationTitle("Emulsion Cutaway")
        .navigationSubtitle(subtitle)
        .toolbar { toolbarContent }
        .frame(minWidth: 880, minHeight: 560)
        .preferredColorScheme(.dark)
        .animation(.easeInOut(duration: 0.35), value: model.cutawayHintVisible)
    }

    private var subtitle: String {
        let stock = model.microscope3DData?.stockName ?? model.activeStockName
        // Patch first: the centred stage switch leaves little room and long stock names truncate.
        return String(
            format: "%.0f × %.0f µm at %.0f%%, %.0f%% · %@",
            model.microscope3DFovUm, model.microscope3DFovUm,
            model.microscopeCenter.x * 100, model.microscopeCenter.y * 100, stock
        )
    }

    private var canvas: some View {
        GeometryReader { geo in
            Microscope3DCanvasRepresentable(
                context: model.metalContext,
                data: model.microscope3DData,
                stage: model.microscope3DStage,
                explode: model.microscope3DExplode,
                showRays: model.microscope3DShowRays,
                showUndeveloped: model.microscope3DShowUndeveloped,
                showLabels: model.microscope3DShowLabels,
                insets: ViewportLayout.Insets(
                    top: geo.safeAreaInsets.top,
                    left: geo.safeAreaInsets.leading,
                    bottom: geo.safeAreaInsets.bottom,
                    right: geo.safeAreaInsets.trailing
                ),
                presetNonce: model.microscope3DCameraPresetNonce,
                activePreset: model.microscope3DCameraPreset,
                captureNonce: model.microscope3DCaptureNonce,
                onCapture: { model.save3DCapture($0) },
                onInteraction: {
                    if model.cutawayHintVisible { model.cutawayHintVisible = false }
                }
            )
                .ignoresSafeArea()
        }
        .overlay(alignment: .topTrailing) {
            if model.isRenderingMicroscope3D {
                ProgressView()
                    .controlSize(.small)
                    .padding(12)
            }
        }
        .overlay(alignment: .bottomLeading) {
            CutawayFrameLocator(model: model)
                .padding(12)
        }
        .overlay(alignment: .bottom) {
            if model.cutawayHintVisible {
                Text("Drag to orbit · Scroll to zoom · Double-click to reset")
                    .font(.system(size: 11))
                    .foregroundStyle(DarkroomTheme.secondaryText)
                    .floatingCapsule()
                    .padding(.bottom, 14)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Picker("Emulsion stage", selection: $model.microscope3DStage) {
                ForEach(Microscope3DStage.allCases) { st in
                    Text(st.title).tag(st)
                }
            }
            .pickerStyle(.segmented)
            .tint(DarkroomTheme.amberFill)
            .labelsHidden()
            .help("Emulsion stage")
        }

        ToolbarItem(placement: .primaryAction) {
            ControlGroup {
                ForEach(Microscope3DCameraPreset.allCases) { preset in
                    Button {
                        model.set3DCameraPreset(preset)
                    } label: {
                        Label(preset.rawValue, systemImage: Self.presetIcon(preset))
                    }
                    .help("\(preset.rawValue) view")
                }
            }
        }

        ToolbarItem(placement: .primaryAction) {
            Button {
                model.capture3DView()
            } label: {
                Label("Capture", systemImage: "camera")
            }
            .help("Save the current view as PNG")
            .disabled(model.microscope3DData == nil)
        }

        ToolbarItem(placement: .primaryAction) {
            Button {
                model.cutawayInspectorVisible.toggle()
            } label: {
                Label("Inspector", systemImage: "sidebar.trailing")
            }
            .help("Show or hide the cutaway controls")
        }
    }

    private static func presetIcon(_ preset: Microscope3DCameraPreset) -> String {
        switch preset {
        case .isometric: return "cube"
        case .crossSection: return "rectangle.split.1x2"
        case .topDown: return "square.grid.3x3"
        }
    }
}

/// Right-hand controls of the cutaway window, built from the main inspector's section cards.
private struct CutawayInspector: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                InspectorSectionCard(model: model, section: .cutawayPatch) {
                    VStack(alignment: .leading, spacing: 4) {
                        SliderRow(
                            label: "Size",
                            valueText: String(format: "%.0f µm", model.microscope3DFovUm),
                            value: $model.microscope3DFovUm,
                            range: 15.0...80.0,
                            step: 1.0,
                            defaultValue: 35.0
                        )
                        Text(sizeCaption)
                            .font(.system(size: 10.5))
                            .foregroundStyle(isDensePatch ? AnyShapeStyle(DarkroomTheme.amber) : AnyShapeStyle(.tertiary))
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    SliderRow(
                        label: "Explode Layers",
                        valueText: String(format: "%.0f%%", model.microscope3DExplode * 100.0),
                        value: $model.microscope3DExplode,
                        range: 0.0...1.0,
                        step: 0.01,
                        defaultValue: 0.0
                    )
                }

                InspectorSectionCard(model: model, section: .cutawayShow) {
                    InspectorToggleRow(label: "Halation light rays", isOn: $model.microscope3DShowRays)
                    InspectorToggleRow(label: "Undeveloped AgX", isOn: $model.microscope3DShowUndeveloped)
                    InspectorToggleRow(label: "Layer callouts", isOn: $model.microscope3DShowLabels)
                }

                if let d = model.microscope3DData {
                    InspectorSectionCard(model: model, section: .cutawayStats) {
                        VStack(alignment: .leading, spacing: 6) {
                            statRow("Crystals", DarkroomViewModel.formatCrystals(d.totalCrystalsInPatch))
                            statRow(d.isReversal ? "Dye-forming" : "Developed", "\(DarkroomViewModel.formatCrystals(d.developedCrystalsInPatch)) · \(developedPercent(d))%")
                            ProgressView(value: Double(developedPercent(d)), total: 100)
                                .progressViewStyle(.linear)
                                .tint(DarkroomTheme.amber)
                                .controlSize(.small)
                            statRow("Rendered", DarkroomViewModel.formatCrystals(UInt64(d.instanceCount)))
                            statRow("Grain habit", d.grainHabit.rawValue.capitalized)
                            statRow("Backing", d.hasRemjet ? "Carbon remjet" : (d.halationStrength.x > 0.12 ? "Remjet removed" : "Anti-halation dye"))
                            statRow("Red halation", String(format: "%.0f%%", d.halationStrength.x * 100.0))
                            statRow("Extract", DarkroomViewModel.formatMs(d.gpuMilliseconds) + " GPU")
                        }
                    }
                }
            }
            .padding(10)
        }
    }

    private var isDensePatch: Bool {
        guard let d = model.microscope3DData else { return false }
        return d.wasCapped || d.totalCrystalsInPatch > 90_000
    }

    private var sizeCaption: String {
        if let d = model.microscope3DData, d.wasCapped {
            return "Showing \(DarkroomViewModel.formatCrystals(UInt64(d.instanceCount))) of \(DarkroomViewModel.formatCrystals(d.totalCrystalsInPatch)) so orbiting stays smooth."
        }
        if let d = model.microscope3DData, isDensePatch {
            return "\(DarkroomViewModel.formatCrystals(d.totalCrystalsInPatch)): a smaller patch orbits more smoothly."
        }
        return "15–80 µm. Smaller patches orbit more smoothly."
    }

    private func statRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(DarkroomTheme.secondaryText)
            Spacer()
            Text(value)
                .monospacedDigit()
        }
        .font(InspectorStyle.labelFont)
    }

    private func developedPercent(_ d: Microscope3DData) -> Int {
        guard d.totalCrystalsInPatch > 0 else { return 0 }
        return Int((Double(d.developedCrystalsInPatch) / Double(d.totalCrystalsInPatch) * 100.0).rounded())
    }
}

/// Bottom-left thumbnail of the active frame with the sampled patch marked; click or drag to move the reticle.
private struct CutawayFrameLocator: View {
    @Bindable var model: DarkroomViewModel

    /// Where the patch is on the thumbnail, which shows the cropped picture.
    private var marker: SIMD2<Float> {
        model.cropMapping?.pictureUV(ofSourceUV: model.microscopeCenter) ?? model.microscopeCenter
    }

    var body: some View {
        if let id = model.activeFrameID, let thumb = model.thumbnails.image(id) {
            VStack(alignment: .leading, spacing: 5) {
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        Image(decorative: thumb, scale: 1)
                            .resizable()
                            .frame(width: geo.size.width, height: geo.size.height)
                        Rectangle()
                            .stroke(Color.black.opacity(0.7), lineWidth: 3)
                            .overlay(Rectangle().stroke(DarkroomTheme.amber, lineWidth: 1.5))
                            .frame(width: 10, height: 10)
                            .position(
                                x: CGFloat(marker.x) * geo.size.width,
                                y: CGFloat(marker.y) * geo.size.height
                            )
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { v in
                                // The thumbnail shows the cropped picture; the microscope looks at the whole film.
                                let picture = SIMD2<Float>(
                                    Float(v.location.x / max(geo.size.width, 1)),
                                    Float(v.location.y / max(geo.size.height, 1))
                                )
                                let frame = model.cropMapping?.sourceUV(ofPictureUV: picture) ?? picture
                                model.setMicroscopePoint(normX: frame.x, normY: frame.y)
                            }
                    )
                }
                .aspectRatio(CGFloat(thumb.width) / CGFloat(thumb.height), contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8))

                HStack {
                    Text("Click to move patch")
                    Spacer()
                    Text(String(format: "%.0f%%, %.0f%%", marker.x * 100, marker.y * 100))
                        .monospacedDigit()
                }
                .font(.system(size: 10))
                .foregroundStyle(DarkroomTheme.secondaryText)
            }
            .frame(width: 168)
            .padding(8)
            .floatingBackground(RoundedRectangle(cornerRadius: 16))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Frame locator: click to move the sampled patch")
        }
    }
}

// MARK: - Dedicated NSWindow Controller (Zero-Overhead Lifecycle Management)

@MainActor
final class Microscope3DWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let onClose: () -> Void

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
    }

    func show(model: DarkroomViewModel) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let hosting = NSHostingController(rootView: Microscope3DWindowView(model: model))
        // Let the SwiftUI view's .toolbar / .navigationTitle drive this AppKit window's unified toolbar.
        hosting.sceneBridgingOptions = [.toolbars, .title]
        let win = NSWindow(contentViewController: hosting)
        win.toolbarStyle = .unified
        win.title = "Latent — 3D Emulsion Cutaway"
        win.setContentSize(NSSize(width: 1040, height: 660))
        win.minSize = NSSize(width: 880, height: 560)
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = NSColor(red: 0.055, green: 0.058, blue: 0.072, alpha: 1.0)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        win.makeKeyAndOrderFront(nil)
        self.window = win
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        onClose()
    }
}

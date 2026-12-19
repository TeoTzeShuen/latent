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

private struct CrystalMeshVertex {
    var pos: SIMD4<Float>
    var normal: SIMD4<Float>
}

private struct SlabVertex {
    var pos: SIMD4<Float>
    var normal: SIMD4<Float>
    var color: SIMD4<Float>
}

private struct LineVertex {
    var posAndPhase: SIMD4<Float>
    var color: SIMD4<Float>
}

private struct Scene3DUniforms {
    var viewProj: simd_float4x4
    var cameraPos: SIMD4<Float>
    var cameraRight: SIMD4<Float>
    var cameraUp: SIMD4<Float>
    var layerMinY: SIMD4<Float>
    var layerMaxY: SIMD4<Float>
    var backingY: SIMD4<Float>
    var halation: SIMD4<Float>
    var fovUm: Float
    var crystalScale: Float
    var cloudOpacity: Float
    var isBW: UInt32
    var stage: UInt32
    var showUndeveloped: UInt32
    var hasRemjet: UInt32
    var rayGridRes: UInt32
}

private struct LayerStackLayout {
    var backMinY: Float
    var backMaxY: Float
    var baseMinY: Float
    var baseMaxY: Float
    var redMinY: Float      // Also used for single B&W emulsion slab
    var redMaxY: Float
    var greenMinY: Float
    var greenMaxY: Float
    var yFilterMinY: Float
    var yFilterMaxY: Float
    var blueMinY: Float
    var blueMaxY: Float
    var totalTopY: Float
    var totalBottomY: Float

    static func compute(isBW: Bool, explode: Float, fovUm: Float) -> LayerStackLayout {
        // Keep a tiny 0.08 um physical clearance even at 0% explode so adjacent slab faces
        // (especially Carbon Remjet top vs Celluloid Base bottom) are never coplanar / Z-fighting.
        let minSep: Float = 0.08
        let gap = minSep + explode * max(fovUm * 0.14, 4.2)
        let backH: Float = 2.0
        let baseH: Float = 7.4

        if isBW {
            let emulH: Float = 12.0
            let backMin: Float = 0.0
            let backMax = backMin + backH
            let baseMin = backMax + gap
            let baseMax = baseMin + baseH
            let emulMin = baseMax + gap
            let emulMax = emulMin + emulH
            let center = 0.5 * (backMin + emulMax)

            return LayerStackLayout(
                backMinY: backMin - center, backMaxY: backMax - center,
                baseMinY: baseMin - center, baseMaxY: baseMax - center,
                redMinY: emulMin - center, redMaxY: emulMax - center,
                greenMinY: emulMin - center, greenMaxY: emulMax - center,
                yFilterMinY: emulMax - center, yFilterMaxY: emulMax - center,
                blueMinY: emulMin - center, blueMaxY: emulMax - center,
                totalTopY: emulMax - center, totalBottomY: backMin - center
            )
        } else {
            let layerH: Float = 4.6
            let yFiltH: Float = 0.7
            let backMin: Float = 0.0
            let backMax = backMin + backH
            let baseMin = backMax + gap
            let baseMax = baseMin + baseH
            let redMin = baseMax + gap
            let redMax = redMin + layerH
            let greenMin = redMax + gap
            let greenMax = greenMin + layerH
            let yFiltMin = greenMax + gap * 0.55
            let yFiltMax = yFiltMin + yFiltH
            let blueMin = yFiltMax + gap * 0.55
            let blueMax = blueMin + layerH
            let center = 0.5 * (backMin + blueMax)

            return LayerStackLayout(
                backMinY: backMin - center, backMaxY: backMax - center,
                baseMinY: baseMin - center, baseMaxY: baseMax - center,
                redMinY: redMin - center, redMaxY: redMax - center,
                greenMinY: greenMin - center, greenMaxY: greenMax - center,
                yFilterMinY: yFiltMin - center, yFilterMaxY: yFiltMax - center,
                blueMinY: blueMin - center, blueMaxY: blueMax - center,
                totalTopY: blueMax - center, totalBottomY: backMin - center
            )
        }
    }
}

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

            buildHexCrystalMesh(device: context.device)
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
        guard let device = metalContext?.device else { return }
        // The MSAA color is resolved into the drawable and depth is discarded at the end of the pass,
        // so on Apple GPUs both can live in tile memory only.
        let transientStorage: MTLStorageMode = device.supportsFamily(.apple1) ? .memoryless : .private
        let colorDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        colorDesc.textureType = .type2DMultisample
        colorDesc.sampleCount = msaaSampleCount
        colorDesc.storageMode = transientStorage
        colorDesc.usage = .renderTarget
        msaaColorTex = device.makeTexture(descriptor: colorDesc)

        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float,
            width: width,
            height: height,
            mipmapped: false
        )
        depthDesc.textureType = .type2DMultisample
        depthDesc.sampleCount = msaaSampleCount
        depthDesc.storageMode = transientStorage
        depthDesc.usage = .renderTarget
        depthTex = device.makeTexture(descriptor: depthDesc)
    }

    // MARK: - Procedural Faceted Hexagonal Tabular Crystal Mesh (AgBr/AgI T-Grain)

    private func buildHexCrystalMesh(device: MTLDevice) {
        var verts: [CrystalMeshVertex] = []
        let sides = 6
        let halfH: Float = 0.55
        let topR: Float = 0.86
        let midR: Float = 1.0

        func ring(_ r: Float, _ y: Float, _ i: Int) -> SIMD3<Float> {
            let a = (Float(i % sides) / Float(sides)) * 2.0 * .pi
            return SIMD3<Float>(cos(a) * r, y, sin(a) * r)
        }

        func appendTri(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) {
            let n = simd_normalize(simd_cross(b - a, c - a))
            let n4 = SIMD4<Float>(n.x, n.y, n.z, 0)
            verts.append(CrystalMeshVertex(pos: SIMD4<Float>(a.x, a.y, a.z, 1), normal: n4))
            verts.append(CrystalMeshVertex(pos: SIMD4<Float>(b.x, b.y, b.z, 1), normal: n4))
            verts.append(CrystalMeshVertex(pos: SIMD4<Float>(c.x, c.y, c.z, 1), normal: n4))
        }

        let topCenter = SIMD3<Float>(0, halfH, 0)
        let botCenter = SIMD3<Float>(0, -halfH, 0)

        for i in 0..<sides {
            let t0 = ring(topR, halfH, i)
            let t1 = ring(topR, halfH, i + 1)
            let m0 = ring(midR, 0.0, i)
            let m1 = ring(midR, 0.0, i + 1)
            let b0 = ring(topR, -halfH, i)
            let b1 = ring(topR, -halfH, i + 1)

            // Top cap
            appendTri(topCenter, t1, t0)
            // Upper bevel
            appendTri(t0, t1, m1)
            appendTri(t0, m1, m0)
            // Lower bevel
            appendTri(m0, m1, b1)
            appendTri(m0, b1, b0)
            // Bottom cap
            appendTri(botCenter, b0, b1)
        }

        crystalMeshVertexCount = verts.count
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
    ) -> (opaqueBack: [SlabVertex], translucent: [SlabVertex], edges: [LineVertex]) {
        var opaqueBack: [SlabVertex] = []
        var translucent: [SlabVertex] = []
        var edges: [LineVertex] = []

        func appendBox(
            minY: Float,
            maxY: Float,
            color: SIMD4<Float>,
            edgeColor: SIMD4<Float>,
            into target: inout [SlabVertex]
        ) {
            let h = halfFov
            let p000 = SIMD3<Float>(-h, minY, -h)
            let p100 = SIMD3<Float>( h, minY, -h)
            let p101 = SIMD3<Float>( h, minY,  h)
            let p001 = SIMD3<Float>(-h, minY,  h)
            let p010 = SIMD3<Float>(-h, maxY, -h)
            let p110 = SIMD3<Float>( h, maxY, -h)
            let p111 = SIMD3<Float>( h, maxY,  h)
            let p011 = SIMD3<Float>(-h, maxY,  h)

            func quad(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ d: SIMD3<Float>, _ n: SIMD3<Float>) {
                let n4 = SIMD4<Float>(n.x, n.y, n.z, 0)
                target.append(SlabVertex(pos: SIMD4<Float>(a, 1), normal: n4, color: color))
                target.append(SlabVertex(pos: SIMD4<Float>(b, 1), normal: n4, color: color))
                target.append(SlabVertex(pos: SIMD4<Float>(c, 1), normal: n4, color: color))
                target.append(SlabVertex(pos: SIMD4<Float>(a, 1), normal: n4, color: color))
                target.append(SlabVertex(pos: SIMD4<Float>(c, 1), normal: n4, color: color))
                target.append(SlabVertex(pos: SIMD4<Float>(d, 1), normal: n4, color: color))
            }

            quad(p010, p110, p111, p011, SIMD3<Float>(0, 1, 0))   // Top
            quad(p001, p101, p100, p000, SIMD3<Float>(0, -1, 0))  // Bottom
            quad(p001, p011, p111, p101, SIMD3<Float>(0, 0, 1))   // Front (+Z)
            quad(p100, p110, p010, p000, SIMD3<Float>(0, 0, -1))  // Back (-Z)
            quad(p101, p111, p110, p100, SIMD3<Float>(1, 0, 0))   // Right (+X)
            quad(p000, p010, p011, p001, SIMD3<Float>(-1, 0, 0))  // Left (-X)

            func seg(_ a: SIMD3<Float>, _ b: SIMD3<Float>) {
                edges.append(LineVertex(posAndPhase: SIMD4<Float>(a, -1.0), color: edgeColor))
                edges.append(LineVertex(posAndPhase: SIMD4<Float>(b, -1.0), color: edgeColor))
            }
            // Bottom ring
            seg(p000, p100); seg(p100, p101); seg(p101, p001); seg(p001, p000)
            // Top ring
            seg(p010, p110); seg(p110, p111); seg(p111, p011); seg(p011, p010)
            // Verticals
            seg(p000, p010); seg(p100, p110); seg(p101, p111); seg(p001, p011)
        }

        // 1. Back Coat / Remjet / Anti-Halation Backing
        if hasRemjet {
            // Opaque matte carbon remjet (Vision3 500T)
            appendBox(
                minY: layout.backMinY, maxY: layout.backMaxY,
                color: SIMD4<Float>(0.11, 0.115, 0.125, 1.0),
                edgeColor: SIMD4<Float>(0.42, 0.44, 0.48, 0.72),
                into: &opaqueBack
            )
        } else if !isBW && halationR > 0.12 {
            // Remjet-removed bare back surface (Liminal 640T) — faint amber outline showing light leaks/reflects
            appendBox(
                minY: layout.backMinY, maxY: layout.backMaxY,
                color: SIMD4<Float>(0.34, 0.16, 0.12, 0.14),
                edgeColor: SIMD4<Float>(0.96, 0.42, 0.25, 0.65),
                into: &translucent
            )
        } else {
            // Standard C-41 / B&W anti-halation protective back coat
            appendBox(
                minY: layout.backMinY, maxY: layout.backMaxY,
                color: SIMD4<Float>(0.22, 0.20, 0.20, 1.0),
                edgeColor: SIMD4<Float>(0.50, 0.48, 0.48, 0.65),
                into: &opaqueBack
            )
        }

        // 2. Celluloid / Acetate Base (translucent smoky blue-amber glass)
        let baseCol = isBW
            ? SIMD4<Float>(0.36, 0.39, 0.44, 0.20)
            : SIMD4<Float>(0.44, 0.33, 0.24, 0.20)
        appendBox(
            minY: layout.baseMinY, maxY: layout.baseMaxY,
            color: baseCol,
            edgeColor: SIMD4<Float>(0.72, 0.74, 0.78, 0.48),
            into: &translucent
        )

        // 3. Emulsion Gelatin Layers
        if isBW {
            appendBox(
                minY: layout.redMinY, maxY: layout.redMaxY,
                color: SIMD4<Float>(0.62, 0.65, 0.70, 0.10),
                edgeColor: SIMD4<Float>(0.85, 0.88, 0.92, 0.52),
                into: &translucent
            )
        } else {
            // Red-sensitive (bottom emulsion)
            appendBox(
                minY: layout.redMinY, maxY: layout.redMaxY,
                color: SIMD4<Float>(0.85, 0.22, 0.22, 0.08),
                edgeColor: SIMD4<Float>(0.95, 0.36, 0.32, 0.56),
                into: &translucent
            )
            // Green-sensitive (middle emulsion)
            appendBox(
                minY: layout.greenMinY, maxY: layout.greenMaxY,
                color: SIMD4<Float>(0.22, 0.82, 0.38, 0.08),
                edgeColor: SIMD4<Float>(0.34, 0.90, 0.48, 0.56),
                into: &translucent
            )
            // Yellow Filter membrane
            appendBox(
                minY: layout.yFilterMinY, maxY: layout.yFilterMaxY,
                color: SIMD4<Float>(0.98, 0.80, 0.16, 0.20),
                edgeColor: SIMD4<Float>(1.0, 0.84, 0.26, 0.62),
                into: &translucent
            )
            // Blue-sensitive (top emulsion)
            appendBox(
                minY: layout.blueMinY, maxY: layout.blueMaxY,
                color: SIMD4<Float>(0.24, 0.54, 0.98, 0.08),
                edgeColor: SIMD4<Float>(0.38, 0.68, 1.0, 0.58),
                into: &translucent
            )
        }

        // 4. Photo "Up / North" (-Z) orientation edge highlight & 3D chevron pointer at top of emulsion
        let yTop = layout.totalTopY
        let arrowGap = max(halfFov * 0.09, 1.3)
        let arrowLen = max(halfFov * 0.22, 3.2)
        let arrowHalfW = arrowLen * 0.56
        let zBase = -halfFov - arrowGap
        let zTip = zBase - arrowLen

        let pTip = SIMD3<Float>(0, yTop, zTip)
        let pLeft = SIMD3<Float>(-arrowHalfW, yTop, zBase)
        let pRight = SIMD3<Float>(arrowHalfW, yTop, zBase)
        let amberFill = SIMD4<Float>(0.96, 0.68, 0.25, 0.88)
        let amberEdge = SIMD4<Float>(1.0, 0.78, 0.34, 0.96)
        let upN = SIMD4<Float>(0, 1, 0, 0)

        translucent.append(SlabVertex(pos: SIMD4<Float>(pTip, 1), normal: upN, color: amberFill))
        translucent.append(SlabVertex(pos: SIMD4<Float>(pRight, 1), normal: upN, color: amberFill))
        translucent.append(SlabVertex(pos: SIMD4<Float>(pLeft, 1), normal: upN, color: amberFill))

        // Chevron wireframe + bright amber highlight along the -Z top edge of the film cutaway
        edges.append(LineVertex(posAndPhase: SIMD4<Float>(pTip, -1.0), color: amberEdge))
        edges.append(LineVertex(posAndPhase: SIMD4<Float>(pLeft, -1.0), color: amberEdge))
        edges.append(LineVertex(posAndPhase: SIMD4<Float>(pLeft, -1.0), color: amberEdge))
        edges.append(LineVertex(posAndPhase: SIMD4<Float>(pRight, -1.0), color: amberEdge))
        edges.append(LineVertex(posAndPhase: SIMD4<Float>(pRight, -1.0), color: amberEdge))
        edges.append(LineVertex(posAndPhase: SIMD4<Float>(pTip, -1.0), color: amberEdge))
        edges.append(LineVertex(posAndPhase: SIMD4<Float>(-halfFov, yTop, -halfFov, -1.0), color: amberEdge))
        edges.append(LineVertex(posAndPhase: SIMD4<Float>( halfFov, yTop, -halfFov, -1.0), color: amberEdge))

        return (opaqueBack, translucent, edges)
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

        guard showLabels, w > 120, h > 120 else {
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
            let lx = min(w - boxW - rightMargin, max(item.anchor.x + 26.0, w * 0.68))
            let ly = min(max(item.labelY - boxH * 0.5, 42.0), h - boxH - 42.0)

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
        guard let context = metalContext,
              let metalLayer,
              let crystalPSO, let cloudPSO, let slabPSO, let linePSO, let rayPSO,
              let depthWriteState, let depthReadOnlyState,
              let crystalMeshBuffer,
              bounds.width > 1,
              bounds.height > 1 else {
            return
        }

        updateDrawableSize()
        guard let drawable = metalLayer.nextDrawable() else { return }

        let texW = drawable.texture.width
        let texH = drawable.texture.height
        if msaaColorTex?.width != texW || msaaColorTex?.height != texH
            || depthTex?.width != texW || depthTex?.height != texH {
            rebuildAttachments(width: texW, height: texH)
        }
        guard let msaaColorTex, let depthTex else { return }

        let drawW = max(1.0, Float(texW))
        let drawH = max(1.0, Float(texH))
        let aspect = drawW / drawH

        guard let cmdBuf = context.commandQueue.makeCommandBuffer() else { return }

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = msaaColorTex
        rp.colorAttachments[0].resolveTexture = drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].storeAction = .multisampleResolve
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0.055, green: 0.058, blue: 0.072, alpha: 1.0)
        rp.depthAttachment.texture = depthTex
        rp.depthAttachment.loadAction = .clear
        rp.depthAttachment.storeAction = .dontCare
        rp.depthAttachment.clearDepth = 1.0

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rp) else { return }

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
            let viewProj = proj * view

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
                rayGridRes: UInt32(data.rayGridRes)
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
            // in the color Developed stage without showUndeveloped.
            let drawDeveloped = data.developedInstanceCount > 0
                && !(!data.isBW && stage == .developed && !showUndeveloped)
            let drawUndeveloped = data.undevelopedInstanceCount > 0 && showUndeveloped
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
            labelCacheKey = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            leaderShapeLayer.path = nil
            for tl in labelLayers { tl.isHidden = true }
            CATransaction.commit()
        }

        enc.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    // MARK: - Orbit & Zoom Input

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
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
        let delta = Float(event.scrollingDeltaY)
        let factor: Float = event.hasPreciseScrollingDeltas ? expf(delta * 0.004) : expf(delta * 0.06)
        zoomFactor = min(max(zoomFactor / factor, 0.38), 2.8)
        renderFrame()
    }

    override func magnify(with event: NSEvent) {
        let factor = Float(1.0 + event.magnification)
        if factor > 0.05 {
            zoomFactor = min(max(zoomFactor / factor, 0.38), 2.8)
            renderFrame()
        }
    }

    // MARK: - Matrix Helpers (Metal Z in [0, 1])

    private func makeLookAtMatrix(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let z = simd_normalize(eye - target)
        let x = simd_normalize(simd_cross(up, z))
        let y = simd_cross(z, x)
        return simd_float4x4(
            SIMD4<Float>(x.x, y.x, z.x, 0),
            SIMD4<Float>(x.y, y.y, z.y, 0),
            SIMD4<Float>(x.z, y.z, z.z, 0),
            SIMD4<Float>(-simd_dot(x, eye), -simd_dot(y, eye), -simd_dot(z, eye), 1)
        )
    }

    private func makePerspectiveMatrix(fovYRadians: Float, aspect: Float, nearZ: Float, farZ: Float) -> simd_float4x4 {
        let ys = 1.0 / tanf(fovYRadians * 0.5)
        let xs = ys / max(aspect, 0.01)
        let zs = farZ / (nearZ - farZ)
        return simd_float4x4(
            SIMD4<Float>(xs, 0, 0, 0),
            SIMD4<Float>(0, ys, 0, 0),
            SIMD4<Float>(0, 0, zs, -1),
            SIMD4<Float>(0, 0, nearZ * zs, 0)
        )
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
    let presetNonce: Int
    let activePreset: Microscope3DCameraPreset

    final class Coordinator {
        var lastPresetNonce: Int = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context ctx: Context) -> Microscope3DNSView {
        let view = Microscope3DNSView(frame: .zero)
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
        nsView.updateAnimationTimer()

        if ctx.coordinator.lastPresetNonce != presetNonce {
            ctx.coordinator.lastPresetNonce = presetNonce
            nsView.applyPreset(activePreset)
        } else {
            nsView.renderFrame()
        }
    }
}

// MARK: - Dedicated 3D Emulsion Cutaway Window View

struct Microscope3DWindowView: View {
    @Bindable var model: DarkroomViewModel

    private static let amber = Color(red: 0.95, green: 0.67, blue: 0.25)
    private static let panelBg = Color(red: 0.095, green: 0.098, blue: 0.112)
    private static let cardBg = Color(red: 0.14, green: 0.145, blue: 0.165)

    private var isDensePatch: Bool {
        guard let d = model.microscope3DData else { return false }
        return d.wasCapped || d.totalCrystalsInPatch > 90_000
    }

    var body: some View {
        HStack(spacing: 0) {
            // Left: Full-bleed 3D Metal Cutaway Canvas
            ZStack {
                Microscope3DCanvasRepresentable(
                    context: model.metalContext,
                    data: model.microscope3DData,
                    stage: model.microscope3DStage,
                    explode: model.microscope3DExplode,
                    showRays: model.microscope3DShowRays,
                    showUndeveloped: model.microscope3DShowUndeveloped,
                    showLabels: model.microscope3DShowLabels,
                    presetNonce: model.microscope3DCameraPresetNonce,
                    activePreset: model.microscope3DCameraPreset
                )

                // Top-left live header overlay
                VStack {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Image(systemName: "cube.transparent.fill")
                                    .foregroundStyle(Self.amber)
                                Text(model.microscope3DData?.stockName ?? model.activeStockName)
                                    .font(.system(size: 13, weight: .semibold))
                                if model.isRenderingMicroscope3D {
                                    ProgressView().controlSize(.mini)
                                }
                            }
                            Text(String(format: "%.0f × %.0f µm cutaway at reticle (%.1f%%, %.1f%%)",
                                        model.microscope3DFovUm, model.microscope3DFovUm,
                                        model.microscopeCenter.x * 100, model.microscopeCenter.y * 100))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))

                        Spacer()
                    }
                    Spacer()

                    // Bottom-left interaction hint & density warning
                    HStack(alignment: .bottom) {
                        if let d = model.microscope3DData, isDensePatch {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(Self.amber)
                                if d.wasCapped {
                                    Text("Capped at \(DarkroomViewModel.formatCrystals(UInt64(d.instanceCount))) of \(DarkroomViewModel.formatCrystals(d.totalCrystalsInPatch)) crystals for smooth 3D playback")
                                } else {
                                    Text("High crystal density (\(DarkroomViewModel.formatCrystals(d.totalCrystalsInPatch))) — reduce patch size for faster orbiting")
                                }
                            }
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 7))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .strokeBorder(Self.amber.opacity(0.55), lineWidth: 1)
                            )
                        } else {
                            Text("Drag to orbit • Scroll / pinch to zoom • Double-click to reset • Move reticle in main window")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
                        }
                        Spacer()
                    }
                }
                .padding(14)
                .allowsHitTesting(false)
            }

            Divider().overlay(Color.white.opacity(0.08))

            // Right: Compact 3D Cutaway Controls
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Experimental / GPU budget notice
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: "cpu")
                            .font(.system(size: 11))
                            .foregroundStyle(Self.amber)
                            .padding(.top, 1)
                        Text("Real-time 3D crystal suspension is restricted to a micro-patch (15–80 µm) to keep GPU frame times interactive.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(9)
                    .background(Self.cardBg, in: RoundedRectangle(cornerRadius: 8))

                    // Chemical Stage
                    VStack(alignment: .leading, spacing: 6) {
                        Text("EMULSION STAGE")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Picker("Stage", selection: $model.microscope3DStage) {
                            ForEach(Microscope3DStage.allCases) { st in
                                Text(st.title).tag(st)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }

                    // Patch Size
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Patch Size")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.0f µm (%.3f mm)", model.microscope3DFovUm, model.microscope3DFovUm / 1000.0))
                                .font(.system(size: 11, design: .monospaced))
                        }
                        Slider(value: $model.microscope3DFovUm, in: 15.0...80.0, step: 1.0)
                            .tint(Self.amber)
                    }

                    // Explode Layers
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Explode Layers")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.0f%%", model.microscope3DExplode * 100.0))
                                .font(.system(size: 11, design: .monospaced))
                        }
                        Slider(value: $model.microscope3DExplode, in: 0.0...1.0, step: 0.01)
                            .tint(Self.amber)
                    }

                    // Display Toggles
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Halation Light Rays", isOn: $model.microscope3DShowRays)
                        Toggle("Show Undeveloped AgX", isOn: $model.microscope3DShowUndeveloped)
                        Toggle("Layer Callouts", isOn: $model.microscope3DShowLabels)
                    }
                    .font(.system(size: 12))
                    .toggleStyle(.switch)
                    .controlSize(.small)

                    // Camera Presets
                    VStack(alignment: .leading, spacing: 6) {
                        Text("CAMERA ANGLE")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            ForEach(Microscope3DCameraPreset.allCases) { preset in
                                Button(preset.rawValue) {
                                    model.set3DCameraPreset(preset)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }

                    // Live Physics Telemetry
                    if let d = model.microscope3DData {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("PATCH TELEMETRY")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.bottom, 2)
                            telemetryRow("Physical Crystals", DarkroomViewModel.formatCrystals(d.totalCrystalsInPatch))
                            telemetryRow("Developed", "\(DarkroomViewModel.formatCrystals(d.developedCrystalsInPatch)) (\(developedPercent(d))%)")
                            telemetryRow("Rendered 3D", DarkroomViewModel.formatCrystals(UInt64(d.instanceCount)))
                            telemetryRow("Backing", d.hasRemjet ? "Carbon Remjet" : (d.halationStrength.x > 0.12 ? "Remjet Removed" : "Anti-Halation Dye"))
                            telemetryRow("Red Halation", String(format: "%.0f%%", d.halationStrength.x * 100.0))
                            telemetryRow("Extract GPU", DarkroomViewModel.formatMs(d.gpuMilliseconds))
                        }
                        .padding(10)
                        .background(Self.cardBg, in: RoundedRectangle(cornerRadius: 8))
                    }

                    Spacer()
                }
                .padding(14)
            }
            .frame(width: 268)
            .background(Self.panelBg)
        }
        .frame(minWidth: 880, minHeight: 560)
        .preferredColorScheme(.dark)
    }

    private func telemetryRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 11, design: .monospaced))
        }
    }

    private func developedPercent(_ d: Microscope3DData) -> Int {
        guard d.totalCrystalsInPatch > 0 else { return 0 }
        return Int((Double(d.developedCrystalsInPatch) / Double(d.totalCrystalsInPatch) * 100.0).rounded())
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
        let win = NSWindow(contentViewController: hosting)
        win.title = "Latent — 3D Emulsion Cutaway"
        win.setContentSize(NSSize(width: 1040, height: 660))
        win.minSize = NSSize(width: 880, height: 560)
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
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

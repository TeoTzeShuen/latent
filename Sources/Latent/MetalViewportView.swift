import AppKit
import FilmSimCore
import Metal
import QuartzCore
import SwiftUI
import simd

struct SendableTexture: @unchecked Sendable {
    let texture: MTLTexture
}

enum CompareMode: String, CaseIterable, Identifiable, Sendable {
    case after = "Film"
    case split = "Split"
    case before = "Raw"

    var id: String { rawValue }

    var shaderCode: UInt32 {
        switch self {
        case .after: return 0
        case .before: return 1
        case .split: return 2
        }
    }
}

struct ViewportTransform: Equatable, Sendable {
    var zoom: Float = 1.0
    var pan: SIMD2<Float> = .zero
}

private struct DisplayBlitUniforms {
    var viewportSize: SIMD2<Float>
    var imageSize: SIMD2<Float>
    var pan: SIMD2<Float>
    var zoom: Float
    var splitX: Float
    var beforeGain: Float
    var compareMode: UInt32
    var nearestFilter: UInt32
    var hasBefore: UInt32
}

/// Hardware-accelerated Display P3 / EDR `CAMetalLayer` viewport with zero-copy texture presentation,
/// native pan/zoom, split-compare dragging, and Grain Microscope reticle picking.
final class MetalCanvasNSView: NSView {
    private var metalContext: MetalContext?
    private var renderPSO: MTLRenderPipelineState?

    private var afterTexture: MTLTexture?
    private var beforeTexture: MTLTexture?
    private var transform: ViewportTransform = ViewportTransform()
    private var compareMode: CompareMode = .after
    private var splitX: Float = 0.5
    private var beforeGain: Float = 1.0
    private var nearestFilter: Bool = false
    private var interactionEnabled: Bool = true

    // Grain Microscope overlay reticle state
    private var microscopeActive: Bool = false
    private var microscopeCenter: SIMD2<Float> = SIMD2<Float>(0.5, 0.5)
    private var microscopeFovFraction: SIMD2<Float> = SIMD2<Float>(0.01, 0.01)

    var onTransformChange: ((ViewportTransform) -> Void)?
    var onSplitXChange: ((Float) -> Void)?
    var onMicroscopePoint: ((Float, Float) -> Void)?
    var onViewportSizeChange: ((CGSize) -> Void)?

    private enum DragKind {
        case none
        case pan
        case split
        case microscope
    }

    private var activeDrag: DragKind = .none
    private var lastDragPoint: CGPoint = .zero
    private let reticleLayer = CAShapeLayer()
    private let crosshairLayer = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        configureReticleLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func makeBackingLayer() -> CALayer {
        let metalLayer = CAMetalLayer()
        metalLayer.pixelFormat = .rgba16Float
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        metalLayer.wantsExtendedDynamicRangeContent = true
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        return metalLayer
    }

    private var metalLayer: CAMetalLayer? {
        layer as? CAMetalLayer
    }

    func configure(context: MetalContext) {
        guard metalContext == nil else { return }
        self.metalContext = context
        if let ml = metalLayer {
            ml.device = context.device
            ml.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        }
        self.renderPSO = try? context.makeRenderPipeline(
            vertexFunction: "display_blit_vertex",
            fragmentFunction: "display_blit_fragment",
            colorPixelFormat: .rgba16Float
        )
        needsRedraw()
    }

    private func configureReticleLayers() {
        reticleLayer.fillColor = NSColor(calibratedRed: 0.96, green: 0.68, blue: 0.25, alpha: 0.14).cgColor
        reticleLayer.strokeColor = NSColor(calibratedRed: 0.98, green: 0.72, blue: 0.28, alpha: 0.95).cgColor
        reticleLayer.lineWidth = 1.5
        reticleLayer.isHidden = true

        crosshairLayer.fillColor = nil
        crosshairLayer.strokeColor = NSColor(calibratedRed: 0.98, green: 0.72, blue: 0.28, alpha: 0.75).cgColor
        crosshairLayer.lineWidth = 1.0
        crosshairLayer.isHidden = true

        layer?.addSublayer(reticleLayer)
        layer?.addSublayer(crosshairLayer)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        needsRedraw()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let sizeChanged = newSize != frame.size
        super.setFrameSize(newSize)
        updateDrawableSize()
        if sizeChanged {
            // Report asynchronously so SwiftUI state isn't mutated during AppKit layout.
            DispatchQueue.main.async { [weak self] in
                self?.onViewportSizeChange?(newSize)
            }
        }
        needsRedraw()
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
        needsRedraw()
    }

    private func updateDrawableSize() {
        guard let ml = metalLayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        ml.contentsScale = scale
        let w = max(1, Int((bounds.width * scale).rounded()))
        let h = max(1, Int((bounds.height * scale).rounded()))
        if Int(ml.drawableSize.width) != w || Int(ml.drawableSize.height) != h {
            ml.drawableSize = CGSize(width: w, height: h)
        }
    }

    func batchUpdate(
        afterTexture: MTLTexture?,
        beforeTexture: MTLTexture?,
        transform: ViewportTransform,
        compareMode: CompareMode,
        splitX: Float,
        beforeGain: Float,
        nearestFilter: Bool,
        interactionEnabled: Bool,
        microscopeActive: Bool,
        microscopeCenter: SIMD2<Float>,
        microscopeFovFraction: SIMD2<Float>
    ) {
        let renderChanged =
            (self.afterTexture !== afterTexture) ||
            (self.beforeTexture !== beforeTexture) ||
            (self.transform != transform) ||
            (self.compareMode != compareMode) ||
            (self.splitX != splitX) ||
            (self.beforeGain != beforeGain) ||
            (self.nearestFilter != nearestFilter)

        let reticleChanged =
            (self.afterTexture !== afterTexture) ||
            (self.transform != transform) ||
            (self.interactionEnabled != interactionEnabled) ||
            (self.microscopeActive != microscopeActive) ||
            (self.microscopeCenter != microscopeCenter) ||
            (self.microscopeFovFraction != microscopeFovFraction)

        self.afterTexture = afterTexture
        self.beforeTexture = beforeTexture
        self.transform = transform
        self.compareMode = compareMode
        self.splitX = splitX
        self.beforeGain = beforeGain
        self.nearestFilter = nearestFilter
        self.interactionEnabled = interactionEnabled
        self.microscopeActive = microscopeActive
        self.microscopeCenter = microscopeCenter
        self.microscopeFovFraction = microscopeFovFraction

        if renderChanged {
            needsRedraw()
        } else if reticleChanged {
            updateReticleLayer()
        }
    }

    func needsRedraw() {
        updateReticleLayer()
        drawNow()
    }

    private func drawNow() {
        guard let ctx = metalContext,
              let pso = renderPSO,
              let ml = metalLayer,
              let tex = afterTexture,
              bounds.width > 1,
              bounds.height > 1 else {
            return
        }

        updateDrawableSize()
        guard let drawable = ml.nextDrawable(),
              let cmdBuf = ctx.commandQueue.makeCommandBuffer() else {
            return
        }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0.0095, green: 0.0095, blue: 0.0115, alpha: 1.0)

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else {
            return
        }

        var uniforms = DisplayBlitUniforms(
            viewportSize: SIMD2<Float>(Float(drawable.texture.width), Float(drawable.texture.height)),
            imageSize: SIMD2<Float>(Float(tex.width), Float(tex.height)),
            pan: transform.pan,
            zoom: transform.zoom,
            splitX: splitX,
            beforeGain: beforeGain,
            compareMode: compareMode.shaderCode,
            nearestFilter: nearestFilter ? 1 : 0,
            hasBefore: (beforeTexture != nil) ? 1 : 0
        )

        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(tex, index: 0)
        enc.setFragmentTexture(beforeTexture ?? tex, index: 1)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<DisplayBlitUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    // MARK: - Coordinate Mapping (matches DisplayBlit.metal exactly)

    private func fitScale() -> SIMD2<Float> {
        guard let tex = afterTexture, bounds.width > 0, bounds.height > 0 else {
            return SIMD2<Float>(1, 1)
        }
        let vpAspect = Float(bounds.width / bounds.height)
        let imgAspect = Float(tex.width) / Float(max(tex.height, 1))
        return (imgAspect > vpAspect)
            ? SIMD2<Float>(1.0, vpAspect / imgAspect)
            : SIMD2<Float>(imgAspect / vpAspect, 1.0)
    }

    private func viewPointToImageUV(_ pt: CGPoint) -> SIMD2<Float>? {
        guard afterTexture != nil, bounds.width > 0, bounds.height > 0 else { return nil }
        // AppKit y=0 is bottom, Metal UV y=0 is top.
        let vpUV = SIMD2<Float>(
            Float(pt.x / bounds.width),
            Float(1.0 - pt.y / bounds.height)
        )
        let fs = fitScale()
        let centered = (vpUV - SIMD2<Float>(repeating: 0.5)) / (fs * max(transform.zoom, 0.1))
        let imgUV = centered + SIMD2<Float>(repeating: 0.5) - transform.pan
        if imgUV.x < 0 || imgUV.x > 1 || imgUV.y < 0 || imgUV.y > 1 {
            return nil
        }
        return imgUV
    }

    private func imageUVToViewPoint(_ imgUV: SIMD2<Float>) -> CGPoint {
        let fs = fitScale()
        let vpUV = (imgUV + transform.pan - SIMD2<Float>(repeating: 0.5)) * (fs * max(transform.zoom, 0.1)) + SIMD2<Float>(repeating: 0.5)
        return CGPoint(
            x: CGFloat(vpUV.x) * bounds.width,
            y: CGFloat(1.0 - vpUV.y) * bounds.height
        )
    }

    private func updateReticleLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard interactionEnabled, microscopeActive, afterTexture != nil, bounds.width > 1, bounds.height > 1 else {
            reticleLayer.isHidden = true
            crosshairLayer.isHidden = true
            return
        }

        let half = microscopeFovFraction * 0.5
        let p0 = imageUVToViewPoint(SIMD2<Float>(microscopeCenter.x - half.x, microscopeCenter.y - half.y))
        let p1 = imageUVToViewPoint(SIMD2<Float>(microscopeCenter.x + half.x, microscopeCenter.y + half.y))
        let centerPt = imageUVToViewPoint(microscopeCenter)

        let rawW = abs(p1.x - p0.x)
        let rawH = abs(p1.y - p0.y)
        // Enforce minimum visible box size so sub-millimeter FOV stays easy to locate & grab.
        let boxW = max(rawW, 18.0)
        let boxH = max(rawH, 18.0)
        let rect = CGRect(x: centerPt.x - boxW * 0.5, y: centerPt.y - boxH * 0.5, width: boxW, height: boxH)

        reticleLayer.path = CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil)
        reticleLayer.isHidden = false

        let cross = CGMutablePath()
        let arm: CGFloat = 7.0
        cross.move(to: CGPoint(x: rect.minX - arm, y: centerPt.y))
        cross.addLine(to: CGPoint(x: rect.minX, y: centerPt.y))
        cross.move(to: CGPoint(x: rect.maxX, y: centerPt.y))
        cross.addLine(to: CGPoint(x: rect.maxX + arm, y: centerPt.y))
        cross.move(to: CGPoint(x: centerPt.x, y: rect.minY - arm))
        cross.addLine(to: CGPoint(x: centerPt.x, y: rect.minY))
        cross.move(to: CGPoint(x: centerPt.x, y: rect.maxY))
        cross.addLine(to: CGPoint(x: centerPt.x, y: rect.maxY + arm))
        crosshairLayer.path = cross
        crosshairLayer.isHidden = false
    }

    // MARK: - Pointer & Trackpad Interaction

    override var acceptsFirstResponder: Bool { interactionEnabled }

    override func mouseDown(with event: NSEvent) {
        guard interactionEnabled else { return }
        let pt = convert(event.locationInWindow, from: nil)
        lastDragPoint = pt

        if event.clickCount == 2 && !microscopeActive {
            let reset = ViewportTransform(zoom: 1.0, pan: .zero)
            transform = reset
            needsRedraw()
            onTransformChange?(reset)
            return
        }

        if compareMode == .split {
            let splitPx = CGFloat(splitX) * bounds.width
            if abs(pt.x - splitPx) < 16 {
                activeDrag = .split
                return
            }
        }

        if microscopeActive && !event.modifierFlags.contains(.option) {
            if let uv = viewPointToImageUV(pt) {
                activeDrag = .microscope
                onMicroscopePoint?(uv.x, uv.y)
                return
            }
        }

        activeDrag = .pan
    }

    override func mouseDragged(with event: NSEvent) {
        guard interactionEnabled else { return }
        let pt = convert(event.locationInWindow, from: nil)
        defer { lastDragPoint = pt }

        switch activeDrag {
        case .split:
            let nx = Float(min(max(pt.x / max(bounds.width, 1), 0.02), 0.98))
            splitX = nx
            needsRedraw()
            onSplitXChange?(nx)

        case .microscope:
            if let uv = viewPointToImageUV(pt) {
                onMicroscopePoint?(uv.x, uv.y)
            }

        case .pan:
            guard transform.zoom > 1.001, bounds.width > 0, bounds.height > 0 else { return }
            let dx = Float((pt.x - lastDragPoint.x) / bounds.width)
            let dy = Float(-(pt.y - lastDragPoint.y) / bounds.height)
            let fs = fitScale()
            var next = transform
            next.pan.x = clamp(next.pan.x + dx / (fs.x * next.zoom), -0.5, 0.5)
            next.pan.y = clamp(next.pan.y + dy / (fs.y * next.zoom), -0.5, 0.5)
            transform = next
            needsRedraw()
            onTransformChange?(next)

        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        activeDrag = .none
    }

    override func magnify(with event: NSEvent) {
        guard interactionEnabled else { return }
        var next = transform
        next.zoom = clamp(next.zoom * Float(1.0 + event.magnification), 1.0, 12.0)
        if next.zoom <= 1.01 {
            next.zoom = 1.0
            next.pan = .zero
        }
        transform = next
        needsRedraw()
        onTransformChange?(next)
    }

    override func scrollWheel(with event: NSEvent) {
        guard interactionEnabled else { return }
        // Mouse wheel or Option/Cmd + scroll zooms; two-finger trackpad scroll pans when zoomed in.
        let shouldZoom = !event.hasPreciseScrollingDeltas
            || event.modifierFlags.contains(.option)
            || event.modifierFlags.contains(.command)

        if shouldZoom {
            let factor = Float(1.0 + event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.008 : 0.06))
            var next = transform
            next.zoom = clamp(next.zoom * max(factor, 0.5), 1.0, 12.0)
            if next.zoom <= 1.01 {
                next.zoom = 1.0
                next.pan = .zero
            }
            transform = next
            needsRedraw()
            onTransformChange?(next)
        } else if transform.zoom > 1.001, bounds.width > 0, bounds.height > 0 {
            let dx = Float(event.scrollingDeltaX / bounds.width)
            let dy = Float(event.scrollingDeltaY / bounds.height)
            let fs = fitScale()
            var next = transform
            next.pan.x = clamp(next.pan.x + dx / (fs.x * next.zoom), -0.5, 0.5)
            next.pan.y = clamp(next.pan.y + dy / (fs.y * next.zoom), -0.5, 0.5)
            transform = next
            needsRedraw()
            onTransformChange?(next)
        }
    }

    private func clamp(_ v: Float, _ lo: Float, _ hi: Float) -> Float {
        min(max(v, lo), hi)
    }
}

struct MetalViewportRepresentable: NSViewRepresentable {
    let context: MetalContext?
    let afterTexture: SendableTexture?
    let beforeTexture: SendableTexture?
    var transform: ViewportTransform = ViewportTransform()
    var compareMode: CompareMode = .after
    var splitX: Float = 0.5
    var beforeGain: Float = 1.0
    var nearestFilter: Bool = false
    var interactionEnabled: Bool = true
    var microscopeActive: Bool = false
    var microscopeCenter: SIMD2<Float> = SIMD2<Float>(0.5, 0.5)
    var microscopeFovFraction: SIMD2<Float> = SIMD2<Float>(0.01, 0.01)

    var onTransformChange: ((ViewportTransform) -> Void)? = nil
    var onSplitXChange: ((Float) -> Void)? = nil
    var onMicroscopePoint: ((Float, Float) -> Void)? = nil
    var onViewportSizeChange: ((CGSize) -> Void)? = nil

    func makeNSView(context nsContext: Context) -> MetalCanvasNSView {
        let view = MetalCanvasNSView(frame: .zero)
        if let ctx = self.context {
            view.configure(context: ctx)
        }
        return view
    }

    func updateNSView(_ nsView: MetalCanvasNSView, context nsContext: Context) {
        if let ctx = self.context {
            nsView.configure(context: ctx)
        }
        nsView.onTransformChange = onTransformChange
        nsView.onSplitXChange = onSplitXChange
        nsView.onMicroscopePoint = onMicroscopePoint
        nsView.onViewportSizeChange = onViewportSizeChange

        nsView.batchUpdate(
            afterTexture: afterTexture?.texture,
            beforeTexture: beforeTexture?.texture,
            transform: transform,
            compareMode: compareMode,
            splitX: splitX,
            beforeGain: beforeGain,
            nearestFilter: nearestFilter,
            interactionEnabled: interactionEnabled,
            microscopeActive: microscopeActive,
            microscopeCenter: microscopeCenter,
            microscopeFovFraction: microscopeFovFraction
        )
    }
}

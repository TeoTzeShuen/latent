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

    /// Every zoom step goes through here. One that ends at Fit also centres the photo, which can't be dragged there.
    func zoomed(to target: Float, limit: Float) -> ViewportTransform {
        let zoom = min(target, limit)
        return zoom <= 1.01 ? ViewportTransform() : ViewportTransform(zoom: zoom, pan: pan)
    }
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
    // Same order as DisplayUniforms in DisplayBlit.metal: picture position -> texture position.
    var uvOrigin: SIMD2<Float> = .zero
    var uvDx: SIMD2<Float> = SIMD2(1, 0)
    var uvDy: SIMD2<Float> = SIMD2(0, 1)
    var borderWidth: Float = 0
}

/// Hardware-accelerated Display P3 / EDR `CAMetalLayer` viewport with zero-copy texture presentation,
/// native pan/zoom, split-compare dragging, and Grain Microscope reticle picking.
final class MetalCanvasNSView: NSView {
    private var metalContext: MetalContext?
    private var renderPSO: MTLRenderPipelineState?

    private var afterTexture: MTLTexture?
    private var beforeTexture: MTLTexture?
    private var transform: ViewportTransform = ViewportTransform()
    /// What is shown of the (full-frame) textures; nil = all of them.
    private var crop: FrameCrop?
    /// Crop mode: the whole photo turned by this many degrees (clockwise) inside its bounding box; wins over `crop`.
    private var editDegrees: Double?
    private var compareMode: CompareMode = .after
    private var splitX: Float = 0.5
    private var beforeGain: Float = 1.0
    private var nearestFilter: Bool = false
    private var interactionEnabled: Bool = true
    private var maxZoom: Float = 12
    /// Edges covered by the toolbar and panels; the photo is fitted into what is left.
    private var insets = ViewportLayout.Insets()
    /// White border around the photo, in points; `insets` already leave room for it.
    private var borderWidth: CGFloat = 0
    private var reportedClearSize: CGSize = .zero
    private var reportedScale: CGFloat = 0

    // Grain Microscope overlay reticle state
    private var microscopeActive: Bool = false
    private var microscopeCenter: SIMD2<Float> = SIMD2<Float>(0.5, 0.5)
    private var microscopeFovFraction: SIMD2<Float> = SIMD2<Float>(0.01, 0.01)

    var onTransformChange: ((ViewportTransform) -> Void)?
    var onSplitXChange: ((Float) -> Void)?
    var onMicroscopePoint: ((Float, Float) -> Void)?
    /// Size of the area no panel covers, in points, and the screen's pixels per point.
    var onViewportSizeChange: ((CGSize, CGFloat) -> Void)?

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
        reportClearSize()
        needsRedraw()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
        reportClearSize()
        needsRedraw()
    }

    private func reportClearSize() {
        let size = layout(imageSize: CGSize(width: 1, height: 1)).clearArea.size
        let scale = backingScale
        guard size != reportedClearSize || scale != reportedScale else { return }
        reportedClearSize = size
        reportedScale = scale
        // Asynchronous so SwiftUI state isn't mutated during AppKit layout.
        DispatchQueue.main.async { [weak self] in
            self?.onViewportSizeChange?(size, scale)
        }
    }

    private var backingScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0 }

    override func layout() {
        super.layout()
        updateDrawableSize()
        needsRedraw()
    }

    private func updateDrawableSize() {
        guard let ml = metalLayer else { return }
        let scale = backingScale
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
        maxZoom: Float,
        insets: ViewportLayout.Insets,
        borderWidth: CGFloat = 0,
        microscopeActive: Bool,
        microscopeCenter: SIMD2<Float>,
        microscopeFovFraction: SIMD2<Float>,
        crop: FrameCrop?,
        editDegrees: Double?
    ) {
        let renderChanged =
            (self.crop != crop) ||
            (self.editDegrees != editDegrees) ||
            (self.afterTexture !== afterTexture) ||
            (self.beforeTexture !== beforeTexture) ||
            (self.transform != transform) ||
            (self.compareMode != compareMode) ||
            (self.splitX != splitX) ||
            (self.beforeGain != beforeGain) ||
            (self.nearestFilter != nearestFilter) ||
            (self.insets != insets) ||
            (self.borderWidth != borderWidth)

        let splitTurnedOn = compareMode == .split && self.compareMode != .split

        let reticleChanged =
            (self.crop != crop) ||
            (self.afterTexture !== afterTexture) ||
            (self.transform != transform) ||
            (self.microscopeActive != microscopeActive) ||
            (self.microscopeCenter != microscopeCenter) ||
            (self.microscopeFovFraction != microscopeFovFraction)

        self.crop = crop
        self.editDegrees = editDegrees
        self.afterTexture = afterTexture
        self.beforeTexture = beforeTexture
        self.transform = transform
        self.compareMode = compareMode
        self.splitX = splitX
        self.beforeGain = beforeGain
        self.nearestFilter = nearestFilter
        self.interactionEnabled = interactionEnabled
        self.maxZoom = maxZoom
        self.insets = insets
        self.borderWidth = borderWidth
        reportClearSize()
        self.microscopeActive = microscopeActive
        self.microscopeCenter = microscopeCenter
        self.microscopeFovFraction = microscopeFovFraction

        // Zoomed in, the divider may be off screen; start it where it can be seen and grabbed.
        if splitTurnedOn, let inView = currentLayout?.splitXInView(splitX), inView != splitX {
            self.splitX = inView
            // Asynchronous so SwiftUI state isn't mutated during its view update.
            DispatchQueue.main.async { [weak self] in self?.onSplitXChange?(inView) }
        }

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
        // Without a photo only the background is drawn; skipping the frame would leave the last photo on screen.
        if let tex = afterTexture { encode(tex, size: drawable.texture, pso: pso, into: enc) }
        enc.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    private func encode(_ tex: MTLTexture, size target: MTLTexture, pso: MTLRenderPipelineState, into enc: MTLRenderCommandEncoder) {
        let picture = pictureSize(of: tex)
        let layout = layout(imageSize: picture)
        let shader = layout.shaderTransform
        var uniforms = DisplayBlitUniforms(
            viewportSize: SIMD2<Float>(Float(target.width), Float(target.height)),
            imageSize: SIMD2<Float>(Float(picture.width), Float(picture.height)),
            pan: shader.pan,
            zoom: shader.zoom,
            splitX: Float(layout.canvasX(ofSplit: splitX) / bounds.width),
            beforeGain: beforeGain,
            compareMode: compareMode.shaderCode,
            nearestFilter: nearestFilter ? 1 : 0,
            hasBefore: (beforeTexture != nil) ? 1 : 0,
            borderWidth: Float(borderWidth * backingScale)
        )
        if let map = cropMapping?.textureMap {
            uniforms.uvOrigin = map.origin
            uniforms.uvDx = map.dx
            uniforms.uvDy = map.dy
        }

        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(tex, index: 0)
        enc.setFragmentTexture(beforeTexture ?? tex, index: 1)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<DisplayBlitUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    // MARK: - Coordinate Mapping

    private func layout(imageSize: CGSize) -> ViewportLayout {
        ViewportLayout(canvasSize: bounds.size, insets: insets, imageSize: imageSize, zoom: transform.zoom, pan: transform.pan)
    }

    /// The crop worked out for the textures on show; nil when the whole frame is shown.
    private var cropMapping: CropMapping? {
        if let editDegrees, let tex = afterTexture {
            return .rotatedFrame(sourceWidth: Double(tex.width), sourceHeight: Double(tex.height), degrees: editDegrees)
        }
        guard let crop, !crop.isNoOp, let tex = afterTexture else { return nil }
        return crop.mapping(sourceWidth: Double(tex.width), sourceHeight: Double(tex.height))
    }

    /// Size of the picture: the crop's box, or the whole texture.
    private func pictureSize(of tex: MTLTexture) -> CGSize {
        if let mapping = cropMapping { return CGSize(width: mapping.boxWidth, height: mapping.boxHeight) }
        return CGSize(width: tex.width, height: tex.height)
    }

    /// Layout of the photo on screen; nil when there is nothing to show.
    private var currentLayout: ViewportLayout? {
        guard let tex = afterTexture, bounds.width > 0, bounds.height > 0 else { return nil }
        return layout(imageSize: pictureSize(of: tex))
    }

    /// `ViewportLayout` uses a top-left origin, AppKit a bottom-left one.
    private func flipped(_ pt: CGPoint) -> CGPoint {
        CGPoint(x: pt.x, y: bounds.height - pt.y)
    }

    /// Position of a view point in the picture (0...1 over what is shown); nil outside it.
    private func viewPointToImageUV(_ pt: CGPoint) -> SIMD2<Float>? {
        currentLayout?.imagePosition(at: flipped(pt))
    }

    /// Position in the whole frame (where the microscope looks) under a view point.
    private func viewPointToFrameUV(_ pt: CGPoint) -> SIMD2<Float>? {
        guard let uv = viewPointToImageUV(pt) else { return nil }
        return cropMapping?.sourceUV(ofPictureUV: uv) ?? uv
    }

    private func imageUVToViewPoint(_ imgUV: SIMD2<Float>) -> CGPoint {
        currentLayout.map { flipped($0.canvasPoint(for: imgUV)) } ?? .zero
    }

    /// View point of a position in the whole frame.
    private func frameUVToViewPoint(_ frameUV: SIMD2<Float>) -> CGPoint {
        imageUVToViewPoint(cropMapping?.pictureUV(ofSourceUV: frameUV) ?? frameUV)
    }

    /// Moves the photo by `delta` points (x right, y down).
    private func pan(by delta: CGSize) {
        guard transform.zoom > 1.001, let layout = currentLayout else { return }
        transform.pan = layout.pan(draggedBy: delta)
        needsRedraw()
        onTransformChange?(transform)
    }

    private func updateReticleLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard microscopeActive, afterTexture != nil, bounds.width > 1, bounds.height > 1 else {
            reticleLayer.isHidden = true
            crosshairLayer.isHidden = true
            return
        }

        if cropMapping != nil {
            updateRotatedReticle()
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

    /// The reticle under a crop: the microscope's square on the film, drawn turned like the picture.
    private func updateRotatedReticle() {
        let half = microscopeFovFraction * 0.5
        let centerPt = frameUVToViewPoint(microscopeCenter)
        func arm(_ dx: Float, _ dy: Float) -> CGVector {
            let p = frameUVToViewPoint(SIMD2<Float>(microscopeCenter.x + dx, microscopeCenter.y + dy))
            var v = CGVector(dx: p.x - centerPt.x, dy: p.y - centerPt.y)
            // Same minimum size as the uncropped reticle (18 pt across).
            let length = hypot(v.dx, v.dy)
            if length > 1e-6, length < 9 { v = CGVector(dx: v.dx * 9 / length, dy: v.dy * 9 / length) }
            return v
        }
        let ex = arm(half.x, 0), ey = arm(0, half.y)
        func corner(_ sx: CGFloat, _ sy: CGFloat) -> CGPoint {
            CGPoint(x: centerPt.x + sx * ex.dx + sy * ey.dx, y: centerPt.y + sx * ex.dy + sy * ey.dy)
        }
        let box = CGMutablePath()
        box.move(to: corner(-1, -1))
        box.addLine(to: corner(1, -1))
        box.addLine(to: corner(1, 1))
        box.addLine(to: corner(-1, 1))
        box.closeSubpath()
        reticleLayer.path = box
        reticleLayer.isHidden = false

        let cross = CGMutablePath()
        let reach: CGFloat = 7.0
        for v in [ex, CGVector(dx: -ex.dx, dy: -ex.dy), ey, CGVector(dx: -ey.dx, dy: -ey.dy)] {
            let length = max(hypot(v.dx, v.dy), 1e-6)
            let start = CGPoint(x: centerPt.x + v.dx, y: centerPt.y + v.dy)
            cross.move(to: start)
            cross.addLine(to: CGPoint(x: start.x + v.dx / length * reach, y: start.y + v.dy / length * reach))
        }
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
            if let splitPx = currentLayout?.canvasX(ofSplit: splitX), abs(pt.x - splitPx) < 16 {
                activeDrag = .split
                return
            }
        }

        if microscopeActive && !event.modifierFlags.contains(.option) {
            if let uv = viewPointToFrameUV(pt) {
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
            guard let layout = currentLayout else { return }
            let nx = layout.splitX(draggedTo: pt.x)
            splitX = nx
            needsRedraw()
            onSplitXChange?(nx)

        case .microscope:
            if let uv = viewPointToFrameUV(pt) {
                onMicroscopePoint?(uv.x, uv.y)
            }

        case .pan:
            pan(by: CGSize(width: pt.x - lastDragPoint.x, height: lastDragPoint.y - pt.y))

        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        activeDrag = .none
    }

    override func magnify(with event: NSEvent) {
        guard interactionEnabled else { return }
        let next = transform.zoomed(to: transform.zoom * Float(1.0 + event.magnification), limit: maxZoom)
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
            let next = transform.zoomed(to: transform.zoom * max(factor, 0.5), limit: maxZoom)
            transform = next
            needsRedraw()
            onTransformChange?(next)
        } else {
            pan(by: CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY))
        }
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
    var maxZoom: Float = 12
    var insets = ViewportLayout.Insets()
    var borderWidth: CGFloat = 0
    var microscopeActive: Bool = false
    var microscopeCenter: SIMD2<Float> = SIMD2<Float>(0.5, 0.5)
    var microscopeFovFraction: SIMD2<Float> = SIMD2<Float>(0.01, 0.01)
    /// Shows this part of the textures; nil = all of them. Microscope positions stay in the whole frame.
    var crop: FrameCrop? = nil
    /// Crop mode: shows the whole photo turned by this many degrees instead of `crop`.
    var editDegrees: Double? = nil

    var onTransformChange: ((ViewportTransform) -> Void)? = nil
    var onSplitXChange: ((Float) -> Void)? = nil
    var onMicroscopePoint: ((Float, Float) -> Void)? = nil
    var onViewportSizeChange: ((CGSize, CGFloat) -> Void)? = nil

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
            maxZoom: maxZoom,
            insets: insets,
            borderWidth: borderWidth,
            microscopeActive: microscopeActive,
            microscopeCenter: microscopeCenter,
            microscopeFovFraction: microscopeFovFraction,
            crop: crop,
            editDegrees: editDegrees
        )
    }
}

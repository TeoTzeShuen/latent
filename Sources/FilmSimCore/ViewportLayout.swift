import CoreGraphics
import simd

/// Where the photo sits inside a canvas that is partly covered by toolbars and panels.
///
/// The canvas fills the whole window; `insets` are the covered edges. Zoom 1 fits the photo into the clear area that is
/// left. Zoomed in, the photo runs under the panels. Points are in canvas space with the origin at the top left; image
/// positions are normalized (0...1, top left).
public struct ViewportLayout: Equatable, Sendable {
    public struct Insets: Equatable, Sendable {
        public var top: CGFloat
        public var left: CGFloat
        public var bottom: CGFloat
        public var right: CGFloat

        public init(top: CGFloat = 0, left: CGFloat = 0, bottom: CGFloat = 0, right: CGFloat = 0) {
            self.top = top
            self.left = left
            self.bottom = bottom
            self.right = right
        }
    }

    public var canvasSize: CGSize
    public var insets: Insets
    public var imageSize: CGSize
    public var zoom: CGFloat
    /// Normalized image-space offset; 0 centres the photo in the clear area.
    public var pan: SIMD2<Float>

    public init(canvasSize: CGSize, insets: Insets, imageSize: CGSize, zoom: Float, pan: SIMD2<Float>) {
        self.canvasSize = canvasSize
        self.insets = insets
        self.imageSize = imageSize
        self.zoom = CGFloat(max(zoom, 0.1))
        self.pan = pan
    }

    /// The part of the canvas no panel covers (never smaller than 1 × 1).
    public var clearArea: CGRect {
        CGRect(
            x: insets.left,
            y: insets.top,
            width: max(1, canvasSize.width - insets.left - insets.right),
            height: max(1, canvasSize.height - insets.top - insets.bottom)
        )
    }

    private static func aspectFit(_ image: CGSize, in box: CGSize) -> CGSize {
        let scale = min(box.width / max(image.width, 1), box.height / max(image.height, 1))
        return CGSize(width: max(image.width, 1) * scale, height: max(image.height, 1) * scale)
    }

    /// The whole photo's frame on the canvas (it can extend past the canvas edges).
    public var imageFrame: CGRect {
        let area = clearArea
        let fit = Self.aspectFit(imageSize, in: area.size)
        let size = CGSize(width: fit.width * zoom, height: fit.height * zoom)
        return CGRect(
            x: area.midX + (CGFloat(pan.x) - 0.5) * size.width,
            y: area.midY + (CGFloat(pan.y) - 0.5) * size.height,
            width: size.width,
            height: size.height
        )
    }

    /// Normalized image position under a canvas point; nil outside the photo.
    public func imagePosition(at point: CGPoint) -> SIMD2<Float>? {
        let frame = imageFrame
        let uv = SIMD2<Float>(
            Float((point.x - frame.minX) / frame.width),
            Float((point.y - frame.minY) / frame.height)
        )
        guard uv.x >= 0, uv.x <= 1, uv.y >= 0, uv.y <= 1 else { return nil }
        return uv
    }

    public func canvasPoint(for uv: SIMD2<Float>) -> CGPoint {
        let frame = imageFrame
        return CGPoint(x: frame.minX + CGFloat(uv.x) * frame.width, y: frame.minY + CGFloat(uv.y) * frame.height)
    }

    /// The pan after dragging the photo by `delta` canvas points, keeping the photo's centre within half a photo.
    public func pan(draggedBy delta: CGSize) -> SIMD2<Float> {
        let frame = imageFrame
        let next = pan + SIMD2<Float>(Float(delta.width / frame.width), Float(delta.height / frame.height))
        return simd_clamp(next, SIMD2<Float>(repeating: -0.5), SIMD2<Float>(repeating: 0.5))
    }

    // MARK: - Split divider (a fraction of the clear area, so it can't get lost under a panel)

    public func splitX(at canvasX: CGFloat) -> Float {
        Float((canvasX - clearArea.minX) / clearArea.width)
    }

    public func canvasX(ofSplit splitX: Float) -> CGFloat {
        clearArea.minX + CGFloat(splitX) * clearArea.width
    }

    // MARK: - DisplayBlit.metal uniforms

    /// The shader fits the photo to the full canvas and centres it there; this zoom and pan reproduce `imageFrame`.
    public var shaderTransform: (zoom: Float, pan: SIMD2<Float>) {
        let frame = imageFrame
        let fullFit = Self.aspectFit(imageSize, in: canvasSize)
        return (
            Float(frame.width / max(fullFit.width, 1e-6)),
            SIMD2<Float>(
                Float((frame.midX - canvasSize.width * 0.5) / frame.width),
                Float((frame.midY - canvasSize.height * 0.5) / frame.height)
            )
        )
    }
}

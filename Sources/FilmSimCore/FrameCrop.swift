import Foundation
import simd

/// The shape of the crop box. Numbers are as displayed: width, then height.
public enum CropRatio: Codable, Sendable, Equatable {
    /// The photo's own shape.
    case original
    case free
    case fixed(Double, Double)

    /// Each side of a fixed ratio, and how far apart the two may be.
    public static let sideRange: ClosedRange<Double> = 0.1...100
    public static let maxSideRatio = 10.0

    public var isValid: Bool {
        guard case let .fixed(a, b) = self else { return true }
        guard a.isFinite, b.isFinite, Self.sideRange.contains(a), Self.sideRange.contains(b) else { return false }
        return max(a, b) / min(a, b) <= Self.maxSideRatio + 1e-9
    }

    /// "Original", "Free" or "3:2".
    public var displayName: String {
        switch self {
        case .original: return "Original"
        case .free: return "Free"
        case let .fixed(a, b): return "\(Self.format(a)):\(Self.format(b))"
        }
    }

    /// The same shape turned from landscape to portrait or back.
    public var swapped: CropRatio {
        if case let .fixed(a, b) = self { return .fixed(b, a) }
        return self
    }

    private static func format(_ value: Double) -> String {
        value == value.rounded() ? String(format: "%.0f", value) : String(format: "%g", value)
    }
}

public enum FrameCropError: Error, Equatable, CustomStringConvertible {
    case invalid(String)

    public var description: String {
        switch self {
        case let .invalid(reason): return "Invalid crop: \(reason)"
        }
    }
}

/// Crop, 90° turns and tilt of one photo. Pure geometry; the film is developed on the whole photo first (spec
/// `docs/specs/crop.md`).
///
/// The centre is normalized 0…1 in the unrotated source photo (origin top left). Width and height are fractions of the
/// source's long edge `L`, measured upright as displayed, so the same values fit a proxy and the full-size image.
/// Total rotation θ = 90° × `quarterTurns` + `angle`, clockwise; with y pointing down an output position (u, v) in 0…1
/// maps to source pixels `p = c + R(−θ)·((u − ½)·w·L, (v − ½)·h·L)`.
public struct FrameCrop: Codable, Sendable, Equatable {
    public struct Rect: Codable, Sendable, Equatable {
        public var centerX: Double
        public var centerY: Double
        public var width: Double
        public var height: Double

        public init(centerX: Double, centerY: Double, width: Double, height: Double) {
            self.centerX = centerX
            self.centerY = centerY
            self.width = width
            self.height = height
        }
    }

    /// Clockwise, 0...3.
    public var quarterTurns: Int
    /// Degrees, clockwise, -45...45.
    public var angle: Double
    /// nil = the largest box with the original ratio, centred.
    public var rect: Rect?
    public var ratio: CropRatio

    public static let angleRange: ClosedRange<Double> = -45...45
    /// The angle is kept in tenths of a degree.
    public static let angleStep = 0.1
    /// Smallest side of the box, as a fraction of the photo's long edge.
    public static let minSide = 0.05

    public init(quarterTurns: Int = 0, angle: Double = 0, rect: Rect? = nil, ratio: CropRatio = .original) {
        self.quarterTurns = quarterTurns
        self.angle = angle
        self.rect = rect
        self.ratio = ratio
    }

    /// True when the crop changes nothing, so it is stored as no crop at all.
    public var isNoOp: Bool {
        quarterTurns == 0 && angle == 0 && rect == nil && ratio == .original
    }

    public func validate() throws {
        guard (0...3).contains(quarterTurns) else { throw FrameCropError.invalid("quarter turns \(quarterTurns)") }
        guard angle.isFinite, Self.angleRange.contains(angle) else { throw FrameCropError.invalid("angle \(angle)") }
        guard ratio.isValid else { throw FrameCropError.invalid("ratio \(ratio.displayName)") }
        if let rect {
            let values = [rect.centerX, rect.centerY, rect.width, rect.height]
            guard values.allSatisfy(\.isFinite) else { throw FrameCropError.invalid("box is not finite") }
            guard rect.width > 0, rect.height > 0 else { throw FrameCropError.invalid("box has no area") }
            // A centre on or past the edge would shrink the box to nothing.
            guard rect.centerX > 0, rect.centerX < 1, rect.centerY > 0, rect.centerY < 1 else {
                throw FrameCropError.invalid("box centre is not inside the photo")
            }
        }
    }

    public var isValid: Bool { (try? validate()) != nil }

    // MARK: - Rotation

    /// Sine and cosine of the total rotation; exact 0 / ±1 when `angle == 0`.
    public var sinCos: (sin: Double, cos: Double) {
        if angle == 0 {
            switch ((quarterTurns % 4) + 4) % 4 {
            case 0: return (0, 1)
            case 1: return (1, 0)
            case 2: return (0, -1)
            default: return (-1, 0)
            }
        }
        let theta = (90.0 * Double(quarterTurns) + angle) * .pi / 180
        return (Foundation.sin(theta), Foundation.cos(theta))
    }

    /// Width / height of the photo as displayed after the quarter turns.
    public func displayedAspect(sourceWidth: Double, sourceHeight: Double) -> Double {
        quarterTurns % 2 == 0 ? sourceWidth / sourceHeight : sourceHeight / sourceWidth
    }

    /// Width / height of the box this crop wants: the fixed ratio, else the photo's own. nil is never returned for a
    /// photo with a size; `.free` keeps whatever box is set.
    private func targetAspect(sourceWidth: Double, sourceHeight: Double) -> Double {
        if case let .fixed(a, b) = ratio { return a / b }
        return displayedAspect(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
    }

    // MARK: - Fit

    /// Half extents of the box in the source, in pixels: `ex = (w|cos θ| + h|sin θ|)·L/2`.
    public func halfExtents(of rect: Rect, sourceWidth: Double, sourceHeight: Double) -> SIMD2<Double> {
        let longEdge = max(sourceWidth, sourceHeight)
        let (s, c) = sinCos
        return SIMD2(
            (rect.width * abs(c) + rect.height * abs(s)) * longEdge / 2,
            (rect.width * abs(s) + rect.height * abs(c)) * longEdge / 2
        )
    }

    /// Whether the box is inside the photo (within `tolerance` pixels).
    public func fits(_ rect: Rect, sourceWidth: Double, sourceHeight: Double, tolerance: Double = 1e-6) -> Bool {
        let e = halfExtents(of: rect, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        let cx = rect.centerX * sourceWidth, cy = rect.centerY * sourceHeight
        return cx >= e.x - tolerance && sourceWidth - cx >= e.x - tolerance
            && cy >= e.y - tolerance && sourceHeight - cy >= e.y - tolerance
    }

    /// The factor (0...1) that shrinks the box about its centre until it fits.
    public func fitScale(of rect: Rect, sourceWidth: Double, sourceHeight: Double) -> Double {
        let e = halfExtents(of: rect, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        let cx = min(max(rect.centerX, 0), 1) * sourceWidth, cy = min(max(rect.centerY, 0), 1) * sourceHeight
        var s = 1.0
        if e.x > 0 { s = min(s, cx / e.x, (sourceWidth - cx) / e.x) }
        if e.y > 0 { s = min(s, cy / e.y, (sourceHeight - cy) / e.y) }
        return max(s, 0)
    }

    /// Shrinks the box about its centre just enough to stay inside the photo.
    public func shrunk(_ rect: Rect, sourceWidth: Double, sourceHeight: Double) -> Rect {
        let s = fitScale(of: rect, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        var result = rect
        result.centerX = min(max(rect.centerX, 0), 1)
        result.centerY = min(max(rect.centerY, 0), 1)
        result.width *= s
        result.height *= s
        return result
    }

    /// The box that is used for a photo of this size: the stored one shrunk to fit, or the largest centred box.
    public func resolvedRect(sourceWidth: Double, sourceHeight: Double) -> Rect {
        if let rect { return shrunk(rect, sourceWidth: sourceWidth, sourceHeight: sourceHeight) }
        return largestRect(
            aspect: targetAspect(sourceWidth: sourceWidth, sourceHeight: sourceHeight),
            aroundX: 0.5, aroundY: 0.5, sourceWidth: sourceWidth, sourceHeight: sourceHeight
        )
    }

    /// The largest box of this width / height ratio about a centre, at the current rotation.
    public func largestRect(
        aspect: Double, aroundX: Double, aroundY: Double, sourceWidth: Double, sourceHeight: Double
    ) -> Rect {
        // Start with a box that is surely too large; shrinking keeps its shape.
        let width = aspect >= 1 ? 2.0 : 2 * aspect
        let box = Rect(centerX: aroundX, centerY: aroundY, width: width, height: width / aspect)
        return shrunk(box, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
    }

    // MARK: - Move and resize

    /// The box with its centre set to (`x`, `y`) (normalized), held where the box stays inside the photo, so dragging
    /// into an edge slides along it.
    public func moved(_ rect: Rect, toCenterX x: Double, y: Double, sourceWidth: Double, sourceHeight: Double) -> Rect {
        let e = halfExtents(of: rect, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        func clamped(_ value: Double, extent: Double, size: Double) -> Double {
            extent * 2 >= size ? size / 2 : min(max(value, extent), size - extent)
        }
        var result = rect
        result.centerX = clamped(x * sourceWidth, extent: e.x, size: sourceWidth) / sourceWidth
        result.centerY = clamped(y * sourceHeight, extent: e.y, size: sourceHeight) / sourceHeight
        return result
    }

    /// The box dragged by (`dx`, `dy`), fractions of the long edge along the displayed axes (x right, y down).
    public func moved(_ rect: Rect, byDisplayDeltaX dx: Double, y dy: Double, sourceWidth: Double, sourceHeight: Double) -> Rect {
        let longEdge = max(sourceWidth, sourceHeight)
        let (s, c) = sinCos
        let x = rect.centerX + (c * dx + s * dy) * longEdge / sourceWidth
        let y = rect.centerY + (-s * dx + c * dy) * longEdge / sourceHeight
        return moved(rect, toCenterX: x, y: y, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
    }

    /// The box after dragging a handle. `handleX` / `handleY` are -1, 0 or 1 for the left / none / right and top / none /
    /// bottom side being dragged; `dx`, `dy` are the drag in fractions of the long edge along the displayed axes. The
    /// opposite corner or edge stays put. With a fixed ratio the shape is kept and the box is the largest one between the
    /// start and the requested one that fits; free resizing solves the width first, then the height, so the box slides
    /// along an edge it meets.
    public func resized(
        _ start: Rect, handleX: Int, handleY: Int, dx: Double, dy: Double, sourceWidth: Double, sourceHeight: Double
    ) -> Rect {
        let longEdge = max(sourceWidth, sourceHeight)
        let (s, c) = sinCos
        let hx = Double(handleX.signum()), hy = Double(handleY.signum())

        func place(_ w: Double, _ h: Double) -> Rect {
            let ox = hx * (w - start.width) * longEdge / 2
            let oy = hy * (h - start.height) * longEdge / 2
            return Rect(
                centerX: start.centerX + (c * ox + s * oy) / sourceWidth,
                centerY: start.centerY + (-s * ox + c * oy) / sourceHeight,
                width: w, height: h
            )
        }
        let tolerance = 1e-6 * longEdge
        func ok(_ rect: Rect) -> Bool {
            fits(rect, sourceWidth: sourceWidth, sourceHeight: sourceHeight, tolerance: tolerance)
        }
        // The largest point on the way from (w0, h0), which fits, to (w1, h1).
        func limited(_ w0: Double, _ h0: Double, _ w1: Double, _ h1: Double) -> (Double, Double) {
            if ok(place(w1, h1)) { return (w1, h1) }
            var lo = 0.0, hi = 1.0
            for _ in 0..<40 {
                let mid = (lo + hi) / 2
                if ok(place(w0 + (w1 - w0) * mid, h0 + (h1 - h0) * mid)) { lo = mid } else { hi = mid }
            }
            return (w0 + (w1 - w0) * lo, h0 + (h1 - h0) * lo)
        }

        var w = max(Self.minSide, start.width + hx * dx), h = max(Self.minSide, start.height + hy * dy)
        if let q = fixedAspect(of: start) {
            if hy == 0 { h = w / q } else if hx == 0 { w = h * q } else if w / h > q { h = w / q } else { w = h * q }
            // Neither side may fall below the smallest size.
            let small = min(w, h)
            if small < Self.minSide { w *= Self.minSide / small; h *= Self.minSide / small }
            (w, h) = limited(start.width, start.height, w, h)
        } else {
            w = limited(start.width, start.height, w, start.height).0
            h = limited(w, start.height, w, h).1
        }
        var result = place(w, h)
        if !fits(result, sourceWidth: sourceWidth, sourceHeight: sourceHeight, tolerance: 0) {
            result = shrunk(result, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        }
        return result
    }

    /// The shape to keep while resizing; nil for a free box.
    private func fixedAspect(of rect: Rect) -> Double? {
        switch ratio {
        case .free: return nil
        case let .fixed(a, b): return a / b
        case .original: return rect.width / rect.height
        }
    }

    // MARK: - Changes the interface makes

    /// A new angle, with the box taken from `base` (the last box set by hand) and shrunk to fit, so tilting back restores
    /// the size it had. A crop without a box stays without one (its box is worked out when used).
    public func tilted(
        to newAngle: Double, base: Rect?, sourceWidth: Double, sourceHeight: Double
    ) -> FrameCrop {
        var result = self
        result.angle = min(max((newAngle * 10).rounded() / 10, Self.angleRange.lowerBound), Self.angleRange.upperBound)
        if let box = base ?? rect {
            result.rect = result.shrunk(box, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        }
        return result
    }

    /// Turned 90° with the photo; the box keeps its content, so its displayed width and height swap, and so does a fixed ratio.
    public func turned(clockwise: Bool) -> FrameCrop {
        var result = self
        result.quarterTurns = (quarterTurns + (clockwise ? 1 : 3)) % 4
        if var box = rect {
            swap(&box.width, &box.height)
            result.rect = box
        }
        result.ratio = ratio.swapped
        return result
    }

    /// The crop with another ratio. A fixed ratio gets the largest box of that shape about the current box's centre, in the
    /// current box's orientation (portrait or landscape) unless `asWritten`, which is for numbers the user typed; Original
    /// goes back to the full-frame centre; Free keeps the box.
    public func selectingRatio(
        _ newRatio: CropRatio, asWritten: Bool = false, sourceWidth: Double, sourceHeight: Double
    ) -> FrameCrop {
        var result = self
        switch newRatio {
        case .original:
            result.ratio = .original
            result.rect = nil
        case .free:
            result.ratio = .free
            result.rect = resolvedRect(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        case let .fixed(a, b):
            let current = resolvedRect(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
            let portrait = current.height > current.width
            let (w, h) = asWritten ? (a, b) : portrait ? (min(a, b), max(a, b)) : (max(a, b), min(a, b))
            result.ratio = .fixed(w, h)
            result.rect = largestRect(
                aspect: w / h, aroundX: current.centerX, aroundY: current.centerY,
                sourceWidth: sourceWidth, sourceHeight: sourceHeight
            )
        }
        return result
    }

    /// Landscape to portrait or back (a fixed ratio only): the same box on its side. Where that sticks out of the photo it moves
    /// inwards; it only shrinks if it is too large for the photo.
    public func swappingOrientation(sourceWidth: Double, sourceHeight: Double) -> FrameCrop {
        guard case let .fixed(a, b) = ratio else { return self }
        let current = resolvedRect(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        var result = self
        result.ratio = .fixed(b, a)
        var box = Rect(centerX: 0.5, centerY: 0.5, width: current.height, height: current.width)
        box = shrunk(box, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        result.rect = moved(
            box, toCenterX: current.centerX, y: current.centerY, sourceWidth: sourceWidth, sourceHeight: sourceHeight
        )
        return result
    }

    /// Turns the photo so that a line which is `lineAngle` degrees clockwise from horizontal (the picture's x axis) becomes
    /// level: the line is brought into (−45°, 45°] by adding or subtracting 90°, so a line steeper than 45° levels to
    /// vertical. The new angle is `angle − φ`; if that leaves ±45°, 90° moves into the quarter turns and the box keeps its
    /// displayed width and height.
    public func leveled(
        lineAngle: Double, base: Rect?, sourceWidth: Double, sourceHeight: Double
    ) -> FrameCrop {
        var phi = lineAngle.truncatingRemainder(dividingBy: 90)
        if phi > 45 { phi -= 90 }
        if phi <= -45 { phi += 90 }
        var newAngle = angle - phi
        var turns = quarterTurns
        var base = base
        if newAngle > Self.angleRange.upperBound {
            newAngle -= 90
            turns += 1
        } else if newAngle < Self.angleRange.lowerBound {
            newAngle += 90
            turns += 3
        }
        var result = self
        if turns != quarterTurns, base == nil, rect == nil {
            // The box has no size of its own (it follows the photo's shape, which the turn would flip): fix it first.
            base = resolvedRect(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
            result.rect = base
        }
        result.quarterTurns = turns % 4
        return result.tilted(to: newAngle, base: base, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
    }

    // MARK: - Words

    /// Ratio, tilt and turn, for the inspector's summary and history labels: "3:2", "−3.4°", "90°". Empty for Original at 0°.
    public var summaryParts: [String] {
        var parts: [String] = []
        if ratio != .original { parts.append(ratio.displayName) }
        if angle != 0 {
            let sign = angle < 0 ? "−" : "+"
            parts.append(sign + String(format: "%.1f", abs(angle)) + "°")
        }
        if quarterTurns != 0 { parts.append("\(quarterTurns * 90)°") }
        return parts
    }

    /// "Crop 3:2, −3.4°".
    public var historyLabel: String {
        let parts = summaryParts
        return parts.isEmpty ? "Crop" : "Crop " + parts.joined(separator: ", ")
    }

    // MARK: - Mapping

    /// The crop applied to a photo (or texture) of this size.
    public func mapping(sourceWidth: Double, sourceHeight: Double) -> CropMapping {
        let width = max(sourceWidth, 1), height = max(sourceHeight, 1)
        let box = resolvedRect(sourceWidth: width, sourceHeight: height)
        let longEdge = max(width, height)
        let (s, c) = sinCos
        return CropMapping(
            sourceWidth: width, sourceHeight: height,
            centerX: box.centerX * width, centerY: box.centerY * height,
            boxWidth: box.width * longEdge, boxHeight: box.height * longEdge,
            sin: s, cos: c, quarterTurns: ((quarterTurns % 4) + 4) % 4, isAxisAligned: angle == 0
        )
    }
}

/// A `FrameCrop` worked out for one photo size, in pixels. Everything that shows a crop goes through this: the canvas
/// shader, the resample pass, the microscope reticle and the output size.
public struct CropMapping: Equatable, Sendable {
    public var sourceWidth: Double
    public var sourceHeight: Double
    /// Centre of the box in source pixels.
    public var centerX: Double
    public var centerY: Double
    /// The box as displayed (upright), in source pixels.
    public var boxWidth: Double
    public var boxHeight: Double
    /// Sine and cosine of the total rotation.
    public var sin: Double
    public var cos: Double
    public var quarterTurns: Int
    /// No tilt: the picture is an exact pixel copy of a region, possibly turned.
    public var isAxisAligned: Bool

    /// The identity for a photo of this size.
    public static func identity(sourceWidth: Double, sourceHeight: Double) -> CropMapping {
        FrameCrop().mapping(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
    }

    /// Output pixels: `round(w·L) × round(h·L)`, at least 1. Without tilt it never exceeds the photo.
    public var outputSize: (width: Int, height: Int) {
        var w = max(1, Int(boxWidth.rounded())), h = max(1, Int(boxHeight.rounded()))
        if isAxisAligned {
            let maxW = Int(quarterTurns % 2 == 0 ? sourceWidth.rounded() : sourceHeight.rounded())
            let maxH = Int(quarterTurns % 2 == 0 ? sourceHeight.rounded() : sourceWidth.rounded())
            w = min(w, max(maxW, 1))
            h = min(h, max(maxH, 1))
        }
        return (w, h)
    }

    /// The region of the source an axis-aligned crop copies, snapped to whole pixels.
    public var copyRegion: (x: Int, y: Int, width: Int, height: Int) {
        let out = outputSize
        let w = quarterTurns % 2 == 0 ? out.width : out.height
        let h = quarterTurns % 2 == 0 ? out.height : out.width
        let maxX = max(Int(sourceWidth.rounded()) - w, 0), maxY = max(Int(sourceHeight.rounded()) - h, 0)
        let x = min(max(Int((centerX - Double(w) / 2).rounded()), 0), maxX)
        let y = min(max(Int((centerY - Double(h) / 2).rounded()), 0), maxY)
        return (x, y, w, h)
    }

    /// Source pixel under a position in the picture (0…1, top left; may be outside 0…1).
    public func sourcePixel(u: Double, v: Double) -> SIMD2<Double> {
        let dx = (u - 0.5) * boxWidth, dy = (v - 0.5) * boxHeight
        return SIMD2(centerX + cos * dx + sin * dy, centerY - sin * dx + cos * dy)
    }

    /// Position in the picture (0…1, top left) of a source pixel; outside 0…1 when the pixel is cropped away.
    public func pictureUV(ofSourcePixel p: SIMD2<Double>) -> SIMD2<Double> {
        let ex = p.x - centerX, ey = p.y - centerY
        let dx = cos * ex - sin * ey, dy = sin * ex + cos * ey
        return SIMD2(dx / boxWidth + 0.5, dy / boxHeight + 0.5)
    }

    /// Normalized source position (0…1 of the whole photo) under a position in the picture.
    public func sourceUV(ofPictureUV uv: SIMD2<Float>) -> SIMD2<Float> {
        let p = sourcePixel(u: Double(uv.x), v: Double(uv.y))
        return SIMD2(Float(p.x / sourceWidth), Float(p.y / sourceHeight))
    }

    /// Position in the picture of a normalized source position.
    public func pictureUV(ofSourceUV uv: SIMD2<Float>) -> SIMD2<Float> {
        let p = pictureUV(ofSourcePixel: SIMD2(Double(uv.x) * sourceWidth, Double(uv.y) * sourceHeight))
        return SIMD2(Float(p.x), Float(p.y))
    }

    /// Whether a normalized source position is inside the picture.
    public func contains(sourceUV uv: SIMD2<Float>) -> Bool {
        let p = pictureUV(ofSourceUV: uv)
        return p.x >= 0 && p.x <= 1 && p.y >= 0 && p.y <= 1
    }

    /// Normalized source position of the picture's centre.
    public var centerUV: SIMD2<Float> {
        SIMD2(Float(centerX / sourceWidth), Float(centerY / sourceHeight))
    }

    /// Picture position → texture position, as `origin + u·dx + v·dy` (for `DisplayBlit.metal`).
    public var textureMap: (origin: SIMD2<Float>, dx: SIMD2<Float>, dy: SIMD2<Float>) {
        let origin = sourcePixel(u: 0, v: 0)
        let right = sourcePixel(u: 1, v: 0) - origin
        let down = sourcePixel(u: 0, v: 1) - origin
        func norm(_ p: SIMD2<Double>) -> SIMD2<Float> { SIMD2(Float(p.x / sourceWidth), Float(p.y / sourceHeight)) }
        return (norm(origin), norm(right), norm(down))
    }
}

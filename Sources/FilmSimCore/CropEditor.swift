import CoreGraphics
import Foundation
import simd

/// The state of one crop session: the draft crop, the last box set by hand (`base`), and the undo steps. Pure value logic,
/// so it can be tested without a window; `CropSession` in the app wraps it.
///
/// Every undo step is one drag, one ratio, one angle, one turn or one Level. A drag is `beginStep()`, changes, `endStep()`.
public struct CropEditor: Equatable, Sendable {
    public struct Snapshot: Equatable, Sendable {
        public var crop: FrameCrop
        public var base: FrameCrop.Rect?
    }

    private struct Swap: Equatable {
        let before: Snapshot
        let after: Snapshot
    }

    public let sourceWidth: Double
    public let sourceHeight: Double
    /// The crop as stored when the session began (nil = none), to tell whether anything changed.
    public let entry: FrameCrop?

    public private(set) var crop: FrameCrop
    /// The last box set by hand; the box is worked out from it whenever the angle changes, so tilting out and back restores it.
    public private(set) var base: FrameCrop.Rect?
    public private(set) var undoSteps: [Snapshot] = []
    public private(set) var redoSteps: [Snapshot] = []
    private var stepOpen = false
    private var gestureStart: Snapshot?
    /// The crop before and after the last swap: swapping again without another change goes back to exactly the box it was.
    private var lastSwap: Swap?

    public init(entry: FrameCrop?, sourceWidth: Double, sourceHeight: Double) {
        self.sourceWidth = max(sourceWidth, 1)
        self.sourceHeight = max(sourceHeight, 1)
        let start = (entry?.isValid == true ? entry : nil) ?? FrameCrop()
        self.entry = start.isNoOp ? nil : start
        self.crop = start
        self.base = start.rect
    }

    // MARK: - Reading

    /// The box that is used now (a crop without a box gets the largest centred one).
    public var box: FrameCrop.Rect {
        crop.resolvedRect(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
    }

    /// Total rotation of the photo in degrees, clockwise.
    public var totalDegrees: Double { Double(crop.quarterTurns) * 90 + crop.angle }

    /// What would be stored: nil when the crop changes nothing, including a box that is the whole frame at 0°.
    public var result: FrameCrop? {
        if crop.isNoOp { return nil }
        if crop.quarterTurns == 0, crop.angle == 0, crop.ratio == .original, isWholeFrame(box) { return nil }
        return crop
    }

    public var hasChanges: Bool { result != entry }

    /// Output size in pixels for a photo of `fullWidth` × `fullHeight` (the box is scale-free).
    public func outputSize(fullWidth: Int, fullHeight: Int) -> (width: Int, height: Int) {
        (result ?? FrameCrop()).mapping(sourceWidth: Double(fullWidth), sourceHeight: Double(fullHeight)).outputSize
    }

    public var canUndo: Bool { !undoSteps.isEmpty }
    public var canRedo: Bool { !redoSteps.isEmpty }
    public var isAtFullFrame: Bool { result == nil }

    private func isWholeFrame(_ rect: FrameCrop.Rect) -> Bool {
        let longEdge = max(sourceWidth, sourceHeight)
        return abs(rect.centerX - 0.5) < 1e-6 && abs(rect.centerY - 0.5) < 1e-6
            && abs(rect.width * longEdge - sourceWidth) < 1e-3 && abs(rect.height * longEdge - sourceHeight) < 1e-3
    }

    // MARK: - Steps

    /// Starts an undoable step. Calls while one is open do nothing.
    public mutating func beginStep() {
        guard !stepOpen else { return }
        stepOpen = true
        undoSteps.append(Snapshot(crop: crop, base: base))
        redoSteps.removeAll()
    }

    /// Ends the step; a step that changed nothing is dropped.
    public mutating func endStep() {
        guard stepOpen else { return }
        stepOpen = false
        if undoSteps.last == Snapshot(crop: crop, base: base) { undoSteps.removeLast() }
    }

    private mutating func step(_ change: (inout CropEditor) -> Void) {
        beginStep()
        change(&self)
        endStep()
    }

    @discardableResult
    public mutating func undo() -> Bool {
        guard let last = undoSteps.popLast() else { return false }
        redoSteps.append(Snapshot(crop: crop, base: base))
        crop = last.crop
        base = last.base
        stepOpen = false
        return true
    }

    @discardableResult
    public mutating func redo() -> Bool {
        guard let next = redoSteps.popLast() else { return false }
        undoSteps.append(Snapshot(crop: crop, base: base))
        crop = next.crop
        base = next.base
        stepOpen = false
        return true
    }

    /// `to` (or the same rotation a whole number of turns away) reached by the shortest way from `from`, for animating.
    public static func nearestDegrees(from: Double, to: Double) -> Double {
        from + (to - from).remainder(dividingBy: 360)
    }

    // MARK: - Panel actions (each one step)

    /// `asWritten` keeps typed numbers in the order given instead of turning them to the box's orientation.
    public mutating func selectRatio(_ ratio: CropRatio, asWritten: Bool = false) {
        step { editor in
            editor.crop = editor.crop.selectingRatio(
                ratio, asWritten: asWritten, sourceWidth: editor.sourceWidth, sourceHeight: editor.sourceHeight
            )
            editor.base = editor.crop.rect
        }
    }

    /// Landscape / portrait; only for a fixed ratio other than 1:1.
    public var canSwapOrientation: Bool {
        if case let .fixed(a, b) = crop.ratio { return a != b }
        return false
    }

    public mutating func swapOrientation() {
        guard canSwapOrientation else { return }
        step { editor in
            let before = Snapshot(crop: editor.crop, base: editor.base)
            if let last = editor.lastSwap, last.after == before {
                editor.crop = last.before.crop
                editor.base = last.before.base
            } else {
                editor.crop = editor.crop.swappingOrientation(sourceWidth: editor.sourceWidth, sourceHeight: editor.sourceHeight)
                editor.base = editor.crop.rect
            }
            editor.lastSwap = Swap(before: before, after: Snapshot(crop: editor.crop, base: editor.base))
        }
    }

    public mutating func turn(clockwise: Bool) {
        step { editor in
            editor.crop = editor.crop.turned(clockwise: clockwise)
            // The box keeps its content, so the turned box fits as it did; the base turns with it.
            if var box = editor.base {
                swap(&box.width, &box.height)
                editor.base = box
            }
        }
    }

    /// An angle typed into the field.
    public mutating func commitAngle(_ degrees: Double) {
        step { $0.setAngle(degrees) }
    }

    /// Changes the angle without opening a step (a slider drag or rotate drag does that around it).
    public mutating func setAngle(_ degrees: Double) {
        crop = crop.tilted(to: degrees, base: base, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
    }

    /// Turns the photo so a line `lineAngle` degrees clockwise from horizontal becomes level (or vertical).
    public mutating func level(lineAngle: Double) {
        step { editor in
            editor.crop = editor.crop.leveled(
                lineAngle: lineAngle, base: editor.base, sourceWidth: editor.sourceWidth, sourceHeight: editor.sourceHeight
            )
            if editor.base == nil, editor.crop.rect != nil { editor.base = editor.crop.rect }
        }
    }

    /// Full frame, 0°, Original.
    public mutating func reset() {
        step { editor in
            editor.crop = FrameCrop()
            editor.base = nil
        }
    }

    // MARK: - Drags on the canvas

    /// Starts a drag: one undo step, and the box it started from.
    public mutating func beginDrag() {
        beginStep()
        var start = Snapshot(crop: crop, base: base)
        // Handles and moves work on an explicit box.
        start.crop.rect = box
        gestureStart = start
    }

    public mutating func endDrag() {
        gestureStart = nil
        endStep()
    }

    /// Moves the box by (`dx`, `dy`), fractions of the long edge along the displayed axes, from where the drag began.
    public mutating func dragMove(dx: Double, dy: Double) {
        guard let start = gestureStart, let rect = start.crop.rect else { return }
        var moved = start.crop
        moved.rect = start.crop.moved(rect, byDisplayDeltaX: dx, y: dy, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        crop = moved
        base = moved.rect
    }

    /// Drags a handle (`handleX`, `handleY` in -1...1), from where the drag began.
    public mutating func dragResize(handleX: Int, handleY: Int, dx: Double, dy: Double) {
        guard let start = gestureStart, let rect = start.crop.rect else { return }
        var resized = start.crop
        resized.rect = start.crop.resized(
            rect, handleX: handleX, handleY: handleY, dx: dx, dy: dy, sourceWidth: sourceWidth, sourceHeight: sourceHeight
        )
        crop = resized
        base = resized.rect
    }

    /// Rotates to `startAngle + delta` degrees (the drag outside the box).
    public mutating func dragRotate(to degrees: Double) {
        setAngle(degrees)
    }
}

// MARK: - Hit testing

public enum CropHit: Equatable, Sendable {
    /// A handle: x and y are -1 / 0 / 1 for left / none / right and top / none / bottom.
    case handle(x: Int, y: Int)
    case inside
    case outside
}

public enum CropHitTest {
    /// What a point is over, for a box drawn upright on screen (`center`, half sizes in points). Handles are grabbed within
    /// `margin` points of an edge or corner; a corner wins over an edge.
    public static func hit(
        point: SIMD2<Double>, center: SIMD2<Double>, halfSize: SIMD2<Double>, margin: Double = 18
    ) -> CropHit {
        let d = point - center
        let nearX = abs(abs(d.x) - halfSize.x) < margin && abs(d.y) < halfSize.y + margin
        let nearY = abs(abs(d.y) - halfSize.y) < margin && abs(d.x) < halfSize.x + margin
        if nearX || nearY {
            let hx = nearX ? (d.x < 0 ? -1 : 1) : 0
            let hy = nearY ? (d.y < 0 ? -1 : 1) : 0
            return .handle(x: hx, y: hy)
        }
        return abs(d.x) < halfSize.x && abs(d.y) < halfSize.y ? .inside : .outside
    }
}

// MARK: - Canvas geometry while editing

public extension CropMapping {
    /// The whole photo turned by `degrees` (clockwise), inside its bounding box: what the canvas shows in crop mode. Positions
    /// in the box's corners are outside the photo, which the shader draws as background.
    static func rotatedFrame(sourceWidth: Double, sourceHeight: Double, degrees: Double) -> CropMapping {
        let width = max(sourceWidth, 1), height = max(sourceHeight, 1)
        var s = 0.0, c = 1.0
        let wrapped = ((degrees.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
        switch wrapped {
        case 0: (s, c) = (0, 1)
        case 90: (s, c) = (1, 0)
        case 180: (s, c) = (0, -1)
        case 270: (s, c) = (-1, 0)
        default:
            let radians = degrees * .pi / 180
            (s, c) = (Foundation.sin(radians), Foundation.cos(radians))
        }
        return CropMapping(
            sourceWidth: width, sourceHeight: height, centerX: width / 2, centerY: height / 2,
            boxWidth: width * abs(c) + height * abs(s), boxHeight: width * abs(s) + height * abs(c),
            sin: s, cos: c, quarterTurns: 0, isAxisAligned: false
        )
    }

    /// Whether a source pixel position is on the photo.
    func isOnPhoto(sourcePixel p: SIMD2<Double>) -> Bool {
        p.x >= 0 && p.x <= sourceWidth && p.y >= 0 && p.y <= sourceHeight
    }
}

/// Where the turned photo and the crop box are on the canvas while editing. The canvas fits the photo's bounding box into
/// the clear area (`ViewportLayout`); positions here are canvas points with the origin at the top left.
public struct CropScreenMap: Equatable, Sendable {
    public let layout: ViewportLayout
    /// The turned photo (`CropMapping.rotatedFrame`).
    public let frame: CropMapping

    public init(canvasSize: CGSize, insets: ViewportLayout.Insets, frame: CropMapping) {
        self.frame = frame
        self.layout = ViewportLayout(
            canvasSize: canvasSize, insets: insets,
            imageSize: CGSize(width: frame.boxWidth, height: frame.boxHeight), zoom: 1, pan: .zero
        )
    }

    /// Canvas points per source pixel.
    public var scale: Double { Double(layout.imageFrame.width) / frame.boxWidth }

    public func screenPoint(ofSourcePixel p: SIMD2<Double>) -> SIMD2<Double> {
        let uv = frame.pictureUV(ofSourcePixel: p)
        let frameRect = layout.imageFrame
        return SIMD2(Double(frameRect.minX) + uv.x * Double(frameRect.width), Double(frameRect.minY) + uv.y * Double(frameRect.height))
    }

    public func sourcePixel(ofScreenPoint q: SIMD2<Double>) -> SIMD2<Double> {
        let frameRect = layout.imageFrame
        return frame.sourcePixel(
            u: (q.x - Double(frameRect.minX)) / Double(frameRect.width),
            v: (q.y - Double(frameRect.minY)) / Double(frameRect.height)
        )
    }

    /// Whether a canvas point is over the photo.
    public func isOnPhoto(screenPoint q: SIMD2<Double>) -> Bool {
        frame.isOnPhoto(sourcePixel: sourcePixel(ofScreenPoint: q))
    }

    /// The upright box on the canvas: centre and half sizes in points.
    public func boxGeometry(_ rect: FrameCrop.Rect) -> (center: SIMD2<Double>, halfSize: SIMD2<Double>) {
        let longEdge = max(frame.sourceWidth, frame.sourceHeight)
        let center = screenPoint(ofSourcePixel: SIMD2(rect.centerX * frame.sourceWidth, rect.centerY * frame.sourceHeight))
        return (center, SIMD2(rect.width * longEdge * scale / 2, rect.height * longEdge * scale / 2))
    }

    /// A drag of `points` on the canvas, as a fraction of the photo's long edge.
    public func fraction(ofPoints points: Double) -> Double {
        points / (scale * max(frame.sourceWidth, frame.sourceHeight))
    }
}

// MARK: - Tilt to Horizon

/// The line of the Tilt to Horizon tool, in canvas points. The line's angle is what Level turns the photo by.
public struct HorizonLine: Equatable, Sendable {
    public static let minRingDistance = 40.0

    public var a: SIMD2<Double>
    public var b: SIMD2<Double>

    public init(a: SIMD2<Double>, b: SIMD2<Double>) {
        self.a = a
        self.b = b
    }

    /// Two rings at 25% and 75% of the photo's width, at half height, level on the canvas.
    public init(map: CropScreenMap) {
        let frame = map.layout.imageFrame
        let y = Double(frame.midY)
        self.a = SIMD2(Double(frame.minX) + 0.25 * Double(frame.width), y)
        self.b = SIMD2(Double(frame.minX) + 0.75 * Double(frame.width), y)
    }

    /// Clockwise degrees from horizontal, as dragged (-180...180, y down).
    public var degrees: Double {
        let d = b - a
        return atan2(d.y, d.x) * 180 / .pi
    }

    /// The line as a tilt of a horizon: brought into (−45°, 45°] by 90° steps, so a steep line levels to vertical.
    public var tilt: Double {
        var phi = degrees.truncatingRemainder(dividingBy: 90)
        if phi > 45 { phi -= 90 }
        if phi <= -45 { phi += 90 }
        return phi
    }

    /// Steeper than 45°: Level makes it vertical.
    public var levelsToVertical: Bool {
        var d = degrees.truncatingRemainder(dividingBy: 180)
        if d > 90 { d -= 180 }
        if d <= -90 { d += 180 }
        return abs(d) > 45
    }

    /// The correction Level applies, in degrees (clockwise positive); minus the line's tilt.
    public var correction: Double { -tilt }

    public enum Grab: Equatable, Sendable { case ringA, ringB, line }

    /// What a point grabs: a ring within `ringRadius`, else the line within `lineSlop`.
    public func grab(at p: SIMD2<Double>, ringRadius: Double = 26, lineSlop: Double = 16) -> Grab? {
        let da = simd_length(p - a), db = simd_length(p - b)
        if min(da, db) < ringRadius { return da <= db ? .ringA : .ringB }
        let d = b - a
        let length = simd_length(d)
        guard length > 1e-9 else { return nil }
        // The whole line is draggable, not just the part between the rings.
        let distance = abs(d.x * (p.y - a.y) - d.y * (p.x - a.x)) / length
        return distance < lineSlop ? .line : nil
    }

    /// Moves one ring to `target`, as far as it stays on the photo and 40 pt from the other ring.
    public mutating func moveRing(_ grab: Grab, to target: SIMD2<Double>, isOnPhoto: (SIMD2<Double>) -> Bool) {
        guard grab != .line else { return }
        let other = grab == .ringA ? b : a
        let current = grab == .ringA ? a : b
        func valid(_ p: SIMD2<Double>) -> Bool { isOnPhoto(p) && simd_length(p - other) >= Self.minRingDistance }
        let moved = Self.farthest(from: current, toward: target, valid: valid)
        if grab == .ringA { a = moved } else { b = moved }
    }

    /// Translates the whole line by `delta`, as far as both rings stay on the photo.
    public mutating func move(by delta: SIMD2<Double>, from start: HorizonLine, isOnPhoto: (SIMD2<Double>) -> Bool) {
        func valid(_ t: Double) -> Bool { isOnPhoto(start.a + delta * t) && isOnPhoto(start.b + delta * t) }
        var t = 1.0
        if !valid(1) {
            var lo = 0.0, hi = 1.0
            for _ in 0..<30 {
                let mid = (lo + hi) / 2
                if valid(mid) { lo = mid } else { hi = mid }
            }
            t = lo
        }
        a = start.a + delta * t
        b = start.b + delta * t
    }

    /// The last valid point on the way from `from` (assumed valid) to `to`.
    private static func farthest(from: SIMD2<Double>, toward to: SIMD2<Double>, valid: (SIMD2<Double>) -> Bool) -> SIMD2<Double> {
        if valid(to) { return to }
        var lo = 0.0, hi = 1.0
        for _ in 0..<30 {
            let mid = (lo + hi) / 2
            if valid(from + (to - from) * mid) { lo = mid } else { hi = mid }
        }
        return from + (to - from) * lo
    }
}

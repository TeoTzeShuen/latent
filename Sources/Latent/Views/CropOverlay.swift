import AppKit
import FilmSimCore
import QuartzCore
import SwiftUI
import simd

/// The crop box, its grid and handles, or the Tilt to Horizon line, drawn above the canvas and handling its own mouse. It uses
/// the canvas's insets, so the two agree on where the turned photo is (`CropScreenMap`). The canvas gets no crop gestures.
final class CropOverlayView: NSView {
    weak var session: CropSession?
    var insets = ViewportLayout.Insets()
    private var editor: CropEditor?
    private var mode: CropSession.Mode = .crop
    private var horizon: HorizonLine?
    private var degrees = 0.0
    private var isRotating = false
    private var animating = false
    private var isPlacingLine = false

    private enum Drag {
        case resize(x: Int, y: Int, from: SIMD2<Double>)
        case move(from: SIMD2<Double>)
        case rotate(center: SIMD2<Double>, startAngle: Double, startDegrees: Double)
        case ring(HorizonLine.Grab)
        case line(from: SIMD2<Double>, start: HorizonLine)
    }
    private var drag: Drag?

    // Dark under-strokes keep every white or amber line readable over a bright sky.
    private let dim = CAShapeLayer()
    private let borderShadow = CAShapeLayer()
    private let border = CAShapeLayer()
    private let gridShadow = CAShapeLayer()
    private let grid = CAShapeLayer()
    private let handlesShadow = CAShapeLayer()
    private let handles = CAShapeLayer()
    private let lineShadow = CAShapeLayer()
    private let line = CAShapeLayer()
    private let ringsShadow = CAShapeLayer()
    private let rings = CAShapeLayer()

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        let amber = NSColor(calibratedRed: 0.95, green: 0.67, blue: 0.25, alpha: 1).cgColor
        let shadow = NSColor.black.withAlphaComponent(0.55).cgColor
        let white = NSColor.white.cgColor
        dim.fillRule = .evenOdd
        dim.fillColor = NSColor(calibratedRed: 0.063, green: 0.063, blue: 0.075, alpha: 0.66).cgColor
        func style(_ layer: CAShapeLayer, stroke: CGColor, width: CGFloat) {
            layer.fillColor = nil
            layer.strokeColor = stroke
            layer.lineWidth = width
        }
        style(borderShadow, stroke: shadow, width: 3)
        style(border, stroke: white, width: 1.2)
        style(gridShadow, stroke: shadow, width: 2.2)
        style(grid, stroke: NSColor.white.withAlphaComponent(0.55).cgColor, width: 1)
        style(handlesShadow, stroke: shadow, width: 6)
        style(handles, stroke: white, width: 4)
        style(lineShadow, stroke: shadow, width: 4.5)
        style(line, stroke: amber, width: 1.5)
        style(ringsShadow, stroke: shadow, width: 5)
        style(rings, stroke: amber, width: 2.5)
        for layer in [dim, borderShadow, border, gridShadow, grid, handlesShadow, handles, lineShadow, line, ringsShadow, rings] {
            layer.actions = ["path": NSNull(), "hidden": NSNull()]
            self.layer?.addSublayer(layer)
        }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil
        ))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - State from SwiftUI

    func update(
        session: CropSession, editor: CropEditor, mode: CropSession.Mode, horizon: HorizonLine?, degrees: Double,
        isRotating: Bool, animating: Bool, insets: ViewportLayout.Insets
    ) {
        self.session = session
        self.editor = editor
        self.mode = mode
        self.horizon = horizon
        self.degrees = degrees
        self.isRotating = isRotating
        self.animating = animating
        self.insets = insets
        refresh()
        placeLineIfNeeded()
        setAccessibilityLabel(mode == .horizon
            ? "Tilt to Horizon line. Drag the rings onto the horizon."
            : "Crop box, \(CropSession.summary(of: editor.result))")
        setAccessibilityValue(mode == .horizon ? horizon.map { "Correction \(CropSession.signed($0.correction))" } : CropSession.signed(editor.crop.angle))
    }

    override func layout() {
        super.layout()
        refresh()
        placeLineIfNeeded()
    }

    /// Tilt to Horizon starts with a level line across the photo; it needs the canvas to know where. A new overlay is updated
    /// before it has a size, so layout asks too. Placed a moment later, because the session can't change during a view update.
    private func placeLineIfNeeded() {
        guard mode == .horizon, horizon == nil, bounds.width > 1, bounds.height > 1, !isPlacingLine else { return }
        isPlacingLine = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            isPlacingLine = false
            guard let session, session.mode == .horizon, session.horizon == nil else { return }
            session.horizon = HorizonLine(map: screenMap)
        }
    }

    private var screenMap: CropScreenMap {
        let frame = CropMapping.rotatedFrame(
            sourceWidth: editor?.sourceWidth ?? 1, sourceHeight: editor?.sourceHeight ?? 1, degrees: degrees
        )
        return CropScreenMap(canvasSize: bounds.size, insets: insets, frame: frame)
    }

    // MARK: - Drawing

    private func refresh() {
        guard let editor, bounds.width > 1, bounds.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let map = screenMap
        let showBox = mode == .crop && !animating
        for layer in [dim, borderShadow, border, gridShadow, grid, handlesShadow, handles] { layer.isHidden = !showBox }
        for layer in [lineShadow, line, ringsShadow, rings] { layer.isHidden = mode != .horizon }

        if showBox {
            let geometry = map.boxGeometry(editor.box)
            let rect = CGRect(
                x: geometry.center.x - geometry.halfSize.x, y: geometry.center.y - geometry.halfSize.y,
                width: geometry.halfSize.x * 2, height: geometry.halfSize.y * 2
            )
            let dimPath = CGMutablePath()
            dimPath.addRect(bounds)
            dimPath.addRect(rect)
            dim.path = dimPath
            let boxPath = CGPath(rect: rect, transform: nil)
            border.path = boxPath
            borderShadow.path = boxPath

            let n = isRotating ? 8 : 3
            let lines = CGMutablePath()
            for i in 1..<n {
                let f = CGFloat(i) / CGFloat(n)
                lines.move(to: CGPoint(x: rect.minX + rect.width * f, y: rect.minY))
                lines.addLine(to: CGPoint(x: rect.minX + rect.width * f, y: rect.maxY))
                lines.move(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * f))
                lines.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * f))
            }
            grid.path = lines
            gridShadow.path = lines

            // Corner brackets and a tick in the middle of each edge, just outside the box.
            let h = CGMutablePath()
            let k = min(20, rect.width / 3, rect.height / 3), o: CGFloat = 2, t: CGFloat = 12
            let l = rect.minX - o, r = rect.maxX + o, top = rect.minY - o, b = rect.maxY + o
            h.move(to: CGPoint(x: l, y: top + k)); h.addLine(to: CGPoint(x: l, y: top)); h.addLine(to: CGPoint(x: l + k, y: top))
            h.move(to: CGPoint(x: r - k, y: top)); h.addLine(to: CGPoint(x: r, y: top)); h.addLine(to: CGPoint(x: r, y: top + k))
            h.move(to: CGPoint(x: r, y: b - k)); h.addLine(to: CGPoint(x: r, y: b)); h.addLine(to: CGPoint(x: r - k, y: b))
            h.move(to: CGPoint(x: l + k, y: b)); h.addLine(to: CGPoint(x: l, y: b)); h.addLine(to: CGPoint(x: l, y: b - k))
            h.move(to: CGPoint(x: rect.midX - t, y: top)); h.addLine(to: CGPoint(x: rect.midX + t, y: top))
            h.move(to: CGPoint(x: rect.midX - t, y: b)); h.addLine(to: CGPoint(x: rect.midX + t, y: b))
            h.move(to: CGPoint(x: l, y: rect.midY - t)); h.addLine(to: CGPoint(x: l, y: rect.midY + t))
            h.move(to: CGPoint(x: r, y: rect.midY - t)); h.addLine(to: CGPoint(x: r, y: rect.midY + t))
            handles.path = h
            handlesShadow.path = h
        }

        if mode == .horizon, let horizon {
            let d = horizon.b - horizon.a
            let length = max(simd_length(d), 1e-6)
            let reach = Double(max(bounds.width, bounds.height)) * 2
            let u = d / length
            let p0 = horizon.a - u * reach, p1 = horizon.b + u * reach
            let path = CGMutablePath()
            path.move(to: CGPoint(x: p0.x, y: p0.y))
            path.addLine(to: CGPoint(x: p1.x, y: p1.y))
            line.path = path
            lineShadow.path = path
            let ringPath = CGMutablePath()
            for p in [horizon.a, horizon.b] {
                ringPath.addEllipse(in: CGRect(x: p.x - 13, y: p.y - 13, width: 26, height: 26))
            }
            rings.path = ringPath
            ringsShadow.path = ringPath
        } else if mode == .horizon {
            for layer in [lineShadow, line, ringsShadow, rings] { layer.isHidden = true }
        }
    }

    // MARK: - Mouse

    private func point(_ event: NSEvent) -> SIMD2<Double> {
        let p = convert(event.locationInWindow, from: nil)
        return SIMD2(Double(p.x), Double(p.y))
    }

    private func hit(at p: SIMD2<Double>) -> CropHit? {
        guard let editor, mode == .crop, !animating else { return nil }
        let geometry = screenMap.boxGeometry(editor.box)
        return CropHitTest.hit(point: p, center: geometry.center, halfSize: geometry.halfSize)
    }

    override func mouseDown(with event: NSEvent) {
        // Clicking the canvas ends typing in a field (which commits it), so the keys work again.
        window?.makeFirstResponder(nil)
        guard let session, !animating else { return }
        // What was typed is in the session now, but comes back from SwiftUI only later: grab the box as it is after it.
        let editor = session.editor
        self.editor = editor
        degrees = session.displayedDegrees
        let p = point(event)
        switch mode {
        case .crop:
            session.editor.beginDrag()
            switch hit(at: p) {
            case let .handle(x, y)?:
                drag = .resize(x: x, y: y, from: p)
            case .inside?:
                drag = .move(from: p)
                NSCursor.closedHand.set()
            default:
                let center = screenMap.boxGeometry(editor.box).center
                drag = .rotate(
                    center: center, startAngle: atan2(p.y - center.y, p.x - center.x), startDegrees: editor.crop.angle
                )
                session.isRotating = true
            }
        case .horizon:
            guard let line = session.horizon, let grab = line.grab(at: p) else { return }
            drag = grab == .line ? .line(from: p, start: line) : .ring(grab)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let session, let drag else { return }
        let p = point(event)
        let map = screenMap
        switch drag {
        case let .resize(x, y, from):
            let d = p - from
            session.editor.dragResize(handleX: x, handleY: y, dx: map.fraction(ofPoints: d.x), dy: map.fraction(ofPoints: d.y))
        case let .move(from):
            let d = p - from
            session.editor.dragMove(dx: map.fraction(ofPoints: d.x), dy: map.fraction(ofPoints: d.y))
        case let .rotate(center, startAngle, startDegrees):
            var delta = (atan2(p.y - center.y, p.x - center.x) - startAngle) * 180 / .pi
            while delta > 180 { delta -= 360 }
            while delta < -180 { delta += 360 }
            session.editor.dragRotate(to: startDegrees + delta)
        case let .ring(grab):
            session.horizon?.moveRing(grab, to: p, isOnPhoto: { map.isOnPhoto(screenPoint: $0) })
        case let .line(from, start):
            session.horizon?.move(by: p - from, from: start, isOnPhoto: { map.isOnPhoto(screenPoint: $0) })
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let session else { return }
        if drag != nil, mode == .crop { session.editor.endDrag() }
        session.isRotating = false
        drag = nil
        updateCursor(at: point(event))
    }

    override func mouseMoved(with event: NSEvent) { updateCursor(at: point(event)) }
    override func cursorUpdate(with event: NSEvent) { updateCursor(at: point(event)) }

    private func updateCursor(at p: SIMD2<Double>) {
        if mode == .horizon {
            (session?.horizon?.grab(at: p) == nil ? NSCursor.arrow : NSCursor.pointingHand).set()
            return
        }
        switch hit(at: p) {
        case let .handle(x, y)?:
            Self.resizeCursor(x: x, y: y).set()
        case .inside?:
            NSCursor.openHand.set()
        case .outside?:
            NSCursor.crosshair.set()
        case nil:
            NSCursor.arrow.set()
        }
    }

    private static func resizeCursor(x: Int, y: Int) -> NSCursor {
        switch (x, y) {
        case (_, 0): return .resizeLeftRight
        case (0, _): return .resizeUpDown
        case (-1, -1): return .frameResize(position: .topLeft, directions: .all)
        case (1, -1): return .frameResize(position: .topRight, directions: .all)
        case (-1, 1): return .frameResize(position: .bottomLeft, directions: .all)
        default: return .frameResize(position: .bottomRight, directions: .all)
        }
    }

    // The canvas below must not zoom or pan in crop mode.
    override func scrollWheel(with event: NSEvent) {}
    override func magnify(with event: NSEvent) {}
}

struct CropOverlayRepresentable: NSViewRepresentable {
    let session: CropSession
    let editor: CropEditor
    let mode: CropSession.Mode
    let horizon: HorizonLine?
    let degrees: Double
    let isRotating: Bool
    let animating: Bool
    let insets: ViewportLayout.Insets

    func makeNSView(context: Context) -> CropOverlayView { CropOverlayView(frame: .zero) }

    func updateNSView(_ view: CropOverlayView, context: Context) {
        view.update(
            session: session, editor: editor, mode: mode, horizon: horizon, degrees: degrees, isRotating: isRotating,
            animating: animating, insets: insets
        )
    }
}

/// Bottom capsule of Tilt to Horizon: what to do, the correction that will be applied, Cancel and Level.
struct HorizonCapsule: View {
    @Bindable var model: DarkroomViewModel
    let session: CropSession

    var body: some View {
        let line = session.horizon
        HStack(spacing: 12) {
            Text(line?.levelsToVertical == true ? "Drag the rings onto a vertical edge" : "Drag the rings onto the horizon")
            Text(CropSession.signed(line?.correction ?? 0))
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(DarkroomTheme.amber)
                .frame(minWidth: 52)
                .accessibilityLabel("Correction \(CropSession.signed(line?.correction ?? 0))")
            Button("Cancel") { model.cancelHorizon() }
                .help("Back to the crop box (Esc)")
            Button("Level") { model.levelHorizon() }
                .buttonStyle(.glassProminent)
                .tint(DarkroomTheme.amber)
                .foregroundStyle(.black.opacity(0.85))
                .help("Turn the photo by this amount (Return)")
        }
        .font(.system(size: 12))
        .floatingCapsule()
    }
}

/// The angle, shown on the canvas while it is being changed.
struct RotationReadout: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold).monospacedDigit())
            .floatingCapsule()
            .accessibilityHidden(true)
    }
}

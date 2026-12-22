import AppKit
import FilmSimCore
import SwiftUI
import Testing
import simd
@testable import Latent

private final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

/// The crop panel and canvas overlay in a window that is never shown.
@MainActor private final class CropWindow {
    let session = CropSession(frameID: UUID(), entry: nil, sourceWidth: 6000, sourceHeight: 4000, fullWidth: 6000, fullHeight: 4000)
    let window: NSWindow

    private struct Content: View {
        let model: DarkroomViewModel
        let session: CropSession
        var body: some View {
            HStack(spacing: 0) {
                CropOverlayRepresentable(
                    session: session, editor: session.editor, mode: session.mode, horizon: session.horizon,
                    degrees: session.displayedDegrees, isRotating: session.isRotating, animating: false, insets: .init()
                )
                CropPanel(model: model, session: session).frame(width: 300)
            }
        }
    }

    init(_ model: DarkroomViewModel) {
        _ = NSApplication.shared
        let size = CGSize(width: 1000, height: 700)
        window = KeyWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Content(model: model, session: session))
        update()
    }

    func update() { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }

    private func views<T: NSView>(_ type: T.Type, in view: NSView? = nil) -> [T] {
        let view = view ?? window.contentView!
        return ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    var overlay: CropOverlayView { views(CropOverlayView.self)[0] }
    var slider: LatentNSSlider { views(LatentNSSlider.self)[0] }

    /// Types into the field with this VoiceOver label, without Return.
    func type(_ text: String, into label: String) throws {
        let field = try #require(views(NSTextField.self).first { $0.accessibilityLabel() == label })
        window.makeFirstResponder(field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    var isTyping: Bool { (window.firstResponder as? NSTextView)?.isFieldEditor == true }

    func mouse(_ type: NSEvent.EventType, _ p: SIMD2<Double>) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: overlay.convert(NSPoint(x: p.x, y: p.y), to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        )!
    }

    func drag(from: SIMD2<Double>, to: SIMD2<Double>) {
        overlay.mouseDown(with: mouse(.leftMouseDown, from))
        overlay.mouseDragged(with: mouse(.leftMouseDragged, to))
        overlay.mouseUp(with: mouse(.leftMouseUp, to))
    }
}

/// REVIEW.md M45, M46: a number still being typed counts as soon as something else is used, and the last action wins.
extension WorkSafetyTests {
@MainActor @Suite struct CropTypingTests {
    private let angle = "Angle in degrees"

    private func open() async throws -> CropWindow { CropWindow(try await TestApp().model) }

    @Test func aTypedAngleIsWhereTheRotateDragStarts() async throws {
        let crop = try await open()
        defer { crop.window.close() }
        crop.session.choose(chip: "1:1")
        crop.update()
        try crop.type("20", into: angle)
        crop.drag(from: SIMD2(5, 350), to: SIMD2(5, 345))
        #expect(!crop.isTyping)
        #expect(abs(crop.session.editor.crop.angle - 20) < 2)
        #expect(crop.session.editor.crop.angle != 20)
        // Two steps: the typed angle, then the drag.
        crop.session.undo()
        #expect(crop.session.editor.crop.angle == 20)
        crop.session.undo()
        #expect(crop.session.editor.crop.angle == 0)
    }

    @Test func aTypedRatioIsTheBoxThatGetsGrabbed() async throws {
        let crop = try await open()
        defer { crop.window.close() }
        crop.session.choose(chip: "Custom")
        crop.session.setCustomRatio(7, 6)
        crop.update()
        try crop.type("1", into: "Custom ratio width")
        // The middle of the old box's right half is outside the new, narrow box, so this turns the photo.
        crop.drag(from: SIMD2(550, 350), to: SIMD2(550, 300))
        #expect(crop.session.editor.crop.ratio == .fixed(1, 6))
        #expect(crop.session.editor.crop.angle != 0)
    }

    @Test func aSliderDragAfterTypingWins() async throws {
        let crop = try await open()
        defer { crop.window.close() }
        try crop.type("5", into: angle)
        crop.slider.onDragChange?(true)
        crop.session.sliderMoved(to: 23.2)
        crop.slider.onDragChange?(false)
        NumberField.endTyping(commit: true) // Done
        #expect(crop.session.editor.crop.angle == 23.2)
        crop.session.undo()
        #expect(crop.session.editor.crop.angle == 5)
    }

    @Test func everyOtherControlTakesTheTypedNumberFirst() async throws {
        let model = try await TestApp().model
        func check(_ expected: (FrameCrop) -> Bool, typing text: String = "5", _ use: (CropSession) -> Void) throws {
            let crop = CropWindow(model)
            defer { crop.window.close() }
            crop.session.choose(chip: "3:2")
            crop.update()
            try crop.type(text, into: angle)
            use(crop.session)
            NumberField.endTyping(commit: true) // Done
            #expect(expected(crop.session.editor.crop), "\(crop.session.editor.crop)")
        }
        try check({ $0.angle == 5 && $0.ratio == .fixed(16, 9) }) { $0.choose(chip: "16:9") }
        try check({ $0.angle == 5 && $0.ratio == .fixed(2, 3) }) { $0.swapOrientation() }
        try check({ $0.angle == 5 && $0.quarterTurns == 1 }) { $0.turn(clockwise: true) }
        try check({ $0.angle == 10 }) { $0.sliderMoved(to: 10) }
        // Undo takes back what was typed.
        try check({ $0.angle == 0 && $0.ratio == .fixed(3, 2) }) { $0.undo() }
    }

    @Test func tiltToHorizonStartsFromTheTypedAngle() async throws {
        let app = try await TestApp()
        let model = app.model
        model.previewGrainEnabled = false
        try await app.open(try app.photo("a.tif"))
        model.beginCrop()
        let session = try #require(model.cropSession)
        let window = CropWindow(model)
        defer { window.window.close() }
        // The panel of the model's own session.
        window.window.contentView = NSHostingView(rootView: CropPanel(model: model, session: session))
        window.update()
        try window.type("5", into: angle)
        model.startHorizon()
        #expect(session.mode == .horizon)
        #expect(session.editor.crop.angle == 5)
        model.endCropSession(apply: true)
        #expect(model.crop?.angle == 5)
    }
}
}

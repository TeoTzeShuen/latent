import AppKit
import FilmSimCore
import Foundation
import Observation

/// One crop session on the active photo (spec `docs/specs/crop.md`): the draft being edited, the Tilt to Horizon line and the
/// view-only state. `model.crop` changes only when the session ends with Done; the logic that can be tested without a window
/// lives in `CropEditor`.
@MainActor
@Observable
final class CropSession {
    enum Mode: Equatable {
        case crop
        case horizon
    }

    let frameID: UUID
    var editor: CropEditor
    var mode: Mode = .crop
    /// The line of Tilt to Horizon, in canvas points; made by the overlay once it knows the canvas.
    var horizon: HorizonLine?
    /// A rotate drag or the angle slider is moving: the grid is 8 × 8 and the angle is shown on the canvas.
    var isRotating = false
    /// Set while Level turns the photo; the canvas shows this rotation instead of the draft's.
    var animatedDegrees: Double?
    /// The Custom chip is chosen, even if its numbers match a preset.
    var customChosen: Bool
    /// A slider drag has opened an undo step that its end closes.
    var sliderStepOpen = false
    /// Size of the full photo, for the output size shown in the panel.
    let fullWidth: Int
    let fullHeight: Int

    /// Remembered across launches.
    static let customRatioKey = "cropCustomRatio"
    var customRatio: (Double, Double) = CropSession.storedCustomRatio() {
        didSet { UserDefaults.standard.set([customRatio.0, customRatio.1], forKey: Self.customRatioKey) }
    }

    static let presets: [(name: String, ratio: CropRatio)] = [
        ("Original", .original), ("Free", .free), ("1:1", .fixed(1, 1)), ("5:4", .fixed(5, 4)), ("4:3", .fixed(4, 3)),
        ("3:2", .fixed(3, 2)), ("16:9", .fixed(16, 9)), ("65:24", .fixed(65, 24)),
    ]

    init(frameID: UUID, entry: FrameCrop?, sourceWidth: Double, sourceHeight: Double, fullWidth: Int, fullHeight: Int) {
        self.frameID = frameID
        let editor = CropEditor(entry: entry, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        self.editor = editor
        self.fullWidth = fullWidth
        self.fullHeight = fullHeight
        if case let .fixed(a, b) = editor.crop.ratio, Self.presetName(for: editor.crop.ratio) == nil {
            customChosen = true
            customRatio = (a, b)
        } else {
            customChosen = false
        }
    }

    private static func storedCustomRatio() -> (Double, Double) {
        if let stored = UserDefaults.standard.array(forKey: customRatioKey) as? [Double], stored.count == 2,
           CropRatio.fixed(stored[0], stored[1]).isValid {
            return (stored[0], stored[1])
        }
        return (7, 6)
    }

    // MARK: - Reading

    /// The rotation the canvas shows, in degrees.
    var displayedDegrees: Double { animatedDegrees ?? editor.totalDegrees }

    /// Name of the preset chip for `ratio`, nil for a ratio that is none of them (portrait presets count).
    static func presetName(for ratio: CropRatio) -> String? {
        switch ratio {
        case .original: return "Original"
        case .free: return "Free"
        case let .fixed(a, b):
            let key = (max(a, b), min(a, b))
            return presets.first { preset in
                if case let .fixed(pa, pb) = preset.ratio { return pa == key.0 && pb == key.1 }
                return false
            }?.name
        }
    }

    /// The chip that is on: Custom if chosen, else the preset the ratio matches.
    var selectedChip: String {
        if customChosen { return "Custom" }
        return Self.presetName(for: editor.crop.ratio) ?? "Custom"
    }

    var angleText: String { Self.signed(editor.crop.angle) }

    static func signed(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return (rounded < 0 ? "−" : rounded > 0 ? "+" : "") + String(format: "%.1f", abs(rounded)) + "°"
    }

    /// "Full frame" or "3:2 · −3.4°".
    var summary: String { Self.summary(of: editor.result) }

    static func summary(of crop: FrameCrop?) -> String {
        guard let crop else { return "Full frame" }
        let parts = crop.summaryParts
        return parts.isEmpty ? "Cropped" : parts.joined(separator: " · ")
    }

    // MARK: - Panel actions

    /// Buttons and sliders don't take the keyboard focus, so a number may still be being typed. It counts first, and the action
    /// used now comes after it.
    private func finishTyping() { NumberField.endTyping(commit: true) }

    func choose(chip name: String) {
        guard mode == .crop else { return }
        finishTyping()
        if name == "Custom" {
            customChosen = true
            editor.selectRatio(.fixed(customRatio.0, customRatio.1))
            showAppliedCustomRatio()
        } else if let preset = Self.presets.first(where: { $0.name == name }) {
            customChosen = false
            editor.selectRatio(preset.ratio)
        }
    }

    /// Applies typed numbers for the custom ratio, if they are allowed; false = keep the last valid ratio.
    @discardableResult
    func setCustomRatio(_ a: Double, _ b: Double) -> Bool {
        guard CropRatio.fixed(a, b).isValid else { return false }
        // Choosing a ratio again would put back its largest box and undo a resize by hand.
        guard editor.crop.ratio != .fixed(a, b) else { return true }
        customRatio = (a, b)
        customChosen = true
        editor.selectRatio(.fixed(a, b), asWritten: true)
        return true
    }

    /// Choosing Custom keeps the box's orientation, so the remembered numbers may be turned: the fields show what the crop has.
    private func showAppliedCustomRatio() {
        if case let .fixed(a, b) = editor.crop.ratio { customRatio = (a, b) }
    }

    func swapOrientation() {
        guard mode == .crop else { return }
        finishTyping()
        editor.swapOrientation()
        if customChosen { customRatio = (customRatio.1, customRatio.0) }
    }

    func turn(clockwise: Bool) {
        guard mode == .crop else { return }
        finishTyping()
        editor.turn(clockwise: clockwise)
        if customChosen { customRatio = (customRatio.1, customRatio.0) }
    }

    func reset() {
        guard mode == .crop else { return }
        customChosen = false
        editor.reset()
    }

    func commitAngle(_ degrees: Double) {
        guard mode == .crop else { return }
        editor.commitAngle(degrees)
    }

    /// The slider's value. A drag changes it many times as one step; a key press or VoiceOver nudge is a step of its own.
    func sliderMoved(to degrees: Double) {
        guard mode == .crop else { return }
        if sliderStepOpen {
            editor.setAngle(degrees)
        } else {
            finishTyping()
            editor.commitAngle(degrees)
        }
    }

    func sliderDragChanged(_ dragging: Bool) {
        if dragging {
            finishTyping()
            editor.beginStep()
            sliderStepOpen = true
            isRotating = true
        } else {
            sliderStepOpen = false
            editor.endStep()
            isRotating = false
        }
    }

    func undo() {
        guard mode == .crop else { return }
        finishTyping()
        guard editor.undo() else { return }
        syncCustomChip()
    }

    func redo() {
        guard mode == .crop else { return }
        finishTyping()
        guard editor.redo() else { return }
        syncCustomChip()
    }

    /// After undo, the Custom chip follows the restored ratio.
    private func syncCustomChip() {
        if case let .fixed(a, b) = editor.crop.ratio, Self.presetName(for: editor.crop.ratio) == nil {
            customChosen = true
            customRatio = (a, b)
        } else if customChosen, Self.presetName(for: editor.crop.ratio) != nil {
            customChosen = false
        }
    }
}

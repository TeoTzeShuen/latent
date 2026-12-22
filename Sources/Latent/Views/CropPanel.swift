import AppKit
import FilmSimCore
import SwiftUI

// MARK: - Card at rest

extension InspectorSidebar {
    /// "Crop & Tilt", first in the inspector: framing comes before film choices.
    var cropTiltSection: some View {
        InspectorSectionCard(model: model, section: .cropTilt) {
            HStack(spacing: 8) {
                Button {
                    model.beginCrop()
                } label: {
                    Text("Crop  R").frame(maxWidth: .infinity)
                }
                .help("Crop and tilt this photo (R)")
                .accessibilityLabel("Crop")
                .accessibilityHint("Opens crop mode. Shortcut R.")
                Button {
                    model.beginCrop(horizon: true)
                } label: {
                    Text("Tilt to Horizon").frame(maxWidth: .infinity)
                }
                .help("Draw a line along the horizon and level the photo")
                .accessibilityLabel("Tilt to Horizon")
            }
            .controlSize(.small)
            .disabled(!model.canCrop)

            HStack {
                Text(CropSession.summary(of: model.crop))
                    .font(InspectorStyle.valueFont)
                    .foregroundStyle(DarkroomTheme.secondaryText)
                Spacer(minLength: 6)
                if let size = model.activeFrame?.croppedSize {
                    Text("\(size.width.formatted()) × \(size.height.formatted())")
                        .font(InspectorStyle.valueFont)
                        .foregroundStyle(DarkroomTheme.secondaryText)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Framing: \(CropSession.summary(of: model.crop))")
            .accessibilityValue(model.activeFrame?.croppedSize.map { "\($0.width) by \($0.height) pixels" } ?? "")
        }
    }
}

// MARK: - Crop mode panel

/// The inspector while a crop session is open: aspect ratio, tilt, output size, and Reset / Cancel / Done. The film can't be
/// changed here, so a session is always one clean history step.
struct CropPanel: View {
    @Bindable var model: DarkroomViewModel
    let session: CropSession

    private var editing: Bool { session.mode == .crop }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ratioCard
                tiltCard
                sizeCard
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .safeAreaBar(edge: .bottom) {
            footer.padding(10)
        }
    }

    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 12.5, weight: .semibold))
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 14))
        .disabled(!editing)
    }

    // MARK: Aspect ratio

    private var ratioCard: some View {
        card("Aspect Ratio") {
            let names = CropSession.presets.map(\.name) + ["Custom"]
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                ForEach(names, id: \.self) { name in
                    RatioChip(name: name, isOn: session.selectedChip == name) { session.choose(chip: name) }
                }
            }
            if session.selectedChip == "Custom" {
                HStack(spacing: 6) {
                    Text("Custom ratio").font(InspectorStyle.labelFont)
                    Spacer(minLength: 6)
                    NumberField(
                        text: Self.plain(session.customRatio.0), label: "Custom ratio width", width: 50,
                        commit: { applyCustom(width: $0, height: nil) }
                    )
                    Text(":").foregroundStyle(DarkroomTheme.secondaryText)
                    NumberField(
                        text: Self.plain(session.customRatio.1), label: "Custom ratio height", width: 50,
                        commit: { applyCustom(width: nil, height: $0) }
                    )
                }
            }
            Button {
                session.swapOrientation()
            } label: {
                Text("Swap Portrait / Landscape  X").frame(maxWidth: .infinity)
            }
            .controlSize(.small)
            .disabled(!session.editor.canSwapOrientation)
            .help("Turn the box between portrait and landscape (X)")
            .accessibilityLabel("Swap portrait and landscape")
        }
    }

    private static func plain(_ value: Double) -> String {
        value == value.rounded() ? String(format: "%.0f", value) : String(format: "%g", value)
    }

    /// A typed ratio side: accepted if the pair is allowed (0.1 to 100, not more than 10 : 1), else the last valid one stays.
    private func applyCustom(width: String?, height: String?) {
        let current = session.customRatio
        let w = width.flatMap(Self.number) ?? current.0
        let h = height.flatMap(Self.number) ?? current.1
        session.setCustomRatio(w, h)
    }

    static func number(_ text: String) -> Double? {
        Double(text.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces))
    }

    // MARK: Tilt

    private var tiltCard: some View {
        card("Tilt") {
            HStack {
                Text("Angle").font(InspectorStyle.labelFont)
                Spacer(minLength: 6)
                NumberField(text: session.angleText, label: "Angle in degrees", width: 70, alignment: .right, commit: { text in
                    let cleaned = text.replacingOccurrences(of: "−", with: "-").replacingOccurrences(of: "°", with: "")
                        .replacingOccurrences(of: "+", with: "")
                    if let value = Self.number(cleaned), value.isFinite { session.commitAngle(value) }
                })
            }
            LatentSlider(
                value: Binding(
                    get: { Float(session.editor.crop.angle) },
                    set: { session.sliderMoved(to: Double($0)) }
                ),
                range: -45...45, step: 0.1, fillOrigin: 0,
                accessibilityLabel: "Tilt angle", accessibilityValueText: session.angleText,
                onDragChange: { session.sliderDragChanged($0) }
            )
            .frame(height: 18)
            Button {
                model.startHorizon()
            } label: {
                Text("Tilt to Horizon  H").frame(maxWidth: .infinity)
            }
            .controlSize(.small)
            .help("Draw a line along the horizon and level the photo (H)")
            .accessibilityLabel("Tilt to Horizon")
            HStack(spacing: 8) {
                Button {
                    session.turn(clockwise: false)
                } label: {
                    Label("90°", systemImage: "rotate.left").frame(maxWidth: .infinity)
                }
                .help("Turn the photo 90° counter-clockwise")
                .accessibilityLabel("Turn 90 degrees counter-clockwise")
                Button {
                    session.turn(clockwise: true)
                } label: {
                    Label("90°", systemImage: "rotate.right").frame(maxWidth: .infinity)
                }
                .help("Turn the photo 90° clockwise")
                .accessibilityLabel("Turn 90 degrees clockwise")
            }
            .controlSize(.small)
        }
    }

    // MARK: Output size

    private var sizeCard: some View {
        card("Output") {
            let size = session.editor.outputSize(fullWidth: session.fullWidth, fullHeight: session.fullHeight)
            HStack {
                Text("Output size").font(InspectorStyle.labelFont)
                Spacer(minLength: 6)
                Text("\(size.width.formatted()) × \(size.height.formatted())")
                    .font(InspectorStyle.valueFont)
                    .foregroundStyle(DarkroomTheme.secondaryText)
            }
            .accessibilityElement(children: .combine)
            Text("The film is developed on the whole photo first, so grain and halation don't change with the crop.")
                .font(.system(size: 10.5))
                .foregroundStyle(DarkroomTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Button("Reset") {
                NumberField.endTyping(commit: false)
                session.reset()
            }
                .disabled(!editing || session.editor.isAtFullFrame)
                .help("Full frame, 0°, Original")
            Button("Cancel") { model.endCropSession(apply: false) }
                .disabled(!editing)
                .help("Leave without changing the crop (Esc)")
            Button("Done") { model.endCropSession(apply: true) }
                .buttonStyle(.glassProminent)
                .tint(DarkroomTheme.amber)
                .foregroundStyle(.black.opacity(0.85))
                .disabled(!editing)
                .help("Apply the crop (Return)")
        }
        .frame(maxWidth: .infinity)
    }
}

/// One aspect-ratio choice. Amber when chosen.
private struct RatioChip: View {
    let name: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(name)
                .font(.system(size: 11.5, weight: isOn ? .semibold : .regular))
                .frame(maxWidth: .infinity, minHeight: 22)
                .foregroundStyle(isOn ? Color.white : Color.primary)
                .background(isOn ? DarkroomTheme.amberFill : Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name == "Custom" ? "Custom ratio" : "Aspect ratio \(name)")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// A small text field that commits on Return or when it loses focus, and puts the shown value back on Escape or when the
/// entry is refused. Return and Escape end the typing only; the crop is finished by its own buttons and keys.
struct NumberField: NSViewRepresentable {
    let text: String
    let label: String
    var width: CGFloat = 60
    var alignment: NSTextAlignment = .center
    let commit: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// Ends typing in whichever of these fields has it, keeping or dropping what was typed. Clicking a button doesn't: buttons
    /// don't take the keyboard focus. The window needn't be the key one (quitting, or a menu command from another window).
    static func endTyping(commit: Bool) {
        for window in NSApp.windows {
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
                  let coordinator = (editor.delegate as? NSTextField)?.delegate as? Coordinator else { continue }
            coordinator.cancelled = !commit
            window.makeFirstResponder(nil)
            coordinator.cancelled = false
        }
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        context.coordinator.shown = text
        field.delegate = context.coordinator
        field.alignment = alignment
        field.controlSize = .small
        field.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        field.bezelStyle = .roundedBezel
        field.setAccessibilityLabel(label)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        // Don't replace what is being typed.
        if field.currentEditor() == nil { context.coordinator.show(text, in: field) }
        field.setAccessibilityLabel(label)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NumberField?
        fileprivate var cancelled = false
        /// The value put into the field, to tell whether anything else was typed.
        fileprivate var shown = ""

        fileprivate func show(_ text: String, in field: NSTextField) {
            shown = text
            if field.stringValue != text { field.stringValue = text }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField, let parent else { return }
            // Left as it was: committing would set the value again, rounded to what the field shows.
            if cancelled || field.stringValue == shown {
                cancelled = false
                show(parent.text, in: field)
                return
            }
            let entered = field.stringValue
            parent.commit(entered)
            // Refused or rounded: show what the crop actually has.
            DispatchQueue.main.async { [weak field] in
                guard let field, field.currentEditor() == nil else { return }
                self.show(self.parent?.text ?? entered, in: field)
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                control.window?.makeFirstResponder(nil)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                cancelled = true
                control.window?.makeFirstResponder(nil)
                return true
            default:
                return false
            }
        }
    }
}

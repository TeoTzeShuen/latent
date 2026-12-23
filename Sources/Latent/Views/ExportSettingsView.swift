import AppKit
import FilmSimCore
import SwiftUI

/// The settings being chosen for an export, before anything is started or remembered.
@MainActor @Observable
final class ExportSettingsModel {
    var settings: ExportSettings {
        didSet {
            if settings != oldValue { onChange?(settings) }
            if settings.format != oldValue.format { onFormatChange?(settings.format) }
        }
    }
    @ObservationIgnored var onChange: ((ExportSettings) -> Void)?
    @ObservationIgnored var onFormatChange: ((ExportFormat) -> Void)?

    init(_ settings: ExportSettings) { self.settings = settings }

    /// A typed long edge. Anything but a whole number above 0 is refused, so the last one stays. "2,048" and "2.048" are 2048.
    func commitLongEdge(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard text.wholeMatch(of: /\d+|\d{1,3}([., ]\d{3})+/) != nil,
              let pixels = Int(text.filter(\.isNumber)), pixels > 0 else { return }
        settings.longEdge = min(pixels, ExportSettings.longEdgeRange.upperBound)
    }

    /// The settings with a number that is still being typed.
    func finished() -> ExportSettings {
        NumberField.endTyping(commit: true)
        return settings
    }
}

extension ExportSettings {
    static let longEdgeRange = 1...16384
    static let colorSpaceChoices: [WorkingColorSpace] = [.linearDisplayP3, .linearSRGB]

    // MARK: - Remembered across launches

    static let storageKey = "exportSettings"

    /// The last used settings, or `initial` if there are none or they are damaged.
    static func stored(
        in defaults: UserDefaults = .standard, key: String = storageKey, else initial: ExportSettings = ExportSettings()
    ) -> ExportSettings {
        guard let data = defaults.data(forKey: key), let settings = try? JSONDecoder().decode(ExportSettings.self, from: data),
              (0...100).contains(settings.quality), longEdgeRange.contains(settings.longEdge),
              ExportFormat.allCases.allSatisfy({ format in
                  var other = settings
                  other.format = format
                  return colorSpaceChoices.contains(other.colorSpace)
              }) else { return initial }
        return settings
    }

    func store(in defaults: UserDefaults = .standard, key: String = storageKey) {
        defaults.set(try? JSONEncoder().encode(self), forKey: key)
    }
}

extension ExportFormat {
    var title: String {
        switch self {
        case .tiff16: "TIFF 16-bit"
        case .tiff32: "TIFF 32-bit float"
        case .png16: "PNG 16-bit"
        case .jpeg: "JPEG"
        }
    }
}

/// Format, quality, size, colour space and location. Every row is always there, so the height never changes.
struct ExportSettingsView: View {
    @Bindable var model: ExportSettingsModel
    /// The Export tab has one checkbox for both versions.
    var showsLocation = true

    private var isJPEG: Bool { model.settings.format == .jpeg }

    var body: some View {
        Form {
            Picker("Format:", selection: $model.settings.format) {
                ForEach(ExportFormat.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            LabeledContent("Quality:") {
                HStack(spacing: 8) {
                    Slider(value: Binding(
                        get: { Double(model.settings.quality) },
                        set: { model.settings.quality = Int($0.rounded()) }
                    ), in: 0...100) { Text("Quality") }
                        .labelsHidden()
                    Text("\(model.settings.quality)")
                        .monospacedDigit()
                        .foregroundStyle(isJPEG ? .primary : .tertiary)
                        .frame(width: 26, alignment: .trailing)
                }
            }
            .disabled(!isJPEG)
            LabeledContent("Size:") {
                HStack(spacing: 6) {
                    Picker("Size", selection: $model.settings.limitsSize) {
                        Text("Full size").tag(false)
                        Text("Long edge").tag(true)
                    }
                    .labelsHidden()
                    Group {
                        NumberField(
                            text: String(model.settings.longEdge), label: "Long edge in pixels", width: 56, alignment: .right,
                            commit: model.commitLongEdge
                        )
                        .fixedSize()
                        Text("px").foregroundStyle(model.settings.limitsSize ? .primary : .tertiary)
                    }
                    .disabled(!model.settings.limitsSize)
                }
            }
            Picker("Colour space:", selection: $model.settings.colorSpace) {
                ForEach(ExportSettings.colorSpaceChoices, id: \.self) { Text(title(of: $0)).tag($0) }
            }
            if showsLocation { Toggle("Include GPS location", isOn: $model.settings.includeLocation) }
        }
        .formStyle(.columns)
    }

    /// For a save dialog, in its final size.
    static func panelAccessory(_ model: ExportSettingsModel) -> NSView {
        let view = NSHostingView(
            rootView: ExportSettingsView(model: model).frame(width: 330).padding(.horizontal, 20).padding(.vertical, 14)
        )
        view.frame.size = view.fittingSize
        return view
    }

    private func title(of space: WorkingColorSpace) -> String {
        let name = space == .linearSRGB ? "sRGB" : "Display P3"
        return model.settings.format == .tiff32 ? "Linear \(name)" : name
    }
}

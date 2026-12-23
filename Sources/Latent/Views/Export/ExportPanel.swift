import FilmSimCore
import SwiftUI

/// What is saved, and where.
struct ExportPanel: View {
    @Bindable var tab: ExportTabModel

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                card("Version 1") {
                    ExportSettingsView(model: tab.first, showsLocation: false)
                }
                card("Second version", isOn: $tab.savesSecond) {
                    if tab.savesSecond {
                        ExportSettingsView(model: tab.second, showsLocation: false)
                        subfolder($tab.secondSubfolder, "Subfolder of the second version")
                    }
                }
                card("Destination") {
                    folder
                    subfolder($tab.subfolder, "Subfolder")
                    Toggle("Include GPS location", isOn: $tab.includeLocation)
                        .toggleStyle(.checkbox)
                }
            }
            .controlSize(.small)
            .font(InspectorStyle.labelFont)
            .padding(10)
            .disabled(!tab.isEditable)
        }
    }

    private func card(_ title: String, isOn: Binding<Bool>? = nil, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Spacer(minLength: 4)
                if let isOn {
                    Toggle("", isOn: isOn)
                        .toggleStyle(.switch)
                        .tint(DarkroomTheme.amber)
                        .controlSize(.mini)
                        .labelsHidden()
                        .accessibilityLabel(title)
                }
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 14))
    }

    private var folder: some View {
        HStack(spacing: 8) {
            Group {
                if let folder = tab.folder {
                    Text(tab.isFolderMissing ? "“\(folder.lastPathComponent)” can’t be found" : folder.lastPathComponent)
                        .foregroundStyle(tab.isFolderMissing ? AnyShapeStyle(DarkroomTheme.amber) : AnyShapeStyle(.primary))
                        .help(folder.path)
                } else {
                    Text("No folder chosen").foregroundStyle(DarkroomTheme.secondaryText)
                }
            }
            .lineLimit(2)
            .truncationMode(.middle)
            Spacer(minLength: 0)
            Button("Choose…") { tab.chooseFolder() }
                .fixedSize()
                .help("Choose the folder to export to")
        }
    }

    private func subfolder(_ text: Binding<String>, _ label: String) -> some View {
        HStack(spacing: 8) {
            Text("Subfolder:")
            TextField(label, text: text, prompt: Text("None"))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
        }
    }
}

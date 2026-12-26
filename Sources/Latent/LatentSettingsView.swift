import SwiftUI

/// The Settings scene (Cmd-,). Reads and writes the model directly: no `@State` / `@AppStorage`, so it also builds
/// with a Command Line Tools-only toolchain.
struct LatentSettingsView: View {
    /// The Stock window says the same.
    static let lockedText = "An agent is using Latent, so settings can’t be changed until it has finished."
    static let agentsFooterText = "An agent sees your photos’ names and previews, which go to its model, and Latent’s window is locked while it works. It can change only photos you allow in the Light Table, and never changes your comments."

    @Bindable var model: DarkroomViewModel

    var body: some View {
        @Bindable var library = model.library
        @Bindable var agent = model.agent
        Form {
            Section("Interface") {
                Toggle("Show film strip", isOn: $model.showFilmStrip)
                Toggle("Show histogram", isOn: $model.showHistogram)
                Toggle("Show render info over the photo", isOn: $model.showInfoOverlay)
            }

            Section {
                Picker("Lightroom flags and ratings", selection: $library.lightroomImport) {
                    ForEach(LightroomImportChoice.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Toggle("Build previews for all new photos", isOn: $library.buildPreviewsOnImport)
            } header: {
                Text("Adding Photos")
            } footer: {
                Text("Flags and stars are read from Lightroom Classic catalogs on this Mac and from XMP. Without previews for all, each photo's preview is built when it scrolls into view.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Light Table") {
                Toggle("Go to the next photo after flagging or rating in the loupe", isOn: $library.advanceAfterRating)
                Toggle("Group by day when sorted by capture time", isOn: $library.groupByDay)
            }

            Section {
                Stepper(
                    value: $model.proxyCacheCapacity,
                    in: DarkroomViewModel.proxyCacheCapacityRange
                ) {
                    Text("Keep previews of the last \(model.proxyCacheCapacity) photos in memory")
                }
            } header: {
                Text("Performance")
            } footer: {
                Text(
                    model.proxyCacheCapacity == 0
                        ? "Preview cache is off: every photo is decoded again when you open it."
                        : "≈ \(model.proxyCacheCapacity * 22) MB of RAM. 0 turns the cache off."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Allow agents to use Latent", isOn: $agent.isAllowed)
                if let problem = agent.serverProblem {
                    Text(problem).foregroundStyle(DarkroomTheme.amber)
                }
            } header: {
                Text("Agents")
            } footer: {
                Text(Self.agentsFooterText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(model.isLocked)
        // Outside the disabled form, so that it isn't dimmed.
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.isAgentLocked {
                Text(Self.lockedText)
                    .font(.callout)
                    .foregroundStyle(DarkroomTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 30)
                    .padding(.top, 20)
            } else if model.pendingCatalogUpdate != nil {
                Text("Update your catalog in the main window first.")
                    .font(.callout)
                    .foregroundStyle(DarkroomTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 30)
                    .padding(.top, 20)
            }
        }
        .formStyle(.grouped)
        .tint(DarkroomTheme.amber)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}

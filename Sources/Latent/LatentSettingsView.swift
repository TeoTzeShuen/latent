import SwiftUI

/// The Settings scene (Cmd-,). Reads and writes the model directly: no `@State` / `@AppStorage`, so it also builds
/// with a Command Line Tools-only toolchain.
struct LatentSettingsView: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        @Bindable var library = model.library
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
        }
        .formStyle(.grouped)
        .tint(DarkroomTheme.amber)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}

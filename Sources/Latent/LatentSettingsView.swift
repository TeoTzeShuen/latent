import SwiftUI

/// The Settings scene (Cmd-,). Reads and writes the model directly: no `@State` / `@AppStorage`, so it also builds
/// with a Command Line Tools-only toolchain.
struct LatentSettingsView: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        Form {
            Stepper(
                value: $model.proxyCacheCapacity,
                in: DarkroomViewModel.proxyCacheCapacityRange
            ) {
                Text("Keep previews of the last \(model.proxyCacheCapacity) photos in memory")
            }
            Text(
                model.proxyCacheCapacity == 0
                    ? "Preview cache is off: every photo is decoded again when you open it."
                    : "≈ \(model.proxyCacheCapacity * 22) MB of RAM. 0 turns the cache off."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 440)
    }
}

import AppKit
import FilmSimCore
import SwiftUI

// MARK: - Top Viewport Toolbar

struct ViewportToolbar: View {
    @Bindable var model: DarkroomViewModel
    @Binding var showRollSidebar: Bool

    var body: some View {
        HStack(spacing: 12) {
            Button {
                showRollSidebar.toggle()
            } label: {
                Image(systemName: "sidebar.left")
            }
            .buttonStyle(.borderless)
            .help("Toggle Light Table")

            Divider().frame(height: 16)

            Picker("Compare", selection: $model.compareMode) {
                ForEach(CompareMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 174)

            Spacer()

            HStack(spacing: 6) {
                Button("Fit") { model.resetZoom() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("100%") { model.setZoom(1.0, actualPixels: true) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("200%") { model.setZoom(2.0, actualPixels: true) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                Text(String(format: "%.1f×", model.transform.zoom))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 38, alignment: .trailing)
            }

            Divider().frame(height: 16)

            Button {
                model.toggleMicroscope()
            } label: {
                Label("Microscope", systemImage: "scope")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.borderedProminent)
            .tint(model.microscopeEnabled ? DarkroomTheme.amber : Color.white.opacity(0.12))
            .foregroundStyle(model.microscopeEnabled ? .black : .primary)
            .controlSize(.small)
            .help("Toggle live sub-micron Silver Halide Grain Microscope (M)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(DarkroomTheme.panelBg)
    }
}

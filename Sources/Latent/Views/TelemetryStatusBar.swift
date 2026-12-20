import AppKit
import FilmSimCore
import SwiftUI

// MARK: - Bottom Telemetry Bar

struct TelemetryStatusBar: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        HStack(spacing: 12) {
            if let gpu = model.gpuInfo {
                Label(gpu.name, systemImage: "cpu")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            if let batch = model.batchProgress {
                Divider().frame(height: 14)
                HStack(spacing: 8) {
                    ProgressView(value: Double(batch.done), total: Double(max(batch.total, 1)))
                        .progressViewStyle(.linear)
                        .tint(DarkroomTheme.amber)
                        .frame(width: 150)
                    Text("Generating previews \(batch.done)/\(batch.total)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(DarkroomTheme.amber)
                    Button("Cancel") {
                        model.cancelBatchPreviews()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            if model.isDeveloping {
                Divider().frame(height: 14)
                HStack(spacing: 8) {
                    ProgressView(value: Double(model.developProgress), total: 1.0)
                        .progressViewStyle(.linear)
                        .tint(DarkroomTheme.amber)
                        .frame(width: 150)
                    Text("\(model.developBannerText) \(Int(model.developProgress * 100))%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(DarkroomTheme.amber)
                    Button("Cancel") {
                        model.cancelDevelop()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            } else if let notice = model.statusNotice {
                Divider().frame(height: 14)
                Text(notice)
                    .font(.system(size: 11))
                    .foregroundStyle(DarkroomTheme.amber)
                    .lineLimit(1)
            }

            Spacer()

            if let m = model.lastMetrics {
                HStack(spacing: 10) {
                    Text(model.showingFullRes ? "FULL-RES CRYSTAL" : "PROXY \(m.width)×\(m.height)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(model.showingFullRes ? DarkroomTheme.amber : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (model.showingFullRes ? DarkroomTheme.amber.opacity(0.16) : Color.white.opacity(0.06)),
                            in: RoundedRectangle(cornerRadius: 4)
                        )

                    Text(DarkroomViewModel.formatMs(m.gpuMilliseconds) + " GPU")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)

                    if m.simulatedCrystals > 0 {
                        Text(DarkroomViewModel.formatCrystals(m.simulatedCrystals))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(DarkroomTheme.panelBg)
    }
}

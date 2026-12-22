import AppKit
import FilmSimCore
import SwiftUI

/// Floating capsules at the bottom of the canvas: batch-preview and develop/export progress (each with Cancel), or the
/// latest status notice when nothing is running. Replaces the old bottom status bar.
struct CanvasProgressCapsules: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        VStack(spacing: 6) {
            if let warning = model.warningNotice {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DarkroomTheme.amber)
                    Text(warning)
                        .lineLimit(3)
                    Button {
                        model.warningNotice = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(DarkroomTheme.secondaryText)
                    }
                    .buttonStyle(.borderless)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss")
                }
                .floatingCapsule()
                .frame(maxWidth: 620)
                .transition(.opacity)
            }

            if let batch = model.batchProgress {
                ProgressCapsule(
                    text: "Generating previews \(batch.done) of \(batch.total)",
                    fraction: Double(batch.done) / Double(max(batch.total, 1)),
                    showPercent: false,
                    cancelHelp: "Stop generating previews",
                    cancel: model.cancelBatchPreviews
                )
            }

            ExportCapsule(model: model)

            if model.isDeveloping {
                ProgressCapsule(
                    text: model.developBannerText,
                    fraction: Double(model.developProgress),
                    showPercent: true,
                    cancelHelp: "Cancel",
                    cancel: model.cancelDevelop
                )
            } else if model.batchProgress == nil, let notice = model.statusNotice {
                HStack(spacing: 8) {
                    Text(notice)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    Button {
                        model.statusNotice = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(DarkroomTheme.secondaryText)
                    }
                    .buttonStyle(.borderless)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss")
                }
                .floatingCapsule()
                .frame(maxWidth: 560)
                .transition(.opacity)
            }
        }
        .font(.system(size: 11.5))
        .animation(.easeInOut(duration: 0.2), value: model.statusNotice)
        .animation(.easeInOut(duration: 0.2), value: model.isDeveloping)
        .animation(.easeInOut(duration: 0.2), value: model.warningNotice)
    }
}

/// The running export with its progress and Cancel, then how it ended. In both tabs.
struct ExportCapsule: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        if let job = model.exportJob {
            ProgressCapsule(
                text: "Exporting \(job.fileName)…",
                fraction: Double(job.progress),
                showPercent: true,
                cancelHelp: "Cancel export",
                cancel: model.cancelExport
            )
            .font(.system(size: 11.5))
        } else if let notice = model.exportNotice {
            HStack(spacing: 8) {
                Text(notice)
                    .lineLimit(3)
                Button {
                    model.exportNotice = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(DarkroomTheme.secondaryText)
                }
                .buttonStyle(.borderless)
                .help("Dismiss")
                .accessibilityLabel("Dismiss")
            }
            .font(.system(size: 11.5))
            .floatingCapsule()
            .frame(maxWidth: 560)
        }
    }
}

private struct ProgressCapsule: View {
    let text: String
    let fraction: Double
    let showPercent: Bool
    let cancelHelp: String
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(text)
                .lineLimit(1)
            ProgressView(value: min(max(fraction, 0), 1))
                .progressViewStyle(.linear)
                .tint(DarkroomTheme.amber)
                .frame(width: 120)
            if showPercent {
                Text("\(Int(fraction * 100))%")
                    .monospacedDigit()
                    .foregroundStyle(DarkroomTheme.secondaryText)
                    .frame(width: 34, alignment: .trailing)
            }
            Button(action: cancel) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(DarkroomTheme.secondaryText)
            }
            .buttonStyle(.borderless)
            .help(cancelHelp)
            .accessibilityLabel(cancelHelp)
        }
        .floatingCapsule()
    }
}

/// Optional render readout (View → Show Render Info): GPU, proxy or full-res, GPU time, crystal count.
struct RenderInfoOverlay: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        let parts = infoParts
        if !parts.isEmpty {
            Text(parts.joined(separator: "  ·  "))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(DarkroomTheme.secondaryText)
                .floatingCapsule()
        }
    }

    private var infoParts: [String] {
        var parts: [String] = []
        if let gpu = model.gpuInfo {
            parts.append(gpu.name)
        }
        if let m = model.lastMetrics {
            // The size of the picture, which a crop makes smaller than the render.
            let size = model.crop?.mapping(sourceWidth: Double(m.width), sourceHeight: Double(m.height)).outputSize
                ?? (width: m.width, height: m.height)
            parts.append(model.showingFullRes ? "Full-res crystal" : "Proxy \(size.width)×\(size.height)")
            parts.append(DarkroomViewModel.formatMs(m.gpuMilliseconds) + " GPU")
            if m.simulatedCrystals > 0 {
                parts.append(DarkroomViewModel.formatCrystals(m.simulatedCrystals))
            }
        }
        return parts
    }
}

extension View {
    /// Glass capsule used for the messages that float over the canvas.
    func floatingCapsule() -> some View {
        padding(.horizontal, 14)
            .padding(.vertical, 7)
            .floatingBackground(Capsule())
    }

    /// Liquid Glass for panels over the canvas; it bends and picks up the photo behind it. The slight dark tint keeps
    /// small text readable over a bright sky.
    func floatingBackground<S: InsettableShape>(_ shape: S) -> some View {
        glassEffect(.regular.tint(.black.opacity(0.3)), in: shape)
    }
}

/// Floating RGB histogram of the displayed image (top left of the canvas).
struct HistogramOverlay: View {
    let histogram: PreviewHistogram

    var body: some View {
        Canvas { ctx, size in
            func area(_ values: [Float]) -> Path {
                var path = Path()
                guard values.count > 1 else { return path }
                let step = size.width / CGFloat(values.count - 1)
                path.move(to: CGPoint(x: 0, y: size.height))
                for (i, v) in values.enumerated() {
                    path.addLine(to: CGPoint(x: CGFloat(i) * step, y: size.height * (1 - CGFloat(v))))
                }
                path.addLine(to: CGPoint(x: size.width, y: size.height))
                path.closeSubpath()
                return path
            }
            ctx.fill(area(histogram.luma), with: .color(.white.opacity(0.16)))
            ctx.blendMode = .plusLighter
            ctx.fill(area(histogram.red), with: .color(Color(red: 1.0, green: 0.27, blue: 0.23).opacity(0.5)))
            ctx.fill(area(histogram.green), with: .color(Color(red: 0.19, green: 0.82, blue: 0.35).opacity(0.45)))
            ctx.fill(area(histogram.blue), with: .color(Color(red: 0.04, green: 0.52, blue: 1.0).opacity(0.5)))
        }
        .frame(width: 168, height: 66)
        .padding(8)
        .floatingBackground(RoundedRectangle(cornerRadius: 16))
        .accessibilityLabel("Histogram")
    }
}

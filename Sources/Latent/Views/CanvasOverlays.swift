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
                DevelopCapsule(model: model)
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

struct DevelopCapsule: View {
    let model: DarkroomViewModel

    var body: some View {
        ProgressCapsule(
            text: model.developBannerText,
            fraction: Double(model.developProgress),
            showPercent: model.waitingTurn == nil,
            cancelHelp: "Cancel",
            cancel: model.cancelDevelop
        )
    }
}

/// The running batch and single export with their progress and Cancel, then how they ended.
struct ExportCapsule: View {
    @Bindable var model: DarkroomViewModel
    /// Not in the Export tab, where the list shows it.
    var showsBatch = true

    var body: some View {
        Group {
            if showsBatch, let batch = model.batch {
                if batch.isRunning {
                    ProgressCapsule(
                        text: "Exporting \(batch.position) of \(batch.photos.count)",
                        fraction: batch.fractionDone,
                        showPercent: false,
                        cancelHelp: "Cancel export",
                        cancel: batch.cancel,
                        open: openTab
                    )
                } else if !batch.isEndSeen {
                    notice(batch.summary, open: openTab) { batch.isEndSeen = true }
                }
            }
            if let job = model.exportJob {
                let photo = model.waitsForPhoto
                ProgressCapsule(
                    text: photo.map { "\(job.fileName) starts after \($0)" } ?? "Exporting \(job.fileName)…",
                    fraction: Double(job.progress),
                    showPercent: photo == nil,
                    cancelHelp: "Cancel export",
                    cancel: model.cancelExport
                )
            } else if let text = model.exportNotice {
                notice(text) { model.exportNotice = nil }
            }
        }
        .font(.system(size: 11.5))
    }

    private func openTab() { model.library.switchTab(to: .export) }

    private func notice(_ text: String, open: (() -> Void)? = nil, dismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            CapsuleText(text: text, open: open)
                .lineLimit(3)
            Button(action: dismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(DarkroomTheme.secondaryText)
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
            .accessibilityLabel("Dismiss")
        }
        .floatingCapsule()
        .frame(maxWidth: 560)
    }
}

/// Text that opens the Export tab when clicked, if `open` is given.
private struct CapsuleText: View {
    let text: String
    let open: (() -> Void)?

    var body: some View {
        if let open {
            Button(action: open) {
                Text(text)
                    .multilineTextAlignment(.leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open the Export tab")
        } else {
            Text(text)
        }
    }
}

extension BatchExport {
    /// Of the whole batch, with the running photo's develop.
    var fractionDone: Double {
        min((Double(photos.count - counts.left) + Double(progress)) / Double(max(photos.count, 1)), 1)
    }
}

private struct ProgressCapsule: View {
    let text: String
    let fraction: Double
    let showPercent: Bool
    let cancelHelp: String
    let cancel: () -> Void
    var open: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            CapsuleText(text: text, open: open)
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

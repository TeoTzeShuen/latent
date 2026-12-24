import FilmSimCore
import SwiftUI

/// The Export tab: the selected photos, or the batch with its results, and the settings beside them.
struct ExportTabView: View {
    let model: DarkroomViewModel

    var body: some View {
        VStack(spacing: 0) {
            ExportHeadline(model: model)
            SelectionNote(model: model)
            NoFilmBanner(tab: model.exportTab)
            ExportList(model: model)
        }
        .font(.system(size: 11.5))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) { UnsavedNotice(model: model) }
        .background(Color(nsColor: PhotoCellView.canvasColor))
        .overlay(alignment: .bottom) {
            VStack(spacing: 6) {
                // The batch waits for it, and the other places that show it are in the Darkroom.
                if model.isDeveloping, model.batch?.isRunning == true { DevelopCapsule(model: model) }
                LibraryMessages(model: model, showsBatch: false)
            }
            .font(.system(size: 11.5))
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
        }
        // There is no batch without its settings, so this panel can't be closed, also not by dragging its edge.
        .inspector(isPresented: Binding(get: { true }, set: { _ in })) {
            ExportPanel(tab: model.exportTab)
                .inspectorColumnWidth(340)
                .interactiveDismissDisabled()
        }
    }
}

/// How far the batch is, then how it ended. With the list's running photo the only view that follows `batch.progress`.
private struct ExportHeadline: View {
    let model: DarkroomViewModel

    var body: some View {
        if let batch = model.batch, let text = model.exportTab.headline {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    if hasProblem(batch) { WarningMark() }
                    Text(text)
                        .font(.system(size: 12.5, weight: .semibold))
                        .monospacedDigit()
                        .lineLimit(3)
                        .help(text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !batch.isRunning { buttons(batch).fixedSize() }
                }
                if batch.isRunning {
                    ProgressView(value: batch.fractionDone)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                        .tint(DarkroomTheme.amber)
                        .accessibilityLabel("Export progress")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()
        }
    }

    private func hasProblem(_ batch: BatchExport) -> Bool {
        !batch.isRunning && (batch.counts.failed > 0 || isStopped(batch))
    }

    private func isStopped(_ batch: BatchExport) -> Bool {
        if case .stopped = batch.end { true } else { false }
    }

    private func buttons(_ batch: BatchExport) -> some View {
        HStack(spacing: 8) {
            if isStopped(batch) {
                Button("Retry") { batch.retryFailed() }
                    .help("Export the failed photos and those that weren’t reached")
            } else if batch.counts.failed > 0 {
                Button("Retry Failed") { batch.retryFailed() }
                    .help("Export the failed photos again, with the same settings")
            }
            if model.exportTab.canShowInFinder {
                Button("Show in Finder") { model.exportTab.showInFinder() }
            }
        }
        .controlSize(.small)
    }
}

/// Where the photos below come from, until the batch's headline takes its place. An empty list has its own text and buttons.
private struct SelectionNote: View {
    let model: DarkroomViewModel

    var body: some View {
        if model.batch == nil, !model.library.selection.isEmpty {
            HStack(spacing: 8) {
                Text("Exports the photos selected on the Light Table, with their Darkroom edits.")
                    .foregroundStyle(DarkroomTheme.secondaryText)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Change Selection") { model.library.switchTab(to: .lightTable) }
                    .controlSize(.small)
                    .fixedSize()
                    .help("Go to the Light Table to choose other photos (G)")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Divider()
        }
    }
}

private struct NoFilmBanner: View {
    let tab: ExportTabModel

    var body: some View {
        let count = tab.idsWithoutFilm.count
        if count > 0 {
            HStack(spacing: 8) {
                WarningMark()
                Text(count == 1 ? "1 photo has no film chosen. It gets \(tab.defaultFilmName)."
                    : "\(count) photos have no film chosen. They get \(tab.defaultFilmName).")
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Without them nothing would be left to export.
                if count < tab.exportableCount {
                    Button("Leave Out") { tab.leaveOutPhotosWithoutFilm() }
                        .controlSize(.small)
                        .fixedSize()
                        .disabled(!tab.isEditable)
                        .help("Take photos without a film out of the selection")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Divider()
        }
    }
}

struct WarningMark: View {
    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(DarkroomTheme.amber)
            .accessibilityLabel("Warning")
    }
}

struct ExportToolbar: ToolbarContent {
    let model: DarkroomViewModel
    private var tab: ExportTabModel { model.exportTab }

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) { TabSwitch(library: model.library, isNarrow: model.isWindowNarrow) }.sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .primaryAction) { exportButton }
    }

    @ViewBuilder
    private var exportButton: some View {
        if let batch = model.batch, batch.isRunning {
            Button(action: batch.cancel) {
                Label("Cancel", systemImage: "xmark")
                    .labelStyle(.titleAndIcon)
            }
            .help("Cancel the export and keep the finished files")
        } else if model.batch != nil {
            prominent("New Batch", "plus", action: tab.newBatch)
                .help("Close these results and go back to the selected photos")
        } else if tab.isChecking {
            Button {} label: {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Checking…")
                }
            }
            .buttonStyle(.glassProminent)
            .tint(DarkroomTheme.amber)
            .disabled(true)
        } else {
            let count = tab.exportableCount
            prominent(count == 0 ? "Export" : "Export \(count) Photo\(count == 1 ? "" : "s")", "square.and.arrow.up", action: tab.start)
                .help(startHelp(count))
        }
    }

    /// Like Develop.
    private func prominent(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        let isEnabled = model.batch != nil || tab.canStart
        return Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.titleAndIcon)
                .foregroundStyle(isEnabled ? AnyShapeStyle(.black.opacity(0.85)) : AnyShapeStyle(.secondary))
        }
        .buttonStyle(.glassProminent)
        .tint(DarkroomTheme.amber)
        .disabled(!isEnabled)
    }

    private func startHelp(_ count: Int) -> String {
        if model.library.selection.isEmpty { return "Select photos on the Light Table first" }
        if count == 0 { return "None of the selected photos can be exported" }
        guard let folder = tab.folder else { return "Choose a folder first" }
        return "Develop at full resolution and save to “\(folder.lastPathComponent)”"
    }
}

import FilmSimCore
import SwiftUI

/// The photos of the tab, one line each.
struct ExportList: View {
    let model: DarkroomViewModel
    private var library: LibraryModel { model.library }

    var body: some View {
        // Computed on every read.
        let rows = model.exportTab.rows
        if rows.isEmpty {
            nothingSelected
        } else {
            ScrollViewReader { scroll in
                List {
                    ForEach(rows) { row in
                        ExportRowView(model: model, row: row)
                            .equatable()
                            .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                            .listRowBackground(Color.clear)
                            .listRowSeparatorTint(.white.opacity(0.08))
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                // The last lines can be scrolled clear of the messages.
                .contentMargins(.bottom, 56, for: .scrollContent)
                .onChange(of: model.batch?.isRunning) { _, isRunning in
                    // The failed ones have just moved to the top.
                    if isRunning == false, model.batch?.counts.failed != 0, let first = model.exportTab.rows.first { scroll.scrollTo(first.id) }
                }
            }
        }
    }

    private var nothingSelected: some View {
        VStack(spacing: 10) {
            Text("No photos selected")
                .font(.system(size: 15, weight: .semibold))
            if !library.ids.isEmpty {
                Button(useAllTitle) { model.exportTab.useAll() }
            }
            Button("Choose on the Light Table") { library.switchTab(to: .lightTable) }
        }
        .font(.body)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var useAllTitle: String {
        let count = library.ids.count, list = model.exportTab.listName
        return (count == 1 ? "Use the Photo" : "Use All \(count) Photos") + (list == "All Photos" ? "" : " in \(list)")
    }
}

/// While a batch runs, the list is made again for every photo. Only lines that changed are drawn again.
private struct ExportRowView: View, Equatable {
    let model: DarkroomViewModel
    let row: ExportTabModel.Row

    nonisolated static func == (a: Self, b: Self) -> Bool { a.row == b.row }

    private var isLeftOut: Bool { if case .leftOut = row.state { true } else { false } }

    var body: some View {
        // Every line is equally wide and no column looks at its text, so they line up.
        HStack(spacing: 12) {
            Group {
                PhotoThumbnail(image: model.thumbnails.image(row.id))
                    .frame(width: 46, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .accessibilityHidden(true)
                Text(row.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.name)
                    .frame(minWidth: 100, maxWidth: .infinity, alignment: .leading)
                film
                    .frame(minWidth: 90, maxWidth: 150, alignment: .leading)
                Text(row.size ?? "–")
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(DarkroomTheme.secondaryText)
                    .frame(width: 92, alignment: .leading)
                    .accessibilityLabel(row.size.map { $0.replacingOccurrences(of: "×", with: "by") + " pixels" } ?? "Size not known")
            }
            .opacity(isLeftOut ? 0.45 : 1)
            state
                .frame(minWidth: 136, maxWidth: 260, alignment: .leading)
                // The first to get room: a reason has to be readable in the narrowest window too.
                .layoutPriority(1)
        }
        // The same height for all, with room for three lines of a reason.
        .frame(height: 48)
        .accessibilityElement(children: .combine)
    }

    private var film: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(row.film)
                .lineLimit(1)
                .foregroundStyle(row.hasFilm ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            if !row.hasFilm {
                Text("default")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        }
        .help(row.hasFilm ? row.film : "No film chosen, so it gets \(row.film)")
    }

    @ViewBuilder
    private var state: some View {
        switch row.state {
        case .ready:
            Text("–").foregroundStyle(.tertiary).accessibilityHidden(true)
        case .waiting:
            Text("Waiting").foregroundStyle(.secondary)
        case .running:
            if let batch = model.batch { RunningState(batch: batch) }
        case .done:
            HStack(spacing: 6) {
                Image(systemName: "checkmark").fontWeight(.semibold).accessibilityHidden(true)
                Text("Done")
            }
        case .skipped:
            Text("Skipped")
                .foregroundStyle(DarkroomTheme.secondaryText)
                .help("All its files were already there")
        case .notExported:
            Text("Not exported").foregroundStyle(DarkroomTheme.secondaryText)
        case let .failed(reason):
            problem(reason, "exclamationmark.octagon.fill", .red, spoken: "Failed")
        case let .leftOut(reason):
            problem(reason, "exclamationmark.triangle.fill", DarkroomTheme.amber, spoken: "Can’t be exported")
        }
    }

    private func problem(_ reason: String, _ symbol: String, _ color: Color, spoken: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(reason).font(.system(size: 11)).lineLimit(3)
        }
        .help(reason)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(spoken): \(reason)")
    }
}

/// Its own view, so that nothing else in the list follows `progress`.
private struct RunningState: View {
    let batch: BatchExport

    var body: some View {
        if batch.progress >= 1 {
            Text("Saving…")
        } else {
            HStack(spacing: 8) {
                ProgressView(value: Double(max(batch.progress, 0)))
                    .progressViewStyle(.linear)
                    .tint(DarkroomTheme.amber)
                    .frame(width: 64)
                    .accessibilityHidden(true)
                Text("\(Int(batch.progress * 100))%")
                    .monospacedDigit()
            }
        }
    }
}

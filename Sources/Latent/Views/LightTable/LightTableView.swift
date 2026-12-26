import AppKit
import FilmSimCore
import SwiftUI

/// The Light Table tab: filter row and grid, or the loupe.
struct LightTableView: View {
    @Bindable var model: DarkroomViewModel
    private var library: LibraryModel { model.library }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .top, spacing: 0) { UnsavedNotice(model: model) }
            .background(Color(nsColor: PhotoCellView.canvasColor))
            .overlay(alignment: .bottom) {
                VStack(spacing: 2) {
                    LibraryMessages(model: model)
                    if model.showFilmStrip, !library.isLoupeOpen, library.focusID != nil, !library.selection.isEmpty {
                        FilmStripView(model: model, tab: .lightTable)
                    } else {
                        Spacer().frame(height: library.isLoupeOpen ? 64 : 14)
                    }
                }
            }
            .inspector(isPresented: $model.showInspector) {
                LightTableInspector(model: model)
                    .inspectorColumnWidth(min: 280, ideal: 300, max: 380)
            }
    }

    @ViewBuilder
    private var content: some View {
        if library.counts[.all, default: 0] == 0 {
            emptyCatalog
        } else if library.isLoupeOpen, library.focusID != nil {
            LoupeView(model: model)
        } else {
            VStack(spacing: 0) {
                FilterBar(model: model)
                Divider()
                if library.ids.isEmpty { noMatches } else { PhotoGrid(model: model) }
            }
        }
    }

    private var emptyCatalog: some View {
        VStack(spacing: 10) {
            Image(systemName: "film.stack")
                .font(.system(size: 30))
                .foregroundStyle(.tertiary)
            Text("Drop RAW files or a folder here")
                .font(.system(size: 15, weight: .semibold))
            Text("Photos stay where they are. Latent only remembers their location.")
                .foregroundStyle(DarkroomTheme.secondaryText)
            Button("Add Photos…") { model.presentOpenPanel() }
                .padding(.top, 6)
        }
        .padding(48)
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.16), style: StrokeStyle(lineWidth: 1.5, dash: [7, 6])))
    }

    private var noMatches: some View {
        VStack(spacing: 10) {
            Text(library.filter.isActive ? "No photos match" : "No photos here yet")
                .font(.system(size: 15, weight: .semibold))
            if library.filter.isActive {
                Button("Clear Filters") { library.filter = LibraryFilter() }
            } else {
                Text("Drag photos from the grid onto this roll.")
                    .foregroundStyle(DarkroomTheme.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// What the Light Table and the Export tab show at the bottom.
struct LibraryMessages: View {
    let model: DarkroomViewModel
    var showsBatch = true
    private var library: LibraryModel { model.library }

    var body: some View {
        ExportCapsule(model: model, showsBatch: showsBatch)
        if let warning = model.warningNotice {
            capsule(warning, dismiss: { model.warningNotice = nil })
        }
        if let message = library.message {
            HStack(spacing: 10) {
                Text(message.text)
                    .lineLimit(2)
                if let action = message.action {
                    switch action {
                    case .undo:
                        Button("Undo") { library.undo() }
                            .buttonStyle(.plain)
                            .fontWeight(.semibold)
                            .foregroundStyle(DarkroomTheme.amber)
                    case let .allowAgain(ids):
                        Button("Allow Again") { library.allowAgain(ids) }
                            .buttonStyle(.plain)
                            .fontWeight(.semibold)
                            .foregroundStyle(DarkroomTheme.amber)
                        Button { library.dismissMessage() } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(DarkroomTheme.secondaryText)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Dismiss")
                    }
                }
            }
            .font(.system(size: 12))
            .floatingCapsule()
            .padding(.bottom, 4)
        }
    }

    private func capsule(_ text: String, dismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(text).lineLimit(3)
            Button(action: dismiss) { Image(systemName: "xmark.circle.fill").foregroundStyle(DarkroomTheme.secondaryText) }
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss")
        }
        .font(.system(size: 11.5))
        .floatingCapsule()
        .frame(maxWidth: 620)
    }
}

struct FilterBar: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        // Narrow windows drop the words first, then the progress count.
        ViewThatFits(in: .horizontal) {
            row(compact: false)
            row(compact: true)
        }
        .font(.system(size: 11.5))
        .controlSize(.small)
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    private func row(compact: Bool) -> some View {
        @Bindable var library = model.library
        let showsAgent = model.agent.isAllowed || library.hasAnyAgentEdit || library.filter.agent != .any
        return HStack(spacing: compact ? 6 : 10) {
            HStack(spacing: 2) {
                flag(.picks, "Picks", "flag.fill", compact)
                flag(.unflagged, "Unflagged", "circle", compact)
                flag(.rejects, "Rejects", "xmark", compact)
            }
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))

            StarRating(rating: library.filter.minimumRating) { library.filter.minimumRating = $0 }
                .padding(.horizontal, compact ? 5 : 7)
                .frame(height: 24)
                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
                .help("Show photos with at least this many stars")
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Minimum stars")

            Picker("Film", selection: $library.filter.film) {
                Text("Any film").tag(LibraryFilmFilter.any)
                Text("Not edited yet").tag(LibraryFilmFilter.notEdited)
                Divider()
                ForEach(library.usedStockIDs, id: \.self) { id in
                    Text(model.stocks.first { $0.id == id }?.name ?? id).tag(LibraryFilmFilter.stock(id))
                }
            }
            .labelsHidden()
            .frame(width: compact ? (showsAgent ? 74 : 96) : 120)

            Picker("Camera", selection: $library.filter.camera) {
                Text("Any camera").tag(String?.none)
                Divider()
                ForEach(library.cameras, id: \.self) { Text($0).tag(String?.some($0)) }
            }
            .labelsHidden()
            .frame(width: compact ? (showsAgent ? 74 : 96) : 120)

            if showsAgent {
                Picker("Agent", selection: $library.filter.agent) {
                    Text("Agent: Any").tag(LibraryAgentFilter.any)
                    Divider()
                    Text("Agent can edit").tag(LibraryAgentFilter.allowed)
                    Text("Edited by agent").tag(LibraryAgentFilter.edited)
                }
                .labelsHidden()
                .frame(width: compact ? 92 : 128)
            }

            if library.filter.isActive {
                Button("Clear") { library.filter = LibraryFilter() }
                    .buttonStyle(.plain)
                    .foregroundStyle(DarkroomTheme.amber)
                    .help("Clear all filters")
            }

            Spacer(minLength: compact ? 4 : 8)

            if let progress = model.batchProgress, progress.total > 1 {
                HStack(spacing: compact ? 5 : 8) {
                    if !compact {
                        Text("Previews \(progress.done) of \(progress.total)")
                            .monospacedDigit()
                            .foregroundStyle(DarkroomTheme.secondaryText)
                            .fixedSize()
                    }
                    ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                        .tint(DarkroomTheme.amber)
                        .frame(width: compact ? 36 : 70)
                    Button { model.cancelBatchPreviews() } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .help("Stop building previews")
                        .accessibilityLabel("Stop building previews")
                }
            }

            Picker("Sort", selection: $library.sort) {
                Text("Capture time").tag(LibrarySort.captureTime)
                Text("Date added").tag(LibrarySort.dateAdded)
                Text("File name").tag(LibrarySort.name)
                Text("Rating").tag(LibrarySort.rating)
            }
            .labelsHidden()
            .fixedSize()
            .help("Sort order")
        }
    }

    private func flag(_ value: LibraryFlagFilter, _ title: String, _ symbol: String, _ compact: Bool) -> some View {
        let isOn = model.library.filter.flags.contains(value)
        return Button {
            if isOn { model.library.filter.flags.remove(value) } else { model.library.filter.flags.insert(value) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol).imageScale(.small)
                if !compact { Text(title) }
            }
                .fixedSize()
                .padding(.horizontal, compact ? 6 : 8)
                .frame(height: 24)
                .background(isOn ? DarkroomTheme.amberFill : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show \(title.lowercased())")
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

struct LightTableToolbar: ToolbarContent {
    @Bindable var model: DarkroomViewModel

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) { TabSwitch(library: model.library, isNarrow: model.isWindowNarrow) }.sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .navigation) {
            @Bindable var library = model.library
            HStack(spacing: 6) {
                Image(systemName: "square.grid.3x3").imageScale(.small)
                Slider(value: $library.cellSize, in: LibraryModel.cellSizeRange)
                    .controlSize(.small)
                    .tint(DarkroomTheme.amber)
                    .frame(width: 90)
                    .accessibilityLabel("Thumbnail size")
                Image(systemName: "square").imageScale(.small)
            }
            .foregroundStyle(DarkroomTheme.secondaryText)
            .padding(.horizontal, 8)
            .help("Thumbnail size")
            .disabled(library.isLoupeOpen)
        }

        ToolbarItem(placement: .primaryAction) {
            @Bindable var library = model.library
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(DarkroomTheme.secondaryText)
                TextField("Name or comment", text: $library.filter.search, prompt: Text("Name or comment"))
                    .textFieldStyle(.plain)
                    .frame(width: 120)
            }
                .padding(.horizontal, 10)
        }

        ToolbarSpacer(.fixed, placement: .primaryAction)

        ToolbarItem(placement: .primaryAction) {
            Toggle(isOn: $model.showFilmStrip) { Label("Film Strip", systemImage: "film") }
                .tint(DarkroomTheme.amberFill)
                .help("Films to apply to the selection (⌥⌘F)")
        }

        ToolbarItem(placement: .primaryAction) {
            let library = model.library
            Menu {
                Button("New Roll from Selection…") { library.newRoll(with: library.selectedIDs) }
                    .disabled(library.selection.isEmpty)
                Button("Read Lightroom Flags and Ratings") {
                    model.importLightroomMarks(for: library.selection.count > 1 ? library.selectedIDs : library.ids)
                }
                .disabled(library.ids.isEmpty)
                Divider()
                Button("Build Missing Previews") { model.generateMissingPreviews() }
                    .disabled(model.batchProgress != nil)
                Divider()
                Button("Remove Rejected Photos…") { library.removeFromCatalog(library.rejectsInView) }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .help("More actions")
        }

        ToolbarSpacer(.fixed, placement: .primaryAction)

        ToolbarItem(placement: .primaryAction) {
            Button { model.showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.trailing") }
                .help("Show or hide the inspector (⌃⌘I)")
        }
    }
}

/// Light Table / Darkroom / Export, in the same place in every tab. Only the place and the glass: the control is `FloatingTabs`.
/// The toolbar's own glass would merge with the next item's.
struct TabSwitch: View {
    let library: LibraryModel
    let isNarrow: Bool

    var body: some View {
        TabItem(library: library, isNarrow: isNarrow)
            .glassEffect(.regular, in: Capsule())
            .padding(.horizontal, 4)
    }
}

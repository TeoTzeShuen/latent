import AppKit
import FilmSimCore
import SwiftUI

/// What the Stock window remembers while it is open. Not in the view: `@State` needs Xcode.
@MainActor @Observable final class StockWindowState {
    var search = ""
    var selectedID: String?
}

/// One group of the Stock window's list.
struct StockWindowGroup: Identifiable {
    let group: StockGroup
    /// Of all films in the group, whatever is searched for.
    let enabledCount: Int
    let count: Int
    /// The films the search finds.
    let stocks: [LoadedStock]

    var id: StockGroup { group }
}

/// Stock > Manage Stocks…: which films the app offers, and the one photos without a film get. The rules are in `StockSettings.swift`.
struct StockWindowView: View {
    static let windowID = "stocks"

    let model: DarkroomViewModel
    @Bindable var state: StockWindowState
    @FocusState private var listIsFocused: Bool

    private static let rowHeight: CGFloat = 25
    private static let barHeight: CGFloat = 28
    private static let cardGap: CGFloat = 8
    private static let rowsTop: CGFloat = 5
    private static let rowsBottom: CGFloat = 6

    var body: some View {
        let groups = model.stockWindowGroups(search: state.search)
        ScrollViewReader { scroll in
            ScrollView {
                VStack(spacing: Self.cardGap) {
                    defaultFilm
                    ForEach(groups) { card($0) }
                    if groups.isEmpty { nothingFound }
                }
                .padding(10)
                .disabled(model.isLocked)
            }
            // Films passing under the title would make it hard to read.
            .scrollEdgeEffectStyle(.hard, for: .top)
            .focusable(interactions: .edit)
            .focused($listIsFocused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                move(press.key == .upArrow ? -1 : 1, scroll)
                return .handled
            }
            .onKeyPress(.space, phases: .down) { _ in
                guard let id = selection else { return .ignored }
                model.setStock(id, enabled: !model.isStockEnabled(id))
                return .handled
            }
        }
        .safeAreaBar(edge: .top) {
            // Outside the disabled part, so that it isn't dimmed.
            if model.isLocked {
                Text(LatentSettingsView.lockedText)
                    .font(.callout)
                    .foregroundStyle(DarkroomTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 21)
                    .padding(.vertical, 6)
            }
        }
        .background { InspectorGround().ignoresSafeArea() }
        .background {
            Button("Make Default") { if let id = selection { model.makeDefaultStock(id) } }
                .keyboardShortcut(.return, modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .font(InspectorStyle.labelFont)
        // Narrower, the search would leave the toolbar.
        .frame(minWidth: 420, minHeight: 320)
        .navigationTitle("Stocks")
        .navigationSubtitle("\(model.enabledStocks.count) of \(model.loadedStocks.count) films on")
        .toolbar {
            // As in the Light Table.
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(DarkroomTheme.secondaryText)
                    TextField("Search films", text: $state.search, prompt: Text("Search films"))
                        .textFieldStyle(.plain)
                        .frame(width: 110)
                }
                .padding(.horizontal, 10)
                .disabled(model.isLocked)
            }
        }
        .onDisappear {
            state.search = ""
            state.selectedID = nil
        }
    }

    /// The selected film, unless the search hides it.
    private var selection: String? { visibleIDs.first { $0 == state.selectedID } }

    /// Looked up when a key is pressed: the shortcut's button can hold on to an older list.
    private var visibleIDs: [String] { model.stockWindowGroups(search: state.search).flatMap(\.stocks).map(\.profile.id) }

    private func move(_ step: Int, _ scroll: ScrollViewProxy) {
        let ids = visibleIDs
        guard !ids.isEmpty else { return }
        let old = ids.firstIndex { $0 == state.selectedID } ?? (step > 0 ? -1 : ids.count)
        let id = ids[min(max(old + step, 0), ids.count - 1)]
        state.selectedID = id
        scroll.scrollTo(Self.scrollTarget(id))
    }

    private var defaultFilm: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Default Film")
                .font(InspectorStyle.titleFont)
            let id = model.defaultStockID, film = model.stocks.first { $0.id == id }
            FilmMenu(films: model.loadedStocks, film: film, name: film?.name ?? id, title: "Default film", choose: model.makeDefaultStock) { group in
                RoundedRectangle(cornerRadius: 3).fill(Self.color(group)).frame(width: 10, height: 10)
            }
            Text(model.defaultStockNote)
                .foregroundStyle(DarkroomTheme.secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .inspectorCard()
    }

    private var nothingFound: some View {
        VStack(spacing: 10) {
            Text("No films match")
                .font(.system(size: 15, weight: .semibold))
            Button("Clear Search") { state.search = "" }
        }
        .padding(.vertical, 40)
    }

    /// The strip's colours, but its white would glare as a whole bar.
    private static func color(_ group: StockGroup) -> Color {
        group == .blackAndWhite ? Color(red: 0.77, green: 0.78, blue: 0.80) : group.tagColor
    }

    /// A group. While its rows scroll out at the top, its bar stays there and they end below it, so nothing is ever behind the bar.
    private func card(_ group: StockWindowGroup) -> some View {
        let gap = Self.cardGap
        // At the end the card pushes the bar out.
        let furthest = Self.rowsTop + CGFloat(group.stocks.count) * Self.rowHeight + Self.rowsBottom
        @Sendable func pinned(_ content: EmptyVisualEffect, _ proxy: GeometryProxy) -> some VisualEffect {
            content.offset(y: min(max(gap - proxy.frame(in: .scrollView).minY, 0), furthest))
        }
        return VStack(spacing: 0) {
            ForEach(group.stocks, id: \.profile.id) { row($0) }
        }
        .padding(.top, Self.barHeight + Self.rowsTop)
        .padding(.bottom, Self.rowsBottom)
        .background(InspectorStyle.cardFill)
        .mask { Rectangle().padding(.top, Self.barHeight).visualEffect(pinned) }
        .clipShape(InspectorStyle.cardShape)
        .overlay {
            bar(group)
                .visualEffect(pinned)
                .frame(maxHeight: .infinity, alignment: .top)
                // Without it the shape doesn't cut the lower corners of a bar that is pushed out.
                .compositingGroup()
                .clipShape(InspectorStyle.cardShape)
        }
    }

    private func bar(_ group: StockWindowGroup) -> some View {
        HStack(spacing: 8) {
            Text(group.group.title)
                .font(InspectorStyle.titleFont)
                .foregroundStyle(.black.opacity(0.85))
            Spacer()
            Text("\(group.enabledCount) of \(group.count)")
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.black.opacity(0.75))
        }
        .padding(.horizontal, 11)
        .frame(height: Self.barHeight)
        .background(Self.color(group.group), in: UnevenRoundedRectangle(topLeadingRadius: 14, topTrailingRadius: 14))
        // Also takes the clicks in the gap above it: the hidden rows there would get them.
        .background(alignment: .bottom) { Color.clear.frame(height: Self.barHeight + Self.cardGap).contentShape(Rectangle()) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func row(_ stock: LoadedStock) -> some View {
        let film = stock.profile, isDefault = film.id == model.defaultStockID, isOn = model.isStockEnabled(film.id)
        let photos = model.library.photosByStockID[film.id] ?? 0
        let notes = [isDefault ? "Default" : nil, photos == 0 ? nil : photos == 1 ? "1 photo" : "\(photos) photos"].compactMap(\.self)
        return HStack(spacing: 8) {
            HStack(spacing: 7) {
                Text(film.name)
                    .lineLimit(1)
                    // Film names often differ only at the end.
                    .truncationMode(.middle)
                    .foregroundStyle(.white.opacity(isOn ? 1 : 0.5))
                    .layoutPriority(1)
                    .help(film.tooltip)
                if film.isSlowToDevelop {
                    Text("Slow")
                        .inspectorTag(Color(red: 0.90, green: 0.47, blue: 0.43))
                        .fixedSize()
                        .opacity(isOn ? 1 : 0.6)
                        .help("Slow to develop")
                }
                // The tooltip there too.
                Color.clear.contentShape(Rectangle()).help(film.tooltip)
                Text(notes.joined(separator: " · "))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.62))
                    .fixedSize()
            }
            .accessibilityHidden(true)
            InspectorSwitch(
                label: ([film.name] + (film.isSlowToDevelop ? ["slow to develop"] : []) + notes).joined(separator: ", "),
                isOn: Binding(get: { isOn }, set: { model.setStock(film.id, enabled: $0) })
            )
            .accessibilityAddTraits(state.selectedID == film.id ? .isSelected : [])
            .disabled(isDefault)
            .help(isDefault ? "This is the default film, so it can’t be turned off. Make another film the default first." : film.tooltip)
        }
        .padding(.horizontal, 11)
        .frame(height: Self.rowHeight)
        .background {
            // As in the main window's sidebar.
            if state.selectedID == film.id { RoundedRectangle(cornerRadius: 6).fill(.white.opacity(0.14)).padding(.horizontal, 5) }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            state.selectedID = film.id
            listIsFocused = true
        }
        .contextMenu { contextMenu(for: stock) }
        // What the arrow keys scroll to: the row and the bar that would cover it.
        .background(alignment: .bottom) {
            Color.clear.frame(height: Self.rowHeight + Self.barHeight + Self.cardGap).id(Self.scrollTarget(film.id))
        }
    }

    /// Not the film's own ID: the list's rows have that, and scrolling to it would leave the row behind the bar.
    private static func scrollTarget(_ id: String) -> String { "scroll to \(id)" }

    @ViewBuilder
    func contextMenu(for stock: LoadedStock) -> some View {
        Button("Make Default") { model.makeDefaultStock(stock.profile.id) }
            .disabled(model.isLocked || stock.profile.id == model.defaultStockID)
        if let fileURL = stock.source.fileURL {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([fileURL]) }
                .disabled(model.isLocked)
        }
    }
}

/// The shade behind the main window's inspector. The inspector's own glass only comes with a split view; this material looks the same.
private struct InspectorGround: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sheet
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private extension FilmStockProfile {
    /// The name too: a long one is cut in the row.
    var tooltip: String {
        "\(name)\nISO \(iso)" + (kind == .bwNegative ? "" : ", \(balancedKelvin < 4500 ? "tungsten" : "daylight") (\(Int(balancedKelvin)) K)")
    }
}

extension DarkroomViewModel {
    /// Groups and order are the film strip's. A group in which nothing is found is left out.
    func stockWindowGroups(search: String) -> [StockWindowGroup] {
        let words = search.split(whereSeparator: \.isWhitespace)
        return StockGroup.allCases.compactMap { group in
            let all = loadedStocks.filter { StockGroup($0.profile) == group }
            let found = all.filter { stock in words.allSatisfy { stock.profile.name.localizedStandardContains($0) } }
            if found.isEmpty { return nil }
            return StockWindowGroup(
                group: group, enabledCount: all.count { isStockEnabled($0.profile.id) }, count: all.count, stocks: found
            )
        }
    }

    var defaultStockNote: String {
        switch library.photosWithoutStock {
        case 0: "Used for photos without a film (none now)"
        case 1: "Used for the one photo without a film"
        case let count: "Used for the \(count) photos without a film"
        }
    }
}

extension NSWindow {
    var isStockWindow: Bool { identifier?.rawValue.hasPrefix(StockWindowView.windowID) == true }
}

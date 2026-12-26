import AppKit
import FilmSimCore
import SwiftUI

/// What the Stock window remembers while it is open. Not in the view: `@State` needs Xcode.
@MainActor @Observable final class StockWindowState {
    var search = ""
    var selectedID: String?
    var isOpen = false
    var isComparing = false
    var showCurves = false
    var showSource = false

    func prepareOnOpen(defaultStockID: String) {
        isOpen = true
        if selectedID == nil {
            selectedID = defaultStockID
        }
    }
}

/// Pure window sizing and clamping math for showing and hiding the Stock window's inspector panel.
enum StockWindowGeometry {
    static let hiddenWidth: CGFloat = 440
    static let hiddenMinWidth: CGFloat = 420
    static let panelWidth: CGFloat = 380
    static let shownWidth: CGFloat = hiddenWidth + panelWidth
    static let shownMinWidth: CGFloat = hiddenMinWidth + panelWidth
    static let minHeight: CGFloat = 320

    static func minWidth(showingInspector: Bool) -> CGFloat {
        showingInspector ? shownMinWidth : hiddenMinWidth
    }

    /// Computes the next window frame when toggling the inspector panel, keeping the list width and staying inside `screenVisibleFrame`.
    static func resizedFrame(
        current: NSRect,
        showingInspector: Bool,
        screenVisibleFrame: NSRect
    ) -> NSRect {
        let minW = minWidth(showingInspector: showingInspector)
        let rawWidth = showingInspector
            ? current.width + panelWidth
            : current.width - panelWidth
        let maxWidth = max(screenVisibleFrame.width, 0)
        let width = min(max(rawWidth, minW), maxWidth)
        var originX = current.origin.x
        if originX + width > screenVisibleFrame.maxX {
            originX = screenVisibleFrame.maxX - width
        }
        if originX < screenVisibleFrame.minX {
            originX = screenVisibleFrame.minX
        }
        return NSRect(x: originX, y: current.origin.y, width: width, height: current.height)
    }

    /// Ensures an initially attached window matches `showingInspector` and stays within `screenVisibleFrame`.
    static func initialFrame(
        current: NSRect,
        showingInspector: Bool,
        screenVisibleFrame: NSRect
    ) -> NSRect {
        let minW = minWidth(showingInspector: showingInspector)
        let rawWidth: CGFloat
        if showingInspector && current.width < shownMinWidth {
            rawWidth = current.width + panelWidth
        } else if !showingInspector && current.width >= shownMinWidth {
            rawWidth = current.width - panelWidth
        } else {
            rawWidth = current.width
        }
        let maxWidth = max(screenVisibleFrame.width, 0)
        let width = min(max(rawWidth, minW), maxWidth)
        var originX = current.origin.x
        if originX + width > screenVisibleFrame.maxX {
            originX = screenVisibleFrame.maxX - width
        }
        if originX < screenVisibleFrame.minX {
            originX = screenVisibleFrame.minX
        }
        return NSRect(x: originX, y: current.origin.y, width: width, height: current.height)
    }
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
        let showInspector = model.stockSettings.showInspector
        HStack(spacing: 0) {
            listPane(groups: groups)
                .frame(minWidth: StockWindowGeometry.hiddenMinWidth, maxWidth: .infinity)
            if showInspector {
                StockInspectorPanel(
                    model: model,
                    state: state,
                    inspector: model.stockInspector,
                    selectedStock: selectedStock
                )
                .frame(width: StockWindowGeometry.panelWidth)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(Color.white.opacity(0.08))
                        .frame(width: 1)
                }
            }
        }
        .safeAreaBar(edge: .top) {
            // Outside the disabled part, so that it isn't dimmed.
            if model.isAgentLocked {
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
        .background { StockWindowFrameSynchronizer(showingInspector: showInspector) }
        .background {
            Button("Make Default") { if let id = selection { model.makeDefaultStock(id) } }
                .keyboardShortcut(.return, modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .font(InspectorStyle.labelFont)
        // Narrower, the search would leave the toolbar.
        .frame(
            minWidth: StockWindowGeometry.minWidth(showingInspector: showInspector),
            minHeight: StockWindowGeometry.minHeight
        )
        .navigationTitle("Stocks")
        .navigationSubtitle("\(model.enabledStocks.count) of \(model.loadedStocks.count) films on")
        .toolbar {
            // Separate items so macOS 26 measures each width fresh when toggling instead of overlapping the Inspector button.
            if showInspector {
                ToolbarItem(placement: .primaryAction) {
                    searchField(prompt: "Search films", width: 110, spacing: 6, horizontalPadding: 10)
                }
            } else {
                ToolbarItem(placement: .primaryAction) {
                    searchField(prompt: "Search", width: 68, spacing: 4, horizontalPadding: 5)
                }
            }
            // Without this, macOS merges the disabled Search field into the inspector button's glass while locked.
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    model.stockSettings.showInspector.toggle()
                } label: {
                    Label("Inspector", systemImage: "sidebar.trailing")
                }
                .foregroundStyle(showInspector ? DarkroomTheme.amber : .primary)
                .tint(showInspector ? DarkroomTheme.amber : nil)
                .help("Show or hide the film inspector")
            }
        }
        .onAppear {
            state.prepareOnOpen(defaultStockID: model.defaultStockID)
            syncInspector()
        }
        .onChange(of: selection) { _, _ in
            state.isComparing = false
            syncInspector()
        }
        .onChange(of: showInspector) { _, _ in
            syncInspector()
        }
        .onChange(of: model.inspectorFrameID) { _, _ in
            refreshInspectorPhotoIfReady()
        }
        .onChange(of: model.library.tab) { _, _ in
            refreshInspectorPhotoIfReady()
        }
        .onChange(of: model.isLoadingFrame) { _, isLoading in
            if !isLoading { refreshInspectorPhotoIfReady() }
        }
        .onChange(of: model.defaultStockID) { _, _ in
            refreshInspectorPhotoIfReady()
        }
        .onDisappear {
            state.isOpen = false
            state.isComparing = false
            model.stockInspector.isActive = false
            state.search = ""
            state.selectedID = nil
        }
    }

    private func searchField(prompt: String, width: CGFloat, spacing: CGFloat, horizontalPadding: CGFloat) -> some View {
        HStack(spacing: spacing) {
            Image(systemName: "magnifyingglass").foregroundStyle(DarkroomTheme.secondaryText)
            TextField("Search films", text: $state.search, prompt: Text(prompt))
                .textFieldStyle(.plain)
                .frame(width: width)
        }
        .padding(.horizontal, horizontalPadding)
        .disabled(model.isLocked)
    }

    private func listPane(groups: [StockWindowGroup]) -> some View {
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
    }

    private func syncInspector() {
        model.stockInspector.selectedStockID = selection
        model.stockInspector.isActive = state.isOpen && model.stockSettings.showInspector
    }

    private func refreshInspectorPhotoIfReady() {
        guard model.stockInspector.isActive, !model.isLoadingFrame else { return }
        model.stockInspector.scheduleRender()
    }

    /// The selected film, unless the search hides it.
    private var selection: String? { visibleIDs.first { $0 == state.selectedID } }

    private var selectedStock: LoadedStock? {
        guard let id = selection else { return nil }
        return model.loadedStocks.first { $0.profile.id == id }
    }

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
                if film.remjetRemoved == true {
                    RemjetBadge(height: 15)
                        .fixedSize()
                        .opacity(isOn ? 1 : 0.6)
                        .help(RemjetBadge.tooltip)
                }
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
                label: Self.rowAccessibilityLabel(film: film, notes: notes),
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

    static func rowAccessibilityLabel(film: FilmStockProfile, notes: [String]) -> String {
        var parts = [film.name]
        if film.remjetRemoved == true {
            parts.append(RemjetBadge.accessibilityText)
        }
        if film.isSlowToDevelop {
            parts.append("slow to develop")
        }
        parts.append(contentsOf: notes)
        return parts.joined(separator: ", ")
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

/// Resizes the Stock window cleanly when the inspector panel is attached, shown, or hidden.
private struct StockWindowFrameSynchronizer: NSViewRepresentable {
    let showingInspector: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.sync(view: view, showingInspector: showingInspector)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.sync(view: view, showingInspector: showingInspector)
    }

    @MainActor final class Coordinator {
        private var lastShowingInspector: Bool?
        private var savedListWidth: CGFloat?
        private var isUpdating = false
        private var isToggling = false
        private weak var observedWindow: NSWindow?
        nonisolated(unsafe) private var resizeObserver: NSObjectProtocol?

        deinit {
            if let resizeObserver {
                NotificationCenter.default.removeObserver(resizeObserver)
            }
        }

        private func observeResize(of window: NSWindow) {
            guard observedWindow !== window else { return }
            if let resizeObserver {
                NotificationCenter.default.removeObserver(resizeObserver)
            }
            observedWindow = window
            resizeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window, !self.isUpdating, !self.isToggling,
                          let showing = self.lastShowingInspector else { return }
                    let width = window.frame.width
                    self.savedListWidth = showing
                        ? max(StockWindowGeometry.hiddenMinWidth, width - StockWindowGeometry.panelWidth)
                        : max(StockWindowGeometry.hiddenMinWidth, width)
                }
            }
        }

        func sync(view: NSView, showingInspector: Bool) {
            guard !isUpdating else { return }
            if let previous = lastShowingInspector, previous != showingInspector {
                // Ignore any intermediate resize SwiftUI emits while updating minWidth before our frame adjustment runs.
                isToggling = true
            }
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view, let window = view.window else { return }
                self.observeResize(of: window)
                let minW = StockWindowGeometry.minWidth(showingInspector: showingInspector)
                window.contentMinSize = NSSize(width: minW, height: StockWindowGeometry.minHeight)

                let previous = self.lastShowingInspector
                defer {
                    self.lastShowingInspector = showingInspector
                    self.isToggling = false
                }

                guard let screen = window.screen else { return }
                let target: NSRect
                if let previous {
                    guard previous != showingInspector else { return }
                    let listWidth = self.savedListWidth ?? (
                        previous
                            ? max(StockWindowGeometry.hiddenMinWidth, window.frame.width - StockWindowGeometry.panelWidth)
                            : max(StockWindowGeometry.hiddenMinWidth, window.frame.width)
                    )
                    // Feed the pre-toggle width so SwiftUI's minWidth bump cannot double-add `panelWidth`.
                    let baseWidth = showingInspector ? listWidth : listWidth + StockWindowGeometry.panelWidth
                    let baseFrame = NSRect(x: window.frame.origin.x, y: window.frame.origin.y, width: baseWidth, height: window.frame.height)
                    target = StockWindowGeometry.resizedFrame(
                        current: baseFrame,
                        showingInspector: showingInspector,
                        screenVisibleFrame: screen.visibleFrame
                    )
                } else {
                    target = StockWindowGeometry.initialFrame(
                        current: window.frame,
                        showingInspector: showingInspector,
                        screenVisibleFrame: screen.visibleFrame
                    )
                }

                if abs(target.origin.x - window.frame.origin.x) > 0.5
                    || abs(target.width - window.frame.width) > 0.5 {
                    self.isUpdating = true
                    window.setFrame(target, display: true)
                    self.isUpdating = false
                }
                self.savedListWidth = showingInspector
                    ? max(StockWindowGeometry.hiddenMinWidth, window.frame.width - StockWindowGeometry.panelWidth)
                    : max(StockWindowGeometry.hiddenMinWidth, window.frame.width)
            }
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
        func searchableName(_ film: FilmStockProfile) -> String {
            film.remjetRemoved == true ? "\(film.name) remjet removed RJ" : film.name
        }
        func isNamed(_ film: FilmStockProfile) -> Bool {
            let name = searchableName(film)
            return words.allSatisfy { name.localizedStandardContains($0) }
        }
        // Descriptions name other films to compare with, so they only count when no film's name matches.
        let namesOnly = loadedStocks.contains { isNamed($0.profile) }
        return StockGroup.allCases.compactMap { group in
            let all = loadedStocks.filter { StockGroup($0.profile) == group }
            let found = all.filter { stock in
                if namesOnly { return isNamed(stock.profile) }
                let name = searchableName(stock.profile)
                let look = stock.profile.lookDescription
                return words.allSatisfy { word in
                    name.localizedStandardContains(word)
                        || (look?.localizedStandardContains(word) == true)
                }
            }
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

import AppKit
import FilmSimCore
import SwiftUI

/// The Light Table's grid. An `NSCollectionView`, which brings rectangle selection, arrow keys, dragging and cell reuse for
/// thousands of photos. ⇧-click and ⌘-click are ours: its own ⇧-click adds one photo instead of a range.
struct PhotoGrid: NSViewRepresentable {
    let model: DarkroomViewModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = GridLayout()
        layout.minimumInteritemSpacing = 8
        layout.minimumLineSpacing = 8
        layout.sectionHeadersPinToVisibleBounds = true
        let grid = GridCollectionView()
        grid.collectionViewLayout = layout
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.allowsEmptySelection = true
        grid.backgroundColors = [.clear]
        grid.register(PhotoCell.self, forItemWithIdentifier: PhotoCell.identifier)
        grid.register(
            DayHeader.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
            withIdentifier: DayHeader.identifier
        )
        grid.setDraggingSourceOperationMask(.copy, forLocal: true)
        grid.setAccessibilityLabel("Photos")
        grid.dataSource = context.coordinator
        grid.delegate = context.coordinator

        let scroll = NSScrollView()
        scroll.documentView = grid
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        context.coordinator.attach(grid)
        return scroll
    }

    /// Runs whenever something read here changes; the coordinator works out how much to redo.
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let library = model.library
        _ = library.revision
        context.coordinator.update(
            sections: library.sections, selection: library.selection, focus: library.focusID,
            cellSize: library.cellSize, bottomInset: model.showFilmStrip ? 150 : 20
        )
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.model.library.onScreenIDs = { [] }
        coordinator.model.library.redraw = { _ in }
        coordinator.model.library.focusGrid = {}
        coordinator.model.thumbnails.onChange = nil
    }

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
        let model: DarkroomViewModel
        private weak var grid: GridCollectionView?
        private var sections: [LibrarySection] = []
        private var paths: [UUID: IndexPath] = [:]
        private var focus: UUID?
        private var cellSize = 0.0
        private var isUpdating = false

        init(model: DarkroomViewModel) { self.model = model }

        func attach(_ grid: GridCollectionView) {
            self.grid = grid
            grid.onDoubleClick = { [weak self] path in
                guard let self, let id = id(at: path) else { return }
                let library = model.library
                FloatingTabs.shared.slide(to: .darkroom) { library.openInDarkroom(id) }
            }
            grid.onModifiedClick = { [weak self] path, extend in
                guard let self, let id = id(at: path) else { return }
                if extend { selectRange(to: id) } else { toggle(id) }
            }
            grid.menuForItem = { [weak self] path in self?.menu(for: path) }
            model.library.onScreenIDs = { [weak self] in self?.onScreen.map(\.id) ?? [] }
            model.library.focusGrid = { [weak grid] in grid?.window?.makeFirstResponder(grid) }
            model.library.redraw = { [weak self] ids in self?.redraw(ids.map(Set.init)) }
            model.thumbnails.onChange = { [weak self] id in self?.redraw([id]) }
        }

        private var onScreen: [(id: UUID, path: IndexPath)] {
            (grid?.indexPathsForVisibleItems().sorted() ?? []).compactMap { path in id(at: path).map { ($0, path) } }
        }

        private func id(at path: IndexPath) -> UUID? {
            guard sections.indices.contains(path.section), sections[path.section].ids.indices.contains(path.item) else { return nil }
            return sections[path.section].ids[path.item]
        }

        private func redraw(_ ids: Set<UUID>?) {
            guard let grid else { return }
            for (id, path) in onScreen where ids?.contains(id) ?? true {
                (grid.item(at: path) as? PhotoCell).map { configure($0, id) }
            }
        }

        func update(sections new: [LibrarySection], selection: Set<UUID>, focus newFocus: UUID?, cellSize size: Double, bottomInset: CGFloat) {
            guard let grid else { return }
            isUpdating = true
            defer { isUpdating = false }
            let firstUpdate = paths.isEmpty
            if new != sections {
                sections = new
                paths = [:]
                for (s, section) in new.enumerated() {
                    for (i, id) in section.ids.enumerated() { paths[id] = IndexPath(item: i, section: s) }
                }
                grid.reloadData()
            }
            let inset = NSEdgeInsets(top: 4, left: 14, bottom: bottomInset, right: 14)
            if let layout = grid.collectionViewLayout as? GridLayout,
               size != cellSize || layout.contentInset.bottom != bottomInset {
                cellSize = size
                layout.targetWidth = size
                layout.contentInset = inset
                layout.invalidateLayout()
            }
            let selected = Set(selection.compactMap { paths[$0] })
            if grid.selectionIndexPaths != selected { grid.selectionIndexPaths = selected }
            let moved = newFocus != focus
            focus = newFocus
            // Later, so SwiftUI doesn't take everything the cells read as a reason to update the whole grid.
            DispatchQueue.main.async { [weak self] in self?.redraw(nil) }
            if firstUpdate {
                // The grid has no width yet when it is first filled.
                DispatchQueue.main.async { [weak self] in
                    if let self, let path = self.focus.flatMap({ self.paths[$0] }) { self.reveal(path, centered: true) }
                }
            } else if moved, let path = newFocus.flatMap({ paths[$0] }) {
                reveal(path, centered: false)
            }
        }

        /// Scrolls just enough to clear the pinned day header and the film strip.
        private func reveal(_ path: IndexPath, centered: Bool) {
            guard let grid, let scroll = grid.enclosingScrollView else { return }
            grid.layoutSubtreeIfNeeded()
            guard let frame = grid.layoutAttributesForItem(at: path)?.frame else { return }
            let visible = scroll.contentView.bounds
            let bottom = (grid.collectionViewLayout as? GridLayout)?.contentInset.bottom ?? 0
            let clear = NSRect(x: 0, y: visible.minY + 36, width: visible.width, height: visible.height - 36 - bottom)
            var y = visible.minY
            if centered {
                if frame.minY < clear.minY || frame.maxY > clear.maxY { y = frame.midY - visible.height / 2 }
            } else if frame.minY < clear.minY {
                y -= clear.minY - frame.minY
            } else if frame.maxY > clear.maxY {
                y += min(frame.maxY - clear.maxY, frame.minY - clear.minY)
            }
            y = min(max(y, 0), max(0, grid.frame.height - visible.height))
            if y != visible.minY {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }

        // MARK: Data

        func numberOfSections(in collectionView: NSCollectionView) -> Int { sections.count }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            sections[section].ids.count
        }

        func collectionView(_ grid: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
            let cell = grid.makeItem(withIdentifier: PhotoCell.identifier, for: path)
            if let cell = cell as? PhotoCell, let id = id(at: path) { configure(cell, id) }
            return cell
        }

        func collectionView(
            _ grid: NSCollectionView, viewForSupplementaryElementOfKind kind: String, at path: IndexPath
        ) -> NSView {
            let view = grid.makeSupplementaryView(ofKind: kind, withIdentifier: DayHeader.identifier, for: path)
            if let header = view as? DayHeader, let day = sections[path.section].day {
                let count = sections[path.section].ids.count
                header.set(day: day, count: count)
            }
            return view
        }

        func collectionView(
            _ grid: NSCollectionView, layout: NSCollectionViewLayout, referenceSizeForHeaderInSection section: Int
        ) -> NSSize {
            sections[section].day == nil ? .zero : NSSize(width: 100, height: 36)
        }

        func collectionView(_ grid: NSCollectionView, willDisplay item: NSCollectionViewItem, forRepresentedObjectAt path: IndexPath) {
            if let id = id(at: path) { model.cellAppeared(id) }
        }

        private func configure(_ cell: PhotoCell, _ id: UUID) {
            guard let frame = model.library.frame(id) else { return }
            let stockID = frame.edit?.settings.stockID
            let stock = stockID.flatMap { id in model.stocks.first { $0.id == id } }
            cell.photo.onPress = { [model] in model.library.select([id], focus: id) }
            cell.photo.show(PhotoCellView.Content(
                name: frame.name,
                flag: frame.flag,
                rating: frame.rating,
                filmTag: stockID == nil ? nil : stock.map { StockGroup($0).tag } ?? "?",
                filmColor: stock.map { NSColor(StockGroup($0).tagColor) } ?? .gray,
                filmName: stock?.name ?? stockID,
                isMissing: frame.isOffline,
                failed: model.previewFailures.contains(id),
                isWaiting: model.queuedPreviews.contains(id),
                isFocused: id == focus,
                agentMayEdit: frame.agentMayEdit
            ), image: model.thumbnails.load(id))
        }

        // MARK: Selection

        func collectionView(_ grid: NSCollectionView, didSelectItemsAt paths: Set<IndexPath>) { selectionChanged(added: paths) }
        func collectionView(_ grid: NSCollectionView, didDeselectItemsAt paths: Set<IndexPath>) { selectionChanged(added: []) }

        private func selectionChanged(added: Set<IndexPath>) {
            guard !isUpdating, let grid else { return }
            let selection = Set(grid.selectionIndexPaths.compactMap(id(at:)))
            // The photo just clicked or moved to leads; a range or rectangle keeps the current one if it is inside.
            var focus = added.count == 1 ? added.first.flatMap(id(at:)) : self.focus
            if focus.map({ !selection.contains($0) }) ?? true {
                focus = grid.selectionIndexPaths.min().flatMap(id(at:)) ?? self.focus
            }
            model.library.select(selection, focus: focus)
        }

        /// ⇧-click: everything from the focused photo to `id`. The focus stays put, so another ⇧-click resizes the range.
        private func selectRange(to id: UUID) {
            let library = model.library
            guard let end = library.ids.firstIndex(of: id) else { return }
            let start = library.focusID.flatMap(library.ids.firstIndex) ?? end
            library.select(Set(library.ids[min(start, end)...max(start, end)]), focus: library.ids[start])
        }

        /// ⌘-click: adds or removes one photo.
        private func toggle(_ id: UUID) {
            let library = model.library
            var selection = library.selection
            if selection.insert(id).inserted {
                library.select(selection, focus: id)
            } else {
                selection.remove(id)
                let focus = library.focusID == id ? library.ids.first(where: selection.contains) ?? id : library.focusID
                library.select(selection, focus: focus)
            }
        }

        // MARK: Dragging onto rolls

        func collectionView(_ grid: NSCollectionView, pasteboardWriterForItemAt path: IndexPath) -> (any NSPasteboardWriting)? {
            id(at: path).map { PhotoDrag.string(for: $0) as NSString }
        }

        // MARK: Context menu

        private func menu(for path: IndexPath) -> NSMenu? {
            guard let id = id(at: path) else { return nil }
            let library = model.library
            if !library.selection.contains(id) { library.select([id], focus: id) }
            let count = library.selectedIDs.count
            let menu = NSMenu()
            menu.autoenablesItems = false
            func add(_ title: String, enabled: Bool = true, to target: NSMenu? = nil, _ action: @escaping () -> Void) {
                let item = ClosureMenuItem(title: title, handler: action)
                item.isEnabled = enabled
                (target ?? menu).addItem(item)
            }
            func submenu(_ title: String) -> NSMenu {
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                let sub = NSMenu(title: title)
                sub.autoenablesItems = false
                item.submenu = sub
                menu.addItem(item)
                return sub
            }
            let missing = library.frame(id)?.isOffline == true
            if missing { add("Locate…") { [model] in model.locateFrame(id) } }
            add("Open in Darkroom", enabled: !missing) { FloatingTabs.shared.slide(to: .darkroom) { library.openInDarkroom(id) } }
            menu.addItem(.separator())
            add("Pick") { library.setFlag(.pick) }
            add("Reject") { library.setFlag(.reject) }
            add("Unflag") { library.setFlag(nil) }
            let stars = submenu("Stars")
            for n in 0...5 {
                add(n == 0 ? "None" : String(repeating: "★", count: n), to: stars) { library.setRating(n) }
            }
            let defaultEdit = model.defaultFrameEdit()
            let frames = library.selectedIDs.compactMap(library.frame)
            let anyAllowed = frames.contains(where: \.agentMayEdit)
            let allAllowed = !frames.isEmpty && frames.allSatisfy(\.agentMayEdit)
            let anyUndoable = frames.contains { $0.hasUndoableAgentEdit(defaultEdit: defaultEdit) }
            if model.agent.isAllowed || anyUndoable {
                menu.addItem(.separator())
                if model.agent.isAllowed {
                    let item = ClosureMenuItem(title: "Allow Agent Edits") { library.toggleAgentMayEdit() }
                    item.state = allAllowed ? .on : anyAllowed ? .mixed : .off
                    menu.addItem(item)
                }
                add("Undo Agent Edits", enabled: anyUndoable) { library.undoAgentEdits() }
            }
            menu.addItem(.separator())
            add("Copy Settings") { [weak self] in
                library.focus(id)
                self?.model.copySettings(from: id)
                library.show("Copied settings from \(library.frame(id)?.name ?? "photo")")
            }
            add(model.copiedFromName.map { "Paste Settings from \($0)" } ?? "Paste Settings", enabled: model.copiedEdit != nil) {
                library.pasteLook()
            }
            add("Paste Without Exposure and White Balance", enabled: model.copiedEdit != nil) {
                library.pasteLook(withoutExposure: true)
            }
            add("Reset Settings") { library.resetLook() }
            menu.addItem(.separator())
            let rolls = submenu("Add to Roll")
            for roll in library.rolls { add(roll.name, to: rolls) { library.add(library.selectedIDs, to: roll.id) } }
            if !library.rolls.isEmpty { rolls.addItem(.separator()) }
            add("New Roll…", to: rolls) { library.newRoll(with: library.selectedIDs) }
            add("Read Lightroom Flags and Ratings") { [model] in model.importLightroomMarks(for: library.selectedIDs) }
            add("Show in Finder", enabled: !missing) {
                NSWorkspace.shared.activateFileViewerSelecting(library.selectedIDs.compactMap { library.frame($0)?.sourceURL })
            }
            menu.addItem(.separator())
            if case .roll = library.source { add("Remove from Roll") { library.removeTargets() } }
            add("Remove \(count == 1 ? "Photo" : "\(count) Photos") from Latent…") {
                library.removeFromCatalog(library.selectedIDs)
            }
            return menu
        }
    }
}

/// Text form of a photo dragged from the grid to a roll.
enum PhotoDrag {
    private static let prefix = "latent-photo:"
    static func string(for id: UUID) -> String { prefix + id.uuidString }
    static func id(from string: String) -> UUID? {
        string.hasPrefix(prefix) ? UUID(uuidString: String(string.dropFirst(prefix.count))) : nil
    }
}

private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func run() { handler() }
}

/// Columns fill the width; cells are at least `targetWidth` wide.
private final class GridLayout: NSCollectionViewFlowLayout {
    var targetWidth = 172.0
    var contentInset = NSEdgeInsets(top: 4, left: 14, bottom: 20, right: 14)

    private var preparedWidth: CGFloat = 0

    override func prepare() {
        if let grid = collectionView {
            preparedWidth = grid.bounds.width
            let width = max(grid.bounds.width - contentInset.left - contentInset.right, targetWidth)
            let columns = max(1, ((width + minimumInteritemSpacing) / (targetWidth + minimumInteritemSpacing)).rounded(.down))
            let side = ((width - (columns - 1) * minimumInteritemSpacing) / columns).rounded(.down)
            itemSize = NSSize(width: side, height: side + PhotoCellView.captionHeight)
            sectionInset = NSEdgeInsets(top: contentInset.top, left: contentInset.left, bottom: 10, right: contentInset.right)
        }
        super.prepare()
    }

    /// Room to scroll the last row clear of the film strip.
    override var collectionViewContentSize: NSSize {
        var size = super.collectionViewContentSize
        size.height += contentInset.bottom
        return size
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        newBounds.width != preparedWidth || super.shouldInvalidateLayout(forBoundsChange: newBounds)
    }

    override func invalidationContext(forBoundsChange newBounds: NSRect) -> NSCollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(forBoundsChange: newBounds)
        if newBounds.width != preparedWidth, let flow = context as? NSCollectionViewFlowLayoutInvalidationContext {
            flow.invalidateFlowLayoutDelegateMetrics = true
            flow.invalidateFlowLayoutAttributes = true
        }
        return context
    }
}

final class GridCollectionView: NSCollectionView {
    var onDoubleClick: ((IndexPath) -> Void)?
    /// A ⇧-click (`true`) or ⌘-click (`false`) on a photo.
    var onModifiedClick: ((IndexPath, Bool) -> Void)?
    var menuForItem: ((IndexPath) -> NSMenu?)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Arrow keys work right away. Not while a search is being typed: the grid comes back as soon as something matches.
        if !(window?.firstResponder is NSText) { window?.makeFirstResponder(self) }
    }

    /// Like Finder's icon view: the click that brings the window forward also selects.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let path = indexPathForItem(at: convert(event.locationInWindow, from: nil))
        let extend = event.modifierFlags.contains(.shift)
        if let path, extend || event.modifierFlags.contains(.command) {
            window?.makeFirstResponder(self)
            onModifiedClick?(path, extend)
            return
        }
        super.mouseDown(with: event)
        if event.clickCount == 2, let path { onDoubleClick?(path) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        indexPathForItem(at: convert(event.locationInWindow, from: nil)).flatMap { menuForItem?($0) }
    }
}

private final class DayHeader: NSView, NSCollectionViewElement {
    static let identifier = NSUserInterfaceItemIdentifier("DayHeader")
    private let label = NSTextField(labelWithString: "")
    private static let format: DateFormatter = {
        let format = DateFormatter()
        format.dateStyle = .long
        format.timeStyle = .none
        format.timeZone = .gmt
        return format
    }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = PhotoCellView.canvasColor.cgColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            label.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func set(day: Date, count: Int) {
        let text = NSMutableAttributedString(
            string: Self.format.string(from: day),
            attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white]
        )
        text.append(NSAttributedString(
            string: "  \(count) photo\(count == 1 ? "" : "s")",
            attributes: [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.white.withAlphaComponent(0.55)]
        ))
        label.attributedStringValue = text
    }
}

final class PhotoCell: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("PhotoCell")
    let photo = PhotoCellView()
    override func loadView() { view = photo }
    override var isSelected: Bool { didSet { photo.isSelected = isSelected } }
    override func prepareForReuse() {
        super.prepareForReuse()
        photo.clear()
    }
}

/// One photo: the uncropped thumbnail, name, film tag, stars and flag badge.
final class PhotoCellView: NSView {
    struct Content: Equatable {
        var name = ""
        var flag: PhotoFlag?
        var rating = 0
        var filmTag: String?
        var filmColor = NSColor.gray
        var filmName: String?
        var isMissing = false
        var failed = false
        var isWaiting = false
        var isFocused = false
        var agentMayEdit = false
    }

    static let captionHeight: CGFloat = 40
    static let canvasColor = NSColor(white: 0.086, alpha: 1)
    private static let amber = NSColor(DarkroomTheme.amber)
    private static let padding: CGFloat = 8

    private let imageLayer = CALayer()
    /// Drawn over the image: badges and the focus ring.
    private let overlay = PhotoCellOverlay()
    private var content = Content()
    /// VoiceOver's "press": selects the photo.
    var onPress: (() -> Void)?
    var isSelected = false {
        didSet { if isSelected != oldValue { needsDisplay = true; updateAccessibility() } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.minificationFilter = .trilinear
        imageLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "opacity": NSNull()]
        layer?.addSublayer(imageLayer)
        addSubview(overlay)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let side = bounds.width - 2 * Self.padding
        imageLayer.frame = CGRect(x: Self.padding, y: Self.padding, width: side, height: bounds.height - Self.captionHeight - 1.5 * Self.padding)
        overlay.frame = bounds
        overlay.needsDisplay = true
        needsDisplay = true
    }

    func clear() {
        imageLayer.contents = nil
        content = Content()
        overlay.hasImage = false
    }

    func show(_ new: Content, image: CGImage?) {
        // A thumbnail that has to be read again keeps the old picture; a reused cell was cleared.
        if let image { imageLayer.contents = image }
        overlay.hasImage = imageLayer.contents != nil
        overlay.content = new
        guard new != content else { return }
        content = new
        imageLayer.opacity = new.flag == .reject || new.isMissing ? 0.3 : 1
        needsDisplay = true
        toolTip = [new.name, new.filmName].compactMap { $0 }.joined(separator: "\n")
        updateAccessibility()
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return onPress != nil
    }

    private func updateAccessibility() {
        var parts = [content.name]
        if let flag = content.flag { parts.append(flag == .pick ? "picked" : "rejected") }
        if content.rating > 0 { parts.append("\(content.rating) star\(content.rating == 1 ? "" : "s")") }
        if let film = content.filmName { parts.append(film) }
        if content.isMissing { parts.append("file missing") }
        if content.failed { parts.append("could not be read") }
        if content.agentMayEdit { parts.append("agent can edit") }
        setAccessibilityLabel(parts.joined(separator: ", "))
        setAccessibilitySelected(isSelected)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: isSelected ? 0.235 : 0.128, alpha: 1).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()

        let pad = Self.padding + 1
        let top = bounds.height - Self.captionHeight
        var right = bounds.width - pad
        if let tag = content.filmTag {
            let text = NSAttributedString(string: tag, attributes: [
                .font: NSFont.systemFont(ofSize: 9, weight: .bold), .foregroundColor: NSColor.black.withAlphaComponent(0.85),
            ])
            let size = text.size()
            let box = NSRect(x: right - size.width - 8, y: top + 2, width: size.width + 8, height: 14)
            content.filmColor.setFill()
            NSBezierPath(roundedRect: box, xRadius: 3.5, yRadius: 3.5).fill()
            text.draw(at: NSPoint(x: box.minX + 4, y: box.midY - size.height / 2))
            right = box.minX - 6
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        NSAttributedString(string: content.name, attributes: [
            .font: NSFont.systemFont(ofSize: 11), .paragraphStyle: style,
            .foregroundColor: NSColor.white.withAlphaComponent(0.78),
        ]).draw(in: NSRect(x: pad, y: top + 1, width: right - pad, height: 16))

        let detail: (String, NSColor)? = content.isMissing ? ("File missing", .systemRed)
            : content.failed ? ("Can't be read", .systemRed)
            : content.rating > 0 ? (String(repeating: "★", count: content.rating), Self.amber) : nil
        if let (text, color) = detail {
            NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: color, .kern: content.rating > 0 ? 1 : 0,
            ]).draw(at: NSPoint(x: pad, y: top + 18))
        }
    }
}

private final class PhotoCellOverlay: NSView {
    var content = PhotoCellView.Content() { didSet { if content != oldValue { needsDisplay = true } } }
    var hasImage = false { didSet { if hasImage != oldValue { needsDisplay = true } } }
    /// Configuring a symbol costs more than the rest of the cell, so each is made once.
    private static var symbols: [String: NSImage] = [:]

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        if content.isFocused {
            NSColor(DarkroomTheme.amber).setStroke()
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.25, dy: 1.25), xRadius: 8, yRadius: 8)
            ring.lineWidth = 2.5
            ring.stroke()
        }
        if let flag = content.flag {
            badge(flag == .pick ? "flag.fill" : "xmark", color: flag == .pick ? .white : .systemRed, x: 8)
        }
        if content.agentMayEdit {
            badge("sparkles", color: NSColor(DarkroomTheme.amber), x: content.flag == nil ? 8 : 33)
        }
        if content.isMissing || content.failed {
            badge("exclamationmark.triangle.fill", color: .systemRed, x: bounds.width - 29)
        } else if content.isWaiting {
            badge("hourglass", color: .white.withAlphaComponent(0.8), x: bounds.width - 29)
        }
        if !hasImage {
            let side = bounds.width * 0.5
            NSColor(white: 0.17, alpha: 1).setFill()
            let area = bounds.height - PhotoCellView.captionHeight
            NSBezierPath(
                roundedRect: NSRect(x: (bounds.width - side) / 2, y: (area - side) / 2 + 4, width: side, height: side), xRadius: 4, yRadius: 4
            ).fill()
        }
    }

    private func badge(_ symbol: String, color: NSColor, x: CGFloat) {
        let box = NSRect(x: x, y: 8, width: 21, height: 21)
        NSColor.black.withAlphaComponent(0.62).setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold).applying(.init(paletteColors: [color]))
        guard let image = Self.symbols[symbol]
            ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return }
        Self.symbols[symbol] = image
        let size = image.size
        image.draw(
            in: NSRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2, width: size.width, height: size.height),
            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil
        )
    }
}

import AppKit
import FilmSimCore
import Foundation
import Observation
import SwiftUI

enum LatentTab: String {
    case lightTable, darkroom, export
}

/// State of the Light Table: which photos are listed, which are selected, rolls, and undoable actions on many photos.
/// `DarkroomViewModel` keeps the photos themselves and the open one.
@MainActor
@Observable
final class LibraryModel {
    @ObservationIgnored unowned var model: DarkroomViewModel!

    // MARK: - View state

    private(set) var tab: LatentTab = LatentTab(rawValue: UserDefaults.standard.string(forKey: "tab") ?? "") ?? .lightTable {
        didSet {
            FloatingTabs.shared.show(tab)
            noteSelectedStock()
        }
    }
    var source: LibrarySource = .all { didSet { if source != oldValue { refresh() } } }
    var filter = LibraryFilter() { didSet { if filter != oldValue { refresh() } } }
    var sort = LibrarySort(rawValue: UserDefaults.standard.string(forKey: "librarySort") ?? "") ?? .captureTime {
        didSet {
            UserDefaults.standard.set(sort.rawValue, forKey: "librarySort")
            refresh()
        }
    }
    var groupByDay = (UserDefaults.standard.object(forKey: "groupByDay") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(groupByDay, forKey: "groupByDay")
            refresh()
        }
    }
    static let cellSizeRange: ClosedRange<Double> = 120...360
    var cellSize: Double = (UserDefaults.standard.object(forKey: "cellSize") as? Double) ?? 172 {
        didSet { UserDefaults.standard.set(cellSize, forKey: "cellSize") }
    }

    // MARK: - Settings

    var advanceAfterRating = (UserDefaults.standard.object(forKey: "advanceAfterRating") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(advanceAfterRating, forKey: "advanceAfterRating") }
    }
    var buildPreviewsOnImport = (UserDefaults.standard.object(forKey: "buildPreviewsOnImport") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(buildPreviewsOnImport, forKey: "buildPreviewsOnImport") }
    }
    var lightroomImport = LightroomImportChoice(rawValue: UserDefaults.standard.string(forKey: "lightroomImport") ?? "") ?? .ask {
        didSet { UserDefaults.standard.set(lightroomImport.rawValue, forKey: "lightroomImport") }
    }

    // MARK: - The list

    private(set) var sections: [LibrarySection] = []
    /// `sections`, flattened: also the order of the Darkroom's frame list.
    private(set) var ids: [UUID] = []
    private(set) var counts: [LibrarySource: Int] = [:]
    private(set) var folders: [String] = []
    private(set) var cameras: [String] = []
    /// Films in use, for the filter menu.
    private(set) var usedStockIDs: [String] = []
    /// How many photos of the whole catalog were given each film, and how many have none, for the Stock window.
    private(set) var photosByStockID: [String: Int] = [:]
    private(set) var photosWithoutStock = 0
    private(set) var hasAnyAgentEdit = false
    /// Bumped when anything a cell shows may have changed.
    private(set) var revision = 0
    @ObservationIgnored private var indexByID: [UUID: Int] = [:]
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    private(set) var selection: Set<UUID> = [] { didSet { noteSelectedStock() } }
    private(set) var focusID: UUID? { didSet { noteSelectedStock() } }
    /// More than one photo was chosen together. Stays true while a filter thins them out, unlike `selection.count > 1`.
    @ObservationIgnored private var choseSeveral = false

    var rolls: [CatalogRoll] = []

    func index(of id: UUID) -> Int? {
        if let i = indexByID[id], i < model.frames.count, model.frames[i].id == id { return i }
        return model.frames.firstIndex { $0.id == id }
    }

    func frame(_ id: UUID) -> RollFrame? { index(of: id).map { model.frames[$0] } }

    func refresh() {
        refreshTask?.cancel()
        refreshTask = nil
        indexByID = Dictionary(uniqueKeysWithValues: model.frames.enumerated().map { ($1.id, $0) })
        let defaultEdit = model.defaultFrameEdit()
        let items = model.frames.compactMap { Self.item($0, defaultEdit: defaultEdit) }

        var counts: [LibrarySource: Int] = [.all: items.count, .missing: items.count(where: \.isMissing)]
        let lastImport = LibraryQuery.lastImportID(items)
        counts[.lastImport] = lastImport.map { last in items.count { $0.importID == last } } ?? 0
        for item in items { counts[.folder(item.folder), default: 0] += 1 }
        for roll in rolls { counts[.roll(roll.id)] = roll.frameIDs.count }
        if counts != self.counts { self.counts = counts }
        let folders = Set(items.map(\.folder)).sorted {
            ($0 as NSString).lastPathComponent.localizedStandardCompare(($1 as NSString).lastPathComponent) == .orderedAscending
        }
        if folders != self.folders { self.folders = folders }
        let cameras = Set(items.compactMap(\.camera)).sorted()
        if cameras != self.cameras { self.cameras = cameras }
        var photosByStockID: [String: Int] = [:]
        for case let id? in items.map(\.stockID) { photosByStockID[id, default: 0] += 1 }
        if photosByStockID != self.photosByStockID { self.photosByStockID = photosByStockID }
        let photosWithoutStock = items.count { $0.stockID == nil }
        if photosWithoutStock != self.photosWithoutStock { self.photosWithoutStock = photosWithoutStock }
        let stocks = photosByStockID.keys.sorted()
        if stocks != usedStockIDs { usedStockIDs = stocks }
        let hasAnyAgentEdit = items.contains { $0.hasAgentEdit }
        if hasAnyAgentEdit != self.hasAnyAgentEdit { self.hasAnyAgentEdit = hasAnyAgentEdit }
        if source == .missing, counts[.missing] == 0 { source = .all; return }

        let sections = LibraryQuery.sections(
            items: items, source: source, rolls: rolls, filter: filter, sort: sort, groupByDay: groupByDay
        )
        if sections != self.sections {
            let oldPosition = focusID.flatMap(ids.firstIndex) ?? 0
            self.sections = sections
            ids = sections.flatMap(\.ids)
            let shown = Set(ids)
            let hadSelection = !selection.isEmpty
            selection.formIntersection(shown)
            // None of the photos chosen together is left: back to the grid with nothing selected, so the next key can't mark
            // a photo that wasn't one of them.
            if choseSeveral, hadSelection, selection.isEmpty { isLoupeOpen = false }
            // The focused photo left the list (rejected under a filter, removed): next is another selected one, else the one
            // that took its place. With nothing listed it is kept, for when the search or filter is cleared.
            if !ids.isEmpty, focusID.map({ !shown.contains($0) }) ?? true {
                let position = min(oldPosition, ids.count - 1)
                focus(ids[position...].first(where: selection.contains) ?? ids.last(where: selection.contains) ?? ids[position])
            } else if focusID.map({ indexByID[$0] == nil }) ?? false {
                focus(nil)
            }
        }
        revision &+= 1
        if tab == .export { model.exportTab.prefillSubfolder() }
    }

    /// For changes made elsewhere, which can come in quick runs (slider drags, previews building).
    func scheduleRefresh() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    private static func item(_ frame: RollFrame, defaultEdit: CatalogFrameEdit) -> LibraryPhoto? {
        // The HDR test chart isn't a photo.
        guard frame.fileRef != nil else { return nil }
        return LibraryPhoto(
            id: frame.id, name: frame.name, folder: frame.folderPath, date: frame.capture?.date ?? frame.addedAt,
            addedAt: frame.addedAt, flag: frame.flag, rating: frame.rating, comment: frame.comment?.text,
            stockID: frame.edit?.settings.stockID, camera: frame.capture?.camera, importID: frame.importID, isMissing: frame.isOffline,
            agentMayEdit: frame.agentMayEdit, hasAgentEdit: frame.hasUndoableAgentEdit(defaultEdit: defaultEdit)
        )
    }

    /// The grid tells which cells are on screen and redraws single cells.
    @ObservationIgnored var onScreenIDs: () -> [UUID] = { [] }
    @ObservationIgnored var redraw: ([UUID]?) -> Void = { _ in }
    /// Gives the grid the keyboard.
    @ObservationIgnored var focusGrid: () -> Void = {}
    func redrawCells(_ ids: [UUID]? = nil) { redraw(ids) }

    var sourceTitle: String {
        switch source {
        case .all: return "All Photos"
        case .lastImport: return "Last Import"
        case .missing: return "Missing Files"
        case let .roll(id): return rolls.first { $0.id == id }?.name ?? "Roll"
        case let .folder(path): return (path as NSString).lastPathComponent
        }
    }

    /// The film all selected photos have, if it is the same one and they were edited.
    var commonStockID: String? {
        let stocks = Set(targets.map { frame($0)?.edit?.settings.stockID })
        return stocks.count == 1 ? stocks.first! : nil
    }

    /// `commonStockID` as it was when these photos were selected on the Light Table.
    private(set) var selectedStockID: String?
    @ObservationIgnored private var notedTargets: Set<UUID> = []

    private func noteSelectedStock() {
        let photos = tab == .lightTable ? Set(targets) : []
        guard photos != notedTargets else { return }
        notedTargets = photos
        selectedStockID = commonStockID
    }

    // MARK: - Selection

    /// Photos an action applies to: the open one in the Darkroom and the focused one in the loupe, else the whole selection.
    /// None in the Export tab, which only exports.
    var targets: [UUID] {
        switch tab {
        case .darkroom: model.activeFrameID.map { [$0] } ?? []
        case .lightTable: isLoupeOpen ? focusID.map { [$0] } ?? [] : selectedIDs
        case .export: []
        }
    }

    /// The selection in list order.
    var selectedIDs: [UUID] { ids.filter(selection.contains) }

    func focus(_ id: UUID?) {
        guard id != focusID else { return }
        commitComment()
        focusID = id
        if tab != .darkroom {
            isZoomed = false
            model.releaseFullResolutionIfAway()
            model.scheduleStripRender(delay: 0.15)
        }
    }

    func select(_ ids: Set<UUID>, focus id: UUID?) {
        if selection != ids {
            commitComment()
            selection = ids
        }
        choseSeveral = ids.count > 1
        focus(id)
    }

    func selectAll() { select(Set(ids), focus: focusID ?? ids.first) }

    /// Shows `ids` in `source` without filters, selected.
    func reveal(_ ids: [UUID], in source: LibrarySource) {
        filter = LibraryFilter()
        self.source = source
        refresh()
        isLoupeOpen = false
        // A whole import stays unselected except its first photo, so a stray key can't flag all of it.
        let first = self.ids.first(where: Set(ids).contains)
        select(first.map { [$0] } ?? [], focus: first)
    }

    // MARK: - Tabs

    /// For clicks, keys and menus: the tab control starts to slide, and the pane follows right after. Code that goes on with the new tab
    /// calls `setTab`, which is done when it returns.
    func switchTab(to new: LatentTab) {
        guard new != tab else { return }
        FloatingTabs.shared.slide(to: new) { [self] in setTab(new) }
    }

    func setTab(_ new: LatentTab) {
        guard new != tab, !model.isLocked else { return }
        model.endCropSession(apply: true)
        commitComment()
        let old = tab
        switch new {
        case .darkroom:
            isLoupeOpen = false
            tab = new
            if let id = focusID, id != model.activeFrameID {
                model.selectFrame(id)
            } else {
                model.reloadOpenPhotoIfOutdated()
            }
        case .lightTable, .export:
            model.commitPendingHistory()
            tab = new
            // Between these two the selection stays as it is.
            if old == .darkroom, let id = model.activeFrameID, ids.contains(id) {
                if new == .export, selection.contains(id) { focus(id) } else { select([id], focus: id) }
            }
            model.releaseFullResolutionIfAway()
        }
        // The Export tab needs a selection, which isn't saved, so the app never starts there.
        UserDefaults.standard.set((new == .export ? .lightTable : new).rawValue, forKey: "tab")
        model.scheduleStripRender(delay: 0.05)
        refresh()
        if new == .export { model.exportTab.opened() }
    }

    func openInDarkroom(_ id: UUID) {
        if model.isLocked { return }
        commitComment()
        if id != model.activeFrameID { model.endCropSession(apply: true) }
        if ids.contains(id) { focus(id) }
        if tab != .darkroom {
            isLoupeOpen = false
            tab = .darkroom
            UserDefaults.standard.set(tab.rawValue, forKey: "tab")
        }
        if id != model.activeFrameID { model.selectFrame(id) } else { model.reloadOpenPhotoIfOutdated() }
        model.scheduleStripRender(delay: 0.05)
    }

    func engineReady() {
        model.startPreviewQueue()
        model.scheduleStripRender(delay: 0.1)
    }

    // MARK: - Loupe

    private(set) var isLoupeOpen = false { didSet { noteSelectedStock() } }
    var showsBefore = false
    var isZoomed = false

    /// Two to four selected photos are shown side by side; otherwise one at a time.
    var loupeIDs: [UUID] {
        let chosen = selectedIDs
        if (2...4).contains(chosen.count) { return chosen }
        return focusID.map { [$0] } ?? []
    }

    /// What the arrow keys step through in the loupe.
    var loupeRange: [UUID] {
        let chosen = selectedIDs
        return chosen.count > 1 ? chosen : ids
    }

    func toggleLoupe() {
        commitComment()
        guard focusID != nil else { return }
        isLoupeOpen.toggle()
        isZoomed = false
        showsBefore = false
        if let id = focusID, selection.count <= 1 { select([id], focus: id) }
    }

    func step(_ offset: Int) {
        let range = loupeRange
        guard let id = focusID, let i = range.firstIndex(of: id) else { return }
        let next = range[min(max(i + offset, 0), range.count - 1)]
        select(selection.count > 1 ? selection : [next], focus: next)
    }

    // MARK: - Messages

    struct Message: Equatable {
        enum Action: Equatable {
            case undo
            case allowAgain([UUID])
        }

        var text: String
        var action: Action?
        var canUndo: Bool { action == .undo }
        let id = UUID()
    }

    private(set) var message: Message?

    func show(_ text: String, canUndo: Bool = false) {
        show(Message(text: text, action: canUndo ? .undo : nil))
    }

    func show(_ text: String, allowAgain ids: [UUID]) {
        show(Message(text: text, action: ids.isEmpty ? nil : .allowAgain(ids)))
    }

    private func show(_ new: Message) {
        message = new
        // The user may be with the agent when its session ends, so this one waits for them.
        if case .allowAgain = new.action { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if self?.message == new { self?.message = nil }
        }
    }

    func dismissMessage() { message = nil }

    // MARK: - Undo

    private struct Marks: Equatable {
        var flag: PhotoFlag?
        var rating: Int
        var comment: PhotoComment?

        init(_ frame: RollFrame) {
            flag = frame.flag
            rating = frame.rating
            comment = frame.comment
        }
    }
    private struct Look: Equatable { var edit: CatalogFrameEdit?; var history: EditHistory? }
    private struct AgentEditPair: Equatable { var before: AgentEdit?; var after: AgentEdit? }
    private struct AgentUndoSnap: Equatable {
        var flag: PhotoFlag?
        var rating: Int
        var comment: PhotoComment?
        var edit: CatalogFrameEdit?
        var history: EditHistory?
        var agentEdit: AgentEdit?
        var touchedLook: Bool

        init(_ frame: RollFrame, touchedLook: Bool) {
            flag = frame.flag
            rating = frame.rating
            comment = frame.comment
            edit = frame.edit
            history = frame.history
            agentEdit = frame.agentEdit
            self.touchedLook = touchedLook
        }
    }
    private enum Change {
        case marks(before: [UUID: Marks], after: [UUID: Marks], agentEdits: [UUID: AgentEditPair] = [:])
        case look(before: [UUID: Look], after: [UUID: Look], agentEdits: [UUID: AgentEditPair] = [:])
        case rolls(before: [CatalogRoll], after: [CatalogRoll])
        case agentPermission(before: [UUID: Bool], after: [UUID: Bool])
        case agentUndo(before: [UUID: AgentUndoSnap], after: [UUID: AgentUndoSnap])
        /// Frames with their index in the catalog, in ascending order.
        case removal(frames: [(Int, RollFrame)], rollsBefore: [CatalogRoll])
    }
    private struct Step { var label: String; var change: Change }

    private var undoSteps: [Step] = []
    private var redoSteps: [Step] = []
    var undoLabel: String? { changedCommentID.map { "Comment" + subject([$0]) } ?? undoSteps.last?.label }
    var redoLabel: String? { changedCommentID == nil ? redoSteps.last?.label : nil }

    private func record(_ label: String, _ change: Change) {
        undoSteps.append(Step(label: label, change: change))
        if undoSteps.count > 100 { undoSteps.removeFirst() }
        redoSteps.removeAll()
    }

    func undo() {
        if model.isLocked { return }
        commitComment()
        guard let step = undoSteps.popLast() else { return }
        let (done, note) = apply(step.change, forward: false)
        var label = step.label
        if case let .removal(frames, _) = step.change, case let .removal(back, _) = done, back.count < frames.count {
            label = "Removed\(subject(back.map(\.1.id)))"
        }
        if let done { redoSteps.append(Step(label: label, change: done)) }
        show([done == nil ? nil : "Undid: \(label)", note].compactMap { $0 }.joined(separator: ". "))
    }

    func redo() {
        if model.isLocked { return }
        commitComment()
        guard let step = redoSteps.popLast() else { return }
        let (done, note) = apply(step.change, forward: true)
        if let done { undoSteps.append(Step(label: step.label, change: done)) }
        show([done == nil ? nil : step.label, note].compactMap { $0 }.joined(separator: ". "), canUndo: done != nil)
    }

    private func leftAlone(_ ids: [UUID], _ reason: String = "newer changes") -> String? {
        if ids.isEmpty { return nil }
        if ids.count == 1 { return "\(frame(ids[0])?.name ?? "1 photo") has \(reason) and was left alone" }
        return "\(ids.count) photos have \(reason) and were left alone"
    }

    /// Gives a photo that was added again what it lacks itself from the removed one: look, flag, stars, comment. Returns what it got.
    private func giveBack(_ old: RollFrame, to id: UUID) -> [String] {
        // Closing it may apply an open crop, and then it has a look of its own.
        if id == model.activeFrameID, old.edit != nil, frame(id)?.edit == nil { model.releaseActiveFrame() }
        guard let i = index(of: id) else { return [] }
        var got: [String] = []
        if model.frames[i].edit == nil, old.edit != nil {
            model.frames[i].edit = old.edit
            model.frames[i].history = old.history
            model.requestPreviews([id])
            got.append("settings")
        }
        if model.frames[i].flag == nil, old.flag != nil {
            model.frames[i].flag = old.flag
            got.append("flag")
        }
        if model.frames[i].rating == 0, old.rating > 0 {
            model.frames[i].rating = old.rating
            got.append("stars")
        }
        if model.frames[i].comment == nil, old.comment != nil {
            model.frames[i].comment = old.comment
            got.append("comment")
        }
        if !model.frames[i].agentMayEdit, old.agentMayEdit {
            model.frames[i].agentMayEdit = true
            got.append("agent permission")
        }
        if model.frames[i].agentEdit == nil, old.agentEdit != nil {
            model.frames[i].agentEdit = old.agentEdit
        }
        return got
    }

    /// Returns what was changed (nil if nothing), for the opposite direction, and what to say about the photos left alone because
    /// their look was changed after this step, in the Darkroom or from its sidebar: the older look would overwrite the newer one
    /// and its history. For a removal, about those whose file has been added again: they stay instead of the removed ones.
    private func apply(_ change: Change, forward: Bool) -> (done: Change?, note: String?) {
        var done: Change? = change
        var note: String?
        model.commitPendingHistory()
        switch change {
        case let .marks(before, after, agentEdits):
            var updatedAgentEdits: [UUID: AgentEditPair] = [:]
            for (id, marks) in forward ? after : before {
                guard let i = index(of: id) else { continue }
                model.frames[i].flag = marks.flag
                model.frames[i].rating = marks.rating
                // A photo may have got a comment back since a step that was only about its flag.
                if before[id]?.comment != after[id]?.comment { model.frames[i].comment = marks.comment }
                if let pair = agentEdits[id], model.frames[i].agentEdit == (forward ? pair.before : pair.after) {
                    model.frames[i].agentEdit = forward ? pair.after : pair.before
                    updatedAgentEdits[id] = pair
                }
            }
            done = .marks(before: before, after: after, agentEdits: updatedAgentEdits)
        case let .look(before, after, agentEdits):
            let expected = forward ? before : after
            let skipped = expected.compactMap { id, look in
                frame(id).flatMap { Look(edit: $0.edit, history: $0.history) == look ? nil : id }
            }
            note = leftAlone(skipped)
            let looks = (forward ? after : before).filter { !skipped.contains($0.key) }
            if let active = model.activeFrameID, looks[active] != nil { model.releaseActiveFrame() }
            var updatedAgentEdits: [UUID: AgentEditPair] = [:]
            for (id, look) in looks {
                guard let i = index(of: id) else { continue }
                model.frames[i].edit = look.edit
                model.frames[i].history = look.history
                if let pair = agentEdits[id], model.frames[i].agentEdit == (forward ? pair.before : pair.after) {
                    model.frames[i].agentEdit = forward ? pair.after : pair.before
                    updatedAgentEdits[id] = pair
                }
            }
            done = looks.isEmpty ? nil : .look(
                before: before.filter { looks[$0.key] != nil },
                after: after.filter { looks[$0.key] != nil },
                agentEdits: updatedAgentEdits
            )
            model.requestPreviews(Array(looks.keys))
        case let .rolls(before, after):
            rolls = forward ? after : before
        case let .agentPermission(before, after):
            let values = forward ? after : before
            for (id, allowed) in values {
                guard let i = index(of: id) else { continue }
                model.frames[i].agentMayEdit = allowed
            }
            redrawCells(Array(values.keys))
        case let .agentUndo(before, after):
            let expected = forward ? before : after
            let target = forward ? after : before
            let skipped = expected.compactMap { id, snap -> UUID? in
                guard snap.touchedLook else { return nil }
                return frame(id).flatMap {
                    Look(edit: $0.edit, history: $0.history) == Look(edit: snap.edit, history: snap.history) ? nil : id
                }
            }
            note = leftAlone(skipped)
            let applied = target.filter { !skipped.contains($0.key) }
            done = applied.isEmpty ? nil : .agentUndo(
                before: before.filter { applied[$0.key] != nil },
                after: after.filter { applied[$0.key] != nil }
            )
            if let active = model.activeFrameID, applied[active]?.touchedLook == true { model.releaseActiveFrame() }
            var lookIDs: [UUID] = []
            for (id, snap) in applied {
                guard let i = index(of: id), let prev = expected[id] else { continue }
                if prev.flag != snap.flag { model.frames[i].flag = snap.flag }
                if prev.rating != snap.rating { model.frames[i].rating = snap.rating }
                if prev.comment != snap.comment { model.frames[i].comment = snap.comment }
                if snap.touchedLook {
                    model.frames[i].edit = snap.edit
                    model.frames[i].history = snap.history
                    lookIDs.append(id)
                }
                model.frames[i].agentEdit = snap.agentEdit
            }
            if !lookIDs.isEmpty {
                model.requestPreviews(lookIDs)
                model.scheduleStripRender(delay: 0.15)
            }
            redrawCells(Array(applied.keys))
        case let .removal(frames, rollsBefore):
            if forward {
                // As they are now: they may have been edited since the undo brought them back.
                let gone = Set(frames.map(\.1.id))
                done = .removal(frames: model.frames.enumerated().filter { gone.contains($1.id) }.map { ($0, $1) }, rollsBefore: rolls)
                delete(gone)
            } else {
                let here = model.photosByPath
                var addedAgain: [UUID: UUID] = [:]
                for (_, frame) in frames where frame.bracketRefs == nil {
                    if let path = frame.sourceURL?.standardizedFileURL.path { addedAgain[frame.id] = here[path] }
                }
                let back = frames.filter { addedAgain[$0.1.id] == nil }
                for (i, frame) in back { model.frames.insert(frame, at: min(i, model.frames.count)) }
                rolls = rollsBefore
                for i in rolls.indices { rolls[i].frameIDs = rolls[i].frameIDs.map { addedAgain[$0] ?? $0 } }
                var got: [UUID: [String]] = [:]
                for (_, frame) in frames {
                    if let id = addedAgain[frame.id] { got[id, default: []] += giveBack(frame, to: id) }
                }
                let helped = got.filter { !$0.value.isEmpty }
                let again: String? = switch helped.count {
                case 0: nil
                case 1: "\(frame(helped.first!.key)?.name ?? "1 photo") has been added again and got its earlier "
                    + helped.first!.value.formatted(.list(type: .and)) + " back"
                default: "\(helped.count) photos have been added again and got earlier settings, flags, stars or comments back"
                }
                let alone = leftAlone(got.filter { $0.value.isEmpty }.map(\.key), "been added again")
                note = again == nil && alone == nil ? nil : [again, alone].compactMap { $0 }.joined(separator: ". ")
                done = back.isEmpty ? nil : .removal(frames: back, rollsBefore: rolls)
            }
        }
        refresh()
        model.scheduleCatalogSave()
        return (done, note)
    }

    // MARK: - Agent permissions

    var canUndoAgentEdits: Bool {
        let defaults = model.defaultFrameEdit()
        return targets.contains { frame($0)?.hasUndoableAgentEdit(defaultEdit: defaults) == true }
    }

    func setAgentMayEdit(_ allowed: Bool, for ids: [UUID]? = nil) {
        if model.isLocked { return }
        var before: [UUID: Bool] = [:]
        var after: [UUID: Bool] = [:]
        for id in ids ?? targets {
            guard let i = index(of: id), model.frames[i].agentMayEdit != allowed else { continue }
            before[id] = model.frames[i].agentMayEdit
            after[id] = allowed
            model.frames[i].agentMayEdit = allowed
        }
        guard !before.isEmpty else { return }
        let changed = Array(before.keys)
        let text = (allowed ? "Allowed agent edits" : "Closed to agents") + subject(changed)
        record(text, .agentPermission(before: before, after: after))
        if before.count > 1 { show(text, canUndo: true) }
        refresh()
        redrawCells(changed)
        model.scheduleCatalogSave()
    }

    func toggleAgentMayEdit() {
        if model.isLocked { return }
        let frames = targets.compactMap(frame)
        guard !frames.isEmpty else { return }
        setAgentMayEdit(!frames.allSatisfy(\.agentMayEdit))
    }

    func allowAgain(_ ids: [UUID]) {
        guard !model.isLocked, model.agent.isAllowed else { return }
        let existing = ids.filter { index(of: $0) != nil }
        guard !existing.isEmpty else {
            if case .allowAgain = message?.action { dismissMessage() }
            return
        }
        setAgentMayEdit(true, for: existing)
        if case .allowAgain = message?.action { dismissMessage() }
    }

    /// Closes all photos to agents without adding an undo step, and prevents undo/redo of earlier steps from reopening them.
    func closeAllAgentPermissions() {
        var changed: [UUID] = []
        for i in model.frames.indices where model.frames[i].agentMayEdit {
            model.frames[i].agentMayEdit = false
            changed.append(model.frames[i].id)
        }
        func clean(_ steps: inout [Step]) {
            steps = steps.compactMap { step in
                switch step.change {
                case .agentPermission:
                    return nil
                case let .removal(frames, rollsBefore):
                    let cleared = frames.map { index, frame -> (Int, RollFrame) in
                        var copy = frame
                        copy.agentMayEdit = false
                        return (index, copy)
                    }
                    return Step(label: step.label, change: .removal(frames: cleared, rollsBefore: rollsBefore))
                case .marks, .look, .rolls, .agentUndo:
                    return step
                }
            }
        }
        clean(&undoSteps)
        clean(&redoSteps)
        refresh()
        redrawCells(changed.isEmpty ? nil : changed)
    }

    /// Undoes agent edits on the selected photos, keeping any newer user changes per kind.
    func undoAgentEdits() {
        guard !model.isLocked else { return }
        commitComment()
        model.commitPendingHistory()
        let defaults = model.defaultFrameEdit()
        var before: [UUID: AgentUndoSnap] = [:]
        var after: [UUID: AgentUndoSnap] = [:]
        var keptNewerCount = 0
        var lookChangedIDs: [UUID] = []

        for id in targets {
            guard let i = index(of: id),
                  let ae = model.frames[i].agentEdit,
                  model.frames[i].hasUndoableAgentEdit(defaultEdit: defaults) else { continue }
            let orig = model.frames[i]
            var keptNewerMark = false
            var touchedLook = false

            if ae.before.flag != ae.after.flag {
                if model.frames[i].flag == ae.after.flag {
                    model.frames[i].flag = ae.before.flag
                } else if model.frames[i].flag != ae.before.flag {
                    keptNewerMark = true
                }
            }
            if (ae.before.rating ?? 0) != (ae.after.rating ?? 0) {
                if model.frames[i].rating == (ae.after.rating ?? 0) {
                    model.frames[i].rating = ae.before.rating ?? 0
                } else if model.frames[i].rating != (ae.before.rating ?? 0) {
                    keptNewerMark = true
                }
            }
            if ae.before.comment != ae.after.comment {
                if model.frames[i].comment == ae.after.comment {
                    model.frames[i].comment = ae.before.comment
                } else if model.frames[i].comment != ae.before.comment {
                    keptNewerMark = true
                }
            }
            if ae.before.edit != ae.after.edit {
                if model.frames[i].edit == ae.after.edit {
                    if id == model.activeFrameID { model.releaseActiveFrame() }
                    model.frames[i].edit = ae.before.edit
                    model.frames[i].history = ae.historyBefore
                    touchedLook = true
                } else if model.frames[i].edit != ae.before.edit {
                    let target = ae.before.edit ?? defaults
                    if model.frames[i].edit != target {
                        if id == model.activeFrameID { model.releaseActiveFrame() }
                        model.ensureHistory(at: i)
                        model.frames[i].history?.record(target, label: "Undo Agent Edits")
                        model.frames[i].edit = target
                        touchedLook = true
                    }
                }
            }

            model.frames[i].agentEdit = nil
            before[id] = AgentUndoSnap(orig, touchedLook: touchedLook)
            after[id] = AgentUndoSnap(model.frames[i], touchedLook: touchedLook)
            if touchedLook { lookChangedIDs.append(id) }
            if keptNewerMark { keptNewerCount += 1 }
        }

        guard !before.isEmpty else { return }
        let changedIDs = Array(before.keys)
        let label = "Undo Agent Edits" + subject(changedIDs)
        record(label, .agentUndo(before: before, after: after))

        var text = "Undid agent edits" + subject(changedIDs) + "."
        if keptNewerCount > 0 {
            text += changedIDs.count == 1
                ? " Kept a newer flag, stars or comment."
                : " \(keptNewerCount) kept a newer flag, stars or comment."
        }
        show(text, canUndo: true)

        if !lookChangedIDs.isEmpty {
            model.requestPreviews(lookChangedIDs)
            model.scheduleStripRender(delay: 0.15)
        }
        refresh()
        if !model.agent.isAllowed && !hasAnyAgentEdit && filter.agent != .any {
            filter.agent = .any
        }
        redrawCells(changedIDs)
        model.scheduleCatalogSave()
    }

    // MARK: - Flags, stars and comments

    func setFlag(_ flag: PhotoFlag?) {
        mark(flag == .pick ? "Picked" : flag == .reject ? "Rejected" : "Unflagged") { $0.flag = flag }
    }

    func setRating(_ rating: Int) {
        mark(rating == 0 ? "Stars cleared" : "Rated " + String(repeating: "★", count: rating)) { $0.rating = rating }
    }

    private func mark(_ label: String, _ change: (inout RollFrame) -> Void) {
        let ids = targets
        guard !ids.isEmpty, !model.isLocked else { return }
        // Side by side, the photos stay put, also when only one of them is left.
        let next: UUID? = {
            guard isLoupeOpen, advanceAfterRating, loupeIDs.count == 1, !choseSeveral || selection.count > 1, let id = focusID,
                  let i = loupeRange.firstIndex(of: id), i + 1 < loupeRange.count else { return nil }
            return loupeRange[i + 1]
        }()
        setMarks(ids, label: label, change)
        if let next, self.ids.contains(next) { select(selection.count > 1 ? selection : [next], focus: next) }
    }

    /// Doesn't ask whether the window is locked: the agent's marks come through here too.
    func setMarks(_ ids: [UUID], label: String, recordAgentEdit: Bool = false, _ change: (inout RollFrame) -> Void) {
        var before: [UUID: Marks] = [:]
        var after: [UUID: Marks] = [:]
        var agentEdits: [UUID: AgentEditPair] = [:]
        for id in ids {
            guard let i = index(of: id) else { continue }
            let previous = model.frames[i]
            var frame = previous
            change(&frame)
            guard Marks(frame) != Marks(previous) else { continue }
            before[id] = Marks(previous)
            after[id] = Marks(frame)
            if recordAgentEdit {
                frame.recordAgentChange(from: previous)
                agentEdits[id] = AgentEditPair(before: previous.agentEdit, after: frame.agentEdit)
            }
            model.frames[i] = frame
        }
        guard !before.isEmpty else { return }
        let text = label + subject(Array(before.keys))
        record(text, .marks(before: before, after: after, agentEdits: agentEdits))
        // One photo at a time the change is visible on the photo; no message needed.
        if before.count > 1 { show(text, canUndo: true) }
        refresh()
        model.scheduleCatalogSave()
    }

    /// Sets the comments of these photos as one undo step; blank text removes a comment. One that has this text already keeps its author.
    func setComments(_ texts: [UUID: String], by author: PhotoComment.Author) {
        setMarks(Array(texts.keys), label: "Comment") { frame in
            let new = PhotoComment(texts[frame.id] ?? "", by: author)
            if new?.text != frame.comment?.text { frame.comment = new }
        }
    }

    /// The comment being typed, and the photo it is for whatever is selected by now.
    private(set) var commentDraft: (id: UUID, text: String)?

    /// The photo whose comment the typing has changed so far.
    var changedCommentID: UUID? {
        guard let draft = commentDraft, let frame = frame(draft.id),
              PhotoComment(draft.text, by: .user)?.text != frame.comment?.text else { return nil }
        return draft.id
    }

    func typeComment(_ text: String, for id: UUID) {
        if model.isLocked { return }
        if commentDraft?.id != id { commitComment() }
        commentDraft = (id, text)
    }

    /// Ends the typing: what was typed becomes the photo's comment.
    func commitComment() {
        guard let draft = commentDraft else { return }
        commentDraft = nil
        setComments([draft.id: draft.text], by: .user)
    }

    /// " · 6 photos", or the photo's name.
    private func subject(_ ids: [UUID]) -> String {
        " · " + (ids.count == 1 ? frame(ids[0])?.name ?? "1 photo" : "\(ids.count) photos")
    }

    /// Fills in flags and stars where the photo has none in Latent.
    func applyImportedMarks(_ marks: [UUID: PhotoMarks]) {
        if model.isLocked { return }
        let before = undoSteps.count
        setMarks(Array(marks.keys), label: "Lightroom flags and ratings") { frame in
            guard let mark = marks[frame.id] else { return }
            if frame.flag == nil { frame.flag = mark.flag }
            if frame.rating == 0 { frame.rating = mark.rating }
        }
        if undoSteps.count == before { show("These photos already have flags or ratings in Latent.") }
    }

    // MARK: - Looks

    /// Applies `change` to each photo as one step of its history, and as one undo step here.
    private func setLooks(_ label: String, _ change: (CatalogFrameEdit) -> CatalogFrameEdit) {
        if model.isLocked { return }
        let ids = targets
        var before: [UUID: Look] = [:]
        var after: [UUID: Look] = [:]
        if let active = model.activeFrameID, ids.contains(active) {
            model.endCropSession(apply: true)
            model.commitPendingHistory()
            // The open photo stays open, with its developed picture, if this is the look it has.
            let old = frame(active)?.edit ?? model.defaultFrameEdit()
            if change(old) != old { model.releaseActiveFrame() }
        }
        for id in ids {
            guard let i = index(of: id) else { continue }
            let old = model.frames[i].edit ?? model.defaultFrameEdit()
            let new = change(old)
            // Choosing the default film for an unedited photo is still a choice.
            guard new != old || model.frames[i].edit == nil else { continue }
            before[id] = Look(edit: model.frames[i].edit, history: model.frames[i].history)
            model.ensureHistory(at: i)
            model.frames[i].edit = new
            model.frames[i].history?.record(new, label: label)
            after[id] = Look(edit: new, history: model.frames[i].history)
        }
        guard !before.isEmpty else { return }
        let text = label + subject(Array(before.keys))
        record(text, .look(before: before, after: after))
        show(text, canUndo: true)
        refresh()
        model.requestPreviews(ids)
        model.scheduleCatalogSave()
        model.scheduleStripRender(delay: 0.15)
    }

    enum AgentLook: Equatable {
        case set(edit: CatalogFrameEdit, label: String)
        case restore(edit: CatalogFrameEdit?, history: EditHistory?)
    }

    func setLooks(_ looks: [UUID: (edit: CatalogFrameEdit, label: String)?], label: String) {
        setLooks(
            looks.mapValues { $0.map { .set(edit: $0.edit, label: $0.label) } ?? .restore(edit: nil, history: nil) },
            label: label,
            recordAgentEdit: false
        )
    }

    /// An agent's look changes as one undo step here. `.restore` brings back the photo's exact edit and history from before.
    func setLooks(_ looks: [UUID: AgentLook], label: String, recordAgentEdit: Bool = true) {
        if let active = model.activeFrameID, looks[active] != nil { model.releaseActiveFrame() }
        var before: [UUID: Look] = [:]
        var after: [UUID: Look] = [:]
        var agentEdits: [UUID: AgentEditPair] = [:]
        for (id, look) in looks {
            guard let i = index(of: id) else { continue }
            let previous = model.frames[i]
            switch look {
            case let .set(edit, stepLabel):
                guard edit != previous.edit else { continue }
                before[id] = Look(edit: previous.edit, history: previous.history)
                if previous.history == nil, edit == model.defaultFrameEdit() {
                    // The default film chosen on purpose: no change that could be a step, so the choice is the first one.
                    model.frames[i].history = EditHistory(baseline: edit, label: stepLabel)
                } else {
                    model.ensureHistory(at: i)
                    model.frames[i].history?.record(edit, label: stepLabel)
                }
                model.frames[i].edit = edit
            case let .restore(edit, history):
                guard edit != previous.edit || history != previous.history else { continue }
                before[id] = Look(edit: previous.edit, history: previous.history)
                model.frames[i].edit = edit
                model.frames[i].history = history
            }
            if recordAgentEdit {
                model.frames[i].recordAgentChange(from: previous)
                agentEdits[id] = AgentEditPair(before: previous.agentEdit, after: model.frames[i].agentEdit)
            }
            after[id] = Look(edit: model.frames[i].edit, history: model.frames[i].history)
        }
        guard !before.isEmpty else { return }
        record(label + subject(Array(before.keys)), .look(before: before, after: after, agentEdits: agentEdits))
        refresh()
        model.requestPreviews(Array(before.keys))
        model.scheduleCatalogSave()
        model.scheduleStripRender(delay: 0.15)
    }

    func applyFilm(_ item: FilmStripItem) {
        switch item.kind {
        case let .stock(id, _):
            setLooks(item.title) { $0.applyingStock(id) }
        case let .recipe(recipe, _):
            if let missing = model.missingAddonDescriptions(for: recipe).first {
                model.errorMessage = "Recipe '\(recipe.name)' needs \(missing), which is not installed."
            } else {
                setLooks("Recipe: \(recipe.name)") { $0.applyingRecipe(recipe) }
            }
        }
    }

    func adjustExposure(by ev: Float) {
        setLooks(ev > 0 ? "Exposure +⅓ EV" : "Exposure −⅓ EV") { $0.adjustingExposure(by: ev) }
    }

    func copyLook() {
        if tab == .export { return }
        if tab == .darkroom { model.copySettings() } else if let id = targets.count == 1 ? targets.first : focusID {
            model.copySettings(from: id)
            show("Copied settings from \(frame(id)?.name ?? "photo")")
        }
    }

    func pasteLook(withoutExposure: Bool = false) {
        guard let copied = model.copiedEdit else { return }
        if tab == .darkroom, !withoutExposure { return model.pasteSettings() }
        let reopen = tab == .darkroom ? model.activeFrameID : nil
        setLooks(withoutExposure ? "Paste Settings Without Exposure" : "Paste Settings") {
            withoutExposure ? copied.pastedWithoutExposureAndWB(onto: $0) : copied.pasted(onto: $0)
        }
        if let reopen, model.activeFrameID == nil { model.selectFrame(reopen) }
    }

    func resetLook() {
        if tab == .darkroom { return model.resetSettings() }
        let defaults = model.defaultFrameEdit()
        setLooks("Reset Settings") { _ in defaults }
    }

    // MARK: - Rolls

    private func changeRolls(_ label: String, _ change: (inout [CatalogRoll]) -> Void) {
        if model.isLocked { return }
        let before = rolls
        change(&rolls)
        guard rolls != before else { return }
        record(label, .rolls(before: before, after: rolls))
        refresh()
        model.scheduleCatalogSave()
    }

    func newRoll(with ids: [UUID]) {
        if let name = askName(title: "New Roll", action: "Create", value: "") { addRoll(named: name, with: ids) }
    }

    func addRoll(named name: String, with ids: [UUID]) {
        let roll = CatalogRoll(name: name, frameIDs: ids)
        changeRolls("New Roll “\(name)”") { $0.append(roll) }
        if ids.isEmpty { source = .roll(roll.id) } else { show("New roll “\(name)”\(subject(ids))", canUndo: true) }
    }

    func renameRoll(_ roll: CatalogRoll) {
        guard let name = askName(title: "Rename Roll", action: "Rename", value: roll.name) else { return }
        changeRolls("Rename Roll") { rolls in
            if let i = rolls.firstIndex(where: { $0.id == roll.id }) { rolls[i].name = name }
        }
    }

    func deleteRoll(_ roll: CatalogRoll) {
        if model.isLocked { return }
        changeRolls("Delete Roll “\(roll.name)”") { $0.removeAll { $0.id == roll.id } }
        if source == .roll(roll.id) { source = .all }
        show("Deleted roll “\(roll.name)”. Its photos are still in the catalog.", canUndo: true)
    }

    func moveRolls(from offsets: IndexSet, to destination: Int) {
        changeRolls("Reorder Rolls") { $0.move(fromOffsets: offsets, toOffset: destination) }
    }

    func add(_ ids: [UUID], to rollID: UUID) {
        if model.isLocked { return }
        guard let roll = rolls.first(where: { $0.id == rollID }) else { return }
        let new = ids.filter { !roll.frameIDs.contains($0) }
        guard !new.isEmpty else { return show("Already in “\(roll.name)”.") }
        let label = "Added to “\(roll.name)”\(subject(new))"
        changeRolls(label) { rolls in
            if let i = rolls.firstIndex(where: { $0.id == rollID }) { rolls[i].frameIDs += new }
        }
        show(label, canUndo: true)
    }

    private func askName(title: String, action: String, value: String) -> String? {
        if model.isLocked { return nil }
        let alert = NSAlert()
        alert.messageText = title
        let field = NSTextField(string: value)
        field.placeholderString = "Name"
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    // MARK: - Removing

    /// ⌫: from the roll being shown, else from the catalog.
    func removeTargets() {
        if model.isLocked { return }
        let ids = targets
        guard !ids.isEmpty else { return }
        if tab == .lightTable, case let .roll(rollID) = source, let roll = rolls.first(where: { $0.id == rollID }) {
            let gone = Set(ids)
            let label = "Removed from “\(roll.name)”\(subject(ids))"
            changeRolls(label) { rolls in
                if let i = rolls.firstIndex(where: { $0.id == rollID }) { rolls[i].frameIDs.removeAll(where: gone.contains) }
            }
            show(label, canUndo: true)
        } else {
            removeFromCatalog(ids)
        }
    }

    var rejectsInView: [UUID] { ids.filter { frame($0)?.flag == .reject } }

    /// Forgets the photos after asking. The files are never touched.
    func removeFromCatalog(_ ids: [UUID]) {
        if model.isLocked { return }
        guard !ids.isEmpty else { return show("There are no rejected photos here.") }
        let alert = NSAlert()
        let what = ids.count == 1 ? "“\(frame(ids[0])?.name ?? "this photo")”" : "\(ids.count) photos"
        alert.messageText = "Remove \(what) from Latent?"
        alert.informativeText = "The file\(ids.count == 1 ? " stays" : "s stay") on disk. Latent forgets \(ids.count == 1 ? "its" : "their") edits, flags, stars and comments."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { forget(ids) }
    }

    func forget(_ ids: [UUID]) {
        if model.isLocked { return }
        commitComment()
        let rollsBefore = rolls
        let gone = Set(ids)
        model.commitPendingHistory()
        let removed = model.frames.enumerated().filter { gone.contains($1.id) }.map { ($0, $1) }
        let label = "Removed\(subject(ids))"
        delete(gone)
        record(label, .removal(frames: removed, rollsBefore: rollsBefore))
        show(label, canUndo: true)
        refresh()
        model.scheduleCatalogSave()
    }

    /// Thumbnails stay on disk until the next launch, so undo gets them back.
    private func delete(_ gone: Set<UUID>) {
        let wasActive = model.activeFrameID.map(gone.contains) ?? false
        if wasActive { model.releaseActiveFrame() }
        model.frames.removeAll { gone.contains($0.id) }
        for i in rolls.indices { rolls[i].frameIDs.removeAll(where: gone.contains) }
        if let worker = model.worker {
            Task { for id in gone { await worker.removeCachedProxies(frameID: id) } }
        }
        refresh()
        if wasActive, tab == .darkroom, let next = focusID { model.selectFrame(next) }
    }
}

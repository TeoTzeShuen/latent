import AppKit
import FilmSimCore
import Foundation
import Observation

/// What the Export tab shows and what is chosen there. The batch itself is `DarkroomViewModel.batch`.
@MainActor @Observable final class ExportTabModel {
    /// One line of the list: a selected photo before the start, a photo of the batch from then on.
    struct Row: Identifiable, Equatable {
        enum State: Equatable {
            /// Selected, nothing started.
            case ready
            /// Can't be exported, with the reason.
            case leftOut(String)
            /// The percentage of the running photo is `batch.progress`, which changes far more often than the rows.
            case waiting, running, done, skipped, failed(String), notExported
        }

        let id: UUID
        let name: String
        let film: String
        /// false = no film chosen, so it gets the default one.
        let hasFilm: Bool
        /// After the crop, before scaling: "5320 × 7968". nil if not known.
        let size: String?
        let state: State
    }

    @ObservationIgnored unowned var model: DarkroomViewModel!

    // MARK: - Choices, remembered across launches except `subfolder`

    let first: ExportSettingsModel
    let second: ExportSettingsModel
    var savesSecond: Bool { didSet { defaults.set(savesSecond, forKey: Key.savesSecond) } }
    var secondSubfolder: String { didSet { defaults.set(secondSubfolder, forKey: Key.secondSubfolder) } }
    /// For both versions.
    var includeLocation: Bool { didSet { defaults.set(includeLocation, forKey: Key.includeLocation) } }
    /// The roll's name when the Light Table shows one, until something else is typed.
    var subfolder = ""
    private(set) var folder: URL?
    /// The remembered folder can't be found, for example because its disk isn't connected.
    private(set) var isFolderMissing = false

    /// Between the click on Export and the start (or the question).
    private(set) var isChecking = false

    /// Not the save dialog's: a batch of small JPEGs mustn't change what the next single export does.
    enum Key {
        static let first = "exportTabFirst"
        static let second = "exportTabSecond"
        static let savesSecond = "exportTabSavesSecond"
        static let secondSubfolder = "exportTabSecondSubfolder"
        static let includeLocation = "exportTabIncludeLocation"
        static let folder = "exportTabFolder"
    }

    @ObservationIgnored private let defaults: UserDefaults
    /// Of `folder`, which it follows when it is moved.
    @ObservationIgnored private var folderRef: CatalogFileRef?
    /// Counts the searches for the folder. One on a dead network path can take so long that a later one is through first.
    @ObservationIgnored private var folderSearches = 0
    /// What `subfolder` was last set to by itself.
    @ObservationIgnored private var prefilledSubfolder = ""

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var small = ExportSettings(format: .jpeg)
        small.limitsSize = true
        first = ExportSettingsModel(.stored(in: defaults, key: Key.first))
        second = ExportSettingsModel(.stored(in: defaults, key: Key.second, else: small))
        savesSecond = defaults.object(forKey: Key.savesSecond) as? Bool ?? false
        secondSubfolder = defaults.object(forKey: Key.secondSubfolder) as? String ?? "JPEG \(small.longEdge)"
        includeLocation = defaults.object(forKey: Key.includeLocation) as? Bool ?? false
        folderRef = defaults.data(forKey: Key.folder).flatMap { try? JSONDecoder().decode(CatalogFileRef.self, from: $0) }
        folder = folderRef.map { URL(fileURLWithPath: $0.path, isDirectory: true) }
        first.onChange = { $0.store(in: defaults, key: Key.first) }
        second.onChange = { $0.store(in: defaults, key: Key.second) }
    }

    // MARK: - What is shown

    /// Doesn't read `batch.progress`, so that the list isn't made again for every per cent.
    var rows: [Row] {
        let films = Dictionary(model.stocks.map { ($0.id, $0.shortName) }, uniquingKeysWith: { first, _ in first })
        func row(_ frame: RollFrame, stockID: String, _ state: Row.State) -> Row {
            Row(
                id: frame.id, name: frame.name, film: films[stockID] ?? stockID, hasFilm: frame.edit != nil,
                size: frame.croppedSize.map { "\($0.width) × \($0.height)" }, state: state
            )
        }
        guard let batch = model.batch else {
            let defaultStockID = model.defaultFrameEdit().settings.stockID
            return model.library.selectedIDs.compactMap(model.library.frame).map { frame in
                row(
                    frame, stockID: frame.edit?.settings.stockID ?? defaultStockID,
                    model.reasonNotToExport(frame).map { .leftOut($0) } ?? .ready
                )
            }
        }
        var photos = zip(batch.photos, batch.states).map { photo, state in
            row(photo.frame, stockID: photo.edit.settings.stockID, Row.State(state))
        }
        if !batch.isRunning {
            // First, so that they are found in a long list.
            photos = photos.filter(\.hasFailed) + photos.filter { !$0.hasFailed }
        }
        return photos + batch.leftOut.map { row($0.frame, stockID: $0.edit.settings.stockID, .leftOut($0.reason)) }
    }

    /// Of `rows`, before the start.
    var exportableCount: Int { rows.count { $0.state == .ready } }
    /// Selected photos that can be exported but have no film chosen; empty from the start on.
    var idsWithoutFilm: [UUID] { rows.filter { $0.state == .ready && !$0.hasFilm }.map(\.id) }

    /// The film they get.
    var defaultFilmName: String {
        let id = model.defaultFrameEdit().settings.stockID
        return model.stocks.first { $0.id == id }?.shortName ?? id
    }

    /// "All Photos", "Picks", a roll or a folder.
    var listName: String {
        let library = model.library
        guard library.filter.isActive else { return library.sourceTitle }
        var picks = LibraryFilter()
        picks.flags = [.picks]
        return library.source == .all && library.filter == picks ? "Picks" : "\(library.sourceTitle) (filtered)"
    }

    /// Above the list: "12 of 48 · about 6 min left" while a batch runs, then how it ended. nil without a batch.
    var headline: String? {
        guard let batch = model.batch else { return nil }
        guard batch.isRunning else {
            return batch.summary + (batch.leftOut.isEmpty ? "" : " · \(batch.leftOut.count) left out")
        }
        // The time left comes from the clock, so it is worked out again whenever the progress moves.
        _ = batch.progress
        let note: String? = if batch.current == nil, model.isDeveloping {
            "continues after Develop"
        } else if batch.current == nil, model.exportJob != nil {
            "continues after the single export"
        } else {
            batch.timeLeft.map(Self.text(timeLeft:))
        }
        return "\(batch.position) of \(batch.photos.count)" + (note.map { " · \($0)" } ?? "")
    }

    static func text(timeLeft seconds: TimeInterval) -> String {
        guard seconds >= 60 else { return "less than a minute left" }
        let minutes = Int((seconds / 60).rounded(.up))
        let parts = [(minutes / 60, "h"), (minutes % 60, "min")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        return "about \(parts.joined(separator: " ")) left"
    }

    /// Settings can be changed and photos be left out: no batch, neither running nor with results, and no check.
    var isEditable: Bool { model.batch == nil && !isChecking }
    var canStart: Bool { isEditable && folder != nil && exportableCount > 0 }

    // MARK: - Opening the tab

    /// `LibraryModel.setTab` calls this.
    func opened() {
        if let batch = model.batch, !batch.isRunning { batch.isEndSeen = true }
        lookForFolderIfOpen()
    }

    /// The library also calls it when another roll is shown while the tab is open.
    func prefillSubfolder(again: Bool = false) {
        guard isEditable else { return }
        var name = ""
        if case let .roll(id) = model.library.source { name = model.library.rolls.first { $0.id == id }?.name ?? "" }
        guard again || name != prefilledSubfolder else { return }
        prefilledSubfolder = name
        subfolder = name
    }

    // MARK: - The folder

    func chooseFolder() {
        guard isEditable else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a Folder for the Exported Photos"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        if !isFolderMissing { panel.directoryURL = folder }
        if panel.runModal() == .OK, let url = panel.url { setFolder(url) }
    }

    func setFolder(_ url: URL) {
        // What is still being looked for is the folder before.
        folderSearches += 1
        remember(CatalogFileRef(url: url))
        isFolderMissing = false
    }

    private func remember(_ ref: CatalogFileRef) {
        folderRef = ref
        folder = URL(fileURLWithPath: ref.path, isDirectory: true)
        defaults.set(try? JSONEncoder().encode(ref), forKey: Key.folder)
    }

    /// Also when the app comes to the front, and when a disk was connected or removed.
    func lookForFolderIfOpen() {
        if model.library.tab == .export { Task { await lookForFolder() } }
    }

    /// Follows the folder if it was moved. If it is gone, only says so: its disk may come back.
    @discardableResult func lookForFolder() async -> URL? {
        guard let ref = folderRef else { return nil }
        folderSearches += 1
        let search = folderSearches
        let found = await Task.detached(priority: .userInitiated) {
            ref.resolve().flatMap { found in
                (try? found.url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true ? found : nil
            }
        }.value
        if search == folderSearches {
            isFolderMissing = found == nil
            if let moved = found?.refreshed { remember(moved) }
        }
        return found?.url
    }

    // MARK: - For the user

    /// Takes them out of the selection.
    func leaveOutPhotosWithoutFilm() {
        let rows = rows
        guard isEditable, rows.contains(where: { $0.state == .ready && $0.hasFilm }) else { return }
        let rest = rows.filter(\.hasFilm).map(\.id)
        let library = model.library
        library.select(Set(rest), focus: library.focusID.flatMap { rest.contains($0) ? $0 : nil } ?? rest.first)
    }

    /// Selects the whole open list.
    func useAll() {
        if isEditable { model.library.selectAll() }
    }

    /// Checks, asks if needed (one dialog at most) and starts.
    func start() {
        Task { await start(ask: Self.ask) }
    }

    func start(ask: @MainActor (ExportQuestion) async -> ExportQuestion.Answer) async {
        guard canStart, let folder else { return }
        isChecking = true
        defer { isChecking = false }
        // Both, because a number may still be being typed in either.
        var versions = [
            BatchSettings.Version(settings: first.finished()),
            BatchSettings.Version(settings: second.finished(), subfolder: secondSubfolder)
        ]
        if !savesSecond { versions.removeLast() }
        for i in versions.indices { versions[i].settings.includeLocation = includeLocation }
        var settings = BatchSettings(folder: folder, subfolder: subfolder, versions: versions)
        let ids = model.library.selectedIDs

        if let found = await lookForFolder() { settings.folder = found }
        let check = await model.checkBatch(ids, settings)
        // It may have gone just now.
        if check.problem != nil { await lookForFolder() }

        var existing = ExportPlan.ExistingFiles.keepBoth
        if let question = ExportQuestion(check) {
            switch await ask(question) {
            case .keepBoth, .exportAnyway: existing = .keepBoth
            case .replace: existing = .replace
            case .skip: existing = .skip
            case .ok, .cancel: return
            }
        }
        model.startBatch(check, existing: existing)
    }

    private static func ask(_ question: ExportQuestion) async -> ExportQuestion.Answer {
        let alert = NSAlert()
        alert.messageText = question.title
        alert.informativeText = question.text
        // The first is the default, and macOS gives Escape to the one called Cancel.
        for answer in question.answers { alert.addButton(withTitle: answer.rawValue) }
        let response = if let window = NSApp.mainWindow ?? NSApp.windows.first(where: \.isVisible) {
            await alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        // Anything else means the window was closed under it.
        return question.answers.indices.contains(index) ? question.answers[index] : .cancel
    }

    /// Leaves the results, back to the selection.
    func newBatch() {
        model.batch = nil
        prefillSubfolder(again: true)
    }

    /// The exported files that Finder can show in one window: those next to the first one.
    var filesForFinder: [URL] {
        let files = (model.batch?.states ?? []).flatMap { state in if case let .done(urls) = state { urls } else { [URL]() } }
        let folder = files.first?.deletingLastPathComponent()
        return files.filter { $0.deletingLastPathComponent() == folder }
    }

    var canShowInFinder: Bool { !filesForFinder.isEmpty }
    func showInFinder() {
        if canShowInFinder { NSWorkspace.shared.activateFileViewerSelecting(filesForFinder) }
    }
}

private extension ExportTabModel.Row {
    var hasFailed: Bool { if case .failed = state { true } else { false } }
}

private extension ExportTabModel.Row.State {
    init(_ state: BatchExport.PhotoState) {
        self = switch state {
        case .waiting: .waiting
        case .running: .running
        case .done: .done
        case .skipped: .skipped
        case let .failed(reason): .failed(reason)
        case .notExported: .notExported
        }
    }
}

/// What the user is told or asked before a batch starts.
struct ExportQuestion: Equatable {
    /// The titles of the buttons.
    enum Answer: String {
        case keepBoth = "Keep Both", replace = "Replace", skip = "Skip", exportAnyway = "Export Anyway", ok = "OK", cancel = "Cancel"
    }

    let title: String
    let text: String
    /// The first is the default.
    let answers: [Answer]

    /// nil = nothing to ask.
    @MainActor init?(_ check: BatchCheck) {
        self.init(
            problem: check.problem, clashes: check.clashes, needed: check.neededBytes(.keepBoth), neededWithSkip: check.neededBytes(.skip),
            free: check.freeBytes
        )
    }

    init?(problem: String?, clashes: Int, needed: Int64, neededWithSkip: Int64, free: Int64?) {
        if let problem {
            (title, text, answers) = ("The export can’t start", problem, [.ok])
            return
        }
        let isTight = free.map { needed > $0 } ?? false
        let numbers = "\(Self.text(needed)) may be needed, and \(Self.text(free ?? 0)) is free"
        if clashes > 0 {
            title = clashes == 1 ? "1 file is already there" : "\(clashes) files are already there"
            let choices = "Keep Both adds a number to the names of the new files. Replace puts the new files in place of the old ones, "
                + "but never replaces photos that are in Latent. Skip exports only what isn’t there yet."
            let skipFits = neededWithSkip <= free ?? 0 ? ", which should be enough for Skip" : ""
            text = choices + (isTight ? "\n\nThere may not be enough free space: up to \(numbers)\(skipFits)." : "")
            answers = [.keepBoth, .replace, .skip, .cancel]
        } else if isTight {
            (title, text, answers) = ("There may not be enough free space", "Up to \(numbers).", [.exportAnyway, .cancel])
        } else {
            return nil
        }
    }

    private static func text(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }
}

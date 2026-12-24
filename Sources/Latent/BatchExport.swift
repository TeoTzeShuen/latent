import AppKit
import FilmSimCore
import Foundation
import Observation

/// What the user chose for a batch. A subfolder is text as typed; empty = none.
struct BatchSettings: Equatable, Sendable {
    struct Version: Equatable, Sendable {
        var settings: ExportSettings
        /// Inside the batch's own subfolder.
        var subfolder = ""
    }

    var folder: URL
    var subfolder = ""
    /// One or two, both from the same develop.
    var versions: [Version]

    /// With the complete folder of each version.
    var planVersions: [ExportPlan.Version] {
        versions.map { .init(settings: $0.settings, folder: Self.adding($0.subfolder, to: Self.adding(subfolder, to: folder))) }
    }

    /// The folders the batch may make, outer ones first. Never the chosen folder: if that is gone, its disk may be too.
    var subfolders: [URL] {
        ([Self.adding(subfolder, to: folder)] + planVersions.map(\.folder)).filter { $0 != folder }
    }

    private static func adding(_ text: String, to folder: URL) -> URL {
        let name = ExportFiles.folderName(text)
        return name.isEmpty ? folder : folder.appendingPathComponent(name, isDirectory: true)
    }
}

/// A photo as it was when the batch was checked. Later edits, or removing it from the catalog, don't change it.
struct BatchPhoto: Identifiable, Sendable {
    let frame: RollFrame
    let edit: CatalogFrameEdit
    let options: RenderOptions

    var id: UUID { frame.id }
    var name: String { frame.name }
}

/// What `checkBatch` found out, with everything the batch needs already locked.
struct BatchCheck: Sendable {
    /// With the photo as it was at the check, like `BatchPhoto`.
    struct LeftOut: Identifiable, Sendable {
        let frame: RollFrame
        let edit: CatalogFrameEdit
        let reason: String

        var id: UUID { frame.id }
        var name: String { frame.name }
    }

    let settings: BatchSettings
    let photos: [BatchPhoto]
    let leftOut: [LeftOut]
    /// Why the batch can't start.
    let problem: String?
    /// For every answer to the question about existing files; empty if there is a `problem`.
    let plans: [ExportPlan.ExistingFiles: ExportPlan]
    /// nil if it can't be told.
    let freeBytes: Int64?
    fileprivate let addons: AddonLibrary

    /// Files that exist already.
    var clashes: Int { plans[.keepBoth]?.clashes ?? 0 }
    func neededBytes(_ existing: ExportPlan.ExistingFiles = .keepBoth) -> Int64 { plans[existing]?.estimatedBytes ?? 0 }
}

/// One batch, while it runs and afterwards with its results. `DarkroomViewModel.advance` decides when its next photo runs.
@MainActor @Observable final class BatchExport {
    enum PhotoState: Equatable {
        case waiting, running, done([URL])
        /// All its files were there.
        case skipped
        case failed(String)
        /// Cancelled or stopped before it was through.
        case notExported
    }

    enum End: Equatable {
        case finished, cancelled
        /// Every further photo would have failed too.
        case stopped(String)
    }

    struct Counts: Equatable {
        var waiting = 0, running = 0, done = 0, skipped = 0, failed = 0, notExported = 0
        var left: Int { waiting + running }
    }

    enum Step { case decode, write, place }

    fileprivate enum Outcome {
        case done([URL], developed: Bool), failed(String), notExported, stopped(String)
    }

    let settings: BatchSettings
    let photos: [BatchPhoto]
    /// Selected, but not part of the batch.
    let leftOut: [BatchCheck.LeftOut]
    /// The user knows how it ended, so the other tabs needn't say it any more.
    var isEndSeen = false
    /// One for each of `photos`.
    private(set) var states: [PhotoState]
    /// Index of the photo that is running. nil while the batch waits for a develop or a single export, and at the end.
    private(set) var current: Int?
    /// Of the running photo's develop.
    private(set) var progress: Float = 0
    /// nil while the batch runs.
    private(set) var end: End?

    var isRunning: Bool { end == nil }

    fileprivate let entries: [ExportPlan.Entry]
    fileprivate let addons: AddonLibrary
    @ObservationIgnored fileprivate let worker: RenderWorker
    @ObservationIgnored private weak var model: DarkroomViewModel?
    /// A new one for each run, so nothing late from an earlier run can touch this one.
    @ObservationIgnored fileprivate var cancelFlag = AtomicCancelFlag()
    @ObservationIgnored private var stopReason: String?
    @ObservationIgnored fileprivate var hasMadeFolders = false
    @ObservationIgnored private var pipeline: FilmPipeline?
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var startedAt = Date()
    @ObservationIgnored private var developed: (count: Int, seconds: TimeInterval) = (0, 0)
    /// Only for tests: called when the running photo gets to a step, which waits for it.
    @ObservationIgnored var atStep: (@MainActor (Step) async -> Void)?

    fileprivate init(_ check: BatchCheck, plan: ExportPlan, worker: RenderWorker, model: DarkroomViewModel) {
        settings = check.settings
        photos = check.photos
        leftOut = check.leftOut
        addons = check.addons
        entries = plan.entries
        states = plan.entries.map { $0.files.isEmpty ? .skipped : .waiting }
        self.worker = worker
        self.model = model
        startRun()
    }

    // MARK: - What is shown

    var currentPhoto: BatchPhoto? { current.map { photos[$0] } }

    var counts: Counts {
        states.reduce(into: Counts()) { counts, state in
            switch state {
            case .waiting: counts.waiting += 1
            case .running: counts.running += 1
            case .done: counts.done += 1
            case .skipped: counts.skipped += 1
            case .failed: counts.failed += 1
            case .notExported: counts.notExported += 1
            }
        }
    }

    /// The 12 of "Exporting 12 of 48".
    var position: Int { min(photos.count - counts.left + 1, photos.count) }

    /// How it ended, in one line.
    var summary: String {
        let counts = counts
        let details = [(counts.skipped, "skipped"), (counts.failed, "failed")].filter { $0.0 > 0 }.map { ", \($0.0) \($0.1)" }.joined()
        let exported = counts.done == photos.count
            ? "Exported \(counts.done) photo\(counts.done == 1 ? "" : "s")"
            : "Exported \(counts.done) of \(photos.count) photo\(photos.count == 1 ? "" : "s")\(details)"
        return switch end {
        case .cancelled: "Export cancelled. \(exported)"
        case let .stopped(reason): "Export stopped. \(reason) \(exported)"
        case .finished, nil: exported
        }
    }

    /// Seconds, from the third photo on. Without the pauses for a develop.
    var timeLeft: TimeInterval? {
        guard isRunning, developed.count >= 2 else { return nil }
        let mean = developed.seconds / Double(developed.count)
        let ofCurrent = current == nil ? 0 : max(0, mean - Date().timeIntervalSince(startedAt))
        return mean * Double(counts.waiting) + ofCurrent
    }

    // MARK: - For the user

    /// Stops the running photo and keeps finished files.
    func cancel() {
        guard isRunning else { return }
        cancelFlag.cancel()
        giveUpWaiting()
        // Ends at once if none of its photos is running.
        model?.advance()
    }

    /// Runs the failed photos again with everything as it was locked, after a stop also the ones it didn't get to.
    func retryFailed() {
        guard let end, let model, model.batch === self, !model.isLocked else { return }
        var again = states
        for (i, state) in states.enumerated() {
            switch (state, end) {
            case (.failed, _), (.notExported, .stopped): again[i] = .waiting
            default: break
            }
        }
        guard again != states else { return }
        states = again
        startRun()
        model.endings.batchFailure = nil
        model.advance()
    }

    // MARK: - For `advance`

    private func startRun() {
        cancelFlag = AtomicCancelFlag()
        stopReason = nil
        hasMadeFolders = false
        end = nil
        isEndSeen = false
        // No idle sleep and no App Nap.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Exporting photos")
    }

    private func giveUpWaiting() {
        for i in states.indices where states[i] == .waiting { states[i] = .notExported }
    }

    /// Makes the next waiting photo the running one.
    fileprivate func beginNext() -> Int? {
        guard isRunning, current == nil, let next = states.firstIndex(of: .waiting) else { return nil }
        states[next] = .running
        current = next
        progress = 0
        startedAt = Date()
        return next
    }

    fileprivate func finish(_ index: Int, _ outcome: Outcome) {
        current = nil
        progress = 0
        switch outcome {
        case let .done(urls, wasDeveloped):
            states[index] = .done(urls)
            if wasDeveloped { developed = (developed.count + 1, developed.seconds + Date().timeIntervalSince(startedAt)) }
        case let .failed(reason):
            states[index] = .failed(reason)
        case .notExported:
            states[index] = .notExported
        case let .stopped(reason):
            states[index] = .failed(reason)
            stopReason = reason
            giveUpWaiting()
        }
    }

    /// Ends the batch if none of its photos is running or waiting. Returns whether it did.
    fileprivate func endIfThrough() -> Bool {
        guard isRunning, counts.left == 0 else { return false }
        if let stopReason {
            end = .stopped(stopReason)
        } else {
            // Cancelling when the last photo's files were in place already changes nothing.
            end = cancelFlag.isCancelled && counts.notExported > 0 ? .cancelled : .finished
        }
        pipeline = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        return true
    }

    // MARK: - For the running photo

    /// A pipeline of its own, because the app's follows every change to the add-ons.
    fileprivate func ownPipeline() async throws -> FilmPipeline {
        if let pipeline { return pipeline }
        let (context, addons) = (worker.context, addons)
        let made = try await Task.detached(priority: .userInitiated) { try FilmPipeline(context: context, addons: addons) }.value
        pipeline = made
        return made
    }

    /// Reports arrive late: only those of the running photo count.
    fileprivate func report(_ progress: Float, of index: Int, in run: AtomicCancelFlag) {
        if run === cancelFlag, current == index { self.progress = progress }
    }
}

// MARK: - Whose turn it is

// One photo is decoded and developed at full resolution at a time, whoever wants it: Develop, a single export or the batch.
// `isDeveloping` and `exportJob` are set from the click on, so only one of those two can be asked for. While a photo of the batch is
// running it waits in `waitingTurn`; at any other time there is nothing to wait for.
extension DarkroomViewModel {
    var isExporting: Bool { exportJob != nil || batch?.isRunning == true }

    /// The photo that Develop or a single export is waiting for.
    var waitsForPhoto: String? {
        waitingTurn == nil ? nil : batch?.currentPhoto.map { ($0.name as NSString).deletingPathExtension }
    }

    /// Runs `start` now, or when the batch's photo is through. The caller has set `isDeveloping` or `exportJob`.
    func takeTurn(_ start: @escaping @MainActor () -> Void) {
        waitingTurn = start
        advance()
    }

    /// Decides what runs next. Has to be called whenever a develop, a single export or a photo of the batch has ended, and whenever
    /// something new may start. It never waits, so nothing can change while it decides.
    func advance() {
        guard batch?.current == nil else { return }
        let batchEnded = batch?.endIfThrough() == true
        if batchEnded { noteBatchEnding() }
        settleQuit()
        if batchEnded, quitAfterExport == nil, !NSApplication.shared.isActive {
            NSApplication.shared.requestUserAttention(.informationalRequest)
        }
        if let start = waitingTurn {
            waitingTurn = nil
            return start()
        }
        guard !isDeveloping, exportJob == nil, let batch, let index = batch.beginNext() else { return }
        Task {
            batch.finish(index, await export(index, of: batch, cancelFlag: batch.cancelFlag))
            advance()
        }
    }

    private func noteBatchEnding() {
        guard let batch else { return }
        if library.tab == .export { batch.isEndSeen = true }
        switch batch.end {
        case .cancelled: endings.wasCancelled = true
        case .stopped: endings.batchFailure = batch.summary
        case .finished where batch.counts.failed > 0: endings.batchFailure = batch.summary
        case .finished, nil: break
        }
    }
}

// MARK: - Before the start

/// A file on disk, whatever path leads to it.
private struct FileIdentity: Hashable {
    let device: dev_t
    let number: ino_t

    /// nil if there is no ordinary file.
    init?(_ path: String) {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        (device, number) = (info.st_dev, info.st_ino)
    }

    /// `findingMoved` also looks for the files that aren't at their path any more, which takes longer.
    static func all(of files: [CatalogFileRef], findingMoved: Bool) -> Set<FileIdentity> {
        Set(files.compactMap { FileIdentity($0.path) ?? (findingMoved ? $0.resolve().flatMap { FileIdentity($0.url.path) } : nil) })
    }
}

extension DarkroomViewModel {
    /// Why a photo can't be in a batch, without looking at the disk. nil = it can.
    func reasonNotToExport(_ frame: RollFrame) -> String? {
        frame.isOffline ? Self.notFound : missingAddonReason(frame)
    }

    private nonisolated static let notFound = "The file can’t be found."

    private func missingAddonReason(_ frame: RollFrame) -> String? {
        let missing = missingAddonDescriptions(for: (frame.edit ?? defaultFrameEdit()).settings)
        return missing.isEmpty ? nil : "Its \(missing.joined(separator: " and ")) \(missing.count == 1 ? "isn’t" : "aren’t") installed."
    }

    /// All files of the catalog, which no export may replace.
    private var catalogFiles: [CatalogFileRef] { frames.flatMap { ($0.fileRef.map { [$0] } ?? []) + ($0.bracketRefs ?? []) } }

    /// Locks the photos `ids` with their settings as they are now, and finds out what a batch of them would do.
    func checkBatch(_ ids: [UUID], _ settings: BatchSettings) async -> BatchCheck {
        // All of this before the first `await`, so that it belongs together.
        endCropSession(apply: true)
        commitPendingHistory()
        var seen = Set<UUID>()
        let wanted = ids.filter { seen.insert($0).inserted }.compactMap(library.frame).map { frame in
            let edit = frame.edit ?? defaultFrameEdit()
            return (frame: frame, edit: edit, options: batchRenderOptions(for: edit)?.forDevelop, reason: missingAddonReason(frame))
        }
        let addons = AddonLibrary.shared.copy()
        let catalog = catalogFiles
        let isReady = worker != nil

        return await Task.detached(priority: .userInitiated) {
            var photos: [BatchPhoto] = []
            var leftOut: [BatchCheck.LeftOut] = []
            for (frame, edit, options, reason) in wanted {
                var frame = frame
                _ = frame.resolveFileRefs()
                if let options, reason == nil, !frame.isOffline {
                    photos.append(BatchPhoto(frame: frame, edit: edit, options: options))
                } else {
                    let reason = frame.isOffline ? Self.notFound : reason ?? "Its film isn’t installed."
                    leftOut.append(.init(frame: frame, edit: edit, reason: reason))
                }
            }
            var problem = isReady ? Self.problem(with: settings) : "Latent is still starting. Try again in a moment."
            if problem == nil, photos.isEmpty { problem = "None of these photos can be exported." }
            var plans: [ExportPlan.ExistingFiles: ExportPlan] = [:]
            if problem == nil {
                do {
                    plans = try Self.plans(for: photos, settings, catalog: catalog)
                } catch {
                    problem = error.localizedDescription
                }
            }
            return BatchCheck(
                settings: settings, photos: photos, leftOut: leftOut, problem: problem, plans: plans,
                freeBytes: ExportFiles.freeSpace(at: settings.folder), addons: addons
            )
        }.value
    }

    private nonisolated static func problem(with settings: BatchSettings) -> String? {
        if ExportPlan.versionsCollide(settings.planVersions) {
            return "Both versions would have the same names. Choose another format or subfolder for one of them."
        }
        for version in settings.planVersions {
            // A subfolder that isn't there yet has to be made in the one above it.
            var folder = version.folder
            while !isThere(folder), folder.path != settings.folder.path { folder.deleteLastPathComponent() }
            if let obstacle = ExportFiles.obstacle(in: folder, needing: 0) { return obstacle.message }
        }
        return nil
    }

    /// A link to nothing is there too: no folder can be made in its place.
    private nonisolated static func isThere(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private nonisolated static func plans(
        for photos: [BatchPhoto], _ settings: BatchSettings, catalog: [CatalogFileRef]
    ) throws -> [ExportPlan.ExistingFiles: ExportPlan] {
        let versions = settings.planVersions
        let existing = try versions.map { try ExportFiles.names(in: $0.folder) }
        let planned = photos.map { photo in
            let size = photo.frame.croppedSize ?? (width: 0, height: 0)
            return ExportPlan.Photo(
                id: photo.id, baseName: exportName(of: photo.frame, film: photo.options.stockID), width: size.width, height: size.height
            )
        }
        func plan(_ choice: ExportPlan.ExistingFiles, _ mayReplace: (URL) -> FileStamp? = { _ in nil }) -> ExportPlan {
            ExportPlan(photos: planned, versions: versions, existing: existing, choice: choice, mayReplace: mayReplace)
        }
        let keepBoth = plan(.keepBoth)
        // Without existing files the choice makes no difference.
        guard keepBoth.clashes > 0 else { return [.keepBoth: keepBoth, .replace: keepBoth, .skip: keepBoth] }
        let photoFiles = FileIdentity.all(of: catalog, findingMoved: true)
        let replace = plan(.replace) { url in
            FileIdentity(url.path).flatMap { photoFiles.contains($0) ? nil : FileStamp([url]) }
        }
        return [.keepBoth: keepBoth, .replace: replace, .skip: plan(.skip)]
    }

    /// Starts what `check` has locked, unless a batch is running already. Returns whether it did.
    @discardableResult func startBatch(_ check: BatchCheck, existing: ExportPlan.ExistingFiles) -> Bool {
        guard check.problem == nil, batch?.isRunning != true, !isLocked, let worker, let plan = check.plans[existing] else { return false }
        batch = BatchExport(check, plan: plan, worker: worker, model: self)
        endings.batchFailure = nil
        advance()
        return true
    }
}

// MARK: - One photo

extension DarkroomViewModel {
    private func export(_ index: Int, of batch: BatchExport, cancelFlag: AtomicCancelFlag) async -> BatchExport.Outcome {
        do {
            return try await developAndWrite(index, of: batch, cancelFlag: cancelFlag)
        } catch {
            if cancelFlag.isCancelled { return .notExported }
            if let obstacle = error as? ExportFiles.Obstacle { return .stopped(obstacle.message) }
            return .failed(error.localizedDescription)
        }
    }

    /// Throws `ExportFiles.Obstacle` if no other photo could be saved either.
    private func developAndWrite(_ index: Int, of batch: BatchExport, cancelFlag: AtomicCancelFlag) async throws -> BatchExport.Outcome {
        let photo = batch.photos[index]
        let settings = batch.settings
        let makeFolders = !batch.hasMadeFolders
        batch.hasMadeFolders = true
        let (source, details) = try await Task.detached(priority: .userInitiated) {
            try Self.prepareFolders(settings, make: makeFolders)
            // It may have been moved since the check; the bookmark follows.
            var frame = photo.frame
            _ = frame.resolveFileRefs()
            if frame.isOffline { throw ExportFailure.notFound(photo.name) }
            let source = FrameSource(
                url: frame.sourceURL, bracketURLs: frame.bracketURLs,
                decodeMode: photo.edit.decodeMode, highlightMode: photo.edit.highlightMode, stamp: frame.fileStamp
            )
            return (source, source.captureDetails)
        }.value
        let pipeline = try await batch.ownPipeline()
        await batch.atStep?(.decode)
        if cancelFlag.isCancelled { throw FilmPipelineError.cancelled }
        let (picture, wasDeveloped) = try await picture(index, of: batch, source: source, pipeline: pipeline, cancelFlag: cancelFlag)
        await batch.atStep?(.write)
        let urls = try await write(picture, batch.entries[index], of: batch, details: details, cancelFlag: cancelFlag)
        return .done(urls, developed: wasDeveloped)
    }

    /// Makes the subfolders, but never the chosen folder. Throws `ExportFiles.Obstacle` if nothing can be saved, before a long develop.
    private nonisolated static func prepareFolders(_ settings: BatchSettings, make: Bool) throws {
        if let gone = ExportFiles.obstacle(in: settings.folder, needing: 0), case .gone = gone { throw gone }
        for folder in settings.subfolders where make && !isThere(folder) {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            } catch {
                throw ExportFiles.obstacle(in: folder.deletingLastPathComponent(), needing: 0, after: error) ?? error
            }
        }
        for version in settings.planVersions {
            if let obstacle = ExportFiles.obstacle(in: version.folder, needing: 0) { throw obstacle }
        }
    }

    /// The photo developed and cropped, and whether that took a develop. A function of its own so that everything but the picture is
    /// freed before it is written.
    private func picture(
        _ index: Int, of batch: BatchExport, source: FrameSource, pipeline: FilmPipeline, cancelFlag: AtomicCancelFlag
    ) async throws -> (LinearImage, wasDeveloped: Bool) {
        let photo = batch.photos[index]
        let ready = await batch.worker.developedImage(
            frameID: photo.id, source: source, options: photo.options, addonsRevision: pipeline.addons.revision
        )
        let developed: LinearImage
        if let ready {
            developed = ready
        } else {
            developed = try await develop(index, of: batch, source: source, pipeline: pipeline, cancelFlag: cancelFlag)
        }
        let picture = try await Task.detached(priority: .userInitiated) {
            if cancelFlag.isCancelled { throw FilmPipelineError.cancelled }
            return try autoreleasepool { try pipeline.cropped(developed, crop: photo.edit.crop) }
        }.value
        return (picture, ready == nil)
    }

    private func develop(
        _ index: Int, of batch: BatchExport, source: FrameSource, pipeline: FilmPipeline, cancelFlag: AtomicCancelFlag
    ) async throws -> LinearImage {
        let photo = batch.photos[index]
        // Two photos at full resolution don't fit. Develop decodes the open one again when it needs to.
        await batch.worker.releaseFullResolution(keepingDeveloped: true)
        let session: FilmRenderSession
        do {
            session = try await exportSession(full: nil, source: source, cancelFlag: cancelFlag, pipeline: pipeline)
        } catch let error as RawLoaderError {
            let files = source.bracketURLs ?? source.url.map { [$0] } ?? []
            let isGone = await Task.detached(priority: .userInitiated) { FileStamp(files) == nil }.value
            throw isGone ? ExportFailure.notFound(photo.name) : unreadableMessage(photo.frame, error).map(ExportFailure.init) ?? error
        }
        return try await Self.developed(session, options: photo.options, cancelFlag: cancelFlag) { progress in
            Task { @MainActor in batch.report(progress, of: index, in: cancelFlag) }
        }
    }

    /// Writes all versions in temporary folders, then puts them into place together.
    private func write(
        _ picture: LinearImage, _ entry: ExportPlan.Entry, of batch: BatchExport, details: CaptureDetails?, cancelFlag: AtomicCancelFlag
    ) async throws -> [URL] {
        let versions = batch.settings.versions
        return try await Task.detached(priority: .userInitiated) {
            do {
                var folders: [URL] = [], finished: [URL] = []
                defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
                for (file, url) in zip(entry.files, entry.urls) {
                    if cancelFlag.isCancelled { throw FilmPipelineError.cancelled }
                    // One for each: a subfolder can be a link to another disk.
                    folders.append(try Self.temporaryFolder(for: url))
                    finished.append(folders.last!.appendingPathComponent(url.lastPathComponent))
                    try autoreleasepool {
                        try ImageExporter.export(picture, to: finished.last!, settings: versions[file.version].settings, details: details)
                    }
                }
                await batch.atStep?(.place)
                var entry = entry
                if entry.files.contains(where: { $0.replaces != nil }) {
                    // A file that was to be replaced may have been added to the catalog since the check. That has just stored its path.
                    let photoFiles = FileIdentity.all(of: await self.catalogFiles, findingMoved: false)
                    for (i, url) in entry.urls.enumerated() where FileIdentity(url.path).map(photoFiles.contains) == true {
                        entry.files[i].replaces = nil
                    }
                }
                // The last moment to cancel: from here all files appear.
                if cancelFlag.isCancelled { throw FilmPipelineError.cancelled }
                return try ExportFiles.place(finished, for: entry)
            } catch {
                if cancelFlag.isCancelled { throw error }
                let bytes = entry.files.reduce(0) {
                    $0 + ExportPlan.estimatedBytes(width: picture.width, height: picture.height, settings: versions[$1.version].settings)
                }
                for file in entry.files {
                    if let obstacle = ExportFiles.obstacle(in: file.folder, needing: bytes, after: error) { throw obstacle }
                }
                throw error
            }
        }.value
    }
}

private struct ExportFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    static func notFound(_ name: String) -> ExportFailure { .init(message: "File not found: \(name)") }
}

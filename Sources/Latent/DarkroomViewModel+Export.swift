import AppKit
import FilmSimCore
import Foundation

/// A running export. One at a time, and no develop next to it: each needs up to 3 GB for a 42 MP photo.
struct ExportJob {
    let fileName: String
    let cancelFlag = AtomicCancelFlag()
    var progress: Float = 0
}

/// What the user chose when quitting during an export.
enum QuitChoice { case finishExport, cancelExport, stay }

/// What to do when everything that is being exported has ended. `always` also waits for a develop to stop.
enum QuitAfterExport { case ifExported, always }

/// What quitting in the middle of an export comes to. `stay` with the reasons, if something failed.
enum QuitStep: Equatable { case quit, replyToQuit, stay(QuitProblem?) }

struct QuitProblem: Equatable {
    let title: String
    let text: String
}

/// What the user is asked about when quitting: a single export, a batch, or both.
struct QuitQuestion: Equatable {
    /// Of the single export.
    var fileName: String?
    /// Photos of the batch that aren't through; 0 without a batch.
    var photosLeft = 0
    var photos = 0

    var title: String {
        guard photosLeft > 0 else { return "“\(fileName ?? "")” is still being exported" }
        let left = "\(photosLeft) of \(photos) photo\(photos == 1 ? "" : "s")"
        if let fileName { return "\(left) and “\(fileName)” are not exported yet" }
        return "\(left) \(photosLeft == 1 ? "is" : "are") not exported yet"
    }

    var text: String {
        photosLeft > 0 ? "If you cancel the export, files that are finished stay." : "If you cancel the export, no file is saved."
    }
}

/// How the exports went that have ended since the user was asked about quitting.
struct ExportEndings {
    var exportFailures: [String] = []
    var batchFailure: String?
    var wasCancelled = false

    var problem: QuitProblem? {
        let reasons = exportFailures + (batchFailure.map { [$0] } ?? [])
        guard !reasons.isEmpty else { return nil }
        let what = batchFailure == nil ? "The export failed" : "Not everything was exported"
        return QuitProblem(title: "\(what), so Latent is still open", text: reasons.joined(separator: "\n"))
    }
}

// An export has its own copy of the settings, crop and file reference it was started with, and renders off the render worker.
// So opening, editing or removing photos meanwhile neither stops nor changes it, and doesn't have to wait for it.
extension DarkroomViewModel {
    /// Develop and Export need a photo that is loaded and shown, and run one at a time. A batch lets them go first.
    var canDevelop: Bool { isOpenPhotoReady && !isDeveloping && exportJob == nil && !isLocked }

    var isOpenPhotoReady: Bool {
        activeFrameID != nil && !isLoadingFrame && displayedAfterTexture != nil && activeFrame?.isOffline != true
    }

    func startExport(to url: URL, settings: ExportSettings) {
        guard canDevelop, let worker else { return }
        // The export takes the file as it is now; what is shown then follows.
        reloadOpenPhotoIfOutdated()
        guard let frame = activeFrame else { return }
        let source = FrameSource(
            url: frame.sourceURL, bracketURLs: frame.bracketURLs, decodeMode: decodeMode, highlightMode: highlightMode,
            stamp: frame.fileStamp
        )
        let options = currentDevelopOptions
        let crop = self.crop
        let job = ExportJob(fileName: url.lastPathComponent)
        exportJob = job
        exportNotice = nil
        errorMessage = nil

        takeTurn {
            Task {
                var exported = false
                var failure: String?
                do {
                    try await self.runExport(
                        job, frameID: frame.id, source: source, options: options, crop: crop, worker: worker, to: url, settings: settings
                    )
                    exported = true
                } catch FilmPipelineError.cancelled {
                } catch {
                    failure = error.localizedDescription
                }
                self.exportEnded(exported: exported, failure: failure)
            }
        }
    }

    func cancelExport() {
        exportJob?.cancelFlag.cancel()
        guard exportJob != nil, waitingTurn != nil else { return }
        waitingTurn = nil
        exportEnded(exported: false, failure: nil)
    }

    private func runExport(
        _ job: ExportJob, frameID: UUID, source: FrameSource, options: RenderOptions, crop: FrameCrop?,
        worker: RenderWorker, to url: URL, settings: ExportSettings
    ) async throws {
        let cancelFlag = job.cancelFlag
        // Read first: a drive unplugged during a long develop would take them along.
        let details = await Task.detached(priority: .userInitiated) { source.captureDetails }.value
        let pipeline = worker.pipeline
        let input = await worker.exportInput(frameID: frameID, source: source, options: options)
        let developed: LinearImage
        if let ready = input.developed {
            developed = ready
        } else {
            let session: FilmRenderSession
            if let ready = input.session {
                session = ready
            } else {
                session = try await exportSession(full: input.full, source: source, cancelFlag: cancelFlag, pipeline: pipeline)
            }
            let onProgress: @Sendable (Float) -> Void = { progress in
                Task { @MainActor in
                    if self.exportJob?.cancelFlag === cancelFlag { self.exportJob?.progress = progress }
                }
            }
            let revision = pipeline.addons.revision
            developed = try await Self.developed(session, options: options, cancelFlag: cancelFlag, onProgress: onProgress)
            await worker.keepExport(
                frameID: frameID, source: source, session: session, developed: developed, options: options, addonsRevision: revision
            )
        }
        // The developed image is of the whole frame; the crop is cut out of it here, so changing only the crop and exporting
        // again needs no new develop.
        try await Task.detached(priority: .userInitiated) {
            if cancelFlag.isCancelled { throw FilmPipelineError.cancelled }
            let picture = try pipeline.cropped(developed, crop: crop)
            if cancelFlag.isCancelled { throw FilmPipelineError.cancelled }
            try Self.write(picture, to: url, settings: settings, details: details, cancelFlag: cancelFlag)
        }.value
    }

    /// Writes in a temporary folder on the same disk (5 s for a 42 MP PNG) and moves the finished file into place, so Cancel
    /// still works and an older file with that name is only replaced by a complete one.
    private nonisolated static func write(
        _ picture: LinearImage, to url: URL, settings: ExportSettings, details: CaptureDetails?, cancelFlag: AtomicCancelFlag
    ) throws {
        let folder = try temporaryFolder(for: url)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(url.lastPathComponent)
        try ImageExporter.export(picture, to: file, settings: settings, details: details)
        if cancelFlag.isCancelled { throw FilmPipelineError.cancelled }
        guard rename(file.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// A new folder on the disk `url` will be on.
    nonisolated static func temporaryFolder(for url: URL) throws -> URL {
        try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
    }

    /// The whole photo; the crop is cut out of it afterwards.
    nonisolated static func developed(
        _ session: FilmRenderSession, options: RenderOptions, cancelFlag: AtomicCancelFlag, onProgress: @escaping @Sendable (Float) -> Void
    ) async throws -> LinearImage {
        try await Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                try session.renderImageAndDisplayTexture(
                    options: options, progress: onProgress, isCancelled: { cancelFlag.isCancelled }
                ).image
            }
        }.value
    }

    /// A function of its own so the decoded photo (0.7 GB at 42 MP) is freed before the render: the session has a copy.
    func exportSession(
        full: LinearImage?, source: FrameSource, cancelFlag: AtomicCancelFlag, pipeline: FilmPipeline
    ) async throws -> FilmRenderSession {
        let image: LinearImage
        if let full { image = full } else { image = try await decoder.decodeFull(source, cancelFlag: cancelFlag) }
        if cancelFlag.isCancelled { throw FilmPipelineError.cancelled }
        return try await Task.detached(priority: .userInitiated) {
            try autoreleasepool { try FilmRenderSession(pipeline: pipeline, image: image) }
        }.value
    }

    private func exportEnded(exported: Bool, failure: String?) {
        guard let job = exportJob else { return }
        exportJob = nil
        releaseFullResolutionIfAway()
        let notice = exported ? "Exported \(job.fileName)" : failure.map { "Export of \(job.fileName) failed: \($0)" } ?? "Export cancelled"
        exportNotice = notice
        if failure == nil {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                if self?.exportNotice == notice { self?.exportNotice = nil }
            }
        }
        if failure != nil { endings.exportFailures.append(notice) } else if !exported { endings.wasCancelled = true }
        advance()
    }

    // MARK: - Quitting

    /// Not once the app is to quit after the export: the question itself is the last window if the main one is closed, and closing
    /// it would ask again.
    var quitsWithLastWindow: Bool { quitAfterExport == nil }

    /// Asks first when something is being exported, and when the last save fails. A develop is only shown, never saved, so it needs
    /// no question.
    func shouldTerminate(
        ask: @MainActor (QuitQuestion) -> QuitChoice = DarkroomViewModel.askAboutExport,
        quitUnsaved: @MainActor (_ failure: String) -> Bool = DarkroomViewModel.askToQuitUnsaved
    ) -> NSApplication.TerminateReply {
        guard pendingCatalogUpdate == nil else { return .terminateNow }
        agent.end(.quitting)
        // Reading only, nothing is saved anyway, and the notice in the window has said so all along.
        func mayQuit() -> Bool { saveCatalogNow().map(quitUnsaved) ?? true }
        guard isExporting else { return mayQuit() ? .terminateNow : .terminateCancel }
        // Exports go on while a question is open, and may end. The app mustn't quit by itself during one.
        if quitAfterExport == nil { endings = ExportEndings() }
        quitAfterExport = nil
        let batchCounts = batch?.isRunning == true ? batch?.counts : nil
        switch ask(QuitQuestion(fileName: exportJob?.fileName, photosLeft: batchCounts?.left ?? 0, photos: batch?.photos.count ?? 0)) {
        case .finishExport where isExporting:
            // The app stays usable, with the progress and its Cancel, and quits by itself.
            quitAfterExport = .ifExported
            return .terminateCancel
        case .finishExport where endings.problem != nil:
            Self.showMainWindow()
            return .terminateCancel
        case .finishExport:
            return mayQuit() ? .terminateNow : .terminateCancel
        case .cancelExport:
            // Saved first: the exports go on if the user would rather stay.
            guard mayQuit() else { return .terminateCancel }
            cancelDevelop()
            cancelExport()
            batch?.cancel()
            guard isExporting || isDeveloping else { return .terminateNow }
            // Wait for it to stop, so a file that is just being written isn't left half done.
            quitAfterExport = .always
            return .terminateLater
        case .stay:
            if !isExporting { Self.showMainWindow() }
            return .terminateCancel
        }
    }

    /// Quits, or stays, once nothing is being exported any more. `advance` calls it after everything that ends.
    func settleQuit() {
        guard let quit = quitAfterExport, !isExporting else { return }
        let problem = endings.problem
        // An alert holds up everything on the main actor, so a develop has to be through first.
        if isDeveloping, quit == .always || problem != nil { return }
        quitAfterExport = nil
        switch quit {
        case .always: takeQuitStep(.replyToQuit)
        case .ifExported: takeQuitStep(problem == nil && !endings.wasCancelled ? .quit : .stay(problem))
        }
    }

    static func take(_ step: QuitStep) {
        switch step {
        case .quit: NSApplication.shared.terminate(nil)
        case .replyToQuit: NSApplication.shared.reply(toApplicationShouldTerminate: true)
        case let .stay(problem):
            // The window may be closed, so a notice alone could go unseen. It comes back first: closing the alert as the last
            // window would quit.
            showMainWindow()
            guard let problem else { return }
            let alert = NSAlert()
            alert.messageText = problem.title
            alert.informativeText = problem.text
            alert.runModal()
        }
    }

    private static func askToQuitUnsaved(_ failure: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Your latest changes couldn’t be saved"
        alert.informativeText = "\(failure)\n\nIf you quit now, they are lost."
        alert.addButton(withTitle: "Don’t Quit")
        alert.addButton(withTitle: "Quit Anyway").hasDestructiveAction = true
        guard alert.runModal() != .alertSecondButtonReturn else { return true }
        showMainWindow()
        return false
    }

    /// Brings the window back if closing it is what made the app quit. Without it the alert was the last window, and closing that
    /// quits, and asks, again.
    static func showMainWindow(_ window: NSWindow? = NSApplication.shared.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }) {
        guard let window, !window.isVisible, !window.isMiniaturized else { return }
        window.makeKeyAndOrderFront(nil)
    }

    private static func askAboutExport(_ question: QuitQuestion) -> QuitChoice {
        let alert = NSAlert()
        alert.messageText = question.title
        alert.informativeText = question.text
        alert.addButton(withTitle: "Finish Export, Then Quit")
        alert.addButton(withTitle: "Cancel Export and Quit")
        // With the window closed there is nothing to stay in.
        if NSApp.windows.contains(where: { $0.isVisible && $0.identifier?.rawValue.hasPrefix("main") == true }) {
            alert.addButton(withTitle: "Don’t Quit").keyEquivalent = "\u{1b}"
        }
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .finishExport
        case .alertSecondButtonReturn: return .cancelExport
        default: return .stay
        }
    }
}

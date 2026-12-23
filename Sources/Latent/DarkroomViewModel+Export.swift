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

/// What to do when the running export ends.
enum QuitAfterExport { case ifExported, always }

// An export has its own copy of the settings, crop and file reference it was started with, and renders off the render worker.
// So opening, editing or removing photos meanwhile neither stops nor changes it, and doesn't have to wait for it.
extension DarkroomViewModel {
    /// Develop and Export need a photo that is loaded and shown, and run one at a time.
    var canDevelop: Bool {
        activeFrameID != nil && !isLoadingFrame && !isDeveloping && exportJob == nil
            && displayedAfterTexture != nil && activeFrame?.isOffline != true
    }

    func startExport(to url: URL, format: ExportFormat) {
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

        Task {
            var exported = false
            var failure: String?
            do {
                try await runExport(job, frameID: frame.id, source: source, options: options, crop: crop, worker: worker, to: url, format: format)
                exported = true
            } catch FilmPipelineError.cancelled {
            } catch {
                failure = error.localizedDescription
            }
            exportJob = nil
            releaseFullResolutionIfAway()
            exportEnded(exported ? "Exported \(job.fileName)" : failure.map { "Export of \(job.fileName) failed: \($0)" } ?? "Export cancelled",
                        exported: exported, failed: failure != nil)
        }
    }

    func cancelExport() { exportJob?.cancelFlag.cancel() }

    private func runExport(
        _ job: ExportJob, frameID: UUID, source: FrameSource, options: RenderOptions, crop: FrameCrop?,
        worker: RenderWorker, to url: URL, format: ExportFormat
    ) async throws {
        let cancelFlag = job.cancelFlag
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
            developed = try await Task.detached(priority: .userInitiated) {
                try session.renderImageAndDisplayTexture(
                    options: options, progress: onProgress, isCancelled: { cancelFlag.isCancelled }
                ).image
            }.value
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
            try Self.write(picture, to: url, format: format, cancelFlag: cancelFlag)
        }.value
    }

    /// Writes in a temporary folder on the same disk (5 s for a 42 MP PNG) and moves the finished file into place, so Cancel
    /// still works and an older file with that name is only replaced by a complete one.
    private nonisolated static func write(
        _ picture: LinearImage, to url: URL, format: ExportFormat, cancelFlag: AtomicCancelFlag
    ) throws {
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(url.lastPathComponent)
        try ImageExporter.export(picture, to: file, format: format)
        if cancelFlag.isCancelled { throw FilmPipelineError.cancelled }
        guard rename(file.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// A function of its own so the decoded photo (0.7 GB at 42 MP) is freed before the render: the session has a copy.
    private func exportSession(
        full: LinearImage?, source: FrameSource, cancelFlag: AtomicCancelFlag, pipeline: FilmPipeline
    ) async throws -> FilmRenderSession {
        let image: LinearImage
        if let full { image = full } else { image = try await decoder.decodeFull(source, cancelFlag: cancelFlag) }
        if cancelFlag.isCancelled { throw FilmPipelineError.cancelled }
        return try await Task.detached(priority: .userInitiated) { try FilmRenderSession(pipeline: pipeline, image: image) }.value
    }

    private func exportEnded(_ notice: String, exported: Bool, failed: Bool) {
        exportNotice = notice
        exportFailed = failed
        if !failed {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                if self?.exportNotice == notice { self?.exportNotice = nil }
            }
        }
        let quit = quitAfterExport
        quitAfterExport = nil
        switch quit {
        case .always:
            NSApp.reply(toApplicationShouldTerminate: true)
        case .ifExported where exported:
            NSApp.terminate(nil)
        case .ifExported where failed:
            // The window may be closed, so the notice alone could go unseen. It comes back first: closing the alert as the last
            // window would quit.
            Self.showMainWindow()
            let alert = NSAlert()
            alert.messageText = "The export failed, so Latent is still open"
            alert.informativeText = notice
            alert.runModal()
        case .ifExported:
            Self.showMainWindow()
        case nil:
            break
        }
    }

    // MARK: - Quitting

    /// Not once the app is to quit after the export: the question itself is the last window if the main one is closed, and closing
    /// it would ask again.
    var quitsWithLastWindow: Bool { quitAfterExport == nil }

    /// Asks first when an export is running, and when the last save fails. A develop is only shown, never saved, so it needs
    /// no question.
    func shouldTerminate(
        ask: @MainActor (ExportJob) -> QuitChoice = DarkroomViewModel.askAboutExport,
        quitUnsaved: @MainActor (_ failure: String) -> Bool = DarkroomViewModel.askToQuitUnsaved
    ) -> NSApplication.TerminateReply {
        // Reading only, nothing is saved anyway, and the notice in the window has said so all along.
        func mayQuit() -> Bool { saveCatalogNow().map(quitUnsaved) ?? true }
        guard let job = exportJob else { return mayQuit() ? .terminateNow : .terminateCancel }
        let choice = ask(job)
        // The export goes on while the question is open, and may have ended.
        guard exportJob != nil else {
            let stays = choice == .stay || (choice == .finishExport && exportFailed)
            if stays { Self.showMainWindow() }
            return stays || !mayQuit() ? .terminateCancel : .terminateNow
        }
        switch choice {
        case .finishExport:
            // The app stays usable, with the progress and its Cancel, and quits by itself.
            quitAfterExport = .ifExported
            return .terminateCancel
        case .cancelExport:
            // Saved first: the export goes on if the user would rather stay. It mustn't quit by itself during the question.
            quitAfterExport = nil
            guard mayQuit() else { return .terminateCancel }
            guard exportJob != nil else { return .terminateNow }
            cancelExport()
            // Wait for it to stop, so a file that is just being written isn't left half done.
            quitAfterExport = .always
            return .terminateLater
        case .stay:
            quitAfterExport = nil
            return .terminateCancel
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

    private static func askAboutExport(_ job: ExportJob) -> QuitChoice {
        let alert = NSAlert()
        alert.messageText = "“\(job.fileName)” is still being exported"
        alert.informativeText = "If you cancel the export, no file is saved."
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

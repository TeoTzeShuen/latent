import AppKit
import FilmSimCore
import Foundation

/// What to do with flags and stars found in Lightroom catalogs or XMP when photos are added.
enum LightroomImportChoice: String, CaseIterable {
    case ask, always, never

    var title: String {
        switch self {
        case .ask: return "Ask"
        case .always: return "Always"
        case .never: return "Never"
        }
    }
}

extension RollFrame {
    /// Path of the folder the photo is in.
    var folderPath: String {
        ((fileRef?.path ?? sourceURL?.path ?? "") as NSString).deletingLastPathComponent
    }

    /// Thumbnails made by older versions don't say what file they show: they count if they are newer than the photo.
    mutating func adoptThumbnail(at url: URL) {
        guard let key = previewKey, !key.contains("@"), let fileStamp else { return }
        previewKey = fileStamp.isOlder(than: url) ? key + "@" + fileStamp.text : nil
    }
}

extension DarkroomViewModel {
    // MARK: - Adding photos

    /// TIFFs in a folder are usually finished exports, so a folder scan leaves them out; they can still be added directly.
    private nonisolated static let folderScanExtensions = supportedRawExtensions.subtracting(["tif", "tiff"])

    /// Adds RAW files and the RAWs in dropped folders, and installs add-ons found in either.
    /// `fromFinder`: a single file opened from Finder goes straight to the Darkroom.
    func importFiles(urls: [URL], fromFinder: Bool = false) {
        guard !urls.isEmpty else { return }
        if isLocked {
            if isAgentLocked {
                agent.notice = "Files can’t be added while an agent works. Add them again when it has finished."
            }
            return
        }
        if worker == nil {
            pendingLaunchURLs.append(contentsOf: urls)
            return
        }
        filesBeingAdded += 1
        Task {
            defer { filesBeingAdded -= 1 }
            let found = await Task.detached(priority: .userInitiated) { Self.sortImport(urls) }.value
            if !found.addons.isEmpty { importAddons(urls: found.addons, mayApply: found.addons == urls) }
            if !found.photos.isEmpty {
                addPhotos(found.photos, fromFinder: fromFinder)
            } else if found.addons.isEmpty {
                warningNotice = "Nothing to add. Latent takes camera RAW files, folders of them, and add-ons (.latentstock, .latentpaper, .cube, .latentrecipe)."
            }
        }
    }

    private nonisolated static func sortImport(_ urls: [URL]) -> (photos: [URL], addons: [URL]) {
        var photos: [URL] = []
        var addons: [URL] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            let ext = url.pathExtension.lowercased()
            if isDirectory.boolValue {
                let files = FileManager.default.enumerator(
                    at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]
                )
                let raws = (files?.allObjects as? [URL] ?? [])
                    .filter { folderScanExtensions.contains($0.pathExtension.lowercased()) }
                photos += raws.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                addons += AddonLibrary.expandAddonFiles(from: [url])
            } else if supportedRawExtensions.contains(ext) {
                photos.append(url)
            } else if AddonLibrary.supportedAddonExtensions.contains(ext) {
                addons.append(url)
            }
        }
        return (photos, addons)
    }

    /// The photo each file belongs to. A merged photo is a different one from its first file, so it isn't here.
    var photosByPath: [String: UUID] {
        var photos: [String: UUID] = [:]
        for frame in frames where frame.bracketRefs == nil {
            if let path = frame.sourceURL?.standardizedFileURL.path { photos[path] = frame.id }
        }
        return photos
    }

    private func addPhotos(_ urls: [URL], fromFinder: Bool) {
        var known = photosByPath
        let importID = UUID()
        let now = Date()
        var added: [UUID] = []
        var all: [UUID] = []
        for url in urls {
            let path = url.standardizedFileURL.path
            if let existing = known[path] {
                all.append(existing)
                continue
            }
            // The bookmark takes a few milliseconds per file, so it is made in the background with the capture details.
            let frame = RollFrame(
                id: UUID(), name: url.lastPathComponent, sourceURL: url, fullWidth: 0, fullHeight: 0, addedAt: now,
                fileRef: CatalogFileRef(path: url.path, bookmark: nil), importID: importID
            )
            frames.append(frame)
            known[path] = frame.id
            added.append(frame.id)
            all.append(frame.id)
        }
        library.refresh()
        let skipped = all.count - added.count
        if let only = all.first, all.count == 1, fromFinder || library.tab == .darkroom {
            library.reveal(all, in: .all)
            library.openInDarkroom(only)
        } else {
            library.setTab(.lightTable)
            library.reveal(all, in: skipped == 0 ? .lastImport : .all)
            var text = added.isEmpty ? "" : "Added \(added.count) photo\(added.count == 1 ? "" : "s")"
            if skipped > 0 {
                let already = "\(skipped) \(skipped == 1 ? "was" : "were") already here"
                text = added.isEmpty ? "\(already)" : "\(text), \(already)"
            }
            library.show(text + ".")
        }
        guard !added.isEmpty else { return }
        scheduleCatalogSave()
        filesBeingAdded += 1
        Task {
            defer { filesBeingAdded -= 1 }
            let marks = await readFiles(added)
            await offerMarks(for: added, fromFiles: marks)
        }
    }

    // MARK: - Reading files in the background

    /// Fills in bookmarks and capture details; photos whose file is unavailable keep what they have. Returns the flags and stars found in the files' XMP.
    func readFiles(_ ids: [UUID]) async -> [UUID: PhotoMarks] {
        var marks: [UUID: PhotoMarks] = [:]
        for start in stride(from: 0, to: ids.count, by: 16) {
            let jobs = ids[start..<min(start + 16, ids.count)].compactMap { id in
                library.frame(id).flatMap { frame in frame.fileRef.map { (id, $0) } }
            }
            let results = await Task.detached(priority: .utility) {
                jobs.compactMap { id, ref -> (UUID, CatalogFileRef, CatalogFileRef, PhotoMetadata.Result)? in
                    let url = URL(fileURLWithPath: ref.path)
                    guard FileManager.default.isReadableFile(atPath: ref.path) else { return nil }
                    return (id, ref, ref.bookmark == nil ? CatalogFileRef(url: url) : ref, PhotoMetadata.read(url))
                }
            }.value
            for (id, oldRef, newRef, result) in results {
                // Located elsewhere meanwhile.
                guard let i = library.index(of: id), frames[i].fileRef == oldRef else { continue }
                frames[i].fileRef = newRef
                if frames[i].bracketRefs?.isEmpty == false { frames[i].bracketRefs?[0] = newRef }
                frames[i].capture = result.capture
                if !result.marks.isEmpty { marks[id] = result.marks }
            }
            scheduleCatalogSave()
        }
        return marks
    }

    /// A disk was connected or removed: look for every photo again. On coming back to the app, only for files that changed.
    func watchForFileChanges() {
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.startLibrarySweep()
                    self?.exportTab.lookForFolderIfOpen()
                }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.startLibrarySweep(onlyChanged: true)
                self?.exportTab.lookForFolderIfOpen()
            }
        }
    }

    /// Checks every file (following moves), reads missing capture details, tidies the copy cache and rebuilds previews.
    /// `onlyChanged`: just compares the files' dates and sizes, and sees to the photos where they differ.
    func startLibrarySweep(onlyChanged: Bool = false) {
        guard pendingCatalogUpdate == nil, worker != nil else { return }
        if onlyChanged, sweepTask != nil { return }
        sweepTask?.cancel()
        sweepTask = Task { [weak self] in
            await self?.sweepLibrary(onlyChanged: onlyChanged)
            if !Task.isCancelled { self?.sweepTask = nil }
        }
    }

    /// The photo, with its file's date and size as they are now. Nothing is made or shown from a cache without this.
    func checkedFrame(_ id: UUID) async -> RollFrame? {
        guard let frame = library.frame(id), frame.fileRef != nil, !frame.isOffline else { return library.frame(id) }
        let stamp = await Task.detached(priority: .userInitiated) { frame.stampOnDisk }.value
        if let stamp, let i = library.index(of: id), frames[i].sourceURL == frame.sourceURL, frames[i].fileStamp != stamp {
            frames[i].fileStamp = stamp
        }
        return library.frame(id)
    }

    /// Returns the photos whose file came back, changed or went missing.
    private func checkFiles(onlyChanged: Bool) async -> [UUID] {
        var different: [UUID] = []
        let ids = frames.filter { $0.fileRef != nil }.map(\.id)
        let store = catalogStore
        for start in stride(from: 0, to: ids.count, by: 50) {
            let batch = ids[start..<min(start + 50, ids.count)].compactMap(library.frame)
            let checked = await Task.detached(priority: .utility) {
                batch.compactMap { frame -> (RollFrame, RollFrame, Bool)? in
                    if onlyChanged, frame.stampOnDisk == frame.fileStamp { return nil }
                    var copy = frame
                    let changed = copy.resolveFileRefs()
                    copy.adoptThumbnail(at: store.previewURL(for: frame.id))
                    return (frame, copy, changed)
                }
            }.value
            guard !Task.isCancelled else { return different }
            for (old, frame, changed) in checked {
                guard let i = library.index(of: frame.id), frames[i].fileRef == old.fileRef else { continue }
                if frames[i].fileStamp != frame.fileStamp {
                    frames[i].fileStamp = frame.fileStamp
                    previewFailures.remove(frame.id)
                    different.append(frame.id)
                }
                if old.previewKey != frame.previewKey, frames[i].previewKey == old.previewKey {
                    frames[i].previewKey = frame.previewKey
                    scheduleCatalogSave()
                }
                if changed || frames[i].isOffline != frame.isOffline {
                    frames[i].fileRef = frame.fileRef
                    frames[i].sourceURL = frame.sourceURL
                    frames[i].bracketRefs = frame.bracketRefs
                    frames[i].bracketURLs = frame.bracketURLs
                    frames[i].isOffline = frame.isOffline
                    scheduleCatalogSave()
                }
            }
        }
        return different
    }

    private func sweepLibrary(onlyChanged: Bool) async {
        let different = await checkFiles(onlyChanged: onlyChanged)
        guard !Task.isCancelled else { return }
        if library.tab == .darkroom { reloadOpenPhotoIfOutdated() }
        if !onlyChanged {
            _ = await readFiles(frames.filter { $0.capture == nil && $0.fileRef != nil && !$0.isOffline }.map(\.id))
            guard !Task.isCancelled else { return }
            let store = gridSources
            let known = canPrunePhotoFiles ? Set(frames.map(\.id)) : nil
            await Task.detached(priority: .background) { store.trim(keeping: known, maxBytes: 2 << 30) }.value
            guard !Task.isCancelled else { return }
        }
        guard !previewsPaused else { return }
        if library.buildPreviewsOnImport {
            requestPreviews(onlyChanged ? different : frames.map(\.id))
        } else {
            requestPreviews(library.onScreenIDs())
        }
    }

    /// After one missing photo was located at `chosen`: other missing photos from the same old folder that are now next to
    /// it are found too, unless the file there is already in the catalog.
    func relinkSiblings(of chosen: URL, oldFolder: String) {
        let newFolder = chosen.deletingLastPathComponent()
        var known = photosByPath
        var found = 0
        for i in frames.indices where frames[i].isOffline && frames[i].bracketRefs == nil && frames[i].folderPath == oldFolder {
            let candidate = newFolder.appendingPathComponent(((frames[i].fileRef?.path ?? "") as NSString).lastPathComponent)
            let path = candidate.standardizedFileURL.path
            guard known[path] == nil || known[path] == frames[i].id, FileManager.default.fileExists(atPath: path) else { continue }
            known[path] = frames[i].id
            frames[i].fileRef = CatalogFileRef(url: candidate)
            _ = frames[i].resolveFileRefs()
            found += 1
        }
        if found > 0 { library.show("Also found \(found) other photo\(found == 1 ? "" : "s") in that folder.") }
    }

    // MARK: - Lightroom flags and ratings

    /// Marks for `ids`: a Lightroom catalog's if it has any, else the file's own XMP.
    private func lightroomMarks(
        for ids: [UUID], fromFiles: [UUID: PhotoMarks]
    ) async -> (marks: [UUID: PhotoMarks], sources: [String]) {
        let paths = Dictionary(
            ids.compactMap { id in library.frame(id)?.sourceURL.map { ($0.path, id) } }, uniquingKeysWith: { a, _ in a }
        )
        let names = Array(paths.keys)
        let found = await Task.detached(priority: .userInitiated) {
            LightroomCatalog.marks(for: names, in: LightroomCatalog.discover())
        }.value
        var marks = fromFiles
        for (path, mark) in found.marks where !mark.isEmpty {
            if let id = paths[path] { marks[id] = mark }
        }
        return (marks, found.sources)
    }

    /// The import dialog: only shown when the new photos have marks to bring over. Offers previews in the same place.
    private func offerMarks(for ids: [UUID], fromFiles: [UUID: PhotoMarks]) async {
        guard library.lightroomImport != .never else {
            if library.buildPreviewsOnImport { requestPreviews(ids) }
            return
        }
        let (marks, sources) = await lightroomMarks(for: ids, fromFiles: fromFiles)
        guard !marks.isEmpty else {
            if library.buildPreviewsOnImport { requestPreviews(ids) }
            return
        }
        if library.lightroomImport == .always {
            library.applyImportedMarks(marks)
            if library.buildPreviewsOnImport { requestPreviews(ids) }
            return
        }

        let alert = NSAlert()
        alert.messageText = marks.count == 1
            ? "1 of the new photos has Lightroom flags or ratings"
            : "\(marks.count) of the new photos have Lightroom flags or ratings"
        alert.informativeText = Self.describe(marks, sources: sources)
        let importMarks = NSButton(checkboxWithTitle: "Import flags and ratings", target: nil, action: nil)
        importMarks.state = .on
        let previews = NSButton(checkboxWithTitle: "Build previews for all \(ids.count) photos now", target: nil, action: nil)
        previews.state = library.buildPreviewsOnImport ? .on : .off
        let stack = NSStackView(views: [importMarks, previews])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(origin: .zero, size: stack.fittingSize)
        alert.accessoryView = stack
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Remember my choice (change it in Settings)"
        alert.addButton(withTitle: "Continue")
        if let window = NSApp.mainWindow ?? NSApp.windows.first(where: \.isVisible) {
            _ = await alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
        if alert.suppressionButton?.state == .on {
            library.lightroomImport = importMarks.state == .on ? .always : .never
            library.buildPreviewsOnImport = previews.state == .on
        }
        if importMarks.state == .on { library.applyImportedMarks(marks) }
        if previews.state == .on { requestPreviews(ids) }
    }

    /// "31 picks, 12 rejects and 7 star ratings, from the Lightroom catalog “Sydney 26”."
    private static func describe(_ marks: [UUID: PhotoMarks], sources: [String]) -> String {
        func count(_ n: Int, _ one: String) -> String? { n == 0 ? nil : "\(n) \(one)\(n == 1 ? "" : "s")" }
        let parts = [
            count(marks.values.filter { $0.flag == .pick }.count, "pick"),
            count(marks.values.filter { $0.flag == .reject }.count, "reject"),
            count(marks.values.filter { $0.rating > 0 }.count, "star rating"),
        ].compactMap { $0 }
        let from = sources.isEmpty
            ? "the photos' XMP"
            : "the Lightroom catalog\(sources.count == 1 ? "" : "s") " + sources.map { "“\($0)”" }.formatted(.list(type: .and))
        return "\(parts.formatted(.list(type: .and))), from \(from). Lightroom's files are only read, never changed."
    }

    /// The "…" menu command, for photos added earlier. Fills in marks only where Latent has none.
    func importLightroomMarks(for ids: [UUID]) {
        filesBeingAdded += 1
        Task {
            defer { filesBeingAdded -= 1 }
            var fromFiles: [UUID: PhotoMarks] = [:]
            fromFiles = await readFiles(ids)
            let (marks, _) = await lightroomMarks(for: ids, fromFiles: fromFiles)
            if marks.isEmpty {
                library.show("No Lightroom flags or ratings found for \(ids.count == 1 ? "this photo" : "these \(ids.count) photos").")
            } else {
                library.applyImportedMarks(marks)
            }
        }
    }
}

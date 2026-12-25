import CoreGraphics
import FilmSimCore
import Foundation

// Light Table previews: one queue, one RAW decode at a time, cells on screen first. Thumbnails have no grain (it takes
// ~0.65 s per photo at any size) and come from a small linear copy when there is one, so a new look needs no RAW decode.
extension DarkroomViewModel {
    /// Next to a throwaway catalog when one is set, so tests don't touch the real cache.
    static func gridSourceDirectory() -> URL {
        if let dir = ProcessInfo.processInfo.environment["LATENT_CATALOG_DIR"], !dir.isEmpty {
            return CatalogStore.defaultDirectory().appendingPathComponent("GridSources", isDirectory: true)
        }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Latent/GridSources", isDirectory: true)
    }

    // MARK: - What needs a preview

    /// Identifies the look a thumbnail of `frame` should show now, and after an @ the file it is of (once that was checked).
    func previewKey(for frame: RollFrame, defaultKey: String? = nil) -> String {
        let file = frame.fileStamp.map { "@" + $0.text } ?? ""
        guard let edit = frame.edit else { return (defaultKey ?? "g1-" + defaultFrameEdit().previewKey) + file }
        // Rendered with a stand-in film; has to be redone once the real one is installed.
        let fallback = missingAddonDescriptions(for: edit.settings).isEmpty ? "" : "-fallback"
        return "g1-" + edit.previewKey + fallback + file
    }

    func needsPreview(_ frame: RollFrame, defaultKey: String? = nil) -> Bool {
        guard frame.sourceURL != nil, !frame.isOffline, !previewFailures.contains(frame.id) else { return false }
        guard thumbnails.exists(frame.id), let saved = frame.previewKey else { return true }
        let wanted = previewKey(for: frame, defaultKey: defaultKey)
        // Until the library check has seen the photo's file, or if an older version made the thumbnail, only the look counts.
        if !wanted.contains("@") || !saved.contains("@") { return saved.prefix { $0 != "@" } != wanted.prefix { $0 != "@" } }
        return saved != wanted
    }

    // MARK: - Queue

    /// Queues the photos in `ids` whose thumbnail is missing or shows an older look.
    func requestPreviews(_ ids: [UUID]) {
        let defaultKey = "g1-" + defaultFrameEdit().previewKey
        let additions = ids.filter { id in
            !queuedPreviews.contains(id) && library.frame(id).map { needsPreview($0, defaultKey: defaultKey) } == true
        }
        guard !additions.isEmpty else { return }
        previewsPaused = false
        previewQueue.append(contentsOf: additions)
        queuedPreviews.formUnion(additions)
        batchProgress = (batchProgress?.done ?? 0, (batchProgress?.total ?? 0) + additions.count)
        startPreviewQueue()
    }

    /// For an agent that waits: built before anything else, in the order given. Previews the user stopped stay stopped.
    func requestPreviewsFirst(_ ids: [UUID]) {
        let paused = previewsPaused
        requestPreviews(ids)
        previewsPaused = paused
        let first = ids.filter(queuedPreviews.contains)
        previewQueue.removeAll(where: Set(first).contains)
        previewQueue.insert(contentsOf: first, at: 0)
    }

    /// A cell scrolled into view: build its preview unless the user stopped previews.
    func cellAppeared(_ id: UUID) {
        if !previewsPaused, !queuedPreviews.contains(id) { requestPreviews([id]) }
    }

    func startPreviewQueue() {
        guard previewTask == nil, let worker, !previewQueue.isEmpty else { return }
        previewTask = Task { [weak self] in await self?.runPreviewQueue(worker) }
    }

    func generateMissingPreviews() {
        // Asked for by hand: also try the photos that couldn't be read before.
        previewFailures.removeAll()
        requestPreviews(frames.map(\.id))
        if previewTask == nil { library.show("All previews are up to date.") }
    }

    func cancelBatchPreviews() {
        previewTask?.cancel()
        previewTask = nil
        previewQueue.removeAll()
        queuedPreviews.removeAll()
        batchProgress = nil
        previewsPaused = true
        library.redrawCells()
    }

    private func nextPreview() -> UUID? {
        // While an agent works the grid is covered, and what it waits for is at the front of the queue.
        if !isLocked, let id = library.onScreenIDs().first(where: queuedPreviews.contains) { return id }
        while !previewQueue.isEmpty {
            let id = previewQueue.removeFirst()
            if queuedPreviews.contains(id) { return id }
        }
        return nil
    }

    private func runPreviewQueue(_ worker: RenderWorker) async {
        var failures = 0
        while let id = nextPreview() {
            let done = await buildPreview(id, worker)
            guard !Task.isCancelled else { return }
            queuedPreviews.remove(id)
            if !done { failures += 1 }
            if let progress = batchProgress { batchProgress = (progress.done + 1, progress.total) }
            // Edited again while its preview was being built.
            if done, let frame = library.frame(id), needsPreview(frame) { requestPreviews([id]) }
            library.redrawCells([id])
        }
        previewTask = nil
        batchProgress = nil
        if failures > 0 { library.show("\(failures) photo\(failures == 1 ? "" : "s") could not be read.") }
    }

    /// Returns false when the photo can't be read. State is re-checked after every await: the photo may have been removed
    /// or edited while its RAW was decoding.
    private func buildPreview(_ id: UUID, _ worker: RenderWorker) async -> Bool {
        guard let frame = await checkedFrame(id), needsPreview(frame) else { return true }
        let key = previewKey(for: frame)
        guard let options = batchRenderOptions(for: frame.edit ?? defaultFrameEdit()) else { return true }
        do {
            let small: GridSource
            if let copy = await gridSource(of: id) {
                small = copy
            } else {
                let decoded = try await decodeProxy(id)
                small = await saveGridSource(from: decoded, frame: frame)
            }
            let data = try await worker.makeBatchThumbnail(
                proxy: small.image, options: options, maxLongEdge: PreviewThumbnail.defaultMaxLongEdge, crop: frame.edit?.crop
            )
            guard !Task.isCancelled, let i = library.index(of: id), previewKey(for: frames[i]) == key else { return true }
            try thumbnails.save(data, for: id)
            frames[i].previewKey = key
            frames[i].fullWidth = small.fullWidth
            frames[i].fullHeight = small.fullHeight
            scheduleCatalogSave()
            if id == stripFrameID, library.tab == .lightTable {
                scheduleStripRender(delay: 0.05)
                stockInspector.schedulePhotoRefresh()
            }
            return true
        } catch {
            guard !Task.isCancelled, let i = library.index(of: id) else { return true }
            _ = frames[i].resolveFileRefs()
            library.scheduleRefresh()
            if frames[i].isOffline { return true }
            previewFailures.insert(id)
            return false
        }
    }

    /// Remembers a photo whose file the decoder refused, so that nothing goes on waiting for its picture. Not one that has gone
    /// missing or was still being written, and not after an error of another kind.
    func noteUnreadable(_ id: UUID, _ error: Error) {
        guard error is RawLoaderError, let i = library.index(of: id) else { return }
        let stamp = frames[i].fileStamp
        _ = frames[i].resolveFileRefs()
        library.scheduleRefresh()
        if !frames[i].isOffline, frames[i].fileStamp == stamp { previewFailures.insert(id) }
        library.redrawCells([id])
    }

    // MARK: - Decoded copies

    private func source(of frame: RollFrame) -> (key: ProxyCacheKey, source: FrameSource)? {
        guard frame.sourceURL != nil else { return nil }
        let edit = frame.edit ?? defaultFrameEdit()
        return (
            ProxyCacheKey(frameID: frame.id, decodeMode: edit.decodeMode, highlightMode: edit.highlightMode, stamp: frame.fileStamp),
            FrameSource(
                url: frame.sourceURL, bracketURLs: frame.bracketURLs,
                decodeMode: edit.decodeMode, highlightMode: edit.highlightMode, stamp: frame.fileStamp
            )
        )
    }

    /// The photo's editing proxy: from the cache, or decoded and cached.
    private func decodeProxy(_ id: UUID) async throws -> DecodedFrame {
        guard let worker, let (key, source) = library.frame(id).flatMap(source(of:)) else { throw CancellationError() }
        if let cached = await worker.cachedProxy(for: key) { return cached }
        let decoded = try await decoder.decode(source, proxyMaxEdge: 1400, keepFull: false)
        await worker.cacheBatchProxy(decoded, key: key)
        return decoded
    }

    private func saveGridSource(from decoded: DecodedFrame, frame: RollFrame) async -> GridSource {
        let store = gridSources
        let edit = frame.edit ?? defaultFrameEdit()
        return await Task.detached(priority: .utility) {
            let small = GridSource(
                proxy: decoded.proxy, fullWidth: decoded.fullWidth, fullHeight: decoded.fullHeight, stamp: frame.fileStamp
            )
            try? store.save(small, frameID: frame.id, decodeMode: edit.decodeMode, highlightMode: edit.highlightMode)
            return small
        }.value
    }

    /// The photo's 640 px linear copy from disk, or made from a cached proxy; nil if that would take a RAW decode.
    private func gridSource(of id: UUID) async -> GridSource? {
        guard let worker, let frame = library.frame(id), let (key, _) = source(of: frame) else { return nil }
        let store = gridSources
        if let saved = await Task.detached(priority: .userInitiated, operation: {
            store.load(frameID: id, decodeMode: key.decodeMode, highlightMode: key.highlightMode, stamp: key.stamp)
        }).value { return saved }
        guard let cached = await worker.cachedProxy(for: key) else { return nil }
        return await saveGridSource(from: cached, frame: frame)
    }

    /// As `gridSource`, decoding the RAW when the copy is gone (the cache was cleared or trimmed).
    func smallCopy(of id: UUID) async -> (key: ProxyCacheKey, image: LinearImage)? {
        guard let frame = await checkedFrame(id), !frame.isOffline, let key = source(of: frame)?.key else { return nil }
        if let small = await gridSource(of: id) { return (key, small.image) }
        // Its preview is being built, which makes the copy too.
        guard !queuedPreviews.contains(id) else { return nil }
        do {
            return (key, await saveGridSource(from: try await decodeProxy(id), frame: frame).image)
        } catch {
            noteUnreadable(id, error)
            return nil
        }
    }

    // MARK: - Loupe

    enum LoupeKind: Hashable {
        /// The film look, without grain.
        case film
        /// The photo without the film look.
        case before
        /// `before` at the size of the half-size RAW decode, to check focus.
        case detail
        /// `film` at that size, for an agent that looks closely.
        case filmDetail

        var isDetail: Bool { self == .detail || self == .filmDetail }
    }

    func loupeImage(_ id: UUID, _ kind: LoupeKind) async -> CGImage? {
        guard let worker, let frame = await checkedFrame(id), !frame.isOffline, let (_, source) = source(of: frame) else { return nil }
        let edit = frame.edit ?? defaultFrameEdit()
        guard let options = batchRenderOptions(for: edit) else { return nil }
        do {
            let decoded = kind.isDetail
                ? try await decoder.decode(source, proxyMaxEdge: 16_000, keepFull: false)
                : try await decodeProxy(id)
            // Not known before the photo was first looked at, and needed to tell how large a part of it a picture shows.
            if let i = library.index(of: id), frames[i].fullWidth == 0 {
                frames[i].fullWidth = decoded.fullWidth
                frames[i].fullHeight = decoded.fullHeight
            }
            let proxy = decoded.proxy
            let data = kind == .film || kind == .filmDetail
                ? try await worker.makeBatchThumbnail(
                    proxy: proxy, options: options, maxLongEdge: max(proxy.width, proxy.height), crop: edit.crop
                )
                : try await worker.makeUnprocessedImage(proxy, exposureEV: edit.settings.exposureEV, crop: edit.crop)
            return await Task.detached(priority: .userInitiated) { ThumbnailStore.decode(data) }.value
        } catch {
            noteUnreadable(id, error)
            return nil
        }
    }
}

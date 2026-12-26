import AppKit
import CoreImage
import FilmSimCore
import Foundation
import Metal
import Observation
import UniformTypeIdentifiers
import os
import simd

final class AtomicCancelFlag: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: false)

    func cancel() {
        lock.withLock { $0 = true }
    }

    var isCancelled: Bool {
        lock.withLock { $0 }
    }
}

extension AgentEdit.State {
    init(frame: RollFrame) {
        self.init(
            flag: frame.flag,
            rating: frame.rating == 0 ? nil : frame.rating,
            comment: frame.comment,
            edit: frame.edit
        )
    }
}

struct RollFrame: Identifiable, Sendable {
    let id: UUID
    var name: String
    var sourceURL: URL?
    var bracketURLs: [URL]? = nil
    var fullWidth: Int
    var fullHeight: Int
    var isDeveloped: Bool = false
    var developedCrystals: UInt64 = 0
    var addedAt: Date = Date()
    /// Catalog reference to `sourceURL`; nil only for the HDR test chart (never persisted).
    var fileRef: CatalogFileRef? = nil
    var bracketRefs: [CatalogFileRef]? = nil
    /// nil = never edited, use defaults.
    var edit: CatalogFrameEdit? = nil
    /// Per-frame undo history; created lazily on the first edit (the HDR chart's is in-memory only).
    var history: EditHistory? = nil
    var isOffline: Bool = false
    var flag: PhotoFlag? = nil
    /// 0 = unrated.
    var rating: Int = 0
    var comment: PhotoComment? = nil
    var importID: UUID? = nil
    /// nil = not read from the file yet.
    var capture: CaptureInfo? = nil
    /// The file as it was last seen; nil until it is checked, and while it is missing.
    var fileStamp: FileStamp? = nil
    /// `DarkroomViewModel.previewKey(for:)` of the look and file the saved thumbnail shows.
    var previewKey: String? = nil
    /// Agents may change this photo.
    var agentMayEdit: Bool = false
    /// The user's version and the agent's, while there are agent edits to undo.
    var agentEdit: AgentEdit? = nil

    /// True if undoing `agentEdit` would change at least one kind of change the agent made.
    var hasUndoableAgentEdit: Bool { hasUndoableAgentEdit(defaultEdit: nil) }

    /// Undoable agent edit kinds in display order.
    var agentEditKinds: [String] { agentEditKinds(defaultEdit: nil) }

    /// True if undoing `agentEdit` would change at least one kind of change the agent made.
    func hasUndoableAgentEdit(defaultEdit: CatalogFrameEdit? = nil) -> Bool {
        !agentEditKinds(defaultEdit: defaultEdit).isEmpty
    }

    /// Undoable agent edit kinds in display order.
    func agentEditKinds(defaultEdit: CatalogFrameEdit? = nil) -> [String] {
        guard let ae = agentEdit else { return [] }
        var kinds: [String] = []
        if ae.before.edit != ae.after.edit {
            let lookUndoable: Bool
            if edit == ae.after.edit {
                lookUndoable = true
            } else if edit == ae.before.edit {
                lookUndoable = false
            } else if ae.before.edit == nil, let defaultEdit, edit == defaultEdit {
                lookUndoable = false
            } else {
                lookUndoable = true
            }
            if lookUndoable {
                if let beforeEdit = ae.before.edit, let afterEdit = ae.after.edit {
                    var normalized = afterEdit
                    normalized.settings.exposureEV = beforeEdit.settings.exposureEV
                    kinds.append(normalized == beforeEdit ? "exposure" : "film")
                } else {
                    kinds.append("film")
                }
            }
        }
        if ae.before.flag != ae.after.flag, flag == ae.after.flag { kinds.append("flag") }
        if (ae.before.rating ?? 0) != (ae.after.rating ?? 0), rating == (ae.after.rating ?? 0) { kinds.append("stars") }
        if ae.before.comment != ae.after.comment, comment == ae.after.comment { kinds.append("comment") }
        return kinds
    }

    /// Records an agent change from `beforeFrame`. Each kind keeps the user's copy as long as it is still as the agent left it: new
    /// stars of the user's don't make the agent's film the user's.
    mutating func recordAgentChange(from beforeFrame: RollFrame, now: Date = Date()) {
        var before = AgentEdit.State(frame: beforeFrame)
        var historyBefore = beforeFrame.history
        if let existing = beforeFrame.agentEdit {
            if before.flag == existing.after.flag { before.flag = existing.before.flag }
            if before.rating == existing.after.rating { before.rating = existing.before.rating }
            if before.comment == existing.after.comment { before.comment = existing.before.comment }
            if before.edit == existing.after.edit {
                before.edit = existing.before.edit
                historyBefore = existing.historyBefore
            }
        }
        let after = AgentEdit.State(frame: self)
        if after == before && history == historyBefore {
            agentEdit = nil
        } else {
            agentEdit = AgentEdit(before: before, historyBefore: historyBefore, after: after, date: now)
        }
    }

    /// Pixel size of the picture after its crop, measured on the full-size image; nil until the photo has been loaded once.
    var croppedSize: (width: Int, height: Int)? {
        guard fullWidth > 0, fullHeight > 0 else { return nil }
        guard let crop = edit?.crop else { return (fullWidth, fullHeight) }
        return crop.mapping(sourceWidth: Double(fullWidth), sourceHeight: Double(fullHeight)).outputSize
    }

    /// Re-resolves the stored file references (bookmark first, then last known path) and updates `sourceURL`,
    /// `bracketURLs`, `isOffline` and `fileStamp`. Returns true when a stored reference was refreshed and should be saved.
    mutating func resolveFileRefs() -> Bool {
        guard let fileRef else { return false }
        var changed = false
        var offline = false

        var newFileRef = fileRef
        var url = URL(fileURLWithPath: fileRef.path)
        if let resolved = fileRef.resolve() {
            url = resolved.url
            if let refreshed = resolved.refreshed {
                newFileRef = refreshed
                changed = true
            }
        } else {
            offline = true
        }

        var newBracketRefs = bracketRefs
        var newBracketURLs = bracketURLs
        if let refs = bracketRefs {
            var outRefs: [CatalogFileRef] = []
            var outURLs: [URL] = []
            for ref in refs {
                if let resolved = ref.resolve() {
                    outURLs.append(resolved.url)
                    outRefs.append(resolved.refreshed ?? ref)
                    if resolved.refreshed != nil { changed = true }
                } else {
                    outURLs.append(URL(fileURLWithPath: ref.path))
                    outRefs.append(ref)
                    offline = true
                }
            }
            newBracketRefs = outRefs
            newBracketURLs = outURLs
        }

        self.fileRef = newFileRef
        self.sourceURL = url
        self.bracketRefs = newBracketRefs
        self.bracketURLs = newBracketURLs
        self.isOffline = offline
        self.fileStamp = offline ? nil : stampOnDisk
        return changed
    }

    var stampOnDisk: FileStamp? { FileStamp(bracketURLs ?? sourceURL.map { [$0] } ?? []) }
}

/// How the canvas draws the last photo while the next one loads: with the last one's view, crop and exposure.
struct HeldCanvas {
    let id = UUID()
    let transform: ViewportTransform
    let crop: FrameCrop?
    let beforeGain: Float
}

struct LoadedFramePayload: Sendable {
    let fullWidth: Int
    let fullHeight: Int
    let proxyWidth: Int
    let proxyHeight: Int
    let metadata: RawImageMetadata
    let beforeTex: SendableTexture
    let afterTex: SendableTexture
    let metrics: RenderMetrics
}

struct ProxyRenderPayload: Sendable {
    let afterTex: SendableTexture
    let beforeTex: SendableTexture
    let metrics: RenderMetrics
}

struct MicroscopeRenderPayload: Sendable {
    let texture: SendableTexture
    let metrics: RenderMetrics
}

struct FullDevelopPayload: Sendable {
    let afterTex: SendableTexture
    let beforeTex: SendableTexture
    let metrics: RenderMetrics
}

extension RenderOptions {
    /// The same look as Develop and Export render it: always with full crystals. Grain Scale 0 still means no grain.
    var forDevelop: RenderOptions {
        var options = self
        options.grainMode = .crystal
        return options
    }
}

struct ProxyCacheKey: Hashable, Sendable {
    let frameID: UUID
    let decodeMode: RawDecodeMode
    let highlightMode: RawHighlightMode
    /// The version of the photo's file the picture was decoded from.
    let stamp: FileStamp?
}

enum RenderWorkerError: Error {
    /// `loadFrame` was asked to use a cached proxy that is no longer there (evicted or never stored).
    case proxyNotCached
}

/// Film-strip thumbnail timings: `log stream --level debug --predicate 'subsystem == "app.latent"'`.
let stripLog = Logger(subsystem: "app.latent", category: "strip")

/// Dedicated background actor owning Metal sessions and heavy LibRaw / crystal-simulation work
/// so the SwiftUI main thread stays 100% responsive.
actor RenderWorker {
    let context: MetalContext
    let pipeline: FilmPipeline

    private var activeFrameID: UUID?
    private var latestLoadGeneration: UInt64 = 0
    private var fullImage: LinearImage?
    private var proxySession: FilmRenderSession?
    private var fullSession: FilmRenderSession?
    /// The active frame's editing proxy (shared storage with the proxy cache), source of the film-strip session.
    private var activeProxy: LinearImage?
    /// Tiny session for film-strip thumbnails, so per-stock renders don't disturb the live proxy session's caches.
    private var stripSession: FilmRenderSession?

    private var developedCache = DevelopedExportCache()
    private var thumbnailContext: CIContext?
    private var proxyCache = LRUCache<ProxyCacheKey, DecodedFrame>(capacity: 24)
    private var activeSource: FrameSource?

    init() throws {
        self.context = try MetalContext()
        self.pipeline = try FilmPipeline(context: context)
    }

    func gpuInfo() -> GPUInfo {
        context.info
    }

    /// Installs `decoded` (fresh from the decoder) or a cached proxy as the active frame and renders it. Never decodes:
    /// a missing cache entry throws `proxyNotCached` so the view model can decode (off this actor) and retry.
    func loadFrame(
        frameID: UUID,
        generation: UInt64,
        key: ProxyCacheKey?,
        source: FrameSource,
        decoded: DecodedFrame?,
        initialOptions: RenderOptions
    ) throws -> LoadedFramePayload? {
        guard generation >= latestLoadGeneration else { return nil }
        latestLoadGeneration = generation

        let frame: DecodedFrame
        if let decoded {
            frame = decoded
            if let key { proxyCache.insert(decoded.proxyOnly, for: key) }
        } else if let key, let hit = proxyCache.value(for: key) {
            frame = hit
        } else {
            throw RenderWorkerError.proxyNotCached
        }

        let proxy = frame.proxy
        let session = try FilmRenderSession(pipeline: pipeline, image: proxy)
        let (afterTex, metrics) = try session.renderTexture(options: initialOptions)

        self.activeFrameID = frameID
        self.activeSource = source
        self.fullImage = decoded?.full
        self.proxySession = session
        self.fullSession = nil
        self.activeProxy = proxy
        self.stripSession = nil
        self.developedCache.clear()

        return LoadedFramePayload(
            fullWidth: frame.fullWidth,
            fullHeight: frame.fullHeight,
            proxyWidth: proxy.width,
            proxyHeight: proxy.height,
            metadata: frame.metadata,
            beforeTex: SendableTexture(texture: session.beforeDisplayTexture),
            afterTex: SendableTexture(texture: afterTex),
            metrics: metrics
        )
    }

    func setProxyCacheCapacity(_ capacity: Int) {
        proxyCache.setCapacity(capacity)
    }

    func hasCachedProxy(_ key: ProxyCacheKey) -> Bool {
        proxyCache.peek(key) != nil
    }

    /// Cached proxy (marks it most recently used).
    func cachedProxy(for key: ProxyCacheKey) -> DecodedFrame? {
        proxyCache.value(for: key)
    }

    func cacheBatchProxy(_ decoded: DecodedFrame, key: ProxyCacheKey) {
        proxyCache.insert(decoded.proxyOnly, for: key)
    }

    func removeCachedProxies(frameID: UUID) {
        proxyCache.removeAll { $0.frameID == frameID }
        if tableStrip?.source.frameID == frameID { tableStrip = nil }
        switch inspectorPhotoSession?.key {
        case let .activeProxy(key) where key.frameID == frameID,
             let .image(key) where key.frameID == frameID:
            inspectorPhotoSession = nil
        default:
            break
        }
    }

    /// True when a Develop of the active frame must first decode the full-resolution image.
    func needsFullImage(frameID: UUID) -> Bool {
        activeFrameID == frameID && fullImage == nil && fullSession == nil
    }

    /// Ignored unless `frameID` is still the active frame.
    func setFullImage(_ image: LinearImage, frameID: UUID) {
        guard activeFrameID == frameID else { return }
        fullImage = image
    }

    /// The active frame was closed or could not be loaded: nothing may be rendered from the frame before it, or from its own old
    /// settings. Ignored if a newer frame was loaded meanwhile.
    func unload(generation: UInt64) {
        guard generation >= latestLoadGeneration else { return }
        latestLoadGeneration = generation
        activeFrameID = nil
        activeSource = nil
        proxySession = nil
        activeProxy = nil
        stripSession = nil
        releaseFullResolution()
    }

    /// Frees the full-resolution input and textures (about 1.3 GB for 42 MP), and the developed image (0.7 GB) unless
    /// `keepingDeveloped`. An export keeps the ones it uses itself.
    func releaseFullResolution(keepingDeveloped: Bool = false) {
        fullImage = nil
        fullSession = nil
        if !keepingDeveloped { developedCache.clear() }
    }

    /// What an export can reuse if `source` is still the loaded frame: the developed image, or else the full-resolution
    /// session or decode. The caller keeps them alive, so it no longer matters which frame is loaded afterwards.
    func exportInput(
        frameID: UUID, source: FrameSource, options: RenderOptions
    ) -> (developed: LinearImage?, session: FilmRenderSession?, full: LinearImage?) {
        guard activeFrameID == frameID, activeSource?.isSameDecode(as: source) == true else { return (nil, nil, nil) }
        if let developed = developedCache.cachedImage(
            frameID: frameID, options: options, addonsRevision: pipeline.addons.revision
        ) { return (developed, nil, nil) }
        return (nil, fullSession, fullImage)
    }

    /// The develop of the open photo, if it is just what a batch wants. Not its session, which the batch would have to share with Develop.
    func developedImage(frameID: UUID, source: FrameSource, options: RenderOptions, addonsRevision: UInt64) -> LinearImage? {
        guard activeFrameID == frameID, activeSource?.isSameDecode(as: source) == true else { return nil }
        return developedCache.cachedImage(frameID: frameID, options: options, addonsRevision: addonsRevision)
    }

    /// Keeps an export's session and developed image for the next Develop or Export, if `source` is still the loaded frame.
    func keepExport(
        frameID: UUID, source: FrameSource, session: FilmRenderSession,
        developed: LinearImage, options: RenderOptions, addonsRevision: UInt64
    ) {
        guard activeFrameID == frameID, activeSource?.isSameDecode(as: source) == true else { return }
        fullSession = session
        // The session has its own copy.
        fullImage = nil
        developedCache.store(image: developed, frameID: frameID, options: options, addonsRevision: addonsRevision)
    }

    /// Session of the Light Table's film strip (the focused photo, which needn't be the active frame).
    private var tableStrip: (source: ProxyCacheKey, session: FilmRenderSession)?
    /// Isolated sessions for the Stock window inspector so its renders never disturb Darkroom or strip sessions.
    private var inspectorPhotoSession: (key: InspectorPhotoCacheKey, session: FilmRenderSession)?
    private var inspectorSyntheticChart: LinearImage?
    private var inspectorGrainSession: FilmRenderSession?

    func clearInspectorCaches() {
        inspectorPhotoSession = nil
        inspectorGrainSession = nil
    }

    func renderInspectorPhoto(
        source: InspectorPhotoSource,
        options: RenderOptions,
        crop: FrameCrop?,
        maxLongEdge: Int = 800
    ) throws -> CGImage? {
        let session: FilmRenderSession
        switch source {
        case let .activeProxy(frameID, key):
            guard activeFrameID == frameID, let proxy = activeProxy else { return nil }
            let cacheKey = InspectorPhotoCacheKey.activeProxy(key)
            if let existing = inspectorPhotoSession, existing.key == cacheKey {
                session = existing.session
            } else {
                let created = try FilmRenderSession(pipeline: pipeline, image: proxy.downsampled(maxLongEdge: maxLongEdge))
                inspectorPhotoSession = (cacheKey, created)
                session = created
            }
        case let .image(key, image):
            let cacheKey = InspectorPhotoCacheKey.image(key)
            if let existing = inspectorPhotoSession, existing.key == cacheKey {
                session = existing.session
            } else {
                let created = try FilmRenderSession(pipeline: pipeline, image: image.downsampled(maxLongEdge: maxLongEdge))
                inspectorPhotoSession = (cacheKey, created)
                session = created
            }
        case .syntheticChart:
            let cacheKey = InspectorPhotoCacheKey.syntheticChart
            if let existing = inspectorPhotoSession, existing.key == cacheKey {
                session = existing.session
            } else {
                let chart = inspectorSyntheticChart ?? RawLoader.makeSyntheticChart(width: 720, height: 480, colorSpace: .linearDisplayP3)
                inspectorSyntheticChart = chart
                let created = try FilmRenderSession(pipeline: pipeline, image: chart)
                inspectorPhotoSession = (cacheKey, created)
                session = created
            }
        }
        var opts = options
        opts.grainMode = .none
        let (tex, _) = try session.renderTexture(options: opts)
        return try makeDisplayP3CGImage(
            from: try pipeline.cropped(tex, crop: crop),
            linearColorSpace: session.colorSpace.linearCGColorSpace,
            maxLongEdge: maxLongEdge
        )
    }

    func renderInspectorGrainPatch(stockID: String, fovMm: Float, outputSize: Int = 400) throws -> CGImage {
        let session: FilmRenderSession
        if let existing = inspectorGrainSession {
            session = existing
        } else {
            let side = 64
            var pixels = [Float](repeating: 0.18, count: side * side * 4)
            for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = 1.0 }
            let image = LinearImage(width: side, height: side, colorSpace: .linearDisplayP3, pixels: pixels)
            let created = try FilmRenderSession(pipeline: pipeline, image: image)
            inspectorGrainSession = created
            session = created
        }
        let options = RenderOptions(stockID: stockID, readout: .scanner, grainMode: .crystal, seed: 42)
        let (tex, _) = try session.renderMicroscopeTexture(
            options: options,
            centerNormX: 0.5,
            centerNormY: 0.5,
            fovMm: fovMm,
            outputSize: outputSize
        )
        return try makeDisplayP3CGImage(
            from: tex,
            linearColorSpace: session.colorSpace.linearCGColorSpace,
            maxLongEdge: outputSize
        )
    }

    private func makeDisplayP3CGImage(
        from texture: MTLTexture,
        linearColorSpace: CGColorSpace,
        maxLongEdge: Int
    ) throws -> CGImage {
        guard var image = CIImage(mtlTexture: texture, options: [.colorSpace: linearColorSpace]) else {
            throw PreviewThumbnailError.textureUnreadable
        }
        // Flip Y from Metal's bottom-left origin so row 0 lands at the top of the CGImage.
        let extent = image.extent
        image = image.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -extent.height))
        let longEdge = max(extent.width, extent.height)
        if maxLongEdge > 0, longEdge > CGFloat(maxLongEdge) {
            let scale = CGFloat(maxLongEdge) / longEdge
            if let filter = CIFilter(name: "CILanczosScaleTransform") {
                filter.setValue(image, forKey: kCIInputImageKey)
                filter.setValue(scale, forKey: kCIInputScaleKey)
                filter.setValue(1.0, forKey: kCIInputAspectRatioKey)
                if let scaled = filter.outputImage { image = scaled }
            }
        }
        guard let p3 = CGColorSpace(name: CGColorSpace.displayP3),
              let cgImage = thumbnailCIContext().createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: p3)
        else {
            throw PreviewThumbnailError.encodingFailed
        }
        return cgImage
    }

    /// Film-strip thumbnail for the Light Table from a small copy of the photo.
    func renderTableStripThumbnail(
        source: ProxyCacheKey, image: LinearImage, options: RenderOptions, maxLongEdge: Int, crop: FrameCrop?
    ) throws -> Data {
        if tableStrip?.source != source {
            tableStrip = (source, try FilmRenderSession(pipeline: pipeline, image: image.downsampled(maxLongEdge: 320)))
        }
        let session = tableStrip!.session
        let (tex, _) = try session.renderTexture(options: options)
        return try PreviewThumbnail.jpegData(
            from: try pipeline.cropped(tex, crop: crop),
            linearColorSpace: session.colorSpace.linearCGColorSpace,
            maxLongEdge: maxLongEdge,
            context: thumbnailCIContext()
        )
    }

    /// Renders and encodes a thumbnail from a temporary session; never touches the active session or frame.
    func makeBatchThumbnail(proxy: LinearImage, options: RenderOptions, maxLongEdge: Int, crop: FrameCrop?) throws -> Data {
        let session = try FilmRenderSession(pipeline: pipeline, image: proxy)
        let (afterTex, _) = try session.renderTexture(options: options)
        return try PreviewThumbnail.jpegData(
            from: try pipeline.cropped(afterTex, crop: crop),
            linearColorSpace: session.colorSpace.linearCGColorSpace,
            maxLongEdge: maxLongEdge,
            context: thumbnailCIContext()
        )
    }

    /// The photo without the film look, brightened like the Darkroom's Before view.
    func makeUnprocessedImage(_ image: LinearImage, exposureEV: Float, crop: FrameCrop?) throws -> Data {
        let session = try FilmRenderSession(pipeline: pipeline, image: image)
        let cropped = try pipeline.cropped(session.beforeDisplayTexture, crop: crop)
        return try PreviewThumbnail.jpegData(
            from: cropped,
            linearColorSpace: session.colorSpace.linearCGColorSpace,
            maxLongEdge: max(cropped.width, cropped.height),
            exposureEV: exposureEV,
            context: thumbnailCIContext()
        )
    }

    private func thumbnailCIContext() -> CIContext {
        if let existing = thumbnailContext { return existing }
        let created = CIContext(mtlDevice: context.device)
        thumbnailContext = created
        return created
    }

    func renderProxy(frameID: UUID, options: RenderOptions) throws -> ProxyRenderPayload? {
        guard activeFrameID == frameID, let session = proxySession else { return nil }
        // The full-res developed image is only reused by an export with identical options; once the proxy
        // moves to other options, free it (up to ~680 MB) rather than hold it for a possible revert.
        developedCache.invalidateIfOptionsDiffer(from: options.forDevelop)
        let (afterTex, metrics) = try session.renderTexture(options: options)
        return ProxyRenderPayload(
            afterTex: SendableTexture(texture: afterTex),
            beforeTex: SendableTexture(texture: session.beforeDisplayTexture),
            metrics: metrics
        )
    }

    /// Film-strip thumbnail: the active frame rendered with `options` (another stock or a recipe) on a ~320 px
    /// copy of the proxy. JPEG data, or nil unless `frameID` is still the loaded frame.
    func renderStripThumbnail(frameID: UUID, options: RenderOptions, maxLongEdge: Int, crop: FrameCrop?) throws -> Data? {
        guard activeFrameID == frameID, let proxy = activeProxy else { return nil }
        let start = CFAbsoluteTimeGetCurrent()
        if stripSession == nil {
            stripSession = try FilmRenderSession(pipeline: pipeline, image: proxy.downsampled(maxLongEdge: 320))
        }
        guard let session = stripSession else { return nil }
        let (tex, _) = try session.renderTexture(options: options)
        let data = try PreviewThumbnail.jpegData(
            from: try pipeline.cropped(tex, crop: crop),
            linearColorSpace: session.colorSpace.linearCGColorSpace,
            maxLongEdge: maxLongEdge,
            context: thumbnailCIContext()
        )
        stripLog.debug("strip thumbnail \(options.stockID, privacy: .public) \(Int((CFAbsoluteTimeGetCurrent() - start) * 1000)) ms")
        return data
    }

    /// Histogram of the displayed image; nil unless `frameID` is still the loaded frame.
    func histogram(frameID: UUID, texture: SendableTexture, crop: FrameCrop?) throws -> PreviewHistogram? {
        guard activeFrameID == frameID, let session = proxySession else { return nil }
        return try PreviewHistogram.compute(
            from: try pipeline.cropped(texture.texture, crop: crop),
            linearColorSpace: session.colorSpace.linearCGColorSpace,
            context: thumbnailCIContext()
        )
    }

    func renderMicroscope(
        frameID: UUID,
        options: RenderOptions,
        centerX: Float,
        centerY: Float,
        fovMm: Float,
        outputSize: Int
    ) throws -> MicroscopeRenderPayload? {
        guard activeFrameID == frameID, let session = proxySession else { return nil }
        let (tex, metrics) = try session.renderMicroscopeTexture(
            options: options,
            centerNormX: centerX,
            centerNormY: centerY,
            fovMm: fovMm,
            outputSize: outputSize
        )
        return MicroscopeRenderPayload(texture: SendableTexture(texture: tex), metrics: metrics)
    }

    func extractMicroscope3D(
        frameID: UUID,
        options: RenderOptions,
        centerX: Float,
        centerY: Float,
        fovUm: Float
    ) throws -> Microscope3DData? {
        guard activeFrameID == frameID, let session = proxySession else { return nil }
        return try session.extractMicroscope3D(
            options: options,
            centerNormX: centerX,
            centerNormY: centerY,
            fovUm: fovUm
        )
    }

    func developFullRes(
        frameID: UUID,
        options: RenderOptions,
        cancelFlag: AtomicCancelFlag,
        onProgress: @escaping @Sendable (Float) -> Void
    ) throws -> FullDevelopPayload {
        guard activeFrameID == frameID else { throw FilmPipelineError.cancelled }
        let addonsRev = pipeline.addons.revision
        let session: FilmRenderSession
        if let existing = fullSession {
            session = existing
        } else {
            guard let img = fullImage else { throw FilmPipelineError.cancelled }
            let created = try FilmRenderSession(pipeline: pipeline, image: img)
            self.fullSession = created
            // The session has its own copy.
            self.fullImage = nil
            session = created
        }

        let (developedImage, displayTex, metrics) = try session.renderImageAndDisplayTexture(
            options: options,
            progress: onProgress,
            isCancelled: { cancelFlag.isCancelled }
        )

        self.developedCache.store(
            image: developedImage,
            frameID: frameID,
            options: options,
            addonsRevision: addonsRev
        )

        return FullDevelopPayload(
            afterTex: SendableTexture(texture: displayTex),
            beforeTex: SendableTexture(texture: session.beforeDisplayTexture),
            metrics: metrics
        )
    }
}

@MainActor
@Observable
final class DarkroomViewModel {
    nonisolated static let supportedRawExtensions: Set<String> = [
        "dng", "arw", "cr3", "cr2", "nef", "nrw", "raf", "orf", "rw2", "pef", "srw", "iiq", "3fr", "fff", "raw",
        "exr", "tif", "tiff"
    ]

    // Metal / catalog
    var metalContext: MetalContext?
    var gpuInfo: GPUInfo?
    var loadedStocks: [LoadedStock] = []
    var loadedPapers: [LoadedPrintPaper] = []
    var loadedLUTs: [LoadedLUT] = []
    var loadedRecipes: [LoadedRecipe] = []
    var addonWarnings: [AddonLoadWarning] = []

    var stocks: [FilmStockProfile] {
        loadedStocks.map(\.profile)
    }

    // Film roll & active frame
    var frames: [RollFrame] = []
    var activeFrameID: UUID?
    var isLoadingFrame: Bool = false
    /// True only while a RAW is actually being decoded for the active frame (drives the "Decoding linear RAW…" overlay).
    var isDecodingRaw: Bool = false
    var errorMessage: String?
    /// Shown in the floating capsule at the bottom of the canvas; clears itself after a few seconds.
    var statusNotice: String? {
        didSet { scheduleStatusNoticeDismiss() }
    }
    private var statusNoticeDismissTask: Task<Void, Never>?
    /// Like `statusNotice`, but stays until dismissed or until another frame's edit is applied (missing add-ons,
    /// unsupported drops / imports).
    var warningNotice: String?
    /// Settings captured by Copy Settings (grain seed is ignored on paste).
    var copiedEdit: CatalogFrameEdit?
    var copiedFromName: String?

    // Displayed textures
    var displayedAfterTexture: SendableTexture? {
        didSet { scheduleHistogramUpdate() }
    }
    /// Light Table thumbnails (Previews/<id>.jpg), loaded as they are shown.
    let thumbnails: ThumbnailStore
    let library = LibraryModel()
    let agent: AgentAccess
    let stockSettings: StockSettings
    let stockInspector = StockInspector()
    /// An agent is at work: until its session ends, nothing else may change photos, the catalog, add-ons or settings.
    var isAgentLocked: Bool { agent.session != nil }
    /// Locked either by an active agent session or while waiting for the user to confirm a catalog update.
    var isLocked: Bool { isAgentLocked || pendingCatalogUpdate != nil }
    let loupeStore = LoupeStore()
    var displayedBeforeTexture: SendableTexture?
    /// Set while the canvas still shows the photo that was open before.
    private(set) var heldCanvas: HeldCanvas?
    var showingFullRes: Bool = false
    var lastMetrics: RenderMetrics?
    var activeProxySize: (width: Int, height: Int) = (0, 0)
    var activeFullSize: (width: Int, height: Int) = (0, 0)
    var activeMetadata: RawImageMetadata = RawImageMetadata()

    // Viewport state
    var showRollSidebar: Bool = true
    static let showInspectorKey = "showInspector"
    var showInspector: Bool = (UserDefaults.standard.object(forKey: DarkroomViewModel.showInspectorKey) as? Bool) ?? true {
        didSet { UserDefaults.standard.set(showInspector, forKey: Self.showInspectorKey) }
    }
    static let showInfoOverlayKey = "showInfoOverlay"
    /// GPU / proxy / timing readout over the canvas (View → Show Render Info). Off by default.
    var showInfoOverlay: Bool = UserDefaults.standard.bool(forKey: DarkroomViewModel.showInfoOverlayKey) {
        didSet { UserDefaults.standard.set(showInfoOverlay, forKey: Self.showInfoOverlayKey) }
    }
    static let showWhiteBorderKey = "showWhiteBorder"
    /// White border around the photo on the Darkroom's canvas (B). Off by default. A change goes back to Fit.
    var showWhiteBorder: Bool = UserDefaults.standard.bool(forKey: DarkroomViewModel.showWhiteBorderKey) {
        didSet {
            UserDefaults.standard.set(showWhiteBorder, forKey: Self.showWhiteBorderKey)
            resetZoom()
        }
    }
    var showHistoryPopover: Bool = false {
        didSet { if showHistoryPopover { endCropSession(apply: true) } }
    }
    var isDropTargeted: Bool = false
    var isWindowNarrow: Bool = false
    /// Too narrow for the Darkroom's zoom slider, even with icons for tabs.
    var isWindowTight: Bool = false
    var transform: ViewportTransform = ViewportTransform()
    /// Canvas area not covered by the toolbar or panels, in points.
    var viewportSize: CGSize = CGSize(width: 900, height: 650)
    /// Screen pixels per point where the canvas is (2 on a Retina display).
    var viewportScale: CGFloat = NSScreen.main?.backingScaleFactor ?? 2
    var compareMode: CompareMode = .after
    /// Split divider position as a fraction of the photo's width.
    var splitX: Float = 0.5

    // Grain Microscope state
    var microscopeEnabled: Bool = false {
        didSet {
            if !microscopeEnabled && is3DMicroscopeOpen {
                close3DMicroscope()
            }
        }
    }
    var microscopeCenter: SIMD2<Float> = SIMD2<Float>(0.5, 0.5)
    var microscopeFovMm: Float = 0.35 {
        didSet {
            if microscopeEnabled { scheduleMicroscopeRender() }
        }
    }
    var microscopeTexture: SendableTexture?
    var microscopeMetrics: RenderMetrics?
    var isRenderingMicroscope: Bool = false

    // 3D Emulsion Cutaway Window state
    var is3DMicroscopeOpen: Bool = false
    var microscope3DFovUm: Float = 35.0 {
        didSet {
            if is3DMicroscopeOpen { scheduleMicroscope3DExtract() }
        }
    }
    var microscope3DStage: Microscope3DStage = .crystalsAndDye
    var microscope3DExplode: Float = 0.0
    var microscope3DShowRays: Bool = true
    var microscope3DShowUndeveloped: Bool = true
    var microscope3DShowLabels: Bool = true
    var microscope3DCameraPreset: Microscope3DCameraPreset = .isometric
    var microscope3DCameraPresetNonce: Int = 0
    var microscope3DData: Microscope3DData?
    /// Bumped to ask the cutaway canvas for an offscreen capture (handled by `save3DCapture`).
    var microscope3DCaptureNonce: Int = 0
    /// "Drag to orbit…" hint; hidden a few seconds after the window opens or on the first interaction.
    var cutawayHintVisible: Bool = false
    private var cutawayHintTask: Task<Void, Never>?
    var cutawayInspectorVisible: Bool = true
    var isRenderingMicroscope3D: Bool = false

    // Develop progress state
    var isDeveloping: Bool = false
    var developProgress: Float = 0.0
    var developBannerText: String = ""

    // Export state (DarkroomViewModel+Export.swift)
    var exportJob: ExportJob?
    /// How the last export ended, shown in every tab. A failure stays until it is dismissed.
    var exportNotice: String?
    var quitAfterExport: QuitAfterExport?
    @ObservationIgnored var endings = ExportEndings()
    /// Replaced in tests, which mustn't quit.
    @ObservationIgnored var takeQuitStep: @MainActor (QuitStep) -> Void = DarkroomViewModel.take

    // Batch export (BatchExport.swift)
    /// The running batch, or the last one with its results until it is set to nil. A running one stays: cancel it first.
    var batch: BatchExport? {
        didSet {
            if batch == nil, let oldValue, oldValue.isRunning { batch = oldValue }
        }
    }
    let exportTab: ExportTabModel
    /// Starts the Develop or single export that waits for the batch's running photo. Only `takeTurn` sets it.
    var waitingTurn: (@MainActor () -> Void)?

    // Proxy cache & batch preview generation
    static let proxyCacheCapacityKey = "proxyCacheCapacity"
    static let defaultProxyCacheCapacity = 24
    static let proxyCacheCapacityRange = 0...200

    /// How many photos' editing proxies stay in RAM (~22 MB each). 0 turns the cache off.
    var proxyCacheCapacity: Int = DarkroomViewModel.storedProxyCacheCapacity() {
        didSet {
            let clamped = min(max(proxyCacheCapacity, Self.proxyCacheCapacityRange.lowerBound), Self.proxyCacheCapacityRange.upperBound)
            UserDefaults.standard.set(clamped, forKey: Self.proxyCacheCapacityKey)
            if let worker {
                // Read the value when the task runs so rapid stepper changes end on the latest one.
                Task { [weak self] in
                    guard let self else { return }
                    await worker.setProxyCacheCapacity(self.clampedProxyCacheCapacity)
                }
            }
        }
    }
    /// (done, total) while a batch preview run is active; nil otherwise.
    var batchProgress: (done: Int, total: Int)?

    // Darkroom parameters
    var stockID: String = "liminal_640t" {
        didSet {
            if !suppressParameterRender { missingStockID = nil }
            if useNativeWB, let s = activeStock {
                manualKelvin = s.balancedKelvin
            }
            onParameterChanged()
        }
    }
    var readout: ReadoutMode = .scanner {
        didSet {
            if !suppressParameterRender { missingReadout = nil }
            onParameterChanged()
        }
    }
    var gauge: FilmGauge = .fullFrame35mm { didSet { onParameterChanged() } }
    var exposureEV: Float = 0.0 { didSet { onParameterChanged() } }
    var decodeMode: RawDecodeMode = .cameraWB {
        didSet {
            if !isApplyingFrameEdit, oldValue != decodeMode {
                captureActiveFrameEdit()
                if let id = activeFrameID, activeFrame?.sourceURL != nil {
                    reloadActiveFrameForDecodeChange(id)
                }
            }
        }
    }
    var highlightMode: RawHighlightMode = .reconstruct {
        didSet {
            if !isApplyingFrameEdit, oldValue != highlightMode {
                captureActiveFrameEdit()
                if let id = activeFrameID, activeFrame?.sourceURL != nil {
                    reloadActiveFrameForDecodeChange(id)
                }
            }
        }
    }
    var useNativeWB: Bool = true {
        didSet {
            if useNativeWB, let s = activeStock {
                manualKelvin = s.balancedKelvin
                manualDuv = 0.0
            }
            onParameterChanged()
        }
    }
    var manualKelvin: Float = 3200.0 {
        didSet {
            if !useNativeWB { onParameterChanged() }
        }
    }
    var manualDuv: Float = 0.0 {
        didSet {
            if !useNativeWB { onParameterChanged() }
        }
    }
    var illuminantPreset: SceneIlluminantPreset = .blackbodyDaylight { didSet { onParameterChanged() } }
    var opticalFilter: OpticalFilter = .none { didSet { onParameterChanged() } }
    /// Optical print viewing illuminant Kelvin (`nil` = paper default, Bradford-adapted to D65).
    var viewingKelvin: Float? = nil { didSet { onParameterChanged() } }
    var scanContrast: Float = 1.0 { didSet { onParameterChanged() } }
    var halationScale: Float = 1.0 { didSet { onParameterChanged() } }
    var halationModel: HalationModel = .fresnelFFT { didSet { onParameterChanged() } }
    var chiefRayTilt: Bool = false { didSet { onParameterChanged() } }
    var enableDIR: Bool = true { didSet { onParameterChanged() } }
    var developerExhaustion: Float = 0.0 { didSet { onParameterChanged() } }
    var useAutoShutter: Bool = true { didSet { onParameterChanged() } }
    /// Manual shutter time in seconds (used when `useAutoShutter == false`).
    var manualShutterSeconds: Float = 1.0 {
        didSet {
            if !useAutoShutter { onParameterChanged() }
        }
    }
    var pushPullStops: Float = 0.0 { didSet { onParameterChanged() } }
    var scannerProfile: ScannerProfile = .statusM { didSet { onParameterChanged() } }
    var lutInputSpace: CubeLUTInputSpace = .srgb { didSet { onParameterChanged() } }
    var callierSpecularity: Float = 0.0 { didSet { onParameterChanged() } }
    var enlargerMtfSigmaMm: Float = 0.0 { didSet { onParameterChanged() } }
    var enlargerFlare: Float = 0.0 { didSet { onParameterChanged() } }
    /// About the preview only: no part of the photo's edit, and Develop and Export don't look at it.
    var previewGrainMode: GrainMode = .fast {
        didSet {
            guard previewGrainMode != oldValue else { return }
            suppressEditCapture = true
            onParameterChanged()
            suppressEditCapture = false
        }
    }
    var grainScale: Float = 1.0 { didSet { onParameterChanged() } }
    var microDirStrength: Float = 0.0 { didSet { onParameterChanged() } }
    var seed: UInt32 = 42 { didSet { onParameterChanged() } }

    /// The open crop session (crop mode), if any. See `DarkroomViewModel+Crop.swift`.
    var cropSession: CropSession?

    /// Crop, 90° turns and tilt of the active photo; nil = the whole frame. Part of the photo's edit, not of its look: the
    /// film is developed on the whole frame, so changing the crop moves no film setting and needs no render.
    var crop: FrameCrop? = nil {
        didSet {
            guard crop != oldValue, !suppressParameterRender else { return }
            if !suppressEditCapture { captureActiveFrameEdit() }
            refreshAfterCropChange()
        }
    }

    // Internal worker & single-flight coalescing
    var worker: RenderWorker?
    let decoder = RawDecodeQueue()
    private var locateInvalidationTask: Task<Void, Never>?
    /// The decode the open photo is waiting for.
    private var loadDecodeTask: Task<DecodedFrame, Error>?
    /// The open photo's file when it was last loaded, or failed to load.
    private(set) var loadedStamp: FileStamp?
    // Preview queue (DarkroomViewModel+Previews.swift)
    var previewTask: Task<Void, Never>?
    var previewQueue: [UUID] = []
    var queuedPreviews: Set<UUID> = []
    /// Photos whose file couldn't be decoded in this session; not retried until relaunch or Locate.
    var previewFailures: Set<UUID> = []
    /// Set by Cancel: cells scrolling into view no longer start previews until more are asked for.
    var previewsPaused = false
    var sweepTask: Task<Void, Never>?
    var pendingLaunchURLs: [URL] = []
    /// Imports whose files are still being read, and Lightroom marks being looked up: they change photos when they are done.
    @ObservationIgnored var filesBeingAdded = 0
    private var suppressParameterRender: Bool = false
    /// True while a stored frame edit is being assigned: decode/highlight didSets must not reload or capture.
    private var isApplyingFrameEdit: Bool = false
    /// True while edits are changed by add-on fallback coercion, which is not a user edit.
    private var suppressEditCapture: Bool = false
    /// The open photo's saved film and readout when their add-on isn't installed: `stockID` and `readout` are stand-ins then,
    /// and the photo's edit keeps these until the user chooses another.
    private var missingStockID: String?
    private var missingReadout: ReadoutMode?
    /// The film the open photo had when it was opened, even if it isn't installed.
    private(set) var openedStockID: String?
    let catalogStore = CatalogStore(directory: CatalogStore.defaultDirectory())
    let gridSources = GridSourceStore(directory: DarkroomViewModel.gridSourceDirectory())
    /// Encodes and writes the catalog off the main thread, one save at a time.
    private let catalogSaveQueue = DispatchQueue(label: "app.latent.catalog-save", qos: .utility)
    /// The catalog on disk belongs to a newer Latent, is in use by another running copy or can't be read now: never write it.
    private var catalogIsReadOnly = false
    /// Set when the catalog on disk is from an older schema version and waits for the user to confirm updating it.
    private(set) var pendingCatalogUpdate: CatalogUpdate?
    /// Error from the last failed catalog update attempt, shown on the update screen.
    var catalogUpdateError: String?
    /// Why changes aren't being saved, for as long as that is so. Shown in every tab.
    private(set) var unsavedReason: String?
    /// False when the catalog wasn't loaded completely: its photos' thumbnails and copies are kept.
    private(set) var canPrunePhotoFiles = false
    private var catalogSaveTask: Task<Void, Never>?
    /// What the last save on quit wrote, or tried to.
    @ObservationIgnored private var catalogAtQuit: LatentCatalog?
    private var thumbnailTask: Task<Void, Never>?
    /// The open photo, while its thumbnail is waiting for an update.
    private var outdatedThumbnailID: UUID?
    /// Photos that were left before their thumbnail was updated. It is made once the next photo is loaded.
    private var leftPreviewIDs: [UUID] = []
    /// Coalesces a burst of edits (arrow keys on a slider) into one history step: fires 0.5 s after the last change.
    private var historyCommitTask: Task<Void, Never>?
    /// An inspector slider is being dragged: its history step waits for the mouse to be released, however long it rests.
    private var isDraggingSlider = false
    /// Frame whose live edit has changed since its last recorded history step.
    private var historyPendingFrameID: UUID?
    /// Label for the next capture, set by explicit actions (recipe, as-shot WB) so they record their own step.
    var pendingExplicitHistoryLabel: String?
    /// Active frame ID from the loaded catalog, kept until the first frame selection so an early quit doesn't lose it.
    var restoredActiveFrameID: UUID?
    /// What went wrong when the catalog was loaded. Stays until it is dismissed, unlike `errorMessage`, which opening a photo clears.
    var catalogWarning: String?
    private var isLoadingLoopActive: Bool = false
    private var pendingLoadFrameID: UUID?
    private var loadGeneration: UInt64 = 0
    private var isRenderingProxy: Bool = false
    private var pendingProxyRender: Bool = false
    private var isMicroscopeInFlight: Bool = false
    private var pendingMicroscopeRender: Bool = false
    private var isMicroscope3DInFlight: Bool = false
    private var pendingMicroscope3DExtract: Bool = false
    private var microscope3DWindowController: Microscope3DWindowController?
    private var activeCancelFlag: AtomicCancelFlag?
    /// What the running develop was started with.
    private var runningDevelopOptions: RenderOptions?
    private var activeJobToken: UUID?

    private static func storedProxyCacheCapacity() -> Int {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: proxyCacheCapacityKey) != nil else { return defaultProxyCacheCapacity }
        return min(max(defaults.integer(forKey: proxyCacheCapacityKey), proxyCacheCapacityRange.lowerBound), proxyCacheCapacityRange.upperBound)
    }

    private var clampedProxyCacheCapacity: Int {
        min(max(proxyCacheCapacity, Self.proxyCacheCapacityRange.lowerBound), Self.proxyCacheCapacityRange.upperBound)
    }

    init(exportTabDefaults: UserDefaults = .standard) {
        exportTab = ExportTabModel(defaults: exportTabDefaults)
        agent = AgentAccess(defaults: exportTabDefaults)
        stockSettings = StockSettings(defaults: exportTabDefaults)
        thumbnails = ThumbnailStore(store: catalogStore)
        library.model = self
        exportTab.model = self
        agent.model = self
        stockInspector.model = self
        reloadAddons(triggerRender: false)
        if let initial = stocks.first(where: { $0.id == defaultStockID }) {
            self.stockID = initial.id
            self.manualKelvin = initial.balancedKelvin
        }

        prepareCatalog()

        Task {
            await bootstrapEngine()
        }
    }

    // MARK: - Catalog

    private func prepareCatalog() {
        let reserved = catalogStore.reserve()
        if reserved, let pending = catalogStore.pendingUpdate() {
            pendingCatalogUpdate = pending
            catalogIsReadOnly = true
            return
        }
        let result = reserved ? catalogStore.load() : catalogStore.loadReadOnly()
        applyLoadedCatalog(result)
    }

    private func applyLoadedCatalog(_ result: CatalogLoadResult) {
        catalogIsReadOnly = result.isReadOnly
        canPrunePhotoFiles = catalogStore.canPrune(after: result)
        var refreshedAny = false
        for entry in result.catalog.frames {
            var frame = RollFrame(
                id: entry.id,
                name: entry.name,
                sourceURL: URL(fileURLWithPath: entry.file.path),
                bracketURLs: entry.brackets?.map { URL(fileURLWithPath: $0.path) },
                fullWidth: entry.fullWidth,
                fullHeight: entry.fullHeight,
                addedAt: entry.addedAt,
                fileRef: entry.file,
                bracketRefs: entry.brackets,
                edit: entry.edit,
                flag: entry.flag,
                rating: entry.rating ?? 0,
                comment: entry.comment,
                importID: entry.importID,
                capture: entry.capture,
                previewKey: entry.previewKey,
                agentMayEdit: entry.agentMayEdit == true,
                agentEdit: entry.agentEdit
            )
            if var history = entry.history {
                if let edit = entry.edit {
                    // A crash between saves can leave the live edit ahead of the history.
                    if history.record(edit, label: "Recovered") { refreshedAny = true }
                } else {
                    frame.edit = history.current
                }
                frame.history = history
            }
            frames.append(frame)
        }
        thumbnails.scan(keeping: canPrunePhotoFiles ? Set(frames.map(\.id)) : nil, readOnly: result.isReadOnly)
        library.rolls = result.catalog.rolls
        restoredActiveFrameID = result.catalog.activeFrameID
        if result.isReadOnly {
            unsavedReason = result.warning
        } else {
            catalogWarning = result.warning
        }
        if refreshedAny {
            scheduleCatalogSave()
        }
        library.refresh()
        if let id = restoredActiveFrameID ?? library.ids.first { library.select([id], focus: id) }
    }

    @discardableResult func confirmCatalogUpdate() -> Bool {
        guard let pending = pendingCatalogUpdate else { return false }
        catalogUpdateError = nil
        do {
            let result = try catalogStore.update(from: pending)
            pendingCatalogUpdate = nil
            applyLoadedCatalog(result)
            if worker != nil { finishEngineStartup() }
            return true
        } catch {
            catalogUpdateError = error.localizedDescription
            catalogIsReadOnly = true
            return false
        }
    }

    /// Saves within a second. Later changes join the pending save instead of postponing it, so a long run of small changes
    /// (previews building, culling) still reaches the disk.
    func scheduleCatalogSave() {
        guard pendingCatalogUpdate == nil else { return }
        library.scheduleRefresh()
        guard catalogSaveTask == nil else { return }
        catalogSaveTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            self?.saveCatalog(wait: false)
        }
    }

    /// Rebuilds the active frame's Light Table thumbnail 1 s after the last change that affects its look.
    private func scheduleThumbnailUpdate() {
        thumbnailTask?.cancel()
        guard let frameID = activeFrameID else { return }
        outdatedThumbnailID = frameID
        thumbnailTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            self?.outdatedThumbnailID = nil
            self?.requestPreviews([frameID])
        }
    }

    private func requestLeftPreviews() {
        requestPreviews(leftPreviewIDs)
        leftPreviewIDs.removeAll()
    }

    /// Saves and waits for the file to be written (on quit). Returns why that failed.
    @discardableResult func saveCatalogNow() -> String? {
        guard pendingCatalogUpdate == nil else { return nil }
        // Quitting applies an open crop; the periodic saves must not end a session.
        endCropSession(apply: true)
        let failure = saveCatalog(wait: true)
        catalogAtQuit = currentCatalog()
        return failure
    }

    /// The last resort when the app ends: saves only what has changed since `shouldTerminate` saved, and doesn't try again
    /// what the user chose to give up.
    func saveCatalogIfChangedSinceQuitting() {
        guard pendingCatalogUpdate == nil else { return }
        endCropSession(apply: true)
        commitPendingHistory()
        library.commitComment()
        if currentCatalog() != catalogAtQuit { saveCatalogNow() }
    }

    @discardableResult private func saveCatalog(wait: Bool) -> String? {
        // Only on quit: a periodic save in the middle of a slider drag must not split it into several history steps, nor
        // may it end the typing of a comment.
        // An edit saved ahead of its history is put right by `applyLoadedCatalog`.
        if wait {
            commitPendingHistory()
            library.commitComment()
        }
        catalogSaveTask?.cancel()
        catalogSaveTask = nil
        guard pendingCatalogUpdate == nil, !catalogIsReadOnly else { return nil }
        let catalog = currentCatalog()
        let store = catalogStore
        let write: @Sendable () -> String? = { [weak self] in
            var failure: String?
            do { try store.save(catalog) } catch { failure = error.localizedDescription }
            let reason = failure.map { "Changes are not being saved: \($0)" }
            Task { @MainActor in self?.unsavedReason = reason }
            return failure
        }
        if wait { return catalogSaveQueue.sync(execute: write) }
        catalogSaveQueue.async { _ = write() }
        return nil
    }

    private func currentCatalog() -> LatentCatalog {
        let persisted: [CatalogFrame] = frames.compactMap { frame in
            guard frame.sourceURL != nil, let fileRef = frame.fileRef else { return nil }
            return CatalogFrame(
                id: frame.id,
                name: frame.name,
                file: fileRef,
                brackets: frame.bracketRefs,
                addedAt: frame.addedAt,
                fullWidth: frame.fullWidth,
                fullHeight: frame.fullHeight,
                edit: frame.edit,
                history: frame.history,
                flag: frame.flag,
                rating: frame.rating > 0 ? frame.rating : nil,
                comment: frame.comment,
                importID: frame.importID,
                capture: frame.capture,
                previewKey: frame.previewKey,
                agentMayEdit: frame.agentMayEdit ? true : nil,
                agentEdit: frame.agentEdit
            )
        }
        let activeID = (activeFrameID ?? restoredActiveFrameID).flatMap { id in
            persisted.contains(where: { $0.id == id }) ? id : nil
        }
        return LatentCatalog(activeFrameID: activeID, frames: persisted, rolls: library.rolls)
    }

    private func captureActiveFrameEdit(label: String? = nil) {
        if isLocked { return }
        guard let id = activeFrameID, let idx = frames.firstIndex(where: { $0.id == id }) else { return }
        let explicitLabel = label ?? pendingExplicitHistoryLabel
        pendingExplicitHistoryLabel = nil
        // Earlier unrelated edits become their own step before this change lands in `edit`.
        if explicitLabel != nil || (historyPendingFrameID != nil && historyPendingFrameID != id) {
            commitPendingHistory()
        }
        ensureHistory(at: idx)
        let newEdit = currentFrameEdit()
        frames[idx].edit = newEdit
        outdatedThumbnailID = id
        if let explicitLabel {
            if frames[idx].history?.record(newEdit, label: explicitLabel) == true {
                scheduleCatalogSave()
            }
        } else {
            historyPendingFrameID = id
            historyCommitTask?.cancel()
            guard !isDraggingSlider else { return scheduleCatalogSave() }
            historyCommitTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    return
                }
                self?.commitPendingHistory()
            }
        }
        scheduleCatalogSave()
    }

    /// A drag on an inspector slider that changes the photo starts or ends. It is one history step of its own.
    func sliderDragChanged(_ dragging: Bool) {
        commitPendingHistory()
        isDraggingSlider = dragging
    }

    /// First change on a frame: the state before it becomes the history baseline ("Import" = defaults when the
    /// frame was never edited, else "Previous Edits").
    func ensureHistory(at idx: Int) {
        guard frames[idx].history == nil else { return }
        frames[idx].history = frames[idx].edit == nil
            ? EditHistory(baseline: defaultFrameEdit(), label: "Import")
            : EditHistory(baseline: frames[idx].edit!, label: "Previous Edits")
    }

    // MARK: - Copy / Paste / Reset Settings

    var canPasteSettings: Bool { copiedEdit != nil && activeFrameID != nil }

    func copySettings(from frameID: UUID? = nil) {
        guard let id = frameID ?? activeFrameID, let idx = frames.firstIndex(where: { $0.id == id }) else { return }
        if id == activeFrameID {
            commitPendingHistory()
            copiedEdit = currentFrameEdit()
        } else {
            copiedEdit = frames[idx].edit ?? defaultFrameEdit()
        }
        copiedFromName = frames[idx].name
        statusNotice = "Copied settings from \(frames[idx].name)."
    }

    func pasteSettings(to frameID: UUID? = nil) {
        if isLocked { return }
        guard let copiedEdit, let id = frameID ?? activeFrameID,
              let idx = frames.firstIndex(where: { $0.id == id }) else { return }
        if id == activeFrameID { endCropSession(apply: true) }
        commitPendingHistory()
        let target = frames[idx].edit ?? (id == activeFrameID ? currentFrameEdit() : nil)
        applyEditAsStep(
            copiedEdit.pasted(onto: target), to: id, label: "Paste Settings",
            notice: "Pasted settings onto \(frames[idx].name)."
        )
    }

    func resetSettings(for frameID: UUID? = nil) {
        if isLocked { return }
        guard let id = frameID ?? activeFrameID, let idx = frames.firstIndex(where: { $0.id == id }) else { return }
        if id == activeFrameID { endCropSession(apply: true) }
        applyEditAsStep(
            defaultFrameEdit(), to: id, label: "Reset Settings",
            notice: "Reset \(frames[idx].name) to default settings."
        )
    }

    /// Makes `edit` the frame's edit as exactly one explicit history step.
    private func applyEditAsStep(_ edit: CatalogFrameEdit, to frameID: UUID, label: String, notice: String) {
        if isLocked { return }
        commitPendingHistory()
        guard let idx = frames.firstIndex(where: { $0.id == frameID }) else { return }
        guard frameID == activeFrameID else {
            ensureHistory(at: idx)
            frames[idx].edit = edit
            frames[idx].history?.record(edit, label: label)
            scheduleCatalogSave()
            requestPreviews([frameID])
            statusNotice = notice
            return
        }
        // A crop moves no film setting: whatever is on screen, including a full-resolution develop, stays.
        let cropOnly = changesOnlyCrop(to: edit)
        let oldDecode = decodeMode
        let oldHighlight = highlightMode
        statusNotice = nil
        applyFrameEdit(edit)
        let addonNotice = statusNotice
        // Records one step from the live values.
        captureActiveFrameEdit(label: label)
        let modesChanged = oldDecode != decodeMode || oldHighlight != highlightMode
        if cropOnly {
            refreshAfterCropChange()
        } else if modesChanged, frames[idx].sourceURL != nil, !frames[idx].isOffline {
            // applyFrameEdit suppresses the decode/highlight didSet reload, so do it here.
            reloadActiveFrameForDecodeChange(frameID)
        } else if !frames[idx].isOffline {
            suppressEditCapture = true
            onParameterChanged()
            suppressEditCapture = false
        }
        keepMicroscopeInsideCrop()
        statusNotice = addonNotice ?? notice
    }

    /// True when `edit` differs from the live edit in the crop only.
    private func changesOnlyCrop(to edit: CatalogFrameEdit) -> Bool {
        var live = currentFrameEdit()
        live.crop = edit.crop
        return live == edit
    }

    /// Records the pending (debounced) edit of its frame as a history step. Safe to call when nothing is pending.
    func commitPendingHistory() {
        historyCommitTask?.cancel()
        historyCommitTask = nil
        guard let id = historyPendingFrameID else { return }
        historyPendingFrameID = nil
        guard let idx = frames.firstIndex(where: { $0.id == id }),
              let edit = frames[idx].edit,
              var history = frames[idx].history else { return }
        let label = HistoryLabel.describe(from: history.current, to: edit)
        if history.record(edit, label: label) {
            frames[idx].history = history
            scheduleCatalogSave()
        }
    }

    // MARK: - Undo / Redo

    /// Edit and label of an uncommitted change on the active frame, if any.
    private var pendingHistoryChange: (edit: CatalogFrameEdit, label: String)? {
        guard let id = activeFrameID, historyPendingFrameID == id,
              let frame = activeFrame, let edit = frame.edit, let history = frame.history,
              edit != history.current else { return nil }
        return (edit, HistoryLabel.describe(from: history.current, to: edit))
    }

    var canUndo: Bool {
        pendingHistoryChange != nil || activeFrame?.history?.canUndo == true
    }

    var canRedo: Bool {
        pendingHistoryChange == nil && activeFrame?.history?.canRedo == true
    }

    var undoMenuTitle: String {
        if let pending = pendingHistoryChange { return "Undo \(pending.label)" }
        if let label = activeFrame?.history?.undoLabel { return "Undo \(label)" }
        return "Undo"
    }

    var redoMenuTitle: String {
        if pendingHistoryChange == nil, let label = activeFrame?.history?.redoLabel { return "Redo \(label)" }
        return "Redo"
    }

    /// Steps of the active frame's history, oldest first (`steps[0]` is the baseline).
    var activeHistorySteps: [HistoryStep] { activeFrame?.history?.steps ?? [] }
    var activeHistoryCursor: Int { activeFrame?.history?.cursor ?? 0 }

    func undo() {
        if isLocked { return }
        guard let idx = historyFrameIndexAfterCommit(),
              var history = frames[idx].history, let label = history.undoLabel,
              let edit = history.undo() else { return }
        frames[idx].history = history
        restoreHistoryEdit(edit, notice: "Undo: \(label)")
    }

    func redo() {
        if isLocked { return }
        guard let idx = historyFrameIndexAfterCommit(),
              var history = frames[idx].history, let label = history.redoLabel,
              let edit = history.redo() else { return }
        frames[idx].history = history
        restoreHistoryEdit(edit, notice: "Redo: \(label)")
    }

    func jumpToHistoryStep(_ index: Int) {
        if isLocked { return }
        guard let idx = historyFrameIndexAfterCommit(),
              var history = frames[idx].history, history.steps.indices.contains(index),
              let edit = history.jump(to: index) else { return }
        let label = history.steps[index].label
        frames[idx].history = history
        restoreHistoryEdit(edit, notice: "History: \(label)")
    }

    private func historyFrameIndexAfterCommit() -> Int? {
        endCropSession(apply: true)
        commitPendingHistory()
        guard let id = activeFrameID else { return nil }
        return frames.firstIndex(where: { $0.id == id })
    }

    /// Makes `edit` the active frame's live edit without recording a new history step.
    private func restoreHistoryEdit(_ edit: CatalogFrameEdit, notice: String) {
        guard let id = activeFrameID, let idx = frames.firstIndex(where: { $0.id == id }) else { return }
        let cropOnly = changesOnlyCrop(to: edit)
        let oldDecode = decodeMode
        let oldHighlight = highlightMode
        frames[idx].edit = edit
        statusNotice = nil
        applyFrameEdit(edit)
        let addonNotice = statusNotice
        outdatedThumbnailID = id
        let modesChanged = oldDecode != edit.decodeMode || oldHighlight != edit.highlightMode
        if cropOnly {
            // Only the uniforms move; the histogram, strip and thumbnail still follow.
            if !frames[idx].isOffline { refreshAfterCropChange() }
        } else if modesChanged, frames[idx].sourceURL != nil, !frames[idx].isOffline {
            // applyFrameEdit suppresses the decode/highlight didSet reload, so do it here.
            reloadActiveFrameForDecodeChange(id)
        } else if !frames[idx].isOffline {
            suppressEditCapture = true
            onParameterChanged()
            suppressEditCapture = false
        }
        keepMicroscopeInsideCrop()
        statusNotice = addonNotice ?? notice
        scheduleCatalogSave()
    }

    func currentFrameEdit() -> CatalogFrameEdit {
        CatalogFrameEdit(
            settings: captureRecipe(id: "frame-edit", name: "Frame Edit", author: nil),
            decodeMode: decodeMode,
            highlightMode: highlightMode,
            crop: crop
        )
    }

    /// Reproduces the parameter values of a fresh launch (see `init` and the property initial values).
    func defaultFrameEdit() -> CatalogFrameEdit {
        CatalogFrameEdit(
            settings: DarkroomRecipe(id: "frame-edit", name: "Frame Edit", stockID: defaultStockID, seed: 42),
            decodeMode: .cameraWB,
            highlightMode: .reconstruct
        )
    }

    /// The default film is another one now. The open photo gets it if it has no edit, and still has none afterwards.
    func followDefaultStock() {
        guard activeFrame?.edit == nil, stockID != defaultStockID else { return }
        suppressEditCapture = true
        stockID = defaultStockID
        suppressEditCapture = false
        openedStockID = stockID
    }

    private func applyFrameEdit(_ edit: CatalogFrameEdit) {
        warningNotice = nil
        isApplyingFrameEdit = true
        decodeMode = edit.decodeMode
        highlightMode = edit.highlightMode
        isApplyingFrameEdit = false

        let wasSuppressed = suppressParameterRender
        suppressParameterRender = true
        crop = edit.crop
        assignParameters(from: edit.settings)
        let missing = missingAddonDescriptions(for: edit.settings)
        if coerceMissingAddons() {
            warningNotice = "Frame uses \(missing.joined(separator: " and ")), which \(missing.count == 1 ? "is" : "are") not installed — showing a stand-in. The photo keeps its saved look until you choose another film or readout."
        }
        suppressParameterRender = wasSuppressed
    }

    func missingAddonDescriptions(for recipe: DarkroomRecipe) -> [String] {
        var missing: [String] = []
        if !stocks.contains(where: { $0.id == recipe.stockID }) {
            missing.append("stock '\(recipe.stockID)'")
        }
        switch recipe.readout {
        case let .print(paperID) where !loadedPapers.contains(where: { $0.profile.id == paperID }):
            missing.append("print paper '\(paperID)'")
        case let .lut(lutID) where !loadedLUTs.contains(where: { $0.lut.id == lutID }):
            missing.append("3D LUT '\(lutID)'")
        default:
            break
        }
        return missing
    }

    func reloadAddons(triggerRender: Bool = true) {
        if isLocked { return }
        AddonLibrary.shared.reload()
        // A reloaded file may keep its id but change its contents: re-render every strip thumbnail.
        stripRenderedFor.removeAll()
        self.loadedStocks = AddonLibrary.shared.loadedStocks
        self.loadedPapers = AddonLibrary.shared.loadedPrintPapers
        self.loadedLUTs = AddonLibrary.shared.loadedLUTs
        self.loadedRecipes = AddonLibrary.shared.loadedRecipes
        stockInspector.handleAddonsReloaded()
        // Photos whose film was missing show fallback thumbnails until it is installed.
        startLibrarySweep()
        self.addonWarnings = AddonLibrary.shared.loadWarnings
        // The default film was removed, or is back.
        followDefaultStock()

        let missingBefore = missingAddonCount
        suppressParameterRender = true
        let coerced = coerceMissingAddons()
        suppressParameterRender = false

        // An add-on of the open photo's look was removed, or one it was missing is back: show the saved look as well as possible.
        let edit = currentFrameEdit()
        if activeFrameID != nil, coerced || missingAddonDescriptions(for: edit.settings).count < missingBefore {
            applyFrameEdit(edit)
        }

        if triggerRender, activeFrameID != nil {
            suppressEditCapture = true
            onParameterChanged()
            suppressEditCapture = false
        }
    }

    /// How many add-ons of the open photo's look are replaced by a stand-in.
    private var missingAddonCount: Int { (missingStockID == nil ? 0 : 1) + (missingReadout == nil ? 0 : 1) }

    /// Falls back to an installed stock / scanner readout when the current ones are no longer installed.
    /// Returns true if anything was changed. Callers are responsible for suppressing parameter renders.
    private func coerceMissingAddons() -> Bool {
        var changed = false
        if !stocks.contains(where: { $0.id == stockID }), let fallback = stocks.first {
            missingStockID = missingStockID ?? stockID
            stockID = fallback.id
            if useNativeWB {
                manualKelvin = fallback.balancedKelvin
            }
            changed = true
        }
        switch readout {
        case let .print(paperID):
            if !loadedPapers.contains(where: { $0.profile.id == paperID }) {
                missingReadout = missingReadout ?? readout
                readout = .scanner
                changed = true
            }
        case let .lut(lutID):
            if !loadedLUTs.contains(where: { $0.lut.id == lutID }) {
                missingReadout = missingReadout ?? readout
                readout = .scanner
                changed = true
            }
        case .scanner, .negative:
            break
        }
        return changed
    }

    func presentImportAddonPanel() {
        if isLocked { return }
        let panel = NSOpenPanel()
        panel.title = "Import Latent Add-on or Pack Folder"
        panel.message = "Select a pack folder or add-on files (.latentstock, .latentpaper, .cube, .latentrecipe, .json)."
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        let types = AddonLibrary.supportedAddonExtensions.compactMap { UTType(filenameExtension: $0) }
        if !types.isEmpty {
            panel.allowedContentTypes = types + [.folder]
        }
        if panel.runModal() == .OK {
            importAddons(urls: panel.urls)
        }
    }

    /// One film, paper, LUT or recipe imported on its own is applied to the open photo; a pack or folder only installs.
    /// `mayApply` is false when the files were found next to something else that was added.
    func importAddons(urls: [URL], mayApply: Bool = true) {
        if isLocked { return }
        let expanded = AddonLibrary.expandAddonFiles(from: urls)
        guard !expanded.isEmpty else {
            warningNotice = "No supported add-on files found (.latentstock, .latentpaper, .cube, .latentrecipe)."
            return
        }

        var stockCount = 0
        var paperCount = 0
        var lutCount = 0
        var recipeCount = 0
        var lastSingleDescription: String?
        var firstError: String?
        var stockToSelect: String?
        var readoutToSelect: ReadoutMode?
        var recipeToApply: DarkroomRecipe?
        var outcomes: [AddonImportOutcome] = []
        var replacesOpenLook = false

        for url in expanded {
            do {
                // One registry reload for the whole batch happens in reloadAddons() below.
                let (imported, outcome) = try AddonLibrary.shared.importAddonWithOutcome(from: url, reloadAfter: false)
                outcomes.append(outcome)
                switch imported {
                case let .stock(profile, _):
                    stockCount += 1
                    lastSingleDescription = "Stock '\(profile.name)'"
                    stockToSelect = profile.id
                    if stockID == profile.id { replacesOpenLook = true }
                    // Off from before it was removed.
                    if case .added = outcome { setStock(profile.id, enabled: true) }
                case let .paper(profile, _):
                    paperCount += 1
                    lastSingleDescription = "Paper '\(profile.name)'"
                    readoutToSelect = .print(paperID: profile.id)
                    if readout == readoutToSelect { replacesOpenLook = true }
                case let .lut(lut, _):
                    lutCount += 1
                    lastSingleDescription = "LUT '\(lut.title)'"
                    readoutToSelect = .lut(id: lut.id)
                    if readout == readoutToSelect { replacesOpenLook = true }
                case let .recipe(recipe, _):
                    recipeCount += 1
                    lastSingleDescription = "Recipe '\(recipe.name)'"
                    recipeToApply = recipe
                }
            } catch {
                if firstError == nil {
                    firstError = "\(url.lastPathComponent): \(error.localizedDescription)"
                }
            }
        }

        let missingBefore = missingAddonCount
        reloadAddons(triggerRender: false)
        let repaired = missingAddonCount < missingBefore

        // On the Light Table nothing is open for editing; the new films are in the strip.
        if mayApply, urls.count == 1, expanded == urls, !repaired, library.tab == .darkroom {
            if let recipe = recipeToApply { applyRecipe(recipe) }
            if let sid = stockToSelect { stockID = sid }
            if let r = readoutToSelect { readout = r }
        }
        if repaired || replacesOpenLook {
            suppressEditCapture = true
            onParameterChanged()
            suppressEditCapture = false
        }

        if let err = firstError {
            errorMessage = "Add-on import warning — \(err)"
        }
        let total = stockCount + paperCount + lutCount + recipeCount
        if total == 1, let desc = lastSingleDescription {
            switch outcomes.first {
            case .replaced: statusNotice = "Replaced \(desc)."
            case .unchanged: statusNotice = "\(desc) is already installed."
            case .renamed: statusNotice = "Imported \(desc) next to a different LUT with the same file name."
            default: statusNotice = "Imported \(desc)."
            }
        } else if total > 1 {
            var parts: [String] = []
            if stockCount > 0 { parts.append("\(stockCount) stock(s)") }
            if paperCount > 0 { parts.append("\(paperCount) paper(s)") }
            if lutCount > 0 { parts.append("\(lutCount) LUT(s)") }
            if recipeCount > 0 { parts.append("\(recipeCount) recipe(s)") }
            let counts: [(AddonImportOutcome, String)] = [
                (.replaced, "replaced"), (.unchanged, "already installed"), (.renamed, "next to a different LUT with the same file name"),
            ]
            let notes = counts.compactMap { outcome, text -> String? in
                let n = outcomes.count { $0 == outcome }
                return n == 0 ? nil : "\(n) \(text)"
            }
            statusNotice = "Imported \(parts.joined(separator: ", "))\(notes.isEmpty ? "" : " (\(notes.joined(separator: ", ")))")."
        }
        // Only the Darkroom shows `statusNotice`.
        if total > 0, library.tab != .darkroom, let notice = statusNotice { library.show(notice) }
    }

    func openAddonsFolder() {
        do {
            try AddonLibrary.shared.ensureDirectoriesExist()
            NSWorkspace.shared.open(AddonLibrary.shared.userAddonsRoot)
        } catch {
            errorMessage = "Could not open Add-ons folder: \(error.localizedDescription)"
        }
    }

    func applyRecipe(_ recipe: DarkroomRecipe) {
        if isLocked { return }
        endCropSession(apply: true)
        guard stocks.contains(where: { $0.id == recipe.stockID }) else {
            errorMessage = "Recipe '\(recipe.name)' requires stock '\(recipe.stockID)', which is not installed."
            return
        }
        switch recipe.readout {
        case let .print(paperID) where !loadedPapers.contains(where: { $0.profile.id == paperID }):
            errorMessage = "Recipe '\(recipe.name)' requires print paper '\(paperID)', which is not installed."
            return
        case let .lut(lutID) where !loadedLUTs.contains(where: { $0.lut.id == lutID }):
            errorMessage = "Recipe '\(recipe.name)' requires 3D LUT '\(lutID)', which is not installed."
            return
        default:
            break
        }

        suppressParameterRender = true
        assignParameters(from: recipe)
        suppressParameterRender = false

        errorMessage = nil
        pendingExplicitHistoryLabel = "Recipe: \(recipe.name)"
        onParameterChanged()
        pendingExplicitHistoryLabel = nil
        statusNotice = "Applied recipe '\(recipe.name)'."
    }

    /// Assigns every darkroom parameter from `recipe`. The caller suppresses parameter renders.
    /// `stockID` must be assigned before the white-balance fields (its didSet resets `manualKelvin`).
    private func assignParameters(from recipe: DarkroomRecipe) {
        missingStockID = nil
        missingReadout = nil
        stockID = recipe.stockID
        readout = recipe.readout
        gauge = recipe.gauge
        exposureEV = recipe.exposureEV
        if let wb = recipe.whiteBalanceKelvin {
            useNativeWB = false
            manualKelvin = wb
            manualDuv = recipe.whiteBalanceDuv ?? 0.0
        } else {
            useNativeWB = true
            manualDuv = 0.0
            if let s = activeStock {
                manualKelvin = s.balancedKelvin
            }
        }
        illuminantPreset = recipe.illuminantPreset ?? .blackbodyDaylight
        opticalFilter = recipe.opticalFilter ?? .none
        viewingKelvin = recipe.viewingKelvin
        scanContrast = recipe.scanContrast
        halationScale = recipe.halationScale
        halationModel = recipe.halationModel ?? .fresnelFFT
        chiefRayTilt = recipe.chiefRayTilt ?? false
        enableDIR = recipe.enableDIR
        developerExhaustion = recipe.developerExhaustion ?? 0.0
        if let sh = recipe.shutterSeconds {
            useAutoShutter = false
            manualShutterSeconds = sh
        } else {
            useAutoShutter = true
        }
        pushPullStops = recipe.pushPullStops ?? 0.0
        scannerProfile = recipe.scannerProfile ?? .statusM
        lutInputSpace = recipe.lutInputSpace ?? .srgb
        callierSpecularity = recipe.callierSpecularity ?? 0.0
        enlargerMtfSigmaMm = recipe.enlargerMtfSigmaMm ?? 0.0
        enlargerFlare = recipe.enlargerFlare ?? 0.0
        grainScale = recipe.grainScale
        microDirStrength = recipe.microDirStrength ?? 0.0
        if let s = recipe.seed {
            seed = s
        }
    }

    func presentSaveRecipePanel() {
        if isLocked { return }
        do {
            try AddonLibrary.shared.ensureDirectoriesExist()
        } catch {
            errorMessage = "Could not prepare Recipes folder: \(error.localizedDescription)"
            return
        }

        let panel = Self.addonSavePanel(title: "Save Darkroom Recipe", fileName: suggestedRecipeFileName)
        panel.directoryURL = AddonLibrary.shared.recipesDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        saveRecipe(to: url)
    }

    static func addonSavePanel(title: String, fileName: String) -> NSSavePanel {
        let panel = NSSavePanel()
        panel.title = title
        // The type before the name. macOS doesn't know our endings, and adds one to a name that is already there, even if it has it.
        if let type = UTType(filenameExtension: (fileName as NSString).pathExtension) {
            panel.allowedContentTypes = [type]
        }
        panel.nameFieldStringValue = fileName
        return panel
    }

    var suggestedRecipeFileName: String { "\(missingStockID ?? stockID)_recipe.latentrecipe" }

    func saveRecipe(to url: URL) {
        if isLocked { return }
        let stem = url.deletingPathExtension().lastPathComponent
        let hasIDCharacters = stem.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        let recipeID = hasIDCharacters ? CubeLUT.sanitizeID(stem) : "custom_recipe"
        let recipe = captureRecipe(
            id: recipeID,
            name: stem.isEmpty ? "Custom Recipe" : stem,
            author: nil
        )

        do {
            try recipe.validate()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(recipe)
            try data.write(to: url, options: .atomic)
            reloadAddons(triggerRender: false)
            statusNotice = "Saved recipe '\(recipe.name)'."
        } catch {
            errorMessage = "Failed to save recipe: \(error.localizedDescription)"
        }
    }

    /// The current settings, with the photo's own film and readout when stand-ins are shown for them.
    private func captureRecipe(id: String, name: String, author: String?) -> DarkroomRecipe {
        DarkroomRecipe(
            schemaVersion: 1,
            id: id,
            name: name,
            author: author,
            stockID: missingStockID ?? stockID,
            readout: missingReadout ?? readout,
            gauge: gauge,
            exposureEV: exposureEV,
            whiteBalanceKelvin: useNativeWB ? nil : manualKelvin,
            whiteBalanceDuv: useNativeWB ? nil : (abs(manualDuv) > 1e-5 ? manualDuv : nil),
            illuminantPreset: illuminantPreset == .blackbodyDaylight ? nil : illuminantPreset,
            opticalFilter: opticalFilter == .none ? nil : opticalFilter,
            viewingKelvin: viewingKelvin,
            scanContrast: scanContrast,
            halationScale: halationScale,
            halationModel: halationModel == .fresnelFFT ? nil : halationModel,
            chiefRayTilt: chiefRayTilt ? true : nil,
            enableDIR: enableDIR,
            developerExhaustion: developerExhaustion > 1e-4 ? developerExhaustion : nil,
            shutterSeconds: useAutoShutter ? nil : manualShutterSeconds,
            pushPullStops: abs(pushPullStops) > 1e-4 ? pushPullStops : nil,
            scannerProfile: scannerProfile == .statusM ? nil : scannerProfile,
            lutInputSpace: lutInputSpace == .srgb ? nil : lutInputSpace,
            callierSpecularity: callierSpecularity > 1e-4 ? callierSpecularity : nil,
            enlargerMtfSigmaMm: enlargerMtfSigmaMm > 1e-5 ? enlargerMtfSigmaMm : nil,
            enlargerFlare: enlargerFlare > 1e-5 ? enlargerFlare : nil,
            grainScale: grainScale,
            microDirStrength: microDirStrength > 1e-4 ? microDirStrength : nil,
            seed: seed
        )
    }

    func exportStockTemplate(stockID: String) {
        if isLocked { return }
        let panel = Self.addonSavePanel(title: "Export Film Stock Template", fileName: "\(stockID)_custom.latentstock")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try AddonLibrary.shared.exportStockTemplate(from: stockID, to: url)
            statusNotice = "Exported stock template to \(url.lastPathComponent)."
        } catch {
            errorMessage = "Failed to export stock template: \(error.localizedDescription)"
        }
    }

    func removeUserAddon(at url: URL) {
        if isLocked { return }
        do {
            try AddonLibrary.shared.removeUserAddon(at: url)
            reloadAddons(triggerRender: true)
            statusNotice = "Removed \(url.lastPathComponent)."
        } catch {
            errorMessage = "Could not remove add-on: \(error.localizedDescription)"
        }
    }

    var activeStock: FilmStockProfile? {
        stocks.first(where: { $0.id == stockID })
    }

    var activeStockName: String {
        activeStock?.name ?? stockID
    }

    var activeFrame: RollFrame? {
        frames.first(where: { $0.id == activeFrameID })
    }

    /// Grain mode used for proxy renders and thumbnails (`crystal` is only for the full-res develop).
    private var previewRenderGrainMode: GrainMode {
        previewGrainMode == .crystal ? .fast : previewGrainMode
    }

    var currentPreviewOptions: RenderOptions {
        RenderOptions(
            stockID: stockID,
            readout: readout,
            exposureEV: exposureEV,
            whiteBalanceKelvin: useNativeWB ? nil : manualKelvin,
            whiteBalanceDuv: useNativeWB ? nil : (abs(manualDuv) > 1e-5 ? manualDuv : nil),
            illuminantPreset: illuminantPreset,
            opticalFilter: opticalFilter,
            viewingKelvin: viewingKelvin,
            halationScale: halationScale,
            halationModel: halationModel,
            chiefRayTilt: chiefRayTilt,
            gauge: gauge,
            enableDIR: enableDIR,
            developerExhaustion: developerExhaustion,
            shutterSeconds: useAutoShutter ? nil : manualShutterSeconds,
            pushPullStops: pushPullStops,
            scannerProfile: scannerProfile,
            lutInputSpace: lutInputSpace,
            callierSpecularity: callierSpecularity,
            enlargerMtfSigmaMm: enlargerMtfSigmaMm,
            enlargerFlare: enlargerFlare,
            scanContrast: scanContrast,
            grainMode: previewRenderGrainMode,
            grainScale: grainScale,
            microDirStrength: microDirStrength,
            seed: seed
        )
    }

    var currentDevelopOptions: RenderOptions { currentPreviewOptions.forDevelop }

    var beforeGain: Float {
        powf(2.0, exposureEV)
    }

    var microscopeFovFraction: SIMD2<Float> {
        let w = Float(max(activeFullSize.width, 1))
        let h = Float(max(activeFullSize.height, 1))
        let longPx = max(w, h)
        let filmW = (w / longPx) * gauge.longEdgeMm
        let filmH = (h / longPx) * gauge.longEdgeMm
        return SIMD2<Float>(
            min(1.0, microscopeFovMm / max(filmW, 0.01)),
            min(1.0, microscopeFovMm / max(filmH, 0.01))
        )
    }

    /// Normalized `[0, 1]` rect of the 3D cutaway patch inside the 2D Grain Microscope viewport,
    /// matching the exact edge-clamped physical µm origins of both GPU kernels.
    var microscope3DRectIn2D: CGRect {
        let w = Float(max(activeFullSize.width, 1))
        let h = Float(max(activeFullSize.height, 1))
        let longPx = max(w, h)
        let filmWidthUm = (w / longPx) * gauge.longEdgeMm * 1000.0
        let filmHeightUm = (h / longPx) * gauge.longEdgeMm * 1000.0

        let fov2DUm = max(50.0, microscopeFovMm * 1000.0)
        let fov3DUm = min(max(microscope3DFovUm, 12.0), 120.0)

        let cxUm = min(max(microscopeCenter.x, 0.0), 1.0) * filmWidthUm
        let cyUm = min(max(microscopeCenter.y, 0.0), 1.0) * filmHeightUm

        let orig2DX = min(max(cxUm - 0.5 * fov2DUm, 0.0), max(0.0, filmWidthUm - fov2DUm))
        let orig2DY = min(max(cyUm - 0.5 * fov2DUm, 0.0), max(0.0, filmHeightUm - fov2DUm))
        let orig3DX = min(max(cxUm - 0.5 * fov3DUm, 0.0), max(0.0, filmWidthUm - fov3DUm))
        let orig3DY = min(max(cyUm - 0.5 * fov3DUm, 0.0), max(0.0, filmHeightUm - fov3DUm))

        let relX = CGFloat((orig3DX - orig2DX) / fov2DUm)
        let relY = CGFloat((orig3DY - orig2DY) / fov2DUm)
        let relS = CGFloat(min(1.0, fov3DUm / fov2DUm))
        return CGRect(x: relX, y: relY, width: relS, height: relS)
    }

    private func bootstrapEngine() async {
        do {
            // Built off the main actor: a cold Metal shader compile can take seconds.
            let w = try await Task.detached(priority: .userInitiated) { try RenderWorker() }.value
            let ctx = w.context
            let info = await w.gpuInfo()
            await w.setProxyCacheCapacity(clampedProxyCacheCapacity)
            self.worker = w
            self.metalContext = ctx
            self.gpuInfo = info
            if stockInspector.isActive { stockInspector.scheduleRender() }
            guard pendingCatalogUpdate == nil else { return }
            finishEngineStartup()
        } catch {
            self.errorMessage = "Metal initialization failed: \(error.localizedDescription)"
        }
    }

    private func finishEngineStartup() {
        if !pendingLaunchURLs.isEmpty {
            let queued = pendingLaunchURLs
            pendingLaunchURLs.removeAll()
            importFiles(urls: queued, fromFinder: true)
        } else if library.tab == .darkroom, activeFrameID == nil, let id = library.focusID {
            selectFrame(id)
        }
        library.engineReady()
        startLibrarySweep()
        watchForFileChanges()
    }

    // MARK: - Frame Import & Selection

    /// Closes the active frame without choosing another. The Darkroom shows its empty state.
    func releaseActiveFrame() {
        endCropSession(apply: true)
        commitPendingHistory()
        cancelDevelop()
        restoredActiveFrameID = activeFrameID
        activeFrameID = nil
        loadGeneration &+= 1
        pendingLoadFrameID = nil
        loadDecodeTask?.cancel()
        isLoadingFrame = false
        clearDisplayedPhoto()
        unloadWorker()
        showingFullRes = false
    }

    private func unloadWorker() {
        guard let worker else { return }
        let generation = loadGeneration
        Task { await worker.unload(generation: generation) }
    }

    /// Outside the Darkroom with another photo in focus the open one is only a step away from being closed: its developed picture
    /// stays, but what another develop of it would start from is freed.
    func releaseFullResolutionIfAway() {
        guard let worker, let id = activeFrameID, library.tab != .darkroom, library.focusID != id, !isDeveloping else { return }
        Task { await worker.releaseFullResolution(keepingDeveloped: true) }
    }

    /// Nothing to show: the photo was closed, or its file is missing or can't be read.
    private func clearDisplayedPhoto() {
        heldCanvas = nil
        activeFullSize = (0, 0)
        activeProxySize = (0, 0)
        activeMetadata = RawImageMetadata()
        lastMetrics = nil
        displayedAfterTexture = nil
        displayedBeforeTexture = nil
        microscopeTexture = nil
        microscopeMetrics = nil
        microscope3DData = nil
    }

    /// Another photo is about to load. The canvas keeps the last one, drawn as it was, for a moment: photos whose decode is
    /// cached then replace each other without a flicker. If it takes longer, the new photo's `loadingPreview` takes over.
    private func holdCanvas() {
        guard displayedAfterTexture != nil, heldCanvas == nil else { return }
        let held = HeldCanvas(transform: transform, crop: crop, beforeGain: beforeGain)
        heldCanvas = held
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, self.heldCanvas?.id == held.id else { return }
            self.clearDisplayedPhoto()
            if self.library.tab != .lightTable, self.stripRenderedFor.values.contains(where: { $0.source.frameID != self.activeFrameID }) {
                self.clearFilmStrip()
            }
        }
    }

    /// The photo's saved Light Table picture, for the canvas while the photo loads. It has the film look, so it can't stand in
    /// for Raw or Split.
    var loadingPreview: CGImage? {
        guard isLoadingFrame, displayedAfterTexture == nil, compareMode == .after, let activeFrameID else { return nil }
        return thumbnails.image(activeFrameID)
    }

    func loadSyntheticChart() {
        if isLocked { return }
        if let existing = frames.first(where: { $0.sourceURL == nil }) {
            library.openInDarkroom(existing.id)
            return
        }
        let frame = RollFrame(
            id: UUID(),
            name: "HDR Calibration Chart",
            sourceURL: nil,
            fullWidth: 1440,
            fullHeight: 960
        )
        frames.insert(frame, at: 0)
        library.openInDarkroom(frame.id)
    }

    func applyRawAmbientWB() {
        // While a photo loads, these may still be the last photo's.
        guard !isLoadingFrame, let cct = activeMetadata.asShotKelvin else { return }
        suppressParameterRender = true
        illuminantPreset = .blackbodyDaylight
        useNativeWB = false
        manualKelvin = min(max(cct, 2400.0), 10000.0)
        // Measured from the Planckian locus; the Tint setting counts from the light at this Kelvin.
        manualDuv = activeMetadata.asShotDuv.map {
            Spectral.tint(forDuv: min(max($0, -0.015), 0.015), kelvin: manualKelvin)
        } ?? 0.0
        suppressParameterRender = false
        pendingExplicitHistoryLabel = "As-Shot White Balance"
        onParameterChanged()
        pendingExplicitHistoryLabel = nil
    }

    private func reloadActiveFrameForDecodeChange(_ frameID: UUID) {
        endCropSession(apply: true)
        guard worker != nil, activeFrame?.isOffline != true else { return }
        cancelDevelop()
        showingFullRes = false
        isLoadingFrame = true
        errorMessage = nil
        statusNotice = nil
        loadGeneration &+= 1
        pendingLoadFrameID = frameID
        loadDecodeTask?.cancel()
        guard !isLoadingLoopActive else { return }
        isLoadingLoopActive = true
        Task {
            await runFrameLoadLoop()
        }
    }

    /// Loads the open photo again if its file isn't the one that was loaded: it was missing and is back, was located, or was
    /// saved again by another app.
    @discardableResult func reloadOpenPhotoIfOutdated() -> Bool {
        guard !isLoadingFrame, let id = activeFrameID, let i = library.index(of: id), frames[i].fileRef != nil else { return false }
        let wasOffline = frames[i].isOffline
        if frames[i].resolveFileRefs() || frames[i].isOffline != wasOffline { scheduleCatalogSave() }
        guard let stamp = frames[i].fileStamp, stamp != loadedStamp else { return false }
        let wasShown = displayedAfterTexture != nil
        selectFrame(id)
        if wasShown { statusNotice = "The photo’s file has changed, so it was loaded again." }
        return true
    }

    func selectFrame(_ frameID: UUID) {
        guard worker != nil, let idx = frames.firstIndex(where: { $0.id == frameID }) else { return }
        endCropSession(apply: true)
        commitPendingHistory()
        cancelDevelop()
        errorMessage = nil
        statusNotice = nil
        // Re-check the file on every select: it may have moved (the bookmark follows), vanished, or reappeared.
        if frames[idx].fileRef != nil, frames[idx].resolveFileRefs() {
            scheduleCatalogSave()
        }
        if frameID != activeFrameID { holdCanvas() }
        if let last = outdatedThumbnailID, last != frameID {
            // The timer is about to be this photo's.
            thumbnailTask?.cancel()
            outdatedThumbnailID = nil
            leftPreviewIDs.append(last)
        }
        // The outgoing frame's edit is already current (captured on every change); swap in the incoming one
        // before the load starts, which reads decodeMode / highlightMode / the render options.
        let edit = frames[idx].edit ?? defaultFrameEdit()
        applyFrameEdit(edit)
        openedStockID = edit.settings.stockID
        restoredActiveFrameID = nil
        activeFrameID = frameID
        scheduleCatalogSave()
        showingFullRes = false
        resetZoom()

        loadGeneration &+= 1
        loadDecodeTask?.cancel()
        if frames[idx].isOffline {
            pendingLoadFrameID = nil
            loadedStamp = nil
            unloadWorker()
            isLoadingFrame = false
            isDecodingRaw = false
            clearDisplayedPhoto()
            clearFilmStrip()
            errorMessage = "File not found: \(frames[idx].sourceURL?.path ?? frames[idx].name)"
            requestLeftPreviews()
            return
        }
        isLoadingFrame = true
        pendingLoadFrameID = frameID
        guard !isLoadingLoopActive else { return }
        isLoadingLoopActive = true

        Task {
            await runFrameLoadLoop()
        }
    }

    private func runFrameLoadLoop() async {
        defer { isLoadingLoopActive = false }
        guard let worker else {
            isLoadingFrame = false
            return
        }

        while let frameID = pendingLoadFrameID {
            pendingLoadFrameID = nil
            // The last photo's go before this one is decoded.
            Task { await worker.releaseFullResolution() }
            _ = await checkedFrame(frameID)
            guard self.activeFrameID == frameID, self.pendingLoadFrameID == nil else { continue }
            guard let idx = frames.firstIndex(where: { $0.id == frameID }) else {
                if activeFrameID == frameID { isLoadingFrame = false }
                continue
            }

            let stamp = frames[idx].fileStamp
            let url = frames[idx].sourceURL
            let brackets = frames[idx].bracketURLs
            let opts = currentPreviewOptions
            let mode = decodeMode
            let hlMode = highlightMode
            let gen = loadGeneration
            let source = FrameSource(url: url, bracketURLs: brackets, decodeMode: mode, highlightMode: hlMode, stamp: stamp)
            // The HDR chart (no file) is cheap to rebuild and never cached.
            let key: ProxyCacheKey? = url == nil
                ? nil
                : ProxyCacheKey(frameID: frameID, decodeMode: mode, highlightMode: hlMode, stamp: stamp)
            do {
                var decoded: DecodedFrame?
                var cacheHit = false
                if let key {
                    await locateInvalidationTask?.value
                    cacheHit = await worker.hasCachedProxy(key)
                    guard self.activeFrameID == frameID, self.pendingLoadFrameID == nil else { continue }
                }
                if !cacheHit {
                    decoded = try await decodeForLoad(source)
                    guard self.activeFrameID == frameID, self.pendingLoadFrameID == nil else { continue }
                }
                var loaded: LoadedFramePayload?
                do {
                    loaded = try await worker.loadFrame(
                        frameID: frameID, generation: gen, key: key, source: source,
                        decoded: decoded, initialOptions: opts
                    )
                } catch RenderWorkerError.proxyNotCached {
                    // Evicted between the check and the load (e.g. by a batch): decode and retry once.
                    guard self.activeFrameID == frameID, self.pendingLoadFrameID == nil else { continue }
                    let fresh = try await decodeForLoad(source)
                    guard self.activeFrameID == frameID, self.pendingLoadFrameID == nil else { continue }
                    loaded = try await worker.loadFrame(
                        frameID: frameID, generation: gen, key: key, source: source,
                        decoded: fresh, initialOptions: opts
                    )
                }
                guard let payload = loaded else {
                    continue
                }
                guard self.activeFrameID == frameID, self.pendingLoadFrameID == nil else {
                    continue
                }
                if let i = self.frames.firstIndex(where: { $0.id == frameID }) {
                    self.frames[i].fullWidth = payload.fullWidth
                    self.frames[i].fullHeight = payload.fullHeight
                    self.frames[i].isDeveloped = false
                    self.scheduleCatalogSave()
                }
                self.loadedStamp = stamp
                self.scheduleThumbnailUpdate()
                self.activeFullSize = (payload.fullWidth, payload.fullHeight)
                self.activeProxySize = (payload.proxyWidth, payload.proxyHeight)
                self.activeMetadata = payload.metadata
                self.heldCanvas = nil
                self.displayedBeforeTexture = payload.beforeTex
                self.displayedAfterTexture = payload.afterTex
                self.lastMetrics = payload.metrics
                self.isLoadingFrame = false
                self.previewFailures.remove(frameID)
                self.keepMicroscopeInsideCrop()

                if self.currentPreviewOptions != opts {
                    self.scheduleProxyRender()
                }
                if self.microscopeEnabled {
                    self.scheduleMicroscopeRender()
                }
                if self.is3DMicroscopeOpen {
                    self.scheduleMicroscope3DExtract()
                }
                self.scheduleStripRender(delay: 0.15)
            } catch {
                await worker.unload(generation: gen)
                guard self.activeFrameID == frameID, self.pendingLoadFrameID == nil else {
                    continue
                }
                self.loadedStamp = stamp
                self.isLoadingFrame = false
                self.clearDisplayedPhoto()
                if self.library.tab != .lightTable { self.clearFilmStrip() }
                // The file may have disappeared while the app was running: show it as offline, not a LibRaw error.
                if let i = self.frames.firstIndex(where: { $0.id == frameID }), self.frames[i].fileRef != nil {
                    if self.frames[i].resolveFileRefs() { self.scheduleCatalogSave() }
                    if self.frames[i].isOffline {
                        self.loadedStamp = nil
                        self.errorMessage = "File not found: \(self.frames[i].sourceURL?.path ?? self.frames[i].name)"
                        continue
                    }
                }
                self.noteUnreadable(frameID, error)
                self.errorMessage = self.library.frame(frameID).flatMap { self.unreadableMessage($0, error) }
                    ?? "Failed to load frame: \(error.localizedDescription)"
            }
        }
        requestLeftPreviews()
    }

    /// What to say about a photo whose file the decoder refused; nil for other errors, and for a bracket merge whose files can be
    /// read but don't fit together: those say themselves what is wrong.
    func unreadableMessage(_ frame: RollFrame, _ error: Error) -> String? {
        guard let error = error as? RawLoaderError else { return nil }
        if (frame.bracketURLs?.count ?? 0) >= 2 {
            if case .unsupportedFormat = error { return nil }
            return "A file of “\(frame.name)” can't be read. It may be damaged, or a type Latent doesn't support."
        }
        return "“\(frame.name)” can't be read. It may be damaged, or a type Latent doesn't support."
    }

    /// Decodes `source` into an editing proxy off the render worker, showing the "Decoding linear RAW…" overlay.
    private func decodeForLoad(_ source: FrameSource) async throws -> DecodedFrame {
        isDecodingRaw = true
        defer { isDecodingRaw = false }
        // A task of its own, so that choosing another photo can take it out of the decoder's queue.
        let task = Task { [decoder] in
            try await decoder.decode(source, proxyMaxEdge: 1400, keepFull: source.keepsFullDecodeOnOpen)
        }
        loadDecodeTask = task
        defer { loadDecodeTask = nil }
        return try await task.value
    }

    /// Points an offline frame at a new file location. Only the stored reference changes; photo files are never touched.
    func locateFrame(_ frameID: UUID) {
        if isLocked { return }
        guard let idx = frames.firstIndex(where: { $0.id == frameID }) else { return }
        let panel = NSOpenPanel()
        panel.title = "Locate \(frames[idx].name)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let types = Self.supportedRawExtensions.compactMap { UTType(filenameExtension: $0) }
        if !types.isEmpty {
            panel.allowedContentTypes = types
        }
        var folder = URL(fileURLWithPath: frames[idx].fileRef?.path ?? frames[idx].sourceURL?.path ?? "/")
            .deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: folder.path), folder.path != "/" {
            folder = folder.deletingLastPathComponent()
        }
        panel.directoryURL = folder
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        relink(frameID, to: chosen)
    }

    func relink(_ frameID: UUID, to chosen: URL) {
        if isLocked { return }
        // Re-find the frame: the modal run may have changed the list.
        guard let i = frames.firstIndex(where: { $0.id == frameID }) else { return }

        let chosenPath = chosen.standardizedFileURL.path
        let folderBeforeLocating = frames[i].folderPath
        if frames.contains(where: { $0.id != frameID && $0.sourceURL?.standardizedFileURL.path == chosenPath }) {
            errorMessage = "\(chosen.lastPathComponent) is already on the Light Table."
            return
        }

        var stillMissing: [String] = []
        if let oldRefs = frames[i].bracketRefs {
            let relinked = CatalogFileRef.relinkBrackets(oldRefs, chosen: chosen)
            var newRefs = oldRefs
            for (n, url) in relinked.enumerated() {
                if let url {
                    newRefs[n] = CatalogFileRef(url: url)
                } else if oldRefs[n].resolve() == nil {
                    stillMissing.append((oldRefs[n].path as NSString).lastPathComponent)
                }
            }
            frames[i].bracketRefs = newRefs
            frames[i].fileRef = newRefs[0]
        } else {
            frames[i].fileRef = CatalogFileRef(url: chosen)
            frames[i].name = chosen.lastPathComponent
        }
        _ = frames[i].resolveFileRefs()
        frames[i].previewKey = nil
        frames[i].capture = nil
        previewFailures.remove(frameID)
        gridSources.remove(frameID: frameID)
        relinkSiblings(of: chosen, oldFolder: folderBeforeLocating)
        scheduleCatalogSave()
        startLibrarySweep()
        // The new file may differ from the one the cached proxies were decoded from. The load loop waits for this
        // before consulting the cache, so the reload below can't pick up the old file's proxy.
        if let worker {
            locateInvalidationTask = Task { await worker.removeCachedProxies(frameID: frameID) }
        }
        stripRenderedFor = stripRenderedFor.filter { $0.value.source.frameID != frameID }
        scheduleStripRender()

        if library.tab == .darkroom, !frames[i].isOffline, frameID == activeFrameID || !isLoadingFrame {
            selectFrame(frameID)
        }
        if !stillMissing.isEmpty {
            errorMessage = "Still missing: \(stillMissing.joined(separator: ", "))"
        }
    }

    func presentMergeBracketsPanel() {
        if isLocked { return }
        let panel = NSOpenPanel()
        panel.title = "Merge Exposure-Bracketed RAW / HDR Files"
        panel.message = "Select 2 or more exposure-bracketed shots of the same scene to merge into an unbounded Float32 HDR frame."
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        let rawTypes = ["dng", "arw", "cr2", "cr3", "nef", "raf", "orf", "rw2", "pef", "srw", "iiq", "exr", "tif", "tiff"]
            .compactMap { UTType(filenameExtension: $0) }
        if !rawTypes.isEmpty {
            panel.allowedContentTypes = rawTypes
        }
        if panel.runModal() == .OK {
            mergeBracketFiles(urls: panel.urls)
        }
    }

    func mergeBracketFiles(urls: [URL]) {
        if isLocked { return }
        guard urls.count >= 2 else {
            errorMessage = "Select at least 2 exposure-bracketed files to merge into HDR."
            return
        }
        let stem = urls[0].deletingPathExtension().lastPathComponent
        let frame = RollFrame(
            id: UUID(),
            name: "\(stem) (HDR ×\(urls.count))",
            sourceURL: urls[0],
            bracketURLs: urls,
            fullWidth: 0,
            fullHeight: 0,
            addedAt: Date(),
            fileRef: CatalogFileRef(url: urls[0]),
            bracketRefs: urls.map { CatalogFileRef(url: $0) }
        )
        frames.append(frame)
        startLibrarySweep()
        library.openInDarkroom(frame.id)
        statusNotice = "Merging \(urls.count) exposure brackets into unbounded HDR…"
    }

    func presentOpenPanel() {
        if isLocked { return }
        let panel = NSOpenPanel()
        panel.title = "Add Photos or a Folder"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        let types = Self.supportedRawExtensions.compactMap { UTType(filenameExtension: $0) }
        if !types.isEmpty {
            panel.allowedContentTypes = types
        }
        if panel.runModal() == .OK {
            importFiles(urls: panel.urls)
        }
    }

    // MARK: - Live Coalesced Proxy & Microscope Rendering

    /// What shows the crop besides the canvas: the histogram, film strip and Light Table thumbnail. The film isn't
    /// re-rendered, and a full-resolution develop stays on screen (`onParameterChanged` would drop it).
    private func refreshAfterCropChange() {
        resetZoom()
        scheduleHistogramUpdate()
        scheduleThumbnailUpdate()
        scheduleStripRender()
        if stockInspector.isActive {
            stockInspector.schedulePhotoRefresh()
        }
        keepMicroscopeInsideCrop()
    }

    /// The crop worked out for the active photo; nil without a crop or before the photo's size is known.
    var cropMapping: CropMapping? {
        guard let crop else { return nil }
        let size = activeFullSize.width > 0 ? activeFullSize : activeProxySize
        guard size.width > 0, size.height > 0 else { return nil }
        return crop.mapping(sourceWidth: Double(size.width), sourceHeight: Double(size.height))
    }

    /// The microscope looks at the whole film; if a new crop leaves its reticle outside the picture, it moves to the picture's centre.
    private func keepMicroscopeInsideCrop() {
        guard let mapping = cropMapping, !mapping.contains(sourceUV: microscopeCenter) else { return }
        setMicroscopePoint(normX: mapping.centerUV.x, normY: mapping.centerUV.y)
    }

    private func onParameterChanged() {
        guard !suppressParameterRender else { return }
        if !suppressEditCapture {
            let before = activeFrame.flatMap { batchRenderOptions(for: $0.edit ?? defaultFrameEdit()) }
            captureActiveFrameEdit()
            var now = currentPreviewOptions
            now.grainMode = .none
            // The same film again, or a reset of what is at its default already: the picture on screen, or being developed, stays.
            if before == now {
                scheduleThumbnailUpdate()
                return
            }
        }
        if let running = runningDevelopOptions, !isCurrentDevelop(running) { cancelDevelop() }
        showingFullRes = false
        statusNotice = nil
        scheduleProxyRender()
        if microscopeEnabled {
            scheduleMicroscopeRender()
        }
        if is3DMicroscopeOpen {
            scheduleMicroscope3DExtract()
        }
        scheduleStripRender()
        if stockInspector.isActive {
            stockInspector.schedulePhotoRefresh()
        }
    }

    func scheduleProxyRender() {
        guard worker != nil, activeFrameID != nil, !isLoadingFrame else { return }
        pendingProxyRender = true
        guard !isRenderingProxy else { return }
        isRenderingProxy = true

        Task {
            await runProxyRenderLoop()
        }
    }

    private func runProxyRenderLoop() async {
        defer { isRenderingProxy = false }
        guard let worker else { return }

        while pendingProxyRender {
            pendingProxyRender = false
            guard let frameAtStart = activeFrameID else { continue }
            let opts = currentPreviewOptions
            do {
                if let payload = try await worker.renderProxy(frameID: frameAtStart, options: opts) {
                    guard activeFrameID == frameAtStart else { continue }
                    if !showingFullRes {
                        self.displayedAfterTexture = payload.afterTex
                        self.displayedBeforeTexture = payload.beforeTex
                        self.lastMetrics = payload.metrics
                        self.scheduleThumbnailUpdate()
                    }
                }
            } catch {
                guard activeFrameID == frameAtStart else { continue }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func toggleMicroscope() {
        microscopeEnabled.toggle()
        if microscopeEnabled {
            scheduleMicroscopeRender()
        }
    }

    func setMicroscopePoint(normX: Float, normY: Float) {
        microscopeCenter = SIMD2<Float>(min(max(normX, 0.0), 1.0), min(max(normY, 0.0), 1.0))
        if microscopeEnabled {
            scheduleMicroscopeRender()
        }
        if is3DMicroscopeOpen {
            scheduleMicroscope3DExtract()
        }
    }

    func scheduleMicroscopeRender() {
        guard worker != nil, activeFrameID != nil, !isLoadingFrame else { return }
        pendingMicroscopeRender = true
        guard !isMicroscopeInFlight else { return }
        isMicroscopeInFlight = true
        isRenderingMicroscope = true

        Task {
            await runMicroscopeLoop()
        }
    }

    private func runMicroscopeLoop() async {
        defer {
            isMicroscopeInFlight = false
            isRenderingMicroscope = false
        }
        guard let worker else { return }

        while pendingMicroscopeRender {
            pendingMicroscopeRender = false
            guard let frameAtStart = activeFrameID else { continue }
            let opts = currentPreviewOptions
            let cx = microscopeCenter.x
            let cy = microscopeCenter.y
            let fov = microscopeFovMm
            do {
                if let payload = try await worker.renderMicroscope(
                    frameID: frameAtStart,
                    options: opts,
                    centerX: cx,
                    centerY: cy,
                    fovMm: fov,
                    outputSize: 512
                ) {
                    guard activeFrameID == frameAtStart else { continue }
                    self.microscopeTexture = payload.texture
                    self.microscopeMetrics = payload.metrics
                }
            } catch {
                guard activeFrameID == frameAtStart else { continue }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - 3D Emulsion Cutaway Window

    func open3DMicroscope() {
        if microscope3DWindowController == nil {
            microscope3DWindowController = Microscope3DWindowController { [weak self] in
                self?.is3DMicroscopeOpen = false
                self?.microscope3DData = nil
            }
        }
        is3DMicroscopeOpen = true
        microscope3DWindowController?.show(model: self)
        scheduleMicroscope3DExtract()
        showCutawayHint()
    }

    private func showCutawayHint() {
        cutawayHintVisible = true
        cutawayHintTask?.cancel()
        cutawayHintTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.cutawayHintVisible = false
        }
    }

    /// The cutaway's Patch section reset: default patch size, layers together.
    func resetCutawayPatch() {
        microscope3DFovUm = 35.0
        microscope3DExplode = 0.0
    }

    func capture3DView() {
        microscope3DCaptureNonce &+= 1
    }

    /// Asks where to save the captured cutaway view and writes it as PNG.
    func save3DCapture(_ image: CGImage?) {
        if isLocked { return }
        guard let image else {
            errorMessage = "Could not capture the 3D view."
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        let stock = (microscope3DData?.stockName ?? activeStockName).replacingOccurrences(of: "/", with: "-")
        panel.nameFieldStringValue = "Cutaway \(stock) \(Int(microscope3DFovUm)) µm.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            errorMessage = "Could not write \(url.lastPathComponent)."
            return
        }
        CGImageDestinationAddImage(dest, image, nil)
        if CGImageDestinationFinalize(dest) {
            statusNotice = "Saved \(url.lastPathComponent)"
        } else {
            errorMessage = "Could not write \(url.lastPathComponent)."
        }
    }

    func close3DMicroscope() {
        is3DMicroscopeOpen = false
        microscope3DData = nil
        microscope3DWindowController?.close()
    }

    func set3DCameraPreset(_ preset: Microscope3DCameraPreset) {
        microscope3DCameraPreset = preset
        microscope3DCameraPresetNonce &+= 1
    }

    func scheduleMicroscope3DExtract() {
        guard is3DMicroscopeOpen, worker != nil, activeFrameID != nil, !isLoadingFrame else { return }
        pendingMicroscope3DExtract = true
        guard !isMicroscope3DInFlight else { return }
        isMicroscope3DInFlight = true
        isRenderingMicroscope3D = true

        Task {
            await runMicroscope3DLoop()
        }
    }

    private func runMicroscope3DLoop() async {
        defer {
            isMicroscope3DInFlight = false
            isRenderingMicroscope3D = false
        }
        guard let worker else { return }

        while pendingMicroscope3DExtract && is3DMicroscopeOpen {
            pendingMicroscope3DExtract = false
            guard let frameAtStart = activeFrameID else { continue }
            let opts = currentPreviewOptions
            let cx = microscopeCenter.x
            let cy = microscopeCenter.y
            let fovUm = microscope3DFovUm
            do {
                if let data = try await worker.extractMicroscope3D(
                    frameID: frameAtStart,
                    options: opts,
                    centerX: cx,
                    centerY: cy,
                    fovUm: fovUm
                ) {
                    guard activeFrameID == frameAtStart, self.is3DMicroscopeOpen else { continue }
                    self.microscope3DData = data
                }
            } catch {
                guard activeFrameID == frameAtStart else { continue }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Stored edits

    /// Options for a stored edit whose add-ons may be uninstalled: falls back like `coerceMissingAddons`
    /// (first stock, scanner readout) without touching the live parameters.
    func batchRenderOptions(for edit: CatalogFrameEdit) -> RenderOptions? {
        var settings = edit.settings
        if !stocks.contains(where: { $0.id == settings.stockID }) {
            guard let fallback = stocks.first else { return nil }
            settings.stockID = fallback.id
        }
        switch settings.readout {
        case let .print(paperID) where !loadedPapers.contains(where: { $0.profile.id == paperID }):
            settings.readout = .scanner
        case let .lut(lutID) where !loadedLUTs.contains(where: { $0.lut.id == lutID }):
            settings.readout = .scanner
        default:
            break
        }
        return settings.renderOptions(grainMode: .none)
    }

    // MARK: - Full-Resolution Crystal Develop & Export

    func developFullResolution() {
        guard canDevelop, worker != nil else { return }
        endCropSession(apply: true)
        if reloadOpenPhotoIfOutdated() { return }
        isDeveloping = true
        developProgress = 0.0
        errorMessage = nil
        statusNotice = nil
        takeTurn { self.startDevelop() }
        if let photo = waitsForPhoto { developBannerText = "Starts after \(photo)" }
    }

    /// With the photo and settings as they are when its turn comes. Opening another photo has cancelled it.
    private func startDevelop() {
        guard let worker, let frameID = activeFrameID, isOpenPhotoReady, !reloadOpenPhotoIfOutdated() else {
            isDeveloping = false
            if activeFrame?.isOffline == true { errorMessage = "Develop failed: the photo’s file can’t be found." }
            return advance()
        }
        let cancelFlag = AtomicCancelFlag()
        let jobToken = UUID()
        activeCancelFlag = cancelFlag
        activeJobToken = jobToken
        developBannerText = "Developing silver halide crystals…"

        let opts = currentDevelopOptions
        runningDevelopOptions = opts

        Task {
            defer {
                runningDevelopOptions = nil
                releaseFullResolutionIfAway()
                advance()
            }
            do {
                try await ensureFullImage(
                    worker: worker, frameID: frameID,
                    cancelFlag: cancelFlag, restoreBanner: "Developing silver halide crystals…"
                )
                let payload = try await worker.developFullRes(
                    frameID: frameID,
                    options: opts,
                    cancelFlag: cancelFlag,
                    onProgress: { progress in
                        Task { @MainActor in
                            if self.activeJobToken == jobToken {
                                self.developProgress = progress
                            }
                        }
                    }
                )
                // The last stage can't be interrupted, so a cancelled develop may still come back.
                guard !cancelFlag.isCancelled, self.isCurrentDevelop(opts) else { throw FilmPipelineError.cancelled }
                guard self.activeJobToken == jobToken else { return }
                self.isDeveloping = false
                self.activeCancelFlag = nil
                self.activeJobToken = nil
                guard self.activeFrameID == frameID else { return }

                self.displayedAfterTexture = payload.afterTex
                self.displayedBeforeTexture = payload.beforeTex
                self.lastMetrics = payload.metrics
                self.showingFullRes = true
                self.developProgress = 1.0
                if let i = self.frames.firstIndex(where: { $0.id == frameID }) {
                    self.frames[i].isDeveloped = true
                    self.frames[i].developedCrystals = payload.metrics.simulatedCrystals
                }
                self.scheduleThumbnailUpdate()
                self.statusNotice = "Developed \(payload.metrics.width)×\(payload.metrics.height) (\(Self.formatCrystals(payload.metrics.simulatedCrystals))) in \(Self.formatMs(payload.metrics.totalMilliseconds))"
            } catch FilmPipelineError.cancelled {
                guard self.activeJobToken == jobToken else { return }
                self.isDeveloping = false
                self.activeCancelFlag = nil
                self.activeJobToken = nil
                self.statusNotice = "Development cancelled"
                self.scheduleProxyRender()
            } catch {
                guard self.activeJobToken == jobToken else { return }
                self.isDeveloping = false
                self.activeCancelFlag = nil
                self.activeJobToken = nil
                self.errorMessage = "Develop failed: \(error.localizedDescription)"
            }
        }
    }

    /// Develop needs the full-resolution decode, which half-size proxy loads don't keep: decode it now
    /// (off the render worker, with its own banner) and hand it to the worker. Throws `.cancelled` if the user
    /// cancelled or the frame changed meanwhile, discarding the decode.
    private func ensureFullImage(
        worker: RenderWorker,
        frameID: UUID,
        cancelFlag: AtomicCancelFlag,
        restoreBanner: String
    ) async throws {
        guard await worker.needsFullImage(frameID: frameID) else { return }
        guard let frame = activeFrame, frame.id == frameID else { throw FilmPipelineError.cancelled }
        let source = FrameSource(
            url: frame.sourceURL, bracketURLs: frame.bracketURLs, decodeMode: decodeMode, highlightMode: highlightMode
        )
        developBannerText = "Decoding full-resolution RAW…"
        developProgress = 0.0
        let full = try await decoder.decodeFull(source, cancelFlag: cancelFlag)
        guard !cancelFlag.isCancelled, activeFrameID == frameID else { throw FilmPipelineError.cancelled }
        await worker.setFullImage(full, frameID: frameID)
        guard !cancelFlag.isCancelled, activeFrameID == frameID else { throw FilmPipelineError.cancelled }
        developBannerText = restoreBanner
        developProgress = 0.0
    }

    /// Whether a develop started with `options` still shows the current settings.
    private func isCurrentDevelop(_ options: RenderOptions) -> Bool { currentDevelopOptions == options }

    func cancelDevelop() {
        if isDeveloping, waitingTurn != nil {
            waitingTurn = nil
            isDeveloping = false
            statusNotice = "Development cancelled"
        }
        activeCancelFlag?.cancel()
        activeCancelFlag = nil
    }

    /// "DSC01234_portra400": how the files of the save dialog and of a batch are called, without ending.
    nonisolated static func exportName(of frame: RollFrame?, film: String) -> String {
        ExportFiles.baseName(photo: frame?.sourceURL?.deletingPathExtension().lastPathComponent ?? "latent_chart", film: film)
    }

    func presentExportPanel() {
        guard canDevelop, let frameID = activeFrameID else { return }
        endCropSession(apply: true)
        let panel = NSSavePanel()
        panel.title = "Export Developed Image"
        panel.canCreateDirectories = true
        let form = ExportSettingsModel(.stored())
        panel.allowedContentTypes = [form.settings.format.utType]

        panel.nameFieldStringValue = "\(Self.exportName(of: activeFrame, film: stockID)).\(form.settings.format.fileExtension)"

        // The open panel changes the ending by itself with the type, also for its overwrite question. It ignores a new `nameFieldStringValue`.
        form.onFormatChange = { [weak panel] in panel?.allowedContentTypes = [$0.utType] }
        panel.accessoryView = ExportSettingsView.panelAccessory(form)

        guard panel.runModal() == .OK, let outURL = panel.url else { return }
        let settings = form.finished()
        settings.store()
        guard activeFrameID == frameID else { return }
        startExport(to: outURL, settings: settings)
    }

    // MARK: - Histogram

    static let showHistogramKey = "showHistogram"
    var showHistogram: Bool = (UserDefaults.standard.object(forKey: DarkroomViewModel.showHistogramKey) as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(showHistogram, forKey: Self.showHistogramKey)
            if showHistogram { scheduleHistogramUpdate() }
        }
    }
    var histogram: PreviewHistogram?
    private var histogramTask: Task<Void, Never>?

    /// Recomputes the histogram shortly after the displayed image changes (coalesced while scrubbing).
    private func scheduleHistogramUpdate() {
        histogramTask?.cancel()
        guard showHistogram else { return }
        guard let texture = displayedAfterTexture, let frameID = activeFrameID, let worker else {
            histogram = nil
            return
        }
        let crop = self.crop
        histogramTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let result = try? await worker.histogram(frameID: frameID, texture: texture, crop: crop)
            guard !Task.isCancelled, let self, self.activeFrameID == frameID else { return }
            if let result { self.histogram = result }
        }
    }

    // MARK: - Film strip

    static let showFilmStripKey = "showFilmStrip"
    var showFilmStrip: Bool = (UserDefaults.standard.object(forKey: DarkroomViewModel.showFilmStripKey) as? Bool) ?? true {
        didSet { UserDefaults.standard.set(showFilmStrip, forKey: Self.showFilmStripKey) }
    }
    static let collapsedStripGroupsKey = "collapsedFilmStripGroups"
    /// Tags of the strip's collapsed groups, for both tabs, persisted across launches.
    var collapsedStripGroups: Set<String> = Set(UserDefaults.standard.stringArray(forKey: DarkroomViewModel.collapsedStripGroupsKey) ?? []) {
        didSet { UserDefaults.standard.set(Array(collapsedStripGroups).sorted(), forKey: Self.collapsedStripGroupsKey) }
    }
    /// Rendered strip thumbnails by `FilmStripItem.id`; a stale image stays until its replacement arrives.
    var stripThumbnails: [String: NSImage] = [:]
    private var stripRenderedFor: [String: (source: ProxyCacheKey, options: RenderOptions, crop: FrameCrop?)] = [:]
    /// Per tab: on a switch SwiftUI shows the new tab's strip before it takes the old one away.
    private var visibleStripItems: [LatentTab: Set<String>] = [:]
    private var stripRenderTask: Task<Void, Never>?

    /// The films that are on or in use, then recipes.
    var filmStripItems: [FilmStripItem] {
        let inUse = stockIDsInUse
        return stripItems(for: loadedStocks.filter { isStockEnabled($0.profile.id) || inUse.contains($0.profile.id) })
    }

    /// Stocks grouped by kind (load order within a group), then recipes.
    func stripItems(for stocks: [LoadedStock]) -> [FilmStripItem] {
        let markedStockIDs = Set(loadedStocks.lazy.filter { $0.profile.remjetRemoved == true }.map(\.profile.id))
        let stockItems = stocks.map { item in
            FilmStripItem(
                id: "stock:\(item.profile.id)",
                title: item.profile.name,
                group: .stock(StockGroup(item.profile)),
                kind: .stock(id: item.profile.id, fileURL: item.source.fileURL),
                remjetRemoved: item.profile.remjetRemoved == true
            )
        }
        let sortedStocks = stockItems.enumerated().sorted { a, b in
            a.element.group == b.element.group ? a.offset < b.offset : a.element.group < b.element.group
        }.map(\.element)
        let recipeItems = loadedRecipes.map { item in
            FilmStripItem(
                id: "recipe:\(item.recipe.id)",
                title: item.recipe.name,
                group: .recipes,
                kind: .recipe(item.recipe, fileURL: item.source.fileURL),
                remjetRemoved: markedStockIDs.contains(item.recipe.stockID)
            )
        }
        return sortedStocks + recipeItems
    }

    /// What a strip thumbnail renders: the current settings with that stock, or the recipe's settings. No grain.
    func stripOptions(for item: FilmStripItem) -> RenderOptions {
        var opts: RenderOptions
        switch item.kind {
        case let .stock(id, _):
            opts = stripBaseOptions
            opts.stockID = id
        case let .recipe(recipe, _):
            opts = previewOptions(for: recipe)
        }
        opts.grainMode = .none
        return opts
    }

    /// Preview options equivalent to applying `recipe` (mirrors `assignParameters` + `currentPreviewOptions`).
    private func previewOptions(for recipe: DarkroomRecipe) -> RenderOptions {
        RenderOptions(
            stockID: recipe.stockID,
            readout: recipe.readout,
            exposureEV: recipe.exposureEV,
            whiteBalanceKelvin: recipe.whiteBalanceKelvin,
            whiteBalanceDuv: recipe.whiteBalanceKelvin == nil ? nil : recipe.whiteBalanceDuv,
            illuminantPreset: recipe.illuminantPreset ?? .blackbodyDaylight,
            opticalFilter: recipe.opticalFilter ?? .none,
            viewingKelvin: recipe.viewingKelvin,
            halationScale: recipe.halationScale,
            halationModel: recipe.halationModel ?? .fresnelFFT,
            chiefRayTilt: recipe.chiefRayTilt ?? false,
            gauge: recipe.gauge,
            enableDIR: recipe.enableDIR,
            developerExhaustion: recipe.developerExhaustion ?? 0.0,
            shutterSeconds: recipe.shutterSeconds,
            pushPullStops: recipe.pushPullStops ?? 0.0,
            scannerProfile: recipe.scannerProfile ?? .statusM,
            lutInputSpace: recipe.lutInputSpace ?? .srgb,
            callierSpecularity: recipe.callierSpecularity ?? 0.0,
            enlargerMtfSigmaMm: recipe.enlargerMtfSigmaMm ?? 0.0,
            enlargerFlare: recipe.enlargerFlare ?? 0.0,
            scanContrast: recipe.scanContrast,
            grainMode: .none,
            grainScale: recipe.grainScale,
            microDirStrength: recipe.microDirStrength ?? 0.0,
            seed: recipe.seed ?? seed
        )
    }

    func stripItemAppeared(_ id: String, in tab: LatentTab) {
        visibleStripItems[tab, default: []].insert(id)
        scheduleStripRender(delay: 0.05)
    }

    func stripItemDisappeared(_ id: String, in tab: LatentTab) {
        visibleStripItems[tab]?.remove(id)
    }

    /// Re-renders out-of-date visible thumbnails once edits settle. Any new edit cancels the pass and starts the wait
    /// again, so strip work never queues up behind slider drags.
    func scheduleStripRender(delay: Double = 0.6) {
        stripRenderTask?.cancel()
        guard showFilmStrip else { return }
        stripRenderTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.runStripRender()
        }
    }

    /// Whether a thumbnail that isn't there yet is still coming: not for a photo that is missing or can't be read, and not for a
    /// recipe whose film, paper or LUT isn't installed.
    func isStripThumbnailComing(_ item: FilmStripItem) -> Bool {
        guard let id = stripFrameID, let frame = library.frame(id), !frame.isOffline, !previewFailures.contains(id) else { return false }
        if case let .recipe(recipe, _) = item.kind { return missingAddonDescriptions(for: recipe).isEmpty }
        return true
    }

    /// The photo the strip previews: the open frame, or the Light Table's focused photo. The Export tab has no strip.
    var stripFrameID: UUID? {
        switch library.tab {
        case .darkroom: activeFrameID
        case .lightTable: library.focusID
        case .export: nil
        }
    }

    private var stripBaseOptions: RenderOptions {
        guard library.tab == .lightTable, let frame = stripFrameID.flatMap(library.frame) else { return currentPreviewOptions }
        return batchRenderOptions(for: frame.edit ?? defaultFrameEdit()) ?? currentPreviewOptions
    }

    /// The strip has no picture of the photo it is for; it must not keep the previous photo's.
    private func clearFilmStrip() {
        stripThumbnails.removeAll()
        stripRenderedFor.removeAll()
    }

    private func runStripRender() async {
        guard let worker, let frameID = stripFrameID else { return }
        let onTable = library.tab == .lightTable
        if !onTable, isLoadingFrame { return }
        var tableSource: (key: ProxyCacheKey, image: LinearImage)?
        if onTable {
            tableSource = await smallCopy(of: frameID)
            guard tableSource != nil else {
                if !Task.isCancelled, stripFrameID == frameID { clearFilmStrip() }
                return
            }
        }
        // Taken now: if the RAW settings change during the pass, its pictures don't count as rendered with the new ones.
        let source = tableSource?.key ?? ProxyCacheKey(
            frameID: frameID, decodeMode: decodeMode, highlightMode: highlightMode, stamp: loadedStamp
        )
        let stripCrop = onTable ? library.frame(frameID)?.edit?.crop : crop
        for item in filmStripItems where visibleStripItems[library.tab]?.contains(item.id) == true {
            guard !Task.isCancelled, stripFrameID == frameID, (library.tab == .lightTable) == onTable else { return }
            let opts = stripOptions(for: item)
            if let done = stripRenderedFor[item.id], done.source == source, done.options == opts, done.crop == stripCrop { continue }
            do {
                let data: Data?
                if let tableSource {
                    data = try await worker.renderTableStripThumbnail(
                        source: tableSource.key, image: tableSource.image, options: opts, maxLongEdge: 240, crop: stripCrop
                    )
                } else {
                    data = try await worker.renderStripThumbnail(frameID: frameID, options: opts, maxLongEdge: 240, crop: stripCrop)
                }
                guard let data else { return }
                guard !Task.isCancelled, stripFrameID == frameID else { return }
                stripThumbnails[item.id] = NSImage(data: data)
                stripRenderedFor[item.id] = (source, opts, stripCrop)
            } catch {
                continue
            }
        }
    }

    /// Strip click: a stock becomes the frame's stock; a recipe is applied as usual.
    func selectStripItem(_ item: FilmStripItem) {
        switch library.tab {
        case .lightTable: return library.applyFilm(item)
        case .export: return
        case .darkroom: break
        }
        switch item.kind {
        case let .stock(id, _):
            stockID = id
        case let .recipe(recipe, _):
            applyRecipe(recipe)
        }
    }

    // MARK: - Inspector sections

    static let collapsedSectionsKey = "collapsedInspectorSections"
    /// Raw values of collapsed `InspectorSection`s, persisted across launches.
    var collapsedSections: Set<String> = Set(UserDefaults.standard.stringArray(forKey: DarkroomViewModel.collapsedSectionsKey) ?? []) {
        didSet { UserDefaults.standard.set(Array(collapsedSections).sorted(), forKey: Self.collapsedSectionsKey) }
    }

    func isCollapsed(_ section: InspectorSection) -> Bool {
        collapsedSections.contains(section.rawValue)
    }

    func toggleCollapsed(_ section: InspectorSection) {
        if collapsedSections.contains(section.rawValue) {
            collapsedSections.remove(section.rawValue)
        } else {
            collapsedSections.insert(section.rawValue)
        }
    }

    /// Resets one inspector section to its default values as a single history step ("Reset Halation").
    func resetSection(_ section: InspectorSection) {
        guard let id = activeFrameID else { return }
        endCropSession(apply: true)
        commitPendingHistory()
        var edit = currentFrameEdit()
        section.resetFields(of: &edit, to: defaultFrameEdit())
        guard edit != currentFrameEdit() else { return }
        applyEditAsStep(edit, to: id, label: "Reset \(section.title)", notice: "Reset \(section.title).")
    }

    /// The Halation section's switch: off sets the strength to 0, on restores the last strength the photo's history has.
    var halationEnabled: Bool {
        get { halationScale > 0.001 }
        set {
            guard newValue != halationEnabled else { return }
            if newValue {
                let settled = activeHistorySteps.prefix(activeHistoryCursor + 1).map(\.edit.settings.halationScale)
                halationScale = settled.last { $0 > 0.001 } ?? 1.0
            } else {
                // A strength that was only just set is one to come back to.
                commitPendingHistory()
                halationScale = 0.0
            }
        }
    }

    /// The Grain section's switch: live preview grain on (fast) or off. Develop and Export always render crystals.
    var previewGrainEnabled: Bool {
        get { previewGrainMode != .none }
        set { previewGrainMode = newValue ? .fast : .none }
    }

    // MARK: - Viewport Controls

    func toggleBeforeAfter() {
        compareMode = (compareMode == .before) ? .after : .before
    }

    func resetZoom() {
        transform = ViewportTransform(zoom: 1.0, pan: .zero)
    }

    /// Zooms so that one photo pixel covers `factor` screen pixels; a photo that is smaller than the canvas stays at Fit.
    func setZoom(pixelScale factor: Float) {
        guard let oneToOneZoom else { return }
        transform = transform.zoomed(to: oneToOneZoom * factor, limit: maxZoom)
    }

    /// Largest zoom, relative to Fit: 12, or what 200% takes. Also the limit of the canvas's pinch and scroll zoom.
    var maxZoom: Float { max(12, 2 * (oneToOneZoom ?? 0)) }

    /// Zoom at which one pixel of the photo at full resolution, after its crop, covers one screen pixel. The same for the
    /// preview and a developed picture; nil until the photo's size is known.
    private var oneToOneZoom: Float? {
        guard let size = activeFrame?.croppedSize, viewportSize.width > 10, viewportSize.height > 10 else { return nil }
        let vpW = Float(viewportSize.width * viewportScale)
        let vpH = Float(viewportSize.height * viewportScale)
        let fitW = min(vpW, vpH * Float(size.width) / Float(max(size.height, 1)))
        return Float(size.width) / max(fitW, 1.0)
    }

    /// Toolbar zoom slider position: 0 = fit, 1 = max zoom, logarithmic in between.
    var zoomSliderPosition: Double {
        get { min(1, Double(log(max(transform.zoom, 1.0)) / log(maxZoom))) }
        set { transform = transform.zoomed(to: pow(maxZoom, Float(min(max(newValue, 0.0), 1.0))), limit: maxZoom) }
    }

    /// Toolbar − / + buttons.
    func stepZoom(in zoomIn: Bool) {
        transform = transform.zoomed(to: transform.zoom * (zoomIn ? 1.5 : 1.0 / 1.5), limit: maxZoom)
    }

    /// "Fit", or screen pixels per photo pixel as a percentage (what the 100% / 200% commands mean).
    var zoomLabel: String {
        if transform.zoom <= 1.001 { return "Fit" }
        guard let oneToOneZoom else { return String(format: "%.1f×", transform.zoom) }
        return "\(Int((transform.zoom / oneToOneZoom * 100).rounded()))%"
    }

    private func scheduleStatusNoticeDismiss() {
        statusNoticeDismissTask?.cancel()
        guard let notice = statusNotice else { return }
        // Long enough to read: ~12 characters a second, 4–12 s.
        let seconds = min(12.0, max(4.0, Double(notice.count) / 12.0))
        statusNoticeDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.statusNotice == notice else { return }
            self.statusNotice = nil
        }
    }

    func randomizeSeed() {
        seed = UInt32.random(in: 1...999_999)
    }

    // MARK: - Formatting Helpers

    static func formatCrystals(_ count: UInt64) -> String {
        if count == 0 { return "0 crystals" }
        let d = Double(count)
        if d >= 1e9 {
            return String(format: "%.2fB crystals", d / 1e9)
        } else if d >= 1e6 {
            return String(format: "%.2fM crystals", d / 1e6)
        } else if d >= 1e3 {
            return String(format: "%.0fK crystals", d / 1e3)
        }
        return "\(count) crystals"
    }

    static func formatMs(_ ms: Double) -> String {
        if ms >= 1000.0 {
            return String(format: "%.2f s", ms / 1000.0)
        }
        return String(format: "%.1f ms", ms)
    }
}

extension FilmStockProfile {
    /// "Kodak Portra 400" → "Portra 400"; "Liminal 640T (Vision3 500T)" → "Liminal 640T".
    var shortName: String {
        var name = name
        if let paren = name.firstIndex(of: "(") {
            name = String(name[..<paren]).trimmingCharacters(in: .whitespaces)
        }
        if name.hasPrefix("Kodak ") { name.removeFirst(6) }
        return name
    }
}

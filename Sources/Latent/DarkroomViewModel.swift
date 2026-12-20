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

    /// Re-resolves the stored file references (bookmark first, then last known path) and updates `sourceURL`,
    /// `bracketURLs` and `isOffline`. Returns true when a stored reference was refreshed and should be saved.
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
        return changed
    }
}

private struct LoadedFramePayload: Sendable {
    let fullWidth: Int
    let fullHeight: Int
    let proxyWidth: Int
    let proxyHeight: Int
    let metadata: RawImageMetadata
    let beforeTex: SendableTexture
    let afterTex: SendableTexture
    let metrics: RenderMetrics
}

private struct ProxyRenderPayload: Sendable {
    let afterTex: SendableTexture
    let beforeTex: SendableTexture
    let metrics: RenderMetrics
}

private struct MicroscopeRenderPayload: Sendable {
    let texture: SendableTexture
    let metrics: RenderMetrics
}

private struct FullDevelopPayload: Sendable {
    let afterTex: SendableTexture
    let beforeTex: SendableTexture
    let metrics: RenderMetrics
}

/// Dedicated background actor owning Metal sessions and heavy LibRaw / crystal-simulation work
/// so the SwiftUI main thread stays 100% responsive.
private actor RenderWorker {
    let context: MetalContext
    let pipeline: FilmPipeline

    private var activeFrameID: UUID?
    private var latestLoadGeneration: UInt64 = 0
    private var fullImage: LinearImage?
    private var proxySession: FilmRenderSession?
    private var fullSession: FilmRenderSession?

    private var developedCache = DevelopedExportCache()
    private var thumbnailContext: CIContext?

    init() throws {
        self.context = try MetalContext()
        self.pipeline = try FilmPipeline(context: context)
    }

    func gpuInfo() -> GPUInfo {
        context.info
    }

    func loadFrame(
        frameID: UUID,
        generation: UInt64,
        url: URL?,
        bracketURLs: [URL]? = nil,
        decodeMode: RawDecodeMode,
        highlightMode: RawHighlightMode,
        proxyMaxEdge: Int,
        initialOptions: RenderOptions
    ) throws -> LoadedFramePayload? {
        guard generation >= latestLoadGeneration else { return nil }
        latestLoadGeneration = generation

        let img: LinearImage
        if let brackets = bracketURLs, brackets.count >= 2 {
            img = try RawLoader.mergeExposureBrackets(
                urls: brackets,
                colorSpace: .linearDisplayP3,
                decodeMode: decodeMode,
                highlightMode: highlightMode
            )
        } else if let url {
            img = try RawLoader.load(
                url: url,
                colorSpace: .linearDisplayP3,
                decodeMode: decodeMode,
                highlightMode: highlightMode
            )
        } else {
            img = RawLoader.makeSyntheticChart(width: 1440, height: 960, colorSpace: .linearDisplayP3)
        }

        let proxy = img.downsampled(maxLongEdge: proxyMaxEdge)
        let session = try FilmRenderSession(pipeline: pipeline, image: proxy)
        let (afterTex, metrics) = try session.renderTexture(options: initialOptions)

        self.activeFrameID = frameID
        self.fullImage = img
        self.proxySession = session
        self.fullSession = nil
        self.developedCache.clear()

        return LoadedFramePayload(
            fullWidth: img.width,
            fullHeight: img.height,
            proxyWidth: proxy.width,
            proxyHeight: proxy.height,
            metadata: img.metadata,
            beforeTex: SendableTexture(texture: session.beforeDisplayTexture),
            afterTex: SendableTexture(texture: afterTex),
            metrics: metrics
        )
    }

    func renderProxy(frameID: UUID, options: RenderOptions) throws -> ProxyRenderPayload? {
        guard activeFrameID == frameID, let session = proxySession else { return nil }
        // The full-res developed image is only reused by an export with identical options; once the proxy
        // moves to other options, free it (up to ~680 MB) rather than hold it for a possible revert.
        developedCache.invalidateIfOptionsDiffer(from: options)
        let (afterTex, metrics) = try session.renderTexture(options: options)
        return ProxyRenderPayload(
            afterTex: SendableTexture(texture: afterTex),
            beforeTex: SendableTexture(texture: session.beforeDisplayTexture),
            metrics: metrics
        )
    }

    /// JPEG thumbnail of `texture` for the Light Table; nil unless `frameID` is still the loaded frame.
    func makeThumbnail(frameID: UUID, texture: SendableTexture, maxLongEdge: Int) throws -> Data? {
        guard activeFrameID == frameID, let session = proxySession else { return nil }
        let ciContext: CIContext
        if let existing = thumbnailContext {
            ciContext = existing
        } else {
            ciContext = CIContext(mtlDevice: context.device)
            thumbnailContext = ciContext
        }
        return try PreviewThumbnail.jpegData(
            from: texture.texture,
            linearColorSpace: session.colorSpace.linearCGColorSpace,
            maxLongEdge: maxLongEdge,
            context: ciContext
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
        guard activeFrameID == frameID, let img = fullImage else {
            throw FilmPipelineError.cancelled
        }
        let addonsRev = pipeline.addons.revision
        let session: FilmRenderSession
        if let existing = fullSession {
            session = existing
        } else {
            let created = try FilmRenderSession(pipeline: pipeline, image: img)
            self.fullSession = created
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

    func exportImage(
        frameID: UUID,
        to url: URL,
        format: ExportFormat,
        options: RenderOptions,
        cancelFlag: AtomicCancelFlag,
        onProgress: @escaping @Sendable (Float) -> Void
    ) throws -> RenderMetrics? {
        if let cached = developedCache.cachedImage(
            frameID: frameID,
            options: options,
            addonsRevision: pipeline.addons.revision
        ) {
            onProgress(1.0)
            try ImageExporter.export(cached, to: url, format: format)
            return nil
        }

        let payload = try developFullRes(
            frameID: frameID,
            options: options,
            cancelFlag: cancelFlag,
            onProgress: onProgress
        )
        guard let img = developedCache.image else {
            throw FilmPipelineError.cancelled
        }
        try ImageExporter.export(img, to: url, format: format)
        return payload.metrics
    }
}

@MainActor
@Observable
final class DarkroomViewModel {
    static let supportedRawExtensions: Set<String> = [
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
    var errorMessage: String?
    var statusNotice: String?
    /// Settings captured by Copy Settings (grain seed is ignored on paste).
    var copiedEdit: CatalogFrameEdit?
    var copiedFromName: String?

    // Displayed textures
    var displayedAfterTexture: SendableTexture?
    /// Light Table thumbnails keyed by frame ID (cache of Previews/<id>.jpg).
    var thumbnails: [UUID: NSImage] = [:]
    var displayedBeforeTexture: SendableTexture?
    var showingFullRes: Bool = false
    var lastMetrics: RenderMetrics?
    var activeProxySize: (width: Int, height: Int) = (0, 0)
    var activeFullSize: (width: Int, height: Int) = (0, 0)
    var activeMetadata: RawImageMetadata = RawImageMetadata()

    // Viewport state
    var showRollSidebar: Bool = true
    var isDropTargeted: Bool = false
    var transform: ViewportTransform = ViewportTransform()
    var viewportSize: CGSize = CGSize(width: 900, height: 650)
    var compareMode: CompareMode = .after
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
    var isRenderingMicroscope3D: Bool = false

    // Develop / Export progress state
    var isDeveloping: Bool = false
    var developProgress: Float = 0.0
    var developBannerText: String = ""

    // Darkroom parameters
    var stockID: String = "liminal_640t" {
        didSet {
            if useNativeWB, let s = activeStock {
                manualKelvin = s.balancedKelvin
            }
            onParameterChanged()
        }
    }
    var readout: ReadoutMode = .scanner { didSet { onParameterChanged() } }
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
    var highlightMode: RawHighlightMode = .clip {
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
    /// Manual long-exposure shutter time in seconds (used when `useAutoShutter == false`).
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
    var previewGrainMode: GrainMode = .fast { didSet { onParameterChanged() } }
    var grainScale: Float = 1.0 { didSet { onParameterChanged() } }
    var microDirStrength: Float = 0.0 { didSet { onParameterChanged() } }
    var seed: UInt32 = 42 { didSet { onParameterChanged() } }

    // Internal worker & single-flight coalescing
    private var worker: RenderWorker?
    private var pendingLaunchURLs: [URL] = []
    private var suppressParameterRender: Bool = false
    /// True while a stored frame edit is being assigned: decode/highlight didSets must not reload or capture.
    private var isApplyingFrameEdit: Bool = false
    /// True while edits are changed by add-on fallback coercion, which is not a user edit.
    private var suppressEditCapture: Bool = false
    /// True when the active frame's stored edit references add-ons that are not installed (live values were coerced).
    private var activeEditHasMissingAddons: Bool = false
    private let catalogStore = CatalogStore(directory: CatalogStore.defaultDirectory())
    private var catalogSaveTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    /// Coalesces a burst of edits (a slider drag) into one history step: fires 0.5 s after the last change.
    private var historyCommitTask: Task<Void, Never>?
    /// Frame whose live edit has changed since its last recorded history step.
    private var historyPendingFrameID: UUID?
    /// Label for the next capture, set by explicit actions (recipe, as-shot WB) so they record their own step.
    private var pendingExplicitHistoryLabel: String?
    /// Active frame ID from the loaded catalog, kept until the first frame selection so an early quit doesn't lose it.
    private var restoredActiveFrameID: UUID?
    /// Catalog load warning, shown once the first frame is selected (selectFrame clears errorMessage).
    private var catalogLoadWarning: String?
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
    private var activeJobToken: UUID?

    init() {
        reloadAddons(triggerRender: false)
        if let initial = stocks.first(where: { $0.id == "liminal_640t" }) ?? stocks.first {
            self.stockID = initial.id
            self.manualKelvin = initial.balancedKelvin
        }

        restoreCatalog()

        Task {
            await bootstrapEngine()
        }
    }

    // MARK: - Catalog

    private func restoreCatalog() {
        let result = catalogStore.load()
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
                edit: entry.edit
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
            if frame.resolveFileRefs() { refreshedAny = true }
            frames.append(frame)
            let previewURL = catalogStore.previewURL(for: entry.id)
            if FileManager.default.fileExists(atPath: previewURL.path),
               let image = NSImage(contentsOf: previewURL) {
                thumbnails[entry.id] = image
            }
        }
        catalogStore.prunePreviews(keeping: Set(frames.map(\.id)))
        restoredActiveFrameID = result.catalog.activeFrameID
        if let warning = result.warning {
            catalogLoadWarning = warning
        }
        if refreshedAny {
            scheduleCatalogSave()
        }
    }

    func scheduleCatalogSave() {
        catalogSaveTask?.cancel()
        catalogSaveTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            self?.saveCatalogNow()
        }
    }

    /// Regenerates the active frame's Light Table thumbnail 1 s after the last change that affects its look.
    private func scheduleThumbnailUpdate() {
        thumbnailTask?.cancel()
        guard let frameID = activeFrameID else { return }
        thumbnailTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            guard let self,
                  self.activeFrameID == frameID, !self.isLoadingFrame,
                  let worker = self.worker,
                  let texture = self.displayedAfterTexture,
                  self.frames.first(where: { $0.id == frameID })?.sourceURL != nil
            else { return }
            guard let data = try? await worker.makeThumbnail(
                frameID: frameID,
                texture: texture,
                maxLongEdge: PreviewThumbnail.defaultMaxLongEdge
            ), !Task.isCancelled, self.frames.contains(where: { $0.id == frameID }) else { return }
            try? self.catalogStore.savePreview(data, for: frameID)
            if let image = NSImage(data: data) {
                self.thumbnails[frameID] = image
            }
        }
    }

    func saveCatalogNow() {
        commitPendingHistory()
        catalogSaveTask?.cancel()
        catalogSaveTask = nil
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
                history: frame.history
            )
        }
        let activeID = (activeFrameID ?? restoredActiveFrameID).flatMap { id in
            persisted.contains(where: { $0.id == id }) ? id : nil
        }
        do {
            try catalogStore.save(LatentCatalog(activeFrameID: activeID, frames: persisted))
        } catch {
            errorMessage = "Could not save catalog: \(error.localizedDescription)"
        }
    }

    private func captureActiveFrameEdit(label: String? = nil) {
        guard let id = activeFrameID, let idx = frames.firstIndex(where: { $0.id == id }) else { return }
        activeEditHasMissingAddons = false
        let explicitLabel = label ?? pendingExplicitHistoryLabel
        pendingExplicitHistoryLabel = nil
        // Earlier unrelated edits become their own step before this change lands in `edit`.
        if explicitLabel != nil || (historyPendingFrameID != nil && historyPendingFrameID != id) {
            commitPendingHistory()
        }
        ensureHistory(at: idx)
        let newEdit = currentFrameEdit()
        frames[idx].edit = newEdit
        if let explicitLabel {
            if frames[idx].history?.record(newEdit, label: explicitLabel) == true {
                scheduleCatalogSave()
            }
        } else {
            historyPendingFrameID = id
            historyCommitTask?.cancel()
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

    /// First change on a frame: the state before it becomes the history baseline ("Import" = defaults when the
    /// frame was never edited, else "Previous Edits").
    private func ensureHistory(at idx: Int) {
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
        guard let copiedEdit, let id = frameID ?? activeFrameID,
              let idx = frames.firstIndex(where: { $0.id == id }) else { return }
        commitPendingHistory()
        let target = frames[idx].edit ?? (id == activeFrameID ? currentFrameEdit() : nil)
        applyEditAsStep(
            copiedEdit.pasted(onto: target), to: id, label: "Paste Settings",
            notice: "Pasted settings onto \(frames[idx].name)."
        )
    }

    func resetSettings(for frameID: UUID? = nil) {
        guard let id = frameID ?? activeFrameID, let idx = frames.firstIndex(where: { $0.id == id }) else { return }
        applyEditAsStep(
            defaultFrameEdit(), to: id, label: "Reset Settings",
            notice: "Reset \(frames[idx].name) to default settings."
        )
    }

    /// Makes `edit` the frame's edit as exactly one explicit history step.
    private func applyEditAsStep(_ edit: CatalogFrameEdit, to frameID: UUID, label: String, notice: String) {
        commitPendingHistory()
        guard let idx = frames.firstIndex(where: { $0.id == frameID }) else { return }
        guard frameID == activeFrameID else {
            ensureHistory(at: idx)
            frames[idx].edit = edit
            frames[idx].history?.record(edit, label: label)
            scheduleCatalogSave()
            statusNotice = notice
            return
        }
        cancelDevelop()
        let oldDecode = decodeMode
        let oldHighlight = highlightMode
        statusNotice = nil
        applyFrameEdit(edit)
        let addonNotice = statusNotice
        // Records one step from the live (possibly add-on-coerced) values.
        captureActiveFrameEdit(label: label)
        let modesChanged = oldDecode != decodeMode || oldHighlight != highlightMode
        if modesChanged, frames[idx].sourceURL != nil, !frames[idx].isOffline {
            // applyFrameEdit suppresses the decode/highlight didSet reload, so do it here.
            reloadActiveFrameForDecodeChange(frameID)
        } else if !frames[idx].isOffline {
            suppressEditCapture = true
            onParameterChanged()
            suppressEditCapture = false
        }
        statusNotice = addonNotice ?? notice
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
        guard let idx = historyFrameIndexAfterCommit(),
              var history = frames[idx].history, let label = history.undoLabel,
              let edit = history.undo() else { return }
        frames[idx].history = history
        restoreHistoryEdit(edit, notice: "Undo: \(label)")
    }

    func redo() {
        guard let idx = historyFrameIndexAfterCommit(),
              var history = frames[idx].history, let label = history.redoLabel,
              let edit = history.redo() else { return }
        frames[idx].history = history
        restoreHistoryEdit(edit, notice: "Redo: \(label)")
    }

    func jumpToHistoryStep(_ index: Int) {
        guard let idx = historyFrameIndexAfterCommit(),
              var history = frames[idx].history, history.steps.indices.contains(index),
              let edit = history.jump(to: index) else { return }
        let label = history.steps[index].label
        frames[idx].history = history
        restoreHistoryEdit(edit, notice: "History: \(label)")
    }

    private func historyFrameIndexAfterCommit() -> Int? {
        commitPendingHistory()
        guard let id = activeFrameID else { return nil }
        return frames.firstIndex(where: { $0.id == id })
    }

    /// Makes `edit` the active frame's live edit without recording a new history step.
    private func restoreHistoryEdit(_ edit: CatalogFrameEdit, notice: String) {
        guard let id = activeFrameID, let idx = frames.firstIndex(where: { $0.id == id }) else { return }
        cancelDevelop()
        let oldDecode = decodeMode
        let oldHighlight = highlightMode
        frames[idx].edit = edit
        statusNotice = nil
        applyFrameEdit(edit)
        let addonNotice = statusNotice
        let modesChanged = oldDecode != edit.decodeMode || oldHighlight != edit.highlightMode
        if modesChanged, frames[idx].sourceURL != nil, !frames[idx].isOffline {
            // applyFrameEdit suppresses the decode/highlight didSet reload, so do it here.
            reloadActiveFrameForDecodeChange(id)
        } else if !frames[idx].isOffline {
            suppressEditCapture = true
            onParameterChanged()
            suppressEditCapture = false
        }
        statusNotice = addonNotice ?? notice
        scheduleCatalogSave()
    }

    func currentFrameEdit() -> CatalogFrameEdit {
        CatalogFrameEdit(
            settings: captureRecipe(id: "frame-edit", name: "Frame Edit", author: nil),
            decodeMode: decodeMode,
            highlightMode: highlightMode
        )
    }

    /// Reproduces the parameter values of a fresh launch (see `init` and the property initial values).
    func defaultFrameEdit() -> CatalogFrameEdit {
        let stockID = (stocks.first(where: { $0.id == "liminal_640t" }) ?? stocks.first)?.id ?? "liminal_640t"
        return CatalogFrameEdit(
            settings: DarkroomRecipe(id: "frame-edit", name: "Frame Edit", stockID: stockID, seed: 42),
            decodeMode: .cameraWB,
            highlightMode: .clip
        )
    }

    private func applyFrameEdit(_ edit: CatalogFrameEdit) {
        isApplyingFrameEdit = true
        decodeMode = edit.decodeMode
        highlightMode = edit.highlightMode
        isApplyingFrameEdit = false

        let wasSuppressed = suppressParameterRender
        suppressParameterRender = true
        assignParameters(from: edit.settings)
        let missing = missingAddonDescriptions(for: edit.settings)
        activeEditHasMissingAddons = !missing.isEmpty
        if coerceMissingAddons() {
            statusNotice = "Frame uses \(missing.joined(separator: " and ")), which \(missing.count == 1 ? "is" : "are") not installed — showing fallback settings. Saved settings are kept until you edit this frame."
        }
        suppressParameterRender = wasSuppressed
    }

    private func missingAddonDescriptions(for recipe: DarkroomRecipe) -> [String] {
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
        AddonLibrary.shared.reload()
        self.loadedStocks = AddonLibrary.shared.loadedStocks
        self.loadedPapers = AddonLibrary.shared.loadedPrintPapers
        self.loadedLUTs = AddonLibrary.shared.loadedLUTs
        self.loadedRecipes = AddonLibrary.shared.loadedRecipes
        self.addonWarnings = AddonLibrary.shared.loadWarnings

        suppressParameterRender = true
        if coerceMissingAddons() {
            activeEditHasMissingAddons = true
        }
        suppressParameterRender = false

        // The user just installed what the active frame's saved edit was missing: restore that edit.
        if activeEditHasMissingAddons, let edit = activeFrame?.edit,
           missingAddonDescriptions(for: edit.settings).isEmpty {
            applyFrameEdit(edit)
        }

        if triggerRender, activeFrameID != nil {
            suppressEditCapture = true
            onParameterChanged()
            suppressEditCapture = false
        }
    }

    /// Falls back to an installed stock / scanner readout when the current ones are no longer installed.
    /// Returns true if anything was changed. Callers are responsible for suppressing parameter renders.
    private func coerceMissingAddons() -> Bool {
        var changed = false
        if !stocks.contains(where: { $0.id == stockID }), let fallback = stocks.first {
            stockID = fallback.id
            if useNativeWB {
                manualKelvin = fallback.balancedKelvin
            }
            changed = true
        }
        switch readout {
        case let .print(paperID):
            if !loadedPapers.contains(where: { $0.profile.id == paperID }) {
                readout = .scanner
                changed = true
            }
        case let .lut(lutID):
            if !loadedLUTs.contains(where: { $0.lut.id == lutID }) {
                readout = .scanner
                changed = true
            }
        case .scanner, .negative:
            break
        }
        return changed
    }

    func presentImportAddonPanel() {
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

    func importAddons(urls: [URL]) {
        let expanded = AddonLibrary.expandAddonFiles(from: urls)
        guard !expanded.isEmpty else {
            statusNotice = "No supported add-on files found (.latentstock, .latentpaper, .cube, .latentrecipe)."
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

        for url in expanded {
            do {
                // One registry reload for the whole batch happens in reloadAddons() below.
                let imported = try AddonLibrary.shared.importAddon(from: url, reloadAfter: false)
                switch imported {
                case let .stock(profile, _):
                    stockCount += 1
                    lastSingleDescription = "Stock '\(profile.name)'"
                    stockToSelect = profile.id
                case let .paper(profile, _):
                    paperCount += 1
                    lastSingleDescription = "Paper '\(profile.name)'"
                    readoutToSelect = .print(paperID: profile.id)
                case let .lut(lut, _):
                    lutCount += 1
                    lastSingleDescription = "LUT '\(lut.title)'"
                    readoutToSelect = .lut(id: lut.id)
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

        reloadAddons(triggerRender: false)

        if let recipe = recipeToApply, expanded.count == 1 {
            applyRecipe(recipe)
        } else {
            suppressParameterRender = true
            if let sid = stockToSelect {
                stockID = sid
                if useNativeWB, let s = activeStock {
                    manualKelvin = s.balancedKelvin
                }
            }
            if let r = readoutToSelect {
                readout = r
            }
            suppressParameterRender = false
            if activeFrameID != nil && (stockToSelect != nil || readoutToSelect != nil) {
                onParameterChanged()
            }
        }

        if let err = firstError {
            errorMessage = "Add-on import warning — \(err)"
        }
        let total = stockCount + paperCount + lutCount + recipeCount
        if total == 1, let desc = lastSingleDescription {
            statusNotice = "Imported \(desc)."
        } else if total > 1 {
            var parts: [String] = []
            if stockCount > 0 { parts.append("\(stockCount) stock(s)") }
            if paperCount > 0 { parts.append("\(paperCount) paper(s)") }
            if lutCount > 0 { parts.append("\(lutCount) LUT(s)") }
            if recipeCount > 0 { parts.append("\(recipeCount) recipe(s)") }
            statusNotice = "Imported \(parts.joined(separator: ", "))."
        }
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
        statusNotice = "Applied recipe '\(recipe.name)'."
        pendingExplicitHistoryLabel = "Recipe: \(recipe.name)"
        onParameterChanged()
        pendingExplicitHistoryLabel = nil
    }

    /// Assigns every darkroom parameter from `recipe`. The caller suppresses parameter renders.
    /// `stockID` must be assigned before the white-balance fields (its didSet resets `manualKelvin`).
    private func assignParameters(from recipe: DarkroomRecipe) {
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
        do {
            try AddonLibrary.shared.ensureDirectoriesExist()
        } catch {
            errorMessage = "Could not prepare Recipes folder: \(error.localizedDescription)"
            return
        }

        let panel = NSSavePanel()
        panel.title = "Save Darkroom Recipe"
        panel.directoryURL = AddonLibrary.shared.recipesDirectory
        let baseName = "\(stockID)_recipe"
        panel.nameFieldStringValue = "\(baseName).latentrecipe"
        if let type = UTType(filenameExtension: "latentrecipe") {
            panel.allowedContentTypes = [type]
        }

        guard panel.runModal() == .OK, let url = panel.url else { return }
        let stem = url.deletingPathExtension().lastPathComponent
        let hasIDCharacters = stem.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        let recipeID = hasIDCharacters ? CubeLUT.sanitizeID(stem) : "custom_recipe"
        let recipe = captureRecipe(
            id: recipeID,
            name: stem.isEmpty ? "Custom Recipe" : stem,
            author: NSFullUserName()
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

    private func captureRecipe(id: String, name: String, author: String?) -> DarkroomRecipe {
        DarkroomRecipe(
            schemaVersion: 1,
            id: id,
            name: name,
            author: author,
            stockID: stockID,
            readout: readout,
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
        let panel = NSSavePanel()
        panel.title = "Export Film Stock Template"
        panel.nameFieldStringValue = "\(stockID)_custom.latentstock"
        if let type = UTType(filenameExtension: "latentstock") {
            panel.allowedContentTypes = [type]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try AddonLibrary.shared.exportStockTemplate(from: stockID, to: url)
            statusNotice = "Exported stock template to \(url.lastPathComponent)."
        } catch {
            errorMessage = "Failed to export stock template: \(error.localizedDescription)"
        }
    }

    func removeUserAddon(at url: URL) {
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
            grainMode: previewGrainMode == .crystal ? .fast : previewGrainMode,
            grainScale: grainScale,
            microDirStrength: microDirStrength,
            seed: seed
        )
    }

    /// Full-resolution develop options upgrade `fast` preview grain to full `crystal` simulation.
    var currentDevelopOptions: RenderOptions {
        var opts = currentPreviewOptions
        if opts.grainMode == .fast {
            opts.grainMode = .crystal
        }
        return opts
    }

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
            self.worker = w
            self.metalContext = ctx
            self.gpuInfo = info

            if !pendingLaunchURLs.isEmpty {
                let queued = pendingLaunchURLs
                pendingLaunchURLs.removeAll()
                importFiles(urls: queued)
                if activeFrameID == nil {
                    selectRestoredFrameOrChart()
                }
            } else if activeFrameID == nil {
                selectRestoredFrameOrChart()
            }
            if let warning = catalogLoadWarning {
                errorMessage = warning
                catalogLoadWarning = nil
            }
        } catch {
            self.errorMessage = "Metal initialization failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Frame Import & Selection

    /// Re-selects the frame that was active when the catalog was saved (falling back to the first frame
    /// whose file is present), or loads the HDR test chart when the Light Table has no usable frame.
    private func selectRestoredFrameOrChart() {
        let onDisk = frames.filter { $0.sourceURL != nil && !$0.isOffline }
        if let target = onDisk.first(where: { $0.id == restoredActiveFrameID }) ?? onDisk.first {
            selectFrame(target.id)
        } else {
            loadSyntheticChart()
        }
    }

    func loadSyntheticChart() {
        if let existing = frames.first(where: { $0.sourceURL == nil }) {
            selectFrame(existing.id)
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
        selectFrame(frame.id)
    }

    func importFiles(urls: [URL]) {
        guard !urls.isEmpty else { return }
        if worker == nil {
            pendingLaunchURLs.append(contentsOf: urls)
            return
        }
        let fm = FileManager.default
        let addonOrFolderURLs = urls.filter { url in
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                return true
            }
            return AddonLibrary.supportedAddonExtensions.contains(url.pathExtension.lowercased())
        }
        let rawURLs = urls.filter { Self.supportedRawExtensions.contains($0.pathExtension.lowercased()) }

        if !addonOrFolderURLs.isEmpty {
            importAddons(urls: addonOrFolderURLs)
        }

        guard !rawURLs.isEmpty else {
            if addonOrFolderURLs.isEmpty {
                statusNotice = "Drop a camera RAW file, a pack folder, or a Latent add-on (.latentstock, .latentpaper, .cube, .latentrecipe)."
            }
            return
        }

        var firstAddedID: UUID?
        for url in rawURLs {
            if let existing = frames.first(where: { $0.sourceURL == url }) {
                if firstAddedID == nil { firstAddedID = existing.id }
                continue
            }
            let frame = RollFrame(
                id: UUID(),
                name: url.lastPathComponent,
                sourceURL: url,
                fullWidth: 0,
                fullHeight: 0,
                addedAt: Date(),
                fileRef: CatalogFileRef(url: url)
            )
            frames.append(frame)
            if firstAddedID == nil { firstAddedID = frame.id }
        }
        if let targetID = firstAddedID {
            selectFrame(targetID)
        }
    }

    func applyRawAmbientWB() {
        guard let cct = activeMetadata.asShotKelvin else { return }
        suppressParameterRender = true
        illuminantPreset = .blackbodyDaylight
        useNativeWB = false
        manualKelvin = min(max(cct, 2400.0), 10000.0)
        manualDuv = min(max(activeMetadata.asShotDuv ?? 0.0, -0.015), 0.015)
        suppressParameterRender = false
        pendingExplicitHistoryLabel = "As-Shot White Balance"
        onParameterChanged()
        pendingExplicitHistoryLabel = nil
    }

    private func reloadActiveFrameForDecodeChange(_ frameID: UUID) {
        guard worker != nil, activeFrame?.isOffline != true else { return }
        cancelDevelop()
        showingFullRes = false
        isLoadingFrame = true
        errorMessage = nil
        statusNotice = nil
        loadGeneration &+= 1
        pendingLoadFrameID = frameID
        guard !isLoadingLoopActive else { return }
        isLoadingLoopActive = true
        Task {
            await runFrameLoadLoop()
        }
    }

    func selectFrame(_ frameID: UUID) {
        guard worker != nil, let idx = frames.firstIndex(where: { $0.id == frameID }) else { return }
        commitPendingHistory()
        cancelDevelop()
        errorMessage = nil
        statusNotice = nil
        // Re-check the file on every select: it may have moved (the bookmark follows), vanished, or reappeared.
        if frames[idx].fileRef != nil, frames[idx].resolveFileRefs() {
            scheduleCatalogSave()
        }
        // The outgoing frame's edit is already current (captured on every change); swap in the incoming one
        // before the load starts, which reads decodeMode / highlightMode / the render options.
        applyFrameEdit(frames[idx].edit ?? defaultFrameEdit())
        restoredActiveFrameID = nil
        activeFrameID = frameID
        scheduleCatalogSave()
        showingFullRes = false
        resetZoom()

        loadGeneration &+= 1
        if frames[idx].isOffline {
            pendingLoadFrameID = nil
            isLoadingFrame = false
            displayedAfterTexture = nil
            displayedBeforeTexture = nil
            errorMessage = "File not found: \(frames[idx].sourceURL?.path ?? frames[idx].name)"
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
            guard let idx = frames.firstIndex(where: { $0.id == frameID }) else {
                if activeFrameID == frameID { isLoadingFrame = false }
                continue
            }

            let url = frames[idx].sourceURL
            let brackets = frames[idx].bracketURLs
            let opts = currentPreviewOptions
            let mode = decodeMode
            let hlMode = highlightMode
            let gen = loadGeneration
            do {
                guard let payload = try await worker.loadFrame(
                    frameID: frameID,
                    generation: gen,
                    url: url,
                    bracketURLs: brackets,
                    decodeMode: mode,
                    highlightMode: hlMode,
                    proxyMaxEdge: 1400,
                    initialOptions: opts
                ) else {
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
                self.scheduleThumbnailUpdate()
                self.activeFullSize = (payload.fullWidth, payload.fullHeight)
                self.activeProxySize = (payload.proxyWidth, payload.proxyHeight)
                self.activeMetadata = payload.metadata
                self.displayedBeforeTexture = payload.beforeTex
                self.displayedAfterTexture = payload.afterTex
                self.lastMetrics = payload.metrics
                self.isLoadingFrame = false

                if self.currentPreviewOptions != opts {
                    self.scheduleProxyRender()
                }
                if self.microscopeEnabled {
                    self.scheduleMicroscopeRender()
                }
                if self.is3DMicroscopeOpen {
                    self.scheduleMicroscope3DExtract()
                }
            } catch {
                guard self.activeFrameID == frameID, self.pendingLoadFrameID == nil else {
                    continue
                }
                self.isLoadingFrame = false
                // The file may have disappeared while the app was running: show it as offline, not a LibRaw error.
                if let i = self.frames.firstIndex(where: { $0.id == frameID }), self.frames[i].fileRef != nil {
                    if self.frames[i].resolveFileRefs() { self.scheduleCatalogSave() }
                    if self.frames[i].isOffline {
                        self.displayedAfterTexture = nil
                        self.displayedBeforeTexture = nil
                        self.errorMessage = "File not found: \(self.frames[i].sourceURL?.path ?? self.frames[i].name)"
                        continue
                    }
                }
                self.errorMessage = "Failed to load frame: \(error.localizedDescription)"
            }
        }
    }

    /// Removes a frame from the Light Table and the catalog. The photo file on disk is never touched.
    func removeFrame(_ frameID: UUID) {
        commitPendingHistory()
        guard let idx = frames.firstIndex(where: { $0.id == frameID }) else { return }
        let wasActive = frameID == activeFrameID
        frames.remove(at: idx)
        catalogStore.removePreview(for: frameID)
        thumbnails[frameID] = nil
        if wasActive {
            cancelDevelop()
            if frames.isEmpty {
                loadSyntheticChart()
            } else {
                selectFrame(frames[min(idx, frames.count - 1)].id)
            }
        }
        scheduleCatalogSave()
    }

    /// Points an offline frame at a new file location. Only the stored reference changes; photo files are never touched.
    func locateFrame(_ frameID: UUID) {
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
        // Re-find the frame: the modal run may have changed the list.
        guard let i = frames.firstIndex(where: { $0.id == frameID }) else { return }

        let chosenPath = chosen.standardizedFileURL.path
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
        scheduleCatalogSave()

        if !frames[i].isOffline, frameID == activeFrameID || !isLoadingFrame {
            selectFrame(frameID)
        }
        if !stillMissing.isEmpty {
            errorMessage = "Still missing: \(stillMissing.joined(separator: ", "))"
        }
    }

    func presentMergeBracketsPanel() {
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
        statusNotice = "Merging \(urls.count) exposure brackets into unbounded HDR…"
        selectFrame(frame.id)
    }

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = "Open Camera RAW or HDR (EXR / Float TIFF)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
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

    private func onParameterChanged() {
        guard !suppressParameterRender else { return }
        if !suppressEditCapture {
            captureActiveFrameEdit()
        }
        showingFullRes = false
        statusNotice = nil
        scheduleProxyRender()
        if microscopeEnabled {
            scheduleMicroscopeRender()
        }
        if is3DMicroscopeOpen {
            scheduleMicroscope3DExtract()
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

    // MARK: - Full-Resolution Crystal Develop & Export

    func developFullResolution() {
        guard let worker, let frameID = activeFrameID, !isDeveloping, !isLoadingFrame else { return }
        let cancelFlag = AtomicCancelFlag()
        let jobToken = UUID()
        activeCancelFlag = cancelFlag
        activeJobToken = jobToken
        isDeveloping = true
        developProgress = 0.0
        developBannerText = "Developing silver halide crystals…"
        errorMessage = nil
        statusNotice = nil

        let opts = currentDevelopOptions

        Task {
            do {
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
            } catch {
                guard self.activeJobToken == jobToken else { return }
                self.isDeveloping = false
                self.activeCancelFlag = nil
                self.activeJobToken = nil
                self.errorMessage = "Develop failed: \(error.localizedDescription)"
            }
        }
    }

    func cancelDevelop() {
        activeCancelFlag?.cancel()
        activeCancelFlag = nil
    }

    @MainActor
    private final class SavePanelFormatSync: NSObject {
        weak var panel: NSSavePanel?
        weak var popup: NSPopUpButton?

        init(panel: NSSavePanel, popup: NSPopUpButton) {
            self.panel = panel
            self.popup = popup
        }

        @objc func formatChanged(_ sender: NSPopUpButton) {
            guard let panel else { return }
            let isPNG = (sender.indexOfSelectedItem == 2)
            let targetExt = isPNG ? "png" : "tiff"
            panel.allowedContentTypes = [isPNG ? .png : .tiff]

            let currentName = panel.nameFieldStringValue
            let stem = (currentName as NSString).deletingPathExtension
            let updated = stem.isEmpty ? "export.\(targetExt)" : "\(stem).\(targetExt)"
            panel.nameFieldStringValue = updated
        }
    }

    func presentExportPanel() {
        guard let worker, let frameID = activeFrameID, !isDeveloping, !isLoadingFrame else { return }
        let panel = NSSavePanel()
        panel.title = "Export Developed Image"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.tiff]

        let baseName: String
        if let url = activeFrame?.sourceURL {
            baseName = url.deletingPathExtension().lastPathComponent
        } else {
            baseName = "latent_chart"
        }
        panel.nameFieldStringValue = "\(baseName)_\(stockID).tiff"

        // Format picker accessory view (live-syncs NSSavePanel extension & UTType so overwrite confirmation matches final file)
        let formatPopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 250, height: 26), pullsDown: false)
        formatPopup.addItems(withTitles: [
            "TIFF 16-bit (Display P3)",
            "TIFF 32-bit Float (Linear P3)",
            "PNG 16-bit (Display P3)"
        ])
        let formatSync = SavePanelFormatSync(panel: panel, popup: formatPopup)
        formatPopup.target = formatSync
        formatPopup.action = #selector(SavePanelFormatSync.formatChanged(_:))

        let label = NSTextField(labelWithString: "Format:")
        let stack = NSStackView(views: [label, formatPopup])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        panel.accessoryView = stack

        let response = withExtendedLifetime(formatSync) {
            panel.runModal()
        }
        guard response == .OK, let outURL = panel.url else { return }
        guard !isDeveloping, !isLoadingFrame, activeFrameID == frameID else { return }

        let format: ExportFormat
        switch formatPopup.indexOfSelectedItem {
        case 1:
            format = .tiff32
        case 2:
            format = .png16
        default:
            format = .tiff16
        }

        let cancelFlag = AtomicCancelFlag()
        let jobToken = UUID()
        activeCancelFlag = cancelFlag
        activeJobToken = jobToken
        isDeveloping = true
        developProgress = 0.0
        developBannerText = "Exporting \(format.rawValue.uppercased())…"
        errorMessage = nil

        let opts = currentDevelopOptions

        Task {
            do {
                _ = try await worker.exportImage(
                    frameID: frameID,
                    to: outURL,
                    format: format,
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
                guard self.activeJobToken == jobToken else { return }
                self.isDeveloping = false
                self.activeCancelFlag = nil
                self.activeJobToken = nil
                self.statusNotice = "Exported \(outURL.lastPathComponent)"
            } catch FilmPipelineError.cancelled {
                guard self.activeJobToken == jobToken else { return }
                self.isDeveloping = false
                self.activeCancelFlag = nil
                self.activeJobToken = nil
                self.statusNotice = "Export cancelled"
            } catch {
                guard self.activeJobToken == jobToken else { return }
                self.isDeveloping = false
                self.activeCancelFlag = nil
                self.activeJobToken = nil
                self.errorMessage = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Viewport Controls

    func toggleBeforeAfter() {
        compareMode = (compareMode == .before) ? .after : .before
    }

    func resetZoom() {
        transform = ViewportTransform(zoom: 1.0, pan: .zero)
    }

    func setZoom(_ factor: Float, actualPixels: Bool) {
        guard actualPixels, let tex = displayedAfterTexture?.texture,
              viewportSize.width > 10, viewportSize.height > 10 else {
            transform = ViewportTransform(zoom: max(1.0, factor), pan: .zero)
            return
        }
        let scale = Float(NSScreen.main?.backingScaleFactor ?? 2.0)
        let vpW = Float(viewportSize.width) * scale
        let vpH = Float(viewportSize.height) * scale
        let fitW = min(vpW, vpH * Float(tex.width) / Float(max(tex.height, 1)))
        let oneToOneZoom = Float(tex.width) / max(fitW, 1.0)
        let target = max(1.0, min(12.0, oneToOneZoom * factor))
        transform = ViewportTransform(zoom: target, pan: transform.pan)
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

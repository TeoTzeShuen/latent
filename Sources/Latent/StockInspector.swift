import CoreGraphics
import FilmSimCore
import Foundation
import Observation

enum InspectorPhotoSource: Sendable {
    case activeProxy(frameID: UUID, key: ProxyCacheKey)
    case image(key: ProxyCacheKey, image: LinearImage)
    case syntheticChart
}

enum InspectorPhotoCacheKey: Equatable, Sendable {
    case activeProxy(ProxyCacheKey)
    case image(ProxyCacheKey)
    case syntheticChart
}

struct InspectorGrainPatches: Sendable {
    let grain: CGImage
    let structure: CGImage
}

private struct DefaultPhotoCacheKey: Equatable, Sendable {
    let sourceKey: InspectorPhotoCacheKey
    let options: RenderOptions
    let crop: FrameCrop?
}

/// Manages debounced, cancellable off-main-thread rendering and per-stock grain caching for the Stock window inspector.
@MainActor
@Observable
final class StockInspector {
    static let grainFovMm: Float = 0.4
    static let structureFovMm: Float = 0.1
    static let patchOutputSize = 400
    static let photoMaxLongEdge = 800

    @ObservationIgnored weak var model: DarkroomViewModel?

    /// True only while the Stock window is open and the inspector panel is shown. Nothing renders while false.
    var isActive: Bool = false {
        didSet {
            guard isActive != oldValue else { return }
            if isActive {
                applyCachedGrainIfAvailable()
                scheduleRender()
            } else {
                cancelPendingAndInFlight()
            }
        }
    }

    var selectedStockID: String? {
        didSet {
            guard selectedStockID != oldValue else { return }
            applyCachedGrainIfAvailable()
            if isActive {
                scheduleRender()
            } else {
                cancelPendingAndInFlight()
            }
        }
    }

    private(set) var photoImage: CGImage?
    private(set) var defaultPhotoImage: CGImage?
    private(set) var grainImage: CGImage?
    private(set) var structureImage: CGImage?
    private(set) var isPhotoDimmed: Bool = false
    private(set) var isGrainDimmed: Bool = false

    @ObservationIgnored var debounceSeconds: Double = 0.15
    @ObservationIgnored var dimDelaySeconds: Double = 0.3
    @ObservationIgnored var parameterRefreshDelaySeconds: Double = 0.6

    /// Grain and structure patches kept in memory per stock ID until add-ons are reloaded.
    @ObservationIgnored private(set) var grainCache: [String: InspectorGrainPatches] = [:]
    @ObservationIgnored private var defaultPhotoCache: (key: DefaultPhotoCacheKey, image: CGImage)?

    @ObservationIgnored private(set) var renderedPhotoStockID: String?
    @ObservationIgnored private(set) var photoRenderCount: Int = 0
    @ObservationIgnored private(set) var grainRenderCount: Int = 0

    @ObservationIgnored private var needsWorkerCacheClear = false
    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var photoDimTask: Task<Void, Never>?
    @ObservationIgnored private var grainDimTask: Task<Void, Never>?
    @ObservationIgnored private var renderGeneration: UInt64 = 0

    func scheduleRender() {
        scheduleRender(debounce: debounceSeconds, photoOnly: false)
    }

    /// Reschedules only the photo render after a Darkroom slider/parameter change, leaving grain patches untouched.
    func schedulePhotoRefresh() {
        guard isActive, let stockID = selectedStockID else { return }
        let needsGrain = grainCache[stockID] == nil
        scheduleRender(debounce: parameterRefreshDelaySeconds, photoOnly: !needsGrain)
    }

    func handleAddonsReloaded() {
        grainCache.removeAll()
        defaultPhotoCache = nil
        needsWorkerCacheClear = true
        if isActive {
            scheduleRender()
        } else {
            cancelPendingAndInFlight()
        }
    }

    func cancelPendingAndInFlight() {
        renderGeneration &+= 1
        renderTask?.cancel()
        renderTask = nil
        photoDimTask?.cancel()
        photoDimTask = nil
        grainDimTask?.cancel()
        grainDimTask = nil
        isPhotoDimmed = false
        isGrainDimmed = false
    }

    private func applyCachedGrainIfAvailable() {
        guard let stockID = selectedStockID, let cached = grainCache[stockID] else { return }
        grainDimTask?.cancel()
        grainDimTask = nil
        isGrainDimmed = false
        grainImage = cached.grain
        structureImage = cached.structure
    }

    private func scheduleRender(debounce: Double, photoOnly: Bool) {
        cancelPendingAndInFlight()
        guard isActive, let stockID = selectedStockID else { return }
        let generation = renderGeneration
        renderTask = Task { [weak self] in
            if debounce > 0 {
                try? await Task.sleep(for: .seconds(debounce))
            }
            guard let self, self.isStillCurrent(generation, stockID: stockID) else { return }
            await self.runRender(stockID: stockID, generation: generation, photoOnly: photoOnly)
        }
    }

    private func isStillCurrent(_ generation: UInt64, stockID: String) -> Bool {
        !Task.isCancelled && isActive && renderGeneration == generation && selectedStockID == stockID
    }

    private func startPhotoDimTimer(generation: UInt64, stockID: String) {
        guard photoImage != nil else { return }
        let delay = dimDelaySeconds
        photoDimTask?.cancel()
        photoDimTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, self.isStillCurrent(generation, stockID: stockID) else { return }
            self.isPhotoDimmed = true
        }
    }

    private func stopPhotoDimTimer(generation: UInt64) {
        guard renderGeneration == generation else { return }
        photoDimTask?.cancel()
        photoDimTask = nil
        isPhotoDimmed = false
    }

    private func startGrainDimTimer(generation: UInt64, stockID: String) {
        guard grainImage != nil || structureImage != nil else { return }
        let delay = dimDelaySeconds
        grainDimTask?.cancel()
        grainDimTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, self.isStillCurrent(generation, stockID: stockID) else { return }
            self.isGrainDimmed = true
        }
    }

    private func stopGrainDimTimer(generation: UInt64) {
        guard renderGeneration == generation else { return }
        grainDimTask?.cancel()
        grainDimTask = nil
        isGrainDimmed = false
    }

    private func runRender(stockID: String, generation: UInt64, photoOnly: Bool) async {
        guard let model, let worker = model.worker else { return }
        guard isStillCurrent(generation, stockID: stockID) else { return }

        if needsWorkerCacheClear {
            needsWorkerCacheClear = false
            await worker.clearInspectorCaches()
            guard isStillCurrent(generation, stockID: stockID) else { return }
        }

        // 1. Photo first (and default comparison photo). Skip photo while Darkroom/Export is mid-load so we never flash synthetic chart.
        let waitingForLoad = (model.library.tab != .lightTable && model.isLoadingFrame)
        if !waitingForLoad {
            startPhotoDimTimer(generation: generation, stockID: stockID)
            let target = model.inspectorPhotoTarget(stockID: stockID)
            var effectiveSource: InspectorPhotoSource = .syntheticChart
            var effectiveSourceKey: InspectorPhotoCacheKey = .syntheticChart
            var effectiveOptions = target.options
            var effectiveCrop = target.crop
            var usedSyntheticFallback = (target.frameID == nil)

            if let frameID = target.frameID {
                if let resolved = await model.inspectorPhotoSource(for: frameID) {
                    effectiveSource = resolved.source
                    effectiveSourceKey = resolved.key
                } else {
                    usedSyntheticFallback = true
                    effectiveOptions = model.inspectorSyntheticOptions(stockID: stockID)
                    effectiveCrop = nil
                }
                guard isStillCurrent(generation, stockID: stockID) else { return }
            }

            var renderedPhoto: CGImage?
            do {
                renderedPhoto = try await worker.renderInspectorPhoto(
                    source: effectiveSource,
                    options: effectiveOptions,
                    crop: effectiveCrop,
                    maxLongEdge: Self.photoMaxLongEdge
                )
            } catch {
                renderedPhoto = nil
            }
            guard isStillCurrent(generation, stockID: stockID) else { return }

            if renderedPhoto == nil, !usedSyntheticFallback {
                usedSyntheticFallback = true
                effectiveSource = .syntheticChart
                effectiveSourceKey = .syntheticChart
                effectiveOptions = model.inspectorSyntheticOptions(stockID: stockID)
                effectiveCrop = nil
                renderedPhoto = try? await worker.renderInspectorPhoto(
                    source: .syntheticChart,
                    options: effectiveOptions,
                    crop: nil,
                    maxLongEdge: Self.photoMaxLongEdge
                )
                guard isStillCurrent(generation, stockID: stockID) else { return }
            }

            stopPhotoDimTimer(generation: generation)
            if let renderedPhoto {
                photoImage = renderedPhoto
                renderedPhotoStockID = stockID
                photoRenderCount += 1

                let defaultStockID = model.defaultStockID
                var defaultOptions = usedSyntheticFallback
                    ? model.inspectorSyntheticOptions(stockID: defaultStockID)
                    : effectiveOptions
                defaultOptions.stockID = defaultStockID
                defaultOptions.grainMode = .none
                let defaultKey = DefaultPhotoCacheKey(sourceKey: effectiveSourceKey, options: defaultOptions, crop: effectiveCrop)

                if stockID == defaultStockID {
                    defaultPhotoCache = (defaultKey, renderedPhoto)
                    defaultPhotoImage = renderedPhoto
                } else if let cached = defaultPhotoCache, cached.key == defaultKey {
                    defaultPhotoImage = cached.image
                } else {
                    let defaultImg = try? await worker.renderInspectorPhoto(
                        source: effectiveSource,
                        options: defaultOptions,
                        crop: effectiveCrop,
                        maxLongEdge: Self.photoMaxLongEdge
                    )
                    guard isStillCurrent(generation, stockID: stockID) else { return }
                    if let defaultImg {
                        defaultPhotoCache = (defaultKey, defaultImg)
                        defaultPhotoImage = defaultImg
                    }
                }
            }
        }

        // 2. Grain (0.4 mm) then structure (0.1 mm), unless already cached or photo-only refresh.
        guard !photoOnly else { return }
        if let cached = grainCache[stockID] {
            grainImage = cached.grain
            structureImage = cached.structure
            stopGrainDimTimer(generation: generation)
            return
        }

        guard isStillCurrent(generation, stockID: stockID) else { return }
        startGrainDimTimer(generation: generation, stockID: stockID)

        let grainPatch = try? await worker.renderInspectorGrainPatch(
            stockID: stockID,
            fovMm: Self.grainFovMm,
            outputSize: Self.patchOutputSize
        )
        guard isStillCurrent(generation, stockID: stockID) else { return }

        let structurePatch = try? await worker.renderInspectorGrainPatch(
            stockID: stockID,
            fovMm: Self.structureFovMm,
            outputSize: Self.patchOutputSize
        )
        guard isStillCurrent(generation, stockID: stockID) else { return }

        stopGrainDimTimer(generation: generation)
        if let grainPatch, let structurePatch {
            grainCache[stockID] = InspectorGrainPatches(grain: grainPatch, structure: structurePatch)
            grainImage = grainPatch
            structureImage = structurePatch
            grainRenderCount += 1
        }
    }
}

extension DarkroomViewModel {
    /// The frame the Stock inspector previews: open photo in Darkroom/Export, focused photo on the Light Table.
    var inspectorFrameID: UUID? {
        switch library.tab {
        case .darkroom, .export: activeFrameID
        case .lightTable: library.focusID
        }
    }

    /// Standard settings on the synthetic chart for a film (no grain, no crop).
    func inspectorSyntheticOptions(stockID targetStockID: String) -> RenderOptions {
        var options = defaultFrameEdit().settings.renderOptions(grainMode: .none)
        options.stockID = targetStockID
        return options
    }

    /// Resolves which frame (if any), render options, and crop the Stock inspector should use for `targetStockID`.
    /// Returns `frameID == nil` when no readable photo is available (synthetic chart with standard settings).
    func inspectorPhotoTarget(stockID targetStockID: String) -> (frameID: UUID?, options: RenderOptions, crop: FrameCrop?) {
        guard let id = inspectorFrameID,
              let frame = library.frame(id),
              !frame.isOffline,
              !previewFailures.contains(id)
        else {
            return (nil, inspectorSyntheticOptions(stockID: targetStockID), nil)
        }
        var options: RenderOptions
        let targetCrop: FrameCrop?
        if library.tab == .lightTable {
            options = batchRenderOptions(for: frame.edit ?? defaultFrameEdit()) ?? currentPreviewOptions
            targetCrop = frame.edit?.crop
        } else {
            options = currentPreviewOptions
            targetCrop = crop
        }
        options.stockID = targetStockID
        options.grainMode = .none
        return (id, options, targetCrop)
    }

    func inspectorPhotoSource(for frameID: UUID) async -> (source: InspectorPhotoSource, key: InspectorPhotoCacheKey)? {
        if library.tab == .lightTable {
            guard let small = await smallCopy(of: frameID) else { return nil }
            return (.image(key: small.key, image: small.image), .image(small.key))
        }
        let key = ProxyCacheKey(frameID: frameID, decodeMode: decodeMode, highlightMode: highlightMode, stamp: loadedStamp)
        return (.activeProxy(frameID: frameID, key: key), .activeProxy(key))
    }
}

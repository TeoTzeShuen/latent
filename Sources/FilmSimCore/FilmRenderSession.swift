import Foundation
import Metal

/// Caches a full-resolution developed `LinearImage` keyed by frame ID, render options, and
/// `AddonLibrary.revision` so exports reuse an up-to-date develop pass and automatically invalidate
/// whenever options change or user add-ons (stocks, papers, LUTs) are reloaded.
public struct DevelopedExportCache: Sendable {
    public private(set) var image: LinearImage?
    public private(set) var frameID: UUID?
    public private(set) var options: RenderOptions?
    public private(set) var addonsRevision: UInt64?

    public init() {}

    public mutating func store(
        image: LinearImage,
        frameID: UUID,
        options: RenderOptions,
        addonsRevision: UInt64
    ) {
        self.image = image
        self.frameID = frameID
        self.options = options
        self.addonsRevision = addonsRevision
    }

    public func cachedImage(
        frameID: UUID,
        options: RenderOptions,
        addonsRevision: UInt64
    ) -> LinearImage? {
        guard self.frameID == frameID,
              self.options == options,
              self.addonsRevision == addonsRevision else {
            return nil
        }
        return image
    }

    public mutating func invalidateIfOptionsDiffer(from options: RenderOptions) {
        if self.options != options {
            clear()
        }
    }

    public mutating func clear() {
        image = nil
        frameID = nil
        options = nil
        addonsRevision = nil
    }
}

/// GPU-resident rendering session for a loaded `LinearImage`.
/// Eliminates per-frame CPU->GPU uploads, caches baked stock LUTs and macro density textures across slider
/// interactions, and renders directly into filterable `.rgba16Float` Metal textures for zero-copy `CAMetalLayer` display.
public final class FilmRenderSession: @unchecked Sendable {
    private struct StockCacheKey: Equatable {
        let stockID: String
        let readout: ReadoutMode
        let viewingKelvin: Float?
        let enableDIR: Bool
        let pushPullStops: Float
        let scannerProfile: ScannerProfile
        let lutInputSpace: CubeLUTInputSpace
        let callierSpecularity: Float
        let addonsRevision: UInt64
    }

    private struct MacroCacheKey: Equatable {
        let stockID: String
        let exposureEV: Float
        let whiteBalanceKelvin: Float?
        let whiteBalanceDuv: Float?
        let illuminantPreset: SceneIlluminantPreset
        let opticalFilter: OpticalFilter
        let halationScale: Float
        let halationModel: HalationModel
        let chiefRayTilt: Bool
        let gauge: FilmGauge
        let enableDIR: Bool
        let developerExhaustion: Float
        let shutterSeconds: Float?
        let pushPullStops: Float
        let addonsRevision: UInt64
    }

    /// The post-grain density depends only on the macro density and the grain settings (not on readout or contrast).
    private struct GrainCacheKey: Equatable {
        let macro: MacroCacheKey
        let grainMode: GrainMode
        let grainScale: Float
        let microDirStrength: Float
        let seed: UInt32
    }

    public let pipeline: FilmPipeline
    public let width: Int
    public let height: Int
    public let colorSpace: WorkingColorSpace
    public let metadata: RawImageMetadata
    /// Full-precision scene-linear input texture (`.rgba32Float`) resident on GPU.
    public let inputTexture: MTLTexture
    /// Linearly-filterable `.rgba16Float` copy of the input texture for Before/After `CAMetalLayer` presentation.
    public let beforeDisplayTexture: MTLTexture

    /// Guards the cache fields below; each key/value pair is always read and written together under it.
    /// Rendering work itself runs outside the lock.
    private let cacheLock = NSLock()
    private var cachedStockKey: StockCacheKey?
    private var cachedPrepared: PreparedStock?
    private var cachedMacroKey: MacroCacheKey?
    private var cachedMacroTex: MTLTexture?
    private var cachedGrainKey: GrainCacheKey?
    private var cachedGrain: (texture: MTLTexture, simulatedCrystals: UInt64)?

    public init(pipeline: FilmPipeline, image: LinearImage) throws {
        self.pipeline = pipeline
        self.width = image.width
        self.height = image.height
        self.colorSpace = image.colorSpace
        self.metadata = image.metadata
        self.inputTexture = try pipeline.uploadInputTexture(from: image)
        self.beforeDisplayTexture = try pipeline.copyToDisplayTexture(self.inputTexture)
    }

    /// Renders directly into a GPU `.rgba16Float` display texture with zero CPU readback.
    public func renderTexture(
        options: RenderOptions,
        progress: ((Float) -> Void)? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> (texture: MTLTexture, metrics: RenderMetrics) {
        let t0 = CFAbsoluteTimeGetCurrent()
        if isCancelled?() == true { throw FilmPipelineError.cancelled }

        let prepared = try getOrPrepareStock(options: options)
        let (macroTex, macroGpuMs, ranMacro) = try getOrRunMacroDensity(prepared: prepared, options: options)
        if isCancelled?() == true { throw FilmPipelineError.cancelled }

        let grain = try getOrRunGrain(
            macroTex: macroTex,
            prepared: prepared,
            options: options,
            progress: progress,
            isCancelled: isCancelled
        )
        let finalDensityTex = grain.texture
        let grainGpuMs = grain.gpuMs
        let simulatedCrystals = grain.simulatedCrystals
        var totalGpuMs = macroGpuMs + grainGpuMs
        var cmdCount = (ranMacro ? 1 : 0) + grain.cmdCount

        if isCancelled?() == true { throw FilmPipelineError.cancelled }

        let (outTex, readoutMs) = try pipeline.runSpectralReadoutToTexture(
            densityTex: finalDensityTex,
            toneShift: try pipeline.grainToneShift(macroDensityTex: macroTex, prepared: prepared, options: options),
            prepared: prepared,
            scanContrast: options.scanContrast,
            enlargerMtfSigmaMm: options.enlargerMtfSigmaMm,
            enlargerFlare: options.enlargerFlare,
            pxPerMm: FilmPipeline.pxPerMm(width: width, height: height, gauge: options.gauge),
            pixelFormat: .rgba16Float,
            storage: .private
        )
        totalGpuMs += readoutMs
        cmdCount += 1

        let t1 = CFAbsoluteTimeGetCurrent()
        return (
            outTex,
            RenderMetrics(
                width: width,
                height: height,
                gpuMilliseconds: totalGpuMs,
                grainMilliseconds: grainGpuMs,
                totalMilliseconds: (t1 - t0) * 1000.0,
                simulatedCrystals: simulatedCrystals,
                commandBufferCount: cmdCount
            )
        )
    }

    /// Renders full-precision 32-bit `LinearImage` (for export) AND a filterable `.rgba16Float` display texture in one pass.
    public func renderImageAndDisplayTexture(
        options: RenderOptions,
        progress: ((Float) -> Void)? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> (image: LinearImage, displayTexture: MTLTexture, metrics: RenderMetrics) {
        let t0 = CFAbsoluteTimeGetCurrent()
        if isCancelled?() == true { throw FilmPipelineError.cancelled }

        let prepared = try getOrPrepareStock(options: options)
        let (macroTex, macroGpuMs, ranMacro) = try getOrRunMacroDensity(prepared: prepared, options: options)
        if isCancelled?() == true { throw FilmPipelineError.cancelled }

        let grain = try getOrRunGrain(
            macroTex: macroTex,
            prepared: prepared,
            options: options,
            progress: progress,
            isCancelled: isCancelled
        )
        let finalDensityTex = grain.texture
        let grainGpuMs = grain.gpuMs
        let simulatedCrystals = grain.simulatedCrystals
        var totalGpuMs = macroGpuMs + grainGpuMs
        var cmdCount = (ranMacro ? 1 : 0) + grain.cmdCount

        if isCancelled?() == true { throw FilmPipelineError.cancelled }

        let (outTex32, readoutMs) = try pipeline.runSpectralReadoutToTexture(
            densityTex: finalDensityTex,
            toneShift: try pipeline.grainToneShift(macroDensityTex: macroTex, prepared: prepared, options: options),
            prepared: prepared,
            scanContrast: options.scanContrast,
            enlargerMtfSigmaMm: options.enlargerMtfSigmaMm,
            enlargerFlare: options.enlargerFlare,
            pxPerMm: FilmPipeline.pxPerMm(width: width, height: height, gauge: options.gauge),
            pixelFormat: .rgba32Float,
            storage: .shared
        )
        let displayTex = try pipeline.copyToDisplayTexture(outTex32)
        let pixels = pipeline.readback(outTex32, width: width, height: height)
        totalGpuMs += readoutMs
        cmdCount += 1

        let t1 = CFAbsoluteTimeGetCurrent()
        return (
            LinearImage(width: width, height: height, colorSpace: colorSpace, pixels: pixels),
            displayTex,
            RenderMetrics(
                width: width,
                height: height,
                gpuMilliseconds: totalGpuMs,
                grainMilliseconds: grainGpuMs,
                totalMilliseconds: (t1 - t0) * 1000.0,
                simulatedCrystals: simulatedCrystals,
                commandBufferCount: cmdCount
            )
        )
    }

    /// Renders a live Grain Microscope patch directly into an `.rgba16Float` display texture,
    /// reusing the cached macro density texture whenever macro options are unchanged.
    public func renderMicroscopeTexture(
        options: RenderOptions,
        centerNormX: Float = 0.5,
        centerNormY: Float = 0.5,
        fovMm: Float = 0.35,
        outputSize: Int = 512
    ) throws -> (texture: MTLTexture, metrics: RenderMetrics) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let prepared = try getOrPrepareStock(options: options)
        let (macroTex, macroGpuMs, ranMacro) = try getOrRunMacroDensity(prepared: prepared, options: options)
        let (microDensityTex, microMs, crystalsInPatch, microCmdCount) = try pipeline.runMicroscopePass(
            macroDensityTex: macroTex,
            filmWidth: width,
            filmHeight: height,
            prepared: prepared,
            options: options,
            centerNormX: centerNormX,
            centerNormY: centerNormY,
            fovMm: fovMm,
            outputSize: outputSize
        )
        let (outTex, readoutMs) = try pipeline.runSpectralReadoutToTexture(
            densityTex: microDensityTex,
            prepared: prepared,
            scanContrast: options.scanContrast,
            enlargerMtfSigmaMm: options.enlargerMtfSigmaMm,
            enlargerFlare: options.enlargerFlare,
            pxPerMm: Float(outputSize) / max(fovMm.isFinite ? fovMm : 0.35, 0.05),
            pixelFormat: .rgba16Float,
            storage: .private
        )
        let t1 = CFAbsoluteTimeGetCurrent()
        return (
            outTex,
            RenderMetrics(
                width: outputSize,
                height: outputSize,
                gpuMilliseconds: macroGpuMs + microMs + readoutMs,
                grainMilliseconds: microMs,
                totalMilliseconds: (t1 - t0) * 1000.0,
                simulatedCrystals: crystalsInPatch,
                commandBufferCount: (ranMacro ? 1 : 0) + microCmdCount + 1
            )
        )
    }

    // MARK: - Cache Helpers

    func getOrPrepareStock(options: RenderOptions) throws -> PreparedStock {
        let key = StockCacheKey(
            stockID: options.stockID,
            readout: options.readout,
            viewingKelvin: options.viewingKelvin,
            enableDIR: options.enableDIR,
            pushPullStops: options.pushPullStops,
            scannerProfile: options.scannerProfile,
            lutInputSpace: options.lutInputSpace,
            callierSpecularity: options.callierSpecularity,
            addonsRevision: pipeline.addons.revision
        )
        let cached: PreparedStock? = cacheLock.withLock {
            cachedStockKey == key ? cachedPrepared : nil
        }
        if let prepared = cached {
            return prepared
        }
        let prepared = try pipeline.prepareStock(options: options, colorSpace: colorSpace)
        cacheLock.withLock {
            cachedStockKey = key
            cachedPrepared = prepared
        }
        return prepared
    }

    private func macroCacheKey(options: RenderOptions) -> MacroCacheKey {
        MacroCacheKey(
            stockID: options.stockID,
            exposureEV: options.exposureEV,
            whiteBalanceKelvin: options.whiteBalanceKelvin,
            whiteBalanceDuv: options.whiteBalanceDuv,
            illuminantPreset: options.illuminantPreset,
            opticalFilter: options.opticalFilter,
            halationScale: options.halationScale,
            halationModel: options.halationModel,
            chiefRayTilt: options.chiefRayTilt,
            gauge: options.gauge,
            enableDIR: options.enableDIR,
            developerExhaustion: options.developerExhaustion,
            shutterSeconds: options.shutterSeconds ?? metadata.shutterSeconds,
            pushPullStops: options.pushPullStops,
            addonsRevision: pipeline.addons.revision
        )
    }

    func getOrRunMacroDensity(
        prepared: PreparedStock,
        options: RenderOptions
    ) throws -> (texture: MTLTexture, gpuMs: Double, ranMacro: Bool) {
        let key = macroCacheKey(options: options)
        let cached: MTLTexture? = cacheLock.withLock {
            cachedMacroKey == key ? cachedMacroTex : nil
        }
        if let macroTex = cached {
            return (macroTex, 0.0, false)
        }
        let (macroTex, gpuMs) = try pipeline.runMacroDensity(
            inputTex: inputTexture,
            colorSpace: colorSpace,
            prepared: prepared,
            options: options,
            ambientReferenceD65: metadata.decodeMode == .physicalAmbient,
            sourceShutterSeconds: metadata.shutterSeconds,
            sourceFocalLengthMm: metadata.focalLengthIn35mm ?? metadata.focalLengthMm
        )
        cacheLock.withLock {
            cachedMacroKey = key
            cachedMacroTex = macroTex
        }
        return (macroTex, gpuMs, true)
    }

    /// Returns the post-grain density for `macroTex` (or `macroTex` itself when grain is off), reusing the cached
    /// result when only readout or scan contrast changed.
    private func getOrRunGrain(
        macroTex: MTLTexture,
        prepared: PreparedStock,
        options: RenderOptions,
        progress: ((Float) -> Void)?,
        isCancelled: (() -> Bool)?
    ) throws -> (texture: MTLTexture, gpuMs: Double, simulatedCrystals: UInt64, cmdCount: Int) {
        guard FilmPipeline.shouldRunGrain(prepared: prepared, options: options) else {
            progress?(1.0)
            return (macroTex, 0.0, 0, 0)
        }
        let key = GrainCacheKey(
            macro: macroCacheKey(options: options),
            grainMode: options.grainMode,
            grainScale: options.grainScale,
            microDirStrength: options.microDirStrength,
            seed: options.seed
        )
        let cached = cacheLock.withLock {
            cachedGrainKey == key ? cachedGrain : nil
        }
        if let cached {
            progress?(1.0)
            return (cached.texture, 0.0, cached.simulatedCrystals, 0)
        }
        let result = try pipeline.runGrainPass(
            macroDensityTex: macroTex,
            prepared: prepared,
            options: options,
            progress: progress,
            isCancelled: isCancelled
        )
        cacheLock.withLock {
            cachedGrainKey = key
            cachedGrain = (result.texture, result.simulatedCrystals)
        }
        return (result.texture, result.grainGpuMs, result.simulatedCrystals, result.cmdCount)
    }
}

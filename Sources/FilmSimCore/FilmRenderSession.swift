import Foundation
import Metal

/// GPU-resident rendering session for a loaded `LinearImage`.
/// Eliminates per-frame CPU->GPU uploads, caches baked stock LUTs and macro density textures across slider
/// interactions, and renders directly into filterable `.rgba16Float` Metal textures for zero-copy `CAMetalLayer` display.
public final class FilmRenderSession: @unchecked Sendable {
    private struct StockCacheKey: Equatable {
        let stockID: String
        let readout: ReadoutMode
        let enableDIR: Bool
        let scanContrast: Float
        let addonsRevision: UInt64
    }

    private struct MacroCacheKey: Equatable {
        let stockID: String
        let exposureEV: Float
        let whiteBalanceKelvin: Float?
        let halationScale: Float
        let gauge: FilmGauge
        let enableDIR: Bool
        let addonsRevision: UInt64
    }

    public let pipeline: FilmPipeline
    public let width: Int
    public let height: Int
    public let colorSpace: WorkingColorSpace
    /// Full-precision scene-linear input texture (`.rgba32Float`) resident on GPU.
    public let inputTexture: MTLTexture
    /// Linearly-filterable `.rgba16Float` copy of the input texture for Before/After `CAMetalLayer` presentation.
    public let beforeDisplayTexture: MTLTexture

    /// Guards the four cache fields below; each key/value pair is always read and written together under it.
    /// Rendering work itself runs outside the lock.
    private let cacheLock = NSLock()
    private var cachedStockKey: StockCacheKey?
    private var cachedPrepared: PreparedStock?
    private var cachedMacroKey: MacroCacheKey?
    private var cachedMacroTex: MTLTexture?

    public init(pipeline: FilmPipeline, image: LinearImage) throws {
        self.pipeline = pipeline
        self.width = image.width
        self.height = image.height
        self.colorSpace = image.colorSpace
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

        var totalGpuMs = macroGpuMs
        var grainGpuMs = 0.0
        var cmdCount = ranMacro ? 1 : 0
        var simulatedCrystals: UInt64 = 0

        let finalDensityTex: MTLTexture
        let useGrain = FilmPipeline.shouldRunGrain(prepared: prepared, options: options)
        if useGrain {
            let grainResult = try pipeline.runGrainPass(
                macroDensityTex: macroTex,
                prepared: prepared,
                options: options,
                progress: progress,
                isCancelled: isCancelled
            )
            finalDensityTex = grainResult.texture
            grainGpuMs = grainResult.grainGpuMs
            totalGpuMs += grainGpuMs
            simulatedCrystals = grainResult.simulatedCrystals
            cmdCount += grainResult.cmdCount
        } else {
            finalDensityTex = macroTex
            progress?(1.0)
        }

        if isCancelled?() == true { throw FilmPipelineError.cancelled }

        let (outTex, readoutMs) = try pipeline.runSpectralReadoutToTexture(
            densityTex: finalDensityTex,
            prepared: prepared,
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

        var totalGpuMs = macroGpuMs
        var grainGpuMs = 0.0
        var cmdCount = ranMacro ? 1 : 0
        var simulatedCrystals: UInt64 = 0

        let finalDensityTex: MTLTexture
        let useGrain = FilmPipeline.shouldRunGrain(prepared: prepared, options: options)
        if useGrain {
            let grainResult = try pipeline.runGrainPass(
                macroDensityTex: macroTex,
                prepared: prepared,
                options: options,
                progress: progress,
                isCancelled: isCancelled
            )
            finalDensityTex = grainResult.texture
            grainGpuMs = grainResult.grainGpuMs
            totalGpuMs += grainGpuMs
            simulatedCrystals = grainResult.simulatedCrystals
            cmdCount += grainResult.cmdCount
        } else {
            finalDensityTex = macroTex
            progress?(1.0)
        }

        if isCancelled?() == true { throw FilmPipelineError.cancelled }

        let (outTex32, readoutMs) = try pipeline.runSpectralReadoutToTexture(
            densityTex: finalDensityTex,
            prepared: prepared,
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
            enableDIR: options.enableDIR,
            scanContrast: options.scanContrast,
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

    func getOrRunMacroDensity(
        prepared: PreparedStock,
        options: RenderOptions
    ) throws -> (texture: MTLTexture, gpuMs: Double, ranMacro: Bool) {
        let key = MacroCacheKey(
            stockID: options.stockID,
            exposureEV: options.exposureEV,
            whiteBalanceKelvin: options.whiteBalanceKelvin,
            halationScale: options.halationScale,
            gauge: options.gauge,
            enableDIR: options.enableDIR,
            addonsRevision: pipeline.addons.revision
        )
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
            options: options
        )
        cacheLock.withLock {
            cachedMacroKey = key
            cachedMacroTex = macroTex
        }
        return (macroTex, gpuMs, true)
    }
}

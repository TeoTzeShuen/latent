import Foundation
import Metal
import simd

public enum GrainMode: String, Codable, Sendable, CaseIterable {
    case none
    case fast
    case crystal
}

public struct RenderOptions: Sendable, Equatable {
    public var stockID: String
    public var readout: ReadoutMode
    public var exposureEV: Float
    /// Scene illuminant Kelvin; `nil` matches the film stock's native `balancedKelvin` (or D65 when input was decoded in `.physicalAmbient`).
    public var whiteBalanceKelvin: Float?
    /// Scene illuminant CIE 1960 Δuv tint offset (+ greenish, - magenta); `nil` uses the canonical Planckian/D-series locus.
    public var whiteBalanceDuv: Float?
    /// Physical on-lens color-conversion / light-balancing filter (baked spectrally into `sensWeighted`, 0 ms GPU).
    public var opticalFilter: OpticalFilter
    /// Optical print viewing illuminant Kelvin; `nil` uses the print paper's `viewingKelvin`.
    public var viewingKelvin: Float?
    public var halationScale: Float
    public var gauge: FilmGauge
    public var enableDIR: Bool
    public var scanContrast: Float
    public var grainMode: GrainMode
    public var grainScale: Float
    public var seed: UInt32

    public init(
        stockID: String = "liminal_640t",
        readout: ReadoutMode = .scanner,
        exposureEV: Float = 0.0,
        whiteBalanceKelvin: Float? = nil,
        whiteBalanceDuv: Float? = nil,
        opticalFilter: OpticalFilter = .none,
        viewingKelvin: Float? = nil,
        halationScale: Float = 1.0,
        gauge: FilmGauge = .fullFrame35mm,
        enableDIR: Bool = true,
        scanContrast: Float = 1.0,
        grainMode: GrainMode = .fast,
        grainScale: Float = 1.0,
        seed: UInt32 = 42
    ) {
        self.stockID = stockID
        self.readout = readout
        self.exposureEV = exposureEV
        self.whiteBalanceKelvin = whiteBalanceKelvin
        self.whiteBalanceDuv = whiteBalanceDuv
        self.opticalFilter = opticalFilter
        self.viewingKelvin = viewingKelvin
        self.halationScale = halationScale
        self.gauge = gauge
        self.enableDIR = enableDIR
        self.scanContrast = scanContrast
        self.grainMode = grainMode
        self.grainScale = grainScale
        self.seed = seed
    }
}

public struct RenderMetrics: Sendable {
    public let width: Int
    public let height: Int
    public let gpuMilliseconds: Double
    public let grainMilliseconds: Double
    public let totalMilliseconds: Double
    public let simulatedCrystals: UInt64
    public let commandBufferCount: Int
}

public enum FilmPipelineError: Error, LocalizedError {
    case textureAllocationFailed
    case bufferAllocationFailed
    case commandBufferFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .textureAllocationFailed:
            return "Failed to allocate Metal texture"
        case .bufferAllocationFailed:
            return "Failed to allocate Metal buffer"
        case let .commandBufferFailed(msg):
            return "Metal command buffer execution failed: \(msg)"
        case .cancelled:
            return "Render was cancelled"
        }
    }
}

private struct ExposureParams {
    var gain: Float
}

private struct SpectralExposeUniforms {
    var toP3Row0: SIMD4<Float>
    var toP3Row1: SIMD4<Float>
    var toP3Row2: SIMD4<Float>
    var calGain: SIMD4<Float>
    var isBW: UInt32
    var lutRes: UInt32
    var exposureGain: Float
    var pad1: UInt32 = 0
    var halfSensSum: SIMD4<Float>
}

private struct BlurUniforms {
    var sigma: Float
    var radius: Int32
    var pad0: Int32 = 0
    var pad1: Int32 = 0
}

private struct CombineOpticsUniforms {
    var halationStrength: SIMD4<Float>
    var bounceWeights: SIMD4<Float>
    var invHaloGridSize: SIMD4<Float>
}

private struct HDUniforms {
    var minLogE: Float
    var invLogERange: Float
    var midGrayLogE: Float
    var isBW: UInt32
    var dMin: SIMD4<Float>
    var dirRow0: SIMD4<Float>
    var dirRow1: SIMD4<Float>
    var dirRow2: SIMD4<Float>
}

struct ReadoutUniforms {
    var mode: UInt32
    var isBW: UInt32
    var printMinLogE: Float
    var printInvLogERange: Float
    var scanBaseT: SIMD4<Float>
    var scanMidD: SIMD4<Float>
    var scanGamma: SIMD4<Float>
    var enlargerBalance: SIMD4<Float>
    var printDMin: SIMD4<Float>
    var xyzToWorkRow0: SIMD4<Float>
    var xyzToWorkRow1: SIMD4<Float>
    var xyzToWorkRow2: SIMD4<Float>
    var lutDomainMin: SIMD4<Float>
    var lutDomainMax: SIMD4<Float>
}

private struct GrainUniforms {
    var width: UInt32
    var height: UInt32
    var tileOriginX: UInt32
    var tileOriginY: UInt32
    var tileWidth: UInt32
    var tileHeight: UInt32
    var isBW: UInt32
    var seed: UInt32
    var fastMode: UInt32
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
    var pad2: UInt32 = 0
    var pitchUm: Float
    var couplerPoolRatio: Float
    var sizeSpread: Float
    var grainScale: Float
    var dSpan: SIMD4<Float>
    var subWeights: SIMD4<Float>
    var crystalsPerSqUm: SIMD4<Float>
    var cloudRadiusUm: SIMD4<Float>
    var cellSizeUm: SIMD4<Float>
}

private struct MicroscopeUniforms {
    var outWidth: UInt32
    var outHeight: UInt32
    var isBW: UInt32
    var seed: UInt32
    var tileOriginY: UInt32
    var tileHeight: UInt32
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
    var originXUm: Float
    var originYUm: Float
    var pitchUm: Float
    var filmWidthUm: Float
    var filmHeightUm: Float
    var couplerPoolRatio: Float
    var sizeSpread: Float
    var grainScale: Float
    var dSpan: SIMD4<Float>
    var subWeights: SIMD4<Float>
    var crystalsPerSqUm: SIMD4<Float>
    var cloudRadiusUm: SIMD4<Float>
    var cellSizeUm: SIMD4<Float>
}

struct ResolvedGrainParams {
    let isBW: Bool
    let isBWFlag: UInt32
    let channelCount: Int
    let effectiveScale: Float
    let hasCrystals: Bool
    let pxPerMm: Float
    let umPerPx: Float
    let filmWidthUm: Float
    let filmHeightUm: Float
    let effN: SIMD4<Float>
    let cellSize: SIMD4<Float>
    let subWeights: SIMD4<Float>
    let dSpan: SIMD4<Float>
    let cloudRadiusUm: SIMD4<Float>
    let maxRadiusScale: Float
    let rCutMax: SIMD4<Float>
    let totalNPerSqUm: Double

    func patchOrigin(centerNormX: Float, centerNormY: Float, fovUm: Float) -> (originXUm: Float, originYUm: Float) {
        let cxUm = FilmPipeline.clampFloat(centerNormX, 0.0, 1.0, fallback: 0.5) * filmWidthUm
        let cyUm = FilmPipeline.clampFloat(centerNormY, 0.0, 1.0, fallback: 0.5) * filmHeightUm
        let originXUm = FilmPipeline.clampFloat(cxUm - 0.5 * fovUm, 0.0, max(0.0, filmWidthUm - fovUm), fallback: 0.0)
        let originYUm = FilmPipeline.clampFloat(cyUm - 0.5 * fovUm, 0.0, max(0.0, filmHeightUm - fovUm), fallback: 0.0)
        return (originXUm, originYUm)
    }

    func expectedCrystalsDouble(areaSqUm: Double) -> Double {
        totalNPerSqUm * areaSqUm
    }

    func expectedCrystals(areaSqUm: Double) -> UInt64 {
        FilmPipeline.clampToUInt64(expectedCrystalsDouble(areaSqUm: areaSqUm))
    }
}

struct PreparedStock {
    let stock: FilmStockProfile
    let rawHD: BakedHDTable
    let precompHD: BakedHDTable
    let readoutUniforms: ReadoutUniforms
    let rawHDBuf: MTLBuffer
    let precompHDBuf: MTLBuffer
    let negBaseDyeBuf: MTLBuffer
    let filterBuf: MTLBuffer
    let printBaseDyeBuf: MTLBuffer
    let viewCMFBuf: MTLBuffer
    let printHDBuf: MTLBuffer
    let probLUTBuf: MTLBuffer
    let lut3DTex: MTLTexture?
}

/// GPU-accelerated physically-based film & silver-halide crystal simulation pipeline on Apple Silicon Metal.
public final class FilmPipeline: @unchecked Sendable {
    public let context: MetalContext
    public let addons: AddonLibrary

    private let exposurePSO: MTLComputePipelineState
    private let spectralExposePSO: MTLComputePipelineState
    private let downsample4xPSO: MTLComputePipelineState
    private let blurHPSO: MTLComputePipelineState
    private let blurVPSO: MTLComputePipelineState
    private let combineOpticsPSO: MTLComputePipelineState
    private let hdInitialPSO: MTLComputePipelineState
    private let hdDIRPSO: MTLComputePipelineState
    private let readoutPSO: MTLComputePipelineState
    private let crystalTiledPSO: MTLComputePipelineState
    private let crystalMicroscopePSO: MTLComputePipelineState
    let microscope3DExtractPSO: MTLComputePipelineState
    let microscope3DRayGridPSO: MTLComputePipelineState

    private let rgb2specTex: MTLTexture
    private let dummyLUT3DTex: MTLTexture
    /// 1x1 placeholder bound to the halation slots of `combine_optics` when halation is off (never sampled).
    private let dummyHaloTex: MTLTexture

    public init(context: MetalContext, addons: AddonLibrary = .shared) throws {
        self.context = context
        self.addons = addons
        self.exposurePSO = try context.makeComputePipeline(functionName: "exposure_passthrough", serialize: false)
        self.spectralExposePSO = try context.makeComputePipeline(functionName: "spectral_expose", serialize: false)
        self.downsample4xPSO = try context.makeComputePipeline(functionName: "box_downsample_4x", serialize: false)
        self.blurHPSO = try context.makeComputePipeline(functionName: "separable_blur_h", serialize: false)
        self.blurVPSO = try context.makeComputePipeline(functionName: "separable_blur_v", serialize: false)
        self.combineOpticsPSO = try context.makeComputePipeline(functionName: "combine_optics", serialize: false)
        self.hdInitialPSO = try context.makeComputePipeline(functionName: "hd_initial_density", serialize: false)
        self.hdDIRPSO = try context.makeComputePipeline(functionName: "hd_dir_develop", serialize: false)
        self.readoutPSO = try context.makeComputePipeline(functionName: "readout_spectral", serialize: false)
        self.crystalTiledPSO = try context.makeComputePipeline(functionName: "crystal_tiled_develop", serialize: false)
        self.crystalMicroscopePSO = try context.makeComputePipeline(functionName: "crystal_microscope", serialize: false)
        self.microscope3DExtractPSO = try context.makeComputePipeline(functionName: "m3d_extract_crystals", serialize: false)
        self.microscope3DRayGridPSO = try context.makeComputePipeline(functionName: "m3d_sample_ray_grid", serialize: false)
        context.flushBinaryArchive()

        self.rgb2specTex = try FilmPipeline.uploadRGB2SpecTexture(device: context.device)
        self.dummyLUT3DTex = try FilmPipeline.makeDummyLUT3DTexture(device: context.device)
        let haloDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
        haloDesc.usage = [.shaderRead]
        haloDesc.storageMode = .private
        guard let haloTex = context.device.makeTexture(descriptor: haloDesc) else {
            throw FilmPipelineError.textureAllocationFailed
        }
        self.dummyHaloTex = haloTex
    }

    private static func makeDummyLUT3DTexture(device: MTLDevice) throws -> MTLTexture {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = 2
        desc.height = 2
        desc.depth = 2
        desc.storageMode = .shared
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw FilmPipelineError.textureAllocationFailed
        }
        var data = [Float16](repeating: 0, count: 2 * 2 * 2 * 4)
        for b in 0..<2 {
            for g in 0..<2 {
                for r in 0..<2 {
                    let idx = (r + g * 2 + b * 4) * 4
                    data[idx] = Float16(Float(r))
                    data[idx + 1] = Float16(Float(g))
                    data[idx + 2] = Float16(Float(b))
                    data[idx + 3] = Float16(1.0)
                }
            }
        }
        let bpr = 2 * 4 * MemoryLayout<Float16>.stride
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            tex.replace(region: MTLRegionMake3D(0, 0, 0, 2, 2, 2), mipmapLevel: 0, slice: 0, withBytes: ptr, bytesPerRow: bpr, bytesPerImage: bpr * 2)
        }
        return tex
    }

    private static func uploadRGB2SpecTexture(device: MTLDevice) throws -> MTLTexture {
        let floats = try Spectral.loadRGB2SpecP3Table()
        let res = SpectralTables.rgb2SpecResolution
        let desc = MTLTextureDescriptor()
        desc.textureType = .type2DArray
        desc.pixelFormat = .rgba32Float
        desc.width = res
        desc.height = res
        desc.arrayLength = 3
        desc.storageMode = .shared
        desc.usage = [.shaderRead]

        guard let tex = device.makeTexture(descriptor: desc) else {
            throw FilmPipelineError.textureAllocationFailed
        }

        let bytesPerRow = res * 4 * MemoryLayout<Float>.size
        let floatsPerSlice = res * res * 4
        let region = MTLRegionMake2D(0, 0, res, res)
        floats.withUnsafeBufferPointer { buf in
            for slice in 0..<3 {
                let ptr = UnsafeRawPointer(buf.baseAddress!.advanced(by: slice * floatsPerSlice))
                tex.replace(region: region, mipmapLevel: 0, slice: slice, withBytes: ptr, bytesPerRow: bytesPerRow, bytesPerImage: 0)
            }
        }
        return tex
    }

    /// Milestone 0 passthrough exposure kernel (kept for direct unit tests & raw gain inspection).
    public func render(_ input: LinearImage, exposureEV: Float = 0.0) throws -> (image: LinearImage, metrics: RenderMetrics) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let inTex = try makeTexture(width: input.width, height: input.height, format: .rgba32Float, usage: [.shaderRead])
        let outTex = try makeTexture(width: input.width, height: input.height, format: .rgba32Float, usage: [.shaderWrite])
        upload(input, to: inTex)

        guard let cmdBuf = context.commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeComputeCommandEncoder() else {
            throw FilmPipelineError.commandBufferFailed("Could not create command buffer")
        }

        var params = ExposureParams(gain: powf(2.0, exposureEV))
        encoder.setComputePipelineState(exposurePSO)
        encoder.setTexture(inTex, index: 0)
        encoder.setTexture(outTex, index: 1)
        encoder.setBytes(&params, length: MemoryLayout<ExposureParams>.stride, index: 0)
        dispatch2D(encoder: encoder, pso: exposurePSO, width: input.width, height: input.height)
        encoder.endEncoding()

        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        if let err = cmdBuf.error {
            throw FilmPipelineError.commandBufferFailed(err.localizedDescription)
        }

        let outPixels = readback(outTex, width: input.width, height: input.height)
        let t1 = CFAbsoluteTimeGetCurrent()
        return (
            LinearImage(width: input.width, height: input.height, colorSpace: input.colorSpace, pixels: outPixels),
            RenderMetrics(
                width: input.width,
                height: input.height,
                gpuMilliseconds: max(0.0, (cmdBuf.gpuEndTime - cmdBuf.gpuStartTime) * 1000.0),
                grainMilliseconds: 0.0,
                totalMilliseconds: (t1 - t0) * 1000.0,
                simulatedCrystals: 0,
                commandBufferCount: 1
            )
        )
    }

    /// Runs the full physically-based macro + silver halide crystal film pipeline on GPU.
    /// Heavy `crystal` renders automatically slice into watchdog-safe `<80 ms` `MTLCommandBuffer` tile bands.
    public func render(
        _ input: LinearImage,
        options: RenderOptions,
        progress: ((Float) -> Void)? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> (image: LinearImage, metrics: RenderMetrics) {
        let t0 = CFAbsoluteTimeGetCurrent()
        if isCancelled?() == true { throw FilmPipelineError.cancelled }

        let prepared = try prepareStock(options: options, colorSpace: input.colorSpace)
        let inTex = try uploadInputTexture(from: input)

        // 1. Run macro optics + sensitometry + DIR development -> macroDensityTex.
        let (macroDensityTex, macroGpuMs) = try runMacroDensity(
            inputTex: inTex,
            colorSpace: input.colorSpace,
            prepared: prepared,
            options: options,
            ambientReferenceD65: input.metadata.decodeMode == .physicalAmbient
        )
        if isCancelled?() == true { throw FilmPipelineError.cancelled }

        var totalGpuMs = macroGpuMs
        var grainGpuMs = 0.0
        var cmdCount = 1
        var simulatedCrystals: UInt64 = 0

        // 2. Optional Silver Halide Crystal & Dye-Cloud Development Pass (chunked tile command buffers).
        let finalDensityTex: MTLTexture
        let useGrain = FilmPipeline.shouldRunGrain(prepared: prepared, options: options)
        if useGrain {
            let grainResult = try runGrainPass(
                macroDensityTex: macroDensityTex,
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
            finalDensityTex = macroDensityTex
            progress?(1.0)
        }

        if isCancelled?() == true { throw FilmPipelineError.cancelled }

        // 3. Exact 81-Band Beer-Lambert Spectral Readout -> outTex.
        let (outTex, readoutMs) = try runSpectralReadoutToTexture(
            densityTex: finalDensityTex,
            prepared: prepared,
            scanContrast: options.scanContrast,
            pixelFormat: .rgba32Float,
            storage: .shared
        )
        let outPixels = readback(outTex, width: input.width, height: input.height)
        totalGpuMs += readoutMs
        cmdCount += 1

        let t1 = CFAbsoluteTimeGetCurrent()
        return (
            LinearImage(width: input.width, height: input.height, colorSpace: input.colorSpace, pixels: outPixels),
            RenderMetrics(
                width: input.width,
                height: input.height,
                gpuMilliseconds: totalGpuMs,
                grainMilliseconds: grainGpuMs,
                totalMilliseconds: (t1 - t0) * 1000.0,
                simulatedCrystals: simulatedCrystals,
                commandBufferCount: cmdCount
            )
        )
    }

    /// Renders a microscopic physical patch of the developed film (e.g., 0.4 mm x 0.4 mm at 1024x1024 px)
    /// from the exact same deterministic spatial crystal hash, resolving individual silver halide crystals
    /// and overlapping C/M/Y dye clouds.
    public func renderMicroscope(
        _ input: LinearImage,
        options: RenderOptions,
        centerNormX: Float = 0.5,
        centerNormY: Float = 0.5,
        fovMm: Float = 0.4,
        outputSize: Int = 1024
    ) throws -> (image: LinearImage, metrics: RenderMetrics) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let prepared = try prepareStock(options: options, colorSpace: input.colorSpace)
        let inTex = try uploadInputTexture(from: input)
        let (macroDensityTex, macroGpuMs) = try runMacroDensity(
            inputTex: inTex,
            colorSpace: input.colorSpace,
            prepared: prepared,
            options: options,
            ambientReferenceD65: input.metadata.decodeMode == .physicalAmbient
        )
        let (microDensityTex, microMs, crystalsInPatch, microCmdCount) = try runMicroscopePass(
            macroDensityTex: macroDensityTex,
            filmWidth: input.width,
            filmHeight: input.height,
            prepared: prepared,
            options: options,
            centerNormX: centerNormX,
            centerNormY: centerNormY,
            fovMm: fovMm,
            outputSize: outputSize
        )
        let (outTex, readoutMs) = try runSpectralReadoutToTexture(
            densityTex: microDensityTex,
            prepared: prepared,
            scanContrast: options.scanContrast,
            pixelFormat: .rgba32Float,
            storage: .shared
        )
        let outPixels = readback(outTex, width: outputSize, height: outputSize)
        let t1 = CFAbsoluteTimeGetCurrent()
        return (
            LinearImage(width: outputSize, height: outputSize, colorSpace: input.colorSpace, pixels: outPixels),
            RenderMetrics(
                width: outputSize,
                height: outputSize,
                gpuMilliseconds: macroGpuMs + microMs + readoutMs,
                grainMilliseconds: microMs,
                totalMilliseconds: (t1 - t0) * 1000.0,
                simulatedCrystals: crystalsInPatch,
                commandBufferCount: 1 + microCmdCount + 1
            )
        )
    }

    // MARK: - Internal Reusable GPU Stages (shared with FilmRenderSession)

    func uploadInputTexture(from image: LinearImage) throws -> MTLTexture {
        let tex = try makeTexture(width: image.width, height: image.height, format: .rgba32Float, usage: [.shaderRead])
        upload(image, to: tex)
        return tex
    }

    /// Converts an RGBA32Float or RGBA16Float texture to a universally filterable RGBA16Float display texture on GPU.
    func copyToDisplayTexture(_ srcTex: MTLTexture) throws -> MTLTexture {
        let dstTex = try makeTexture(
            width: srcTex.width,
            height: srcTex.height,
            format: .rgba16Float,
            usage: [.shaderRead, .shaderWrite],
            storage: .private
        )
        guard let cmdBuf = context.commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeComputeCommandEncoder() else {
            throw FilmPipelineError.commandBufferFailed("Could not create display copy command buffer")
        }
        var params = ExposureParams(gain: 1.0)
        encoder.setComputePipelineState(exposurePSO)
        encoder.setTexture(srcTex, index: 0)
        encoder.setTexture(dstTex, index: 1)
        encoder.setBytes(&params, length: MemoryLayout<ExposureParams>.stride, index: 0)
        dispatch2D(encoder: encoder, pso: exposurePSO, width: srcTex.width, height: srcTex.height)
        encoder.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        if let err = cmdBuf.error {
            throw FilmPipelineError.commandBufferFailed(err.localizedDescription)
        }
        return dstTex
    }

    static func shouldRunGrain(prepared: PreparedStock, options: RenderOptions) -> Bool {
        guard options.grainMode != .none,
              options.grainScale.isFinite,
              options.grainScale > 1e-4 else {
            return false
        }
        return prepared.stock.grain.crystalsPerSqUm.reduce(0, +) > 0
    }

    static func pxPerMm(width: Int, height: Int, gauge: FilmGauge) -> Float {
        Float(max(width, height)) / gauge.longEdgeMm
    }

    static func resolveGrainParams(
        prepared: PreparedStock,
        options: RenderOptions,
        filmWidth: Int,
        filmHeight: Int,
        isFast: Bool
    ) -> ResolvedGrainParams {
        let grain = prepared.stock.grain
        let isBW = (prepared.stock.kind == .bwNegative)
        let isBWFlag: UInt32 = isBW ? 1 : 0
        let channelCount = isBW ? 1 : 3

        let longPx = Float(max(max(filmWidth, filmHeight), 1))
        let pxPerMm = longPx / options.gauge.longEdgeMm
        let umPerPx = (options.gauge.longEdgeMm * 1000.0) / longPx
        let filmWidthUm = (Float(filmWidth) / longPx) * options.gauge.longEdgeMm * 1000.0
        let filmHeightUm = (Float(filmHeight) / longPx) * options.gauge.longEdgeMm * 1000.0

        let rawScale = options.grainScale.isFinite ? options.grainScale : 1.0
        let effScale = max(rawScale, 0.05)
        let scale2 = effScale * effScale
        let effN = SIMD4<Float>(
            grain.crystalsPerSqUm[0] / scale2,
            grain.crystalsPerSqUm[1] / scale2,
            grain.crystalsPerSqUm[2] / scale2,
            0.0
        )
        let cellTargetCount: Float = isFast ? 20.0 : 5.5
        let cellMin: Float = isFast ? 1.8 : 1.0
        let cellMax: Float = isFast ? 3.5 : 4.0
        let cellSize = SIMD4<Float>(
            clampFloat(sqrtf(cellTargetCount / max(effN.x, 0.04)), cellMin, cellMax, fallback: cellMin),
            clampFloat(sqrtf(cellTargetCount / max(effN.y, 0.04)), cellMin, cellMax, fallback: cellMin),
            clampFloat(sqrtf(cellTargetCount / max(effN.z, 0.04)), cellMin, cellMax, fallback: cellMin),
            0.0
        )
        let wSum = max(grain.sublayerWeights[0] + grain.sublayerWeights[1] + grain.sublayerWeights[2], 1e-6)
        let subW = SIMD4<Float>(
            grain.sublayerWeights[0] / wSum,
            grain.sublayerWeights[1] / wSum,
            grain.sublayerWeights[2] / wSum,
            0.0
        )
        let dSpan = SIMD4<Float>(
            max(prepared.rawHD.dMax[0] - prepared.rawHD.dMin[0], 0.1),
            max(prepared.rawHD.dMax[1] - prepared.rawHD.dMin[1], 0.1),
            max(prepared.rawHD.dMax[2] - prepared.rawHD.dMin[2], 0.1),
            0.0
        )
        let cloudRadiusUm = SIMD4<Float>(
            grain.cloudRadiusUm[0],
            grain.cloudRadiusUm[1],
            grain.cloudRadiusUm[2],
            0.0
        )
        let maxRadiusScale = sqrtf(expf(2.8 * grain.sizeSpread - 0.5 * grain.sizeSpread * grain.sizeSpread))
        let rCutFactor: Float = isBW ? 1.35 : 2.6
        let rCutMax = SIMD4<Float>(
            rCutFactor * cloudRadiusUm.x * maxRadiusScale,
            rCutFactor * cloudRadiusUm.y * maxRadiusScale,
            rCutFactor * cloudRadiusUm.z * maxRadiusScale,
            0.0
        )
        let totalNPerSqUm = Double(effN.x + effN.y + effN.z) * Double(channelCount)
        let hasCrystals = grain.crystalsPerSqUm.reduce(0, +) > 0
        return ResolvedGrainParams(
            isBW: isBW,
            isBWFlag: isBWFlag,
            channelCount: channelCount,
            effectiveScale: effScale,
            hasCrystals: hasCrystals,
            pxPerMm: pxPerMm,
            umPerPx: umPerPx,
            filmWidthUm: filmWidthUm,
            filmHeightUm: filmHeightUm,
            effN: effN,
            cellSize: cellSize,
            subWeights: subW,
            dSpan: dSpan,
            cloudRadiusUm: cloudRadiusUm,
            maxRadiusScale: maxRadiusScale,
            rCutMax: rCutMax,
            totalNPerSqUm: totalNPerSqUm
        )
    }

    static func clampToUInt64(_ value: Double) -> UInt64 {
        guard value.isFinite, value > 0.0 else { return 0 }
        let rounded = value.rounded()
        if rounded >= Double(UInt64.max) { return UInt64.max }
        return UInt64(rounded)
    }

    func runGrainPass(
        macroDensityTex: MTLTexture,
        prepared: PreparedStock,
        options: RenderOptions,
        progress: ((Float) -> Void)? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> (texture: MTLTexture, grainGpuMs: Double, simulatedCrystals: UInt64, cmdCount: Int) {
        let w = macroDensityTex.width
        let h = macroDensityTex.height
        let grainTex = try makeTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
        let grain = prepared.stock.grain
        let isFast = (options.grainMode == .fast)
        let gp = FilmPipeline.resolveGrainParams(
            prepared: prepared,
            options: options,
            filmWidth: w,
            filmHeight: h,
            isFast: isFast
        )

        let pitchUm = gp.umPerPx
        let filmAreaSqUm = Double(w) * Double(h) * Double(pitchUm) * Double(pitchUm)
        let simulatedCrystals = gp.expectedCrystals(areaSqUm: filmAreaSqUm)

        // Choose tile band height (multiple of 16, down to 16 rows) so each MTLCommandBuffer
        // processes at most ~1.2B crystals (<80 ms!). If a 16-row full-width strip still exceeds
        // the budget (e.g. 12 MP Portra 400 at 0.05x grainScale), slice horizontally in multiples of 16.
        let crystalsPerPixel = max(gp.totalNPerSqUm * Double(pitchUm) * Double(pitchUm), 1e-6)
        let crystalsPerRow = max(crystalsPerPixel * Double(w), 1.0)
        let budgetPerSlice = isFast ? 8.0e9 : 1.2e9
        let rawBandRows = Int(budgetPerSlice / crystalsPerRow)
        let bandRows = max(16, min(h, (rawBandRows / 16) * 16))
        let bandCols: Int
        if crystalsPerPixel * Double(w) * Double(bandRows) > budgetPerSlice {
            let crystalsPerCol = max(crystalsPerPixel * Double(bandRows), 1.0)
            let rawBandCols = Int(budgetPerSlice / crystalsPerCol)
            bandCols = max(16, min(w, (rawBandCols / 16) * 16))
        } else {
            bandCols = w
        }

        let numBandsY = (h + bandRows - 1) / bandRows
        let numBandsX = (w + bandCols - 1) / bandCols
        let totalSlices = max(1, numBandsY * numBandsX)

        var grainGpuMs = 0.0
        var cmdCount = 0
        var completedSlices = 0
        var yOrigin = 0
        while yOrigin < h {
            let sliceH = min(bandRows, h - yOrigin)
            var xOrigin = 0
            while xOrigin < w {
                if isCancelled?() == true {
                    throw FilmPipelineError.cancelled
                }
                let sliceW = min(bandCols, w - xOrigin)
                guard let cmdBuf = context.commandQueue.makeCommandBuffer(),
                      let enc = cmdBuf.makeComputeCommandEncoder() else {
                    throw FilmPipelineError.commandBufferFailed("Could not create grain command buffer")
                }

                var gu = GrainUniforms(
                    width: UInt32(w),
                    height: UInt32(h),
                    tileOriginX: UInt32(xOrigin),
                    tileOriginY: UInt32(yOrigin),
                    tileWidth: UInt32(sliceW),
                    tileHeight: UInt32(sliceH),
                    isBW: gp.isBWFlag,
                    seed: options.seed,
                    fastMode: isFast ? 1 : 0,
                    pitchUm: pitchUm,
                    couplerPoolRatio: grain.couplerPoolRatio,
                    sizeSpread: grain.sizeSpread,
                    grainScale: gp.effectiveScale,
                    dSpan: gp.dSpan,
                    subWeights: gp.subWeights,
                    crystalsPerSqUm: gp.effN,
                    cloudRadiusUm: gp.cloudRadiusUm,
                    cellSizeUm: gp.cellSize
                )

                enc.setComputePipelineState(crystalTiledPSO)
                enc.setTexture(macroDensityTex, index: 0)
                enc.setTexture(grainTex, index: 1)
                enc.setBytes(&gu, length: MemoryLayout<GrainUniforms>.stride, index: 0)
                enc.setBuffer(prepared.probLUTBuf, offset: 0, index: 1)

                let groupsX = (sliceW + 15) / 16
                let groupsY = (sliceH + 15) / 16
                enc.dispatchThreadgroups(
                    MTLSize(width: groupsX, height: groupsY, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
                )
                enc.endEncoding()
                cmdBuf.commit()
                cmdBuf.waitUntilCompleted()

                if let err = cmdBuf.error {
                    throw FilmPipelineError.commandBufferFailed(err.localizedDescription)
                }
                let dt = max(0.0, (cmdBuf.gpuEndTime - cmdBuf.gpuStartTime) * 1000.0)
                grainGpuMs += dt
                cmdCount += 1

                completedSlices += 1
                xOrigin += sliceW
                progress?(Float(completedSlices) / Float(totalSlices))
            }
            yOrigin += sliceH
        }
        return (grainTex, grainGpuMs, simulatedCrystals, cmdCount)
    }

    func runMicroscopePass(
        macroDensityTex: MTLTexture,
        filmWidth: Int,
        filmHeight: Int,
        prepared: PreparedStock,
        options: RenderOptions,
        centerNormX: Float,
        centerNormY: Float,
        fovMm: Float,
        outputSize: Int
    ) throws -> (texture: MTLTexture, gpuMs: Double, crystalsInPatch: UInt64, cmdCount: Int) {
        let grain = prepared.stock.grain
        let gp = FilmPipeline.resolveGrainParams(
            prepared: prepared,
            options: options,
            filmWidth: filmWidth,
            filmHeight: filmHeight,
            isFast: false
        )
        let fovUm = max(0.05, fovMm.isFinite ? fovMm : 0.4) * 1000.0
        let microPitchUm = fovUm / Float(outputSize)
        let (originXUm, originYUm) = gp.patchOrigin(centerNormX: centerNormX, centerNormY: centerNormY, fovUm: fovUm)

        let microDensityTex = try makeTexture(
            width: outputSize,
            height: outputSize,
            format: .rgba16Float,
            usage: [.shaderRead, .shaderWrite],
            storage: .private
        )

        // Chunk microscope output into watchdog-safe horizontal bands when crystal density is very high.
        var testsPerPixel = 0.0
        for s in 0..<3 {
            let nSub = Double(gp.effN[s])
            if nSub <= 1e-6 { continue }
            let cellUm = Double(gp.cellSize[s])
            let cellRad = min(Int(ceil(Double(gp.rCutMax[s]) / max(cellUm, 1e-4))), 8)
            let cellsVisited = Double((2 * cellRad + 1) * (2 * cellRad + 1))
            let sitesPerCell = nSub * cellUm * cellUm
            testsPerPixel += Double(gp.channelCount) * cellsVisited * sitesPerCell
        }
        let testsPerRow = max(testsPerPixel * Double(outputSize), 1.0)
        let microBudget = 2.0e9
        let bandRows = max(16, min(outputSize, Int(microBudget / testsPerRow)))

        var totalMicroMs = 0.0
        var cmdCount = 0
        var yOrigin = 0
        while yOrigin < outputSize {
            let sliceH = min(bandRows, outputSize - yOrigin)
            guard let cmdBuf = context.commandQueue.makeCommandBuffer(),
                  let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw FilmPipelineError.commandBufferFailed("Could not create microscope command buffer")
            }

            var mu = MicroscopeUniforms(
                outWidth: UInt32(outputSize),
                outHeight: UInt32(outputSize),
                isBW: gp.isBWFlag,
                seed: options.seed,
                tileOriginY: UInt32(yOrigin),
                tileHeight: UInt32(sliceH),
                originXUm: originXUm,
                originYUm: originYUm,
                pitchUm: microPitchUm,
                filmWidthUm: gp.filmWidthUm,
                filmHeightUm: gp.filmHeightUm,
                couplerPoolRatio: grain.couplerPoolRatio,
                sizeSpread: grain.sizeSpread,
                grainScale: gp.effectiveScale,
                dSpan: gp.dSpan,
                subWeights: gp.subWeights,
                crystalsPerSqUm: gp.effN,
                cloudRadiusUm: gp.cloudRadiusUm,
                cellSizeUm: gp.cellSize
            )

            enc.setComputePipelineState(crystalMicroscopePSO)
            enc.setTexture(macroDensityTex, index: 0)
            enc.setTexture(microDensityTex, index: 1)
            enc.setBytes(&mu, length: MemoryLayout<MicroscopeUniforms>.stride, index: 0)
            enc.setBuffer(prepared.probLUTBuf, offset: 0, index: 1)
            dispatch2D(encoder: enc, pso: crystalMicroscopePSO, width: outputSize, height: sliceH)
            enc.endEncoding()
            cmdBuf.commit()
            cmdBuf.waitUntilCompleted()
            if let err = cmdBuf.error {
                throw FilmPipelineError.commandBufferFailed(err.localizedDescription)
            }
            totalMicroMs += max(0.0, (cmdBuf.gpuEndTime - cmdBuf.gpuStartTime) * 1000.0)
            cmdCount += 1
            yOrigin += sliceH
        }

        let crystalsInPatch = gp.expectedCrystals(areaSqUm: Double(fovUm) * Double(fovUm))
        return (microDensityTex, totalMicroMs, crystalsInPatch, cmdCount)
    }

    func prepareStock(options: RenderOptions, colorSpace: WorkingColorSpace) throws -> PreparedStock {
        let stock = try addons.stock(id: options.stockID)
        let isBW: UInt32 = (stock.kind == .bwNegative) ? 1 : 0

        let printPaper: PrintPaperProfile
        let isOpticalPrint: Bool
        var lut3DTex: MTLTexture? = nil
        var lutDomainMin = SIMD4<Float>(0, 0, 0, 2)
        var lutDomainMax = SIMD4<Float>(1, 1, 1, 0)

        switch options.readout {
        case let .print(paperID):
            printPaper = try addons.printPaper(id: paperID)
            isOpticalPrint = true
        case let .lut(lutID):
            let lut = try addons.lut(id: lutID)
            lut3DTex = try lut.makeMetalTexture(device: context.device)
            lutDomainMin = SIMD4<Float>(lut.domainMin.x, lut.domainMin.y, lut.domainMin.z, Float(lut.size))
            lutDomainMax = SIMD4<Float>(lut.domainMax.x, lut.domainMax.y, lut.domainMax.z, 0)
            printPaper = .neutralPlaceholder
            isOpticalPrint = false
        case .scanner, .negative:
            printPaper = .neutralPlaceholder
            isOpticalPrint = false
        }

        let integralRawHD = FilmStockLibrary.bakeHD(logE: stock.hdLogE, density: stock.hdDensity, resolution: 512)
        let rawHD: BakedHDTable
        if stock.kind == .bwNegative {
            rawHD = integralRawHD
        } else {
            rawHD = FilmStockLibrary.bakeAnalyticalHD(
                rawTable: integralRawHD,
                baseDensity: stock.baseDensity,
                dyeDensity: stock.dyeDensity,
                statusFilters: Spectral.statusMFilters()
            )
        }
        let precompHD = options.enableDIR
            ? FilmStockLibrary.bakeDIRPrecompensatedHD(rawTable: rawHD, dirMatrix: stock.dirCouplers.matrix)
            : rawHD

        var negBaseDye = [SIMD4<Float>](repeating: .zero, count: Spectral.bandCount)
        for i in 0..<Spectral.bandCount {
            negBaseDye[i] = SIMD4<Float>(
                stock.baseDensity[i],
                stock.dyeDensity[0][i],
                stock.dyeDensity[1][i],
                stock.dyeDensity[2][i]
            )
        }

        let scanFilters = Spectral.scannerFilterSpectra()
        let enlargerLamp = Spectral.illuminantSpectrum(kelvin: printPaper.enlargerKelvin)
        let effectiveViewingKelvin = isOpticalPrint ? (options.viewingKelvin ?? printPaper.viewingKelvin) : 6500.0
        let viewLamp = Spectral.illuminantSpectrum(kelvin: effectiveViewingKelvin)

        var filterOrPrintSens = [SIMD4<Float>](repeating: .zero, count: Spectral.bandCount)
        var printBaseDye = [SIMD4<Float>](repeating: .zero, count: Spectral.bandCount)
        var viewCMF = [SIMD4<Float>](repeating: .zero, count: Spectral.bandCount)

        for i in 0..<Spectral.bandCount {
            if isOpticalPrint {
                filterOrPrintSens[i] = SIMD4<Float>(
                    enlargerLamp[i] * printPaper.sensitivity[0][i],
                    enlargerLamp[i] * printPaper.sensitivity[1][i],
                    enlargerLamp[i] * printPaper.sensitivity[2][i],
                    0.0
                )
            } else {
                filterOrPrintSens[i] = SIMD4<Float>(
                    scanFilters[0][i],
                    scanFilters[1][i],
                    scanFilters[2][i],
                    0.0
                )
            }
            printBaseDye[i] = SIMD4<Float>(
                printPaper.baseDensity[i],
                printPaper.dyeDensity[0][i],
                printPaper.dyeDensity[1][i],
                printPaper.dyeDensity[2][i]
            )
            viewCMF[i] = SIMD4<Float>(
                viewLamp[i] * SpectralTables.cieX[i],
                viewLamp[i] * SpectralTables.cieY[i],
                viewLamp[i] * SpectralTables.cieZ[i],
                0.0
            )
        }

        let midNetD = SIMD3<Float>(
            max(0.0, rawHD.sample(channel: 0, logE: stock.midGrayLogE) - rawHD.dMin[0]),
            isBW != 0 ? 0.0 : max(0.0, rawHD.sample(channel: 1, logE: stock.midGrayLogE) - rawHD.dMin[1]),
            isBW != 0 ? 0.0 : max(0.0, rawHD.sample(channel: 2, logE: stock.midGrayLogE) - rawHD.dMin[2])
        )
        let hiNetD = SIMD3<Float>(
            max(0.0, rawHD.sample(channel: 0, logE: stock.midGrayLogE + 0.30103) - rawHD.dMin[0]),
            isBW != 0 ? 0.0 : max(0.0, rawHD.sample(channel: 1, logE: stock.midGrayLogE + 0.30103) - rawHD.dMin[1]),
            isBW != 0 ? 0.0 : max(0.0, rawHD.sample(channel: 2, logE: stock.midGrayLogE + 0.30103) - rawHD.dMin[2])
        )
        let loNetD = SIMD3<Float>(
            max(0.0, rawHD.sample(channel: 0, logE: stock.midGrayLogE - 0.30103) - rawHD.dMin[0]),
            isBW != 0 ? 0.0 : max(0.0, rawHD.sample(channel: 1, logE: stock.midGrayLogE - 0.30103) - rawHD.dMin[1]),
            isBW != 0 ? 0.0 : max(0.0, rawHD.sample(channel: 2, logE: stock.midGrayLogE - 0.30103) - rawHD.dMin[2])
        )

        func integrateTransmission(netD: SIMD3<Float>, weights: [SIMD4<Float>]) -> SIMD3<Float> {
            var acc = SIMD3<Float>(repeating: 0.0)
            for i in 0..<Spectral.bandCount {
                let bd = negBaseDye[i]
                let D = bd.x + netD.x * bd.y + netD.y * bd.z + netD.z * bd.w
                let t = expf(-2.302585093 * max(D, 0.0))
                acc += t * SIMD3<Float>(weights[i].x, weights[i].y, weights[i].z)
            }
            return acc
        }

        let scanBaseT = integrateTransmission(netD: .zero, weights: filterOrPrintSens)
        let scanMidT = integrateTransmission(netD: midNetD, weights: filterOrPrintSens)
        let scanHiT = integrateTransmission(netD: hiNetD, weights: filterOrPrintSens)
        let scanLoT = integrateTransmission(netD: loNetD, weights: filterOrPrintSens)

        var scanMidD = SIMD3<Float>(
            -log10f(max(scanMidT.x / max(scanBaseT.x, 1e-7), 1e-7)),
            -log10f(max(scanMidT.y / max(scanBaseT.y, 1e-7), 1e-7)),
            -log10f(max(scanMidT.z / max(scanBaseT.z, 1e-7), 1e-7))
        )
        let scanHiD = SIMD3<Float>(
            -log10f(max(scanHiT.x / max(scanBaseT.x, 1e-7), 1e-7)),
            -log10f(max(scanHiT.y / max(scanBaseT.y, 1e-7), 1e-7)),
            -log10f(max(scanHiT.z / max(scanBaseT.z, 1e-7), 1e-7))
        )
        let scanLoD = SIMD3<Float>(
            -log10f(max(scanLoT.x / max(scanBaseT.x, 1e-7), 1e-7)),
            -log10f(max(scanLoT.y / max(scanBaseT.y, 1e-7), 1e-7)),
            -log10f(max(scanLoT.z / max(scanBaseT.z, 1e-7), 1e-7))
        )
        var scanGamma = (scanHiD - scanLoD) / 0.60206
        if isBW != 0 {
            scanMidD = SIMD3<Float>(repeating: scanMidD.y)
            scanGamma = SIMD3<Float>(repeating: scanGamma.y)
        }
        scanGamma = simd_max(scanGamma, SIMD3<Float>(repeating: 0.25))

        let integralPrintHD = FilmStockLibrary.bakeHD(logE: printPaper.hdLogE, density: printPaper.hdDensity, resolution: 512)
        let printHD = isOpticalPrint
            ? FilmStockLibrary.bakeAnalyticalHD(
                rawTable: integralPrintHD,
                baseDensity: printPaper.baseDensity,
                dyeDensity: printPaper.dyeDensity,
                statusFilters: Spectral.statusAFilters()
            )
            : integralPrintHD
        var enlargerBal = SIMD3<Float>(repeating: 1.0)
        for ch in 0..<3 {
            let targetEp = powf(10.0, printPaper.midGrayLogE[ch])
            enlargerBal[ch] = targetEp / max(scanMidT[ch], 1e-10)
        }
        var paperWhiteY: Float = 0.0
        for i in 0..<Spectral.bandCount {
            let refl = expf(-2.302585093 * max(printPaper.baseDensity[i], 0.0))
            paperWhiteY += refl * viewCMF[i].y
        }
        let paperWhiteNorm: Float = paperWhiteY > 1e-6 ? (1.0 / paperWhiteY) : 1.0

        let viewWhite = Spectral.whitePointXYZ(spectrum: viewLamp)
        let d65White = Spectral.whitePointXYZ(spectrum: SpectralTables.cieD65)
        let catMatrix = Spectral.bradfordAdaptationMatrix(from: viewWhite, to: d65White)
        let xyzToWork = Spectral.matMul3(Spectral.xyzToWorkingMatrix(colorSpace), catMatrix)
        let modeCode: UInt32
        switch options.readout {
        case .scanner: modeCode = 0
        case .print: modeCode = 1
        case .negative: modeCode = 2
        case .lut: modeCode = 3
        }

        let readU = ReadoutUniforms(
            mode: modeCode,
            isBW: isBW,
            printMinLogE: printHD.minLogE,
            printInvLogERange: 1.0 / max(printHD.maxLogE - printHD.minLogE, 1e-6),
            scanBaseT: SIMD4<Float>(scanBaseT.x, scanBaseT.y, scanBaseT.z, 0),
            scanMidD: SIMD4<Float>(scanMidD.x, scanMidD.y, scanMidD.z, 0),
            // w (scan contrast) is set per readout in `runSpectralReadoutToTexture`, so it is not part of the stock cache.
            scanGamma: SIMD4<Float>(scanGamma.x, scanGamma.y, scanGamma.z, 1.0),
            enlargerBalance: SIMD4<Float>(enlargerBal.x, enlargerBal.y, enlargerBal.z, paperWhiteNorm),
            printDMin: SIMD4<Float>(printHD.dMin[0], printHD.dMin[1], printHD.dMin[2], 0),
            xyzToWorkRow0: SIMD4<Float>(xyzToWork[0], xyzToWork[1], xyzToWork[2], 0),
            xyzToWorkRow1: SIMD4<Float>(xyzToWork[3], xyzToWork[4], xyzToWork[5], 0),
            xyzToWorkRow2: SIMD4<Float>(xyzToWork[6], xyzToWork[7], xyzToWork[8], 0),
            lutDomainMin: lutDomainMin,
            lutDomainMax: lutDomainMax
        )

        let probLUT = FilmStockLibrary.bakeSublayerProbLUT(grain: stock.grain, resolution: 256)

        return PreparedStock(
            stock: stock,
            rawHD: rawHD,
            precompHD: precompHD,
            readoutUniforms: readU,
            rawHDBuf: try makeBuffer(rawHD.values),
            precompHDBuf: try makeBuffer(precompHD.values),
            // The readout shader evaluates 10^-D as exp2(-D * log2(10)), so the dye tables are premultiplied.
            negBaseDyeBuf: try makeBuffer(negBaseDye.map { $0 * FilmPipeline.log2Of10 }),
            filterBuf: try makeBuffer(filterOrPrintSens),
            printBaseDyeBuf: try makeBuffer(printBaseDye.map { $0 * FilmPipeline.log2Of10 }),
            viewCMFBuf: try makeBuffer(viewCMF),
            printHDBuf: try makeBuffer(printHD.values),
            probLUTBuf: try makeBuffer(probLUT),
            lut3DTex: lut3DTex
        )
    }

    func runMacroDensity(
        inputTex: MTLTexture,
        colorSpace: WorkingColorSpace,
        prepared: PreparedStock,
        options: RenderOptions,
        ambientReferenceD65: Bool = false
    ) throws -> (texture: MTLTexture, gpuMs: Double) {
        let stock = prepared.stock
        let isBW: UInt32 = (stock.kind == .bwNegative) ? 1 : 0
        let w = inputTex.width
        let h = inputTex.height

        let balIlluminant = Spectral.illuminantSpectrum(kelvin: stock.balancedKelvin)
        let sceneKelvin = options.whiteBalanceKelvin ?? (ambientReferenceD65 ? 6500.0 : stock.balancedKelvin)
        var sceneIlluminant = Spectral.illuminantSpectrum(kelvin: sceneKelvin, duv: options.whiteBalanceDuv)
        if options.opticalFilter != .none {
            let filterTrans = Spectral.opticalFilterTransmittance(options.opticalFilter)
            var rawY = 0.0
            var filtY = 0.0
            for i in 0..<Spectral.bandCount {
                let l = Double(sceneIlluminant[i])
                let cy = Double(SpectralTables.cieY[i])
                rawY += l * cy
                filtY += l * Double(filterTrans[i]) * cy
            }
            // TTL exposure-compensated photopic normalization so filter shifts color temperature without plunging exposure.
            let ttlGain = filtY > 1e-12 ? Float(rawY / filtY) : 1.0
            for i in 0..<Spectral.bandCount {
                sceneIlluminant[i] *= filterTrans[i] * ttlGain
            }
        }

        let baseTrans = Spectral.baseTransmittanceSpectrum(kind: stock.kind)
        var calGain = SIMD4<Float>(repeating: 1.0)
        for ch in 0..<3 {
            var neutralIntegral: Float = 0.0
            for i in 0..<Spectral.bandCount {
                neutralIntegral += 0.18 * balIlluminant[i] * stock.sensitivity[ch][i]
            }
            calGain[ch] = 1.0 / max(neutralIntegral, 1e-10)
        }
        var neutralBaseIntegral: Float = 0.0
        for i in 0..<Spectral.bandCount {
            neutralBaseIntegral += 0.18 * balIlluminant[i] * baseTrans[i]
        }
        calGain.w = 1.0 / max(neutralBaseIntegral, 1e-10)

        var sensWeighted = [SIMD4<Float>](repeating: .zero, count: Spectral.bandCount)
        for i in 0..<Spectral.bandCount {
            let l = sceneIlluminant[i]
            sensWeighted[i] = SIMD4<Float>(
                l * stock.sensitivity[0][i],
                l * stock.sensitivity[1][i],
                l * stock.sensitivity[2][i],
                l * baseTrans[i]
            )
        }

        let inTex = inputTex
        let expRawTex = try makeTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
        let scratchTexA = try makeTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
        let scratchTexB = try makeTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
        let expOpticsTex = try makeTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
        // expRawTex is last read by combine_optics (or as the DIR blur scratch), so the final density reuses it.
        let densityTex = expRawTex

        let pxPerMm = FilmPipeline.pxPerMm(width: w, height: h, gauge: options.gauge)
        let mtfSigmaPx = stock.optics.mtfCoreSigmaMm * pxPerMm
        let haloBaseSigmaQPx = (stock.optics.halationRadiusMm * pxPerMm) * 0.25
        let haloStr = SIMD3<Float>(
            stock.optics.halationStrength[0] * options.halationScale,
            stock.optics.halationStrength[1] * options.halationScale,
            stock.optics.halationStrength[2] * options.halationScale
        )
        let useHalation = (max(haloStr.x, max(haloStr.y, haloStr.z)) > 1e-4) && (haloBaseSigmaQPx > 0.25)
        let toP3 = Spectral.workingToDisplayP3Matrix(colorSpace)

        guard let cmdBuf = context.commandQueue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw FilmPipelineError.commandBufferFailed("Could not create macro command buffer")
        }

        // Pass 1: Spectral Exposure
        var expU = SpectralExposeUniforms(
            toP3Row0: SIMD4<Float>(toP3[0], toP3[1], toP3[2], 0),
            toP3Row1: SIMD4<Float>(toP3[3], toP3[4], toP3[5], 0),
            toP3Row2: SIMD4<Float>(toP3[6], toP3[7], toP3[8], 0),
            calGain: calGain,
            isBW: isBW,
            lutRes: UInt32(SpectralTables.rgb2SpecResolution),
            exposureGain: powf(2.0, options.exposureEV),
            halfSensSum: 0.5 * sensWeighted.reduce(SIMD4<Float>.zero, +)
        )
        enc.setComputePipelineState(spectralExposePSO)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(expRawTex, index: 1)
        enc.setTexture(rgb2specTex, index: 2)
        enc.setBytes(&expU, length: MemoryLayout<SpectralExposeUniforms>.stride, index: 0)
        sensWeighted.withUnsafeBytes { ptr in
            enc.setBytes(ptr.baseAddress!, length: ptr.count, index: 1)
        }
        dispatch2D(encoder: enc, pso: spectralExposePSO, width: w, height: h)

        // Pass 2: Turbidity MTF + Halation (multi-octave pyramid when sigma is very large on high-MP frames)
        let mtfTex = encodeSeparableBlur(encoder: enc, src: expRawTex, tmp: scratchTexA, dst: scratchTexB, sigmaPx: mtfSigmaPx, width: w, height: h)
        // Halation pyramid textures are only allocated when halation is active.
        var haloTex1 = dummyHaloTex, haloTex2 = dummyHaloTex, haloTex3 = dummyHaloTex
        var invHaloGridSize = SIMD4<Float>(0, 0, 0, 0)
        if useHalation {
            var curTex = expRawTex
            var curW = w
            var curH = h
            var haloScale: Float = 1.0
            var haloSigma = stock.optics.halationRadiusMm * pxPerMm

            // Always downsample at least 4x (matching standard quarter-res halation); add extra 4x pyramid
            // octaves whenever sigma at the current level would exceed 32 px so huge radii on 42–100 MP
            // frames stay fast and completely uncapped without kernel truncation.
            repeat {
                let nextW = max(1, (curW + 3) / 4)
                let nextH = max(1, (curH + 3) / 4)
                let nextTex = try makeTexture(width: nextW, height: nextH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
                enc.setComputePipelineState(downsample4xPSO)
                enc.setTexture(curTex, index: 0)
                enc.setTexture(nextTex, index: 1)
                dispatch2D(encoder: enc, pso: downsample4xPSO, width: nextW, height: nextH)
                curTex = nextTex
                curW = nextW
                curH = nextH
                haloScale *= 4.0
                haloSigma *= 0.25
            } while haloSigma > 32.0 && curW > 4 && curH > 4

            let qBase = curTex
            let qTemp = try makeTexture(width: curW, height: curH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
            let qHalo1 = try makeTexture(width: curW, height: curH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
            let qHalo2 = try makeTexture(width: curW, height: curH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
            let qHalo3 = try makeTexture(width: curW, height: curH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)

            // Bounces at sigma, sqrt(2)*sigma, sqrt(3)*sigma via Gaussian semigroup cascade for sigma >= 1 px.
            haloTex1 = encodeSeparableBlur(encoder: enc, src: qBase, tmp: qTemp, dst: qHalo1, sigmaPx: haloSigma, width: curW, height: curH)
            if haloSigma >= 1.0 {
                haloTex2 = encodeSeparableBlur(encoder: enc, src: haloTex1, tmp: qTemp, dst: qHalo2, sigmaPx: haloSigma, width: curW, height: curH)
                haloTex3 = encodeSeparableBlur(encoder: enc, src: haloTex2, tmp: qTemp, dst: qHalo3, sigmaPx: haloSigma, width: curW, height: curH)
            } else {
                haloTex2 = encodeSeparableBlur(encoder: enc, src: qBase, tmp: qTemp, dst: qHalo2, sigmaPx: haloSigma * sqrtf(2.0), width: curW, height: curH)
                haloTex3 = encodeSeparableBlur(encoder: enc, src: qBase, tmp: qTemp, dst: qHalo3, sigmaPx: haloSigma * sqrtf(3.0), width: curW, height: curH)
            }
            invHaloGridSize = SIMD4<Float>(
                1.0 / (Float(curW) * haloScale),
                1.0 / (Float(curH) * haloScale),
                0.0,
                0.0
            )
        }

        let decay = max(0.0, min(0.95, stock.optics.halationBounceDecay))
        let b0: Float = 1.0, b1: Float = decay, b2: Float = decay * decay
        let bSum = b0 + b1 + b2
        var combU = CombineOpticsUniforms(
            halationStrength: SIMD4<Float>(haloStr.x, haloStr.y, haloStr.z, stock.optics.mtfScatterWeight),
            bounceWeights: SIMD4<Float>(b0 / bSum, b1 / bSum, b2 / bSum, useHalation ? 1.0 : 0.0),
            invHaloGridSize: invHaloGridSize
        )
        enc.setComputePipelineState(combineOpticsPSO)
        enc.setTexture(expRawTex, index: 0)
        enc.setTexture(mtfTex, index: 1)
        enc.setTexture(haloTex1, index: 2)
        enc.setTexture(haloTex2, index: 3)
        enc.setTexture(haloTex3, index: 4)
        enc.setTexture(expOpticsTex, index: 5)
        enc.setBytes(&combU, length: MemoryLayout<CombineOpticsUniforms>.stride, index: 0)
        dispatch2D(encoder: enc, pso: combineOpticsPSO, width: w, height: h)

        // Pass 3: H&D Sensitometry & DIR Couplers
        let dirM = stock.dirCouplers.matrix
        var rawHDU = HDUniforms(
            minLogE: prepared.rawHD.minLogE,
            invLogERange: 1.0 / max(prepared.rawHD.maxLogE - prepared.rawHD.minLogE, 1e-6),
            midGrayLogE: stock.midGrayLogE,
            isBW: isBW,
            dMin: SIMD4<Float>(prepared.rawHD.dMin[0], prepared.rawHD.dMin[1], prepared.rawHD.dMin[2], 0),
            dirRow0: SIMD4<Float>(dirM[0][0], dirM[0][1], dirM[0][2], 0),
            dirRow1: SIMD4<Float>(dirM[1][0], dirM[1][1], dirM[1][2], 0),
            dirRow2: SIMD4<Float>(dirM[2][0], dirM[2][1], dirM[2][2], 0)
        )

        if options.enableDIR {
            enc.setComputePipelineState(hdInitialPSO)
            enc.setTexture(expOpticsTex, index: 0)
            enc.setTexture(scratchTexA, index: 1)
            enc.setBytes(&rawHDU, length: MemoryLayout<HDUniforms>.stride, index: 0)
            enc.setBuffer(prepared.rawHDBuf, offset: 0, index: 1)
            dispatch2D(encoder: enc, pso: hdInitialPSO, width: w, height: h)

            let dirSigmaPx = stock.dirCouplers.diffusionSigmaMm * pxPerMm
            let dBlurTex = encodeSeparableBlur(encoder: enc, src: scratchTexA, tmp: expRawTex, dst: scratchTexB, sigmaPx: dirSigmaPx, width: w, height: h)

            var preHDU = rawHDU
            preHDU.minLogE = prepared.precompHD.minLogE
            preHDU.invLogERange = 1.0 / max(prepared.precompHD.maxLogE - prepared.precompHD.minLogE, 1e-6)
            preHDU.dMin = SIMD4<Float>(prepared.precompHD.dMin[0], prepared.precompHD.dMin[1], prepared.precompHD.dMin[2], 0)

            enc.setComputePipelineState(hdDIRPSO)
            enc.setTexture(expOpticsTex, index: 0)
            enc.setTexture(dBlurTex, index: 1)
            enc.setTexture(densityTex, index: 2)
            enc.setBytes(&preHDU, length: MemoryLayout<HDUniforms>.stride, index: 0)
            enc.setBuffer(prepared.precompHDBuf, offset: 0, index: 1)
            dispatch2D(encoder: enc, pso: hdDIRPSO, width: w, height: h)
        } else {
            enc.setComputePipelineState(hdInitialPSO)
            enc.setTexture(expOpticsTex, index: 0)
            enc.setTexture(densityTex, index: 1)
            enc.setBytes(&rawHDU, length: MemoryLayout<HDUniforms>.stride, index: 0)
            enc.setBuffer(prepared.rawHDBuf, offset: 0, index: 1)
            dispatch2D(encoder: enc, pso: hdInitialPSO, width: w, height: h)
        }

        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        if let err = cmdBuf.error {
            throw FilmPipelineError.commandBufferFailed(err.localizedDescription)
        }
        return (densityTex, max(0.0, (cmdBuf.gpuEndTime - cmdBuf.gpuStartTime) * 1000.0))
    }

    func runSpectralReadoutToTexture(
        densityTex: MTLTexture,
        prepared: PreparedStock,
        scanContrast: Float,
        pixelFormat: MTLPixelFormat,
        storage: MTLStorageMode
    ) throws -> (texture: MTLTexture, gpuMs: Double) {
        let width = densityTex.width
        let height = densityTex.height
        let outTex = try makeTexture(
            width: width,
            height: height,
            format: pixelFormat,
            usage: [.shaderRead, .shaderWrite],
            storage: storage
        )
        guard let cmdBuf = context.commandQueue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw FilmPipelineError.commandBufferFailed("Could not create readout command buffer")
        }

        var readU = prepared.readoutUniforms
        readU.scanGamma.w = scanContrast
        enc.setComputePipelineState(readoutPSO)
        enc.setTexture(densityTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setTexture(prepared.lut3DTex ?? dummyLUT3DTex, index: 2)
        enc.setBytes(&readU, length: MemoryLayout<ReadoutUniforms>.stride, index: 0)
        enc.setBuffer(prepared.negBaseDyeBuf, offset: 0, index: 1)
        enc.setBuffer(prepared.filterBuf, offset: 0, index: 2)
        enc.setBuffer(prepared.printBaseDyeBuf, offset: 0, index: 3)
        enc.setBuffer(prepared.viewCMFBuf, offset: 0, index: 4)
        enc.setBuffer(prepared.printHDBuf, offset: 0, index: 5)
        dispatch2D(encoder: enc, pso: readoutPSO, width: width, height: height)

        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        if let err = cmdBuf.error {
            throw FilmPipelineError.commandBufferFailed(err.localizedDescription)
        }
        return (outTex, max(0.0, (cmdBuf.gpuEndTime - cmdBuf.gpuStartTime) * 1000.0))
    }

    static let log2Of10 = Float(log2(10.0))

    /// Largest blur radius whose weight table (`radius + 1` floats) still fits the 4 KB `setBytes` limit.
    static let maxBlurRadius = 1023

    /// Normalized Gaussian half-kernel `w[0...radius]` with `w[0] + 2 * sum(w[1...radius]) == 1`,
    /// or `nil` when the blur is a no-op (`radius <= 0` or `sigma <= 1e-4`).
    static func gaussianHalfKernel(sigmaPx: Float) -> [Float]? {
        guard sigmaPx.isFinite, sigmaPx > 1e-4 else { return nil }
        let radius = min(Int(ceilf(3.0 * sigmaPx)), maxBlurRadius)
        guard radius > 0 else { return nil }
        let invTwoSigma2 = -0.5 / (Double(sigmaPx) * Double(sigmaPx))
        var w = (0...radius).map { k in exp(Double(k * k) * invTwoSigma2) }
        let norm = 1.0 / (w[0] + 2.0 * w[1...].reduce(0, +))
        for k in w.indices { w[k] *= norm }
        return w.map { Float($0) }
    }

    /// Encodes a separable Gaussian blur of `src` into `dst` (via `tmp`) and returns the texture holding the result:
    /// `dst`, or `src` itself when the blur is a no-op and both passes are skipped.
    /// When `ceil(3 * sigmaPx) > maxBlurRadius`, automatically cascades `N` semigroup sub-blurs of `sigmaPx / sqrt(N)`
    /// so arbitrarily large radii never truncate.
    private func encodeSeparableBlur(
        encoder: MTLComputeCommandEncoder,
        src: MTLTexture,
        tmp: MTLTexture,
        dst: MTLTexture,
        sigmaPx: Float,
        width: Int,
        height: Int
    ) -> MTLTexture {
        guard sigmaPx.isFinite, sigmaPx > 1e-4 else { return src }
        let maxSingleSigma = Float(FilmPipeline.maxBlurRadius) / 3.0
        let passCount = max(1, Int(ceilf((sigmaPx / maxSingleSigma) * (sigmaPx / maxSingleSigma))))
        let subSigma = sigmaPx / sqrtf(Float(passCount))
        guard let weights = FilmPipeline.gaussianHalfKernel(sigmaPx: subSigma) else { return src }
        var u = BlurUniforms(sigma: subSigma, radius: Int32(weights.count - 1))
        let weightBytes = weights.count * MemoryLayout<Float>.stride

        weights.withUnsafeBytes { wPtr in
            for passIdx in 0..<passCount {
                let passSrc = (passIdx == 0) ? src : dst
                encoder.setComputePipelineState(blurHPSO)
                encoder.setTexture(passSrc, index: 0)
                encoder.setTexture(tmp, index: 1)
                encoder.setBytes(&u, length: MemoryLayout<BlurUniforms>.stride, index: 0)
                encoder.setBytes(wPtr.baseAddress!, length: weightBytes, index: 1)
                dispatch2D(encoder: encoder, pso: blurHPSO, width: width, height: height)

                encoder.setComputePipelineState(blurVPSO)
                encoder.setTexture(tmp, index: 0)
                encoder.setTexture(dst, index: 1)
                encoder.setBytes(&u, length: MemoryLayout<BlurUniforms>.stride, index: 0)
                encoder.setBytes(wPtr.baseAddress!, length: weightBytes, index: 1)
                dispatch2D(encoder: encoder, pso: blurVPSO, width: width, height: height)
            }
        }
        return dst
    }

    private func makeTexture(
        width: Int,
        height: Int,
        format: MTLPixelFormat,
        usage: MTLTextureUsage,
        storage: MTLStorageMode = .shared
    ) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = usage
        desc.storageMode = storage
        guard let tex = context.device.makeTexture(descriptor: desc) else {
            throw FilmPipelineError.textureAllocationFailed
        }
        return tex
    }

    private func makeBuffer<T>(_ array: [T]) throws -> MTLBuffer {
        let length = array.count * MemoryLayout<T>.stride
        guard let buf = array.withUnsafeBytes({ ptr in
            context.device.makeBuffer(bytes: ptr.baseAddress!, length: length, options: .storageModeShared)
        }) else {
            throw FilmPipelineError.bufferAllocationFailed
        }
        return buf
    }

    private func upload(_ image: LinearImage, to texture: MTLTexture) {
        let bytesPerRow = image.width * 4 * MemoryLayout<Float>.size
        let region = MTLRegionMake2D(0, 0, image.width, image.height)
        image.pixels.withUnsafeBytes { ptr in
            texture.replace(region: region, mipmapLevel: 0, withBytes: ptr.baseAddress!, bytesPerRow: bytesPerRow)
        }
    }

    func readback(_ texture: MTLTexture, width: Int, height: Int) -> [Float] {
        let bytesPerRow = width * 4 * MemoryLayout<Float>.size
        let region = MTLRegionMake2D(0, 0, width, height)
        let count = width * height * 4
        // getBytes fills every element, so skip the zero fill.
        return [Float](unsafeUninitializedCapacity: count) { buf, initializedCount in
            texture.getBytes(buf.baseAddress!, bytesPerRow: bytesPerRow, from: region, mipmapLevel: 0)
            initializedCount = count
        }
    }

    private func dispatch2D(encoder: MTLComputeCommandEncoder, pso: MTLComputePipelineState, width: Int, height: Int) {
        let tgW = min(16, pso.threadExecutionWidth)
        let tgH = min(16, pso.maxTotalThreadsPerThreadgroup / tgW)
        encoder.dispatchThreads(
            MTLSize(width: width, height: height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1)
        )
    }

    @inline(__always)
    static func clampFloat(_ v: Float, _ lo: Float, _ hi: Float, fallback: Float? = nil) -> Float {
        guard v.isFinite else { return fallback ?? lo }
        return min(max(v, lo), hi)
    }
}

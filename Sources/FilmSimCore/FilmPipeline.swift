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
    /// Tint of the scene illuminant as a CIE 1960 Δuv offset (+ greenish, - magenta) from the untinted light at that Kelvin;
    /// `nil` or 0 is that light itself. A measured Δuv is relative to the Planckian locus: see `Spectral.tint(forDuv:kelvin:)`.
    public var whiteBalanceDuv: Float?
    /// Measured CIE 15 scene illuminant SPD preset (`.blackbodyDaylight` uses Kelvin/Δuv).
    public var illuminantPreset: SceneIlluminantPreset
    /// Physical on-lens color-conversion / light-balancing filter (baked spectrally into `sensWeighted`, 0 ms GPU).
    public var opticalFilter: OpticalFilter
    /// Optical print viewing illuminant Kelvin; `nil` uses the print paper's `viewingKelvin`.
    public var viewingKelvin: Float?
    public var halationScale: Float
    /// Halation optical model (`.fresnelFFT` Fresnel-TIR 2D Metal FFT or `.gaussianMultiBounce`).
    public var halationModel: HalationModel
    /// Optional chief-ray tilt: the direct beam's weak mirror reflection from the base lands further out towards the corners
    /// (EXIF focal length). The halation ring itself stays centred (default false).
    public var chiefRayTilt: Bool
    public var gauge: FilmGauge
    public var enableDIR: Bool
    /// Macro developer exhaustion / stand-development highlight compensation in [0, 1] (0 = off / byte-identical).
    public var developerExhaustion: Float
    /// Exposure time in seconds for power-law reciprocity failure (`nil` = use RAW EXIF shutter; bypassed for normal daylight speeds).
    public var shutterSeconds: Float?
    /// Push/pull development stops in `-2.0...3.0` (0.0 = normal / byte-identical; couples contrast, speed, fog, and grain radius).
    public var pushPullStops: Float
    /// Virtual scanner / densitometer spectral filter standard (ISO 5-3 Status M default, SMPTE APD, ADX16, or legacy Gaussian).
    public var scannerProfile: ScannerProfile
    /// Input encoding space fed into 3D `.cube` LUTs when `readout` is `.lut(...)` (sRGB default, CineonLog, ADX10, Linear).
    public var lutInputSpace: CubeLUTInputSpace
    /// B&W condenser-to-diffuser Callier Q-factor specularity in `0.0...1.0` (0.0 = diffused / byte-identical, 1.0 = condenser).
    public var callierSpecularity: Float
    /// Optional post-grain enlarger lens MTF blur sigma (mm on negative plane, 0.0 = sharp/off) for optical print readout.
    public var enlargerMtfSigmaMm: Float
    /// Optional post-grain enlarger optical veiling flare fraction in `0.0...0.05` (0.0 = off) for optical print readout.
    public var enlargerFlare: Float
    public var scanContrast: Float
    public var grainMode: GrainMode
    public var grainScale: Float
    /// Optional post-grain micro-DIR grain suppression (a smoothing step, not a published model) in `0...1` (0.0 = off / byte-identical).
    public var microDirStrength: Float
    public var seed: UInt32

    public init(
        stockID: String = "liminal_640t",
        readout: ReadoutMode = .scanner,
        exposureEV: Float = 0.0,
        whiteBalanceKelvin: Float? = nil,
        whiteBalanceDuv: Float? = nil,
        illuminantPreset: SceneIlluminantPreset = .blackbodyDaylight,
        opticalFilter: OpticalFilter = .none,
        viewingKelvin: Float? = nil,
        halationScale: Float = 1.0,
        halationModel: HalationModel = .fresnelFFT,
        chiefRayTilt: Bool = false,
        gauge: FilmGauge = .fullFrame35mm,
        enableDIR: Bool = true,
        developerExhaustion: Float = 0.0,
        shutterSeconds: Float? = nil,
        pushPullStops: Float = 0.0,
        scannerProfile: ScannerProfile = .statusM,
        lutInputSpace: CubeLUTInputSpace = .srgb,
        callierSpecularity: Float = 0.0,
        enlargerMtfSigmaMm: Float = 0.0,
        enlargerFlare: Float = 0.0,
        scanContrast: Float = 1.0,
        grainMode: GrainMode = .fast,
        grainScale: Float = 1.0,
        microDirStrength: Float = 0.0,
        seed: UInt32 = 42
    ) {
        self.stockID = stockID
        self.readout = readout
        self.exposureEV = exposureEV
        self.whiteBalanceKelvin = whiteBalanceKelvin
        self.whiteBalanceDuv = whiteBalanceDuv
        self.illuminantPreset = illuminantPreset
        self.opticalFilter = opticalFilter
        self.viewingKelvin = viewingKelvin
        self.halationScale = halationScale
        self.halationModel = halationModel
        self.chiefRayTilt = chiefRayTilt
        self.gauge = gauge
        self.enableDIR = enableDIR
        self.developerExhaustion = developerExhaustion
        self.shutterSeconds = shutterSeconds
        self.pushPullStops = pushPullStops
        self.scannerProfile = scannerProfile
        self.lutInputSpace = lutInputSpace
        self.callierSpecularity = callierSpecularity
        self.enlargerMtfSigmaMm = enlargerMtfSigmaMm
        self.enlargerFlare = enlargerFlare
        self.scanContrast = scanContrast
        self.grainMode = grainMode
        self.grainScale = grainScale
        self.microDirStrength = microDirStrength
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
    case pictureTooLarge(width: Int, height: Int)
    case bufferAllocationFailed
    case commandBufferFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .textureAllocationFailed:
            return "Failed to allocate Metal texture"
        case let .pictureTooLarge(width, height):
            return "This picture is \(width) × \(height) px. Latent can develop pictures up to 16,384 px on the longest side."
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
    var toRec2020Row0: SIMD4<Float>
    var toRec2020Row1: SIMD4<Float>
    var toRec2020Row2: SIMD4<Float>
    var calGain: SIMD4<Float>
    var isBW: UInt32
    var lutRes: UInt32
    var exposureGain: Float
    var useHalation: UInt32
    var halfSensSum: SIMD4<Float>
    var halfBaseSum: SIMD4<Float>
}

private struct BlurUniforms {
    var invDim: Float
    var tapCount: Int32
    var pad0: Int32 = 0
    var pad1: Int32 = 0
}

private struct CombineOpticsUniforms {
    var bounceWeights: SIMD4<Float>
    var invHaloGridSize: SIMD4<Float>
    var mtfCoreWeights: SIMD4<Float>
    var mtfFlareWeights: SIMD4<Float>
    var chiefRayParams: SIMD4<Float>
    var mirrorShare: SIMD4<Float>
}

private struct FFTUniforms {
    var imgW: UInt32
    var imgH: UInt32
    var fftW: UInt32
    var fftH: UInt32
    var log2W: UInt32
    var log2H: UInt32
    var padR: UInt32
    var pair: UInt32 = 0
    var maxRadiusPx: Float
    var psfNorm: Float
    var pad1: Float = 0
    var pad2: Float = 0
}

private struct CachedPSFKey: Equatable {
    let fftW: Int
    let fftH: Int
    let padR: Int
    let radiusPxQuant: Int
    let decayQuant: Int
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
    var intraDiag: SIMD4<Float>
    var exhaustion: SIMD4<Float>
    var invGridSizes: SIMD4<Float>
    var rlfExponents: SIMD4<Float>
    var rlfTiming: SIMD4<Float>
    var rlfHighExponents: SIMD4<Float>
    var reversalSpan: SIMD4<Float>
}

private struct EnlargerOpticsUniforms {
    var invFlareGrid: SIMD4<Float>
}

struct ReadoutUniforms: Equatable {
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
    var wcParams: SIMD4<Float>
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
    var channelCrystalScale: SIMD4<Float>
    var channelRadiusScale: SIMD4<Float>
}

private struct MicroscopeUniforms {
    var outWidth: UInt32
    var outHeight: UInt32
    var isBW: UInt32
    var seed: UInt32
    var tileOriginY: UInt32
    var tileHeight: UInt32
    var grainOff: UInt32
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
    var channelCrystalScale: SIMD4<Float>
    var channelRadiusScale: SIMD4<Float>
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
    let channelCrystalScale: SIMD3<Float>
    let channelRadiusScale: SIMD3<Float>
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
    let midGrayNetD: SIMD3<Float>
    let readoutUniforms: ReadoutUniforms
    let printMidGrayScale: Float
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

/// Mirrors `CropCopyParams` in `CropResample.metal`.
private struct CropCopyParams {
    var originX: UInt32
    var originY: UInt32
    var regionW: UInt32
    var regionH: UInt32
    var quarterTurns: UInt32
}

/// Mirrors `CropResampleParams` in `CropResample.metal`.
private struct CropResampleParams {
    var center: SIMD2<Float>
    var box: SIMD2<Float>
    var sinT: Float
    var cosT: Float
}

/// GPU-accelerated physically-based film & silver-halide crystal simulation pipeline on Apple Silicon Metal.
public final class FilmPipeline: @unchecked Sendable {
    public let context: MetalContext
    public let addons: AddonLibrary

    private let exposurePSO: MTLComputePipelineState
    private let spectralExposePSO: MTLComputePipelineState
    private let downsample2xPSO: MTLComputePipelineState
    private let downsample4xPSO: MTLComputePipelineState
    private let blurHPSO: MTLComputePipelineState
    private let blurVPSO: MTLComputePipelineState
    private let blurHRGBPSO: MTLComputePipelineState
    private let blurVRGBPSO: MTLComputePipelineState
    private let fftPSFRowsPSO: MTLComputePipelineState
    private let fftPSFColsPSO: MTLComputePipelineState
    private let fftImgRowsFwdPSO: MTLComputePipelineState
    private let fftImgColsConvPSO: MTLComputePipelineState
    private let fftImgRowsInvPSO: MTLComputePipelineState
    private let combineOpticsPSO: MTLComputePipelineState
    private let hdInitialPSO: MTLComputePipelineState
    private let hdDIRPSO: MTLComputePipelineState
    private let readoutPSO: MTLComputePipelineState
    private let enlargerExposePSO: MTLComputePipelineState
    private let readoutPrintIrradPSO: MTLComputePipelineState
    private let crystalTiledPSO: MTLComputePipelineState
    private let crystalTiledFastPSO: MTLComputePipelineState
    private let crystalTiledMicroDirPSO: MTLComputePipelineState
    private let crystalTiledMicroDirFastPSO: MTLComputePipelineState
    private let crystalMicroscopePSO: MTLComputePipelineState
    let microscope3DExtractPSO: MTLComputePipelineState
    let microscope3DRayGridPSO: MTLComputePipelineState
    private let cropCopyPSO: MTLComputePipelineState
    private let cropResamplePSO: MTLComputePipelineState

    private let rgb2specTex: MTLTexture
    private let dummyLUT3DTex: MTLTexture
    /// 1x1 placeholder bound to the halation slots of `combine_optics` when halation is off (never sampled).
    private let dummyHaloTex: MTLTexture
    private let psfCacheLock = NSLock()
    private var cachedPSFKey: CachedPSFKey?
    private var cachedPSFBuf: MTLBuffer?
    /// Guards the two caches of GrainTone.swift.
    let grainCacheLock = NSLock()
    var cachedToneShifts: [(key: GrainToneKey, shiftTex: MTLTexture, invSpan: SIMD4<Float>)] = []
    var wedgeCache = LRUCache<GrainWedge.Key, GrainWedge>(capacity: 4)

    public init(context: MetalContext, addons: AddonLibrary = .shared) throws {
        self.context = context
        self.addons = addons
        self.exposurePSO = try context.makeComputePipeline(functionName: "exposure_passthrough", serialize: false)
        self.spectralExposePSO = try context.makeComputePipeline(functionName: "spectral_expose", serialize: false)
        self.downsample2xPSO = try context.makeComputePipeline(functionName: "box_downsample_2x", serialize: false)
        self.downsample4xPSO = try context.makeComputePipeline(functionName: "box_downsample_4x", serialize: false)
        self.blurHPSO = try context.makeComputePipeline(functionName: "separable_blur_h", serialize: false)
        self.blurVPSO = try context.makeComputePipeline(functionName: "separable_blur_v", serialize: false)
        self.blurHRGBPSO = try context.makeComputePipeline(functionName: "separable_blur_h_rgb", serialize: false)
        self.blurVRGBPSO = try context.makeComputePipeline(functionName: "separable_blur_v_rgb", serialize: false)
        self.fftPSFRowsPSO = try context.makeComputePipeline(functionName: "fft_psf_rows_fwd", serialize: false)
        self.fftPSFColsPSO = try context.makeComputePipeline(functionName: "fft_psf_cols_fwd", serialize: false)
        self.fftImgRowsFwdPSO = try context.makeComputePipeline(functionName: "fft_img_rows_fwd", serialize: false)
        self.fftImgColsConvPSO = try context.makeComputePipeline(functionName: "fft_img_cols_convolve", serialize: false)
        self.fftImgRowsInvPSO = try context.makeComputePipeline(functionName: "fft_img_rows_inv", serialize: false)
        self.combineOpticsPSO = try context.makeComputePipeline(functionName: "combine_optics", serialize: false)
        self.hdInitialPSO = try context.makeComputePipeline(functionName: "hd_initial_density", serialize: false)
        self.hdDIRPSO = try context.makeComputePipeline(functionName: "hd_dir_develop", serialize: false)
        self.readoutPSO = try context.makeComputePipeline(functionName: "readout_spectral", serialize: false)
        self.enlargerExposePSO = try context.makeComputePipeline(functionName: "enlarger_expose_paper", serialize: false)
        self.readoutPrintIrradPSO = try context.makeComputePipeline(functionName: "readout_print_from_irradiance", serialize: false)
        self.crystalTiledPSO = try context.makeComputePipeline(functionName: "crystal_tiled_develop", serialize: false)
        self.crystalTiledFastPSO = try context.makeComputePipeline(functionName: "crystal_tiled_develop_fast", serialize: false)
        self.crystalTiledMicroDirPSO = try context.makeComputePipeline(functionName: "crystal_tiled_develop_micro_dir", serialize: false)
        self.crystalTiledMicroDirFastPSO = try context.makeComputePipeline(functionName: "crystal_tiled_develop_micro_dir_fast", serialize: false)
        self.crystalMicroscopePSO = try context.makeComputePipeline(functionName: "crystal_microscope", serialize: false)
        self.microscope3DExtractPSO = try context.makeComputePipeline(functionName: "m3d_extract_crystals", serialize: false)
        self.microscope3DRayGridPSO = try context.makeComputePipeline(functionName: "m3d_sample_ray_grid", serialize: false)
        self.cropCopyPSO = try context.makeComputePipeline(functionName: "crop_copy", serialize: false)
        self.cropResamplePSO = try context.makeComputePipeline(functionName: "crop_resample_lanczos", serialize: false)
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
        let floats = try Spectral.loadRGB2SpecRec2020Table()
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
            ambientReferenceD65: input.metadata.decodeMode == .physicalAmbient,
            sourceShutterSeconds: input.metadata.shutterSeconds,
            sourceFocalLengthMm: input.metadata.focalLengthIn35mm ?? input.metadata.focalLengthMm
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
            toneShift: try grainToneShift(macroDensityTex: macroDensityTex, prepared: prepared, options: options),
            prepared: prepared,
            scanContrast: options.scanContrast,
            enlargerMtfSigmaMm: options.enlargerMtfSigmaMm,
            enlargerFlare: options.enlargerFlare,
            pxPerMm: FilmPipeline.pxPerMm(width: input.width, height: input.height, gauge: options.gauge),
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
            ambientReferenceD65: input.metadata.decodeMode == .physicalAmbient,
            sourceShutterSeconds: input.metadata.shutterSeconds,
            sourceFocalLengthMm: input.metadata.focalLengthIn35mm ?? input.metadata.focalLengthMm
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
            enlargerMtfSigmaMm: options.enlargerMtfSigmaMm,
            enlargerFlare: options.enlargerFlare,
            pxPerMm: Float(outputSize) / max(fovMm.isFinite ? fovMm : 0.4, 0.05),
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

    /// The picture a crop cuts out of a developed full-frame texture (same pixel format). Without tilt an exact pixel copy
    /// (turned by whole quarter turns); otherwise Lanczos-3 in linear light. The film was developed on the whole photo, so
    /// grain, halation and sharpness are those of the uncropped render. A crop that changes nothing returns `texture`.
    public func cropped(_ texture: MTLTexture, crop: FrameCrop?) throws -> MTLTexture {
        guard let crop, !crop.isNoOp else { return texture }
        let mapping = crop.mapping(sourceWidth: Double(texture.width), sourceHeight: Double(texture.height))
        let out = mapping.outputSize
        if mapping.isAxisAligned, mapping.quarterTurns == 0, out.width == texture.width, out.height == texture.height {
            return texture
        }
        let outTex = try makeTexture(
            width: out.width, height: out.height, format: texture.pixelFormat,
            usage: [.shaderRead, .shaderWrite], storage: texture.storageMode == .shared ? .shared : .private
        )
        guard let cmdBuf = context.commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeComputeCommandEncoder() else {
            throw FilmPipelineError.commandBufferFailed("Could not create crop command buffer")
        }
        encoder.setTexture(texture, index: 0)
        encoder.setTexture(outTex, index: 1)
        if mapping.isAxisAligned {
            let region = mapping.copyRegion
            var params = CropCopyParams(
                originX: UInt32(region.x), originY: UInt32(region.y),
                regionW: UInt32(region.width), regionH: UInt32(region.height),
                quarterTurns: UInt32(mapping.quarterTurns)
            )
            encoder.setComputePipelineState(cropCopyPSO)
            encoder.setBytes(&params, length: MemoryLayout<CropCopyParams>.stride, index: 0)
            dispatch2D(encoder: encoder, pso: cropCopyPSO, width: out.width, height: out.height)
        } else {
            var params = CropResampleParams(
                center: SIMD2(Float(mapping.centerX), Float(mapping.centerY)),
                box: SIMD2(Float(mapping.boxWidth), Float(mapping.boxHeight)),
                sinT: Float(mapping.sin), cosT: Float(mapping.cos)
            )
            encoder.setComputePipelineState(cropResamplePSO)
            encoder.setBytes(&params, length: MemoryLayout<CropResampleParams>.stride, index: 0)
            dispatch2D(encoder: encoder, pso: cropResamplePSO, width: out.width, height: out.height)
        }
        encoder.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        if let err = cmdBuf.error {
            throw FilmPipelineError.commandBufferFailed(err.localizedDescription)
        }
        return outTex
    }

    /// `cropped` for a developed image on the CPU (export). A tilted crop is resampled on the GPU; without tilt the pixels are
    /// copied here, because a full-size upload and readback would take over a gigabyte for nothing.
    public func cropped(_ image: LinearImage, crop: FrameCrop?) throws -> LinearImage {
        guard let crop, !crop.isNoOp else { return image }
        let mapping = crop.mapping(sourceWidth: Double(image.width), sourceHeight: Double(image.height))
        if mapping.isAxisAligned { return Self.copied(image, mapping: mapping) }
        // The pool lets go of the uploaded photo before the result is read back.
        let tex = try autoreleasepool { try cropped(try uploadInputTexture(from: image), crop: crop) }
        return LinearImage(
            width: tex.width, height: tex.height, colorSpace: image.colorSpace,
            pixels: readback(tex, width: tex.width, height: tex.height), metadata: image.metadata
        )
    }

    /// The CPU counterpart of `crop_copy` in `CropResample.metal`: the same pixels, bit for bit.
    private static func copied(_ image: LinearImage, mapping: CropMapping) -> LinearImage {
        let region = mapping.copyRegion
        let (w, h) = mapping.outputSize
        let turns = mapping.quarterTurns
        if turns == 0, w == image.width, h == image.height { return image }
        let pixels = image.pixels.withUnsafeBufferPointer { srcBuf in
            [Float](unsafeUninitializedCapacity: w * h * 4) { dstBuf, count in
                // Each row of the result is written by one task only.
                nonisolated(unsafe) let src = UnsafeRawPointer(srcBuf.baseAddress!)
                nonisolated(unsafe) let dst = UnsafeMutableRawPointer(dstBuf.baseAddress!)
                let pixelBytes = 4 * MemoryLayout<Float>.size
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    // Source pixel of the row's first pixel, and the step to the next one.
                    let first: (x: Int, y: Int), step: Int
                    switch turns {
                    case 0: (first, step) = ((0, y), 1)
                    case 1: (first, step) = ((y, region.height - 1), -image.width)
                    case 2: (first, step) = ((region.width - 1, region.height - 1 - y), -1)
                    default: (first, step) = ((region.width - 1 - y, 0), image.width)
                    }
                    let start = (region.y + first.y) * image.width + region.x + first.x
                    for x in 0..<w {
                        let pixel = src.loadUnaligned(fromByteOffset: (start + x * step) * pixelBytes, as: SIMD4<Float>.self)
                        dst.storeBytes(of: pixel, toByteOffset: (y * w + x) * pixelBytes, as: SIMD4<Float>.self)
                    }
                }
                count = w * h * 4
            }
        }
        return LinearImage(width: w, height: h, colorSpace: image.colorSpace, pixels: pixels, metadata: image.metadata)
    }

    static func shouldRunGrain(prepared: PreparedStock, options: RenderOptions) -> Bool {
        options.grainMode != .none && hasGrain(prepared: prepared, options: options)
    }

    /// False when the Grain Scale is 0 or the stock has no crystals.
    private static func hasGrain(prepared: PreparedStock, options: RenderOptions) -> Bool {
        guard options.grainScale.isFinite, options.grainScale > 1e-4 else { return false }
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
        let pushPull = clampFloat(options.pushPullStops, -2.0, 3.0, fallback: 0.0)
        let devTimeRatio: Float = abs(pushPull) > 1e-4 ? powf(1.35, pushPull) : 1.0
        // Grain growth with development time: dye-cloud / silver-clump radius grows as r ~ tau^0.28 and RMS as tau^0.22.
        let radiusMult: Float = abs(pushPull) > 1e-4 ? powf(devTimeRatio, 0.28) : 1.0
        let rmsPushMult: Float = abs(pushPull) > 1e-4 ? powf(devTimeRatio, 0.22) : 1.0
        let effScale = max(rawScale * rmsPushMult, 0.05)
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
            grain.cloudRadiusUm[0] * radiusMult,
            grain.cloudRadiusUm[1] * radiusMult,
            grain.cloudRadiusUm[2] * radiusMult,
            0.0
        )
        let chNScale = isBW ? SIMD3<Float>(1, 1, 1) : grain.resolvedChannelCrystalScale
        let chRScale = isBW ? SIMD3<Float>(1, 1, 1) : grain.resolvedChannelRadiusScale
        let maxChR = max(chRScale.x, max(chRScale.y, chRScale.z))
        let maxRadiusScale = sqrtf(expf(2.8 * grain.sizeSpread - 0.5 * grain.sizeSpread * grain.sizeSpread))
        let rCutFactor: Float = isBW ? 1.35 : 2.6
        let rCutMax = SIMD4<Float>(
            rCutFactor * cloudRadiusUm.x * maxChR * maxRadiusScale,
            rCutFactor * cloudRadiusUm.y * maxChR * maxRadiusScale,
            rCutFactor * cloudRadiusUm.z * maxChR * maxRadiusScale,
            0.0
        )
        let chNSum: Double = isBW ? 1.0 : Double(chNScale.x + chNScale.y + chNScale.z)
        let totalNPerSqUm = Double(effN.x + effN.y + effN.z) * chNSum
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
            channelCrystalScale: chNScale,
            channelRadiusScale: chRScale,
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

    /// `params` are those of the whole picture, for a `macroDensityTex` that isn't the picture.
    func runGrainPass(
        macroDensityTex: MTLTexture,
        prepared: PreparedStock,
        options: RenderOptions,
        params: ResolvedGrainParams? = nil,
        progress: ((Float) -> Void)? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> (texture: MTLTexture, grainGpuMs: Double, simulatedCrystals: UInt64, cmdCount: Int) {
        let w = macroDensityTex.width
        let h = macroDensityTex.height
        let grainTex = try makeTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
        let grain = prepared.stock.grain
        let isFast = (options.grainMode == .fast)
        let gp = params ?? FilmPipeline.resolveGrainParams(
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

                let microDir = FilmPipeline.clampFloat(options.microDirStrength, 0.0, 1.0, fallback: 0.0)
                let isRevFlag: Float = (prepared.stock.kind == .colorReversal) ? 1.0 : 0.0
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
                    cellSizeUm: gp.cellSize,
                    channelCrystalScale: SIMD4<Float>(gp.channelCrystalScale.x, gp.channelCrystalScale.y, gp.channelCrystalScale.z, microDir),
                    channelRadiusScale: SIMD4<Float>(gp.channelRadiusScale.x, gp.channelRadiusScale.y, gp.channelRadiusScale.z, isRevFlag)
                )

                let microDirPSO = isFast ? crystalTiledMicroDirFastPSO : crystalTiledMicroDirPSO
                let plainPSO = isFast ? crystalTiledFastPSO : crystalTiledPSO
                enc.setComputePipelineState(!gp.isBW && microDir > 1e-4 ? microDirPSO : plainPSO)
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
        // Grain Scale 0 is "no grain", as in the normal render, and not the smallest scale, whose crystals take seconds to draw.
        let grainOff = !FilmPipeline.hasGrain(prepared: prepared, options: options)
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
        let bandRows = grainOff ? outputSize : max(16, min(outputSize, Int(microBudget / testsPerRow)))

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
                grainOff: grainOff ? 1 : 0,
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
                cellSizeUm: gp.cellSize,
                channelCrystalScale: SIMD4<Float>(gp.channelCrystalScale.x, gp.channelCrystalScale.y, gp.channelCrystalScale.z, 0.0),
                channelRadiusScale: SIMD4<Float>(gp.channelRadiusScale.x, gp.channelRadiusScale.y, gp.channelRadiusScale.z, (prepared.stock.kind == .colorReversal) ? 1.0 : 0.0)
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

        let crystalsInPatch = grainOff ? 0 : gp.expectedCrystals(areaSqUm: Double(fovUm) * Double(fovUm))
        return (microDensityTex, totalMicroMs, crystalsInPatch, cmdCount)
    }

    func prepareStock(options: RenderOptions, colorSpace: WorkingColorSpace) throws -> PreparedStock {
        let stock = try addons.stock(id: options.stockID)
        let isBW: UInt32 = (stock.kind == .bwNegative) ? 1 : 0
        let isReversal = (stock.kind == .colorReversal)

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
        let normalRawHD: BakedHDTable
        switch stock.kind {
        case .bwNegative:
            normalRawHD = integralRawHD
        case .colorNegative:
            normalRawHD = FilmStockLibrary.bakeAnalyticalHD(
                rawTable: integralRawHD,
                baseDensity: stock.baseDensity,
                dyeDensity: stock.dyeDensity,
                statusFilters: Spectral.statusMFilters()
            )
        case .colorReversal:
            // E-6 reversal slides are measured in ISO 5-3 Status A (transparency projection standard).
            normalRawHD = FilmStockLibrary.bakeAnalyticalHD(
                rawTable: integralRawHD,
                baseDensity: stock.baseDensity,
                dyeDensity: stock.dyeDensity,
                statusFilters: Spectral.statusAFilters()
            )
        }
        let rawHD = FilmStockLibrary.applyPushPullKinetics(
            normalAnalyticalHD: normalRawHD,
            stock: stock,
            pushPullStops: options.pushPullStops
        )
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

        let scanFilters = Spectral.scannerFilterSpectra(profile: options.scannerProfile)
        let callierSpec = (isBW != 0) ? FilmPipeline.clampFloat(options.callierSpecularity, 0.0, 1.0, fallback: 0.0) : 0.0
        let useAdx16Matrix = (isBW == 0) && (options.scannerProfile == .adx16)
        let enlargerLamp = Spectral.illuminantSpectrum(kelvin: printPaper.enlargerKelvin)
        let effectiveViewingKelvin: Float
        if isOpticalPrint {
            effectiveViewingKelvin = options.viewingKelvin ?? printPaper.viewingKelvin
        } else if isReversal {
            // Standard ISO 3664 D50 (5000 K) transparency light table unless user overrides viewingKelvin.
            effectiveViewingKelvin = options.viewingKelvin ?? 5000.0
        } else {
            effectiveViewingKelvin = 6500.0
        }
        let viewLamp = Spectral.illuminantSpectrum(kelvin: effectiveViewingKelvin)

        var filterOrPrintSens = [SIMD4<Float>](repeating: .zero, count: Spectral.bandCount)
        var printBaseDye = [SIMD4<Float>](repeating: .zero, count: Spectral.bandCount)
        var viewCMF = [SIMD4<Float>](repeating: .zero, count: Spectral.bandCount)

        let wcParams = isOpticalPrint ? printPaper.williamsClapperParams : nil
        let wcRg = wcParams?.bareBaseReflectance(fromBaseDensity: printPaper.baseDensity)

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
            if let rg = wcRg {
                // Reflective path (Clapper-Yule-type internal reflection): .x = bare paper R_g(lambda), .yzw = 2*log2(10)*dye_CMY(lambda).
                let twoLog2 = 2.0 * FilmPipeline.log2Of10
                printBaseDye[i] = SIMD4<Float>(
                    rg[i],
                    printPaper.dyeDensity[0][i] * twoLog2,
                    printPaper.dyeDensity[1][i] * twoLog2,
                    printPaper.dyeDensity[2][i] * twoLog2
                )
            } else {
                // Transmissive Beer-Lambert path: premultiplied by log2(10) so 10^-D == exp2(-D').
                printBaseDye[i] = SIMD4<Float>(
                    printPaper.baseDensity[i] * FilmPipeline.log2Of10,
                    printPaper.dyeDensity[0][i] * FilmPipeline.log2Of10,
                    printPaper.dyeDensity[1][i] * FilmPipeline.log2Of10,
                    printPaper.dyeDensity[2][i] * FilmPipeline.log2Of10
                )
            }
            viewCMF[i] = SIMD4<Float>(
                viewLamp[i] * SpectralTables.cieX[i],
                viewLamp[i] * SpectralTables.cieY[i],
                viewLamp[i] * SpectralTables.cieZ[i],
                0.0
            )
        }

        // Anchor scanner & print enlarger calibration to normal (N = 0) development so push/pull processing
        // changes contrast and speed rather than being auto-cancelled by the scanner.
        let midNetD = SIMD3<Float>(
            max(0.0, normalRawHD.sample(channel: 0, logE: stock.midGrayLogE) - normalRawHD.dMin[0]),
            isBW != 0 ? 0.0 : max(0.0, normalRawHD.sample(channel: 1, logE: stock.midGrayLogE) - normalRawHD.dMin[1]),
            isBW != 0 ? 0.0 : max(0.0, normalRawHD.sample(channel: 2, logE: stock.midGrayLogE) - normalRawHD.dMin[2])
        )
        let hiNetD = SIMD3<Float>(
            max(0.0, normalRawHD.sample(channel: 0, logE: stock.midGrayLogE + 0.30103) - normalRawHD.dMin[0]),
            isBW != 0 ? 0.0 : max(0.0, normalRawHD.sample(channel: 1, logE: stock.midGrayLogE + 0.30103) - normalRawHD.dMin[1]),
            isBW != 0 ? 0.0 : max(0.0, normalRawHD.sample(channel: 2, logE: stock.midGrayLogE + 0.30103) - normalRawHD.dMin[2])
        )
        let loNetD = SIMD3<Float>(
            max(0.0, normalRawHD.sample(channel: 0, logE: stock.midGrayLogE - 0.30103) - normalRawHD.dMin[0]),
            isBW != 0 ? 0.0 : max(0.0, normalRawHD.sample(channel: 1, logE: stock.midGrayLogE - 0.30103) - normalRawHD.dMin[1]),
            isBW != 0 ? 0.0 : max(0.0, normalRawHD.sample(channel: 2, logE: stock.midGrayLogE - 0.30103) - normalRawHD.dMin[2])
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
        // Anchor B&W mid-gray timing through the Callier Q-factor so dialing condenser specularity
        // adds crisp highlight/shadow contrast without shifting mid-gray exposure.
        let midNetDForReadout = (isBW != 0 && callierSpec > 1e-4)
            ? SIMD3<Float>(Spectral.callierEffectiveDensity(midNetD.x, specularity: callierSpec), 0, 0)
            : midNetD
        let scanMidT = integrateTransmission(netD: midNetDForReadout, weights: filterOrPrintSens)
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
        var deltaHiLo = scanHiD - scanLoD
        if useAdx16Matrix {
            let cdd = deltaHiLo * SIMD3<Float>(1.00, 0.92, 0.95)
            let m = Spectral.adxCDDToCIDMatrix
            deltaHiLo = SIMD3<Float>(
                m[0] * cdd.x + m[1] * cdd.y + m[2] * cdd.z,
                m[3] * cdd.x + m[4] * cdd.y + m[5] * cdd.z,
                m[6] * cdd.x + m[7] * cdd.y + m[8] * cdd.z
            )
        }
        var scanGamma = deltaHiLo / 0.60206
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
                statusFilters: Spectral.statusAFilters(),
                williamsClapper: wcParams
            )
            : integralPrintHD
        var enlargerBal = SIMD3<Float>(repeating: 1.0)
        for ch in 0..<3 {
            let targetEp = powf(10.0, printPaper.midGrayLogE[ch])
            enlargerBal[ch] = targetEp / max(scanMidT[ch], 1e-10)
        }
        var paperWhiteY: Float = 0.0
        for i in 0..<Spectral.bandCount {
            let refl: Float
            if let wc = wcParams, let rg = wcRg {
                let u = rg[i]
                refl = wc.rSpec + (wc.transmissionScale * u) / max(1.0 - wc.r2 * u, 1e-4)
            } else {
                refl = expf(-2.302585093 * max(printPaper.baseDensity[i], 0.0))
            }
            paperWhiteY += refl * viewCMF[i].y
        }
        let paperWhiteNorm: Float = paperWhiteY > 1e-6 ? (1.0 / paperWhiteY) : 1.0
        var slideWhiteY: Float = 0.0
        for i in 0..<Spectral.bandCount {
            slideWhiteY += expf(-2.302585093 * max(stock.baseDensity[i], 0.0)) * viewCMF[i].y
        }
        let slideWhiteNorm: Float = slideWhiteY > 1e-6 ? (1.0 / slideWhiteY) : 1.0

        let viewWhite = Spectral.whitePointXYZ(spectrum: viewLamp)
        let d65White = Spectral.whitePointXYZ(spectrum: SpectralTables.cieD65)
        let catMatrix = Spectral.bradfordAdaptationMatrix(from: viewWhite, to: d65White)
        let xyzToWork = Spectral.matMul3(Spectral.xyzToWorkingMatrix(colorSpace), catMatrix)
        let modeCode: UInt32
        switch options.readout {
        case .scanner: modeCode = isReversal ? 4 : 0
        case .print: modeCode = 1
        case .negative: modeCode = isReversal ? 4 : 2
        case .lut: modeCode = isReversal ? 5 : 3
        }
        let whiteNorm = (isReversal && !isOpticalPrint) ? slideWhiteNorm : paperWhiteNorm
        let printMidGrayScale: Float = 1.0 / max(powf(10.0, printPaper.midGrayLogE[1]), 1e-6)

        let wcUniform: SIMD4<Float>
        if let wc = wcParams {
            wcUniform = SIMD4<Float>(1.0, wc.transmissionScale, wc.r2, wc.rSpec)
        } else {
            wcUniform = SIMD4<Float>(0.0, 0.0, 0.0, 0.0)
        }

        let readU = ReadoutUniforms(
            mode: modeCode,
            isBW: isBW,
            printMinLogE: printHD.minLogE,
            printInvLogERange: 1.0 / max(printHD.maxLogE - printHD.minLogE, 1e-6),
            scanBaseT: SIMD4<Float>(scanBaseT.x, scanBaseT.y, scanBaseT.z, callierSpec),
            scanMidD: SIMD4<Float>(scanMidD.x, scanMidD.y, scanMidD.z, useAdx16Matrix ? 1.0 : 0.0),
            // w (scan contrast) is set per readout in `runSpectralReadoutToTexture`, so it is not part of the stock cache.
            scanGamma: SIMD4<Float>(scanGamma.x, scanGamma.y, scanGamma.z, 1.0),
            enlargerBalance: SIMD4<Float>(enlargerBal.x, enlargerBal.y, enlargerBal.z, whiteNorm),
            printDMin: SIMD4<Float>(printHD.dMin[0], printHD.dMin[1], printHD.dMin[2], options.lutInputSpace.shaderCode),
            xyzToWorkRow0: SIMD4<Float>(xyzToWork[0], xyzToWork[1], xyzToWork[2], 0),
            xyzToWorkRow1: SIMD4<Float>(xyzToWork[3], xyzToWork[4], xyzToWork[5], 0),
            xyzToWorkRow2: SIMD4<Float>(xyzToWork[6], xyzToWork[7], xyzToWork[8], 0),
            lutDomainMin: lutDomainMin,
            lutDomainMax: lutDomainMax,
            wcParams: wcUniform
        )

        let probLUT = FilmStockLibrary.bakeSublayerProbLUT(grain: stock.grain, resolution: 256)

        return PreparedStock(
            stock: stock,
            rawHD: rawHD,
            precompHD: precompHD,
            midGrayNetD: midNetD,
            readoutUniforms: readU,
            printMidGrayScale: printMidGrayScale,
            rawHDBuf: try makeBuffer(rawHD.values),
            precompHDBuf: try makeBuffer(precompHD.values),
            // The readout shader evaluates 10^-D as exp2(-D * log2(10)), so the dye tables are premultiplied.
            negBaseDyeBuf: try makeBuffer(negBaseDye.map { $0 * FilmPipeline.log2Of10 }),
            filterBuf: try makeBuffer(filterOrPrintSens),
            printBaseDyeBuf: try makeBuffer(printBaseDye),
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
        ambientReferenceD65: Bool = false,
        sourceShutterSeconds: Float? = nil,
        sourceFocalLengthMm: Float? = nil
    ) throws -> (texture: MTLTexture, gpuMs: Double) {
        let stock = prepared.stock
        let isBW: UInt32 = (stock.kind == .bwNegative) ? 1 : 0
        let w = inputTex.width
        let h = inputTex.height

        let balIlluminant = Spectral.illuminantSpectrum(kelvin: stock.balancedKelvin)
        let sceneKelvin = options.whiteBalanceKelvin ?? (ambientReferenceD65 ? 6500.0 : stock.balancedKelvin)
        var sceneIlluminant = Spectral.illuminantSpectrum(
            preset: options.illuminantPreset,
            kelvin: sceneKelvin,
            tint: options.whiteBalanceDuv
        )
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

        let pxPerMm = FilmPipeline.pxPerMm(width: w, height: h, gauge: options.gauge)
        let haloBaseSigmaQPx = (stock.optics.halationRadiusMm * pxPerMm) * 0.25
        let haloStr = SIMD3<Float>(
            stock.optics.halationStrength[0] * options.halationScale,
            stock.optics.halationStrength[1] * options.halationScale,
            stock.optics.halationStrength[2] * options.halationScale
        )
        let useHalation = (max(haloStr.x, max(haloStr.y, haloStr.z)) > 1e-4) && (haloBaseSigmaQPx > 0.25)

        // Light that gets through the emulsion to the base (Carey Lea yellow filter included) and back into each layer,
        // weighted by that layer's own sensitivity. A neutral at the film's balance reflects `haloStr` times its exposure.
        let baseTrans = Spectral.baseTransmittanceSpectrum(kind: stock.kind)
        var baseGain = SIMD4<Float>.zero
        var calGain = SIMD4<Float>(repeating: 1.0)
        for ch in 0..<3 {
            var neutralIntegral: Float = 0.0
            var neutralBaseIntegral: Float = 0.0
            for i in 0..<Spectral.bandCount {
                let neutral = 0.18 * balIlluminant[i] * stock.sensitivity[ch][i]
                neutralIntegral += neutral
                neutralBaseIntegral += neutral * baseTrans[i]
            }
            calGain[ch] = 1.0 / max(neutralIntegral, 1e-10)
            baseGain[ch] = useHalation ? haloStr[ch] * neutralIntegral / max(neutralBaseIntegral, 1e-10) : 0.0
        }

        var sensWeighted = [SIMD4<Float>](repeating: .zero, count: Spectral.bandCount)
        var baseWeighted = sensWeighted
        for i in 0..<Spectral.bandCount {
            let l = sceneIlluminant[i]
            sensWeighted[i] = SIMD4<Float>(
                l * stock.sensitivity[0][i],
                l * stock.sensitivity[1][i],
                l * stock.sensitivity[2][i],
                0.0
            )
            baseWeighted[i] = sensWeighted[i] * baseTrans[i] * baseGain
        }

        let inTex = inputTex
        let expRawTex = try makeTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
        let scratchTexA = try makeTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
        let scratchTexB = try makeTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
        let expOpticsTex = try makeTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)

        let mtfCoreSigmaPx = stock.optics.resolvedCoreSigmaMm * pxPerMm
        let mtfFlareSigmaPx = stock.optics.resolvedFlareSigmaMm * pxPerMm
        let mtfFlareW = stock.optics.resolvedFlareWeight
        let useFlare = (max(mtfFlareW.x, max(mtfFlareW.y, mtfFlareW.z)) > 1e-4)
            && (max(mtfFlareSigmaPx.x, max(mtfFlareSigmaPx.y, mtfFlareSigmaPx.z)) > 0.25)
        let toRec2020 = Spectral.workingToRec2020Matrix(colorSpace)

        guard let cmdBuf = context.commandQueue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw FilmPipelineError.commandBufferFailed("Could not create macro command buffer")
        }
        // Metal ends the process when an encoder is released open, so a throw below has to close it.
        var encoding = true
        defer { if encoding { enc.endEncoding() } }

        // Pass 1: Spectral Exposure
        var expU = SpectralExposeUniforms(
            toRec2020Row0: SIMD4<Float>(toRec2020[0], toRec2020[1], toRec2020[2], 0),
            toRec2020Row1: SIMD4<Float>(toRec2020[3], toRec2020[4], toRec2020[5], 0),
            toRec2020Row2: SIMD4<Float>(toRec2020[6], toRec2020[7], toRec2020[8], 0),
            calGain: calGain,
            isBW: isBW,
            lutRes: UInt32(SpectralTables.rgb2SpecResolution),
            exposureGain: powf(2.0, options.exposureEV),
            useHalation: useHalation ? 1 : 0,
            halfSensSum: 0.5 * sensWeighted.reduce(SIMD4<Float>.zero, +),
            halfBaseSum: 0.5 * baseWeighted.reduce(SIMD4<Float>.zero, +)
        )
        enc.setComputePipelineState(spectralExposePSO)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(expRawTex, index: 1)
        enc.setTexture(rgb2specTex, index: 2)
        // The base light only has to last until it is downsampled below, before expOpticsTex gets its own content.
        let baseLightTex = expOpticsTex
        enc.setTexture(baseLightTex, index: 3)
        enc.setBytes(&expU, length: MemoryLayout<SpectralExposeUniforms>.stride, index: 0)
        sensWeighted.withUnsafeBytes { ptr in
            enc.setBytes(ptr.baseAddress!, length: ptr.count, index: 1)
        }
        baseWeighted.withUnsafeBytes { ptr in
            enc.setBytes(ptr.baseAddress!, length: ptr.count, index: 2)
        }
        dispatch2D(encoder: enc, pso: spectralExposePSO, width: w, height: h)

        // Pass 2: Per-channel Turbidity MTF (core + flare Gaussians) + Multi-Octave Halation
        let mtfCoreTex = encodeSeparableBlurRGB(encoder: enc, src: expRawTex, tmp: scratchTexA, dst: scratchTexB, sigmaPx: mtfCoreSigmaPx, width: w, height: h)
        var extraFullTex: MTLTexture? = nil
        var mtfFlareTex: MTLTexture = dummyHaloTex
        var invFlareGrid = SIMD2<Float>(0, 0)
        if useFlare {
            let maxFlareS = max(mtfFlareSigmaPx.x, max(mtfFlareSigmaPx.y, mtfFlareSigmaPx.z))
            if maxFlareS > 1.8 && min(w, h) > 8 {
                // Wide turbidity flare (~3–6% weight, sigma > 1.8 px) runs at 2x downsample (8x faster, 0.25x VRAM).
                let fW = max(1, (w + 1) / 2)
                let fH = max(1, (h + 1) / 2)
                let fBase = try makeTexture(width: fW, height: fH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
                let fTmp = try makeTexture(width: fW, height: fH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
                let fDst = try makeTexture(width: fW, height: fH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
                enc.setComputePipelineState(downsample2xPSO)
                enc.setTexture(expRawTex, index: 0)
                enc.setTexture(fBase, index: 1)
                dispatch2D(encoder: enc, pso: downsample2xPSO, width: fW, height: fH)
                mtfFlareTex = encodeSeparableBlurRGB(encoder: enc, src: fBase, tmp: fTmp, dst: fDst, sigmaPx: mtfFlareSigmaPx * 0.5, width: fW, height: fH)
                invFlareGrid = SIMD2<Float>(1.0 / (Float(fW) * 2.0), 1.0 / (Float(fH) * 2.0))
            } else {
                let flareDst = try makeTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
                extraFullTex = flareDst
                mtfFlareTex = encodeSeparableBlurRGB(encoder: enc, src: expRawTex, tmp: scratchTexA, dst: flareDst, sigmaPx: mtfFlareSigmaPx, width: w, height: h)
                invFlareGrid = SIMD2<Float>(1.0 / Float(w), 1.0 / Float(h))
            }
        }
        // Halation pyramid textures are only allocated when halation is active.
        var haloTex1 = dummyHaloTex, haloTex2 = dummyHaloTex, haloTex3 = dummyHaloTex
        var invHaloGridSize = SIMD4<Float>(0, 0, 0, 0)
        let decay = max(0.0, min(0.95, stock.optics.halationBounceDecay))
        var bounceWeightsVec = SIMD4<Float>(1.0, 0.0, 0.0, 0.0)
        var newPSF: (key: CachedPSFKey, buffer: MTLBuffer)? = nil
        // The base light before it spreads, on the halo's grid.
        var unspreadTex = dummyHaloTex
        if useHalation {
            let b0: Float = 1.0, b1: Float = decay, b2: Float = decay * decay
            let bSum = b0 + b1 + b2
            if options.halationModel == .fresnelFFT {
                let (fftOut, unspread, invGrid, encodedPSF) = try encodeFresnelFFTHalation(
                    encoder: enc,
                    baseLightTex: baseLightTex,
                    // One transform carries red and green (or the single B&W layer), a second one blue.
                    pairs: isBW == 0 && haloStr.z > 1e-6 ? 2 : 1,
                    width: w,
                    height: h,
                    radiusMm: stock.optics.halationRadiusMm,
                    decay: decay,
                    pxPerMm: pxPerMm
                )
                haloTex1 = fftOut
                unspreadTex = unspread
                newPSF = encodedPSF
                invHaloGridSize = SIMD4<Float>(invGrid.x, invGrid.y, 0.0, 0.0)
                bounceWeightsVec = SIMD4<Float>(1.0, 0.0, 0.0, 1.0)
            } else {
                var curTex = baseLightTex
                var curW = w
                var curH = h
                var haloScale: Float = 1.0
                // Here the radius is the first bounce's sigma. That is not the ring's radius, but it gives the whole halo about
                // the spread of the Fresnel model (RMS radius 1.8 against 1.6 radii), so both grow alike with the base.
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
                unspreadTex = qBase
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
                bounceWeightsVec = SIMD4<Float>(b0 / bSum, b1 / bSum, b2 / bSum, 1.0)
            }
        }

        let coreW = SIMD3<Float>(repeating: stock.optics.mtfScatterWeight)
        var chiefRayVec = SIMD4<Float>.zero
        var mirrorShare = SIMD4<Float>.zero
        if useHalation && options.chiefRayTilt {
            let nBase: Float = 1.49
            let rCriticalMm = 0.54 * stock.optics.halationRadiusMm
            let twoBaseDepthMm = rCriticalMm * sqrtf(nBase * nBase - 1.0)
            let longPx = Float(max(w, h))
            let filmW = (Float(w) / longPx) * options.gauge.longEdgeMm
            let filmH = (Float(h) / longPx) * options.gauge.longEdgeMm
            // The focal length that gives the virtual frame the photo's angle of view (35 mm equivalent, by the diagonal).
            let focal35 = FilmPipeline.clampFloat(sourceFocalLengthMm ?? 35.0, 10.0, 400.0, fallback: 35.0)
            chiefRayVec = SIMD4<Float>(twoBaseDepthMm, focal35 * hypotf(filmW, filmH) / hypotf(36.0, 24.0), filmW, filmH)
            // Light the emulsion didn't scatter reaches the back of the base as a beam, and 3.9% of it is reflected. Of the
            // scattered light 59% is: the Fresnel reflectance over all angles, total reflection included.
            let mirror = powf((nBase - 1.0) / (nBase + 1.0), 2.0)
            let scattered = simd_clamp(coreW + (useFlare ? mtfFlareW : .zero), .zero, .one)
            let direct = mirror * (.one - scattered)
            mirrorShare = SIMD4<Float>(direct / (direct + 0.59 * scattered), 0.0)
        }
        var combU = CombineOpticsUniforms(
            bounceWeights: bounceWeightsVec,
            invHaloGridSize: SIMD4<Float>(invHaloGridSize.x, invHaloGridSize.y, invFlareGrid.x, invFlareGrid.y),
            mtfCoreWeights: SIMD4<Float>(coreW.x, coreW.y, coreW.z, useFlare ? 1.0 : 0.0),
            mtfFlareWeights: SIMD4<Float>(mtfFlareW.x, mtfFlareW.y, mtfFlareW.z, 0.0),
            chiefRayParams: chiefRayVec,
            mirrorShare: mirrorShare
        )
        enc.setComputePipelineState(combineOpticsPSO)
        enc.setTexture(expRawTex, index: 0)
        enc.setTexture(mtfCoreTex, index: 1)
        enc.setTexture(haloTex1, index: 2)
        enc.setTexture(haloTex2, index: 3)
        enc.setTexture(haloTex3, index: 4)
        enc.setTexture(expOpticsTex, index: 5)
        enc.setTexture(mtfFlareTex, index: 6)
        enc.setTexture(unspreadTex, index: 7)
        enc.setBytes(&combU, length: MemoryLayout<CombineOpticsUniforms>.stride, index: 0)
        dispatch2D(encoder: enc, pso: combineOpticsPSO, width: w, height: h)

        // Pass 3: H&D Sensitometry, Separate Intra-Layer Eberhard CSF + Inter-Layer DIR (2-Step Damped Fixed-Point),
        // and optional Macro Developer Exhaustion (stand-development compensation).
        let dirM = stock.dirCouplers.matrix
        let exhaustionAmt = FilmPipeline.clampFloat(options.developerExhaustion, 0.0, 1.0, fallback: 0.0)
        let useExhaustion = exhaustionAmt > 1e-4

        let separateIntra = stock.dirCouplers.hasSeparateIntraDiffusion
        let interM: [[Float]]
        let intraDiag: SIMD3<Float>
        if options.enableDIR {
            if separateIntra {
                interM = [
                    [0.0, dirM[0][1], dirM[0][2]],
                    [dirM[1][0], 0.0, dirM[1][2]],
                    [dirM[2][0], dirM[2][1], 0.0],
                ]
                intraDiag = SIMD3<Float>(dirM[0][0], dirM[1][1], dirM[2][2])
            } else {
                interM = dirM
                intraDiag = .zero
            }
        } else {
            interM = [[0, 0, 0], [0, 0, 0], [0, 0, 0]]
            intraDiag = .zero
        }

        let hasInter: Bool = options.enableDIR && interM.contains(where: { row in row.contains(where: { abs($0) > 1e-6 }) })
        let hasIntra: Bool = options.enableDIR && (abs(intraDiag.x) > 1e-6 || abs(intraDiag.y) > 1e-6 || abs(intraDiag.z) > 1e-6)
        let runChemicalSolver = hasInter || hasIntra || useExhaustion

        let rec = stock.resolvedReciprocity
        let effectiveShutter = options.shutterSeconds ?? sourceShutterSeconds
        var lowTimeLog: Float = 0.0
        var lowRamp: Float = 0.0
        var hiTimeLog: Float = 0.0
        var hiRamp: Float = 0.0
        if let t = effectiveShutter, t.isFinite, t > 0 {
            if t > rec.onsetSeconds {
                lowTimeLog = log10f(t / rec.onsetSeconds)
                lowRamp = min(1.0, lowTimeLog / 0.30103)
            }
            let hiOnset = rec.highOnsetSeconds ?? 1e-4
            if t < hiOnset {
                hiTimeLog = log10f(hiOnset / t)
                hiRamp = min(1.0, hiTimeLog / 0.30103)
            }
        }
        let hiExp = rec.highIntensityExponents ?? [0.06, 0.06, 0.06]
        let rlfExponents = SIMD4<Float>(
            rec.lowIntensityExponents[0],
            rec.lowIntensityExponents[1],
            rec.lowIntensityExponents[2],
            rec.intensityCoupling ?? 0.35
        )
        let rlfTiming = SIMD4<Float>(lowTimeLog, lowRamp, hiTimeLog, hiRamp)
        let rlfHighExponents = SIMD4<Float>(hiExp[0], hiExp[1], hiExp[2], 0.0)

        let revSpan = SIMD4<Float>(
            max(prepared.rawHD.dMax[0] - prepared.rawHD.dMin[0], 0.1),
            max(prepared.rawHD.dMax[1] - prepared.rawHD.dMin[1], 0.1),
            max(prepared.rawHD.dMax[2] - prepared.rawHD.dMin[2], 0.1),
            (stock.kind == .colorReversal) ? 1.0 : 0.0
        )
        var rawHDU = HDUniforms(
            minLogE: prepared.rawHD.minLogE,
            invLogERange: 1.0 / max(prepared.rawHD.maxLogE - prepared.rawHD.minLogE, 1e-6),
            midGrayLogE: stock.midGrayLogE,
            isBW: isBW,
            dMin: SIMD4<Float>(prepared.rawHD.dMin[0], prepared.rawHD.dMin[1], prepared.rawHD.dMin[2], 1.0),
            dirRow0: SIMD4<Float>(interM[0][0], interM[0][1], interM[0][2], hasInter ? 1.0 : 0.0),
            dirRow1: SIMD4<Float>(interM[1][0], interM[1][1], interM[1][2], hasIntra ? 1.0 : 0.0),
            dirRow2: SIMD4<Float>(interM[2][0], interM[2][1], interM[2][2], 0.0),
            intraDiag: SIMD4<Float>(intraDiag.x, intraDiag.y, intraDiag.z, 0.0),
            exhaustion: SIMD4<Float>(exhaustionAmt, prepared.midGrayNetD.x, prepared.midGrayNetD.y, prepared.midGrayNetD.z),
            invGridSizes: .zero,
            rlfExponents: rlfExponents,
            rlfTiming: rlfTiming,
            rlfHighExponents: rlfHighExponents,
            reversalSpan: revSpan
        )

        var densityTex: MTLTexture = expRawTex
        if runChemicalSolver {
            // First density d0 from the datasheet curve (neutral inhibition included) in scratchTexA.
            enc.setComputePipelineState(hdInitialPSO)
            enc.setTexture(expOpticsTex, index: 0)
            enc.setTexture(scratchTexA, index: 1)
            enc.setBytes(&rawHDU, length: MemoryLayout<HDUniforms>.stride, index: 0)
            enc.setBuffer(prepared.rawHDBuf, offset: 0, index: 1)
            dispatch2D(encoder: enc, pso: hdInitialPSO, width: w, height: h)

            // Optional macro developer exhaustion blur (~1.2 mm wide field average), computed once from d0.
            var dMacroTex: MTLTexture = dummyHaloTex
            var invMacroGrid = SIMD2<Float>(0, 0)
            if useExhaustion {
                let macroSigmaPx = 1.2 * pxPerMm
                let (mTex, mInv) = try encodeScaledBlur(
                    encoder: enc,
                    src: scratchTexA,
                    tmpFull: expRawTex,
                    dstFull: scratchTexB,
                    sigmaPx: macroSigmaPx,
                    width: w,
                    height: h
                )
                dMacroTex = mTex
                invMacroGrid = mInv
            }

            let hdBuf = options.enableDIR ? prepared.precompHDBuf : prepared.rawHDBuf
            let activeHD = options.enableDIR ? prepared.precompHD : prepared.rawHD
            let interSigmaPx = stock.dirCouplers.diffusionSigmaMm * pxPerMm
            let intraSigmaPx = stock.dirCouplers.resolvedIntraDiffusionSigmaMm * pxPerMm
            let iterations = (hasInter || hasIntra) ? 2 : 1

            var dCur: MTLTexture = scratchTexA
            var dOut: MTLTexture = expRawTex

            for iter in 0..<iterations {
                let tmpBlur: MTLTexture = (iter == 0) ? expRawTex : scratchTexA
                var dInterTex: MTLTexture = dummyHaloTex
                if hasInter {
                    dInterTex = encodeSeparableBlur(
                        encoder: enc,
                        src: dCur,
                        tmp: tmpBlur,
                        dst: scratchTexB,
                        sigmaPx: interSigmaPx,
                        width: w,
                        height: h
                    )
                }

                var dIntraTex: MTLTexture = dummyHaloTex
                var invIntraGrid = SIMD2<Float>(0, 0)
                if hasIntra {
                    if intraSigmaPx > 3.5 {
                        let (iTex, iInv) = try encodeScaledBlur(
                            encoder: enc,
                            src: dCur,
                            tmpFull: tmpBlur,
                            dstFull: scratchTexB,
                            sigmaPx: intraSigmaPx,
                            width: w,
                            height: h
                        )
                        dIntraTex = iTex
                        invIntraGrid = iInv
                    } else {
                        let intraDst: MTLTexture
                        if hasInter {
                            if let existing = extraFullTex {
                                intraDst = existing
                            } else {
                                let alloc = try makeTexture(width: w, height: h, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
                                extraFullTex = alloc
                                intraDst = alloc
                            }
                        } else {
                            intraDst = scratchTexB
                        }
                        dIntraTex = encodeSeparableBlur(
                            encoder: enc,
                            src: dCur,
                            tmp: tmpBlur,
                            dst: intraDst,
                            sigmaPx: intraSigmaPx,
                            width: w,
                            height: h
                        )
                        invIntraGrid = SIMD2<Float>(1.0 / Float(w), 1.0 / Float(h))
                    }
                }

                // First iteration replaces d0; second iteration applies damped fixed-point relaxation (omega = 0.75).
                let omega: Float = (iter == 0) ? 1.0 : 0.75
                var stepHDU = rawHDU
                stepHDU.minLogE = activeHD.minLogE
                stepHDU.invLogERange = 1.0 / max(activeHD.maxLogE - activeHD.minLogE, 1e-6)
                stepHDU.dMin = SIMD4<Float>(activeHD.dMin[0], activeHD.dMin[1], activeHD.dMin[2], omega)
                stepHDU.invGridSizes = SIMD4<Float>(invIntraGrid.x, invIntraGrid.y, invMacroGrid.x, invMacroGrid.y)

                enc.setComputePipelineState(hdDIRPSO)
                enc.setTexture(expOpticsTex, index: 0)
                enc.setTexture(dInterTex, index: 1)
                enc.setTexture(dIntraTex, index: 2)
                enc.setTexture(dMacroTex, index: 3)
                enc.setTexture(dCur, index: 4)
                enc.setTexture(dOut, index: 5)
                enc.setBytes(&stepHDU, length: MemoryLayout<HDUniforms>.stride, index: 0)
                enc.setBuffer(hdBuf, offset: 0, index: 1)
                dispatch2D(encoder: enc, pso: hdDIRPSO, width: w, height: h)

                if iter + 1 < iterations {
                    let prevOut = dOut
                    dOut = dCur
                    dCur = prevOut
                } else {
                    densityTex = dOut
                }
            }
        } else {
            enc.setComputePipelineState(hdInitialPSO)
            enc.setTexture(expOpticsTex, index: 0)
            enc.setTexture(densityTex, index: 1)
            enc.setBytes(&rawHDU, length: MemoryLayout<HDUniforms>.stride, index: 0)
            enc.setBuffer(prepared.rawHDBuf, offset: 0, index: 1)
            dispatch2D(encoder: enc, pso: hdInitialPSO, width: w, height: h)
        }

        encoding = false
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        if let err = cmdBuf.error {
            throw FilmPipelineError.commandBufferFailed(err.localizedDescription)
        }
        if let newPSF {
            psfCacheLock.withLock {
                cachedPSFKey = newPSF.key
                cachedPSFBuf = newPSF.buffer
            }
        }
        return (densityTex, max(0.0, (cmdBuf.gpuEndTime - cmdBuf.gpuStartTime) * 1000.0))
    }

    func runSpectralReadoutToTexture(
        densityTex: MTLTexture,
        toneShift: GrainToneShift? = nil,
        prepared: PreparedStock,
        scanContrast: Float,
        enlargerMtfSigmaMm: Float = 0.0,
        enlargerFlare: Float = 0.0,
        pxPerMm: Float = 0.0,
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
        // As in `runMacroDensity`.
        var encoding = true
        defer { if encoding { enc.endEncoding() } }

        var readU = prepared.readoutUniforms
        readU.scanGamma.w = scanContrast
        var shiftInvSpan = toneShift?.invSpan ?? .zero
        enc.setTexture(toneShift?.macroDensityTex ?? densityTex, index: 3)
        enc.setTexture(toneShift?.shiftTex ?? dummyLUT3DTex, index: 4)
        enc.setBytes(&shiftInvSpan, length: MemoryLayout<SIMD4<Float>>.stride, index: 6)
        let mtfMm = FilmPipeline.clampFloat(enlargerMtfSigmaMm, 0.0, 0.05, fallback: 0.0)
        let flareAmt = FilmPipeline.clampFloat(enlargerFlare, 0.0, 0.05, fallback: 0.0)
        let useEnlargerOptics = (readU.mode == 1) && ((mtfMm * pxPerMm > 0.05) || (flareAmt > 1e-5))

        if useEnlargerOptics {
            let irradTex = try makeTexture(width: width, height: height, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
            let tmpTex = try makeTexture(width: width, height: height, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
            let dstTex = try makeTexture(width: width, height: height, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)

            var eu = EnlargerOpticsUniforms(invFlareGrid: SIMD4<Float>(0, 0, flareAmt, prepared.printMidGrayScale))
            enc.setComputePipelineState(enlargerExposePSO)
            enc.setTexture(densityTex, index: 0)
            enc.setTexture(irradTex, index: 1)
            enc.setBytes(&readU, length: MemoryLayout<ReadoutUniforms>.stride, index: 0)
            enc.setBuffer(prepared.negBaseDyeBuf, offset: 0, index: 1)
            enc.setBuffer(prepared.filterBuf, offset: 0, index: 2)
            enc.setBytes(&eu, length: MemoryLayout<EnlargerOpticsUniforms>.stride, index: 3)
            dispatch2D(encoder: enc, pso: enlargerExposePSO, width: width, height: height)

            let mtfSigmaPx = mtfMm * pxPerMm
            let mtfTex = (mtfSigmaPx > 0.05)
                ? encodeSeparableBlur(encoder: enc, src: irradTex, tmp: tmpTex, dst: dstTex, sigmaPx: mtfSigmaPx, width: width, height: height)
                : irradTex

            var flareTex: MTLTexture = dummyHaloTex
            if flareAmt > 1e-5 {
                let flareSigmaPx = max(1.8 * max(pxPerMm, 1.0), 8.0)
                let flareTmp = (mtfTex === dstTex) ? irradTex : dstTex
                let (fTex, fInv) = try encodeScaledBlur(
                    encoder: enc,
                    src: mtfTex,
                    tmpFull: tmpTex,
                    dstFull: flareTmp,
                    sigmaPx: flareSigmaPx,
                    width: width,
                    height: height
                )
                flareTex = fTex
                eu.invFlareGrid.x = fInv.x
                eu.invFlareGrid.y = fInv.y
            }

            enc.setComputePipelineState(readoutPrintIrradPSO)
            enc.setTexture(mtfTex, index: 0)
            enc.setTexture(flareTex, index: 1)
            enc.setTexture(outTex, index: 2)
            enc.setBytes(&readU, length: MemoryLayout<ReadoutUniforms>.stride, index: 0)
            enc.setBuffer(prepared.printBaseDyeBuf, offset: 0, index: 1)
            enc.setBuffer(prepared.viewCMFBuf, offset: 0, index: 2)
            enc.setBuffer(prepared.printHDBuf, offset: 0, index: 3)
            enc.setBytes(&eu, length: MemoryLayout<EnlargerOpticsUniforms>.stride, index: 4)
            dispatch2D(encoder: enc, pso: readoutPrintIrradPSO, width: width, height: height)
        } else {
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
        }

        encoding = false
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        if let err = cmdBuf.error {
            throw FilmPipelineError.commandBufferFailed(err.localizedDescription)
        }
        return (outTex, max(0.0, (cmdBuf.gpuEndTime - cmdBuf.gpuStartTime) * 1000.0))
    }

    /// Builds the 1D radial Fresnel Total-Internal-Reflection + Beer–Lambert + emulsion Mie-scatter PSF LUT
    /// on `[0, maxRadiusPx]` and computes the discrete 2D normalization factor
    /// so `sum_{dx,dy} K(hypot(dx,dy)) * psfNorm == 1.0` identically.
    public static func buildFresnelHalationPSF(
        radiusPx: Float,
        decay: Float,
        maxRadiusPx: Float,
        lutLength: Int = 512
    ) -> (lut: [Float], psfNorm: Float) {
        let rChar = max(Double(radiusPx), 0.25)
        let rMax = max(Double(maxRadiusPx), rChar * 2.0)
        let nBase = 1.49
        // Critical TIR onset radius r_c = 2*d*tan(theta_c) = 0.54 * halationRadiusMm, so that `baseDepth` is the thickness of the
        // film base: 0.125 mm for a radius of 0.42 mm.
        let rCrit = 0.54 * rChar
        let baseDepth = 0.5 * rCrit * sqrt(nBase * nBase - 1.0)
        let muAbs = 0.14 / rChar
        let dec = max(0.0, min(0.95, Double(decay)))

        func fresnelReflectance(sinTheta: Double, cosTheta: Double) -> Double {
            let sinT = nBase * sinTheta
            if sinT >= 1.0 {
                return 1.0 // Total Internal Reflection (TIR)
            }
            let cosT = sqrt(max(0.0, 1.0 - sinT * sinT))
            let rs = (nBase * cosTheta - cosT) / max(nBase * cosTheta + cosT, 1e-12)
            let rp = (cosTheta - nBase * cosT) / max(cosTheta + nBase * cosT, 1e-12)
            return 0.5 * (rs * rs + rp * rp)
        }

        // 1. Evaluate raw radial bounce flux density over k = 1, 2, 3 bounces.
        var raw = [Double](repeating: 0.0, count: lutLength)
        for i in 0..<lutLength {
            let r = rMax * Double(i) / Double(lutLength - 1)
            var sumK = 0.0
            for k in 1...3 {
                let twoKD = 2.0 * Double(k) * baseDepth
                let tanT = r / max(twoKD, 1e-9)
                let cosT = 1.0 / sqrt(1.0 + tanT * tanT)
                let sinT = tanT * cosT
                let rf = fresnelReflectance(sinTheta: sinT, cosTheta: cosT)
                let rfPow = pow(rf, Double(k))
                let wK = pow(dec, Double(k - 1))
                let geom = (cosT * cosT * cosT * cosT) / max(twoKD * twoKD, 1e-9)
                let absTerm = exp(-muAbs * twoKD / max(cosT, 1e-4))
                sumK += wK * rfPow * geom * absTerm
            }
            raw[i] = sumK
        }

        // 2. Smooth radially with emulsion Mie scatter sigma (~0.12 * rChar) so the TIR ring onset is physical.
        let dr = rMax / Double(lutLength - 1)
        let mieSigma = max(0.12 * rChar, dr * 1.1)
        let halfW = min(lutLength - 1, max(1, Int(ceil(3.0 * mieSigma / max(dr, 1e-9)))))
        var smooth = [Double](repeating: 0.0, count: lutLength)
        for i in 0..<lutLength {
            var acc = 0.0
            var wSum = 0.0
            for j in -halfW...halfW {
                let idx = abs(i + j) // even mirror across r = 0
                if idx < lutLength {
                    let dist = Double(j) * dr
                    let w = exp(-0.5 * (dist * dist) / (mieSigma * mieSigma))
                    acc += raw[idx] * w
                    wSum += w
                }
            }
            // Smooth Hann window taper over [0.85*rMax .. rMax] -> strictly 0 at rMax (compact support!).
            let frac = Double(i) / Double(lutLength - 1)
            let win: Double
            if frac >= 1.0 {
                win = 0.0
            } else if frac > 0.85 {
                let u = (frac - 0.85) / 0.15
                win = 0.5 * (1.0 + cos(Double.pi * u))
            } else {
                win = 1.0
            }
            smooth[i] = (wSum > 0 ? acc / wSum : 0.0) * win
        }
        smooth[lutLength - 1] = 0.0

        // 3. Exact discrete 2D sum over [-padR..padR]^2 for machine-precision energy conservation.
        let lutF = smooth.map { Float($0) }
        let rInt = Int(ceil(rMax))
        var sum2D = 0.0
        for dy in -rInt...rInt {
            for dx in -rInt...rInt {
                let r = hypot(Double(dx), Double(dy))
                if r < rMax {
                    let t = (r / rMax) * Double(lutLength - 1)
                    let i0 = min(Int(t), lutLength - 1)
                    let i1 = min(i0 + 1, lutLength - 1)
                    let frac = t - Double(i0)
                    sum2D += Double(lutF[i0]) * (1.0 - frac) + Double(lutF[i1]) * frac
                }
            }
        }
        let psfNorm = sum2D > 1e-12 ? Float(1.0 / sum2D) : 1.0
        return (lutF, psfNorm)
    }

    private static func nextPow2(_ n: Int, minValue: Int = 16) -> Int {
        var v = max(minValue, 1)
        while v < n { v <<= 1 }
        return v
    }

    /// Convolves the per-layer base light (`spectral_expose`) with the 2D Fresnel-TIR halation PSF
    /// at quarter-res (or 8x if needed to stay within 2048-pt threadgroup SRAM) via 3-pass pure Metal FFT.
    /// `unspread` is the base light on the same grid.
    /// A PSF that wasn't cached is returned as `newPSF`: it may only be cached once the GPU has finished it.
    private func encodeFresnelFFTHalation(
        encoder: MTLComputeCommandEncoder,
        baseLightTex: MTLTexture,
        pairs: Int,
        width: Int,
        height: Int,
        radiusMm: Float,
        decay: Float,
        pxPerMm: Float
    ) throws -> (texture: MTLTexture, unspread: MTLTexture, invGridSize: SIMD2<Float>, newPSF: (key: CachedPSFKey, buffer: MTLBuffer)?) {
        // Always start at quarter-res (4x box downsample).
        var curW = max(1, (width + 3) / 4)
        var curH = max(1, (height + 3) / 4)
        var curTex = try makeTexture(width: curW, height: curH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
        encoder.setComputePipelineState(downsample4xPSO)
        encoder.setTexture(baseLightTex, index: 0)
        encoder.setTexture(curTex, index: 1)
        dispatch2D(encoder: encoder, pso: downsample4xPSO, width: curW, height: curH)

        var haloScale: Float = 4.0
        var radiusPx = radiusMm * pxPerMm * 0.25
        var padR = min(max(8, Int(ceilf(4.2 * radiusPx))), 256)

        // Ensure curDim + 2*padR <= 2048 and radiusPx <= 60 (so 4.2*radiusPx fits within padR <= 256 without truncation).
        while (curW + 2 * padR > 2048 || curH + 2 * padR > 2048 || radiusPx > 60.0) && curW > 16 && curH > 16 {
            let nextW = max(1, (curW + 1) / 2)
            let nextH = max(1, (curH + 1) / 2)
            let nextTex = try makeTexture(width: nextW, height: nextH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
            encoder.setComputePipelineState(downsample2xPSO)
            encoder.setTexture(curTex, index: 0)
            encoder.setTexture(nextTex, index: 1)
            dispatch2D(encoder: encoder, pso: downsample2xPSO, width: nextW, height: nextH)
            curTex = nextTex
            curW = nextW
            curH = nextH
            haloScale *= 2.0
            radiusPx *= 0.5
            padR = min(max(8, Int(ceilf(4.2 * radiusPx))), 256)
        }

        let fftW = min(2048, FilmPipeline.nextPow2(curW + 2 * padR, minValue: 32))
        let fftH = min(2048, FilmPipeline.nextPow2(curH + 2 * padR, minValue: 32))
        let effPadR = min(padR, min(max(1, (fftW - curW) / 2), max(1, (fftH - curH) / 2)))
        let log2W = UInt32(fftW.trailingZeroBitCount)
        let log2H = UInt32(fftH.trailingZeroBitCount)

        let psfKey = CachedPSFKey(
            fftW: fftW,
            fftH: fftH,
            padR: effPadR,
            radiusPxQuant: Int((radiusPx * 100.0).rounded()),
            decayQuant: Int((decay * 1000.0).rounded())
        )
        let complexBytes = fftW * fftH * MemoryLayout<SIMD2<Float>>.stride
        var psfBuf: MTLBuffer? = psfCacheLock.withLock {
            cachedPSFKey == psfKey ? cachedPSFBuf : nil
        }
        var newPSF: (key: CachedPSFKey, buffer: MTLBuffer)? = nil

        var fftU = FFTUniforms(
            imgW: UInt32(curW),
            imgH: UInt32(curH),
            fftW: UInt32(fftW),
            fftH: UInt32(fftH),
            log2W: log2W,
            log2H: log2H,
            padR: UInt32(effPadR),
            maxRadiusPx: Float(effPadR),
            psfNorm: 1.0
        )

        if psfBuf == nil {
            let (psfLUT, psfNorm) = FilmPipeline.buildFresnelHalationPSF(
                radiusPx: radiusPx,
                decay: decay,
                maxRadiusPx: Float(effPadR),
                lutLength: 512
            )
            fftU.psfNorm = psfNorm
            guard let buffer = context.device.makeBuffer(length: complexBytes, options: .storageModePrivate) else {
                throw FilmPipelineError.bufferAllocationFailed
            }
            let tgRow = min(256, max(1, fftW / 2))
            let tgCol = min(256, max(1, fftH / 2))
            encoder.setComputePipelineState(fftPSFRowsPSO)
            encoder.setBuffer(buffer, offset: 0, index: 0)
            encoder.setBytes(&fftU, length: MemoryLayout<FFTUniforms>.stride, index: 1)
            psfLUT.withUnsafeBytes { ptr in
                encoder.setBytes(ptr.baseAddress!, length: ptr.count, index: 2)
            }
            encoder.dispatchThreadgroups(MTLSize(width: fftH, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: tgRow, height: 1, depth: 1))

            encoder.setComputePipelineState(fftPSFColsPSO)
            encoder.setBuffer(buffer, offset: 0, index: 0)
            encoder.setBytes(&fftU, length: MemoryLayout<FFTUniforms>.stride, index: 1)
            encoder.dispatchThreadgroups(MTLSize(width: fftW, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: tgCol, height: 1, depth: 1))

            psfBuf = buffer
            newPSF = (psfKey, buffer)
        }

        guard let imgBuf = context.device.makeBuffer(length: complexBytes * pairs, options: .storageModePrivate) else {
            throw FilmPipelineError.bufferAllocationFailed
        }
        let haloOut = try makeTexture(width: curW, height: curH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
        let tgRow = min(256, max(1, fftW / 2))
        let tgCol = min(256, max(1, fftH / 2))

        for pair in 0..<pairs {
            // Pass 1: Image rows forward FFT
            fftU.pair = UInt32(pair)
            encoder.setComputePipelineState(fftImgRowsFwdPSO)
            encoder.setTexture(curTex, index: 0)
            encoder.setBuffer(imgBuf, offset: pair * complexBytes, index: 0)
            encoder.setBytes(&fftU, length: MemoryLayout<FFTUniforms>.stride, index: 1)
            encoder.dispatchThreadgroups(MTLSize(width: fftH, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: tgRow, height: 1, depth: 1))

            // Pass 2: Fused columns forward FFT -> complex multiply by PSF -> columns inverse FFT
            encoder.setComputePipelineState(fftImgColsConvPSO)
            encoder.setBuffer(imgBuf, offset: pair * complexBytes, index: 0)
            encoder.setBuffer(psfBuf!, offset: 0, index: 1)
            encoder.setBytes(&fftU, length: MemoryLayout<FFTUniforms>.stride, index: 2)
            encoder.dispatchThreadgroups(MTLSize(width: fftW, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: tgCol, height: 1, depth: 1))
        }

        // Pass 3: Image rows inverse FFT -> haloOut.rgb
        fftU.pair = UInt32(pairs)
        encoder.setComputePipelineState(fftImgRowsInvPSO)
        encoder.setBuffer(imgBuf, offset: 0, index: 0)
        encoder.setTexture(haloOut, index: 0)
        encoder.setBytes(&fftU, length: MemoryLayout<FFTUniforms>.stride, index: 1)
        encoder.dispatchThreadgroups(MTLSize(width: curH, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: tgRow, height: 1, depth: 1))

        return (
            haloOut,
            curTex,
            SIMD2<Float>(1.0 / (Float(curW) * haloScale), 1.0 / (Float(curH) * haloScale)),
            newPSF
        )
    }

    static let log2Of10 = Float(log2(10.0))

    /// Largest blur radius whose weight table (`radius + 1` floats) still fits the 4 KB `setBytes` limit.
    static let maxBlurRadius = 1023
    /// Largest per-channel blur radius whose `SIMD4<Float>` weight table (`(radius + 1) * 16 B`) fits 4 KB `setBytes`.
    static let maxBlurRadiusRGB = 255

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

    static func gaussianHalfKernelRGB(sigmaPx: SIMD3<Float>) -> [SIMD4<Float>]? {
        let maxS = max(sigmaPx.x, max(sigmaPx.y, sigmaPx.z))
        guard maxS.isFinite, maxS > 1e-4 else { return nil }
        let radius = min(Int(ceilf(3.0 * maxS)), maxBlurRadiusRGB)
        guard radius > 0 else { return nil }

        func channelWeights(_ s: Float) -> [Float] {
            guard s.isFinite, s > 1e-4 else {
                var id = [Float](repeating: 0.0, count: radius + 1)
                id[0] = 1.0
                return id
            }
            let invTwoSigma2 = -0.5 / (Double(s) * Double(s))
            var w = (0...radius).map { k in exp(Double(k * k) * invTwoSigma2) }
            let norm = 1.0 / (w[0] + 2.0 * w[1...].reduce(0, +))
            for k in w.indices { w[k] *= norm }
            return w.map { Float($0) }
        }
        let wR = channelWeights(sigmaPx.x)
        let wG = channelWeights(sigmaPx.y)
        let wB = channelWeights(sigmaPx.z)
        return (0...radius).map { k in SIMD4<Float>(wR[k], wG[k], wB[k], wG[k]) }
    }

    /// Per-channel [R, G, B] separable Gaussian blur for emulsion turbidity MTF.
    /// Delegates to scalar blur whenever all 3 channel sigmas match.
    private func encodeSeparableBlurRGB(
        encoder: MTLComputeCommandEncoder,
        src: MTLTexture,
        tmp: MTLTexture,
        dst: MTLTexture,
        sigmaPx: SIMD3<Float>,
        width: Int,
        height: Int
    ) -> MTLTexture {
        let maxS = max(sigmaPx.x, max(sigmaPx.y, sigmaPx.z))
        guard maxS.isFinite, maxS > 1e-4 else { return src }
        let minS = min(sigmaPx.x, min(sigmaPx.y, sigmaPx.z))
        if (maxS - minS) <= 1e-4 {
            return encodeSeparableBlur(encoder: encoder, src: src, tmp: tmp, dst: dst, sigmaPx: sigmaPx.y, width: width, height: height)
        }
        let maxSingleSigma = Float(FilmPipeline.maxBlurRadiusRGB) / 3.0
        let passCount = max(1, Int(ceilf((maxS / maxSingleSigma) * (maxS / maxSingleSigma))))
        let invSqrt = 1.0 / sqrtf(Float(passCount))
        let subSigma = sigmaPx * invSqrt
        guard let weights = FilmPipeline.gaussianHalfKernelRGB(sigmaPx: subSigma) else { return src }
        var u = BlurUniforms(invDim: 0.0, tapCount: Int32(weights.count - 1))
        let weightBytes = weights.count * MemoryLayout<SIMD4<Float>>.stride

        weights.withUnsafeBytes { wPtr in
            for passIdx in 0..<passCount {
                let passSrc = (passIdx == 0) ? src : dst
                encoder.setComputePipelineState(blurHRGBPSO)
                encoder.setTexture(passSrc, index: 0)
                encoder.setTexture(tmp, index: 1)
                encoder.setBytes(&u, length: MemoryLayout<BlurUniforms>.stride, index: 0)
                encoder.setBytes(wPtr.baseAddress!, length: weightBytes, index: 1)
                dispatch2D(encoder: encoder, pso: blurHRGBPSO, width: width, height: height)

                encoder.setComputePipelineState(blurVRGBPSO)
                encoder.setTexture(tmp, index: 0)
                encoder.setTexture(dst, index: 1)
                encoder.setBytes(&u, length: MemoryLayout<BlurUniforms>.stride, index: 0)
                encoder.setBytes(wPtr.baseAddress!, length: weightBytes, index: 1)
                dispatch2D(encoder: encoder, pso: blurVRGBPSO, width: width, height: height)
            }
        }
        return dst
    }

    /// Blurs `src` at `sigmaPx`, automatically downsampling 2x / 4x when `sigmaPx > 3.5` px
    /// (where aliasing energy past downsampled Nyquist is `< 3e-7`) for fast Eberhard / macro-exhaustion fields.
    private func encodeScaledBlur(
        encoder: MTLComputeCommandEncoder,
        src: MTLTexture,
        tmpFull: MTLTexture,
        dstFull: MTLTexture,
        sigmaPx: Float,
        width: Int,
        height: Int
    ) throws -> (texture: MTLTexture, invGridSize: SIMD2<Float>) {
        guard sigmaPx.isFinite, sigmaPx > 1e-4 else {
            return (src, SIMD2<Float>(1.0 / Float(width), 1.0 / Float(height)))
        }
        if sigmaPx <= 3.5 || min(width, height) <= 8 {
            let out = encodeSeparableBlur(encoder: encoder, src: src, tmp: tmpFull, dst: dstFull, sigmaPx: sigmaPx, width: width, height: height)
            return (out, SIMD2<Float>(1.0 / Float(width), 1.0 / Float(height)))
        }

        var curTex = src
        var curW = width
        var curH = height
        var scale: Float = 1.0
        var curSigma = sigmaPx

        while curSigma > 7.5 && curW > 8 && curH > 8 {
            let nextW = max(1, (curW + 3) / 4)
            let nextH = max(1, (curH + 3) / 4)
            let nextTex = try makeTexture(width: nextW, height: nextH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
            encoder.setComputePipelineState(downsample4xPSO)
            encoder.setTexture(curTex, index: 0)
            encoder.setTexture(nextTex, index: 1)
            dispatch2D(encoder: encoder, pso: downsample4xPSO, width: nextW, height: nextH)
            curTex = nextTex
            curW = nextW
            curH = nextH
            scale *= 4.0
            curSigma *= 0.25
        }
        if curSigma > 3.5 && curW > 4 && curH > 4 {
            let nextW = max(1, (curW + 1) / 2)
            let nextH = max(1, (curH + 1) / 2)
            let nextTex = try makeTexture(width: nextW, height: nextH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
            encoder.setComputePipelineState(downsample2xPSO)
            encoder.setTexture(curTex, index: 0)
            encoder.setTexture(nextTex, index: 1)
            dispatch2D(encoder: encoder, pso: downsample2xPSO, width: nextW, height: nextH)
            curTex = nextTex
            curW = nextW
            curH = nextH
            scale *= 2.0
            curSigma *= 0.5
        }

        let tmp = try makeTexture(width: curW, height: curH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
        let dst = try makeTexture(width: curW, height: curH, format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
        let out = encodeSeparableBlur(encoder: encoder, src: curTex, tmp: tmp, dst: dst, sigmaPx: curSigma, width: curW, height: curH)
        return (out, SIMD2<Float>(1.0 / (Float(curW) * scale), 1.0 / (Float(curH) * scale)))
    }

    /// Packs a normalized Gaussian half-kernel `w[0...radius]` into bilinear-folded `(weight, offset)` tap pairs
    /// (`taps[0] = (w[0], 0)`, `taps[1...]` pairing adjacent offsets `(k, k+1)`).
    static func gaussianBilinearTaps(sigmaPx: Float) -> [SIMD2<Float>]? {
        guard let w = gaussianHalfKernel(sigmaPx: sigmaPx) else { return nil }
        var taps: [SIMD2<Float>] = [SIMD2<Float>(w[0], 0.0)]
        taps.reserveCapacity((w.count / 2) + 2)
        var k = 1
        while k < w.count {
            if k + 1 < w.count {
                let wSum = w[k] + w[k + 1]
                if wSum > 1e-12 {
                    let offset = Float(k) + w[k + 1] / wSum
                    taps.append(SIMD2<Float>(wSum, offset))
                }
            } else {
                taps.append(SIMD2<Float>(w[k], Float(k)))
            }
            k += 2
        }
        return taps
    }

    /// Encodes a hardware bilinear tap-folded separable Gaussian blur of `src` into `dst` (via `tmp`)
    /// and returns `dst` (or `src` when no-op). Automatically cascades semigroup passes when `ceil(3*sigma) > 1023`.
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
        guard let taps = FilmPipeline.gaussianBilinearTaps(sigmaPx: subSigma) else { return src }
        let tapCount = Int32(taps.count - 1)
        var uH = BlurUniforms(invDim: 1.0 / Float(width), tapCount: tapCount)
        var uV = BlurUniforms(invDim: 1.0 / Float(height), tapCount: tapCount)
        let tapBytes = taps.count * MemoryLayout<SIMD2<Float>>.stride

        taps.withUnsafeBytes { tPtr in
            for passIdx in 0..<passCount {
                let passSrc = (passIdx == 0) ? src : dst
                encoder.setComputePipelineState(blurHPSO)
                encoder.setTexture(passSrc, index: 0)
                encoder.setTexture(tmp, index: 1)
                encoder.setBytes(&uH, length: MemoryLayout<BlurUniforms>.stride, index: 0)
                encoder.setBytes(tPtr.baseAddress!, length: tapBytes, index: 1)
                dispatch2D(encoder: encoder, pso: blurHPSO, width: width, height: height)

                encoder.setComputePipelineState(blurVPSO)
                encoder.setTexture(tmp, index: 0)
                encoder.setTexture(dst, index: 1)
                encoder.setBytes(&uV, length: MemoryLayout<BlurUniforms>.stride, index: 0)
                encoder.setBytes(tPtr.baseAddress!, length: tapBytes, index: 1)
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
        return try context.makeTexture2D(desc)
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

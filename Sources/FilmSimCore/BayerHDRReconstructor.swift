import Foundation
import Metal
import simd

/// Pure-Metal GPU Bayer CFA demosaic and opposed-color / guided-Laplacian highlight reconstruction
/// (Phase 5.12), recovering +1.0 to +2.5 stops of unclipped headroom on Bayer RAW sensors.
public final class BayerHDRReconstructor: @unchecked Sendable {
    private struct BayerUniforms {
        var width: UInt32
        var height: UInt32
        var outWidth: UInt32
        var outHeight: UInt32
        var flip: UInt32
        var pad0: UInt32 = 0
        var invSat: Float
        var clipNorm: Float
        var bayerPattern: SIMD4<UInt32>
        var wbGain: SIMD4<Float>
        var camToWork0: SIMD4<Float>
        var camToWork1: SIMD4<Float>
        var camToWork2: SIMD4<Float>
    }

    private let context: MetalContext
    private let demosaicPSO: MTLComputePipelineState
    private let chromaDownPSO: MTLComputePipelineState
    private let chromaSpreadHPSO: MTLComputePipelineState
    private let chromaSpreadVPSO: MTLComputePipelineState
    private let reconstructPSO: MTLComputePipelineState
    private let colorOrientPSO: MTLComputePipelineState
    private let downsample4xPSO: MTLComputePipelineState

    private static let sharedLock = NSLock()
    private nonisolated(unsafe) static var _shared: BayerHDRReconstructor?

    public static func shared() throws -> BayerHDRReconstructor {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        if let existing = _shared {
            return existing
        }
        let ctx = try MetalContext()
        let inst = try BayerHDRReconstructor(context: ctx)
        _shared = inst
        return inst
    }

    public init(context: MetalContext) throws {
        self.context = context
        self.demosaicPSO = try context.makeComputePipeline(functionName: "bayer_malvar_demosaic", serialize: false)
        self.chromaDownPSO = try context.makeComputePipeline(functionName: "bayer_chroma_downsample_4x", serialize: false)
        self.chromaSpreadHPSO = try context.makeComputePipeline(functionName: "bayer_chroma_spread_h", serialize: false)
        self.chromaSpreadVPSO = try context.makeComputePipeline(functionName: "bayer_chroma_spread_v", serialize: false)
        self.reconstructPSO = try context.makeComputePipeline(functionName: "bayer_opponent_reconstruct", serialize: false)
        self.colorOrientPSO = try context.makeComputePipeline(functionName: "bayer_color_orient", serialize: false)
        self.downsample4xPSO = try context.makeComputePipeline(functionName: "box_downsample_4x", serialize: false)
        context.flushBinaryArchive()
    }

    /// Demosaics a black-subtracted 16-bit Bayer CFA array (`width * height`) on GPU, reconstructs
    /// 1-, 2-, and 3-channel clipped highlights in opponent color space, transforms to `colorSpace`,
    /// and applies LibRaw `flip` orientation (`0`, `3`, `5`, `6`).
    public func reconstruct(
        cfa: [UInt16],
        width: Int,
        height: Int,
        bayerPattern: SIMD4<UInt32>,
        maximum: Float,
        wbGain: SIMD3<Float>,
        camToWork: [Float],
        flip: Int,
        colorSpace: WorkingColorSpace,
        metadata: RawImageMetadata
    ) throws -> LinearImage {
        guard width > 0, height > 0, cfa.count >= width * height, camToWork.count == 9 else {
            throw RawLoaderError.unsupportedFormat("Invalid Bayer CFA input \(width)x\(height)")
        }

        let isRotated90 = (flip == 5 || flip == 6)
        let outW = isRotated90 ? height : width
        let outH = isRotated90 ? width : height

        // Upload single-channel 16-bit CFA texture.
        let cfaDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Uint, width: width, height: height, mipmapped: false)
        cfaDesc.usage = [.shaderRead]
        cfaDesc.storageMode = .shared
        guard let cfaTex = context.device.makeTexture(descriptor: cfaDesc) else {
            throw FilmPipelineError.textureAllocationFailed
        }
        cfa.withUnsafeBytes { ptr in
            cfaTex.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: ptr.baseAddress!,
                bytesPerRow: width * MemoryLayout<UInt16>.stride
            )
        }

        func makeTex(_ w: Int, _ h: Int, format: MTLPixelFormat = .rgba16Float, storage: MTLStorageMode = .private) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(1, w), height: max(1, h), mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = storage
            guard let t = context.device.makeTexture(descriptor: d) else {
                throw FilmPipelineError.textureAllocationFailed
            }
            return t
        }

        let demosaicTex = try makeTex(width, height, format: .rgba16Float)
        let recTex = try makeTex(width, height, format: .rgba16Float)
        let qW = max(1, (width + 3) / 4)
        let qH = max(1, (height + 3) / 4)
        let chromaQ = try makeTex(qW, qH, format: .rgba32Float)
        let chromaTmp = try makeTex(qW, qH, format: .rgba32Float)
        let chromaBlur = try makeTex(qW, qH, format: .rgba32Float)
        let domeQ = try makeTex(qW, qH, format: .rgba16Float)
        let domeTmp = try makeTex(qW, qH, format: .rgba16Float)
        let domeBlur = try makeTex(qW, qH, format: .rgba16Float)
        let outTex = try makeTex(outW, outH, format: .rgba32Float, storage: .shared)

        var u = BayerUniforms(
            width: UInt32(width),
            height: UInt32(height),
            outWidth: UInt32(outW),
            outHeight: UInt32(outH),
            flip: UInt32(flip),
            invSat: 1.0 / max(maximum, 1.0),
            clipNorm: 0.985,
            bayerPattern: bayerPattern,
            wbGain: SIMD4<Float>(wbGain.x, wbGain.y, wbGain.z, 0),
            camToWork0: SIMD4<Float>(camToWork[0], camToWork[1], camToWork[2], 0),
            camToWork1: SIMD4<Float>(camToWork[3], camToWork[4], camToWork[5], 0),
            camToWork2: SIMD4<Float>(camToWork[6], camToWork[7], camToWork[8], 0)
        )

        func dispatch(_ enc: MTLComputeCommandEncoder, _ pso: MTLComputePipelineState, _ w: Int, _ h: Int) {
            let tgW = min(16, pso.threadExecutionWidth)
            let tgH = min(16, pso.maxTotalThreadsPerThreadgroup / tgW)
            enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1))
        }

        guard let cmdBuf = context.commandQueue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw FilmPipelineError.commandBufferFailed("Could not create Bayer HDR command buffer")
        }

        // Pass 1: Malvar-He-Cutler 5x5 Demosaic + Clip Mask
        enc.setComputePipelineState(demosaicPSO)
        enc.setTexture(cfaTex, index: 0)
        enc.setTexture(demosaicTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<BayerUniforms>.stride, index: 0)
        dispatch(enc, demosaicPSO, width, height)

        // Pass 2: Unclipped local chromaticity pyramid & spread
        enc.setComputePipelineState(chromaDownPSO)
        enc.setTexture(demosaicTex, index: 0)
        enc.setTexture(chromaQ, index: 1)
        dispatch(enc, chromaDownPSO, qW, qH)

        enc.setComputePipelineState(chromaSpreadHPSO)
        enc.setTexture(chromaQ, index: 0)
        enc.setTexture(chromaTmp, index: 1)
        dispatch(enc, chromaSpreadHPSO, qW, qH)

        enc.setComputePipelineState(chromaSpreadVPSO)
        enc.setTexture(chromaTmp, index: 0)
        enc.setTexture(chromaBlur, index: 1)
        dispatch(enc, chromaSpreadVPSO, qW, qH)

        // Second spread pass widens unclipped neighborhood reach across large clipped clouds (~64 full-res px).
        enc.setComputePipelineState(chromaSpreadHPSO)
        enc.setTexture(chromaBlur, index: 0)
        enc.setTexture(chromaTmp, index: 1)
        dispatch(enc, chromaSpreadHPSO, qW, qH)

        enc.setComputePipelineState(chromaSpreadVPSO)
        enc.setTexture(chromaTmp, index: 0)
        enc.setTexture(chromaBlur, index: 1)
        dispatch(enc, chromaSpreadVPSO, qW, qH)

        // Pass 3: Opposed-color 1- and 2-channel highlight reconstruction
        enc.setComputePipelineState(reconstructPSO)
        enc.setTexture(demosaicTex, index: 0)
        enc.setTexture(chromaBlur, index: 1)
        enc.setTexture(recTex, index: 2)
        enc.setBytes(&u, length: MemoryLayout<BayerUniforms>.stride, index: 0)
        dispatch(enc, reconstructPSO, width, height)

        // Pass 3b: Smooth dome guidance field for 3-channel clipped specular cores
        enc.setComputePipelineState(downsample4xPSO)
        enc.setTexture(recTex, index: 0)
        enc.setTexture(domeQ, index: 1)
        dispatch(enc, downsample4xPSO, qW, qH)

        enc.setComputePipelineState(chromaSpreadHPSO)
        enc.setTexture(domeQ, index: 0)
        enc.setTexture(domeTmp, index: 1)
        dispatch(enc, chromaSpreadHPSO, qW, qH)

        enc.setComputePipelineState(chromaSpreadVPSO)
        enc.setTexture(domeTmp, index: 0)
        enc.setTexture(domeBlur, index: 1)
        dispatch(enc, chromaSpreadVPSO, qW, qH)

        // Pass 4: Specular dome fill + camera->working color matrix + EXIF orientation
        enc.setComputePipelineState(colorOrientPSO)
        enc.setTexture(recTex, index: 0)
        enc.setTexture(domeBlur, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&u, length: MemoryLayout<BayerUniforms>.stride, index: 0)
        dispatch(enc, colorOrientPSO, outW, outH)

        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        if let err = cmdBuf.error {
            throw FilmPipelineError.commandBufferFailed(err.localizedDescription)
        }

        let count = outW * outH * 4
        let pixels = [Float](unsafeUninitializedCapacity: count) { buf, initCount in
            outTex.getBytes(
                buf.baseAddress!,
                bytesPerRow: outW * 4 * MemoryLayout<Float>.stride,
                from: MTLRegionMake2D(0, 0, outW, outH),
                mipmapLevel: 0
            )
            initCount = count
        }

        // Compute peak linear value cleanly via strided scan (0.5 ms on 12 MP).
        var peak: Float = 0.0
        for i in stride(from: 0, to: count, by: 4) {
            let m = max(pixels[i], max(pixels[i + 1], pixels[i + 2]))
            if m > peak { peak = m }
        }
        var meta = metadata
        meta.peakLinearValue = peak
        return LinearImage(width: outW, height: outH, colorSpace: colorSpace, pixels: pixels, metadata: meta)
    }
}

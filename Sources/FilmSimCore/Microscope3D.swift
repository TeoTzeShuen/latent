import Foundation
import Metal
import simd

/// GPU-side 3D crystal instance matching `Crystal3DInstance` in `Microscope3D.metal` (48 bytes).
public struct Crystal3DInstance: Sendable {
    public var posAndRadius: SIMD4<Float>
    public var rotQuat: SIMD4<Float>
    public var channel: UInt32
    public var sublayer: UInt32
    public var developed: UInt32
    public var mass: Float
}

/// Extracted 3D cutaway crystal field + local exposure grid for a microscopic film patch.
public final class Microscope3DData: @unchecked Sendable {
    public let instanceBuffer: MTLBuffer
    /// Total instances written (developed + undeveloped).
    public let instanceCount: Int
    /// Developed instances occupy `instanceBuffer[0 ..< developedInstanceCount]`.
    public let developedInstanceCount: Int
    /// Undeveloped instances occupy `instanceBuffer[undevelopedInstanceStart ..< undevelopedInstanceStart + undevelopedInstanceCount]`.
    public let undevelopedInstanceStart: Int
    public var undevelopedInstanceCount: Int { instanceCount - developedInstanceCount }
    public let totalCrystalsInPatch: UInt64
    public let developedCrystalsInPatch: UInt64
    public let wasCapped: Bool
    public let maxInstances: Int
    public let fovUm: Float
    public let isBW: Bool
    public let stockID: String
    public let stockName: String
    /// Effective halation strength per [R, G, B] layer (`stock.optics.halationStrength * options.halationScale`).
    public let halationStrength: SIMD3<Float>
    public let halationBounceDecay: Float
    /// True for remjet-backed stocks (e.g. Vision3 500T), false for remjet-stripped stocks (e.g. Liminal 640T).
    public let hasRemjet: Bool
    /// `rayGridRes x rayGridRes` normalized [R, G, B, lum] exposure/density samples across the patch.
    public let rayGridRes: Int
    public let rayGridSamples: [SIMD4<Float>]
    public let gpuMilliseconds: Double

    public init(
        instanceBuffer: MTLBuffer,
        instanceCount: Int,
        developedInstanceCount: Int,
        undevelopedInstanceStart: Int,
        totalCrystalsInPatch: UInt64,
        developedCrystalsInPatch: UInt64,
        wasCapped: Bool,
        maxInstances: Int,
        fovUm: Float,
        isBW: Bool,
        stockID: String,
        stockName: String,
        halationStrength: SIMD3<Float>,
        halationBounceDecay: Float,
        hasRemjet: Bool,
        rayGridRes: Int,
        rayGridSamples: [SIMD4<Float>],
        gpuMilliseconds: Double
    ) {
        self.instanceBuffer = instanceBuffer
        self.instanceCount = instanceCount
        self.developedInstanceCount = developedInstanceCount
        self.undevelopedInstanceStart = undevelopedInstanceStart
        self.totalCrystalsInPatch = totalCrystalsInPatch
        self.developedCrystalsInPatch = developedCrystalsInPatch
        self.wasCapped = wasCapped
        self.maxInstances = maxInstances
        self.fovUm = fovUm
        self.isBW = isBW
        self.stockID = stockID
        self.stockName = stockName
        self.halationStrength = halationStrength
        self.halationBounceDecay = halationBounceDecay
        self.hasRemjet = hasRemjet
        self.rayGridRes = rayGridRes
        self.rayGridSamples = rayGridSamples
        self.gpuMilliseconds = gpuMilliseconds
    }
}

private struct Microscope3DExtractUniforms {
    var isBW: UInt32
    var seed: UInt32
    var maxInstances: UInt32
    var cellsX: UInt32
    var cellsY: UInt32
    var cx0: Int32
    var cy0: Int32
    var sublayer: UInt32
    var channel: UInt32
    var originXUm: Float
    var originYUm: Float
    var fovUm: Float
    var filmWidthUm: Float
    var filmHeightUm: Float
    var cellUm: Float
    var crystalsPerSqUm: Float
    var cloudRadiusUm: Float
    var sizeSpread: Float
    var dSpanCh: Float
    var pad0: Float = 0.0
}

private struct Microscope3DRayGridUniforms {
    var gridRes: UInt32
    var isBW: UInt32
    var originXUm: Float
    var originYUm: Float
    var fovUm: Float
    var filmWidthUm: Float
    var filmHeightUm: Float
    var pad0: Float = 0.0
    var dSpan: SIMD4<Float>
}

extension FilmPipeline {
    /// Extracts individual 3D silver-halide crystals & local exposure grid inside a microscopic film patch
    /// using the exact same `PCG32` spatial crystal hash as `SilverHalide.metal`.
    func runMicroscope3DExtractPass(
        macroDensityTex: MTLTexture,
        filmWidth: Int,
        filmHeight: Int,
        prepared: PreparedStock,
        options: RenderOptions,
        centerNormX: Float,
        centerNormY: Float,
        fovUm: Float,
        maxInstances: Int = 220_000,
        rayGridRes: Int = 5
    ) throws -> Microscope3DData {
        @inline(__always)
        func safeClamp(_ v: Float, _ lo: Float, _ hi: Float, fallback: Float) -> Float {
            guard v.isFinite else { return fallback }
            return min(max(v, lo), hi)
        }
        let clampedFovUm = safeClamp(fovUm, 12.0, 120.0, fallback: 35.0)
        let clampedMax = max(1024, maxInstances)

        let longPx = Float(max(filmWidth, filmHeight))
        let filmWidthUm = (Float(filmWidth) / longPx) * options.gauge.longEdgeMm * 1000.0
        let filmHeightUm = (Float(filmHeight) / longPx) * options.gauge.longEdgeMm * 1000.0

        let cxUm = safeClamp(centerNormX, 0.0, 1.0, fallback: 0.5) * filmWidthUm
        let cyUm = safeClamp(centerNormY, 0.0, 1.0, fallback: 0.5) * filmHeightUm
        let originXUm = safeClamp(cxUm - 0.5 * clampedFovUm, 0.0, max(0.0, filmWidthUm - clampedFovUm), fallback: 0.0)
        let originYUm = safeClamp(cyUm - 0.5 * clampedFovUm, 0.0, max(0.0, filmHeightUm - clampedFovUm), fallback: 0.0)

        let stock = prepared.stock
        let grain = stock.grain
        let gp = FilmPipeline.resolveGrainParams(prepared: prepared, options: options, isFast: false)
        let isBW = gp.isBW
        let isBWFlag = gp.isBWFlag
        let effN: [Float] = [gp.effN.x, gp.effN.y, gp.effN.z]
        let cellSize: [Float] = [gp.cellSize.x, gp.cellSize.y, gp.cellSize.z]
        let dSpan = gp.dSpan

        // Estimate instance capacity tightly while respecting the safety cap.
        let chCount = isBW ? 1 : 3
        let expectedTotal = gp.totalNPerSqUm * Double(clampedFovUm * clampedFovUm)
        let cappedEstimate = expectedTotal.isFinite ? min(expectedTotal * 1.35 + 512.0, Double(clampedMax)) : Double(clampedMax)
        let allocCapacity = min(clampedMax, max(2048, Int(cappedEstimate)))

        guard let instBuf = context.device.makeBuffer(
            length: allocCapacity * MemoryLayout<Crystal3DInstance>.stride,
            options: .storageModeShared
        ) else {
            throw FilmPipelineError.bufferAllocationFailed
        }

        var zeroStats: [UInt32] = [0, 0, 0, 0, 0, 0]
        guard let statsBuf = context.device.makeBuffer(
            bytes: &zeroStats,
            length: zeroStats.count * MemoryLayout<UInt32>.stride,
            options: .storageModeShared
        ) else {
            throw FilmPipelineError.bufferAllocationFailed
        }

        guard let rayBuf = context.device.makeBuffer(
            length: rayGridRes * rayGridRes * MemoryLayout<SIMD4<Float>>.stride,
            options: .storageModeShared
        ) else {
            throw FilmPipelineError.bufferAllocationFailed
        }

        guard let cmdBuf = context.commandQueue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw FilmPipelineError.commandBufferFailed("Could not create 3D microscope command buffer")
        }

        // 1. Extract all crystals across channels & Fast/Mid/Slow sublayers
        enc.setComputePipelineState(microscope3DExtractPSO)
        enc.setTexture(macroDensityTex, index: 0)
        enc.setBuffer(prepared.probLUTBuf, offset: 0, index: 1)
        enc.setBuffer(instBuf, offset: 0, index: 2)
        enc.setBuffer(statsBuf, offset: 0, index: 3)

        for ch in 0..<chCount {
            let dSpanCh = (ch == 0) ? dSpan.x : ((ch == 1) ? dSpan.y : dSpan.z)
            for s in 0..<3 {
                let cellUm = cellSize[s]
                let cx0 = Int32(floor(originXUm / cellUm))
                let cx1 = Int32(floor((originXUm + clampedFovUm) / cellUm))
                let cy0 = Int32(floor(originYUm / cellUm))
                let cy1 = Int32(floor((originYUm + clampedFovUm) / cellUm))
                let cellsX = max(1, Int(cx1 - cx0 + 1))
                let cellsY = max(1, Int(cy1 - cy0 + 1))

                var u = Microscope3DExtractUniforms(
                    isBW: isBWFlag,
                    seed: options.seed,
                    maxInstances: UInt32(allocCapacity),
                    cellsX: UInt32(cellsX),
                    cellsY: UInt32(cellsY),
                    cx0: cx0,
                    cy0: cy0,
                    sublayer: UInt32(s),
                    channel: UInt32(ch),
                    originXUm: originXUm,
                    originYUm: originYUm,
                    fovUm: clampedFovUm,
                    filmWidthUm: filmWidthUm,
                    filmHeightUm: filmHeightUm,
                    cellUm: cellUm,
                    crystalsPerSqUm: effN[s],
                    cloudRadiusUm: grain.cloudRadiusUm[s],
                    sizeSpread: grain.sizeSpread,
                    dSpanCh: dSpanCh
                )
                enc.setBytes(&u, length: MemoryLayout<Microscope3DExtractUniforms>.stride, index: 0)

                let tgW = min(16, microscope3DExtractPSO.threadExecutionWidth)
                let tgH = min(16, microscope3DExtractPSO.maxTotalThreadsPerThreadgroup / tgW)
                enc.dispatchThreads(
                    MTLSize(width: cellsX, height: cellsY, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1)
                )
            }
        }

        // 2. Sample local exposure grid for halation optical rays
        var rayU = Microscope3DRayGridUniforms(
            gridRes: UInt32(rayGridRes),
            isBW: isBWFlag,
            originXUm: originXUm,
            originYUm: originYUm,
            fovUm: clampedFovUm,
            filmWidthUm: filmWidthUm,
            filmHeightUm: filmHeightUm,
            dSpan: dSpan
        )
        enc.setComputePipelineState(microscope3DRayGridPSO)
        enc.setTexture(macroDensityTex, index: 0)
        enc.setBytes(&rayU, length: MemoryLayout<Microscope3DRayGridUniforms>.stride, index: 0)
        enc.setBuffer(rayBuf, offset: 0, index: 1)
        enc.dispatchThreads(
            MTLSize(width: rayGridRes, height: rayGridRes, depth: 1),
            threadsPerThreadgroup: MTLSize(width: min(8, rayGridRes), height: min(8, rayGridRes), depth: 1)
        )

        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        if let err = cmdBuf.error {
            throw FilmPipelineError.commandBufferFailed(err.localizedDescription)
        }

        let statsPtr = statsBuf.contents().bindMemory(to: UInt32.self, capacity: 6)
        let written = min(Int(statsPtr[0]), allocCapacity)
        let developedWritten = min(Int(statsPtr[4]), written)
        let totalInPatch = UInt64(statsPtr[1])
        let developedInPatch = UInt64(statsPtr[2])
        let wasCapped = (statsPtr[3] != 0) || (totalInPatch > UInt64(allocCapacity))

        let rayPtr = rayBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: rayGridRes * rayGridRes)
        let raySamples = Array(UnsafeBufferPointer(start: rayPtr, count: rayGridRes * rayGridRes))

        let halo = SIMD3<Float>(
            stock.optics.halationStrength[0] * options.halationScale,
            stock.optics.halationStrength[1] * options.halationScale,
            stock.optics.halationStrength[2] * options.halationScale
        )
        // Stocks with very low base halation (like Vision3 500T) have a carbon remjet coat;
        // remjet-stripped stocks (like Liminal 640T) have high red halation (> 0.15).
        let hasRemjet = stock.hasRemjet ?? ((!isBW) && (stock.optics.halationStrength[0] <= 0.03))
        let gpuMs = max(0.0, (cmdBuf.gpuEndTime - cmdBuf.gpuStartTime) * 1000.0)

        return Microscope3DData(
            instanceBuffer: instBuf,
            instanceCount: written,
            developedInstanceCount: developedWritten,
            undevelopedInstanceStart: allocCapacity - (written - developedWritten),
            totalCrystalsInPatch: totalInPatch,
            developedCrystalsInPatch: developedInPatch,
            wasCapped: wasCapped,
            // When capped, the limit actually hit is the allocated buffer capacity, not the requested maximum.
            maxInstances: wasCapped ? allocCapacity : clampedMax,
            fovUm: clampedFovUm,
            isBW: isBW,
            stockID: stock.id,
            stockName: stock.name,
            halationStrength: halo,
            halationBounceDecay: stock.optics.halationBounceDecay,
            hasRemjet: hasRemjet,
            rayGridRes: rayGridRes,
            rayGridSamples: raySamples,
            gpuMilliseconds: gpuMs
        )
    }
}

extension FilmRenderSession {
    /// Extracts a live 3D crystal cutaway patch at `(centerNormX, centerNormY)`, reusing the cached
    /// `PreparedStock` and `macroDensityTex` whenever macro parameters haven't changed.
    public func extractMicroscope3D(
        options: RenderOptions,
        centerNormX: Float = 0.5,
        centerNormY: Float = 0.5,
        fovUm: Float = 35.0,
        maxInstances: Int = 220_000
    ) throws -> Microscope3DData {
        let prepared = try getOrPrepareStock(options: options)
        let (macroTex, _, _) = try getOrRunMacroDensity(prepared: prepared, options: options)
        return try pipeline.runMicroscope3DExtractPass(
            macroDensityTex: macroTex,
            filmWidth: width,
            filmHeight: height,
            prepared: prepared,
            options: options,
            centerNormX: centerNormX,
            centerNormY: centerNormY,
            fovUm: fovUm,
            maxInstances: maxInstances
        )
    }
}

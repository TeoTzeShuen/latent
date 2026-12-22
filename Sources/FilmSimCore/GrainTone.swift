import Accelerate
import Foundation
import Metal
import simd

/// Keeps grain from changing the brightness and colour of the picture.
///
/// Scanners, prints and slides turn density into light along a curve, so the mean of a noisy area is not the light of its mean
/// density: a scan of coarse grain comes out too bright. The noise is known beforehand, so the readout shifts every layer's
/// density by the small amount at which the area average is that of the same film without grain. The shift depends only on
/// the macro density, the film and the readout, never on the rendered picture, and leaves the grain itself as it is.
struct GrainToneShift {
    let macroDensityTex: MTLTexture
    /// Density shift per layer, over the macro densities of the layers.
    let shiftTex: MTLTexture
    /// xyz = 1 / density range of the table per layer, w = 1.
    let invSpan: SIMD4<Float>
}

/// What the shift table depends on: not on the photo, nor on anything that only changes its macro density.
struct GrainToneKey: Equatable {
    var options: RenderOptions
    let readout: ReadoutUniforms
    let umPerPx: Float
    let addonsRevision: UInt64

    init(options: RenderOptions, readout: ReadoutUniforms, umPerPx: Float, addonsRevision: UInt64) {
        self.options = options
        self.options.exposureEV = 0
        self.options.whiteBalanceKelvin = nil
        self.options.whiteBalanceDuv = nil
        self.options.halationScale = 0
        self.options.shutterSeconds = nil
        self.options.seed = 0
        self.readout = readout
        self.umPerPx = umPerPx
        self.addonsRevision = addonsRevision
    }
}

/// The grain of evenly exposed film, at `steps` densities from none to the layers' whole range: a step wedge developed by the
/// same grain kernel at the same pixel size as the picture.
struct GrainWedge {
    struct Key: Hashable {
        let stockID: String
        let addonsRevision: UInt64
        let mode: GrainMode
        let scale: Float
        let pushPullStops: Float
        let microDir: Float
        let umPerPx: Float
    }

    let steps: Int
    let side: Int
    /// Densities of `side` x `side` pixels per layer and step.
    let patches: [[[Float]]]

    /// `count` equally likely differences from the even density, per layer and step, with the mean and the spread of the
    /// patch. Prints blur the light through the negative (`blurPx`) and add an even veil (`flare`), which weakens the grain.
    func offsets(count: Int, span: SIMD3<Float>, blurPx: Float, flare: Float) -> [[[Float]]] {
        patches.enumerated().map { layer, steps in
            steps.enumerated().map { step, patch in
                var d = patch
                if blurPx > 0.05 || flare > 1e-5 {
                    var light = d.map { powf(10, -$0) }
                    if blurPx > 0.05 { light = blurred(light, sigma: blurPx) }
                    let veil = flare * vDSP.mean(light)
                    d = light.map { -log10f(max($0 * (1 - flare) + veil, 1e-7)) }
                }
                let mean = vDSP.mean(d)
                let sd = max(vDSP.meanSquare(vDSP.add(-mean, d)), 0).squareRoot()
                // The shape of the distribution, from some of the pixels.
                var sample = stride(from: 0, to: d.count, by: max(1, d.count / (256 * count))).map { d[$0] }
                vDSP.sort(&sample, sortOrder: .ascending)
                let bins = (0..<count).map { vDSP.mean(sample[($0 * sample.count / count)..<(($0 + 1) * sample.count / count)]) }
                let binMean = vDSP.mean(bins)
                let binSd = vDSP.meanSquare(vDSP.add(-binMean, bins)).squareRoot()
                let shift = mean - span[layer] * Float(step) / Float(self.steps - 1)
                return bins.map { shift + ($0 - binMean) * (binSd > 1e-7 ? sd / binSd : 0) }
            }
        }
    }

    private func blurred(_ image: [Float], sigma: Float) -> [Float] {
        guard let half = FilmPipeline.gaussianHalfKernel(sigmaPx: sigma) else { return image }
        let kernel = half.dropFirst().reversed() + half
        var (source, out) = (image, image)
        source.withUnsafeMutableBytes { s in
            out.withUnsafeMutableBytes { o in
                let size = vImagePixelCount(side)
                var from = vImage_Buffer(data: s.baseAddress, height: size, width: size, rowBytes: side * 4)
                var to = vImage_Buffer(data: o.baseAddress, height: size, width: size, rowBytes: side * 4)
                _ = vImageSepConvolve_PlanarF(
                    &from, &to, nil, 0, 0, kernel, UInt32(kernel.count), kernel, UInt32(kernel.count), 0, 0,
                    vImage_Flags(kvImageEdgeExtend)
                )
            }
        }
        return out
    }
}

extension FilmPipeline {
    /// Film area developed per step: 4-8% of a 35 mm frame for a whole wedge, and enough to know the mean density to 0.001.
    private static let wedgeStepAreaSqUm: Float = 2e6

    /// Which of the equally likely offsets each layer takes in each draw. The layers' grains are independent, and these orders
    /// keep them, and their squares, uncorrelated over the 16 draws.
    private static let drawOrder = [
        Array(0..<16),
        [3, 15, 4, 5, 8, 7, 2, 11, 12, 10, 13, 1, 0, 14, 6, 9],
        [2, 8, 15, 12, 9, 6, 5, 3, 10, 7, 0, 1, 11, 14, 13, 4]
    ]

    private func grainWedge(prepared: PreparedStock, options: RenderOptions, gp: ResolvedGrainParams) throws -> GrainWedge {
        let key = GrainWedge.Key(
            stockID: options.stockID, addonsRevision: addons.revision, mode: options.grainMode, scale: gp.effectiveScale,
            pushPullStops: options.pushPullStops, microDir: options.microDirStrength, umPerPx: gp.umPerPx
        )
        if let wedge = grainCacheLock.withLock({ wedgeCache.value(for: key) }) { return wedge }

        let steps = 17
        let side = min(max(Int(Self.wedgeStepAreaSqUm.squareRoot() / gp.umPerPx), 8), 320)
        // Crystals within reach of the next step's density don't count.
        let border = max(1, Int((8 / gp.umPerPx).rounded(.up)))
        let cell = side + 2 * border
        let macro = try makeSharedTexture(width: steps * cell, height: cell, format: .rgba16Float)
        let row = (0..<steps * cell).map { SIMD4<Float16>(gp.dSpan * Float($0 / cell) / Float(steps - 1)) }
        for y in 0..<cell {
            macro.replace(region: MTLRegionMake2D(0, y, steps * cell, 1), mipmapLevel: 0, withBytes: row, bytesPerRow: row.count * 8)
        }
        var wedgeOptions = options
        wedgeOptions.seed = 1
        let grain = try runGrainPass(macroDensityTex: macro, prepared: prepared, options: wedgeOptions, params: gp).texture
        let density = try readDensity(grain)
        let patches = density.withUnsafeBufferPointer { buffer in let pixels = buffer.baseAddress!; return (0..<gp.channelCount).map { c in
            (0..<steps).map { step in
                [Float](unsafeUninitializedCapacity: side * side) { out, count in
                    var zero: Float = 0
                    for y in 0..<side {
                        let start = ((y + border) * steps * cell + step * cell + border) * 4 + c
                        vDSP_vsadd(pixels + start, 4, &zero, out.baseAddress! + y * side, 1, vDSP_Length(side))
                    }
                    count = side * side
                }
            }
        } }
        let wedge = GrainWedge(steps: steps, side: side, patches: patches)
        grainCacheLock.withLock { wedgeCache.insert(wedge, for: key) }
        return wedge
    }

    /// The shift for this film, grain and readout, or nil without grain.
    func grainToneShift(macroDensityTex: MTLTexture, prepared: PreparedStock, options: RenderOptions) throws -> GrainToneShift? {
        guard FilmPipeline.shouldRunGrain(prepared: prepared, options: options) else { return nil }
        let gp = FilmPipeline.resolveGrainParams(
            prepared: prepared, options: options, filmWidth: macroDensityTex.width, filmHeight: macroDensityTex.height,
            isFast: options.grainMode == .fast
        )
        let key = GrainToneKey(options: options, readout: prepared.readoutUniforms, umPerPx: gp.umPerPx, addonsRevision: addons.revision)
        if let table = grainCacheLock.withLock({ cachedToneShifts.first { $0.key == key } }) {
            return GrainToneShift(macroDensityTex: macroDensityTex, shiftTex: table.shiftTex, invSpan: table.invSpan)
        }
        let wedge = try grainWedge(prepared: prepared, options: options, gp: gp)
        let layers = gp.channelCount, draws = layers == 1 ? 64 : 16
        let isPrint = prepared.readoutUniforms.mode == 1
        let span = SIMD3<Float>(gp.dSpan.x, gp.dSpan.y, gp.dSpan.z)
        let offsets = wedge.offsets(
            count: draws, span: span,
            blurPx: isPrint ? FilmPipeline.clampFloat(options.enlargerMtfSigmaMm, 0, 0.05, fallback: 0) * gp.pxPerMm : 0,
            flare: isPrint ? FilmPipeline.clampFloat(options.enlargerFlare, 0, 0.05, fallback: 0) : 0
        )

        // The table ends where the picture stops changing: a scan is white long before the film reaches its full density.
        let greys = (0...64).map { span * Float($0) / 64 * (layers == 1 ? SIMD3(1, 0, 0) : .one) }
        let tones = try readout(greys, columns: 1, prepared: prepared, scanContrast: options.scanContrast)
        let end = tones.lastIndex { simd_reduce_max(simd_abs($0 - tones[64]) - 0.015 * tones[64]) > 0 } ?? 63
        let top = Float(end + 1) / 64

        // Every combination of macro densities, and at each of them `draws` samples of the layers' grain.
        let n = layers == 1 ? 129 : 21
        let nodes = layers == 1 ? n : n * n * n
        func steps(of node: Int) -> SIMD3<Int> { layers == 1 ? SIMD3(node, 0, 0) : SIMD3(node % n, node / n % n, node / n / n) }
        let even = (0..<nodes).map { node in
            let step = steps(of: node)
            return SIMD3<Float>(Float(step.x), Float(step.y), Float(step.z)) * span * top / Float(n - 1) * (layers == 1 ? SIMD3(1, 0, 0) : .one)
        }
        // At node i the grain is between that of two steps of the wedge.
        let nodeOffsets = offsets.map { steps in
            (0..<n).map { i in
                let at = Float(i) * top / Float(n - 1) * Float(wedge.steps - 1)
                let low = min(Int(at), wedge.steps - 2)
                return zip(steps[low], steps[low + 1]).map { $0 + ($1 - $0) * (at - Float(low)) }
            }
        }
        var noisy = [SIMD3<Float>](repeating: .zero, count: nodes * draws)
        for node in 0..<nodes {
            let step = steps(of: node)
            for draw in 0..<draws {
                var d = even[node]
                for c in 0..<layers { d[c] += nodeOffsets[c][step[c]][layers == 1 ? draw : Self.drawOrder[c][draw]] }
                noisy[node * draws + draw] = d
            }
        }
        let wanted = try readout(even, columns: 1, prepared: prepared, scanContrast: options.scanContrast)

        // Newton's method on the real readout, on all three channels at once because each sees a little of every layer. The
        // slopes hardly change over such small shifts, so the first round's serve for all. Silver's coarser grain moves
        // further, so it takes more rounds; it also has just one layer to work out.
        var shift = [SIMD3<Float>](repeating: .zero, count: nodes)
        var solve = [simd_float3x3](repeating: simd_float3x3(), count: nodes)
        let nudge: Float = 0.02
        for round in 0..<(layers == 1 ? 8 : 3) {
            let variants = round == 0 ? layers + 1 : 1
            var trial: [SIMD3<Float>] = []
            trial.reserveCapacity(nodes * draws * variants)
            for node in 0..<nodes { for variant in 0..<variants {
                var move = shift[node]
                if variant > 0 { move[variant - 1] += nudge }
                for draw in 0..<draws { trial.append(noisy[node * draws + draw] + move) }
            } }
            let seen = try readout(trial, columns: draws * variants, prepared: prepared, scanContrast: options.scanContrast)
            for node in 0..<nodes {
                func mean(_ variant: Int) -> SIMD3<Float> {
                    let start = (node * variants + variant) * draws
                    var sum = SIMD3<Float>.zero
                    for i in start..<start + draws { sum += seen[i] }
                    return sum / Float(draws)
                }
                // Relative errors, but a channel that is nearly black next to the others doesn't outweigh them.
                let weight = 1 / simd_max(wanted[node], SIMD3(repeating: 0.1 * simd_reduce_max(wanted[node]) + 1e-4))
                let now = mean(0)
                if round == 0 {
                    var slope = simd_float3x3()
                    for c in 0..<layers { slope[c] = (mean(c + 1) - now) / nudge * weight }
                    // The small diagonal keeps the shift near 0 where the readout no longer reacts to density.
                    let normal = slope.transpose * slope + simd_float3x3(diagonal: SIMD3(repeating: 1e-3))
                    solve[node] = normal.inverse * slope.transpose
                }
                let step = solve[node] * ((wanted[node] - now) * weight)
                shift[node] = simd_clamp(shift[node] + step, SIMD3(repeating: -0.5), SIMD3(repeating: 0.5))
            }
        }

        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        (desc.width, desc.height, desc.depth) = layers == 1 ? (n, 1, 1) : (n, n, n)
        desc.storageMode = .shared
        desc.usage = .shaderRead
        guard let shiftTex = context.device.makeTexture(descriptor: desc) else { throw FilmPipelineError.textureAllocationFailed }
        shiftTex.replace(
            region: MTLRegionMake3D(0, 0, 0, desc.width, desc.height, desc.depth), mipmapLevel: 0, slice: 0,
            withBytes: shift.map { SIMD4<Float16>(SIMD4($0, 0)) }, bytesPerRow: desc.width * 8, bytesPerImage: desc.width * desc.height * 8
        )
        let invSpan = SIMD4<Float>(1 / (span * top), 1)
        grainCacheLock.withLock { cachedToneShifts = Array(([(key, shiftTex, invSpan)] + cachedToneShifts).prefix(4)) }
        return GrainToneShift(macroDensityTex: macroDensityTex, shiftTex: shiftTex, invSpan: invSpan)
    }

    /// The picture's colour at each of `densities`, by the readout shader itself.
    private func readout(_ densities: [SIMD3<Float>], columns: Int, prepared: PreparedStock, scanContrast: Float) throws -> [SIMD3<Float>] {
        let height = densities.count / columns
        let tex = try makeSharedTexture(width: columns, height: height, format: .rgba32Float)
        tex.replace(
            region: MTLRegionMake2D(0, 0, columns, height), mipmapLevel: 0,
            withBytes: densities.map { SIMD4($0, 1) }, bytesPerRow: columns * 16
        )
        let out = try runSpectralReadoutToTexture(
            densityTex: tex, prepared: prepared, scanContrast: scanContrast, pixelFormat: .rgba32Float, storage: .shared
        ).texture
        var colors = [SIMD3<Float>](repeating: .zero, count: densities.count)
        let pixels = readback(out, width: columns, height: height)
        for i in colors.indices { colors[i] = SIMD3(pixels[i * 4], pixels[i * 4 + 1], pixels[i * 4 + 2]) }
        return colors
    }

    private func makeSharedTexture(width: Int, height: Int, format: MTLPixelFormat) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = context.device.makeTexture(descriptor: desc) else { throw FilmPipelineError.textureAllocationFailed }
        return tex
    }

    private func readDensity(_ tex: MTLTexture) throws -> [Float] {
        let rowBytes = tex.width * 8
        guard let buffer = context.device.makeBuffer(length: rowBytes * tex.height, options: .storageModeShared),
              let commands = context.commandQueue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else {
            throw FilmPipelineError.bufferAllocationFailed
        }
        blit.copy(
            from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
            sourceSize: MTLSize(width: tex.width, height: tex.height, depth: 1),
            to: buffer, destinationOffset: 0, destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * tex.height
        )
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw FilmPipelineError.commandBufferFailed(error.localizedDescription) }
        let count = tex.width * tex.height * 4
        return [Float](unsafeUninitializedCapacity: count) { out, filled in
            var from = vImage_Buffer(data: buffer.contents(), height: 1, width: vImagePixelCount(count), rowBytes: count * 2)
            var to = vImage_Buffer(data: out.baseAddress, height: 1, width: vImagePixelCount(count), rowBytes: count * 4)
            filled = vImageConvert_Planar16FtoPlanarF(&from, &to, 0) == kvImageNoError ? count : 0
        }
    }
}

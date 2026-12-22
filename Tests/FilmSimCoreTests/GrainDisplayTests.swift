import Foundation
import Metal
import Testing
import simd
@testable import FilmSimCore

/// Pipeline that also knows the starter pack's stocks.
private func makePipeline() throws -> FilmPipeline {
    let pack = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Packs/KodakStarterPack", isDirectory: true)
    return try FilmPipeline(context: makeTestContext(), addons: AddonLibrary(userAddonsRoot: pack))
}

private func makeImage(width: Int, height: Int, _ value: (Int, Int) -> Float) -> LinearImage {
    var pixels = [Float](repeating: 1, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let v = value(x, y)
            for c in 0..<3 { pixels[(y * width + x) * 4 + c] = v }
        }
    }
    return LinearImage(width: width, height: height, colorSpace: .linearDisplayP3, pixels: pixels)
}

private func meanAndDeviation(_ v: [Float]) -> (mean: Double, sd: Double) {
    let n = Double(v.count)
    let mean = v.reduce(0) { $0 + Double($1) } / n
    return (mean, (v.reduce(0) { $0 + (Double($1) - mean) * (Double($1) - mean) } / n).squareRoot())
}

private func correlation(_ a: [Float], _ b: [Float]) -> Double {
    let (ma, sa) = meanAndDeviation(a), (mb, sb) = meanAndDeviation(b)
    return zip(a, b).reduce(0) { $0 + (Double($1.0) - ma) * (Double($1.1) - mb) } / Double(a.count) / (sa * sb)
}

// MARK: - The canvas below 100%

/// Per-pixel noise, the hardest case for shrinking.
private func makeNoise(width: Int, height: Int, seed: UInt64) -> LinearImage {
    var state = seed
    var values: [Float] = []
    for _ in 0..<width * height {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        values.append(Float(state >> 40) / Float(1 << 24))
    }
    return makeImage(width: width, height: height) { values[$1 * width + $0] }
}

/// What the screen `pixels` should show: the mean of `image` over the area each of them covers, from 10 points per texel.
private func areaAverage(
    _ image: LinearImage, pixels: [Int], size: (width: Int, height: Int), picture: (width: Int, height: Int), scale: Double,
    pan: SIMD2<Float>, map: (origin: SIMD2<Float>, dx: SIMD2<Float>, dy: SIMD2<Float>)
) -> [Float] {
    let n = Int((10 / scale).rounded(.up))
    let shown = (Double(picture.width) * scale, Double(picture.height) * scale)
    return pixels.map { i in
        var sum: Float = 0, count: Float = 0
        for sub in 0..<n * n {
            let px = Double(i % size.width) + (Double(sub % n) + 0.5) / Double(n)
            let py = Double(i / size.width) + (Double(sub / n) + 0.5) / Double(n)
            let u = Float((px - Double(size.width) / 2) / shown.0 + 0.5) - pan.x
            let v = Float((py - Double(size.height) / 2) / shown.1 + 0.5) - pan.y
            let t = map.origin + u * map.dx + v * map.dy
            let x = Int((t.x * Float(image.width)).rounded(.down)), y = Int((t.y * Float(image.height)).rounded(.down))
            guard x >= 0, y >= 0, x < image.width, y < image.height else { continue }
            sum += image.pixels[(y * image.width + x) * 4]
            count += 1
        }
        return count > 0 ? sum / count : 0
    }
}

@Test(arguments: [1.25, 1.5, 2, 3, 4.3])
func canvasBelowFullSizeShowsTheAreaAverage(texelsPerPixel: Double) throws {
    let context = try makeTestContext()
    let pipeline = try FilmPipeline(context: context, addons: coreAddons)
    let (w, h) = (420, 300)
    let image = makeNoise(width: w, height: h, seed: 1), other = makeNoise(width: w, height: h, seed: 2)
    let after = try pipeline.copyToDisplayTexture(try pipeline.uploadInputTexture(from: image))
    let before = try pipeline.copyToDisplayTexture(try pipeline.uploadInputTexture(from: other))
    let cases: [(String, FrameCrop?)] = [
        ("whole", nil),
        ("cropped", FrameCrop(rect: .init(centerX: 0.45, centerY: 0.55, width: 0.7, height: 0.6), ratio: .free)),
        ("turned", FrameCrop(quarterTurns: 1)),
        ("tilted", FrameCrop(angle: 12, rect: .init(centerX: 0.5, centerY: 0.5, width: 0.6, height: 0.6), ratio: .free)),
    ]
    for (name, crop) in cases {
        let mapping = (crop ?? FrameCrop()).mapping(sourceWidth: Double(w), sourceHeight: Double(h))
        let picture = mapping.outputSize
        // A window smaller than the photo at this size, so it is zoomed in and moved.
        let size = (width: Int(Double(picture.width) / texelsPerPixel * 0.8), height: Int(Double(picture.height) / texelsPerPixel * 0.8))
        let fit = min(Double(size.width) / Double(picture.width), Double(size.height) / Double(picture.height))
        let zoom = Float(1 / texelsPerPixel / fit), pan = SIMD2<Float>(0.013, -0.021)
        let shown = try [false, true].map {
            try blit(
                after, size: size, map: mapping.textureMap, picture: picture, zoom: zoom, pan: pan, nearest: $0, before: before, context: context
            )
        }
        for (side, source, columns) in [("before", other, 0..<size.width / 2 - 2), ("after", image, size.width / 2 + 2..<size.width)] {
            // About 300 pixels spread over the picture.
            let all = (0..<size.width * size.height).filter { columns.contains($0 % size.width) }
            let picked = stride(from: 0, to: all.count, by: max(1, all.count / 300)).map { all[$0] }
            let truth = areaAverage(
                source, pixels: picked, size: size, picture: picture, scale: 1 / texelsPerPixel, pan: pan, map: mapping.textureMap
            )
            for (nearest, colors) in zip([false, true], shown) {
                let seen = picked.map { colors[$0].x }
                let label = "\(name), \(side), nearest \(nearest)"
                let ratio = meanAndDeviation(seen).sd / meanAndDeviation(truth).sd
                #expect(abs(ratio - 1) < 0.05, "\(label): noise \(ratio) times the area average's")
                #expect(correlation(seen, truth) > 0.99, "\(label): correlation \(correlation(seen, truth))")
            }
        }
    }
}

@Test func canvasAtFullSizeAndAboveIsUnchanged() throws {
    let context = try makeTestContext()
    let pipeline = try FilmPipeline(context: context, addons: coreAddons)
    let (w, h) = (96, 64)
    let image = makeNoise(width: w, height: h, seed: 3)
    let display = try pipeline.copyToDisplayTexture(try pipeline.uploadInputTexture(from: image))
    let map = FrameCrop().mapping(sourceWidth: Double(w), sourceHeight: Double(h)).textureMap
    for scale in [1.0, 1.3, 2.0, 5.0] {
        let size = (width: Int(Double(w) * scale), height: Int(Double(h) * scale))
        let zoom = Float(scale / min(Double(size.width) / Double(w), Double(size.height) / Double(h)))
        for nearest in [false, true] {
            let shown = try blit(display, size: size, map: map, picture: (w, h), zoom: zoom, nearest: nearest, context: context)
            var worst: Float = 0
            for j in 0..<size.height {
                for i in 0..<size.width {
                    let x = (Double(i) + 0.5 - Double(size.width) / 2) / scale + Double(w) / 2
                    let y = (Double(j) + 0.5 - Double(size.height) / 2) / scale + Double(h) / 2
                    guard x > 0, y > 0, x < Double(w), y < Double(h) else { continue }
                    func texel(_ x: Int, _ y: Int) -> Float { image.pixels[(min(max(y, 0), h - 1) * w + min(max(x, 0), w - 1)) * 4] }
                    let expected: Float
                    if nearest {
                        // Positions on a texel border may go either way.
                        if [x, y].contains(where: { abs($0 - $0.rounded()) < 1e-3 }) { continue }
                        expected = texel(Int(x), Int(y))
                    } else {
                        let (x0, y0) = ((x - 0.5).rounded(.down), (y - 0.5).rounded(.down))
                        let (fx, fy) = (Float(x - 0.5 - x0), Float(y - 0.5 - y0))
                        let top = texel(Int(x0), Int(y0)) * (1 - fx) + texel(Int(x0) + 1, Int(y0)) * fx
                        let bottom = texel(Int(x0), Int(y0) + 1) * (1 - fx) + texel(Int(x0) + 1, Int(y0) + 1) * fx
                        expected = top * (1 - fy) + bottom * fy
                    }
                    worst = max(worst, abs(shown[j * size.width + i].x - expected))
                }
            }
            // The sampler places positions to 1/256 of a texel.
            #expect(worst < 0.01, "\(scale)x, nearest \(nearest): off by \(worst)")
        }
    }
}

// MARK: - 3D cutaway

private func instances(_ data: Microscope3DData) -> [Crystal3DInstance] {
    let all = data.instanceBuffer.contents().bindMemory(
        to: Crystal3DInstance.self, capacity: data.instanceBuffer.length / MemoryLayout<Crystal3DInstance>.stride
    )
    let back = data.undevelopedInstanceStart
    return (Array(0..<data.developedInstanceCount) + Array(back..<back + data.undevelopedInstanceCount)).map { all[$0] }
}

@Test func flatCrystalsLieNearlyParallelToTheFilm() throws {
    let session = try FilmRenderSession(pipeline: makePipeline(), image: makeImage(width: 128, height: 128) { _, _ in 0.18 })
    for stock in ["vision3_500t", "ektachrome_e100"] {
        let data = try session.extractMicroscope3D(options: RenderOptions(stockID: stock, seed: 42), fovUm: 35)
        #expect(data.grainHabit == .tabular)
        var tilts: [Float] = []
        var turned = [Int](repeating: 0, count: 8)
        for crystal in instances(data) {
            // The plate's thin axis is y, like the film's (Microscope3DGeometry.buildCrystalMesh).
            let q = simd_quatf(vector: crystal.rotQuat)
            tilts.append(acos(min(1, abs(q.act(SIMD3<Float>(0, 1, 0)).y))) * 180 / .pi)
            let edge = q.act(SIMD3<Float>(1, 0, 0))
            turned[min(7, Int((atan2(edge.z, edge.x) + .pi) / (2 * .pi) * 8))] += 1
        }
        tilts.sort()
        #expect(tilts[tilts.count / 2] < 20, "\(stock): half the plates tilt more than \(tilts[tilts.count / 2])°")
        #expect(tilts[tilts.count - 1] < 50, "\(stock): one plate tilts \(tilts[tilts.count - 1])°")
        // Lying flat, they still point every way.
        #expect(turned.allSatisfy { abs(Double($0) / Double(tilts.count) * 8 - 1) < 0.15 }, "\(stock): \(turned)")
    }
}

/// Density of the 2D microscope over a square patch, one array per channel.
private func microscopeDensity(_ session: FilmRenderSession, options: RenderOptions, fovUm: Float, size: Int) throws -> [[Float]] {
    let prepared = try session.getOrPrepareStock(options: options)
    let macro = try session.getOrRunMacroDensity(prepared: prepared, options: options).texture
    let texture = try session.pipeline.runMicroscopePass(
        macroDensityTex: macro, filmWidth: session.width, filmHeight: session.height, prepared: prepared, options: options,
        centerNormX: 0.5, centerNormY: 0.5, fovMm: fovUm / 1000, outputSize: size
    ).texture
    let context = session.pipeline.context
    let buffer = try #require(context.device.makeBuffer(length: size * size * 8, options: .storageModeShared))
    let command = try #require(context.commandQueue.makeCommandBuffer())
    let encoder = try #require(command.makeBlitCommandEncoder())
    encoder.copy(
        from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: size, height: size, depth: 1),
        to: buffer, destinationOffset: 0, destinationBytesPerRow: size * 8, destinationBytesPerImage: size * size * 8
    )
    encoder.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    let half = buffer.contents().bindMemory(to: Float16.self, capacity: size * size * 4)
    return (0..<3).map { c in (0..<size * size).map { Float(half[$0 * 4 + c]) } }
}

/// The density the 3D view's developed crystals would give in the same patch, each drawn as its silver disk or dye cloud.
private func densityOfDevelopedCrystals(
    _ data: Microscope3DData, _ session: FilmRenderSession, options: RenderOptions, size: Int
) throws -> (density: [[Float]], silverPeak: Float) {
    let prepared = try session.getOrPrepareStock(options: options)
    let gp = FilmPipeline.resolveGrainParams(prepared: prepared, options: options, filmWidth: session.width, filmHeight: session.height, isFast: false)
    let pitch = data.fovUm / Float(size)
    var out = [[Float]](repeating: [Float](repeating: 0, count: size * size), count: 3)
    var silverPeak = Float.infinity
    for crystal in instances(data) where crystal.developed == 1 {
        let (c, s) = (Int(crystal.channel), Int(crystal.sublayer))
        let r = crystal.posAndRadius.w
        let mean = gp.cloudRadiusUm[s] * gp.channelRadiusScale[c]
        let volume = gp.subWeights[s] * gp.dSpan[c] / (gp.effN[s] * gp.channelCrystalScale[c]) * (r / mean) * (r / mean)
        let reach = (data.isBW ? 1.35 : 2.6) * r
        let peak = volume / (data.isBW ? .pi * 0.97 * 0.97 * r * r : 2 * .pi * r * r * 0.732615)
        if data.isBW { silverPeak = min(silverPeak, peak) }
        let (x, y) = ((crystal.posAndRadius.x + data.fovUm / 2) / pitch, (crystal.posAndRadius.z + data.fovUm / 2) / pitch)
        for j in max(0, Int(y - reach / pitch))...min(size - 1, Int(y + reach / pitch)) {
            for i in max(0, Int(x - reach / pitch))...min(size - 1, Int(x + reach / pitch)) {
                let d = simd_length(SIMD2(Float(i) + 0.5 - x, Float(j) + 0.5 - y)) * pitch
                guard d < reach else { continue }
                let t = data.isBW ? min(max((reach - d) / (reach - 0.55 * r), 0), 1) : 0
                out[c][j * size + i] += peak * (data.isBW ? t * t * (3 - 2 * t) : exp(-d / r))
            }
        }
    }
    return (out, silverPeak)
}

@Test(arguments: [("trix_400", Float(0.02)), ("portra_400", 0.02), ("ektachrome_e100", 0.8), ("ektachrome_e100", 0.05)])
func cutawayDevelopsTheSameCrystalsAsTheMicroscope(stock: String, scene: Float) throws {
    // 3 µm per pixel, with a bright edge through the patch, so neighbouring crystals are exposed differently.
    let image = makeImage(width: 12000, height: 64) { x, _ in x < 6000 ? scene : scene * 4 }
    let session = try FilmRenderSession(pipeline: makePipeline(), image: image)
    let options = RenderOptions(stockID: stock, halationScale: 0, seed: 42)
    let (fov, size) = (Float(50), 200)
    let data = try session.extractMicroscope3D(options: options, fovUm: fov, maxInstances: 2_000_000)
    #expect(!data.wasCapped)
    let flat = try microscopeDensity(session, options: options, fovUm: fov, size: size)
    let (drawn, silverPeak) = try densityOfDevelopedCrystals(data, session, options: options, size: size)
    // Crystals just outside the patch reach into the 2D view only, so leave out its border.
    let border = Int(Float(size) * 9 / fov)
    let inner = (0..<size * size).filter { (border..<size - border).contains($0 % size) && (border..<size - border).contains($0 / size) }
    for c in 0..<(data.isBW ? 1 : 3) {
        let (a, b) = (inner.map { drawn[c][$0] }, inner.map { flat[c][$0] })
        let ratio = meanAndDeviation(a).mean / meanAndDeviation(b).mean
        let r = correlation(a, b)
        #expect(abs(ratio - 1) < 0.06, "channel \(c): \(ratio) times the 2D density")
        #expect(r > 0.97, "channel \(c): correlation \(r)")
        // Silver adds up without saturating, so a single crystal that only one of the views developed would show.
        if data.isBW {
            let wrong = zip(a, b).filter { abs($0 - $1) > silverPeak / 2 }.count
            #expect(wrong == 0, "\(wrong) of \(a.count) pixels differ by a crystal")
        }
    }
}

@Test(arguments: ["portra_400", "ektachrome_e100"])
func cutawayRaysAreBrighterWhereTheSceneIs(stock: String) throws {
    let pipeline = try makePipeline()
    let light = try [Float(0.01), 0.18, 0.9].map { scene in
        try FilmRenderSession(pipeline: pipeline, image: makeImage(width: 128, height: 128) { _, _ in scene })
            .extractMicroscope3D(options: RenderOptions(stockID: stock, halationScale: 0, seed: 42), fovUm: 20).rayGridSamples[12].w
    }
    #expect(light[0] < light[1] && light[1] < light[2], "\(light)")
}

/// Share of a top-down picture covered by the crystals the Latent AgX stage draws with undeveloped ones hidden.
private func latentCoverage(_ data: Microscope3DData, context: MetalContext) throws -> Double {
    let size = 200
    let pso = try context.makeRenderPipeline(
        vertexFunction: "m3d_crystal_vert", fragmentFunction: "m3d_crystal_frag", colorPixelFormat: .bgra8Unorm, serialize: false
    )
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: size, height: size, mipmapped: false)
    desc.usage = .renderTarget
    desc.storageMode = .shared
    let target = try #require(context.device.makeTexture(descriptor: desc))
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = target
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    let layout = Microscope3DLayerLayout.compute(isBW: data.isBW, explode: 0, fovUm: data.fovUm)
    let mesh = Microscope3DGeometry.buildCrystalMeshAtlas()
    let meshBuffer = try #require(context.device.makeBuffer(bytes: mesh, length: mesh.count * MemoryLayout<Microscope3DCrystalVertex>.stride))
    let k = 2 / data.fovUm
    var uniforms = Microscope3DSceneUniforms(
        viewProj: simd_float4x4(rows: [SIMD4(k, 0, 0, 0), SIMD4(0, 0, k, 0), SIMD4(0, 1e-3, 0, 0.5), SIMD4(0, 0, 0, 1)]),
        cameraPos: SIMD4(0, 100, 0, 1), cameraRight: SIMD4(1, 0, 0, 0), cameraUp: SIMD4(0, 0, 1, 0),
        layerMinY: SIMD4(layout.redMinY, layout.greenMinY, layout.blueMinY, layout.baseMinY),
        layerMaxY: SIMD4(layout.redMaxY, layout.greenMaxY, layout.blueMaxY, layout.baseMaxY),
        backingY: .zero, halation: .zero, fovUm: data.fovUm, crystalScale: 1, cloudOpacity: 0, isBW: data.isBW ? 1 : 0,
        stage: 0, showUndeveloped: 0, hasRemjet: 0, rayGridRes: UInt32(data.rayGridRes), grainHabit: data.grainHabit.gpuCode,
        isReversal: data.isReversal ? 1 : 0
    )
    let command = try #require(context.commandQueue.makeCommandBuffer())
    let encoder = try #require(command.makeRenderCommandEncoder(descriptor: pass))
    encoder.setRenderPipelineState(pso)
    encoder.setVertexBuffer(meshBuffer, offset: 0, index: 0)
    encoder.setVertexBuffer(data.instanceBuffer, offset: 0, index: 1)
    encoder.setVertexBytes(&uniforms, length: MemoryLayout<Microscope3DSceneUniforms>.stride, index: 2)
    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Microscope3DSceneUniforms>.stride, index: 2)
    for (start, count) in [(0, data.developedInstanceCount), (data.undevelopedInstanceStart, data.undevelopedInstanceCount)] where count > 0 {
        encoder.drawPrimitives(
            type: .triangle, vertexStart: 0, vertexCount: Microscope3DGeometry.crystalVertsPerShape, instanceCount: count, baseInstance: start
        )
    }
    encoder.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    var bgra = [UInt8](repeating: 0, count: size * size * 4)
    target.getBytes(&bgra, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
    let covered = stride(from: 0, to: bgra.count, by: 4).filter { bgra[$0] > 0 || bgra[$0 + 1] > 0 || bgra[$0 + 2] > 0 }.count
    return Double(covered) / Double(size * size)
}

@Test(arguments: ["portra_400", "ektachrome_e100"])
func latentStageShowsMoreCrystalsWhereTheSceneIsBrighter(stock: String) throws {
    let pipeline = try makePipeline()
    let covered = try [Float(0.01), 0.18, 0.9].map { scene in
        let session = try FilmRenderSession(pipeline: pipeline, image: makeImage(width: 128, height: 128) { _, _ in scene })
        let data = try session.extractMicroscope3D(options: RenderOptions(stockID: stock, halationScale: 0, seed: 42), fovUm: 20)
        return try latentCoverage(data, context: pipeline.context)
    }
    #expect(covered[0] < covered[1] && covered[1] < covered[2], "\(covered)")
}

@Test func cutawayAtGrainScaleZeroHasNoCrystals() throws {
    let session = try FilmRenderSession(pipeline: makePipeline(), image: makeImage(width: 128, height: 128) { _, _ in 0.18 })
    for stock in ["liminal_640t", "trix_400"] {
        let options = RenderOptions(stockID: stock, grainScale: 0, seed: 42)
        let data = try session.extractMicroscope3D(options: options, fovUm: 35)
        let flat = try session.renderMicroscopeTexture(options: options, fovMm: 0.15, outputSize: 32).metrics
        #expect(data.totalCrystalsInPatch == flat.simulatedCrystals && flat.simulatedCrystals == 0)
        #expect(data.instanceCount == 0 && data.developedCrystalsInPatch == 0 && !data.wasCapped)
        // The layers and light rays stay.
        #expect(data.rayGridSamples.count == 25 && data.rayGridSamples[12].w > 0)
    }
}

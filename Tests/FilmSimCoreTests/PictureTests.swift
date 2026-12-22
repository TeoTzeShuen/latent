import CoreGraphics
import Foundation
import Metal
import simd
import Testing
@testable import FilmSimCore

// Tests of the finished picture: exposure, colour, halation, grain strength and highlights.
// Bugs that exist today are wrapped in `withKnownIssue` with their ID in REVIEW.md. Once a bug is fixed its test fails
// with "Known issue was not recorded": remove the wrapper then, and keep the target.

// MARK: - Helpers

/// One pipeline for the whole file, with a fixed add-on library (the starter pack and one LUT, never the user's) and a
/// shader cache of its own.
private let sharedPipeline = Result { () throws -> FilmPipeline in
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("latent-picture-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    let addons = dir.appendingPathComponent("Addons", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let pack = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Packs/KodakStarterPack", isDirectory: true)
    try fm.copyItem(at: pack, to: addons)
    let luts = addons.appendingPathComponent("LUTs", isDirectory: true)
    try fm.createDirectory(at: luts, withIntermediateDirectories: true)
    let corners = (0..<8).map { "\($0 & 1) \(($0 >> 1) & 1) \($0 >> 2)" }.joined(separator: "\n")
    try "LUT_3D_SIZE 2\n\(corners)\n".write(to: luts.appendingPathComponent("identity.cube"), atomically: true, encoding: .utf8)
    return try FilmPipeline(
        context: MetalContext(cacheDirectory: dir.appendingPathComponent("Shaders", isDirectory: true)),
        addons: AddonLibrary(userAddonsRoot: addons)
    )
}

private func makeImage(
    _ width: Int, _ height: Int, colorSpace: WorkingColorSpace = .linearDisplayP3, _ color: (Int, Int) -> SIMD3<Float>
) -> LinearImage {
    var pixels = [Float](repeating: 1, count: width * height * 4)
    for y in 0..<height { for x in 0..<width {
        let c = color(x, y)
        for i in 0..<3 { pixels[(y * width + x) * 4 + i] = c[i] }
    } }
    return LinearImage(width: width, height: height, colorSpace: colorSpace, pixels: pixels)
}

private func flat(_ width: Int, _ height: Int, _ value: Float) -> LinearImage {
    makeImage(width, height) { _, _ in SIMD3(repeating: value) }
}

private func pixel(_ image: LinearImage, _ x: Int, _ y: Int) -> SIMD3<Float> {
    let i = (y * image.width + x) * 4
    return SIMD3(image.pixels[i], image.pixels[i + 1], image.pixels[i + 2])
}

private func center(_ image: LinearImage) -> SIMD3<Float> { pixel(image, image.width / 2, image.height / 2) }

private func largest(_ v: SIMD3<Float>) -> Float { simd_reduce_max(simd_abs(v)) }

private func largestDifference(_ a: LinearImage, _ b: LinearImage) -> Float {
    zip(a.pixels, b.pixels).reduce(0) { max($0, abs($1.0 - $1.1)) }
}

private func mean(_ v: [Double]) -> Double { v.reduce(0, +) / Double(v.count) }

private func standardDeviation(_ v: [Double]) -> Double {
    let m = mean(v)
    return (v.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(v.count - 1)).squareRoot()
}

private func correlation(_ a: [Double], _ b: [Double]) -> Double {
    let (ma, mb) = (mean(a), mean(b))
    let covariance = zip(a, b).reduce(0) { $0 + ($1.0 - ma) * ($1.1 - mb) } / Double(a.count - 1)
    return covariance / (standardDeviation(a) * standardDeviation(b))
}

/// Density of one dye (or silver) layer, one value per pixel.
private struct Layer {
    let width: Int, height: Int
    let density: [Double]
}

/// The grain pass alone, on film whose layers all have the net density `density`.
private func grainLayers(
    _ pipeline: FilmPipeline, _ stockID: String, density: Float, width: Int, height: Int, mode: GrainMode
) throws -> [Layer] {
    let options = RenderOptions(stockID: stockID, grainMode: mode)
    let prepared = try pipeline.prepareStock(options: options, colorSpace: .linearDisplayP3)
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
    desc.usage = [.shaderRead]
    desc.storageMode = .shared
    let device = pipeline.context.device
    let even = try #require(device.makeTexture(descriptor: desc))
    let rowBytes = width * MemoryLayout<SIMD4<Float16>>.stride
    let values = [SIMD4<Float16>](repeating: SIMD4(repeating: Float16(density)), count: width * height)
    even.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: values, bytesPerRow: rowBytes)

    let grain = try pipeline.runGrainPass(macroDensityTex: even, prepared: prepared, options: options).texture
    let buffer = try #require(device.makeBuffer(length: rowBytes * height, options: .storageModeShared))
    let commands = try #require(pipeline.context.commandQueue.makeCommandBuffer())
    let blit = try #require(commands.makeBlitCommandEncoder())
    blit.copy(
        from: grain, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
        sourceSize: MTLSize(width: width, height: height, depth: 1),
        to: buffer, destinationOffset: 0, destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * height
    )
    blit.endEncoding()
    commands.commit()
    commands.waitUntilCompleted()
    let out = buffer.contents().bindMemory(to: SIMD4<Float16>.self, capacity: width * height)
    return (0..<(prepared.stock.kind == .bwNegative ? 1 : 3)).map { c in
        Layer(width: width, height: height, density: (0..<width * height).map { Double(out[$0][c]) })
    }
}

/// RMS granularity x 1000 as film data sheets define it: the standard deviation of the density read through a round 48 um
/// aperture. A densitometer collects light, so each reading is -log10 of the mean transmittance inside the aperture.
/// Pixels on its rim count by the share that is inside, and readings don't overlap.
private func rms48(_ layer: Layer, umPerPixel: Double) -> Double {
    let radius = 24 / umPerPixel
    let n = Int((2 * radius).rounded(.up)) + 1
    var weights = [Double](repeating: 0, count: n * n)
    for i in 0..<n * 8 { for j in 0..<n * 8 {
        let (y, x) = ((Double(i) + 0.5) / 8 - Double(n) / 2, (Double(j) + 0.5) / 8 - Double(n) / 2)
        if x * x + y * y <= radius * radius { weights[i / 8 * n + j / 8] += 1 }
    } }
    let area = weights.reduce(0, +)
    let light = layer.density.map { pow(10, -$0) }
    var readings: [Double] = []
    for y0 in stride(from: 0, through: layer.height - n, by: n) {
        for x0 in stride(from: 0, through: layer.width - n, by: n) {
            var sum = 0.0
            for y in 0..<n { for x in 0..<n { sum += weights[y * n + x] * light[(y0 + y) * layer.width + x0 + x] } }
            readings.append(-log10(sum / area))
        }
    }
    return 1000 * standardDeviation(readings)
}

// MARK: - Exposure and neutrality

/// An evenly lit grey card is on the characteristic curve by definition, so halation, whose light comes from the card
/// itself, must leave it at 18% (E100, a slide with its own curve, at the grey it has without halation).
@Test(arguments: ["liminal_640t", "ektachrome_e100", "portra_400", "vision3_500t", "trix_400"])
func greyCardStaysNeutralWithHalation(stock: String) throws {
    let pipeline = try sharedPipeline.get()
    func card(halation: Float) throws -> SIMD3<Float> {
        center(try pipeline.render(flat(300, 200, 0.18), options: RenderOptions(stockID: stock, halationScale: halation, grainMode: .none)).image)
    }
    let without = try card(halation: 0)
    #expect(largest(without - (stock == "ektachrome_e100" ? 0.1866 : 0.18)) < 0.001, "\(stock) without halation: \(without)")
    let with = try card(halation: RenderOptions().halationScale)
    #expect(largest(with - without) < 0.001, "\(stock): \(without) became \(with)")
}

/// The same for any even area: coloured, under light the film is not balanced for, at any strength, with either model.
@Test(arguments: HalationModel.allCases, ["liminal_640t", "ektachrome_e100", "portra_400", "vision3_500t", "trix_400"])
func halationLeavesEvenAreasAlone(model: HalationModel, stock: String) throws {
    let pipeline = try sharedPipeline.get()
    for color in [SIMD3<Float>(0.18, 0.18, 0.18), SIMD3(0.4, 0.04, 0.03), SIMD3(0.05, 0.3, 0.06), SIMD3(0.04, 0.07, 0.4)] {
        func card(_ halation: Float) throws -> SIMD3<Float> {
            center(try pipeline.render(makeImage(300, 200) { _, _ in color }, options: RenderOptions(
                stockID: stock, whiteBalanceKelvin: 4500, halationScale: halation, halationModel: model, grainMode: .none
            )).image)
        }
        let without = try card(0)
        for halation: Float in [0.5, 1, 3] {
            let with = try card(halation)
            #expect(largest(with - without) < 0.002, "\(color) at \(halation)x: \(without) became \(with)")
        }
    }
}

@Test(arguments: ["liminal_640t", "ektachrome_e100", "trix_400"])
func oneStopEqualsTwiceTheLight(stock: String) throws {
    let pipeline = try sharedPipeline.get()
    let scene: (Int, Int) -> SIMD3<Float> = { x, y in
        let level = 0.01 * powf(2, Float(x / 16))
        return y < 32 ? SIMD3(repeating: level) : level * SIMD3(1, 0.4, 0.15)
    }
    func render(_ gain: Float, ev: Float) throws -> LinearImage {
        try pipeline.render(
            makeImage(128, 64) { scene($0, $1) * gain }, options: RenderOptions(stockID: stock, exposureEV: ev, grainMode: .none)
        ).image
    }
    let normal = try render(1, ev: 0)
    for (ev, gain) in [(1, 2), (-1, 0.5), (3, 8)] as [(Float, Float)] {
        let exposed = try render(1, ev: ev)
        #expect(largestDifference(exposed, try render(gain, ev: 0)) < 1e-3, "\(stock) at \(ev) EV")
        #expect(largestDifference(exposed, normal) > 0.1)
    }
}

/// A RAW decoded with its ambient light kept is relative to D65, not to the light the film is balanced for.
@Test func ambientRawsAreSeenInDaylight() throws {
    let pipeline = try sharedPipeline.get()
    var card = flat(16, 16, 0.18)
    func render(_ image: LinearImage, kelvin: Float? = nil) throws -> SIMD3<Float> {
        center(try pipeline.render(image, options: RenderOptions(whiteBalanceKelvin: kelvin, halationScale: 0, grainMode: .none)).image)
    }
    let balanced = try render(card)
    let daylight = try render(card, kelvin: 6500)
    card.metadata.decodeMode = .physicalAmbient
    let ambient = try render(card)
    #expect(largest(ambient - daylight) < 1e-4, "ambient \(ambient), 6500 K \(daylight)")
    #expect(largest(ambient - balanced) > 0.05, "tungsten film must turn blue in daylight: \(ambient)")
}

// MARK: - Colour

/// Linear sRGB patches inside all three working spaces, and the picture each must give. The picture is `scanned` for a
/// negative on the scanner (film RGB, whatever the working space) and `slide` for E100 on the light table, in linear sRGB
/// with what is outside sRGB cut to 0. Both were measured, and are the same from and in all three spaces.
private let patches: [(name: String, sRGB: SIMD3<Float>, scanned: SIMD3<Float>, slide: SIMD3<Float>)] = [
    ("red", SIMD3(0.40, 0.04, 0.03), SIMD3(0.372, 0.068, 0.051), SIMD3(0.406, 0.014, 0.003)),
    ("green", SIMD3(0.05, 0.30, 0.06), SIMD3(0.076, 0.183, 0.064), SIMD3(0, 0.167, 0.037)),
    ("blue", SIMD3(0.04, 0.07, 0.40), SIMD3(0.049, 0.126, 0.393), SIMD3(0, 0.032, 0.281)),
    ("yellow", SIMD3(0.45, 0.32, 0.03), SIMD3(0.361, 0.240, 0.056), SIMD3(0.513, 0.363, 0))
]

/// ColorSync's conversion, so the app's own matrices are not used to check themselves.
private func convert(_ color: SIMD3<Float>, from: WorkingColorSpace, to: WorkingColorSpace) throws -> SIMD3<Float> {
    let source = try #require(CGColor(
        colorSpace: from.linearCGColorSpace, components: [CGFloat(color.x), CGFloat(color.y), CGFloat(color.z), 1]
    ))
    let converted = try #require(source.converted(to: to.linearCGColorSpace, intent: .relativeColorimetric, options: nil))
    let c = try #require(converted.components)
    return SIMD3(Float(c[0]), Float(c[1]), Float(c[2]))
}

/// The same colour must give the same picture from every input space, and mean the same colour in every output space.
/// Measured without halation and grain, below the scanner's shoulder.
@Test(arguments: WorkingColorSpace.allCases)
func saturatedPatchesKeepTheirColour(space: WorkingColorSpace) throws {
    let pipeline = try sharedPipeline.get()
    for patch in patches {
        let input = try convert(patch.sRGB, from: .linearSRGB, to: space)
        let image = makeImage(16, 16, colorSpace: space) { _, _ in input }
        func render(_ stock: String) throws -> SIMD3<Float> {
            center(try pipeline.render(image, options: RenderOptions(stockID: stock, halationScale: 0, grainMode: .none)).image)
        }
        let scanned = try render("portra_400")
        let slide = simd_max(try convert(render("ektachrome_e100"), from: space, to: .linearSRGB), .zero)
        #expect(largest(scanned - patch.scanned) < 0.003, "\(patch.name) from \(space), scanned: \(scanned)")
        #expect(largest(slide - patch.slide) < 0.003, "\(patch.name) in \(space), slide: \(slide)")
    }
}

// MARK: - Halation

/// The light a small lamp's halo adds 0.8 mm from its centre.
private func halo(of lamp: SIMD3<Float>, model: HalationModel) throws -> SIMD3<Float> {
    let pipeline = try sharedPipeline.get()
    let scene = makeImage(800, 400) { x, y in
        hypotf(Float(x) - 400, Float(y) - 200) <= 5 ? lamp : SIMD3(repeating: 0.01)
    }
    let lit = try [1, 0].map { scale in
        pixel(try pipeline.render(scene, options: RenderOptions(halationScale: scale, halationModel: model, grainMode: .none)).image, 418, 200)
    }
    return lit[0] - lit[1]
}

@Test(arguments: HalationModel.allCases) func whiteLampHasARedHalo(model: HalationModel) throws {
    let glow = try halo(of: SIMD3(100, 100, 100), model: model)
    #expect(glow.x > 0.05 && glow.x > 2 * glow.y && glow.y > glow.z, "\(glow)")
}

@Test(arguments: HalationModel.allCases) func greenLampHasNoRedHalo(model: HalationModel) throws {
    let glow = try halo(of: SIMD3(0, 100, 0), model: model)
    #expect(glow.y > 0.005, "no halo at all: \(glow)")
    #expect(glow.x <= glow.y, "\(glow)")
}

// MARK: - Highlights

@Test(arguments: ["liminal_640t", "portra_400", "vision3_500t", "trix_400"])
func scannerHighlightsStayDistinctBelowOne(stock: String) throws {
    let pipeline = try sharedPipeline.get()
    let greys = try (-6...6).map { ev in
        center(try pipeline.render(
            flat(16, 16, 0.18), options: RenderOptions(stockID: stock, exposureEV: Float(ev), halationScale: 0, grainMode: .none)
        ).image)
    }
    for (darker, brighter) in zip(greys, greys.dropFirst()) {
        #expect(simd_reduce_min(brighter - darker) > 0, "\(darker) then \(brighter)")
    }
    #expect(simd_reduce_max(greys[12]) <= 1, "\(stock) at +6 EV: \(greys[12])")
    // As 16-bit files hold them: at least one step of a 10-bit screen apart.
    let filed = [9, 10, 12].map { simd_min(greys[$0], SIMD3(repeating: 1)) }
    #expect(min(simd_reduce_min(filed[1] - filed[0]), simd_reduce_min(filed[2] - filed[1])) > 1.0 / 1023, "\(stock): \(filed)")
}

/// The scanner stays within 1.0 at the extremes too: a linear LUT that changes nothing, hard contrast, a coloured lamp.
@Test(arguments: ScannerProfile.allCases) func scannerNeverExceedsOne(profile: ScannerProfile) throws {
    let pipeline = try sharedPipeline.get()
    let lamps = makeImage(64, 64) { x, _ in 400 * (x < 32 ? SIMD3(1, 1, 1) : SIMD3(1, 0.2, 0.02)) }
    for readout in [ReadoutMode.scanner, .lut(id: "identity")] {
        let image = try pipeline.render(lamps, options: RenderOptions(
            stockID: "portra_400", readout: readout, scannerProfile: profile, lutInputSpace: .linear, scanContrast: 2, grainMode: .none
        )).image
        #expect(image.pixels.allSatisfy { $0 <= 1 }, "\(readout): \(image.pixels.max() ?? 0)")
    }
}

// MARK: - Grain

/// 36 mm of film, 6144 pixels wide: cheap in crystals, and 48 um is about 8 pixels.
private let grainStrip = (width: 6144, height: 64, umPerPixel: 36_000.0 / 6144)

private func layerRMS48(_ stock: String, density: Float, mode: GrainMode) throws -> [Double] {
    try grainLayers(sharedPipeline.get(), stock, density: density, width: grainStrip.width, height: grainStrip.height, mode: mode)
        .map { rms48($0, umPerPixel: grainStrip.umPerPixel) }
}

/// Kodak's figures: Tri-X 17 at net density 1.0 (F-4017); 500T read off the granularity graph of H-1-5219, one curve per
/// dye layer. Here each layer is measured alone at a net density of 1.0; the next test reads 500T the way Kodak does.
@Test(arguments: [("trix_400", [17.0], 0.15), ("vision3_500t", [6, 7.5, 20], 0.2)])
func granularityMatchesTheDataSheet(stock: String, targets: [Double], tolerance: Double) throws {
    let measured = try layerRMS48(stock, density: 1, mode: .crystal)
    #expect(measured.count == targets.count)
    for (c, (rms, target)) in zip(measured, targets).enumerated() {
        #expect(abs(rms / target - 1) < tolerance, "\(stock) layer \(c): \(rms), Kodak \(target)")
    }
}

/// Kodak's graph for 500T is read through Status M filters, which see each dye at 83-90% of its own density, plus a little of
/// the other two. So its layers are a little grainier than the figures.
@Test func statusMGranularityMatchesTheDataSheet() throws {
    let pipeline = try sharedPipeline.get()
    let stock = try pipeline.prepareStock(options: RenderOptions(stockID: "vision3_500t"), colorSpace: .linearDisplayP3)
    let bands = Spectral.statusMFilters()[0].count
    let dyes = stock.negBaseDyeBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: bands) // log2(10) x (base, C, M, Y)
    let layers = try grainLayers(pipeline, "vision3_500t", density: 1, width: grainStrip.width, height: grainStrip.height, mode: .crystal)
    for ((c, filter), target) in zip(Spectral.statusMFilters().enumerated(), [6.0, 7.5, 20]) {
        let seen = (0..<bands).filter { filter[$0] > 1e-4 }
        func light(_ d: SIMD3<Float>) -> Double {
            seen.reduce(0) { $0 + Double(filter[$1] * exp2f(-dyes[$1].x - simd_dot(d, SIMD3(dyes[$1].y, dyes[$1].z, dyes[$1].w)))) }
        }
        let clear = light(.zero)
        let read = (0..<layers[0].density.count).map { i in
            -log10(light(SIMD3(Float(layers[0].density[i]), Float(layers[1].density[i]), Float(layers[2].density[i]))) / clear)
        }
        #expect(abs(mean(read) - 1) < 0.1)
        let rms = rms48(Layer(width: layers[0].width, height: layers[0].height, density: read), umPerPixel: grainStrip.umPerPixel)
        #expect(abs(rms / target - 1) < 0.1, "500T filter \(c): \(rms), Kodak \(target)")
    }
}

/// Kodak's 8 for E100 (E-4000) is read at a visual density of 1.0 including the base, about 0.89 above it, through all three
/// dyes at once: so on a finished slide of a grey card, as the luminance on the light table, where the base is 1.0.
@Test func slideGranularityMatchesTheDataSheet() throws {
    let pipeline = try sharedPipeline.get()
    let slide = try pipeline.render(
        flat(grainStrip.width, grainStrip.height, 0.18),
        options: RenderOptions(stockID: "ektachrome_e100", exposureEV: -0.3, halationScale: 0, grainMode: .crystal)
    ).image
    // Luminance of linear P3.
    let density = (0..<slide.width * slide.height).map { i in
        -log10(0.2290 * Double(slide.pixels[i * 4]) + 0.6917 * Double(slide.pixels[i * 4 + 1]) + 0.0793 * Double(slide.pixels[i * 4 + 2]))
    }
    #expect(abs(mean(density) - 0.89) < 0.05, "density \(mean(density))")
    let rms = rms48(Layer(width: slide.width, height: slide.height, density: density), umPerPixel: grainStrip.umPerPixel)
    #expect(abs(rms / 8 - 1) < 0.15, "E100: \(rms), Kodak 8")
}

/// The render must have the grain its stock file describes, whatever the numbers in it: developed crystals are scattered
/// independently, so a sublayer with n crystals per um2, of which the share p develops, adds (its density)^2 p m / (n A)
/// to the variance of the mean density of an area A, where m = exp(size spread^2) is the mean square of the crystal areas.
/// Squares of 0.19 mm are large enough for how a crystal is spread over pixels not to matter.
@Test func grainFollowsTheCrystalCountOfTheStock() throws {
    let pipeline = try sharedPipeline.get()
    let prepared = try pipeline.prepareStock(options: RenderOptions(stockID: "trix_400"), colorSpace: .linearDisplayP3)
    let grain = prepared.stock.grain
    let span = Double(prepared.rawHD.dMax[0] - prepared.rawHD.dMin[0])
    let (width, height, side) = (1536, 128, 8)
    let area = pow(Double(side) * 36_000 / Double(width), 2)
    for density in [0.3, 1] {
        let developed = FilmStockLibrary.bakeSublayerProbLUT(grain: grain, resolution: 1001)[Int((density / span * 1000).rounded())]
        let variance = (0..<3).reduce(0.0) { sum, s in
            sum + pow(Double(grain.sublayerWeights[s]) * span, 2) * Double(developed[s])
                * exp(pow(Double(grain.sizeSpread), 2)) / (Double(grain.crystalsPerSqUm[s]) * area)
        }
        let layer = try grainLayers(pipeline, "trix_400", density: Float(density), width: width, height: height, mode: .crystal)[0]
        var squares = [Double](repeating: 0, count: width / side * (height / side))
        for (i, d) in layer.density.enumerated() { squares[i / width / side * (width / side) + i % width / side] += d / Double(side * side) }
        let ratio = standardDeviation(squares) / variance.squareRoot()
        #expect(abs(ratio - 1) < 0.1, "at density \(density) the grain is \(ratio) times what the crystal count gives")
    }
}

@Test(arguments: ["trix_400", "vision3_500t", "portra_400"])
func fastGrainIsAsStrongAsCrystalGrain(stock: String) throws {
    for density: Float in [0.1, 1] {
        let crystal = try layerRMS48(stock, density: density, mode: .crystal)
        let fast = try layerRMS48(stock, density: density, mode: .fast)
        for (c, (f, k)) in zip(fast, crystal).enumerated() {
            #expect(abs(f / k - 1) < 0.08, "\(stock) layer \(c) at density \(density): fast \(f), crystal \(k)")
        }
    }
}

/// Grain is rendered in 16 px tiles. Neighbouring pixels must be equally alike across a tile's edge and inside it.
@Test(arguments: [GrainMode.crystal, .fast])
func grainHasNoTileGrid(mode: GrainMode) throws {
    let layers = try grainLayers(sharedPipeline.get(), "liminal_640t", density: 0.3, width: 6000, height: 64, mode: mode)
    for (c, layer) in layers.enumerated() {
        func neighbours(acrossEdge: Bool) -> Double {
            var left: [Double] = [], right: [Double] = []
            for y in 0..<layer.height { for x in 0..<layer.width - 1 where (x % 16 == 15) == acrossEdge {
                left.append(layer.density[y * layer.width + x])
                right.append(layer.density[y * layer.width + x + 1])
            } }
            return correlation(left, right)
        }
        let (across, inside) = (neighbours(acrossEdge: true), neighbours(acrossEdge: false))
        #expect(abs(across - inside) < 0.04, "layer \(c): \(across) across the edge, \(inside) inside")
    }
}

/// Grain must not change how bright the picture is, at any output size. Crystals are counted per film area, so a strip
/// 16 pixels high is quick.
@Test(arguments: [GrainMode.crystal, .fast], [3072, 6144, 8192])
func blackAndWhiteGrainKeepsTheBrightness(mode: GrainMode, width: Int) throws {
    let pipeline = try sharedPipeline.get()
    func brightness(_ mode: GrainMode) throws -> Double {
        let image = try pipeline.render(
            flat(width, 16, 0.72), options: RenderOptions(stockID: "trix_400", halationScale: 0, grainMode: mode)
        ).image
        return mean((0..<width * 16).map { Double(image.pixels[$0 * 4 + 1]) })
    }
    let stops = try log2(brightness(mode) / brightness(.none))
    #expect(abs(stops) < 0.02, "\(mode) at \(width) px: \(stops) EV")
}

/// Nor its colour: averaged over an area in linear light, the picture is that of the film without grain, whatever turns the
/// film into a picture. One strip with four greys, measured away from their borders.
@Test(arguments: ["liminal_640t", "ektachrome_e100", "portra_400", "vision3_500t", "trix_400"], [GrainMode.crystal, .fast])
func grainKeepsBrightnessAndColour(stock: String, mode: GrainMode) throws {
    let pipeline = try sharedPipeline.get()
    let greys: [Float] = [0.05, 0.18, 0.4, 0.72]
    // The scanner's shoulder is hardest to follow; prints have a curve of their own.
    let cases: [(ReadoutMode, [Int], Double)] = [
        (.scanner, [1600, 3072, 6144, 8192], 0.03), (.negative, [6144], 0.05), (.printRA4, [1600, 8192], 0.05), (.print2383, [6144], 0.05)
    ]
    for (readout, widths, tolerance) in cases { for width in widths {
        let film = makeImage(width, 32) { x, _ in SIMD3(repeating: greys[x * 4 / width]) }
        func means(_ mode: GrainMode) throws -> [SIMD3<Double>] {
            let image = try pipeline.render(
                film, options: RenderOptions(stockID: stock, readout: readout, halationScale: 0, grainMode: mode)
            ).image
            return (0..<4).map { band in
                let columns = (band * width / 4 + 32)..<((band + 1) * width / 4 - 32)
                var sum = SIMD3<Double>.zero
                for y in 0..<32 { for x in columns { sum += SIMD3<Double>(pixel(image, x, y)) } }
                return sum / Double(columns.count * 32)
            }
        }
        for (grey, (with, without)) in zip(greys, zip(try means(mode), try means(.none))) {
            for c in 0..<3 {
                let stops = log2(with[c] / without[c])
                #expect(abs(stops) < tolerance, "\(stock) \(readout) \(mode) at \(width) px, grey \(grey), channel \(c): \(stops) EV")
            }
        }
    } }
}

/// The enlarger's blur and flare weaken the grain before the paper sees it.
@Test func blurredPrintKeepsTheBrightness() throws {
    let pipeline = try sharedPipeline.get()
    func brightness(_ mode: GrainMode) throws -> Double {
        let image = try pipeline.render(flat(8192, 64, 0.18), options: RenderOptions(
            stockID: "trix_400", readout: .printRA4, halationScale: 0, enlargerMtfSigmaMm: 0.02, enlargerFlare: 0.03, grainMode: mode
        )).image
        return mean((0..<8192 * 64).map { Double(image.pixels[$0 * 4 + 1]) })
    }
    let stops = try log2(brightness(.crystal) / brightness(.none))
    #expect(abs(stops) < 0.05, "\(stops) EV")
}

/// The same crystals: averaged down to the render's pixels, the microscope's view must match the render there.
@Test(arguments: ["trix_400", "portra_400"], [Float(0.5), 0.2])
func microscopeShowsTheCrystalsOfTheRender(stock: String, at x: Float) throws {
    let pipeline = try sharedPipeline.get()
    // 6 um pixels, so a view 96 um wide is 16 of them, and 32 of its own pixels are one of the render's.
    let film = flat(6000, 32, 0.18)
    let options = RenderOptions(stockID: stock, readout: .negative, halationScale: 0, grainMode: .crystal)
    let render = try pipeline.render(film, options: options).image
    let view = try pipeline.renderMicroscope(film, options: options, centerNormX: x, fovMm: 0.096, outputSize: 512).image
    let left = Int(x * 6000) - 8
    var seen: [Double] = [], rendered: [Double] = []
    for py in 0..<16 { for px in 0..<16 {
        var sum = 0.0
        for v in 0..<32 { for u in 0..<32 { sum += Double(pixel(view, px * 32 + u, py * 32 + v).y) } }
        seen.append(sum / 1024)
        rendered.append(Double(pixel(render, left + px, 8 + py).y))
    } }
    #expect(correlation(seen, rendered) > 0.8, "\(stock) at \(x): \(correlation(seen, rendered))")
}

/// The render must also be as grainy as the microscope's view averaged down to its pixels, whether a pixel is large or small
/// next to a dye cloud.
@Test(arguments: [1600, 6000, 8192]) func crystalGrainIsAsStrongAsInTheMicroscope(width: Int) throws {
    let pipeline = try sharedPipeline.get()
    let film = flat(width, 96, 0.18)
    let options = RenderOptions(stockID: "liminal_640t", readout: .negative, halationScale: 0, grainMode: .crystal)
    let rendered = try pipeline.render(film, options: options).image
    var seen: [Double] = []
    for view in 0..<8 {
        let patch = try pipeline.renderMicroscope(
            film, options: options, centerNormX: 0.1 + 0.1 * Float(view), fovMm: 32 * 36 / Float(width), outputSize: 512
        ).image
        for py in 0..<32 { for px in 0..<32 {
            var sum = 0.0
            for v in 0..<16 { for u in 0..<16 { sum += Double(pixel(patch, px * 16 + u, py * 16 + v).y) } }
            seen.append(log10(sum / 256))
        } }
    }
    let grain = standardDeviation((0..<width * 96).map { log10(Double(rendered.pixels[$0 * 4 + 1])) })
    #expect(abs(grain / standardDeviation(seen) - 1) < 0.05, "render \(grain), microscope \(standardDeviation(seen))")
}

// MARK: - Render session

/// One change per `RenderOptions` field, each on options where it is visible.
private let optionChanges: [(field: String, start: RenderOptions, change: @Sendable (inout RenderOptions) -> Void)] = {
    func on(_ stock: String = "portra_400", _ readout: ReadoutMode = .scanner, grain: GrainMode = .none) -> RenderOptions {
        RenderOptions(stockID: stock, readout: readout, gauge: .halfFrame, grainMode: grain)
    }
    return [
        ("stockID", on(), { $0.stockID = "vision3_500t" }),
        ("readout", on(), { $0.readout = .negative }),
        ("exposureEV", on(), { $0.exposureEV = 1 }),
        ("whiteBalanceKelvin", on(), { $0.whiteBalanceKelvin = 3200 }),
        ("whiteBalanceDuv", on(), { $0.whiteBalanceDuv = 0.02 }),
        ("illuminantPreset", on(), { $0.illuminantPreset = .cieF11 }),
        ("opticalFilter", on(), { $0.opticalFilter = .wratten85 }),
        ("viewingKelvin", on("portra_400", .print2383), { $0.viewingKelvin = 3200 }),
        ("halationScale", on(), { $0.halationScale = 2 }),
        ("halationModel", on("liminal_640t"), { $0.halationModel = .gaussianMultiBounce }),
        ("chiefRayTilt", on("liminal_640t"), { $0.chiefRayTilt = true }),
        ("gauge", on(), { $0.gauge = .mediumFormat120 }),
        ("enableDIR", on(), { $0.enableDIR = false }),
        ("developerExhaustion", on(), { $0.developerExhaustion = 1 }),
        ("shutterSeconds", on(), { $0.shutterSeconds = 30 }),
        ("pushPullStops", on(), { $0.pushPullStops = 1 }),
        ("scannerProfile", on(), { $0.scannerProfile = .adx16 }),
        ("lutInputSpace", on("portra_400", .lut(id: "identity")), { $0.lutInputSpace = .cineonLog }),
        ("callierSpecularity", on("trix_400"), { $0.callierSpecularity = 1 }),
        ("enlargerMtfSigmaMm", on("portra_400", .printRA4), { $0.enlargerMtfSigmaMm = 0.3 }),
        ("enlargerFlare", on("portra_400", .printRA4), { $0.enlargerFlare = 0.05 }),
        ("scanContrast", on(), { $0.scanContrast = 1.3 }),
        ("grainMode", on("trix_400", grain: .fast), { $0.grainMode = .crystal }),
        ("grainScale", on("trix_400", grain: .fast), { $0.grainScale = 2 }),
        ("microDirStrength", on("liminal_640t", grain: .fast), { $0.microDirStrength = 1 }),
        ("seed", on("trix_400", grain: .fast), { $0.seed = 7 })
    ]
}()

/// The app renders through a session that keeps stages whose settings did not change. A setting missing from a cache key
/// leaves the old picture on screen.
@Test func sessionFollowsEveryRenderOption() throws {
    #expect(
        Set(optionChanges.map(\.field)) == Set(Mirror(reflecting: RenderOptions()).children.compactMap(\.label)),
        "every field of RenderOptions needs a change here"
    )
    let pipeline = try sharedPipeline.get()
    var scene = makeImage(192, 32) { x, y in
        if (x / 8) % 6 == 0, y > 8, y < 16 { return SIMD3(12, 10, 6) }
        return (0.02 + 0.6 * Float(x) / 192) * (y < 16 ? SIMD3(1, 1, 1) : SIMD3(1, 0.5, 0.2))
    }
    scene.metadata.focalLengthMm = 20
    let session = try FilmRenderSession(pipeline: pipeline, image: scene)
    for (field, start, change) in optionChanges {
        var changed = start
        change(&changed)
        let before = try session.renderImageAndDisplayTexture(options: start).image
        let after = try session.renderImageAndDisplayTexture(options: changed).image
        let fresh = try pipeline.render(scene, options: changed).image
        #expect(largestDifference(after, fresh) < 1e-4, "\(field): the session shows a stale picture")
        #expect(largestDifference(before, fresh) > 0.002, "\(field): the change is invisible, so this proves nothing")
    }
}

// MARK: - Film formats

@Test func filmGaugesHaveTheRightSize() throws {
    let longEdges: [FilmGauge: Float] = [.halfFrame: 24, .fullFrame35mm: 36, .mediumFormat120: 56, .largeFormat4x5: 120]
    let pipeline = try sharedPipeline.get()
    let prepared = try pipeline.prepareStock(options: RenderOptions(stockID: "trix_400"), colorSpace: .linearDisplayP3)
    for gauge in FilmGauge.allCases {
        let mm = try #require(longEdges[gauge])
        #expect(gauge.longEdgeMm == mm)
        for (w, h) in [(3000, 2000), (2000, 3000)] {
            let film = FilmPipeline.resolveGrainParams(
                prepared: prepared, options: RenderOptions(stockID: "trix_400", gauge: gauge), filmWidth: w, filmHeight: h, isFast: false
            )
            #expect(abs(film.filmWidthUm - mm * Float(w) / 3) < 0.1 && abs(film.filmHeightUm - mm * Float(h) / 3) < 0.1)
        }
    }
}

import Foundation
import Metal
import simd
import Testing
@testable import FilmSimCore

// Reciprocity failure and push/pull, measured on the developed film (net density per layer) and on the finished picture.

private let kodakAddons = AddonLibrary(userAddonsRoot: URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Packs/KodakStarterPack", isDirectory: true))

private let sharedPipeline = Result { try FilmPipeline(context: makeTestContext(), addons: kodakAddons) }

private let allStocks = ["liminal_640t", "portra_400", "vision3_500t", "trix_400", "ektachrome_e100"]
private let stepEV = log10(Float(2))

/// Grey columns; column `x` has the exposure `ev(x)` in stops from middle grey.
private func greys(_ count: Int, _ ev: (Int) -> Float) -> LinearImage {
    var pixels = [Float](repeating: 1, count: count * 16 * 4)
    for y in 0..<16 { for x in 0..<count { for c in 0..<3 { pixels[(y * count + x) * 4 + c] = 0.18 * powf(2, ev(x)) } } }
    return LinearImage(width: count, height: 16, pixels: pixels)
}

/// Net density above the clear base along the middle row, before grain and readout.
private func density(_ image: LinearImage, _ options: RenderOptions, addons: AddonLibrary = kodakAddons) throws -> [SIMD3<Float>] {
    let pipeline = addons === kodakAddons ? try sharedPipeline.get() : try FilmPipeline(context: makeTestContext(), addons: addons)
    let prepared = try pipeline.prepareStock(options: options, colorSpace: image.colorSpace)
    let film = try pipeline.runMacroDensity(
        inputTex: pipeline.uploadInputTexture(from: image), colorSpace: image.colorSpace, prepared: prepared, options: options
    ).texture
    let rowBytes = image.width * MemoryLayout<SIMD4<Float16>>.stride
    let buffer = try #require(pipeline.context.device.makeBuffer(length: rowBytes, options: .storageModeShared))
    let commands = try #require(pipeline.context.commandQueue.makeCommandBuffer())
    let blit = try #require(commands.makeBlitCommandEncoder())
    blit.copy(
        from: film, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: image.height / 2, z: 0),
        sourceSize: MTLSize(width: image.width, height: 1, depth: 1),
        to: buffer, destinationOffset: 0, destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes
    )
    blit.endEncoding()
    commands.commit()
    commands.waitUntilCompleted()
    let row = buffer.contents().bindMemory(to: SIMD4<Float16>.self, capacity: image.width)
    return (0..<image.width).map { SIMD3(Float(row[$0].x), Float(row[$0].y), Float(row[$0].z)) }
}

private func film(_ stock: String, shutter: Float? = nil, push: Float = 0, dir: Bool = true) -> RenderOptions {
    RenderOptions(
        stockID: stock, halationScale: 0, gauge: .largeFormat4x5, enableDIR: dir, shutterSeconds: shutter,
        pushPullStops: push, grainMode: .none
    )
}

// MARK: - Reciprocity

/// Extra stops a grey card needs at a shutter time, per layer. `nil`: the sheet lists nothing, so only "none" is checked elsewhere.
private let kodakAdvice: [(stock: String, shutter: Float, stops: SIMD3<Float>)] = {
    var rows: [(String, Float, SIMD3<Float>)] = []
    // F-4017: the lens-aperture column.
    for (t, s) in [(1e-5, 1), (1e-4, 0.5), (1e-3, 0), (0.01, 0), (0.1, 0), (1, 1), (10, 2), (100, 3)] as [(Float, Float)] {
        rows.append(("trix_400", t, SIMD3(repeating: s)))
    }
    // E-4050
    for t in [1e-4, 0.01, 1] as [Float] { rows.append(("portra_400", t, .zero)) }
    // E-4000: CC10R at 120 s holds green and blue back by 0.10 D, so red has lost that much more.
    for t in [1e-4, 0.01, 1, 10] as [Float] { rows.append(("ektachrome_e100", t, .zero)) }
    rows.append(("ektachrome_e100", 120, SIMD3(0.1 / stepEV, 0, 0)))
    // H-1-5219t: +1 stop through CC10R at 10 s.
    for stock in ["vision3_500t", "liminal_640t"] {
        for t in [1e-3, 0.01, 1] as [Float] { rows.append((stock, t, .zero)) }
        rows.append((stock, 10, SIMD3(1, 1 - 0.1 / stepEV, 1 - 0.1 / stepEV)))
    }
    return rows
}()

@Test func longAndShortExposuresNeedWhatKodakAdvises() throws {
    let count = 1024
    let ramp = greys(count) { -0.5 + 4.5 * Float($0) / Float(count - 1) }
    let grey = greys(64) { _ in 0 }
    for (stock, shutter, target) in kodakAdvice {
        // Without DIR couplers a layer's density depends on its own exposure alone.
        let normal = try density(grey, film(stock, shutter: 1 / 125, dir: false))[32]
        let exposed = try density(ramp, film(stock, shutter: shutter, dir: false))
        for c in 0..<(stock == "trix_400" ? 1 : 3) {
            let rising = exposed[count - 1][c] > exposed[0][c]
            let above = try #require((1..<count).first { rising ? exposed[$0][c] >= normal[c] : exposed[$0][c] <= normal[c] })
            let (d0, d1) = (exposed[above - 1][c], exposed[above][c])
            let needed = -0.5 + 4.5 * (Float(above - 1) + (normal[c] - d0) / (d1 - d0)) / Float(count - 1)
            #expect(abs(needed - target[c]) < (target[c] == 0 ? 0.02 : 0.1), "\(stock) at \(shutter) s, layer \(c): \(needed) stops, Kodak \(target[c])")
        }
    }
}

/// The advice for Tri-X must also hold in the finished picture, with DIR couplers on.
@Test func aCompensatedLongExposureOnTriXLooksNormal() throws {
    let pipeline = try sharedPipeline.get()
    func grey(_ ev: Float, _ shutter: Float) throws -> Float {
        var options = film("trix_400", shutter: shutter)
        options.exposureEV = ev
        return try pipeline.render(greys(64) { _ in 0 }, options: options).image.pixels[(8 * 64 + 32) * 4 + 1]
    }
    let normal = try grey(0, 1 / 125)
    for (shutter, ev) in [(1, 1), (10, 2), (100, 3)] as [(Float, Float)] {
        let out = try grey(ev, shutter)
        #expect(abs(log2(out / normal)) < 0.1, "\(shutter) s at \(ev) EV: \(out) instead of \(normal)")
    }
}

@Test(arguments: allStocks) func ordinaryShutterSpeedsChangeNothing(stock: String) throws {
    let pipeline = try sharedPipeline.get()
    let image = greys(64) { Float($0) / 6 - 6 }
    let plain = try pipeline.render(image, options: film(stock)).image.pixels
    for shutter in [1 / 1000, 1 / 125, 1 / 10] as [Float] {
        #expect(try pipeline.render(image, options: film(stock, shutter: shutter)).image.pixels == plain, "\(stock) at \(shutter) s")
    }
}

/// Stocks from other add-ons get the values of the sheet for their kind of film.
@Test func defaultsByKindFollowTheKodakStocks() throws {
    for id in allStocks {
        let own = try kodakAddons.stock(id: id)
        var bare = own
        bare.reciprocity = nil
        let encode = JSONEncoder()
        encode.outputFormatting = .sortedKeys
        #expect(own.reciprocity != nil)
        #expect(try encode.encode(own.resolvedReciprocity) == encode.encode(bare.resolvedReciprocity), "\(id)")
    }
}

// MARK: - Push and pull

/// Unexposed film, a grey card, and film exposed past the end of every curve.
private let ends = greys(96) { $0 < 32 ? -30 : ($0 < 64 ? 0 : 14) }

@Test(arguments: allStocks) func pushedAndPulledCurvesAreRightAtBothEnds(stock: String) throws {
    let profile = try kodakAddons.stock(id: stock)
    let slide = profile.kind == .colorReversal
    let bw = profile.kind == .bwNegative
    let normal = try density(ends, film(stock))
    let (clear, dense) = slide ? (80, 16) : (16, 80)
    for push in [-2, -1, 1, 2, 3] as [Float] {
        let fogScale = push > 0 && !slide ? (bw ? 0.025 : 0.018) * (powf(1.35, push) - 1) : 0
        let fog = bw ? SIMD3(fogScale, 0, 0) : fogScale * SIMD3(1, 0.85, 1.15)
        let gamma = 1 + (bw ? 0.18 : slide ? 0.12 : 0.14) * push
        let top = slide ? min(1, 1 - 0.035 * push) : (push > 0 ? gamma / (1 + (gamma - 1) * 0.45) : gamma)
        for dir in [true, false] {
            let pushed = try density(ends, film(stock, push: push, dir: dir))
            for c in 0..<(bw ? 1 : 3) {
                #expect(abs(pushed[clear][c] - fog[c]) < 0.001, "\(stock) \(push), DIR \(dir), layer \(c): clear end \(pushed[clear][c]), fog \(fog[c])")
                #expect(abs(pushed[dense][c] / normal[dense][c] - top) < 0.005, "\(stock) \(push), DIR \(dir), layer \(c): dense end")
            }
        }
    }
}

/// DIR couplers are balanced so that they leave flat grey alone. That must hold for a pushed curve all the way down its toe.
@Test(arguments: allStocks) func dirLeavesPushedGreysAlone(stock: String) throws {
    let scale = greys(1024) { -10 + Float($0) / 64 }
    for push in [-2, 0, 1, 3] as [Float] {
        let with = try density(scale, film(stock, push: push))
        let without = try density(scale, film(stock, push: push, dir: false))
        var worst: Float = 0
        for (a, b) in zip(with, without) { worst = max(worst, simd_reduce_max(simd_abs(a - b))) }
        #expect(worst < 0.012, "\(stock) pushed \(push): \(worst) D")
    }
}

/// A push lifts the blacks of a scan and a print by its fog; the grey card stays where the curve alone puts it.
@Test func pushFogShowsInTheBlacksAndNotOnTheGreyCard() throws {
    let pipeline = try sharedPipeline.get()
    for stock in ["trix_400", "portra_400"] {
        let normal = try pipeline.render(ends, options: film(stock)).image
        let pushed = try pipeline.render(ends, options: film(stock, push: 3)).image
        let unexposed = (8 * 96 + 16) * 4 + 1
        let black = normal.pixels[unexposed]
        let blackPushed = pushed.pixels[unexposed]
        #expect(blackPushed > black * 1.05, "\(stock): black \(black), pushed \(blackPushed)")

        let profile = try kodakAddons.stock(id: stock)
        let prepared = try pipeline.prepareStock(options: film(stock), colorSpace: .linearDisplayP3)
        let curve = FilmStockLibrary.applyPushPullKinetics(normalAnalyticalHD: prepared.rawHD, stock: profile, pushPullStops: 3)
        let k: Float = profile.kind == .bwNegative ? 0.18 : 0.14
        for c in 0..<(profile.kind == .bwNegative ? 1 : 3) {
            let d0 = prepared.rawHD.sample(channel: c, logE: profile.midGrayLogE + 0.66) - prepared.rawHD.dMin[c]
            let span = prepared.rawHD.dMax[c] - prepared.rawHD.dMin[c]
            let gain: Float = 3 * k
            let alone: Float = d0 * (1 + gain) / (1 + gain * d0 / span * 0.45)
            let grey: Float = curve.sample(channel: c, logE: profile.midGrayLogE) - curve.dMin[c]
            #expect(abs(grey - alone) < 0.001, "\(stock) layer \(c): \(grey), without fog \(alone)")
        }
    }
}

/// Curves measured at several development times: each keeps its own range and its fog above the normal film's base.
@Test(arguments: ["portra_400", "trix_400"]) func measuredPushCurvesKeepTheirRangeAndFog(stock: String) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("latent-push-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir.appendingPathComponent("Stocks"), withIntermediateDirectories: true)
    var profile = try kodakAddons.stock(id: stock)
    profile.id = "measured"
    let fog: Float = 0.1
    // The whole curve a stop faster and denser by an even fog.
    profile.pushPullCurves = [PushPullCurve(
        stops: 2, hdLogE: profile.hdLogE.map { $0.map { $0 - 0.6 } }, hdDensity: profile.hdDensity.map { $0.map { $0 + fog } }
    )]
    try JSONEncoder().encode(profile).write(to: dir.appendingPathComponent("Stocks/measured.latentstock"))
    let addons = AddonLibrary(userAddonsRoot: dir)

    let pipeline = try FilmPipeline(context: makeTestContext(), addons: addons)
    let normal = try pipeline.prepareStock(options: film("measured"), colorSpace: .linearDisplayP3).rawHD
    let pushed = try pipeline.prepareStock(options: film("measured", push: 2), colorSpace: .linearDisplayP3).rawHD
    #expect(abs(pushed.minLogE - (normal.minLogE - 0.6)) < 1e-4)
    for dirOn in [true, false] {
        let half = try density(ends, film("measured", push: 1, dir: dirOn), addons: addons)[16]
        let whole = try density(ends, film("measured", push: 2, dir: dirOn), addons: addons)[16]
        #expect(whole.x > 0.05 && abs(half.x - whole.x / 2) < 0.002, "\(stock) DIR \(dirOn): fog \(half) at +1, \(whole) at +2")
        if stock == "trix_400" { #expect(abs(whole.x - fog) < 0.001) }
    }
}

/// At normal development the clear base is the lowest value of both tables, so nothing changes there.
@Test(arguments: allStocks) func normalDevelopmentHasNoFog(stock: String) throws {
    let prepared = try sharedPipeline.get().prepareStock(options: film(stock), colorSpace: .linearDisplayP3)
    for table in [prepared.rawHD, prepared.precompHD] {
        for c in 0..<3 {
            let row = table.values[c * table.resolution..<(c + 1) * table.resolution]
            #expect(row.min() == table.dMin[c], "\(stock) layer \(c)")
        }
    }
}

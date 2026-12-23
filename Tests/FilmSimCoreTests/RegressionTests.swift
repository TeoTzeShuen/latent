import Foundation
import Metal
import simd
import Testing
@testable import FilmSimCore

private func makeTempDir(_ name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("latent-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// Pipeline that also knows the starter pack's stocks.
private func makePipeline() throws -> FilmPipeline {
    let pack = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Packs/KodakStarterPack", isDirectory: true)
    return try FilmPipeline(context: makeTestContext(), addons: AddonLibrary(userAddonsRoot: pack))
}

private func makeGray(width: Int, height: Int) -> LinearImage {
    LinearImage(width: width, height: height, pixels: (0..<width * height * 4).map { $0 % 4 == 3 ? 1 : 0.18 })
}

// MARK: - Bracket merge

/// 80% bright window, 20% shadow: at +2 EV only the shadow is left below clipping.
@Test(arguments: [1, 2, 3], [true, false])
func bracketMergeFindsTheMiddleExposureOfAMostlyClippedSet(ev: Int, withEXIF: Bool) throws {
    let (w, h) = (128, 64)
    func scene(_ x: Int, _ y: Int) -> Float {
        let ripple = 1 + 0.4 * Float(x % 16) / 16
        return (y < h / 5 ? 0.06 : 0.55) * ripple
    }
    func bracket(_ stops: Int) -> LinearImage {
        let gain = powf(2, Float(stops))
        var px = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h { for x in 0..<w { for c in 0..<3 { px[(y * w + x) * 4 + c] = min(1, scene(x, y) * gain) } } }
        var metadata = RawImageMetadata()
        if withEXIF {
            metadata.shutterSeconds = 0.01 * gain
            metadata.aperture = 4
            metadata.iso = 100
        }
        return LinearImage(width: w, height: h, pixels: px, metadata: metadata)
    }
    let set = [bracket(-ev), bracket(0), bracket(ev)]
    for order in [[0, 1, 2], [2, 1, 0], [1, 2, 0], [2, 0, 1], [0, 2, 1], [1, 0, 2]] {
        let merged = try RawLoader.mergeExposureBrackets(images: order.map { set[$0] })
        var worst: Float = 0
        for y in 0..<h { for x in 0..<w { worst = max(worst, abs(merged.pixels[(y * w + x) * 4] / scene(x, y) - 1)) } }
        #expect(worst < 0.02, "±\(ev) EV in order \(order): off by a factor of up to \(1 + worst)")
    }
}

// MARK: - 3D cutaway

@Test func cutawayAboveTheCapThinsEveryLayerAlike() throws {
    let session = try FilmRenderSession(pipeline: makePipeline(), image: makeGray(width: 256, height: 256))
    /// Instances per channel and sublayer (9 numbers), and the developed ones among them.
    func counts(_ data: Microscope3DData) -> (perLayer: [Double], developed: Double) {
        let all = data.instanceBuffer.contents().bindMemory(to: Crystal3DInstance.self, capacity: data.instanceBuffer.length / MemoryLayout<Crystal3DInstance>.stride)
        var perLayer = [Double](repeating: 0, count: 9)
        var developed = 0.0
        let back = data.undevelopedInstanceStart
        for i in Array(0..<data.developedInstanceCount) + Array(back..<back + data.undevelopedInstanceCount) {
            perLayer[Int(all[i].channel) * 3 + Int(all[i].sublayer)] += 1
            developed += Double(all[i].developed)
        }
        return (perLayer, developed)
    }
    let options = RenderOptions(stockID: "portra_400", seed: 42)
    let whole = try session.extractMicroscope3D(options: options, fovUm: 60, maxInstances: 1_000_000)
    let capped = try session.extractMicroscope3D(options: options, fovUm: 60, maxInstances: 60_000)
    #expect(!whole.wasCapped && whole.instanceCount == Int(whole.totalCrystalsInPatch))
    #expect(capped.wasCapped && capped.instanceCount <= 60_000 && capped.instanceCount > 58_000)
    // The physical counts don't depend on how many are drawn.
    #expect(capped.totalCrystalsInPatch == whole.totalCrystalsInPatch)
    #expect(capped.developedCrystalsInPatch == whole.developedCrystalsInPatch)

    let (a, b) = (counts(whole), counts(capped))
    let share = Double(capped.instanceCount) / Double(whole.instanceCount)
    for i in 0..<9 {
        #expect(abs(b.perLayer[i] / (a.perLayer[i] * share) - 1) < 0.08, "layer \(i / 3), sublayer \(i % 3): \(b.perLayer[i]) of \(a.perLayer[i])")
    }
    #expect(abs(b.developed / (a.developed * share) - 1) < 0.05)

    let again = counts(try session.extractMicroscope3D(options: options, fovUm: 60, maxInstances: 60_000))
    #expect(again.perLayer == b.perLayer && again.developed == b.developed)
}

// MARK: - Grain Microscope without grain

@Test func microscopeAtGrainScaleZeroShowsTheGrainlessDensity() throws {
    let pipeline = try makePipeline()
    let gray = makeGray(width: 256, height: 256)
    for stock in ["portra_400", "trix_400"] {
        let plain = try pipeline.render(gray, options: RenderOptions(stockID: stock, halationScale: 0, grainMode: .none)).image
        let (view, metrics) = try pipeline.renderMicroscope(
            gray, options: RenderOptions(stockID: stock, halationScale: 0, grainScale: 0), fovMm: 0.2, outputSize: 64
        )
        #expect(metrics.simulatedCrystals == 0 && metrics.commandBufferCount == 3)
        let middle = (128 * 256 + 128) * 4
        var worst: Float = 0
        for i in 0..<64 * 64 { for c in 0..<3 { worst = max(worst, abs(view.pixels[i * 4 + c] - plain.pixels[middle + c])) } }
        #expect(worst < 1e-3, "\(stock): \(worst)")
    }
    let (_, grainy) = try pipeline.renderMicroscope(gray, options: RenderOptions(stockID: "trix_400"), fovMm: 0.1, outputSize: 32)
    #expect(grainy.simulatedCrystals > 0)
}

// MARK: - Tint

private func chromaticity(_ spectrum: [Float]) -> SIMD2<Double> {
    let w = Spectral.whitePointXYZ(spectrum: spectrum)
    let (x, y, z) = (Double(w.x), Double(w.y), Double(w.z))
    let d = x + 15 * y + 3 * z
    return SIMD2(4 * x / d, 6 * y / d)
}

@Test(arguments: [2800, 3900, 4100, 4250, 4400, 5000, 5500, 6500, 8000, 10000] as [Float])
func tintIsContinuousAtZeroAndCountsFromTheUntintedLight(kelvin: Float) throws {
    let base = Spectral.illuminantSpectrum(kelvin: kelvin)
    #expect(Spectral.illuminantSpectrum(kelvin: kelvin, tint: nil) == base)
    #expect(Spectral.illuminantSpectrum(kelvin: kelvin, tint: 0) == base)
    let origin = chromaticity(base)
    let green = chromaticity(Spectral.illuminantSpectrum(kelvin: kelvin, tint: 0.01)) - origin
    let direction = green / simd_length(green)
    #expect(direction.y > 0)  // up in CIE 1960 is green
    // Every step moves the light by its own size in the same direction, through 0.
    for step in stride(from: -0.015, through: 0.015, by: 0.0005) {
        let moved = chromaticity(Spectral.illuminantSpectrum(kelvin: kelvin, tint: Float(step))) - origin
        #expect(simd_length(moved - step * direction) < 2e-5, "tint \(step) moved the light by \(moved)")
    }
}

@Test func aMeasuredDuvGivesTheSameLightAsATint() throws {
    for kelvin in [2600, 3200, 4414, 5003, 5600, 6500, 9500] as [Float] {
        for duv in [-0.03, -0.015, -0.002, 0, 0.0032, 0.015, 0.03] as [Float] {
            let measured = chromaticity(Spectral.illuminantSpectrum(kelvin: kelvin, duv: duv))
            let tinted = chromaticity(Spectral.illuminantSpectrum(kelvin: kelvin, tint: Spectral.tint(forDuv: duv, kelvin: kelvin)))
            #expect(simd_length(measured - tinted) < 1e-4, "\(kelvin) K, \(duv): \(simd_length(measured - tinted))")
        }
    }
}

// MARK: - Catalog backup

private func catalog(named name: String) -> LatentCatalog {
    LatentCatalog(frames: [CatalogFrame(
        name: name, file: CatalogFileRef(path: "/tmp/\(name)", bookmark: nil), addedAt: Date(timeIntervalSince1970: 1_800_000_000)
    )])
}

@Test func missingCatalogIsRestoredFromItsBackup() throws {
    let dir = try makeTempDir("catalog")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    let saved = catalog(named: "a.dng")
    try store.save(saved)
    _ = store.load()  // writes the backup
    try FileManager.default.removeItem(at: store.catalogURL)
    // An old catalog next to it must not win.
    try JSONEncoder().encode(["schemaVersion": 1]).write(to: store.legacyCatalogURL)

    let result = store.load()
    #expect(result.catalog == saved)
    #expect(result.warning?.contains("restored from backup") == true)
    #expect(!result.isReadOnly)
}

@Test func backupFromANewerLatentIsReadOnly() throws {
    let dir = try makeTempDir("catalog")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    var newer = catalog(named: "a.dng")
    newer.schemaVersion = LatentCatalog.currentSchemaVersion + 1
    try store.save(newer)
    try FileManager.default.moveItem(at: store.catalogURL, to: store.backupURL)
    let missing = store.load()
    #expect(missing.isReadOnly && missing.catalog.frames.count == 1)

    try Data("damaged".utf8).write(to: store.catalogURL)
    let damaged = store.load()
    #expect(damaged.isReadOnly && damaged.catalog.frames.count == 1)
}

@Test func unreadableBackupFallsThroughToTheOldCatalog() throws {
    let dir = try makeTempDir("catalog")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    var old = catalog(named: "old.dng")
    old.schemaVersion = 1
    try store.save(old)
    try FileManager.default.moveItem(at: store.catalogURL, to: store.legacyCatalogURL)
    try Data("damaged".utf8).write(to: store.backupURL)

    let result = store.load()
    #expect(result.catalog.frames.map(\.name) == ["old.dng"])
    #expect(result.warning == nil)
}

// MARK: - Add-on import

@Test func reimportingAnInstalledAddonThroughALinkKeepsIt() throws {
    let fm = FileManager.default
    let dir = try makeTempDir("addons")
    defer { try? fm.removeItem(at: dir) }
    let real = dir.appendingPathComponent("real", isDirectory: true)
    let link = dir.appendingPathComponent("link", isDirectory: true)
    try fm.createDirectory(at: real, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: link, withDestinationURL: real)

    let installed = try AddonLibrary(userAddonsRoot: real).saveRecipe(DarkroomRecipe(id: "mine", name: "Mine", stockID: "liminal_640t"))
    let before = try Data(contentsOf: installed)
    let linked = AddonLibrary(userAddonsRoot: link)
    _ = try linked.importAddon(from: installed)
    #expect(try Data(contentsOf: installed) == before)
    _ = try AddonLibrary(userAddonsRoot: real).importAddon(from: linked.recipesDirectory.appendingPathComponent(installed.lastPathComponent))
    #expect(try Data(contentsOf: installed) == before)
}

@Test func addonImportReplacesTheInstalledFileAndLeavesNothingElse() throws {
    let fm = FileManager.default
    let dir = try makeTempDir("addons")
    defer { try? fm.removeItem(at: dir) }
    let addons = AddonLibrary(userAddonsRoot: dir.appendingPathComponent("root", isDirectory: true))
    let installed = try addons.saveRecipe(DarkroomRecipe(id: "mine", name: "Old", stockID: "liminal_640t"))
    let update = dir.appendingPathComponent("update.latentrecipe")
    try JSONEncoder().encode(DarkroomRecipe(id: "mine", name: "New", stockID: "liminal_640t")).write(to: update)

    _ = try addons.importAddon(from: update)
    #expect(try JSONDecoder().decode(DarkroomRecipe.self, from: Data(contentsOf: installed)).name == "New")
    #expect(try fm.contentsOfDirectory(atPath: addons.recipesDirectory.path) == [installed.lastPathComponent])
}

// MARK: - Crop on the CPU

@Test func untiltedCropsOnTheCPUEqualTheGPUBitForBit() throws {
    let pipeline = try makePipeline()
    let (w, h) = (93, 61)
    let pixels = (0..<w * h * 4).map { i in i % 4 == 3 ? 1 : Float(i) * 0.37 - 900 }
    let image = LinearImage(width: w, height: h, pixels: pixels)
    let texture = try pipeline.uploadInputTexture(from: image)
    let box = FrameCrop.Rect(centerX: 0.4, centerY: 0.6, width: 0.5, height: 0.31)
    for turns in 0...3 {
        for rect in [nil, box] {
            let crop = FrameCrop(quarterTurns: turns, rect: rect, ratio: rect == nil ? .original : .free)
            let gpu = try pipeline.cropped(texture, crop: crop)
            let cpu = try pipeline.cropped(image, crop: crop)
            #expect(cpu.width == gpu.width && cpu.height == gpu.height)
            #expect(cpu.pixels == pipeline.readback(gpu, width: gpu.width, height: gpu.height), "\(turns) turns, box \(rect != nil)")
        }
    }
}

// MARK: - Micro-DIR

@Test(arguments: [GrainMode.crystal, .fast]) func microDIRLeavesNoTileGrid(mode: GrainMode) throws {
    let (width, height) = (4096, 256) // a strip: the cost follows the film area
    let out = try makePipeline().render(
        makeGray(width: width, height: height),
        options: RenderOptions(stockID: "portra_400", halationScale: 0, grainMode: mode, microDirStrength: 1, seed: 42)
    ).image
    func green(_ x: Int, _ y: Int) -> Double { Double(out.pixels[(y * width + x) * 4 + 1]) }
    var mean = 0.0
    for y in 0..<height { for x in 0..<width { mean += green(x, y) } }
    mean /= Double(width * height)
    // By column within the 16 px tile: variance, and covariance with the next column.
    var variance = [Double](repeating: 0, count: 16), next = variance
    for y in 0..<height {
        for x in 16..<(width - 16) {
            let v = green(x, y) - mean
            variance[x % 16] += v * v
            next[x % 16] += v * (green(x + 1, y) - mean)
        }
    }
    let inner = variance[2...13].reduce(0, +) / 12
    #expect(abs(variance[0] / inner - 1) < 0.05 && abs(variance[15] / inner - 1) < 0.05)
    let innerNext = next[2...12].reduce(0, +) / 11 / inner
    #expect(innerNext > 0.15)
    #expect(abs(next[15] / inner - innerNext) < 0.04, "across the edge \(next[15] / inner), inside \(innerNext)")
}

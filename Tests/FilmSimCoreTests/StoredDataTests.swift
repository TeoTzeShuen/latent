import Foundation
import SQLite3
import Testing
@testable import FilmSimCore

// Data the app stores or reads from elsewhere: Lightroom catalogs, XMP, the catalog folder and add-ons.

private func tempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("latent-stored-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// MARK: - Lightroom left open (H11)

/// A Lightroom catalog that stays open for writing, with IMG_1 unmarked in the main file.
private final class OpenLightroom {
    let url: URL
    private var db: OpaquePointer?

    init(_ url: URL) throws {
        self.url = url
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        run("""
            PRAGMA journal_mode = WAL;
            CREATE TABLE AgLibraryRootFolder (id_local INTEGER, absolutePath);
            CREATE TABLE AgLibraryFolder (id_local INTEGER, pathFromRoot, rootFolder INTEGER);
            CREATE TABLE AgLibraryFile (id_local INTEGER, baseName, extension, folder INTEGER);
            CREATE TABLE Adobe_images (id_local INTEGER, rootFile INTEGER, pick, rating, masterImage INTEGER);
            INSERT INTO AgLibraryRootFolder VALUES (1, '/Photos/');
            INSERT INTO AgLibraryFolder VALUES (1, '', 1);
            INSERT INTO AgLibraryFile VALUES (1, 'IMG_1', 'DNG', 1);
            INSERT INTO Adobe_images VALUES (1, 1, 0, NULL, NULL);
            PRAGMA wal_checkpoint(TRUNCATE);
            PRAGMA wal_autocheckpoint = 0;
            """)
    }

    func run(_ sql: String) { #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }

    func pickAndAddPhoto() {
        run("""
            UPDATE Adobe_images SET pick = 1, rating = 5 WHERE id_local = 1;
            INSERT INTO AgLibraryFile VALUES (2, 'IMG_2', 'DNG', 1);
            INSERT INTO Adobe_images VALUES (2, 2, -1, 3, NULL);
            """)
    }

    deinit { sqlite3_close(db) }
}

@Test func marksMadeWhileLightroomIsOpenAreRead() throws {
    let fm = FileManager.default
    let dir = try tempDir()
    defer { try? fm.removeItem(at: dir) }
    let lightroom = try OpenLightroom(dir.appendingPathComponent("My trip 100% #1.lrcat"))
    lightroom.pickAndAddPhoto()

    func contents() throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: fm.contentsOfDirectory(atPath: dir.path).map {
            ($0, try Data(contentsOf: dir.appendingPathComponent($0)))
        })
    }
    let before = try contents()
    let marks = try LightroomCatalog.readMarks(lightroom.url)
    #expect(marks["/photos/img_1.dng"] == PhotoMarks(flag: .pick, rating: 5))
    #expect(marks["/photos/img_2.dng"] == PhotoMarks(flag: .reject, rating: 3))
    #expect(try contents() == before)
    // Lightroom can still write.
    lightroom.run("UPDATE Adobe_images SET rating = 1 WHERE id_local = 1; PRAGMA wal_checkpoint(TRUNCATE);")
    #expect(try LightroomCatalog.readMarks(lightroom.url)["/photos/img_1.dng"]?.rating == 1)
}

@Test func aCheckpointWhileCopyingIsNoticed() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let lightroom = try OpenLightroom(dir.appendingPathComponent("a.lrcat"))
    lightroom.pickAndAddPhoto()
    let copy = dir.appendingPathComponent("copy.db")
    var copies = 0
    try LightroomCatalog.copyWithWAL(lightroom.url, to: copy) {
        copies += 1
        // New frames at the end don't matter; a checkpoint and a restarted -wal do.
        if copies == 1 { lightroom.run("PRAGMA wal_checkpoint(TRUNCATE); UPDATE Adobe_images SET rating = 2 WHERE id_local = 1;") }
        if copies == 2 { lightroom.run("UPDATE Adobe_images SET rating = 4 WHERE id_local = 1;") }
    }
    #expect(copies == 2)
    #expect(try LightroomCatalog.readMarks(copy)["/photos/img_1.dng"] == PhotoMarks(flag: .pick, rating: 2))

    // A catalog that never stands still is left out, not misread.
    #expect(throws: LightroomCatalog.ReadError.self) {
        try LightroomCatalog.copyWithWAL(lightroom.url, to: copy) { lightroom.run("UPDATE Adobe_images SET rating = random(); PRAGMA wal_checkpoint(TRUNCATE);") }
    }
}

@Test func anOpenCatalogCountsAsChangedWhenItsWALDid() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let lightroom = try OpenLightroom(dir.appendingPathComponent("a.lrcat"))
    lightroom.pickAndAddPhoto()
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: lightroom.url.path)
    #expect(LightroomCatalog.lastChanged(lightroom.url).timeIntervalSinceNow > -60)
}

@Test func leftoverScratchFoldersOfCrashedRunsAreDeleted() throws {
    let fm = FileManager.default
    let dir = try tempDir()
    defer { try? fm.removeItem(at: dir) }
    let ended = Process()
    ended.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try ended.run()
    ended.waitUntilExit()
    for name in ["Copy-\(ended.processIdentifier)-x", "Copy-1-x", "Copy-notes", "Other-\(ended.processIdentifier)-x"] {
        try fm.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    let mine = try ScratchFolder.make("Copy", in: dir)
    let second = try ScratchFolder.make("Copy", in: dir)
    #expect(try Set(fm.contentsOfDirectory(atPath: dir.path))
        == [mine.lastPathComponent, second.lastPathComponent, "Copy-1-x", "Copy-notes", "Other-\(ended.processIdentifier)-x"])
}

// MARK: - The catalog folder (M23, M24)

/// Another process that holds the catalog, as a second running copy of Latent would.
private func holdFromAnotherProcess(_ dir: URL, seconds: Double = 60) throws -> Process? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
    process.arguments = ["-e", "sysopen(F, $ARGV[0], 0) && flock(F, 6) or exit; $| = 1; print 'x'; select(undef, undef, undef, $ARGV[1])", dir.path, "\(seconds)"]
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    // It prints a letter once it has the folder, or ends.
    return try output.fileHandleForReading.read(upToCount: 1)?.count == 1 ? process : nil
}

@Test func onlyOneProcessReservesTheCatalog() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    let other = try #require(try holdFromAnotherProcess(dir))
    #expect(!store.reserve(patience: 0.1))
    // A crash gives it back.
    kill(other.processIdentifier, SIGKILL)
    other.waitUntilExit()
    #expect(store.reserve(patience: 0.1))
    #expect(store.reserve(patience: 0))
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    // Now the other process doesn't get it.
    #expect(try holdFromAnotherProcess(dir) == nil)
}

@Test func aCopyThatIsStillQuittingIsWaitedFor() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    _ = try #require(try holdFromAnotherProcess(dir, seconds: 0.5))
    #expect(CatalogStore(directory: dir).reserve(patience: 20))
}

@Test func readingACatalogInUseChangesNothingOnDisk() throws {
    let fm = FileManager.default
    let dir = try tempDir()
    defer { try? fm.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    let frame = CatalogFrame(name: "a", file: CatalogFileRef(path: "/a.dng", bookmark: nil))
    try store.save(LatentCatalog(frames: [frame]))
    let result = store.loadReadOnly()
    #expect(result.isReadOnly && result.catalog.frames.map(\.id) == [frame.id])
    #expect(result.warning?.contains("Another copy of Latent") == true)
    #expect(!store.canPrune(after: result))

    try Data("broken".utf8).write(to: store.catalogURL)
    #expect(store.loadReadOnly().catalog.frames.isEmpty)
    #expect(try fm.contentsOfDirectory(atPath: dir.path) == [store.catalogURL.lastPathComponent])
}

@Test func thumbnailsArePrunedOnlyAfterACompleteLoad() throws {
    let fm = FileManager.default
    let dir = try tempDir()
    defer { try? fm.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    #expect(!store.canPrune(after: store.load()))
    try store.save(.empty)
    #expect(store.canPrune(after: store.load()))

    try Data("{\"schemaVersion\": 99}".utf8).write(to: store.catalogURL)
    #expect(!store.canPrune(after: store.load()))

    try fm.removeItem(at: store.backupURL)
    try Data("broken".utf8).write(to: store.catalogURL)
    #expect(!store.canPrune(after: store.load()))
    // The empty catalog is saved; the next launch reads it without a warning, but the damaged one can still be recovered.
    try store.save(.empty)
    let next = store.load()
    #expect(next.warning == nil && !store.canPrune(after: next))
}

// MARK: - Malformed ratings (M26)

@Test(arguments: ["nan", "inf", "-inf", "1e300"]) func malformedXMPRatingIsNoRating(_ rating: String) async throws {
    await #expect(processExitsWith: .success) { [rating] in
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let xmp = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="\(rating)"/></rdf:RDF></x:xmpmeta>
            """
        try Data(xmp.utf8).write(to: dir.appendingPathComponent("a.xmp"))
        #expect(PhotoMetadata.read(dir.appendingPathComponent("a.dng")).marks.rating == 0)
    }
}

@Test func malformedLightroomRatingIsNoRating() async throws {
    await #expect(processExitsWith: .success) {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lightroom = try OpenLightroom(dir.appendingPathComponent("a.lrcat"))
        // 9e999 is infinity in SQL.
        for rating in ["1e300", "9e999", "-9e999", "'nan'"] {
            lightroom.run("UPDATE Adobe_images SET rating = \(rating), pick = 1; PRAGMA wal_checkpoint(TRUNCATE);")
            #expect(try LightroomCatalog.readMarks(lightroom.url)["/photos/img_1.dng"] == PhotoMarks(flag: .pick))
        }
    }
}

// MARK: - Limits for stocks and papers (M27)

/// Changes that would make a buffer, a blur or a loop far too large.
private let oversized: [(name: String, change: @Sendable (inout FilmStockProfile) -> Void)] = [
    ("mtfCoreSigmaMm", { $0.optics.mtfCoreSigmaMm = 1e20 }),
    ("mtfCoreSigmaMmRGB", { $0.optics.mtfCoreSigmaMmRGB = [0.01, 1e20, 0.01] }),
    ("mtfFlareSigmaMmRGB", { $0.optics.mtfFlareSigmaMmRGB = [0.01, 0.01, 1e20] }),
    ("halationRadiusMm", { $0.optics.halationRadiusMm = 1e20 }),
    ("diffusionSigmaMm", { $0.dirCouplers.diffusionSigmaMm = 1e20 }),
    ("intraDiffusionSigmaMm", { $0.dirCouplers.intraDiffusionSigmaMm = 1e20 }),
    ("crystalsPerSqUm", { $0.grain.crystalsPerSqUm = [1, 1, 1e9] }),
    ("cloudRadiusUm", { $0.grain.cloudRadiusUm = [1e9, 1, 1] }),
    ("cloudRadiusUm", { $0.grain.crystalsPerSqUm = [100, 1, 1]; $0.grain.cloudRadiusUm = [9, 1, 1] }),
    ("sizeSpread", { $0.grain.sizeSpread = 50 }),
    ("hdLogE", { stock in
        stock.hdLogE = Array(repeating: (0..<100_000).map { Float($0) }, count: 3)
        stock.hdDensity = Array(repeating: [Float](repeating: 1, count: 100_000), count: 3)
    }),
    ("pushPullCurves", { stock in
        stock.pushPullCurves = Array(repeating: PushPullCurve(stops: 1, hdLogE: stock.hdLogE, hdDensity: stock.hdDensity), count: 1000)
    }),
]

@Test(arguments: oversized.indices) func oversizedStockValuesAreRejectedWithTheirName(_ i: Int) throws {
    var stock = try coreAddons.stock(id: "liminal_640t")
    oversized[i].change(&stock)
    let error = #expect(throws: AddonError.self) { try stock.validate() }
    #expect(error?.localizedDescription.contains(oversized[i].name) == true, "\(error?.localizedDescription ?? "")")
}

@Test func everythingThePackGeneratorCanWriteIsValid() throws {
    // The ends of the ranges `scripts/generate_packs.py` clips to. Fine grain has small clouds: its radius goes with granularity^¼.
    var stock = try coreAddons.stock(id: "liminal_640t")
    stock.optics.mtfCoreSigmaMmRGB = [0.015, 0.015, 0.014]
    stock.optics.mtfFlareSigmaMmRGB = [0.04, 0.04, 0.04]
    stock.dirCouplers.intraDiffusionSigmaMm = 0.06
    stock.grain.sizeSpread = 0.35
    stock.grain.crystalsPerSqUm = [1.5 * 6, 4.5 * 6, 6.5 * 6]
    stock.grain.cloudRadiusUm = [1.65 * 0.76, 1.4 * 0.76, 1.15 * 0.76]
    stock.grain.channelCrystalScale = [2.2, 1, 0.12]
    stock.grain.channelRadiusScale = [0.91, 1, 1.25]
    try stock.validate()
    stock.kind = .bwNegative
    stock.grain.crystalsPerSqUm = [0.77 * 16, 2.07 * 16, 3.57 * 16]
    stock.grain.cloudRadiusUm = [1.35 * 1.35, 0.85 * 1.35, 0.52 * 1.35]
    stock.grain.channelCrystalScale = nil
    stock.grain.channelRadiusScale = nil
    try stock.validate()
}

/// Stocks at the limits still render.
@Test func stockAtTheLimitsRenders() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let addons = AddonLibrary(userAddonsRoot: dir)
    try addons.ensureDirectoriesExist()
    typealias Limit = FilmStockProfile.Limit
    var wide = try addons.stock(id: "liminal_640t")
    wide.id = "wide"
    wide.optics.mtfCoreSigmaMm = Limit.blurSigmaMm
    wide.optics.mtfCoreSigmaMmRGB = [Limit.blurSigmaMm, 0.4, 0.3]
    wide.optics.mtfFlareSigmaMmRGB = [0.3, 0.4, Limit.blurSigmaMm]
    wide.optics.halationRadiusMm = Limit.halationRadiusMm
    wide.dirCouplers.diffusionSigmaMm = Limit.blurSigmaMm
    wide.dirCouplers.intraDiffusionSigmaMm = Limit.blurSigmaMm * 0.9
    wide.grain.sizeSpread = Limit.sizeSpread
    wide.grain.channelCrystalScale = nil
    wide.grain.channelRadiusScale = nil
    var fine = wide
    wide.grain.cloudRadiusUm = Array(repeating: Limit.cloudRadiusUm, count: 3)
    wide.grain.crystalsPerSqUm = Array(repeating: Limit.cloudOverlap / 101, count: 3)
    fine.id = "fine"
    fine.grain.crystalsPerSqUm = Array(repeating: Limit.crystalsPerSqUm / 9.01, count: 3)
    fine.grain.cloudRadiusUm = Array(repeating: 0.94, count: 3)
    for stock in [wide, fine] {
        try stock.validate()
        try JSONEncoder().encode(stock).write(to: addons.stocksDirectory.appendingPathComponent("\(stock.id).latentstock"))
    }
    addons.reload()
    let pipeline = try FilmPipeline(context: makeTestContext(), addons: addons)
    // Strips, for the real size of a pixel on film without the time of a whole photo.
    for (id, width, halation, grain) in [
        ("wide", 3000, HalationModel.fresnelFFT, GrainMode.crystal), ("wide", 1400, .gaussianMultiBounce, .fast), ("fine", 1400, .fresnelFFT, .fast)
    ] {
        let image = LinearImage(width: width, height: 32, pixels: (0..<width * 128).map { $0 % 4 == 3 ? 1 : Float($0 % 977) / 900 })
        let (out, _) = try pipeline.render(image, options: RenderOptions(stockID: id, halationModel: halation, grainMode: grain))
        #expect(out.pixels.allSatisfy { $0.isFinite })
    }
}

@Test func oversizedPaperCurvesAreRejected() throws {
    var paper = PrintPaperProfile.neutralPlaceholder
    try paper.validate()
    paper.hdLogE = Array(repeating: (0..<100_000).map { Float($0) }, count: 3)
    paper.hdDensity = Array(repeating: [Float](repeating: 1, count: 100_000), count: 3)
    #expect(throws: AddonError.self) { try paper.validate() }
}

// MARK: - Importing add-ons (M25)

private func cube(_ value: Double, title: String? = nil) -> Data {
    let rows = Array(repeating: "\(value) \(value) \(value)", count: 8).joined(separator: "\n")
    return Data(((title.map { "TITLE \"\($0)\"\n" } ?? "") + "LUT_3D_SIZE 2\n" + rows).utf8)
}

@Test func aDifferentLUTWithTheSameNameIsKeptNextToTheFirst() throws {
    let fm = FileManager.default
    let dir = try tempDir()
    defer { try? fm.removeItem(at: dir) }
    let addons = AddonLibrary(userAddonsRoot: dir.appendingPathComponent("Addons"))
    var files: [URL] = []
    for (pack, value) in [("A", 0.1), ("B", 0.9)] {
        let folder = dir.appendingPathComponent(pack)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        files.append(folder.appendingPathComponent("Rec709.cube"))
        try cube(value).write(to: files.last!)
    }
    for file in files { try addons.importAddon(from: file, reloadAfter: false) }
    addons.reload()
    // Photos that use the first LUT keep their look.
    #expect(try addons.lut(id: "rec709").entries[0].x == 0.1)
    #expect(addons.loadedLUTs.map(\.lut.entries[0].x).sorted() == [0.1, 0.9])
}

@Test func aRecipeThatOnlySharesACleanedUpNameIsKeptNextToTheFirst() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let addons = AddonLibrary(userAddonsRoot: dir.appendingPathComponent("Addons"))
    for (id, ev) in [("My Look", Float(1)), ("my-look", 2)] {
        let file = dir.appendingPathComponent("\(ev).latentrecipe")
        try JSONEncoder().encode(DarkroomRecipe(id: id, name: id, stockID: "liminal_640t", exposureEV: ev)).write(to: file)
        try addons.importAddon(from: file)
    }
    #expect(try addons.recipe(id: "My Look").exposureEV == 1)
    #expect(try addons.recipe(id: "my-look").exposureEV == 2)
}

@Test func importsSayWhatTheyDid() throws {
    let fm = FileManager.default
    let dir = try tempDir()
    defer { try? fm.removeItem(at: dir) }
    let addons = AddonLibrary(userAddonsRoot: dir.appendingPathComponent("Addons"))
    var stock = try addons.stock(id: "liminal_640t")
    stock.id = "Pack Stock"
    let file = dir.appendingPathComponent("pack.latentstock")
    func importStock(_ change: (inout FilmStockProfile) -> Void = { _ in }) throws -> AddonImportOutcome {
        change(&stock)
        try JSONEncoder().encode(stock).write(to: file)
        return try addons.importAddonWithOutcome(from: file).outcome
    }
    #expect(try importStock() == .added)
    // A new version of a pack brings new crystal counts under the same id.
    #expect(try importStock { $0.grain.crystalsPerSqUm = [2, 2, 2] } == .replaced)
    #expect(try addons.stock(id: "Pack Stock").grain.crystalsPerSqUm == [2, 2, 2])
    #expect(try addons.importAddonWithOutcome(from: file).outcome == .unchanged)
    #expect(try importStock { $0.id = "pack-stock" } == .added)
    #expect(try fm.contentsOfDirectory(atPath: addons.stocksDirectory.path).count == 2)

    // A file put in the folder by hand under another name is the one that gets replaced.
    try fm.moveItem(at: addons.stocksDirectory.appendingPathComponent("pack_stock.latentstock"), to: addons.stocksDirectory.appendingPathComponent("zz.json"))
    addons.reload()
    #expect(try importStock { $0.id = "Pack Stock"; $0.grain.crystalsPerSqUm = [3, 3, 3] } == .replaced)
    #expect(try addons.stock(id: "Pack Stock").grain.crystalsPerSqUm == [3, 3, 3] && addons.loadWarnings.isEmpty)
    #expect(try importStock { $0.id = "liminal_640t" } == .replaced)

    let lut = dir.appendingPathComponent("Rec709.cube")
    var outcomes: [AddonImportOutcome] = []
    for value in [0.1, 0.1, 0.9, 0.9, 0.1] {
        try cube(value).write(to: lut)
        outcomes.append(try addons.importAddonWithOutcome(from: lut).outcome)
    }
    #expect(outcomes == [.added, .unchanged, .renamed, .unchanged, .unchanged])
    #expect(Set(addons.availableLUTIDs) == ["rec709", "rec709_2"])
}

@Test func twoFilesWithTheSameIDAreReported() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let addons = AddonLibrary(userAddonsRoot: dir)
    try addons.ensureDirectoriesExist()
    let stock = try JSONEncoder().encode(addons.stock(id: "liminal_640t"))
    var paper = PrintPaperProfile.neutralPlaceholder
    paper.id = "paper"
    let recipe = DarkroomRecipe(id: "look", name: "Look", stockID: "liminal_640t")
    // One file with a built-in stock's id replaces the built-in one on purpose.
    try stock.write(to: addons.stocksDirectory.appendingPathComponent("a.latentstock"))
    addons.reload()
    #expect(addons.loadWarnings.isEmpty)

    try stock.write(to: addons.stocksDirectory.appendingPathComponent("b.latentstock"))
    for name in ["a", "b"] {
        try JSONEncoder().encode(paper).write(to: addons.papersDirectory.appendingPathComponent("\(name).latentpaper"))
        try JSONEncoder().encode(recipe).write(to: addons.recipesDirectory.appendingPathComponent("\(name).latentrecipe"))
    }
    try cube(0.1).write(to: addons.lutsDirectory.appendingPathComponent("b 1.cube"))
    try cube(0.2).write(to: addons.lutsDirectory.appendingPathComponent("b-1.cube"))
    addons.reload()
    #expect(addons.loadWarnings.map(\.kind) == [.stock, .paper, .lut, .recipe])
    #expect(addons.loadWarnings.first?.message.contains("a.latentstock") == true)
}

// MARK: - The author of exported templates (A7-19)

@Test func exportedTemplateHasNoAccountName() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let addons = AddonLibrary(userAddonsRoot: dir.appendingPathComponent("Addons"))
    var stock = try addons.stock(id: "liminal_640t")
    for author in [nil, "Someone Else"] {
        stock.id = "authored"
        stock.author = author
        let source = dir.appendingPathComponent("s.latentstock")
        try JSONEncoder().encode(stock).write(to: source)
        try addons.importAddon(from: source)
        let out = dir.appendingPathComponent("out.latentstock")
        try addons.exportStockTemplate(from: "authored", to: out)
        #expect(try JSONDecoder().decode(FilmStockProfile.self, from: Data(contentsOf: out)).author == author)
    }
}

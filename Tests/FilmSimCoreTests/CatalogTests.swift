import Foundation
import Testing
@testable import FilmSimCore

private func makeTempDir() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("CatalogTests-\(UUID().uuidString)", isDirectory: true)
}

private func sampleCatalog() -> LatentCatalog {
    // Whole-second dates: ISO8601 encoding drops sub-second precision.
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let plain = CatalogFrame(
        name: "a.dng",
        file: CatalogFileRef(path: "/tmp/a.dng", bookmark: nil),
        addedAt: t0
    )
    let edited = CatalogFrame(
        name: "b.dng",
        file: CatalogFileRef(path: "/tmp/b.dng", bookmark: Data([1, 2, 3])),
        addedAt: t0.addingTimeInterval(1),
        fullWidth: 6000,
        fullHeight: 4000,
        edit: CatalogFrameEdit(
            settings: DarkroomRecipe(
                id: "frame-edit",
                name: "Frame Edit",
                stockID: "liminal_640t",
                readout: .print(paperID: "kodak_2383"),
                exposureEV: 0.5,
                whiteBalanceKelvin: 5200,
                scanContrast: 1.2,
                halationScale: 0.8,
                halationModel: .fresnelFFT,
                grainScale: 1.5,
                seed: 1234
            ),
            decodeMode: .autoWB,
            highlightMode: .blend
        )
    )
    let refs = [
        CatalogFileRef(path: "/tmp/c1.dng", bookmark: nil),
        CatalogFileRef(path: "/tmp/c2.dng", bookmark: nil),
        CatalogFileRef(path: "/tmp/c3.dng", bookmark: nil),
    ]
    let bracket = CatalogFrame(
        name: "c (HDR)",
        file: refs[0],
        brackets: refs,
        addedAt: t0.addingTimeInterval(2)
    )
    return LatentCatalog(activeFrameID: edited.id, frames: [plain, edited, bracket])
}

private func files(in dir: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
}

@Test func catalogRoundTrips() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    let catalog = sampleCatalog()
    try store.save(catalog)
    let result = store.load()
    #expect(result.warning == nil)
    #expect(result.catalog == catalog)
}

@Test func catalogFreshDirectoryLoadsEmptyWithoutCreatingFiles() {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let result = CatalogStore(directory: dir).load()
    #expect(result.catalog == .empty)
    #expect(result.warning == nil)
    #expect(!FileManager.default.fileExists(atPath: dir.path))
}

@Test func catalogSaveCreatesDirectoryAndLeavesOnlyCatalogFile() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try CatalogStore(directory: dir).save(sampleCatalog())
    #expect(files(in: dir) == ["catalog-v2.json"])
}

@Test func catalogSuccessfulLoadWritesIdenticalBackup() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    try store.save(sampleCatalog())
    _ = store.load()
    let main = try Data(contentsOf: store.catalogURL)
    let backup = try Data(contentsOf: store.backupURL)
    #expect(main == backup)
}

@Test func catalogCorruptWithBackupRestoresAndMovesAside() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    let catalog = sampleCatalog()
    try store.save(catalog)
    _ = store.load() // creates .bak
    let garbage = Data("{ not valid json".utf8)
    try garbage.write(to: store.catalogURL)

    let result = store.load()
    #expect(result.catalog == catalog)
    #expect(result.warning != nil)
    #expect(!FileManager.default.fileExists(atPath: store.catalogURL.path))
    let aside = files(in: dir).filter { $0.hasPrefix("catalog.corrupt-") }
    #expect(aside.count == 1)
    if let name = aside.first {
        #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == garbage)
        #expect(result.warning?.contains(name) == true)
    }
}

@Test func catalogCorruptWithoutBackupReturnsEmptyAndKeepsBytes() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let store = CatalogStore(directory: dir)
    let garbage = Data("garbage".utf8)
    try garbage.write(to: store.catalogURL)

    let result = store.load()
    #expect(result.catalog == .empty)
    #expect(result.warning != nil)
    let aside = files(in: dir).filter { $0.hasPrefix("catalog.corrupt-") }
    #expect(aside.count == 1)
    if let name = aside.first {
        #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == garbage)
    }
}

@Test func catalogDecodesMinimalHandWrittenJSON() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let store = CatalogStore(directory: dir)
    let id = UUID()
    let json = """
    {
      "schemaVersion": 1,
      "futureKey": true,
      "frames": [
        {
          "id": "\(id.uuidString)",
          "name": "x.dng",
          "file": { "path": "/tmp/x.dng" },
          "addedAt": "2026-12-20T10:00:00Z",
          "fullWidth": 0,
          "fullHeight": 0
        }
      ]
    }
    """
    try Data(json.utf8).write(to: store.catalogURL)
    let result = store.load()
    #expect(result.warning == nil)
    #expect(result.catalog.frames.count == 1)
    let frame = result.catalog.frames[0]
    #expect(frame.id == id)
    #expect(frame.edit == nil)
    #expect(frame.brackets == nil)
    #expect(frame.file.bookmark == nil)
    #expect(result.catalog.activeFrameID == nil)
}

@Test func catalogInvalidEditIsResetButFrameKept() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    var catalog = sampleCatalog()
    catalog.frames[1].edit?.settings.scanContrast = 0
    try store.save(catalog)

    let result = store.load()
    #expect(result.catalog.frames.count == 3)
    #expect(result.catalog.frames[1].id == catalog.frames[1].id)
    #expect(result.catalog.frames[1].edit == nil)
    #expect(result.warning != nil)
}

@Test func catalogFileRefResolvesRenamedDeletedAndPathOnly() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)

    // (a) renamed file is found through the bookmark and the ref is refreshed
    let original = dir.appendingPathComponent("one.dng")
    try Data("x".utf8).write(to: original)
    let ref = CatalogFileRef(url: original)
    #expect(ref.bookmark != nil)
    let renamed = dir.appendingPathComponent("two.dng")
    try fm.moveItem(at: original, to: renamed)
    let moved = ref.resolve()
    #expect(moved?.url.resolvingSymlinksInPath().path == renamed.resolvingSymlinksInPath().path)
    #expect(moved?.refreshed != nil)

    // (b) deleted file is offline
    try fm.removeItem(at: renamed)
    #expect(ref.resolve() == nil)

    // (c) no bookmark: falls back to path
    let plain = dir.appendingPathComponent("three.dng")
    try Data("y".utf8).write(to: plain)
    var pathOnly = CatalogFileRef(url: plain)
    pathOnly.bookmark = nil
    let found = pathOnly.resolve()
    #expect(found?.url.path == plain.path)
    #expect(found?.refreshed == nil)
}

@Test func catalogFileRefTreatsTrashedFileAsMissing() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let fm = FileManager.default
    let trash = dir.appendingPathComponent(".Trash", isDirectory: true)
    try fm.createDirectory(at: trash, withIntermediateDirectories: true)

    let original = dir.appendingPathComponent("frame.dng")
    try Data("x".utf8).write(to: original)
    let ref = CatalogFileRef(url: original)
    #expect(ref.bookmark != nil)
    try fm.moveItem(at: original, to: trash.appendingPathComponent("frame.dng"))

    // The bookmark follows the file into .Trash, but a trashed photo must count as missing.
    #expect(ref.resolve() == nil)
}

@Test func pastedKeepsTargetSeed() {
    let source = CatalogFrameEdit(
        settings: DarkroomRecipe(
            id: "frame-edit", name: "Frame Edit", stockID: "liminal_640t",
            exposureEV: 0.7, grainScale: 1.4, seed: 7
        ),
        decodeMode: .autoWB,
        highlightMode: .blend
    )
    let target = CatalogFrameEdit(settings: DarkroomRecipe(id: "frame-edit", name: "Frame Edit", stockID: "other", seed: 99))

    let onto = source.pasted(onto: target)
    var expected = source
    expected.settings.seed = 99
    #expect(onto == expected)
    #expect(onto.settings.seed == 99)
    #expect(onto.decodeMode == .autoWB)
    #expect(onto.highlightMode == .blend)

    let none = source.pasted(onto: nil)
    expected.settings.seed = 42
    #expect(none == expected)
}

@Test func relinkBracketsMapsSiblingsAndLeavesMissingNil() throws {
    let fm = FileManager.default
    let a = makeTempDir()
    let b = makeTempDir()
    defer {
        try? fm.removeItem(at: a)
        try? fm.removeItem(at: b)
    }
    try fm.createDirectory(at: a, withIntermediateDirectories: true)
    try fm.createDirectory(at: b, withIntermediateDirectories: true)
    let names = ["b1.dng", "b2.dng", "b3.dng"]
    for name in names { try Data("x".utf8).write(to: a.appendingPathComponent(name)) }
    let refs = names.map { CatalogFileRef(url: a.appendingPathComponent($0)) }
    try fm.moveItem(at: a.appendingPathComponent("b1.dng"), to: b.appendingPathComponent("b1.dng"))
    try fm.moveItem(at: a.appendingPathComponent("b2.dng"), to: b.appendingPathComponent("b2.dng"))

    let result = CatalogFileRef.relinkBrackets(refs, chosen: b.appendingPathComponent("b1.dng"))
    #expect(result == [b.appendingPathComponent("b1.dng"), b.appendingPathComponent("b2.dng"), nil])
}

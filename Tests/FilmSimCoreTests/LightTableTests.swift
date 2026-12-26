import Foundation
import SQLite3
import Testing
@testable import FilmSimCore

private func tempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LightTableTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private let day0 = Date(timeIntervalSince1970: 1_772_000_000 - 1_772_000_000.truncatingRemainder(dividingBy: 86400))

private func item(
    _ name: String, day: Double = 0, hour: Double = 12, folder: String = "/a", flag: PhotoFlag? = nil, rating: Int = 0,
    stock: String? = nil, camera: String? = nil, added: Double = 0, importID: UUID? = nil, missing: Bool = false,
    agentMayEdit: Bool = false, hasAgentEdit: Bool = false
) -> LibraryPhoto {
    LibraryPhoto(
        id: UUID(), name: name, folder: folder, date: day0 + day * 86400 + hour * 3600, addedAt: day0 + added,
        flag: flag, rating: rating, stockID: stock, camera: camera, importID: importID, isMissing: missing,
        agentMayEdit: agentMayEdit, hasAgentEdit: hasAgentEdit
    )
}

private func names(_ sections: [LibrarySection], _ items: [LibraryPhoto]) -> [[String]] {
    sections.map { $0.ids.map { id in items.first { $0.id == id }!.name } }
}

// MARK: - Catalog schema 2

@Test func schema1CatalogIsReadOnceAndLeftAlone() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    let id = UUID()
    let json = Data("""
        {"schemaVersion": 1, "activeFrameID": "\(id)", "frames": [{"id": "\(id)", "name": "x.dng",
        "file": {"path": "/tmp/x.dng"}, "addedAt": "2026-12-20T10:00:00Z", "fullWidth": 10, "fullHeight": 20}]}
        """.utf8)
    try json.write(to: store.legacyCatalogURL)

    var catalog = store.load().catalog
    #expect(catalog.frames.map(\.id) == [id])
    #expect(catalog.activeFrameID == id)
    #expect(catalog.rolls.isEmpty)
    catalog.frames[0].flag = .pick
    catalog.frames[0].rating = 4
    catalog.rolls = [CatalogRoll(name: "Roll", frameIDs: [id])]
    try store.save(catalog)

    #expect(store.load().catalog == catalog)
    #expect(try Data(contentsOf: store.legacyCatalogURL) == json)
    #expect(!FileManager.default.fileExists(atPath: store.legacyBackupURL.path))
}

@Test func newerSchemaLoadsReadOnlyAndKeepsTheFile() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    for json in [#"{"schemaVersion": 6, "frames": []}"#, #"{"schemaVersion": 6, "photos": "changed"}"#] {
        try Data(json.utf8).write(to: store.catalogURL)
        let result = store.load()
        #expect(result.isReadOnly)
        #expect(result.warning != nil)
        #expect(try Data(contentsOf: store.catalogURL) == Data(json.utf8))
    }
}

// MARK: - Library query

@Test func libraryGroupsByDayInCaptureOrder() {
    let items = [item("b", day: 1, hour: 0), item("a", hour: 23.9), item("c", hour: 1), item("a2", hour: 23.9)]
    let grouped = LibraryQuery.sections(
        items: items, source: .all, rolls: [], filter: .init(), sort: .captureTime, groupByDay: true
    )
    #expect(names(grouped, items) == [["c", "a", "a2"], ["b"]])
    #expect(grouped.map(\.day) == [day0, day0 + 86400])
    let flat = LibraryQuery.sections(
        items: items, source: .all, rolls: [], filter: .init(), sort: .captureTime, groupByDay: false
    )
    #expect(names(flat, items) == [["c", "a", "a2", "b"]])
}

@Test func librarySorts() {
    let items = [
        item("IMG_10", day: 0, rating: 2, added: 5), item("IMG_9", day: 1, rating: 5, added: 1), item("IMG_1", day: 2, rating: 2, added: 9),
    ]
    func order(_ sort: LibrarySort) -> [String] {
        names(LibraryQuery.sections(items: items, source: .all, rolls: [], filter: .init(), sort: sort, groupByDay: true), items)
            .flatMap { $0 }
    }
    #expect(order(.name) == ["IMG_1", "IMG_9", "IMG_10"])
    #expect(order(.rating) == ["IMG_9", "IMG_10", "IMG_1"])
    #expect(order(.dateAdded) == ["IMG_9", "IMG_10", "IMG_1"])
}

@Test func libraryFiltersCombine() {
    let items = [
        item("pick.dng", flag: .pick, rating: 4, stock: "portra", camera: "A"),
        item("reject.dng", flag: .reject, rating: 4),
        item("plain.dng", rating: 1, camera: "B"),
    ]
    func shown(_ change: (inout LibraryFilter) -> Void) -> [String] {
        var filter = LibraryFilter()
        change(&filter)
        #expect(filter.isActive)
        return items.filter(filter.matches).map(\.name)
    }
    #expect(!LibraryFilter().isActive)
    #expect(shown { $0.flags = [.picks] } == ["pick.dng"])
    #expect(shown { $0.flags = [.unflagged, .rejects] } == ["reject.dng", "plain.dng"])
    #expect(shown { $0.minimumRating = 4 } == ["pick.dng", "reject.dng"])
    #expect(shown { $0.minimumRating = 4; $0.film = .notEdited } == ["reject.dng"])
    #expect(shown { $0.film = .stock("portra") } == ["pick.dng"])
    #expect(shown { $0.camera = "B" } == ["plain.dng"])
    #expect(shown { $0.search = "REJ" } == ["reject.dng"])
}

@Test func libraryFiltersByAgent() {
    let items = [
        item("plain.dng"),
        item("open.dng", agentMayEdit: true),
        item("edited.dng", hasAgentEdit: true),
        item("both.dng", flag: .pick, agentMayEdit: true, hasAgentEdit: true),
    ]
    func shown(_ agent: LibraryAgentFilter, flags: Set<LibraryFlagFilter> = []) -> [String] {
        var filter = LibraryFilter()
        filter.agent = agent
        filter.flags = flags
        return items.filter(filter.matches).map(\.name)
    }
    var activeFilter = LibraryFilter()
    activeFilter.agent = .allowed
    #expect(activeFilter.isActive)
    activeFilter.agent = .edited
    #expect(activeFilter.isActive)
    activeFilter.agent = .any
    #expect(!activeFilter.isActive)
    #expect(shown(.any) == ["plain.dng", "open.dng", "edited.dng", "both.dng"])
    #expect(shown(.allowed) == ["open.dng", "both.dng"])
    #expect(shown(.edited) == ["edited.dng", "both.dng"])
    #expect(shown(.edited, flags: [.picks]) == ["both.dng"])
}

@Test func librarySources() {
    let first = UUID(), second = UUID()
    let items = [
        item("old", folder: "/a", added: 1, importID: first), item("new", folder: "/b", added: 2, importID: second),
        item("lost", folder: "/a", missing: true),
    ]
    let roll = CatalogRoll(name: "R", frameIDs: [items[2].id, items[0].id])
    func shown(_ source: LibrarySource) -> [String] {
        LibraryQuery.contents(of: source, items: items, rolls: [roll]).map(\.name)
    }
    #expect(shown(.all).count == 3)
    #expect(shown(.lastImport) == ["new"])
    #expect(shown(.missing) == ["lost"])
    #expect(shown(.folder("/a")) == ["old", "lost"])
    #expect(shown(.roll(roll.id)) == ["old", "lost"])
    #expect(shown(.roll(UUID())).isEmpty)
}

@Test func libraryQueryHandles5000FramesQuickly() {
    let items = (0..<5000).map { item("IMG_\($0 * 7919 % 5000)", day: Double($0 % 40), hour: Double($0 % 24)) }
    let start = Date()
    let sections = LibraryQuery.sections(
        items: items, source: .all, rolls: [], filter: .init(), sort: .captureTime, groupByDay: true
    )
    #expect(sections.reduce(0) { $0 + $1.ids.count } == 5000)
    #expect(Date().timeIntervalSince(start) < 1)
}

// MARK: - Look actions

private let edit = CatalogFrameEdit(
    settings: DarkroomRecipe(
        id: "frame-edit", name: "Frame Edit", stockID: "liminal_640t", exposureEV: 1, whiteBalanceKelvin: 4000,
        whiteBalanceDuv: 0.002, scanContrast: 1.1, seed: 7
    ),
    decodeMode: .autoWB, highlightMode: .blend
)

@Test func applyingStockChangesOnlyTheStock() {
    var expected = edit
    expected.settings.stockID = "trix_400"
    #expect(edit.applyingStock("trix_400") == expected)
}

@Test func applyingRecipeKeepsSeedModesAndDropsDefaults() {
    let recipe = DarkroomRecipe(
        id: "r", name: "R", author: "me", stockID: "portra_400", exposureEV: 0.5, whiteBalanceDuv: 0.01,
        opticalFilter: OpticalFilter.none, halationModel: .fresnelFFT, chiefRayTilt: false, pushPullStops: 0
    )
    let result = edit.applyingRecipe(recipe)
    #expect(result.settings.id == "frame-edit")
    #expect(result.settings.author == nil)
    #expect(result.settings.stockID == "portra_400")
    #expect(result.settings.exposureEV == 0.5)
    #expect(result.settings.seed == 7)
    #expect(result.decodeMode == .autoWB && result.highlightMode == .blend)
    // A tint without a Kelvin value means nothing, and default values are stored as nil.
    #expect(result.settings.whiteBalanceDuv == nil)
    #expect(result.settings.opticalFilter == nil && result.settings.halationModel == nil)
    #expect(result.settings.chiefRayTilt == nil && result.settings.pushPullStops == nil)
}

@Test func exposureShiftsAndClamps() {
    #expect(edit.adjustingExposure(by: -0.25).settings.exposureEV == 0.75)
    #expect(edit.adjustingExposure(by: 50).settings.exposureEV == CatalogFrameEdit.exposureRange.upperBound)
}

@Test func pasteWithoutExposureKeepsTheTargetsLight() {
    let target = CatalogFrameEdit(settings: DarkroomRecipe(
        id: "frame-edit", name: "Frame Edit", stockID: "x", exposureEV: -1, seed: 3
    ))
    let result = edit.pastedWithoutExposureAndWB(onto: target)
    #expect(result.settings.stockID == "liminal_640t" && result.settings.scanContrast == 1.1)
    #expect(result.settings.exposureEV == -1 && result.settings.whiteBalanceKelvin == nil && result.settings.whiteBalanceDuv == nil)
    #expect(result.decodeMode == .cameraWB && result.settings.seed == 3)
}

@Test func previewKeyFollowsTheEdit() {
    #expect(edit.previewKey == edit.previewKey && edit.previewKey.count == 16)
    #expect(edit.previewKey != edit.applyingStock("trix_400").previewKey)
}

// MARK: - Grid sources

@Test func gridSourceRoundTrips() throws {
    let width = 800, height = 400
    var pixels = [Float](repeating: 1, count: width * height * 4)
    for i in 0..<width * height {
        pixels[i * 4] = Float(i % 97) / 40
        pixels[i * 4 + 1] = 0.18
        pixels[i * 4 + 2] = 6.5
    }
    let metadata = RawImageMetadata(decodeMode: .autoWB, shutterSeconds: 0.01, cameraModel: "X")
    let source = GridSource(
        proxy: LinearImage(width: width, height: height, pixels: pixels, metadata: metadata), fullWidth: 8000, fullHeight: 4000
    )
    let data = try source.encoded()
    let back = try #require(GridSource(data: data))
    #expect(back.image.width == 640 && back.image.height == 320)
    #expect(back.fullWidth == 8000 && back.image.metadata == source.image.metadata)
    let worst = zip(back.image.pixels, source.image.pixels).map { abs($0 - $1) }.max() ?? 1
    #expect(worst < 0.004)
    #expect(GridSource(data: data.dropLast()) == nil)
    #expect(GridSource(data: Data("nonsense".utf8)) == nil)
}

/// REVIEW.md M36. Copies made by older versions don't name the photo's file; they count if they are newer than it.
@Test func gridSourceOfAChangedFileIsNotUsed() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let photo = dir.appendingPathComponent("photo.tif")
    func write(_ text: String, _ date: Date) throws -> FileStamp {
        try Data(text.utf8).write(to: photo)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: photo.path)
        return try #require(FileStamp([photo]))
    }
    let store = GridSourceStore(directory: dir)
    let id = UUID()
    let image = LinearImage(width: 8, height: 8, pixels: [Float](repeating: 0.5, count: 256))
    func usable(_ stamp: FileStamp?) -> Bool { store.load(frameID: id, decodeMode: .cameraWB, highlightMode: .clip, stamp: stamp) != nil }

    let first = try write("one", day0)
    try store.save(GridSource(proxy: image, fullWidth: 8, fullHeight: 8, stamp: first), frameID: id, decodeMode: .cameraWB, highlightMode: .clip)
    #expect(usable(first) && usable(nil))
    #expect(!usable(try write("two", day0 + 1)))
    #expect(!usable(try write("other size", day0)))
    #expect(usable(try write("one", day0)))

    try store.save(GridSource(proxy: image, fullWidth: 8, fullHeight: 8), frameID: id, decodeMode: .cameraWB, highlightMode: .clip)
    #expect(usable(first))
    #expect(!usable(try write("one", Date().addingTimeInterval(60))))
    #expect(FileStamp([photo, dir.appendingPathComponent("none.tif")]) == nil)
}

@Test func gridSourceStoreTrims() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = GridSourceStore(directory: dir)
    let source = GridSource(
        proxy: LinearImage(width: 8, height: 8, pixels: [Float](repeating: 0.5, count: 256)), fullWidth: 8, fullHeight: 8
    )
    let ids = (0..<3).map { _ in UUID() }
    for (i, id) in ids.enumerated() {
        try store.save(source, frameID: id, decodeMode: .cameraWB, highlightMode: .clip)
        try FileManager.default.setAttributes(
            [.modificationDate: day0 + Double(i)],
            ofItemAtPath: store.url(frameID: id, decodeMode: .cameraWB, highlightMode: .clip).path
        )
    }
    let size = try source.encoded().count
    func has(_ i: Int) -> Bool { store.load(frameID: ids[i], decodeMode: .cameraWB, highlightMode: .clip) != nil }
    store.trim(keeping: Set(ids), maxBytes: size * 2)
    #expect(!has(0) && has(1) && has(2))
    store.trim(keeping: [ids[1]], maxBytes: size * 2)
    #expect(has(1) && !has(2))
}

// MARK: - Lightroom and XMP

private func makeLightroomCatalog(at url: URL, rows: [(folder: String, base: String, pick: Double, rating: Double?, copy: Bool)]) throws {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
    var sql = """
        CREATE TABLE AgLibraryRootFolder (id_local INTEGER, absolutePath);
        CREATE TABLE AgLibraryFolder (id_local INTEGER, pathFromRoot, rootFolder INTEGER);
        CREATE TABLE AgLibraryFile (id_local INTEGER, baseName, extension, folder INTEGER);
        CREATE TABLE Adobe_images (id_local INTEGER, rootFile INTEGER, pick, rating, masterImage INTEGER);
        INSERT INTO AgLibraryRootFolder VALUES (1, '/Photos/');
        """
    for (i, row) in rows.enumerated() {
        sql += "INSERT INTO AgLibraryFolder VALUES (\(i), '\(row.folder)', 1);"
        sql += "INSERT INTO AgLibraryFile VALUES (\(i), '\(row.base)', 'DNG', \(i));"
        sql += "INSERT INTO Adobe_images VALUES (\(i), \(i), \(row.pick), \(row.rating.map { "\($0)" } ?? "NULL"), \(row.copy ? "1" : "NULL"));"
    }
    #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
}

@Test func lightroomCatalogMarksAreReadWithoutTouchingIt() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let newer = dir.appendingPathComponent("My trip 100% #1.lrcat")
    let older = dir.appendingPathComponent("Backup.lrcat")
    try makeLightroomCatalog(at: newer, rows: [
        ("Day 1/", "IMG_1", 1, 4, false), ("Day 1/", "IMG_2", -1, nil, false), ("Day 1/", "IMG_3", 0, nil, false),
        ("Day 1/", "IMG_1", -1, 1, true),
    ])
    try makeLightroomCatalog(at: older, rows: [("Day 1/", "IMG_3", 1, 5, false), ("", "IMG_9", 0, 2, false)])
    let before = try Data(contentsOf: newer)

    let paths = ["/photos/Day 1/IMG_1.dng", "/Photos/Day 1/IMG_2.DNG", "/Photos/Day 1/IMG_3.DNG", "/Photos/IMG_9.DNG", "/Photos/other.DNG"]
    let result = LightroomCatalog.marks(for: paths, in: [newer, dir.appendingPathComponent("none.lrcat"), older])
    #expect(result.marks[paths[0]] == PhotoMarks(flag: .pick, rating: 4))
    #expect(result.marks[paths[1]] == PhotoMarks(flag: .reject))
    // The newer catalog knows IMG_3 and has no marks on it, so the backup's pick doesn't count.
    #expect(result.marks[paths[2]] == PhotoMarks())
    #expect(result.marks[paths[3]] == PhotoMarks(rating: 2))
    #expect(result.marks[paths[4]] == nil)
    #expect(result.sources == ["My trip 100% #1", "Backup"])
    #expect(try Data(contentsOf: newer) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2)
}

@Test func xmpSidecarMarks() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    func write(_ name: String, _ attributes: String) throws {
        try Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmlns:xmpDM="http://ns.adobe.com/xmp/1.0/DynamicMedia/" \(attributes)/></rdf:RDF></x:xmpmeta>
            """.utf8).write(to: dir.appendingPathComponent(name))
    }
    try write("a.xmp", #"xmp:Rating="4""#)
    try write("b.DNG.xmp", #"xmp:Rating="-1""#)
    try write("c.xmp", #"xmp:Rating="2" xmpDM:pick="1""#)
    func marks(_ name: String) -> PhotoMarks { PhotoMetadata.read(dir.appendingPathComponent(name)).marks }
    #expect(marks("a.DNG") == PhotoMarks(rating: 4))
    #expect(marks("b.DNG") == PhotoMarks(flag: .reject))
    #expect(marks("c.DNG") == PhotoMarks(flag: .pick, rating: 2))
    #expect(marks("d.DNG").isEmpty)
}

@Test func exifDatesAreWallClockTime() {
    let date = PhotoMetadata.parseEXIFDate("2026:03:14 20:12:52")
    #expect(date == ISO8601DateFormatter().date(from: "2026-03-14T20:12:52Z"))
    #expect(PhotoMetadata.parseEXIFDate("0000:00:00 00:00:00") == nil)
}

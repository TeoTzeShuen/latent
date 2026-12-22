import Foundation
import Testing
@testable import FilmSimCore

private func makeTempDir() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("EditHistoryTests-\(UUID().uuidString)", isDirectory: true)
}

private func edit(
    ev: Float = 0,
    scanContrast: Float = 1,
    enableDIR: Bool = true,
    seed: UInt32 = 42,
    developerExhaustion: Float? = nil,
    decodeMode: RawDecodeMode = .cameraWB
) -> CatalogFrameEdit {
    CatalogFrameEdit(
        settings: DarkroomRecipe(
            id: "frame-edit",
            name: "Frame Edit",
            stockID: "liminal_640t",
            exposureEV: ev,
            scanContrast: scanContrast,
            enableDIR: enableDIR,
            developerExhaustion: developerExhaustion,
            seed: seed
        ),
        decodeMode: decodeMode
    )
}

// Whole-second dates: ISO8601 encoding drops sub-second precision.
private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func sampleHistory() -> EditHistory {
    var h = EditHistory(baseline: edit(), label: "Import", date: t0)
    h.record(edit(ev: 1), label: "Exposure 1", date: t0.addingTimeInterval(1))
    h.record(edit(ev: 2), label: "Exposure 2", date: t0.addingTimeInterval(2))
    return h
}

@Test func historyInitHasBaselineOnly() {
    let h = EditHistory(baseline: edit(), label: "Import", date: t0)
    #expect(h.steps.count == 1)
    #expect(h.cursor == 0)
    #expect(!h.canUndo)
    #expect(!h.canRedo)
    #expect(h.current == edit())
}

@Test func historyRecordAppendsAndIgnoresDuplicates() {
    var h = EditHistory(baseline: edit(), label: "Import", date: t0)
    let recorded = h.record(edit(ev: 1), label: "A", date: t0)
    #expect(recorded)
    #expect(h.steps.count == 2)
    #expect(h.cursor == 1)
    #expect(h.current == edit(ev: 1))
    let recordedAgain = h.record(edit(ev: 1), label: "B", date: t0)
    #expect(!recordedAgain)
    #expect(h.steps.count == 2)
    #expect(h.cursor == 1)
    #expect(h.steps[1].label == "A")
}

@Test func historyUndoRedoAndLabels() {
    var h = sampleHistory()
    #expect(h.undoLabel == "Exposure 2")
    #expect(h.redoLabel == nil)
    let r0 = h.redo()
    #expect(r0 == nil)
    let r1 = h.undo()
    #expect(r1 == edit(ev: 1))
    #expect(h.undoLabel == "Exposure 1")
    #expect(h.redoLabel == "Exposure 2")
    let r2 = h.undo()
    #expect(r2 == edit())
    #expect(h.undoLabel == nil)
    let r3 = h.undo()
    #expect(r3 == nil)
    #expect(h.cursor == 0)
    let r4 = h.redo()
    #expect(r4 == edit(ev: 1))
    let r5 = h.redo()
    #expect(r5 == edit(ev: 2))
    let r6 = h.redo()
    #expect(r6 == nil)
}

@Test func historyRecordAfterUndoDropsRedoTail() {
    var h = sampleHistory()
    _ = h.undo()
    _ = h.undo()
    #expect(h.steps.count == 3)
    #expect(h.canRedo)
    h.record(edit(ev: 5), label: "New", date: t0)
    #expect(h.steps.count == 2)
    #expect(!h.canRedo)
    #expect(h.cursor == 1)
    #expect(h.steps[1].label == "New")
}

@Test func historyCapKeepsBaselineAndNewest() {
    var h = EditHistory(baseline: edit(), label: "Import", date: t0)
    for i in 1...150 {
        h.record(edit(ev: Float(i)), label: "Step \(i)", date: t0)
    }
    #expect(h.steps.count == EditHistory.maxSteps)
    #expect(h.steps[0].label == "Import")
    #expect(h.steps[0].edit == edit())
    #expect(h.steps.last?.label == "Step 150")
    #expect(h.cursor == 99)
    for _ in 0..<99 {
        let undone = h.undo()
        #expect(undone != nil)
    }
    #expect(h.current == edit())
    #expect(!h.canUndo)
}

@Test func historyJump() {
    var h = sampleHistory()
    let r0 = h.jump(to: 0)
    #expect(r0 == edit())
    #expect(h.cursor == 0)
    let r1 = h.jump(to: 0)
    #expect(r1 == nil)
    let r2 = h.jump(to: 3)
    #expect(r2 == nil)
    let r3 = h.jump(to: -1)
    #expect(r3 == nil)
    let r4 = h.jump(to: 2)
    #expect(r4 == edit(ev: 2))
    #expect(h.cursor == 2)
}

@Test func historyCodableAndCatalogRoundTrip() throws {
    let h = sampleHistory()
    var withCursor = h
    _ = withCursor.undo()
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let decoded = try decoder.decode(EditHistory.self, from: encoder.encode(withCursor))
    #expect(decoded == withCursor)
    #expect(decoded.cursor == 1)

    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    let frame = CatalogFrame(
        name: "a.dng",
        file: CatalogFileRef(path: "/tmp/a.dng", bookmark: nil),
        addedAt: t0,
        edit: withCursor.current,
        history: withCursor
    )
    let catalog = LatentCatalog(activeFrameID: frame.id, frames: [frame])
    try store.save(catalog)
    let result = store.load()
    #expect(result.warning == nil)
    #expect(result.catalog == catalog)
    #expect(result.catalog.frames[0].history == withCursor)
}

@Test func historyAbsentInPhase1JSON() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let store = CatalogStore(directory: dir)
    let json = """
    {
      "schemaVersion": 1,
      "frames": [
        {
          "id": "\(UUID().uuidString)",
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
    #expect(result.catalog.frames[0].history == nil)
}

@Test func historyInvalidCursorIsDroppedOnLoad() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    var broken = sampleHistory()
    // Corrupt the cursor through the encoded form (the property is private(set)).
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    var object = try #require(JSONSerialization.jsonObject(with: encoder.encode(broken)) as? [String: Any])
    object["cursor"] = 7
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    broken = try decoder.decode(EditHistory.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(!broken.isValid)

    let frame = CatalogFrame(
        name: "a.dng",
        file: CatalogFileRef(path: "/tmp/a.dng", bookmark: nil),
        addedAt: t0,
        edit: edit(ev: 2),
        history: broken
    )
    try store.save(LatentCatalog(frames: [frame]))
    let result = store.load()
    #expect(result.catalog.frames.count == 1)
    #expect(result.catalog.frames[0].history == nil)
    #expect(result.catalog.frames[0].edit == edit(ev: 2))
    #expect(result.warning != nil)
}

@Test func historyLabels() {
    #expect(HistoryLabel.describe(from: edit(), to: edit(ev: 1.5)) == "Exposure 1.50")
    #expect(HistoryLabel.describe(from: edit(enableDIR: true), to: edit(enableDIR: false)) == "DIR Couplers Off")
    #expect(HistoryLabel.describe(from: edit(seed: 42), to: edit(seed: 7)) == "Grain Seed 7")
    #expect(HistoryLabel.describe(from: edit(decodeMode: .cameraWB), to: edit(decodeMode: .autoWB)) == "RAW WB auto")
    #expect(HistoryLabel.describe(from: edit(), to: edit(developerExhaustion: 0.3)) == "Developer Exhaustion 0.30")
    #expect(HistoryLabel.describe(from: edit(developerExhaustion: 0.3), to: edit()) == "Developer Exhaustion Default")
    #expect(HistoryLabel.describe(from: edit(), to: edit(ev: 1, scanContrast: 1.2)) == "Exposure + 1 more")
    #expect(HistoryLabel.describe(from: edit(), to: edit()) == "Edit")
}

@Test func shutterTimesReadLikeOnACamera() {
    let expected: [(Float, String)] = [
        (1.0 / 32000, "1/32000 s"), (1.0 / 1000, "1/1000 s"), (1.0 / 125, "1/125 s"), (0.1, "1/10 s"), (0.125, "1/8 s"), (0.3, "0.3 s"),
        (0.5, "0.5 s"), (1, "1 s"), (1.3, "1.3 s"), (2, "2 s"), (47.5, "47.5 s"), (59.97, "1 min"), (60, "1 min"), (80, "1 min 20 s"),
        (120, "2 min"), (600, "10 min"),
    ]
    for (seconds, text) in expected { #expect(ShutterTime.text(seconds) == text) }

    #expect(ShutterTime.steps == ShutterTime.steps.sorted())
    for (i, step) in ShutterTime.steps.enumerated() { #expect(ShutterTime.nearestStep(to: step) == i) }
    // No two steps read the same.
    #expect(Set(ShutterTime.steps.map(ShutterTime.text)).count == ShutterTime.steps.count)
    #expect(ShutterTime.steps.contains(0.1) && ShutterTime.steps.contains(1))
    #expect(ShutterTime.steps.last == 120)
    #expect(ShutterTime.steps[ShutterTime.nearestStep(to: 600)] == 120)
    #expect(ShutterTime.steps[ShutterTime.nearestStep(to: 47.5)] == 50)
}

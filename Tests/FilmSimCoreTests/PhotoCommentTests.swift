import Foundation
import Testing
@testable import FilmSimCore

/// A comment on a photo: how it is stored, read back from older, newer and damaged catalogs, and searched.
@Suite struct PhotoCommentTests {
    private let fm = FileManager.default
    private let day = Date(timeIntervalSince1970: 1_800_000_000)

    private func withStore(_ body: (CatalogStore) throws -> Void) throws {
        let dir = fm.temporaryDirectory.appendingPathComponent("PhotoCommentTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        try body(CatalogStore(directory: dir))
    }

    private func edit(ev: Float) -> CatalogFrameEdit {
        CatalogFrameEdit(settings: DarkroomRecipe(id: "frame-edit", name: "Frame Edit", stockID: "liminal_640t", exposureEV: ev, seed: 1))
    }

    private func photo(_ name: String, id: UUID = UUID(), comment: PhotoComment? = nil) -> CatalogFrame {
        var history = EditHistory(baseline: edit(ev: 0), label: "Import", date: day)
        history.record(edit(ev: 1), label: "Exposure", date: day)
        return CatalogFrame(
            id: id, name: name, file: CatalogFileRef(path: "/tmp/\(name)", bookmark: nil), addedAt: day, edit: edit(ev: 1),
            history: history, flag: .pick, rating: 4, comment: comment, previewKey: "key \(name)"
        )
    }

    private func json(_ store: CatalogStore) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: store.catalogURL)) as? [String: Any])
    }

    /// Saves `catalog` after changing the JSON of one of its photos, and returns what was written.
    @discardableResult private func write(
        _ catalog: LatentCatalog, to store: CatalogStore, photo i: Int, _ change: (inout [String: Any]) -> Void
    ) throws -> Data {
        try store.save(catalog)
        var whole = try json(store)
        var frames = try #require(whole["frames"] as? [[String: Any]])
        change(&frames[i])
        whole["frames"] = frames
        let data = try JSONSerialization.data(withJSONObject: whole)
        try data.write(to: store.catalogURL)
        return data
    }

    private func copies(_ store: CatalogStore) throws -> [String] {
        try fm.contentsOfDirectory(atPath: store.directory.path).filter { $0.hasPrefix("catalog.corrupt-") }
    }

    @Test func aSchema3CatalogOpensWithNothingLostAndSavesAs4() throws {
        try withStore { store in
            let id = UUID(), rollID = UUID()
            func editJSON(_ ev: Int) -> String {
                """
                {"decodeMode": "camera", "highlightMode": "clip", "settings": {"schemaVersion": 1, "id": "frame-edit",
                "name": "Frame Edit", "stockID": "liminal_640t", "readout": "scanner", "gauge": "35mm", "exposureEV": \(ev),
                "scanContrast": 1, "halationScale": 1, "enableDIR": true, "grainScale": 1, "seed": 1}}
                """
            }
            let old = Data("""
                {"schemaVersion": 3, "activeFrameID": "\(id)",
                "frames": [{"id": "\(id)", "name": "a.dng", "file": {"path": "/tmp/a.dng"}, "addedAt": "2027-01-15T08:00:00Z",
                "fullWidth": 0, "fullHeight": 0, "flag": "pick", "rating": 4, "previewKey": "key a.dng", "edit": \(editJSON(1)),
                "history": {"cursor": 1, "steps": [
                {"label": "Import", "date": "2027-01-15T08:00:00Z", "edit": \(editJSON(0))},
                {"label": "Exposure", "date": "2027-01-15T08:00:00Z", "edit": \(editJSON(1))}]}}],
                "rolls": [{"id": "\(rollID)", "name": "Trip", "frameIDs": ["\(id)"]}]}
                """.utf8)
            try old.write(to: store.catalogURL)

            let result = store.load()
            #expect(result.warning == nil)
            #expect(!result.isReadOnly)
            #expect(result.catalog.frames == [photo("a.dng", id: id)])
            #expect(result.catalog.frames.first?.comment == nil)
            #expect(result.catalog.activeFrameID == id)
            #expect(result.catalog.rolls == [CatalogRoll(id: rollID, name: "Trip", frameIDs: [id])])
            #expect(try Data(contentsOf: store.backupURL) == old)

            var catalog = result.catalog
            catalog.schemaVersion = LatentCatalog.currentSchemaVersion
            try store.save(catalog)
            #expect(try json(store)["schemaVersion"] as? Int == 4)
            let again = store.load()
            #expect(again.warning == nil && !again.isReadOnly)
            #expect(again.catalog == catalog)
        }
    }

    @Test func commentsOfBothAuthorsComeBackAsSaved() throws {
        try withStore { store in
            let catalog = LatentCatalog(frames: [
                photo("a.dng", comment: PhotoComment("Sharp eyes,\nkeep", by: .user)),
                photo("b.dng", comment: PhotoComment("Blurred", by: .agent)),
                photo("c.dng"),
            ])
            try store.save(catalog)
            let result = store.load()
            #expect(result.warning == nil && !result.isReadOnly)
            #expect(result.catalog == catalog)
            let frames = try #require(try json(store)["frames"] as? [[String: Any]])
            #expect(frames[0]["comment"] as? [String: String] == ["text": "Sharp eyes,\nkeep", "author": "user"])
            #expect(frames[1]["comment"] as? [String: String] == ["text": "Blurred", "author": "agent"])
            #expect(frames[2]["comment"] == nil)
        }
    }

    @Test func blankTextIsNoCommentAndBlanksAroundTextAreCut() {
        #expect(PhotoComment("", by: .user) == nil)
        #expect(PhotoComment(" \n\t ", by: .agent) == nil)
        let comment = PhotoComment(" \n two\n\nlines  here \t\n", by: .agent)
        #expect(comment?.text == "two\n\nlines  here")
        #expect(comment?.author == .agent)
    }

    @Test func aCommentThatCannotBeReadCostsOnlyItself() throws {
        let damaged: [Any] = [["text": 5, "author": "user"], ["text": "x", "author": "robot"], ["text": "x"], "text"]
        for bad in damaged {
            try withStore { store in
                let catalog = LatentCatalog(frames: [
                    photo("a.dng", comment: PhotoComment("lost", by: .user)),
                    photo("b.dng", comment: PhotoComment("kept", by: .agent)),
                ])
                let original = try write(catalog, to: store, photo: 0) { $0["comment"] = bad }
                let result = store.load()
                #expect(!result.isReadOnly, "\(bad)")
                var expected = catalog.frames[0]
                expected.comment = nil
                #expect(result.catalog.frames == [expected, catalog.frames[1]], "\(bad)")
                #expect(result.warning?.contains("couldn't be read for: a.dng.") == true, "\(bad): \(result.warning ?? "nil")")
                let copy = try #require(try copies(store).first, "\(bad)")
                #expect(result.warning?.contains(copy) == true)
                #expect(try Data(contentsOf: store.directory.appendingPathComponent(copy)) == original)
            }
        }
    }

    @Test func aCommentSurvivesDamageElsewhereInItsPhoto() throws {
        for key in ["flag", "rating", "edit", "history", "capture"] {
            try withStore { store in
                let comment = PhotoComment("still here", by: .agent)
                let catalog = LatentCatalog(frames: [photo("a.dng", comment: comment)])
                try write(catalog, to: store, photo: 0) { $0[key] = [1] }
                let result = store.load()
                #expect(result.warning != nil, "\(key)")
                #expect(result.catalog.frames.first?.comment == comment, "\(key)")
            }
        }
    }

    @Test func aNewerCatalogShowsItsCommentsAndStaysAsItIs() throws {
        try withStore { store in
            var catalog = LatentCatalog(frames: [photo("a.dng", comment: PhotoComment("from later", by: .agent))])
            catalog.schemaVersion = 5
            try store.save(catalog)
            let data = try Data(contentsOf: store.catalogURL)
            let result = store.load()
            #expect(result.isReadOnly)
            #expect(result.warning != nil)
            #expect(result.catalog.frames.first?.comment == catalog.frames[0].comment)
            #expect(try Data(contentsOf: store.catalogURL) == data)
        }
    }

    @Test func searchFindsCommentsAndStillFindsNames() {
        func item(_ name: String, _ comment: String? = nil) -> LibraryPhoto {
            LibraryPhoto(id: UUID(), name: name, folder: "/a", date: day, addedAt: day, comment: comment)
        }
        let items = [item("harbour.dng"), item("b.dng", "Fog over the HARBOUR"), item("c.dng", "nothing to see"), item("d.dng")]
        var filter = LibraryFilter()
        filter.search = "Harbour"
        #expect(items.map(filter.matches) == [true, true, false, false])
        let sections = LibraryQuery.sections(items: items, source: .all, rolls: [], filter: filter, sort: .name, groupByDay: false)
        #expect(sections.flatMap(\.ids) == [items[1].id, items[0].id])
        filter.search = "fOg"
        #expect(items.map(filter.matches) == [false, true, false, false])
    }
}

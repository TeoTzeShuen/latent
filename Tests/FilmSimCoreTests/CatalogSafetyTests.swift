import Foundation
import Testing
@testable import FilmSimCore

/// A catalog that is damaged, unreadable or odd must not lose or block anything.
@Suite struct CatalogSafetyTests {
    private let fm = FileManager.default
    private let day = Date(timeIntervalSince1970: 1_800_000_000)

    private func withStore(_ body: (CatalogStore) throws -> Void) throws {
        let dir = fm.temporaryDirectory.appendingPathComponent("CatalogSafetyTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? fm.removeItem(at: dir)
        }
        try body(CatalogStore(directory: dir))
    }

    private func edit(ev: Float) -> CatalogFrameEdit {
        CatalogFrameEdit(settings: DarkroomRecipe(id: "frame-edit", name: "Frame Edit", stockID: "liminal_640t", exposureEV: ev, seed: 1))
    }

    /// Edited, flagged and rated photos.
    private func photo(_ name: String, id: UUID = UUID()) -> CatalogFrame {
        var history = EditHistory(baseline: edit(ev: 0), label: "Import", date: day)
        history.record(edit(ev: 1), label: "Exposure", date: day)
        return CatalogFrame(
            id: id, name: name, file: CatalogFileRef(path: "/tmp/\(name)", bookmark: nil), addedAt: day, edit: edit(ev: 1),
            history: history, flag: .pick, rating: 4, previewKey: "key \(name)"
        )
    }

    /// Saves `catalog` after changing its JSON, and returns what was written.
    @discardableResult private func write(
        _ catalog: LatentCatalog, to store: CatalogStore, _ change: (inout [String: Any]) -> Void
    ) throws -> Data {
        try store.save(catalog)
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: store.catalogURL)) as? [String: Any])
        change(&json)
        let data = try JSONSerialization.data(withJSONObject: json)
        try data.write(to: store.catalogURL)
        return data
    }

    private func changeFrame(_ json: inout [String: Any], _ i: Int, _ change: (inout [String: Any]) -> Void) {
        var frames = json["frames"] as! [Any]
        var frame = frames[i] as! [String: Any]
        change(&frame)
        frames[i] = frame
        json["frames"] = frames
    }

    private func copies(_ store: CatalogStore) throws -> [String] {
        try fm.contentsOfDirectory(atPath: store.directory.path).filter { $0.hasPrefix("catalog.corrupt-") }.sorted()
    }

    // MARK: - A7-7

    @Test func onePhotoThatCannotBeReadLeavesTheOthersAlone() throws {
        try withStore { store in
            var catalog = LatentCatalog(frames: ["a.dng", "b.dng", "c.dng", "d.dng"].map { photo($0) })
            catalog.activeFrameID = catalog.frames[0].id
            catalog.rolls = [CatalogRoll(name: "Trip", frameIDs: catalog.frames.map(\.id)), CatalogRoll(name: "Odd")]
            try store.save(catalog)
            _ = store.load()
            let backup = try Data(contentsOf: store.backupURL)
            let original = try write(catalog, to: store) { json in
                changeFrame(&json, 1) { $0["file"] = 5 }
                changeFrame(&json, 2) {
                    var edit = $0["edit"] as! [String: Any]
                    edit["highlightMode"] = "from a later build"
                    $0["edit"] = edit
                }
                changeFrame(&json, 3) { $0["history"] = ["steps": "?"] }
                var frames = json["frames"] as! [Any]
                frames += [NSNull(), "text"]
                json["frames"] = frames
                var rolls = json["rolls"] as! [[String: Any]]
                rolls[1]["id"] = 7
                json["rolls"] = rolls
            }

            let result = store.load()
            #expect(!result.isReadOnly)
            #expect(result.catalog.frames.map(\.name) == ["a.dng", "c.dng", "d.dng"])
            #expect(result.catalog.frames[0] == catalog.frames[0])
            var c = catalog.frames[2]
            c.edit = nil
            #expect(result.catalog.frames[1] == c)
            var d = catalog.frames[3]
            d.history = nil
            #expect(result.catalog.frames[2] == d)
            #expect(result.catalog.activeFrameID == catalog.activeFrameID)
            #expect(result.catalog.rolls.map(\.name) == ["Trip"])
            #expect(result.catalog.rolls.first?.frameIDs == result.catalog.frames.map(\.id))
            let warning = try #require(result.warning)
            for part in ["left out: b.dng and 2 more.", "settings couldn't be read and were reset for: c.dng.",
                         "history couldn't be read and was reset for: d.dng.", "left out: Odd."] {
                #expect(warning.contains(part), "\(part) in \(warning)")
            }

            let copy = try #require(try copies(store).first)
            #expect(warning.contains(copy))
            #expect(try Data(contentsOf: store.directory.appendingPathComponent(copy)) == original)
            #expect(try Data(contentsOf: store.backupURL) == backup)
            #expect(try Data(contentsOf: store.catalogURL) == original)
            #expect(!store.canPrune(after: result))
            // A launch that doesn't get to save needs no second copy.
            _ = store.load()
            #expect(try copies(store) == [copy])
        }
    }

    /// The window shows eight lines, and the lists of names can fill them.
    @Test func whereTheOriginalIsComesBeforeTheLists() throws {
        func expectEarly(_ warning: String?, _ start: String, _ copy: String) {
            #expect(warning?.hasPrefix("\(start) The original file was kept as \(copy). Photos that couldn't be read") == true, "\(warning ?? "nil")")
        }
        try withStore { store in
            let catalog = LatentCatalog(frames: ["a.dng", "b.dng"].map { photo($0) })
            let partly = try write(catalog, to: store) { json in changeFrame(&json, 0) { $0["file"] = 5 } }
            let fromMain = store.load().warning
            let copy = try #require(try copies(store).first)
            expectEarly(fromMain, "Parts of the catalog were damaged.", copy)

            // The backup of a damaged catalog, damaged too.
            try partly.write(to: store.backupURL)
            try Data("broken".utf8).write(to: store.catalogURL)
            let fromBackup = store.load().warning
            let aside = try #require(try copies(store).first { $0 != copy })
            expectEarly(fromBackup, "The catalog was damaged and has been restored from backup. The damaged file was kept as \(aside).", copy)

            // No copy can be made.
            try partly.write(to: store.catalogURL)
            for name in try copies(store) { try fm.removeItem(at: store.directory.appendingPathComponent(name)) }
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: store.directory.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path) }
            #expect(store.load().warning?.hasPrefix("Parts of the catalog were damaged. Changes made here won't be saved") == true)
        }
    }

    @Test func everySmallPartOfAPhotoCanBeUnreadable() throws {
        for key in ["name", "brackets", "addedAt", "fullWidth", "flag", "rating", "importID", "capture", "previewKey"] {
            try withStore { store in
                let catalog = LatentCatalog(frames: [photo("a.dng"), photo("b.dng")])
                try write(catalog, to: store) { json in changeFrame(&json, 0) { $0[key] = [1] } }
                let result = store.load()
                #expect(result.catalog.frames.map(\.id) == catalog.frames.map(\.id), "\(key)")
                #expect(result.catalog.frames.map(\.name) == ["a.dng", "b.dng"], "\(key)")
                #expect(result.catalog.frames.first?.history == catalog.frames[0].history, "\(key)")
                #expect(result.warning?.contains("couldn't be read for: a.dng.") == true, "\(key)")
            }
        }
    }

    @Test func aCatalogWithoutAnyReadablePhotoIsDamaged() throws {
        for frames in [["?"], "?"] as [Any] {
            try withStore { store in
                let catalog = LatentCatalog(frames: [photo("a.dng")])
                try store.save(catalog)
                _ = store.load()
                try write(catalog, to: store) { $0["frames"] = frames }
                let result = store.load()
                #expect(result.catalog == catalog)
                #expect(result.warning?.contains("restored from backup") == true)
                #expect(!fm.fileExists(atPath: store.catalogURL.path))
            }
        }
    }

    @Test func aNewerOrReservedCatalogIsReadInPartWithoutTouchingTheDisk() throws {
        try withStore { store in
            var catalog = LatentCatalog(frames: [photo("a.dng"), photo("b.dng")])
            catalog.frames[1].comment = PhotoComment("from later", by: .agent)
            func files() throws -> [String: Data] {
                try Dictionary(uniqueKeysWithValues: fm.contentsOfDirectory(atPath: store.directory.path).map {
                    ($0, try Data(contentsOf: store.directory.appendingPathComponent($0)))
                })
            }
            try write(catalog, to: store) { changeFrame(&$0, 0) { $0["id"] = "?" } }
            var before = try files()
            let reserved = store.loadReadOnly()
            #expect(reserved.isReadOnly && reserved.catalog.frames == [catalog.frames[1]])
            #expect(try files() == before)

            try write(catalog, to: store) { json in
                json["schemaVersion"] = 99
                changeFrame(&json, 0) { $0["id"] = "?" }
            }
            before = try files()
            let newer = store.load()
            #expect(newer.isReadOnly && newer.catalog.frames == [catalog.frames[1]])
            #expect(try files() == before)
        }
    }

    @Test func aBackupThatIsReadInPartIsKeptToo() throws {
        try withStore { store in
            let catalog = LatentCatalog(frames: [photo("a.dng"), photo("b.dng")])
            let data = try write(catalog, to: store) { changeFrame(&$0, 0) { $0["file"] = 1 } }
            try fm.moveItem(at: store.catalogURL, to: store.backupURL)
            let result = store.load()
            #expect(result.catalog.frames.map(\.name) == ["b.dng"])
            #expect(try copies(store).map { try Data(contentsOf: store.directory.appendingPathComponent($0)) } == [data])
        }
    }

    // MARK: - A7-9

    @Test func aCatalogThatCannotBeReadNowStaysWhereItIs() throws {
        try withStore { store in
            let old = LatentCatalog(frames: [photo("a.dng")])
            try store.save(old)
            _ = store.load()
            let catalog = LatentCatalog(frames: [photo("a.dng"), photo("b.dng")])
            try store.save(catalog)
            let names = try fm.contentsOfDirectory(atPath: store.directory.path).sorted()
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: store.catalogURL.path)
            let result = store.load()
            #expect(result.isReadOnly)
            #expect(result.catalog == old)
            #expect(result.warning?.contains("permission") == true)
            #expect(result.warning?.contains("last backup") == true)
            #expect(!store.canPrune(after: result))
            #expect(try fm.contentsOfDirectory(atPath: store.directory.path).sorted() == names)
            // The next launch has it all again.
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.catalogURL.path)
            #expect(store.load().catalog == catalog)
        }
    }

    @Test func anUnreadableFolderOrBackupIsNotAnEmptyCatalog() throws {
        try withStore { store in
            let catalog = LatentCatalog(frames: [photo("a.dng")])
            try store.save(catalog)
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: store.directory.path)
            #expect(store.load().isReadOnly)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)

            // The backup is all there is, or all that is good.
            for damaged in [false, true] {
                try? fm.removeItem(at: store.catalogURL)
                try store.save(catalog)
                _ = store.load()
                if damaged { try Data("?".utf8).write(to: store.catalogURL) } else { try fm.removeItem(at: store.catalogURL) }
                try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: store.backupURL.path)
                let result = store.load()
                #expect(result.isReadOnly && result.catalog.frames.isEmpty)
                try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.backupURL.path)
                #expect(store.load().catalog == catalog)
            }
        }
    }

    @Test func aDamagedCatalogThatCannotBeKeptIsNotOverwritten() throws {
        try withStore { store in
            let catalog = LatentCatalog(frames: [photo("a.dng"), photo("b.dng")])
            try store.save(catalog)
            _ = store.load()
            for damaged in [true, false] {
                let data = damaged ? Data("broken".utf8) : try write(catalog, to: store) { changeFrame(&$0, 0) { $0["file"] = 1 } }
                try data.write(to: store.catalogURL)
                // Files in the folder can be read, but not added, moved or replaced.
                try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: store.directory.path)
                let result = store.load()
                #expect(result.isReadOnly)
                #expect(result.catalog.frames.map(\.name) == (damaged ? ["a.dng", "b.dng"] : ["b.dng"]))
                #expect(result.warning?.contains("won't be saved") == true)
                #expect(try Data(contentsOf: store.catalogURL) == data)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
            }
        }
    }

    // MARK: - A7-8

    @Test func whatValidationDropsIsKeptOnce() throws {
        try withStore { store in
            var catalog = LatentCatalog(frames: [photo("a.dng"), photo("b.dng")])
            try store.save(catalog)
            _ = store.load()
            let backup = try Data(contentsOf: store.backupURL)
            catalog.frames[0].edit?.settings.scanContrast = 0
            try store.save(catalog)
            let original = try Data(contentsOf: store.catalogURL)

            let first = store.load()
            #expect(first.catalog.frames[0].edit == nil && !first.isReadOnly)
            #expect(try Data(contentsOf: store.backupURL) == backup)
            let kept = try copies(store)
            #expect(kept.count == 1)
            #expect(first.warning?.contains(try #require(kept.first)) == true)

            // Two more launches, each saving on quit.
            for _ in 0..<2 {
                try store.save(first.catalog)
                #expect(store.load().warning == nil)
            }
            #expect(try copies(store) == kept)
            #expect(try Data(contentsOf: store.directory.appendingPathComponent(kept[0])) == original)
        }
    }

    // MARK: - A7-12

    @Test func photosWithTheSameIDAreSeparated() throws {
        try withStore { store in
            let a = photo("a.dng"), other = photo("b.dng", id: a.id)
            // A merged photo starts with the same file and is still another photo.
            var merged = photo("a (HDR)", id: a.id)
            merged.file = a.file
            merged.brackets = [a.file, other.file]
            let roll = CatalogRoll(name: "Trip", frameIDs: [a.id])
            try store.save(LatentCatalog(activeFrameID: a.id, frames: [a, other, a, merged, other], rolls: [roll]))

            let result = store.load()
            let frames = result.catalog.frames
            #expect(frames.map(\.name) == ["a.dng", "b.dng", "a (HDR)"])
            #expect(Set(frames.map(\.id)).count == 3)
            #expect(frames.first == a)
            #expect(frames.dropFirst().allSatisfy { $0.previewKey == nil && $0.edit == a.edit && $0.rating == 4 })
            #expect(result.catalog.rolls == [roll])
            #expect(result.warning?.contains("kept once: a.dng, b.dng.") == true)
            #expect(result.warning?.contains("separated from it: b.dng, a (HDR).") == true)
            #expect(try copies(store).count == 1)
        }
    }

    @Test func longListsOfNamesAreCut() {
        #expect(CatalogStore.list(["a", "b"]) == "a, b")
        #expect(CatalogStore.list(["a", nil, "b", "c", "d", "e", "f"]) == "a, b, c, d, e and 2 more")
        #expect(CatalogStore.list([nil]) == "1 without a name")
    }
}

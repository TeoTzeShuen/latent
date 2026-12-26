import Darwin
import Foundation
import Testing
@testable import FilmSimCore

/// Catalog schema version 5 (`agentMayEdit`, `agentEdit`) and the read-only update check, copy, load, save flow.
@Suite struct CatalogUpdateTests {
    private let fm = FileManager.default
    private let day = Date(timeIntervalSince1970: 1_800_000_000)

    private func withStore(_ body: (CatalogStore) throws -> Void) throws {
        let dir = fm.temporaryDirectory.appendingPathComponent("CatalogUpdateTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? fm.removeItem(at: dir)
        }
        try body(CatalogStore(directory: dir))
    }

    private func makeEdit(ev: Float, stock: String = "liminal_640t", crop: FrameCrop? = nil) -> CatalogFrameEdit {
        CatalogFrameEdit(
            settings: DarkroomRecipe(id: "frame-edit", name: "Frame Edit", stockID: stock, exposureEV: ev, seed: 1),
            crop: crop
        )
    }

    private func makeHistory(steps: Int, baseEV: Float = 0) -> EditHistory {
        var history = EditHistory(baseline: makeEdit(ev: baseEV), label: "Import", date: day)
        for i in 1..<steps {
            history.record(makeEdit(ev: baseEV + Float(i) * 0.25), label: "Step \(i)", date: day.addingTimeInterval(Double(i)))
        }
        return history
    }

    private func makeAgentEdit(beforeEdit: CatalogFrameEdit? = nil, afterEdit: CatalogFrameEdit? = nil, historySteps: Int = 2) -> AgentEdit {
        let before = AgentEdit.State(
            flag: .pick,
            rating: 3,
            comment: PhotoComment("user note", by: .user),
            edit: beforeEdit ?? makeEdit(ev: 0)
        )
        let after = AgentEdit.State(
            flag: .reject,
            rating: 2,
            comment: PhotoComment("agent note", by: .agent),
            edit: afterEdit ?? makeEdit(ev: 1)
        )
        return AgentEdit(before: before, historyBefore: makeHistory(steps: historySteps), after: after, date: day.addingTimeInterval(60))
    }

    private func makePhoto(_ name: String, id: UUID = UUID(), agentMayEdit: Bool? = nil, agentEdit: AgentEdit? = nil) -> CatalogFrame {
        CatalogFrame(
            id: id,
            name: name,
            file: CatalogFileRef(path: "/tmp/\(name)", bookmark: nil),
            addedAt: day,
            edit: makeEdit(ev: 1),
            history: makeHistory(steps: 2),
            flag: .pick,
            rating: 4,
            comment: PhotoComment("keep", by: .user),
            previewKey: "key \(name)",
            agentMayEdit: agentMayEdit,
            agentEdit: agentEdit
        )
    }

    private func snapshot(_ dir: URL) throws -> [(name: String, data: Data, mtime: Date?)] {
        let names = try fm.contentsOfDirectory(atPath: dir.path).sorted()
        return try names.map { name in
            let url = dir.appendingPathComponent(name)
            let attrs = try fm.attributesOfItem(atPath: url.path)
            return (name, try Data(contentsOf: url), attrs[.modificationDate] as? Date)
        }
    }

    private func versionCopies(_ store: CatalogStore, version: Int) throws -> [String] {
        let prefix = "catalog-v\(version)-"
        return try fm.contentsOfDirectory(atPath: store.directory.path).filter { $0.hasPrefix(prefix) }.sorted()
    }

    private func corruptCopies(_ store: CatalogStore) throws -> [String] {
        try fm.contentsOfDirectory(atPath: store.directory.path).filter { $0.hasPrefix("catalog.corrupt-") }.sorted()
    }

    private func json(_ url: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    @discardableResult
    private func mutateFrame(_ catalog: LatentCatalog, in store: CatalogStore, index: Int = 0, _ change: (inout [String: Any]) -> Void) throws -> Data {
        try store.save(catalog)
        var whole = try json(store.catalogURL)
        var frames = try #require(whole["frames"] as? [[String: Any]])
        change(&frames[index])
        whole["frames"] = frames
        let data = try JSONSerialization.data(withJSONObject: whole)
        try data.write(to: store.catalogURL)
        return data
    }

    private func stampDate() -> Date {
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = TimeZone.current
        comps.year = 2026
        comps.month = 12
        comps.day = 26
        comps.hour = 15
        comps.minute = 30
        comps.second = 0
        return comps.date!
    }

    // MARK: - Step 1: Fields, salvage, validation

    @Test func agentFieldsRoundTripAndAreOmittedWhenNil() throws {
        try withStore { store in
            let agentEdit = makeAgentEdit()
            let catalog = LatentCatalog(frames: [
                makePhoto("a.dng", agentMayEdit: true, agentEdit: agentEdit),
                makePhoto("b.dng", agentMayEdit: nil, agentEdit: nil),
            ])
            try store.save(catalog)
            let loaded = store.load()
            #expect(loaded.warning == nil && !loaded.isReadOnly)
            #expect(loaded.catalog.schemaVersion == 5)
            #expect(loaded.catalog == catalog)

            let frames = try #require(try json(store.catalogURL)["frames"] as? [[String: Any]])
            #expect(frames[0]["agentMayEdit"] as? Bool == true)
            #expect(frames[0]["agentEdit"] != nil)
            #expect(frames[1]["agentMayEdit"] == nil)
            #expect(frames[1]["agentEdit"] == nil)
        }
    }

    @Test func unreadableAgentFieldsDropOnlyTheBadField() throws {
        for key in ["agentMayEdit", "agentEdit"] {
            try withStore { store in
                let catalog = LatentCatalog(frames: [
                    makePhoto("a.dng", agentMayEdit: true, agentEdit: makeAgentEdit()),
                    makePhoto("b.dng", agentMayEdit: true, agentEdit: makeAgentEdit()),
                ])
                let original = try mutateFrame(catalog, in: store) { $0[key] = "not-valid" }
                let result = store.load()
                #expect(!result.isReadOnly, "\(key)")
                var expected = catalog.frames[0]
                if key == "agentMayEdit" { expected.agentMayEdit = nil } else { expected.agentEdit = nil }
                #expect(result.catalog.frames == [expected, catalog.frames[1]], "\(key)")
                #expect(result.warning?.contains("couldn't be read for: a.dng.") == true, "\(key): \(result.warning ?? "nil")")
                let copy = try #require(try corruptCopies(store).first)
                #expect(try Data(contentsOf: store.directory.appendingPathComponent(copy)) == original)
            }
        }
    }

    @Test func invalidAgentEditIsDroppedAloneWithWarning() throws {
        let invalidEdit = makeEdit(ev: 99) // out of DarkroomRecipe range
        let badCrop = FrameCrop(angle: 80)
        let badCropEdit = makeEdit(ev: 0, crop: badCrop)
        let badHistorySettings = EditHistory(baseline: invalidEdit, label: "Bad", date: day)
        let badHistoryCrop = EditHistory(baseline: badCropEdit, label: "BadCrop", date: day)

        let cases: [(String, AgentEdit)] = [
            ("before settings", AgentEdit(before: .init(edit: invalidEdit), after: .init(edit: makeEdit(ev: 0)), date: day)),
            ("after settings", AgentEdit(before: .init(edit: makeEdit(ev: 0)), after: .init(edit: invalidEdit), date: day)),
            ("before crop", AgentEdit(before: .init(edit: badCropEdit), after: .init(edit: makeEdit(ev: 0)), date: day)),
            ("after crop", AgentEdit(before: .init(edit: makeEdit(ev: 0)), after: .init(edit: badCropEdit), date: day)),
            ("historyBefore settings", AgentEdit(before: .init(edit: makeEdit(ev: 0)), historyBefore: badHistorySettings, after: .init(edit: makeEdit(ev: 0)), date: day)),
            ("historyBefore crop", AgentEdit(before: .init(edit: makeEdit(ev: 0)), historyBefore: badHistoryCrop, after: .init(edit: makeEdit(ev: 0)), date: day)),
        ]

        for (label, badAgentEdit) in cases {
            try withStore { store in
                var frame = makePhoto("a.dng", agentMayEdit: true, agentEdit: badAgentEdit)
                // Verify validation still runs even when frame.edit is nil.
                if label == "before settings" { frame.edit = nil }
                let catalog = LatentCatalog(frames: [frame, makePhoto("b.dng", agentEdit: makeAgentEdit())])
                try store.save(catalog)
                let original = try Data(contentsOf: store.catalogURL)

                let result = store.load()
                #expect(!result.isReadOnly, "\(label)")
                #expect(result.catalog.frames.count == 2, "\(label)")
                var expected = frame
                expected.agentEdit = nil
                #expect(result.catalog.frames[0] == expected, "\(label)")
                #expect(result.catalog.frames[1] == catalog.frames[1], "\(label)")
                let warning = try #require(result.warning, "\(label)")
                #expect(warning.contains("a.dng"), "\(label): \(warning)")
                let copy = try #require(try corruptCopies(store).first, "\(label)")
                #expect(try Data(contentsOf: store.directory.appendingPathComponent(copy)) == original, "\(label)")
            }
        }
    }

    // MARK: - Step 2: pendingUpdate & update

    @Test func versions1Through4AreDetectedAndUpdatedTo5() throws {
        for version in [1, 2, 3, 4] {
            try withStore { store in
                let frame = makePhoto("v\(version).dng")
                var catalog = LatentCatalog(schemaVersion: version, frames: [frame])
                catalog.activeFrameID = frame.id
                let data = try {
                    try store.save(catalog)
                    return try Data(contentsOf: store.catalogURL)
                }()
                let sourceURL: URL
                if version == 1 {
                    try fm.moveItem(at: store.catalogURL, to: store.legacyCatalogURL)
                    sourceURL = store.legacyCatalogURL
                } else {
                    sourceURL = store.catalogURL
                }

                let dirMTimeBefore = try fm.attributesOfItem(atPath: store.directory.path)[.modificationDate] as? Date
                let snapBefore = try snapshot(store.directory)

                #expect(store.reserve())
                let pending = try #require(store.pendingUpdate(), "v\(version)")
                #expect(pending == CatalogUpdate(sourceURL: sourceURL, fromVersion: version, photoCount: 1))

                // Nothing on disk changed (bytes or modification dates).
                let snapAfter = try snapshot(store.directory)
                let dirMTimeAfter = try fm.attributesOfItem(atPath: store.directory.path)[.modificationDate] as? Date
                #expect(dirMTimeAfter == dirMTimeBefore, "v\(version) dir mtime")
                #expect(snapAfter.count == snapBefore.count, "v\(version) count")
                for (a, b) in zip(snapBefore, snapAfter) {
                    #expect(a.name == b.name && a.data == b.data && a.mtime == b.mtime, "v\(version) \(a.name)")
                }

                let updated = try store.update(from: pending, now: stampDate())
                #expect(!updated.isReadOnly && updated.warning == nil)
                #expect(updated.catalog.schemaVersion == 5)
                #expect(updated.catalog.frames == [frame])
                #expect(try json(store.catalogURL)["schemaVersion"] as? Int == 5)
                #expect(store.pendingUpdate() == nil)
                #expect(store.canPrune(after: updated))

                let copies = try versionCopies(store, version: version)
                #expect(copies == ["catalog-v\(version)-20261226-153000.json"])
                #expect(try Data(contentsOf: store.directory.appendingPathComponent(copies[0])) == data)
            }
        }
    }

    @Test func damagedMainUsesBackupVersionAndLegacyFallbackRules() throws {
        // Damaged main + v4 backup -> reports v4 from backup, copies backup, moves damaged aside, saves v5.
        try withStore { store in
            let frame = makePhoto("b.dng")
            let v4 = LatentCatalog(schemaVersion: 4, frames: [frame])
            try store.save(v4)
            let v4Data = try Data(contentsOf: store.catalogURL)
            try fm.moveItem(at: store.catalogURL, to: store.backupURL)
            try Data("broken".utf8).write(to: store.catalogURL)

            let pending = try #require(store.pendingUpdate())
            #expect(pending == CatalogUpdate(sourceURL: store.backupURL, fromVersion: 4, photoCount: 1))
            let result = try store.update(from: pending, now: stampDate())
            #expect(!result.isReadOnly)
            #expect(result.catalog.schemaVersion == 5)
            #expect(result.catalog.frames == [frame])
            #expect(result.warning?.contains("restored from backup") == true)
            #expect(try corruptCopies(store).count == 1)
            let copies = try versionCopies(store, version: 4)
            #expect(copies.count == 1)
            #expect(try Data(contentsOf: store.directory.appendingPathComponent(copies[0])) == v4Data)
            #expect(try json(store.catalogURL)["schemaVersion"] as? Int == 5)
        }

        // Damaged main + v5 backup -> nil.
        try withStore { store in
            try store.save(LatentCatalog(schemaVersion: 5, frames: [makePhoto("c.dng")]))
            try fm.moveItem(at: store.catalogURL, to: store.backupURL)
            try Data("broken".utf8).write(to: store.catalogURL)
            #expect(store.pendingUpdate() == nil)
        }

        // Damaged main + no backup + non-empty v1 legacy -> reports v1.
        try withStore { store in
            try store.save(LatentCatalog(schemaVersion: 1, frames: [makePhoto("l.dng")]))
            try fm.moveItem(at: store.catalogURL, to: store.legacyCatalogURL)
            try Data("broken".utf8).write(to: store.catalogURL)
            let pending = try #require(store.pendingUpdate())
            #expect(pending == CatalogUpdate(sourceURL: store.legacyCatalogURL, fromVersion: 1, photoCount: 1))
        }

        // Damaged main + no backup + empty v1 legacy -> nil (matches load()).
        try withStore { store in
            try store.save(LatentCatalog(schemaVersion: 1, frames: []))
            try fm.moveItem(at: store.catalogURL, to: store.legacyCatalogURL)
            try Data("broken".utf8).write(to: store.catalogURL)
            #expect(store.pendingUpdate() == nil)
        }
    }

    @Test func noUpdateWhenFirstRunCurrentNewerOrUnreadable() throws {
        // First run (empty dir).
        try withStore { store in
            #expect(store.pendingUpdate() == nil)
        }
        // Current (v5).
        try withStore { store in
            try store.save(LatentCatalog(schemaVersion: 5, frames: [makePhoto("a.dng")]))
            #expect(store.pendingUpdate() == nil)
        }
        // Newer (v6).
        try withStore { store in
            try store.save(LatentCatalog(schemaVersion: 6, frames: [makePhoto("a.dng")]))
            #expect(store.pendingUpdate() == nil)
        }
        // Unreadable catalog-v2.json.
        try withStore { store in
            try store.save(LatentCatalog(schemaVersion: 4, frames: [makePhoto("a.dng")]))
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: store.catalogURL.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.catalogURL.path) }
            #expect(store.pendingUpdate() == nil)
        }
    }

    @Test func identicalCopyIsReusedAndDifferentBytesSuffix2() throws {
        try withStore { store in
            let v4 = LatentCatalog(schemaVersion: 4, frames: [makePhoto("a.dng")])
            try store.save(v4)
            let original = try Data(contentsOf: store.catalogURL)
            let pending = try #require(store.pendingUpdate())
            let now = stampDate()

            _ = try store.update(from: pending, now: now)
            #expect(try versionCopies(store, version: 4) == ["catalog-v4-20261226-153000.json"])

            // Restore the identical v4 bytes and run update again: reuses existing copy.
            try original.write(to: store.catalogURL)
            _ = try store.update(from: pending, now: now)
            #expect(try versionCopies(store, version: 4) == ["catalog-v4-20261226-153000.json"])

            // Different v4 bytes at the same timestamp: writes -2.
            let v4b = LatentCatalog(schemaVersion: 4, frames: [makePhoto("a.dng"), makePhoto("b.dng")])
            try store.save(v4b)
            let modified = try Data(contentsOf: store.catalogURL)
            let pending2 = try #require(store.pendingUpdate())
            _ = try store.update(from: pending2, now: now)
            let copies = try versionCopies(store, version: 4)
            #expect(copies == ["catalog-v4-20261226-153000-2.json", "catalog-v4-20261226-153000.json"])
            #expect(try Data(contentsOf: store.directory.appendingPathComponent(copies[0])) == modified)
            #expect(try Data(contentsOf: store.directory.appendingPathComponent(copies[1])) == original)
        }
    }

    @Test func failedCopyOrSaveLeavesOldFileIntact() throws {
        // Failed copy (unwritable directory, no existing copy).
        try withStore { store in
            try store.save(LatentCatalog(schemaVersion: 4, frames: [makePhoto("a.dng")]))
            let original = try Data(contentsOf: store.catalogURL)
            let pending = try #require(store.pendingUpdate())

            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: store.directory.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path) }

            #expect(throws: Error.self) { _ = try store.update(from: pending, now: stampDate()) }
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
            #expect(try Data(contentsOf: store.catalogURL) == original)
            #expect(try versionCopies(store, version: 4).isEmpty)
        }

        // Failed save (identical copy already present + unwritable directory).
        try withStore { store in
            try store.save(LatentCatalog(schemaVersion: 4, frames: [makePhoto("a.dng")]))
            let original = try Data(contentsOf: store.catalogURL)
            let copyURL = store.directory.appendingPathComponent("catalog-v4-20261226-153000.json")
            try original.write(to: copyURL)
            let pending = try #require(store.pendingUpdate())

            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: store.directory.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path) }

            #expect(throws: Error.self) { _ = try store.update(from: pending, now: stampDate()) }
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
            #expect(try Data(contentsOf: store.catalogURL) == original)
        }

        // Failed save via UF_IMMUTABLE on catalogURL.
        try withStore { store in
            try store.save(LatentCatalog(schemaVersion: 4, frames: [makePhoto("a.dng")]))
            let original = try Data(contentsOf: store.catalogURL)
            let pending = try #require(store.pendingUpdate())

            try #require(chflags(store.catalogURL.path, UInt32(UF_IMMUTABLE)) == 0)
            defer { chflags(store.catalogURL.path, 0) }

            #expect(throws: Error.self) { _ = try store.update(from: pending, now: stampDate()) }
            #expect(try Data(contentsOf: store.catalogURL) == original)
            let copies = try versionCopies(store, version: 4)
            #expect(copies.count == 1)
            #expect(try Data(contentsOf: store.directory.appendingPathComponent(copies[0])) == original)
        }

        // Damaged main + v4 backup + failed save preserves both damaged main and backup, then retry succeeds.
        try withStore { store in
            let frame = makePhoto("b.dng")
            try store.save(LatentCatalog(schemaVersion: 4, frames: [frame]))
            let backupData = try Data(contentsOf: store.catalogURL)
            try fm.moveItem(at: store.catalogURL, to: store.backupURL)
            let brokenData = Data("broken".utf8)
            try brokenData.write(to: store.catalogURL)
            let copyURL = store.directory.appendingPathComponent("catalog-v4-20261226-153000.json")
            try backupData.write(to: copyURL)
            let pending = try #require(store.pendingUpdate())

            // Make directory unwritable after copy already exists so move/save fails without losing data.
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: store.directory.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path) }
            #expect(throws: Error.self) { _ = try store.update(from: pending, now: stampDate()) }
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
            #expect(try Data(contentsOf: store.catalogURL) == brokenData)
            #expect(try Data(contentsOf: store.backupURL) == backupData)

            // Retry once writable succeeds and upgrades to v5.
            let recovered = try store.update(from: pending, now: stampDate())
            #expect(!recovered.isReadOnly && recovered.catalog.schemaVersion == 5)
            #expect(recovered.catalog.frames == [frame])
            #expect(try corruptCopies(store).count == 1)
            #expect(try json(store.catalogURL)["schemaVersion"] as? Int == 5)
        }

        // External replacement with v6 before clicking update refuses without writing a mislabeled v4 copy.
        try withStore { store in
            try store.save(LatentCatalog(schemaVersion: 4, frames: [makePhoto("a.dng")]))
            let pending = try #require(store.pendingUpdate())
            try store.save(LatentCatalog(schemaVersion: 6, frames: [makePhoto("newer.dng")]))
            let newerData = try Data(contentsOf: store.catalogURL)

            #expect(throws: CatalogUpdateError.self) { _ = try store.update(from: pending, now: stampDate()) }
            #expect(try versionCopies(store, version: 4).isEmpty)
            #expect(try Data(contentsOf: store.catalogURL) == newerData)
        }
    }

    // MARK: - Measurement

    @Test func measure1000PhotosWithAndWithoutAgentEdit() throws {
        func measure(withAgentEdit: Bool) throws -> (bytes: Int, saveMs: Double, loadMs: Double) {
            var result = (bytes: 0, saveMs: 0.0, loadMs: 0.0)
            try withStore { store in
                let frames = (0..<1000).map { i in
                    CatalogFrame(
                        name: String(format: "IMG_%04d.dng", i),
                        file: CatalogFileRef(path: String(format: "/photos/2026/IMG_%04d.dng", i), bookmark: nil),
                        addedAt: day,
                        fullWidth: 6000,
                        fullHeight: 4000,
                        edit: makeEdit(ev: 2.25),
                        history: makeHistory(steps: 10),
                        flag: .pick,
                        rating: 4,
                        comment: PhotoComment("Sample note", by: .agent),
                        previewKey: "key-\(i)",
                        agentMayEdit: withAgentEdit ? true : nil,
                        agentEdit: withAgentEdit ? makeAgentEdit(beforeEdit: makeEdit(ev: 0), afterEdit: makeEdit(ev: 2.25), historySteps: 10) : nil
                    )
                }
                let catalog = LatentCatalog(frames: frames)
                let clock = ContinuousClock()
                let saveElapsed = try clock.measure { try store.save(catalog) }
                let bytes = try Data(contentsOf: store.catalogURL).count
                var loaded: CatalogLoadResult?
                let loadElapsed = clock.measure { loaded = store.load() }
                #expect(loaded?.warning == nil && loaded?.catalog.frames.count == 1000)

                func ms(_ d: Duration) -> Double {
                    Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
                }
                result = (bytes, ms(saveElapsed), ms(loadElapsed))
            }
            return result
        }

        let without = try measure(withAgentEdit: false)
        let with = try measure(withAgentEdit: true)
        print(String(
            format: "MEASURE without: %d bytes (%.2f MB), save %.1f ms, load %.1f ms | with agentEdit: %d bytes (%.2f MB), save %.1f ms, load %.1f ms",
            without.bytes, Double(without.bytes) / (1024 * 1024), without.saveMs, without.loadMs,
            with.bytes, Double(with.bytes) / (1024 * 1024), with.saveMs, with.loadMs
        ))
        #expect(with.bytes > without.bytes)
    }
}

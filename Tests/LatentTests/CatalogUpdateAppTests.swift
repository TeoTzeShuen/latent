import AppKit
import CoreGraphics
import FilmSimCore
import Foundation
import SwiftUI
import Testing
@testable import Latent

extension WorkSafetyTests {
@MainActor @Suite struct CatalogUpdateAppTests {
    /// Holds the catalog folder lock like another running copy of Latent until released.
    private final class OtherCopy {
        private let fd: Int32
        init(_ dir: URL) throws {
            fd = open(dir.path, O_RDONLY)
            try #require(fd >= 0)
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        }
        deinit { close(fd) }
    }

    private struct EntrySnapshot: Equatable {
        let isDirectory: Bool
        let bytes: Data?
        let modified: Date?
    }

    private func snapshot(of root: URL) throws -> [String: EntrySnapshot] {
        let fm = FileManager.default
        let rootPath = root.standardizedFileURL.path
        var out: [String: EntrySnapshot] = [:]

        func record(_ url: URL, key: String) throws {
            let attrs = try fm.attributesOfItem(atPath: url.path)
            let isDir = (attrs[.type] as? FileAttributeType) == .typeDirectory
            let modified = attrs[.modificationDate] as? Date
            let bytes = isDir ? nil : try Data(contentsOf: url)
            out[key] = EntrySnapshot(isDirectory: isDir, bytes: bytes, modified: modified)
        }

        try record(root, key: ".")
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: []
        ) else {
            return out
        }
        for case let url as URL in enumerator {
            let full = url.standardizedFileURL.path
            let rel = full.hasPrefix(rootPath + "/") ? String(full.dropFirst(rootPath.count + 1)) : url.lastPathComponent
            try record(url, key: rel)
        }
        return out
    }

    private func makeFrame(id: UUID = UUID(), name: String = "photo.tif") -> CatalogFrame {
        CatalogFrame(
            id: id,
            name: name,
            file: CatalogFileRef(path: "/nowhere/\(name)", bookmark: nil),
            addedAt: Date(timeIntervalSince1970: 1_700_000_000),
            fullWidth: 600,
            fullHeight: 400
        )
    }

    private func writeJSON(_ catalog: LatentCatalog, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(catalog).write(to: url)
    }

    private func writeLegacyV1(frame: CatalogFrame, to dir: URL) throws {
        var catalog = LatentCatalog(schemaVersion: 1, frames: [frame])
        catalog.schemaVersion = 1
        try writeJSON(catalog, to: dir.appendingPathComponent("catalog.json"))
    }

    private func writePreviewFile(named name: String, in catalogDir: URL) throws {
        let previews = catalogDir.appendingPathComponent("Previews", isDirectory: true)
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        try Data("thumb-\(name)".utf8).write(to: previews.appendingPathComponent(name))
    }

    private func readSchemaVersion(at url: URL) throws -> Int {
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try #require(object["schemaVersion"] as? Int)
    }

    private func withSavedDefaults(_ keys: [String], _ body: () async throws -> Void) async throws {
        let defaults = UserDefaults.standard
        let saved: [String: Any?] = Dictionary(uniqueKeysWithValues: keys.map { ($0, defaults.object(forKey: $0)) })
        defer {
            for (key, value) in saved {
                if let value {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }
        try await body()
    }

    // MARK: - Nothing changed before the click

    @Test func nothingChangesBeforeConfirmingUpdateIncludingSettingsAndQuit() async throws {
        let photoID = UUID()
        var beforeSnapshot: [String: EntrySnapshot] = [:]

        let app = try await TestApp { dir in
            try writeJSON(
                LatentCatalog(schemaVersion: 4, frames: [makeFrame(id: photoID, name: "a.tif")]),
                to: dir.appendingPathComponent("catalog-v2.json")
            )
            try writePreviewFile(named: "\(photoID.uuidString).jpg", in: dir)
            try writePreviewFile(named: "\(UUID().uuidString).jpg", in: dir)
            beforeSnapshot = try snapshot(of: dir)
        }

        let model = app.model
        let pending = try #require(model.pendingCatalogUpdate)
        #expect(pending.fromVersion == 4)
        #expect(pending.photoCount == 1)
        #expect(model.frames.isEmpty)
        #expect(model.isLocked)
        #expect(!model.isAgentLocked)
        #expect(model.agent.startRefusal?.contains("update its catalog") == true)

        try await withSavedDefaults([
            DarkroomViewModel.showFilmStripKey,
            "groupByDay",
            DarkroomViewModel.proxyCacheCapacityKey,
        ]) {
            model.showFilmStrip.toggle()
            model.library.groupByDay.toggle()
            model.proxyCacheCapacity = 12
            model.agent.isAllowed = true

            model.scheduleCatalogSave()
            #expect(model.saveCatalogNow() == nil)
            let reply = model.shouldTerminate(quitUnsaved: { _ in
                Issue.record("quitUnsaved should not be called while waiting for catalog update")
                return false
            })
            #expect(reply == .terminateNow)
            model.saveCatalogIfChangedSinceQuitting()

            // Give any accidentally scheduled delayed save time to fire.
            try await Task.sleep(for: .milliseconds(1200))
        }

        let afterSnapshot = try snapshot(of: app.catalogDir)
        #expect(afterSnapshot == beforeSnapshot)
    }

    // MARK: - Menus & agent lock

    @Test func menusAreDisabledAndAgentCoverDoesNotAppearDuringCatalogUpdate() async throws {
        // A second film, which can't be imported once the app waits for the update.
        let otherStock = "test_stock_catalog_update"
        var stockFile: URL?
        defer { if let stockFile { try? FileManager.default.removeItem(at: stockFile) } }
        let app = try await TestApp { dir in
            let library = AddonLibrary.shared
            let url = library.stocksDirectory.appendingPathComponent("\(otherStock).latentstock")
            try FileManager.default.createDirectory(at: library.stocksDirectory, withIntermediateDirectories: true)
            try library.exportStockTemplate(from: "liminal_640t", to: url)
            stockFile = url
            var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            json["id"] = otherStock
            try JSONSerialization.data(withJSONObject: json).write(to: url)
            try writeJSON(
                LatentCatalog(schemaVersion: 4, frames: [makeFrame()]),
                to: dir.appendingPathComponent("catalog-v2.json")
            )
        }
        let model = app.model
        #expect(model.pendingCatalogUpdate != nil)
        #expect(model.isLocked)
        #expect(!model.isAgentLocked)
        #expect(model.undoCommand.run == nil)
        #expect(model.redoCommand.run == nil)
        #expect(model.exportCommand.run == nil)

        // Stock changes and file imports are refused while locked for update, without setting agent.notice.
        try #require(model.loadedStocks.contains { $0.profile.id == otherStock })
        let wasEnabled = model.isStockEnabled(otherStock)
        let originalDefault = model.defaultStockID
        model.setStock(otherStock, enabled: !wasEnabled)
        model.makeDefaultStock(otherStock)
        #expect(model.isStockEnabled(otherStock) == wasEnabled)
        #expect(model.defaultStockID == originalDefault)
        model.importFiles(urls: [try app.photo("blocked.tif", width: 600, height: 40)])
        #expect(model.agent.notice == nil)
        #expect(model.frames.isEmpty)

        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 700, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main-catalog-update")
        let spot = AgentLockSpot.Spot(model: model)
        window.contentView?.addSubview(spot)
        window.orderFrontRegardless()
        defer { window.close() }

        try await Task.sleep(for: .milliseconds(50))
        #expect(spot.cover == nil)
        let covers = window.contentView?.superview?.subviews.compactMap { $0 as? AgentCover } ?? []
        #expect(covers.isEmpty)
    }

    // MARK: - Confirm update + RollFrame round-trip

    @Test func confirmUpdateCopiesOldCatalogWritesV5AndRoundTripsAgentFields() async throws {
        let frameID = UUID()
        let v4URL = "catalog-v2.json"
        var originalV4Data = Data()

        let app = try await TestApp { dir in
            let url = dir.appendingPathComponent(v4URL)
            try writeJSON(
                LatentCatalog(schemaVersion: 4, frames: [makeFrame(id: frameID, name: "a.tif")]),
                to: url
            )
            originalV4Data = try Data(contentsOf: url)
        }

        let model = app.model
        #expect(model.pendingCatalogUpdate?.fromVersion == 4)
        #expect(model.confirmCatalogUpdate())
        #expect(model.pendingCatalogUpdate == nil)
        #expect(model.catalogUpdateError == nil)
        #expect(!model.isLocked)
        #expect(model.frames.map(\.id) == [frameID])

        let entries = try FileManager.default.contentsOfDirectory(atPath: app.catalogDir.path)
        let copies = entries.filter { $0.hasPrefix("catalog-v4-") && $0.hasSuffix(".json") }
        #expect(copies.count == 1)
        let copyData = try Data(contentsOf: app.catalogDir.appendingPathComponent(try #require(copies.first)))
        #expect(copyData == originalV4Data)
        #expect(try readSchemaVersion(at: app.catalogDir.appendingPathComponent(v4URL)) == 5)

        // Round-trip RollFrame.agentMayEdit and RollFrame.agentEdit through save + relaunch.
        let editDate = Date(timeIntervalSince1970: 1_760_000_000)
        var beforeSettings = DarkroomRecipe(id: "frame-edit", name: "Frame Edit", stockID: "liminal_640t", seed: 1)
        beforeSettings.exposureEV = -0.5
        var afterSettings = DarkroomRecipe(id: "frame-edit", name: "Frame Edit", stockID: "liminal_640t", seed: 2)
        afterSettings.exposureEV = 0.75
        let agentEdit = AgentEdit(
            before: AgentEdit.State(
                flag: .pick,
                rating: 3,
                comment: PhotoComment("Keep", by: .user),
                edit: CatalogFrameEdit(settings: beforeSettings)
            ),
            historyBefore: EditHistory(baseline: CatalogFrameEdit(settings: beforeSettings), label: "Original", date: editDate),
            after: AgentEdit.State(
                flag: .reject,
                rating: 1,
                comment: PhotoComment("Agent note", by: .agent),
                edit: CatalogFrameEdit(settings: afterSettings)
            ),
            date: editDate
        )

        let idx = try #require(model.frames.firstIndex(where: { $0.id == frameID }))
        model.frames[idx].agentMayEdit = true
        model.frames[idx].agentEdit = agentEdit
        #expect(model.saveCatalogNow() == nil)

        let relaunched = try await TestApp(reusing: app)
        #expect(relaunched.model.pendingCatalogUpdate == nil)
        let loaded = try #require(relaunched.model.frames.first(where: { $0.id == frameID }))
        #expect(loaded.agentMayEdit == true)
        #expect(loaded.agentEdit == agentEdit)
    }

    // MARK: - Failed update

    @Test func failedUpdateKeepsScreenAndOldCatalogThenSucceedsOnceWritable() async throws {
        let frameID = UUID()
        var originalV4Data = Data()
        let app = try await TestApp { dir in
            let url = dir.appendingPathComponent("catalog-v2.json")
            try writeJSON(
                LatentCatalog(schemaVersion: 4, frames: [makeFrame(id: frameID, name: "a.tif")]),
                to: url
            )
            originalV4Data = try Data(contentsOf: url)
        }

        let fm = FileManager.default
        let catalogURL = app.catalogDir.appendingPathComponent("catalog-v2.json")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: app.catalogDir.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.catalogDir.path) }

        #expect(!app.model.confirmCatalogUpdate())
        #expect(app.model.pendingCatalogUpdate != nil)
        #expect(app.model.catalogUpdateError?.isEmpty == false)
        #expect(app.model.frames.isEmpty)
        #expect(app.model.isLocked)
        #expect(try Data(contentsOf: catalogURL) == originalV4Data)

        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.catalogDir.path)
        #expect(app.model.confirmCatalogUpdate())
        #expect(app.model.pendingCatalogUpdate == nil)
        #expect(app.model.catalogUpdateError == nil)
        #expect(!app.model.isLocked)
        #expect(app.model.frames.map(\.id) == [frameID])
    }

    // MARK: - Finder files arrive after update

    @Test func finderFilesWaitInAppDelegateAndImportAfterUpdate() async throws {
        let app = try await TestApp { dir in
            try writeJSON(
                LatentCatalog(schemaVersion: 4, frames: [makeFrame(name: "existing.tif")]),
                to: dir.appendingPathComponent("catalog-v2.json")
            )
        }
        let incoming = try app.photo("finder.tif", width: 600, height: 40)
        let delegate = LatentAppDelegate()
        delegate.application(NSApplication.shared, open: [incoming])

        #expect(app.model.pendingCatalogUpdate != nil)
        #expect(app.model.frames.isEmpty)

        #expect(app.model.confirmCatalogUpdate())
        delegate.onOpenURLs = { urls in
            app.model.importFiles(urls: urls, fromFinder: true)
        }
        try await app.wait("Finder photo to import") {
            app.model.frames.contains { $0.sourceURL?.lastPathComponent == "finder.tif" }
        }
        #expect(app.model.frames.contains { $0.sourceURL?.lastPathComponent == "finder.tif" })
    }

    // MARK: - Excluded & included cases

    @Test func updateScreenOnlyAppearsForEligibleOlderCatalogs() async throws {
        // First run (empty folder)
        let firstRun = try await TestApp()
        #expect(firstRun.model.pendingCatalogUpdate == nil)

        // v5 (current)
        let current = try await TestApp { dir in
            try writeJSON(
                LatentCatalog(schemaVersion: 5, frames: [makeFrame()]),
                to: dir.appendingPathComponent("catalog-v2.json")
            )
        }
        #expect(current.model.pendingCatalogUpdate == nil)

        // v6 (newer)
        let newer = try await TestApp { dir in
            try writeJSON(
                LatentCatalog(schemaVersion: 6, frames: [makeFrame()]),
                to: dir.appendingPathComponent("catalog-v2.json")
            )
        }
        #expect(newer.model.pendingCatalogUpdate == nil)

        // Unreadable catalog (chmod 000)
        var unreadableURL: URL?
        defer {
            if let unreadableURL {
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unreadableURL.path)
            }
        }
        let unreadable = try await TestApp { dir in
            let url = dir.appendingPathComponent("catalog-v2.json")
            unreadableURL = url
            try writeJSON(LatentCatalog(schemaVersion: 4, frames: [makeFrame()]), to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        }
        #expect(unreadable.model.pendingCatalogUpdate == nil)

        // Another copy holding flock on a v4 catalog
        var other: OtherCopy?
        var lockedV4Data = Data()
        let secondCopy = try await TestApp { dir in
            let url = dir.appendingPathComponent("catalog-v2.json")
            try writeJSON(LatentCatalog(schemaVersion: 4, frames: [makeFrame()]), to: url)
            lockedV4Data = try Data(contentsOf: url)
            other = try OtherCopy(dir)
        }
        #expect(secondCopy.model.pendingCatalogUpdate == nil)
        #expect(secondCopy.model.unsavedReason?.contains("Another copy of Latent") == true)
        #expect(try Data(contentsOf: secondCopy.catalogDir.appendingPathComponent("catalog-v2.json")) == lockedV4Data)
        withExtendedLifetime(other) {}

        // Damaged main + v5 backup -> no update screen
        let damagedWithV5 = try await TestApp { dir in
            try Data("broken".utf8).write(to: dir.appendingPathComponent("catalog-v2.json"))
            try writeJSON(
                LatentCatalog(schemaVersion: 5, frames: [makeFrame()]),
                to: dir.appendingPathComponent("catalog-v2.bak.json")
            )
        }
        #expect(damagedWithV5.model.pendingCatalogUpdate == nil)

        // Damaged main + v4 backup -> YES update screen
        let damagedWithV4 = try await TestApp { dir in
            try Data("broken".utf8).write(to: dir.appendingPathComponent("catalog-v2.json"))
            try writeJSON(
                LatentCatalog(schemaVersion: 4, frames: [makeFrame()]),
                to: dir.appendingPathComponent("catalog-v2.bak.json")
            )
        }
        #expect(damagedWithV4.model.pendingCatalogUpdate?.fromVersion == 4)
        #expect(damagedWithV4.model.pendingCatalogUpdate?.sourceURL.lastPathComponent == "catalog-v2.bak.json")

        // Legacy v1 catalog.json -> YES update screen
        let legacy = try await TestApp { dir in
            try writeLegacyV1(frame: makeFrame(name: "legacy.tif"), to: dir)
        }
        #expect(legacy.model.pendingCatalogUpdate?.fromVersion == 1)
        #expect(legacy.model.pendingCatalogUpdate?.sourceURL.lastPathComponent == "catalog.json")
    }

    // MARK: - Screenshot rendering (opt-in via LATENT_CAPTURE_UPDATE_SCREEN_SHOTS)

    private static func hasVisibleContent(_ image: CGImage) -> Bool {
        let rep = NSBitmapImageRep(cgImage: image)
        var nonUniform = false
        let baseline = rep.colorAt(x: 4, y: 4)
        for y in stride(from: 0, to: rep.pixelsHigh, by: max(1, rep.pixelsHigh / 24)) {
            for x in stride(from: 0, to: rep.pixelsWide, by: max(1, rep.pixelsWide / 32)) {
                guard let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.9 else { continue }
                if let baseline,
                   abs(c.redComponent - baseline.redComponent) > 0.08
                   || abs(c.greenComponent - baseline.greenComponent) > 0.08
                   || abs(c.blueComponent - baseline.blueComponent) > 0.08 {
                    nonUniform = true
                    break
                }
            }
            if nonUniform { break }
        }
        return nonUniform
    }

    private static func renderUpdateScreen(model: DarkroomViewModel, pending: CatalogUpdate, to url: URL) throws -> CGImage {
        let view = CatalogUpdateView(model: model, pending: pending, onClose: {})
            .frame(width: 1180, height: 720)
            .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2.0
        let image = try #require(renderer.cgImage)
        let rep = NSBitmapImageRep(cgImage: image)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: url)
        return image
    }

    @Test func captureCatalogUpdateScreenshots() async throws {
        guard let outputPath = ProcessInfo.processInfo.environment["LATENT_CAPTURE_UPDATE_SCREEN_SHOTS"], !outputPath.isEmpty else {
            return
        }
        let outDir = URL(fileURLWithPath: outputPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let app = try await TestApp { dir in
            try writeJSON(
                LatentCatalog(schemaVersion: 4, frames: [makeFrame()]),
                to: dir.appendingPathComponent("catalog-v2.json")
            )
        }
        let pending = CatalogUpdate(
            sourceURL: app.catalogDir.appendingPathComponent("catalog-v2.json"),
            fromVersion: 4,
            photoCount: 1204
        )

        app.model.catalogUpdateError = nil
        let normal = try Self.renderUpdateScreen(
            model: app.model,
            pending: pending,
            to: outDir.appendingPathComponent("catalog-update-normal.png")
        )
        #expect(normal.width == 2360 && normal.height == 1440)
        #expect(Self.hasVisibleContent(normal))

        app.model.catalogUpdateError = "You don’t have permission to save the file “catalog-v4-20261226-153000.json” in the folder “Catalog”. Check the folder’s permissions and try again."
        let errored = try Self.renderUpdateScreen(
            model: app.model,
            pending: pending,
            to: outDir.appendingPathComponent("catalog-update-error.png")
        )
        #expect(errored.width == 2360 && errored.height == 1440)
        #expect(Self.hasVisibleContent(errored))
    }
}
}

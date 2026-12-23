import AppKit
import FilmSimCore
import Testing
@testable import Latent

/// Holds a batch at one step of one photo until `open()`, and notes every step on the way there and after.
@MainActor final class Gate {
    private(set) var steps: [String] = []
    private(set) var isReached = false
    private var isOpen = false

    init(_ batch: BatchExport, at step: BatchExport.Step, of photo: String) {
        batch.atStep = { [unowned batch, weak self] now in
            guard let self, let name = batch.currentPhoto?.name else { return }
            steps.append("\(name) \(now)")
            guard now == step, name == photo, !isOpen else { return }
            isReached = true
            while !isOpen { try? await Task.sleep(for: .milliseconds(5)) }
        }
    }

    func open() { isOpen = true }
}

/// A small disk of its own, always detached.
private struct SmallDisk {
    struct Failure: Error, CustomStringConvertible { let description: String }

    let folder: URL

    private static func hdiutil(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        if process.terminationStatus != 0 { throw Failure(description: "hdiutil \(arguments): \(text)") }
    }

    init(megabytes: Int, in dir: URL) throws {
        let image = dir.appendingPathComponent("disk.dmg")
        folder = dir.appendingPathComponent("disk")
        try Self.hdiutil("create", "-size", "\(megabytes)m", "-fs", "HFS+", "-volname", "latent-e2b", image.path)
        try Self.hdiutil("attach", image.path, "-nobrowse", "-noautoopen", "-mountpoint", folder.path)
    }

    func detach() { try? Self.hdiutil("detach", "-force", folder.path) }
}

/// Phase E2 of docs/specs/batch-export.md: the batch, whose turn it is, and quitting. `ExportPlanTests` has the names.
/// Inside `WorkSafetyTests` so that no other test takes the main thread's time meanwhile.
extension WorkSafetyTests {
@MainActor @Suite struct BatchExportTests {
    // MARK: - Helpers

    /// The app with photos "0.tif", "1.tif", ... on the Light Table, and an empty folder "out".
    private func launch(photos count: Int, height: Int = 40) async throws -> (app: TestApp, ids: [UUID], out: URL) {
        let app = try await TestApp()
        app.model.previewGrainEnabled = false
        app.model.library.setTab(.lightTable)
        app.model.importFiles(urls: try (0..<count).map { try app.photo("\($0).tif", height: height) })
        try await app.wait("the photos") { app.model.frames.count == count }
        let out = app.dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        return (app, app.model.frames.sorted { $0.name < $1.name }.map(\.id), out)
    }

    private func settings(_ folder: URL, _ format: ExportFormat = .tiff16) -> BatchSettings {
        BatchSettings(folder: folder, versions: [.init(settings: ExportSettings(format: format))])
    }

    private func start(
        _ app: TestApp, _ ids: [UUID], _ settings: BatchSettings, existing: ExportPlan.ExistingFiles = .keepBoth
    ) async throws -> BatchExport {
        let check = await app.model.checkBatch(ids, settings)
        #expect(check.problem == nil)
        try #require(app.model.startBatch(check, existing: existing))
        return try #require(app.model.batch)
    }

    private func end(_ batch: BatchExport, _ app: TestApp) async throws {
        try await app.wait("the batch", seconds: 120) { !batch.isRunning }
        #expect(batch.current == nil)
        #expect(batch.counts.left == 0)
    }

    private func names(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }.sorted()
    }

    private func edit(_ app: TestApp, _ id: UUID, _ change: (inout CatalogFrameEdit) -> Void) throws {
        let i = try #require(app.model.library.index(of: id))
        var edit = app.model.frames[i].edit ?? app.model.defaultFrameEdit()
        change(&edit)
        app.model.frames[i].edit = edit
    }

    private func openPhoto(_ id: UUID, _ app: TestApp) async throws {
        app.model.library.openInDarkroom(id)
        try await app.wait("the photo") { app.model.activeFrameID == id && !app.model.isLoadingFrame }
        try #require(app.model.canDevelop)
    }

    /// A film add-on whose ID no other test uses.
    private func installFilm(_ id: String, in app: TestApp) throws {
        let url = app.dir.appendingPathComponent("\(id).latentstock")
        try AddonLibrary.shared.exportStockTemplate(from: "liminal_640t", to: url)
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["id"] = id
        json["name"] = id
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        app.model.importAddons(urls: [url], mayApply: false)
    }

    private func uninstallFilm(_ id: String, from app: TestApp) throws {
        app.model.removeUserAddon(at: try #require(app.model.loadedStocks.first { $0.profile.id == id }?.source.fileURL))
    }

    /// Whether a file of this name was left in one of the folders exports are first written to.
    private func isLeftInTemporaryFolder(_ url: URL) throws -> Bool {
        let fm = FileManager.default
        let own = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        try fm.removeItem(at: own)
        let parent = own.deletingLastPathComponent()
        return try fm.contentsOfDirectory(atPath: parent.path).contains {
            fm.fileExists(atPath: parent.appendingPathComponent($0).appendingPathComponent(url.lastPathComponent).path)
        }
    }

    // MARK: - The same as a single export

    @Test func aBatchWritesTheSameFilesAsSingleExports() async throws {
        let (app, ids, out) = try await launch(photos: 5)
        let model = app.model
        let lut = "test_batch_\(app.dir.lastPathComponent.prefix(8).lowercased())"
        let cube = app.dir.appendingPathComponent("\(lut).cube")
        let corners = (0..<8).map { "\(1 - $0 & 1) \($0 >> 1 & 1) \($0 >> 2 & 1)" }
        try "LUT_3D_SIZE 2\n\(corners.joined(separator: "\n"))\n".write(to: cube, atomically: true, encoding: .utf8)
        model.importAddons(urls: [cube], mayApply: false)
        let lutAddon = try #require(model.loadedLUTs.first { $0.lut.id.contains("test_batch") })
        defer { lutAddon.source.fileURL.map(model.removeUserAddon) }
        // No paper is built in.
        let pack = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Packs/KodakStarterPack/Papers/ra4_endura.latentpaper")
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: pack)) as? [String: Any])
        json["id"] = "test_batch_paper"
        let paperFile = app.dir.appendingPathComponent("test_batch_paper.latentpaper")
        try JSONSerialization.data(withJSONObject: json).write(to: paperFile)
        model.importAddons(urls: [paperFile], mayApply: false)
        let paper = try #require(model.loadedPapers.first { $0.profile.id == "test_batch_paper" })
        defer { paper.source.fileURL.map(model.removeUserAddon) }

        try edit(app, ids[0]) { $0.settings.exposureEV = 0.7; $0.settings.halationScale = 2; $0.settings.seed = 7 }
        try edit(app, ids[1]) {
            $0.crop = FrameCrop(quarterTurns: 1, angle: 2, rect: .init(centerX: 0.5, centerY: 0.5, width: 0.6, height: 0.5), ratio: .free)
        }
        try edit(app, ids[3]) { $0.settings.readout = .print(paperID: paper.profile.id) }
        try edit(app, ids[4]) { $0.settings.readout = .lut(id: lutAddon.lut.id) }
        let batch = try await start(app, ids, settings(out))
        try await end(batch, app)
        #expect(batch.end == .finished)
        #expect(batch.summary == "Exported 5 photos")

        var files = Set<Data>()
        for (id, state) in zip(ids, batch.states) {
            guard case let .done(urls) = state, let url = urls.first else { Issue.record("\(state)"); continue }
            try await openPhoto(id, app)
            let single = app.dir.appendingPathComponent("single.tiff")
            model.startExport(to: single, format: .tiff16)
            try await app.wait("the export") { model.exportJob == nil }
            let data = try Data(contentsOf: url)
            #expect(try data == Data(contentsOf: single), "\(url.lastPathComponent)")
            #expect(url.lastPathComponent == "\(DarkroomViewModel.exportName(of: model.activeFrame, film: model.stockID)).tiff")
            files.insert(data)
        }
        // Otherwise the settings had no effect, and the comparison proves nothing.
        #expect(files.count == 5)
    }

    @Test func aMergeIsTheSameAsItsSingleExport() async throws {
        let (app, _, out) = try await launch(photos: 0)
        let model = app.model
        model.mergeBracketFiles(urls: [try app.photo("a.tif", height: 40), try app.photo("b.tif", height: 40)])
        try await app.wait("the merge") { model.canDevelop }
        let id = try #require(model.activeFrameID)
        try #require(model.activeFrame?.bracketURLs?.count == 2)
        try await end(try await start(app, [id], settings(out)), app)
        let single = app.dir.appendingPathComponent("single.tiff")
        model.startExport(to: single, format: .tiff16)
        try await app.wait("the export") { model.exportJob == nil }
        #expect(try names(out) == ["a_liminal_640t.tiff"])
        #expect(try Data(contentsOf: out.appendingPathComponent("a_liminal_640t.tiff")) == Data(contentsOf: single))
    }

    @Test func aMatchingDevelopIsReusedAndTheDarkroomIsLeftAlone() async throws {
        let (app, ids, out) = try await launch(photos: 2)
        let model = app.model
        try await openPhoto(ids[0], app)
        var decodes = (before: 0, after: 0)
        var kept = false
        try await app.undisturbed {
            model.developFullResolution()
            try await app.wait("the develop") { !model.isDeveloping }
            try await app.wait("the previews") { model.previewTask == nil }
            decodes.before = await model.decoder.started
            let notice = model.statusNotice
            let batch = try await start(app, ids, settings(out))
            try await end(batch, app)
            decodes.after = await model.decoder.started
            #expect(batch.counts.done == 2)
            #expect(model.statusNotice == notice || model.statusNotice == nil)
            #expect(model.library.frame(ids[1])?.isDeveloped == false)
            let frame = try #require(model.activeFrame)
            let source = FrameSource(
                url: frame.sourceURL, bracketURLs: nil, decodeMode: .cameraWB, highlightMode: .reconstruct, stamp: frame.fileStamp
            )
            let worker = try #require(model.worker)
            kept = await worker.exportInput(frameID: ids[0], source: source, options: model.currentDevelopOptions).developed != nil
            // Freed for the second photo.
            var other = model.currentDevelopOptions
            other.seed += 1
            #expect(await worker.exportInput(frameID: ids[0], source: source, options: other).session == nil)
        }
        #expect(decodes.after == decodes.before + 1)
        #expect(kept)
        #expect(model.showingFullRes)
        #expect(model.exportNotice == nil)
    }

    // MARK: - Locked

    @Test func nothingDoneMeanwhileChangesARunningBatch() async throws {
        let (app, ids, out) = try await launch(photos: 5)
        let model = app.model
        let film = "test_batch_locked"
        try installFilm(film, in: app)
        try edit(app, ids[4]) { $0.settings.stockID = film; $0.settings.exposureEV = 0.3 }
        let calm = app.dir.appendingPathComponent("calm")
        try FileManager.default.createDirectory(at: calm, withIntermediateDirectories: true)
        try await end(try await start(app, ids, settings(calm)), app)
        #expect(try names(calm).count == 5)

        let batch = try await start(app, ids, settings(out))
        let gate = Gate(batch, at: .decode, of: "0.tif")
        try await app.wait("the first photo") { gate.isReached }
        try edit(app, ids[1]) { $0.settings.exposureEV = 2 }
        try await openPhoto(ids[2], app)
        model.applyCrop(FrameCrop(quarterTurns: 1), label: "Crop")
        model.library.forget([ids[3]])
        try uninstallFilm(film, from: app)
        try FileManager.default.moveItem(at: app.dir.appendingPathComponent("1.tif"), to: app.dir.appendingPathComponent("renamed.tif"))
        gate.open()
        try await end(batch, app)
        #expect(batch.counts.done == 5)
        #expect(try names(out) == names(calm))
        for name in try names(calm) {
            let (file, expected) = (out.appendingPathComponent(name), calm.appendingPathComponent(name))
            #expect(try Data(contentsOf: file) == Data(contentsOf: expected), "\(name)")
        }
        #expect(model.library.frame(ids[3]) == nil)
    }

    @Test func anOpenCropBelongsToTheBatch() async throws {
        let (app, ids, out) = try await launch(photos: 1)
        try await openPhoto(ids[0], app)
        app.model.beginCrop()
        try #require(app.model.isCropping)
        app.model.cropSession?.editor.turn(clockwise: true)
        let batch = try await start(app, ids, settings(out))
        #expect(!app.model.isCropping)
        try await end(batch, app)
        let url = out.appendingPathComponent(try #require(try names(out).first))
        #expect(try RawLoader.load(url: url, colorSpace: .linearDisplayP3).width == 40)
    }

    // MARK: - Folders

    @Test func twoVersionsGoIntoTheirSubfolders() async throws {
        let (app, ids, out) = try await launch(photos: 2)
        var jpeg = ExportSettings(format: .jpeg)
        jpeg.limitsSize = true
        jpeg.longEdge = 300
        var settings = settings(out)
        settings.subfolder = "Trip 1/2"
        settings.versions.append(.init(settings: jpeg, subfolder: "JPEG 300"))
        let check = await app.model.checkBatch(ids, settings)
        // Nothing is made before the start.
        #expect(try names(out) == [])
        #expect(check.neededBytes() > 0 && check.freeBytes ?? 0 > 0)
        #expect(app.model.startBatch(check, existing: .keepBoth))
        let batch = try #require(app.model.batch)
        // One at a time.
        #expect(!app.model.startBatch(check, existing: .keepBoth))
        app.model.batch = nil
        #expect(app.model.batch === batch)
        try await end(batch, app)
        // Finder shows the ":" as "/".
        let folder = out.appendingPathComponent("Trip 1:2")
        #expect(try names(folder) == ["0_liminal_640t.tiff", "1_liminal_640t.tiff", "JPEG 300"])
        #expect(try names(folder.appendingPathComponent("JPEG 300")) == ["0_liminal_640t.jpeg", "1_liminal_640t.jpeg"])
        app.model.batch = nil
        #expect(app.model.batch == nil)

        settings.versions = [settings.versions[0], settings.versions[0]]
        #expect(await app.model.checkBatch(ids, settings).problem?.hasPrefix("Both versions would have the same names.") == true)
    }

    @Test func aFolderThatCannotBeUsedIsAProblemBeforeTheStart() async throws {
        let (app, ids, out) = try await launch(photos: 1)
        var gone = settings(out.appendingPathComponent("gone"))
        gone.subfolder = "sub"
        let check = await app.model.checkBatch(ids, gone)
        #expect(check.problem?.contains("“gone”") == true)
        #expect(!app.model.startBatch(check, existing: .keepBoth))
        #expect(app.model.batch == nil)
        #expect(try names(out) == [])

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: out.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: out.path) }
        var locked = settings(out)
        #expect(await app.model.checkBatch(ids, locked).problem?.contains("isn’t allowed") == true)
        locked.subfolder = "sub"
        #expect(await app.model.checkBatch(ids, locked).problem?.contains("isn’t allowed") == true)
        #expect(await app.model.checkBatch([], settings(app.dir)).problem == "None of these photos can be exported.")
    }

    // MARK: - Failures

    @Test func whatCannotBeExportedIsLeftOutWithItsReason() async throws {
        let (app, ids, out) = try await launch(photos: 4)
        let model = app.model
        try installFilm("test_batch_gone", in: app)
        try edit(app, ids[1]) { $0.settings.stockID = "test_batch_gone" }
        try uninstallFilm("test_batch_gone", from: app)
        try edit(app, ids[2]) { $0.settings.readout = .print(paperID: "no_such_paper") }
        try FileManager.default.removeItem(at: app.dir.appendingPathComponent("0.tif"))
        let check = await model.checkBatch(ids + ids, settings(out))
        #expect(check.photos.map(\.name) == ["3.tif"])
        #expect(check.leftOut.map(\.name) == ["0.tif", "1.tif", "2.tif"])
        #expect(check.leftOut.map(\.reason) == [
            "The file can’t be found.", "Its stock 'test_batch_gone' isn’t installed.", "Its print paper 'no_such_paper' isn’t installed."
        ])
        let frames = try ids.map { try #require(model.library.frame($0)) }
        #expect(model.reasonNotToExport(frames[1]) == "Its stock 'test_batch_gone' isn’t installed.")
        #expect(model.reasonNotToExport(frames[3]) == nil)
    }

    @Test func aPhotoThatFailsDoesNotStopTheOthersAndCanBeRetried() async throws {
        let (app, ids, out) = try await launch(photos: 4)
        let broken = app.dir.appendingPathComponent("1.tif"), gone = app.dir.appendingPathComponent("2.tif")
        let batch = try await start(app, ids, settings(out))
        let gate = Gate(batch, at: .decode, of: "0.tif")
        try await app.wait("the first photo") { gate.isReached }
        let good = try Data(contentsOf: broken)
        try Data(repeating: 7, count: 5000).write(to: broken)
        try FileManager.default.removeItem(at: gone)
        gate.open()
        try await end(batch, app)
        #expect(batch.end == .finished)
        #expect(batch.counts == .init(done: 2, failed: 2))
        #expect(batch.summary == "Exported 2 of 4 photos, 2 failed")
        guard case let .failed(reason) = batch.states[1] else { Issue.record("Not failed"); return }
        #expect(reason.hasPrefix("“1.tif” can't be read"))
        #expect(batch.states[2] == .failed("File not found: 2.tif"))

        // Edited since: the retry has the settings of the start.
        try good.write(to: broken)
        try edit(app, ids[1]) { $0.settings.exposureEV = 3 }
        batch.retryFailed()
        #expect(batch.isRunning)
        #expect(batch.counts == .init(waiting: 1, running: 1, done: 2))
        try await end(batch, app)
        #expect(batch.counts == .init(done: 3, failed: 1))
        #expect(try names(out) == ["0_liminal_640t.tiff", "1_liminal_640t.tiff", "3_liminal_640t.tiff"])
        try await openPhoto(ids[3], app)
        let data = try Data(contentsOf: out.appendingPathComponent("1_liminal_640t.tiff"))
        #expect(try data == Data(contentsOf: out.appendingPathComponent("3_liminal_640t.tiff")))
    }

    @Test(arguments: [BatchExport.Step.decode, .write, .place]) func aFolderThatVanishesStopsTheBatch(step: BatchExport.Step) async throws {
        let (app, ids, out) = try await launch(photos: 4)
        let batch = try await start(app, ids, settings(out))
        let gate = Gate(batch, at: step, of: "1.tif")
        try await app.wait("the second photo") { gate.isReached }
        try FileManager.default.removeItem(at: out)
        gate.open()
        try await end(batch, app)
        #expect(batch.end == .stopped("The folder “out” can’t be found."))
        #expect(batch.counts == .init(done: 1, failed: 1, notExported: 2))
        #expect(!FileManager.default.fileExists(atPath: out.path))
        #expect(try !isLeftInTemporaryFolder(app.dir.appendingPathComponent("1_liminal_640t.tiff")))

        // After a stop, Retry also takes the ones it didn't get to.
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        batch.retryFailed()
        try await end(batch, app)
        #expect(batch.end == .finished)
        #expect(try names(out) == ["1_liminal_640t.tiff", "2_liminal_640t.tiff", "3_liminal_640t.tiff"])
    }

    @Test func aFullDiskStopsTheBatch() async throws {
        let (app, ids, _) = try await launch(photos: 6, height: 400)
        let disk = try SmallDisk(megabytes: 5, in: app.dir)
        defer { disk.detach() }
        let batch = try await start(app, ids, settings(disk.folder))
        try await end(batch, app)
        guard case let .stopped(reason) = batch.end else { Issue.record("\(batch.summary)"); return }
        #expect(reason.contains("enough free space"))
        #expect(batch.counts.failed == 1 && batch.counts.done > 0 && batch.counts.notExported > 0)
        let files = try names(disk.folder)
        #expect(files.count == batch.counts.done)
        for name in files {
            #expect(try RawLoader.load(url: disk.folder.appendingPathComponent(name), colorSpace: .linearDisplayP3).height == 400)
        }
        #expect(try !isLeftInTemporaryFolder(disk.folder.appendingPathComponent("\(files.count)_liminal_640t.tiff")))
    }

    @Test func anEjectedDiskStopsTheBatch() async throws {
        let (app, ids, _) = try await launch(photos: 3)
        let disk = try SmallDisk(megabytes: 5, in: app.dir)
        defer { disk.detach() }
        let target = disk.folder.appendingPathComponent("photos")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let batch = try await start(app, ids, settings(target))
        let gate = Gate(batch, at: .write, of: "1.tif")
        try await app.wait("the second photo") { gate.isReached }
        disk.detach()
        gate.open()
        try await end(batch, app)
        #expect(batch.end == .stopped("The folder “photos” can’t be found."))
        #expect(batch.counts == .init(done: 1, failed: 1, notExported: 1))
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    // MARK: - Files that exist

    @Test func existingFilesAreTreatedAsChosen() async throws {
        let (app, ids, out) = try await launch(photos: 2)
        let old = out.appendingPathComponent("0_liminal_640t.tiff")
        try Data("old".utf8).write(to: old)
        let check = await app.model.checkBatch(ids, settings(out))
        #expect(check.clashes == 1)
        #expect(check.neededBytes(.skip) < check.neededBytes())
        app.model.startBatch(check, existing: .skip)
        var batch = try #require(app.model.batch)
        #expect(batch.states[0] == .skipped)
        try await end(batch, app)
        #expect(batch.summary == "Exported 1 of 2 photos, 1 skipped")
        #expect(try Data(contentsOf: old) == Data("old".utf8))

        batch = try await start(app, ids, settings(out), existing: .skip)
        // Nothing to do, so it is through at once.
        #expect(batch.end == .finished && batch.counts.skipped == 2)

        batch = try await start(app, [ids[0]], settings(out), existing: .replace)
        try await end(batch, app)
        #expect(try names(out) == ["0_liminal_640t.tiff", "1_liminal_640t.tiff"])
        #expect(try Data(contentsOf: old) == Data(contentsOf: out.appendingPathComponent("1_liminal_640t.tiff")))
    }

    @Test(arguments: [ExportPlan.ExistingFiles.keepBoth, .replace, .skip])
    func aNameThatTurnsUpAfterTheCheckIsNotReplaced(choice: ExportPlan.ExistingFiles) async throws {
        let (app, ids, out) = try await launch(photos: 1)
        let batch = try await start(app, ids, settings(out), existing: choice)
        let gate = Gate(batch, at: .place, of: "0.tif")
        try await app.wait("the files") { gate.isReached }
        let late = out.appendingPathComponent("0_liminal_640t.tiff")
        try Data("late".utf8).write(to: late)
        gate.open()
        try await end(batch, app)
        #expect(try Data(contentsOf: late) == Data("late".utf8))
        #expect(batch.states == [.done([out.appendingPathComponent("0_liminal_640t-2.tiff")])])
        #expect(try names(out) == ["0_liminal_640t-2.tiff", "0_liminal_640t.tiff"])
    }

    @Test(arguments: [false, true]) func aPhotoOfTheCatalogIsNeverReplaced(throughALink: Bool) async throws {
        let (app, ids, out) = try await launch(photos: 1)
        // In the export folder, and in the catalog since before or since the check.
        let before = try app.photo("0_liminal_640t.tiff", height: 30), since = try app.photo("0_liminal_640t.png", height: 30)
        for file in [before, since] {
            try FileManager.default.moveItem(at: file, to: out.appendingPathComponent(file.lastPathComponent))
        }
        app.model.importFiles(urls: [out.appendingPathComponent("0_liminal_640t.tiff")])
        try await app.wait("the photo") { app.model.frames.count == 2 }
        var folder = out
        if throughALink {
            folder = app.dir.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: out)
        }
        let old = try Data(contentsOf: out.appendingPathComponent("0_liminal_640t.tiff"))
        try await end(try await start(app, ids, settings(folder), existing: .replace), app)
        #expect(try Data(contentsOf: out.appendingPathComponent("0_liminal_640t.tiff")) == old)
        #expect(try names(out).contains("0_liminal_640t-2.tiff"))

        let png = out.appendingPathComponent("0_liminal_640t.png")
        let oldPNG = try Data(contentsOf: png)
        let batch = try await start(app, ids, settings(folder, .png16), existing: .replace)
        let gate = Gate(batch, at: .place, of: "0.tif")
        try await app.wait("the files") { gate.isReached }
        app.model.frames.append(RollFrame(
            id: UUID(), name: "late", sourceURL: png, fullWidth: 0, fullHeight: 0, fileRef: CatalogFileRef(url: png)
        ))
        gate.open()
        try await end(batch, app)
        #expect(try Data(contentsOf: png) == oldPNG)
        #expect(try names(out).contains { $0.hasSuffix(".png") && $0 != "0_liminal_640t.png" })
    }

    // MARK: - Cancel

    @Test(arguments: [BatchExport.Step.decode, .write, .place]) func cancelLeavesNothingHalfDone(step: BatchExport.Step) async throws {
        let (app, ids, out) = try await launch(photos: 3)
        let batch = try await start(app, ids, settings(out))
        let gate = Gate(batch, at: step, of: "1.tif")
        try await app.wait("the second photo") { gate.isReached }
        batch.cancel()
        #expect(batch.isRunning)
        #expect(batch.counts == .init(running: 1, done: 1, notExported: 1))
        batch.cancel()
        gate.open()
        try await end(batch, app)
        #expect(batch.end == .cancelled)
        #expect(batch.summary == "Export cancelled. Exported 1 of 3 photos")
        #expect(batch.counts == .init(done: 1, notExported: 2))
        #expect(try names(out) == ["0_liminal_640t.tiff"])
        #expect(try !isLeftInTemporaryFolder(out.appendingPathComponent("1_liminal_640t.tiff")))
        // Nothing has failed, so there is nothing to retry.
        batch.retryFailed()
        #expect(!batch.isRunning)
        try await end(try await start(app, ids, settings(out)), app)
        #expect(try names(out).count == 4)
    }

    @Test func cancelStopsADevelopInTheMiddle() async throws {
        let (app, ids, out) = try await launch(photos: 1, height: 1000)
        let batch = try await start(app, ids, settings(out))
        try await app.wait("the develop to start") { batch.progress > 0 || !batch.isRunning }
        batch.cancel()
        try await end(batch, app)
        #expect(batch.end == .cancelled)
        #expect(batch.progress == 0)
        #expect(try names(out) == [])
    }

    // MARK: - Whose turn it is

    @Test func developGoesBetweenTwoPhotosWithTheSettingsOfThatMoment() async throws {
        let (app, ids, out) = try await launch(photos: 3)
        let model = app.model
        try await openPhoto(ids[2], app)
        let batch = try await start(app, ids, settings(out))
        let gate = Gate(batch, at: .decode, of: "0.tif")
        try await app.wait("the first photo") { gate.isReached }
        #expect(model.canDevelop)
        model.developFullResolution()
        #expect(model.isDeveloping && !model.canDevelop)
        #expect(model.developBannerText == "Starts after 0")
        // Only one at a time can be asked for.
        model.startExport(to: app.dir.appendingPathComponent("no.tiff"), format: .tiff16)
        #expect(model.exportJob == nil)
        model.exposureEV = 1.5
        #expect(model.isDeveloping)
        var wasDeveloped = false
        let steps = batch.atStep
        batch.atStep = { step in
            if step == .decode, batch.current == 1 { wasDeveloped = model.showingFullRes && !model.isDeveloping }
            await steps?(step)
        }
        gate.open()
        try await end(batch, app)
        #expect(wasDeveloped)
        #expect(batch.counts.done == 3)
        #expect(model.exposureEV == 1.5)
    }

    @Test func aSingleExportGoesBetweenTwoPhotosWithTheSettingsOfTheClick() async throws {
        let (app, ids, out) = try await launch(photos: 3)
        let model = app.model
        try await openPhoto(ids[2], app)
        let batch = try await start(app, ids, settings(out))
        let gate = Gate(batch, at: .decode, of: "0.tif")
        try await app.wait("the first photo") { gate.isReached }
        let single = app.dir.appendingPathComponent("single.tiff")
        model.startExport(to: single, format: .tiff16)
        #expect(model.exportJob?.fileName == "single.tiff")
        #expect(model.waitsForPhoto == "0")
        #expect(!model.canDevelop)
        model.exposureEV = 3
        model.library.openInDarkroom(ids[1])
        var wasExported = false
        let steps = batch.atStep
        batch.atStep = { step in
            if step == .decode, batch.current == 1 { wasExported = model.exportNotice == "Exported single.tiff" }
            await steps?(step)
        }
        gate.open()
        try await end(batch, app)
        #expect(wasExported)
        #expect(try Data(contentsOf: single) == Data(contentsOf: out.appendingPathComponent("2_liminal_640t.tiff")))
    }

    @Test func waitingEndsAtOnceWhenItIsCancelled() async throws {
        let (app, ids, out) = try await launch(photos: 2)
        let model = app.model
        try await openPhoto(ids[1], app)
        let batch = try await start(app, ids, settings(out))
        let gate = Gate(batch, at: .decode, of: "0.tif")
        try await app.wait("the first photo") { gate.isReached }

        model.developFullResolution()
        model.cancelDevelop()
        #expect(!model.isDeveloping && model.waitingTurn == nil)
        #expect(model.statusNotice == "Development cancelled")
        let single = app.dir.appendingPathComponent("single.tiff")
        model.startExport(to: single, format: .tiff16)
        model.cancelExport()
        #expect(model.exportJob == nil && model.waitingTurn == nil)
        #expect(model.exportNotice == "Export cancelled")
        // Another photo, and closing the photo, cancel a develop but not an export.
        model.developFullResolution()
        #expect(model.isDeveloping)
        model.library.openInDarkroom(ids[0])
        #expect(!model.isDeveloping && model.waitingTurn == nil)
        try await app.wait("the photo") { !model.isLoadingFrame }
        model.developFullResolution()
        model.releaseActiveFrame()
        #expect(!model.isDeveloping && model.waitingTurn == nil)

        gate.open()
        try await end(batch, app)
        #expect(batch.counts.done == 2)
        #expect(!FileManager.default.fileExists(atPath: single.path))
        #expect(!model.showingFullRes)
    }

    @Test func aWaitingDevelopStartsWhenTheBatchEndsOrIsCancelled() async throws {
        let (app, ids, out) = try await launch(photos: 2)
        let model = app.model
        try await openPhoto(ids[1], app)
        for (photo, cancels) in [("0.tif", true), ("1.tif", false)] {
            let batch = try await start(app, ids, settings(out))
            let gate = Gate(batch, at: .decode, of: photo)
            try await app.wait("the photo") { gate.isReached }
            model.exposureEV += 0.5
            model.developFullResolution()
            if cancels { batch.cancel() }
            #expect(model.waitingTurn != nil)
            gate.open()
            try await app.wait("the develop") { !model.isDeveloping }
            #expect(model.showingFullRes)
            #expect(batch.end == (cancels ? .cancelled : .finished))
        }
        // Stopped by its folder.
        let batch = try await start(app, ids, settings(out))
        let gate = Gate(batch, at: .write, of: "0.tif")
        try await app.wait("the photo") { gate.isReached }
        model.exposureEV += 0.5
        model.developFullResolution()
        try FileManager.default.removeItem(at: out)
        gate.open()
        try await app.wait("the develop") { !model.isDeveloping }
        #expect(model.showingFullRes)
        #expect(batch.end == .stopped("The folder “out” can’t be found."))
    }

    @Test func aBatchWaitsForWhatIsRunning() async throws {
        let (app, ids, out) = try await launch(photos: 2, height: 100)
        let model = app.model
        try await openPhoto(ids[1], app)
        model.developFullResolution()
        var batch = try await start(app, ids, settings(out))
        if model.isDeveloping { #expect(batch.current == nil && batch.counts.waiting == 2) }
        try await end(batch, app)
        #expect(!model.isDeveloping && model.showingFullRes)
        #expect(batch.counts.done == 2)

        // Cancelled while it waits: it ends at once and the develop goes on.
        let check = await model.checkBatch(ids, settings(out))
        model.exposureEV = 1
        model.developFullResolution()
        model.startBatch(check, existing: .keepBoth)
        batch = try #require(model.batch)
        #expect(batch.isRunning && batch.current == nil)
        batch.cancel()
        #expect(batch.end == .cancelled && batch.counts.notExported == 2)
        #expect(model.isDeveloping)
        try await app.wait("the develop") { !model.isDeveloping }
        #expect(model.showingFullRes)

        // A cancelled develop, and an export, also hand over.
        model.exposureEV = 2
        model.developFullResolution()
        model.startBatch(check, existing: .keepBoth)
        model.cancelDevelop()
        try await end(try #require(model.batch), app)
        #expect(model.batch?.counts.done == 2)
        model.startExport(to: app.dir.appendingPathComponent("single.tiff"), format: .tiff16)
        model.startBatch(check, existing: .keepBoth)
        #expect(model.batch?.current == nil)
        try await end(try #require(model.batch), app)
        #expect(model.exportJob == nil)
        #expect(model.batch?.counts.done == 2)
    }

    @Test func aWaitingDevelopOfAPhotoThatGoesMissingSaysSo() async throws {
        let (app, ids, out) = try await launch(photos: 2)
        let model = app.model
        try await openPhoto(ids[1], app)
        let batch = try await start(app, ids, settings(out))
        let gate = Gate(batch, at: .decode, of: "0.tif")
        try await app.wait("the first photo") { gate.isReached }
        model.developFullResolution()
        model.frames[try #require(model.library.index(of: ids[1]))].isOffline = true
        gate.open()
        try await end(batch, app)
        #expect(!model.isDeveloping && !model.showingFullRes)
        #expect(model.errorMessage == "Develop failed: the photo’s file can’t be found.")
        #expect(batch.counts.done == 2)
    }

    @Test func aWaitingDevelopOfAFileThatHasChangedLoadsItAgain() async throws {
        let (app, ids, out) = try await launch(photos: 2)
        let model = app.model
        try await openPhoto(ids[1], app)
        let batch = try await start(app, ids, settings(out))
        let gate = Gate(batch, at: .decode, of: "0.tif")
        try await app.wait("the first photo") { gate.isReached }
        model.developFullResolution()
        _ = try app.photo("1.tif", width: 700, height: 40)
        gate.open()
        try await end(batch, app)
        try await app.wait("the photo") { !model.isLoadingFrame }
        #expect(!model.isDeveloping && !model.showingFullRes)
        #expect(model.activeFullSize == (700, 40))
        #expect(batch.counts.done == 2)
    }

    // MARK: - Quitting

    enum Company: CaseIterable { case none, waitingDevelop, runningDevelop, waitingExport, runningExport }

    /// Notes what quitting comes to instead of doing it, and whether anything was still running then.
    private func record(_ app: TestApp) -> () -> [QuitStep] {
        final class Steps { var all: [QuitStep] = [] }
        let steps = Steps()
        app.model.takeQuitStep = { [unowned model = app.model] step in
            steps.all.append(step)
            #expect(!model.isExporting)
            if step != .quit { #expect(!model.isDeveloping) }
        }
        return { steps.all }
    }

    /// A batch of two photos with something else going on. Returns after the start of the batch, before anything has ended.
    private func busy(_ company: Company) async throws -> (app: TestApp, batch: BatchExport, open: () -> Void, single: URL, out: URL) {
        let (app, ids, out) = try await launch(photos: 2, height: 100)
        let model = app.model
        let single = app.dir.appendingPathComponent("single.tiff")
        try await openPhoto(ids[1], app)
        let check = await model.checkBatch(ids, settings(out))
        if company == .runningDevelop { model.developFullResolution() }
        if company == .runningExport { model.startExport(to: single, format: .tiff16) }
        try #require(model.startBatch(check, existing: .keepBoth))
        let batch = try #require(model.batch)
        let gate = Gate(batch, at: .decode, of: "0.tif")
        if [.none, .waitingDevelop, .waitingExport].contains(company) { try await app.wait("the first photo") { gate.isReached } }
        if company == .waitingDevelop { model.developFullResolution() }
        if company == .waitingExport { model.startExport(to: single, format: .tiff16) }
        return (app, batch, gate.open, single, out)
    }

    private func question(_ company: Company) -> QuitQuestion {
        QuitQuestion(fileName: [.waitingExport, .runningExport].contains(company) ? "single.tiff" : nil, photosLeft: 2, photos: 2)
    }

    @Test(arguments: Company.allCases) func quittingCanWaitForEverything(company: Company) async throws {
        let (app, batch, open, single, out) = try await busy(company)
        let model = app.model
        let steps = record(app)
        // First "Don't Quit": nothing changes.
        var asked: QuitQuestion?
        #expect(model.shouldTerminate { asked = $0; return .stay } == .terminateCancel)
        #expect(asked == question(company))
        #expect(model.quitAfterExport == nil)
        #expect(model.shouldTerminate { _ in .finishExport } == .terminateCancel)
        #expect(!model.quitsWithLastWindow)
        open()
        try await app.wait("the end", seconds: 120) { !steps().isEmpty }
        #expect(steps() == [.quit])
        #expect(batch.end == .finished && batch.counts.done == 2)
        #expect(try names(out).count == 2)
        #expect(FileManager.default.fileExists(atPath: single.path) == (question(company).fileName != nil))
        try await app.wait("the develop") { !model.isDeveloping }
        #expect(steps() == [.quit])
    }

    @Test(arguments: Company.allCases) func quittingCanCancelEverything(company: Company) async throws {
        let (app, batch, open, single, out) = try await busy(company)
        let model = app.model
        let steps = record(app)
        #expect(model.shouldTerminate { _ in .cancelExport } == .terminateLater)
        #expect(steps().isEmpty)
        #expect(model.waitingTurn == nil)
        open()
        try await app.wait("the end", seconds: 120) { !steps().isEmpty }
        #expect(steps() == [.replyToQuit])
        #expect(batch.end == .cancelled)
        #expect(!model.isDeveloping && !model.isExporting)
        #expect(try names(out) == [])
        #expect(!FileManager.default.fileExists(atPath: single.path))
        try await Task.sleep(for: .milliseconds(200))
        #expect(steps() == [.replyToQuit])
    }

    @Test(arguments: Company.allCases) func stayingChangesNothing(company: Company) async throws {
        let (app, batch, open, single, out) = try await busy(company)
        let steps = record(app)
        #expect(app.model.shouldTerminate { _ in .finishExport } == .terminateCancel)
        // Asked again, and thought better of it.
        #expect(app.model.shouldTerminate { _ in .stay } == .terminateCancel)
        open()
        try await end(batch, app)
        try await app.wait("the rest") { !app.model.isExporting && !app.model.isDeveloping }
        #expect(batch.counts.done == 2)
        #expect(try names(out).count == 2)
        #expect(FileManager.default.fileExists(atPath: single.path) == (question(company).fileName != nil))
        #expect(steps().isEmpty)
    }

    @Test func latentStaysIfSomethingFailedOrWasCancelled() async throws {
        // The batch fails in part, and a develop has to be through before the alert.
        var (app, batch, open, single, out) = try await busy(.waitingDevelop)
        var steps = record(app)
        #expect(app.model.shouldTerminate { _ in .finishExport } == .terminateCancel)
        try FileManager.default.removeItem(at: app.dir.appendingPathComponent("0.tif"))
        open()
        try await app.wait("the end", seconds: 120) { !steps().isEmpty }
        #expect(steps() == [.stay(QuitProblem(
            title: "Not everything was exported, so Latent is still open", text: "Exported 1 of 2 photos, 1 failed"
        ))])
        #expect(app.model.quitAfterExport == nil)

        // The batch is fine, the export isn't.
        (app, batch, open, single, out) = try await busy(.waitingExport)
        steps = record(app)
        #expect(app.model.shouldTerminate { _ in .finishExport } == .terminateCancel)
        app.model.cancelExport()
        #expect(steps().isEmpty)
        open()
        try await app.wait("the end", seconds: 120) { !steps().isEmpty }
        #expect(steps() == [.stay(nil)])
        #expect(batch.counts.done == 2)

        // The other way round.
        (app, batch, open, single, out) = try await busy(.none)
        steps = record(app)
        app.model.startExport(to: app.dir.appendingPathComponent("missing folder/a.tiff"), format: .tiff16)
        #expect(app.model.shouldTerminate { _ in .finishExport } == .terminateCancel)
        open()
        try await app.wait("the end", seconds: 120) { !steps().isEmpty }
        guard case let .stay(problem?) = steps().first else { Issue.record("\(steps())"); return }
        #expect(problem.title == "The export failed, so Latent is still open")
        #expect(problem.text.hasPrefix("Export of a.tiff failed: "))
        #expect(steps().count == 1 && batch.counts.done == 2)

        // Cancelled by hand.
        (app, batch, open, single, out) = try await busy(.none)
        steps = record(app)
        #expect(app.model.shouldTerminate { _ in .finishExport } == .terminateCancel)
        batch.cancel()
        open()
        try await app.wait("the end", seconds: 120) { !steps().isEmpty }
        #expect(steps() == [.stay(nil)])
        #expect(try names(out) == [])
        _ = single
    }

    @Test(arguments: [QuitChoice.finishExport, .cancelExport, .stay])
    func aBatchMayEndWhileTheQuestionIsOpen(choice: QuitChoice) async throws {
        let (app, batch, _, _, _) = try await busy(.runningDevelop)
        let model = app.model
        let steps = record(app)
        // Waiting for the develop, so it ends as soon as it is cancelled.
        let reply = model.shouldTerminate { _ in batch.cancel(); return choice }
        #expect(!batch.isRunning)
        switch choice {
        case .finishExport: #expect(reply == .terminateNow)
        case .stay: #expect(reply == .terminateCancel)
        case .cancelExport:
            #expect(reply == .terminateLater)
            try await app.wait("the develop") { !model.isDeveloping }
            #expect(steps() == [.replyToQuit])
        }
        try await app.wait("the develop") { !model.isDeveloping }
        #expect(steps() == (choice == .cancelExport ? [.replyToQuit] : []))
        #expect(model.quitAfterExport == nil)

        // With a failure the app stays, although nothing is left to wait for. In a test nothing but a cancel can end during the question.
        let (other, waiting, _, _, _) = try await busy(.runningDevelop)
        #expect(other.model.shouldTerminate { _ in
            other.model.endings.batchFailure = "Failed"
            waiting.cancel()
            return .finishExport
        } == .terminateCancel)
        #expect(other.model.quitAfterExport == nil)
        try await other.wait("the develop") { !other.model.isDeveloping }
    }

    @Test func theQuestionFitsWhatIsRunning() {
        #expect(QuitQuestion(fileName: "a.tiff").title == "“a.tiff” is still being exported")
        #expect(QuitQuestion(fileName: "a.tiff").text == "If you cancel the export, no file is saved.")
        #expect(QuitQuestion(photosLeft: 12, photos: 48).title == "12 of 48 photos are not exported yet")
        #expect(QuitQuestion(photosLeft: 1, photos: 48).title == "1 of 48 photos is not exported yet")
        #expect(QuitQuestion(photosLeft: 1, photos: 1).title == "1 of 1 photo is not exported yet")
        #expect(QuitQuestion(fileName: "a.tiff", photosLeft: 12, photos: 48).title == "12 of 48 photos and “a.tiff” are not exported yet")
    }
}
}

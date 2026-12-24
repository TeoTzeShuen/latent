import AppKit
import FilmSimCore
import Foundation
import Testing
@testable import Latent

/// Inside `WorkSafetyTests` so that they take turns: every app that starts reloads the shared add-ons, which drops developed pictures.
extension WorkSafetyTests {

/// The same file is in the catalog once, and what goes wrong with the catalog is shown.
@MainActor @Suite struct CatalogSafetyAppTests {
    /// Adds small photos from Finder's drag and drop, and returns their IDs in that order.
    @discardableResult private func add(_ urls: [URL], to app: TestApp) async throws -> [UUID] {
        app.model.library.setTab(.lightTable)
        app.model.importFiles(urls: urls)
        try await app.wait("the photos") { urls.allSatisfy { id(of: $0, in: app) != nil } }
        return urls.compactMap { id(of: $0, in: app) }
    }

    private func id(of url: URL, in app: TestApp) -> UUID? {
        app.model.frames.first { $0.bracketRefs == nil && $0.sourceURL?.path == url.path }?.id
    }

    private func small(_ name: String, in app: TestApp) throws -> URL { try app.photo(name, width: 600, height: 40) }

    /// How often each file is in the catalog, merged photos aside.
    private func paths(_ app: TestApp) -> [String] {
        app.model.frames.filter { $0.bracketRefs == nil }.compactMap { $0.sourceURL?.lastPathComponent }.sorted()
    }

    /// Nothing can replace a folder with something in it.
    private func blockSaving(_ app: TestApp) throws {
        let catalog = app.catalogDir.appendingPathComponent("catalog-v2.json")
        try? FileManager.default.removeItem(at: catalog)
        try FileManager.default.createDirectory(at: catalog.appendingPathComponent("x"), withIntermediateDirectories: true)
    }

    private func allowSaving(_ app: TestApp) throws {
        try FileManager.default.removeItem(at: app.catalogDir.appendingPathComponent("catalog-v2.json"))
    }

    private func savedCatalog(_ app: TestApp) -> LatentCatalog { CatalogStore(directory: app.catalogDir).loadReadOnly().catalog }

    // MARK: - A7-12

    @Test func duplicateIDsDoNotCrashTheLaunch() async throws {
        let id = UUID()
        let app = try await TestApp { dir in
            try CatalogStore(directory: dir).save(LatentCatalog(frames: ["a", "b", "a"].map {
                CatalogFrame(id: id, name: $0, file: CatalogFileRef(path: "/nowhere/\($0).dng", bookmark: nil))
            }))
        }
        #expect(app.model.frames.map(\.name) == ["a", "b"])
    }

    // MARK: - A8-16

    @Test func locatingAPhotoDoesNotLinkAnotherToAFileThatIsAlreadyHere() async throws {
        let app = try await TestApp()
        let model = app.model
        let fm = FileManager.default
        let old = app.dir.appendingPathComponent("old"), new = app.dir.appendingPathComponent("new")
        for dir in [old, new] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let missing = try await add(["a", "b", "c", "d"].map { try small("old/\($0).tif", in: app) }, to: app)
        // The same missing photo twice, as an older version could leave it.
        var twin = try #require(model.library.frame(missing[2]))
        twin = RollFrame(id: UUID(), name: twin.name, sourceURL: twin.sourceURL, fullWidth: 0, fullHeight: 0, fileRef: twin.fileRef)
        model.frames.append(twin)
        model.library.refresh()
        for name in ["a", "b", "c", "d"] {
            try fm.removeItem(at: old.appendingPathComponent("\(name).tif"))
            _ = try small("new/\(name).tif", in: app)
        }
        // b was added again from the new folder; d is only the first file of a merged photo there.
        let newB = try await add([new.appendingPathComponent("b.tif")], to: app)[0]
        let d = new.appendingPathComponent("d.tif")
        model.frames.append(RollFrame(
            id: UUID(), name: "d (HDR)", sourceURL: d, bracketURLs: [d, d], fullWidth: 0, fullHeight: 0,
            fileRef: CatalogFileRef(url: d), bracketRefs: [CatalogFileRef(url: d), CatalogFileRef(url: d)]
        ))
        for i in model.frames.indices { _ = model.frames[i].resolveFileRefs() }
        model.library.refresh()
        #expect(model.frames.filter(\.isOffline).count == 5)

        model.relink(missing[0], to: new.appendingPathComponent("a.tif"))
        #expect(model.library.message?.text == "Also found 2 other photos in that folder.")
        #expect(model.library.frame(missing[1])?.isOffline == true)
        #expect(model.library.frame(newB)?.isOffline == false)
        #expect(model.library.frame(missing[2])?.isOffline == false)
        #expect(model.library.frame(twin.id)?.isOffline == true)
        #expect(model.library.frame(missing[3])?.sourceURL?.lastPathComponent == "d.tif")
        #expect(model.library.frame(missing[3])?.isOffline == false)
    }

    // MARK: - A9-12

    @Test func undoingARemovalKeepsThePhotoThatWasAddedAgain() async throws {
        let app = try await TestApp()
        let library = app.model.library
        let urls = try ["a.tif", "b.tif", "c.tif"].map { try small($0, in: app) }
        let ids = try await add(urls, to: app)
        library.addRoll(named: "Trip", with: [ids[2], ids[0], ids[1]])
        library.forget([ids[0], ids[1]])
        let again = try await add([urls[0]], to: app)[0]
        library.undo()
        #expect(paths(app) == ["a.tif", "b.tif", "c.tif"])
        #expect(library.frame(again) != nil && library.frame(ids[0]) == nil)
        #expect(library.rolls.first?.frameIDs == [ids[2], again, ids[1]])
        #expect(library.message?.text == "Undid: Removed · b.tif. a.tif has been added again and was left alone")

        library.redo()
        #expect(library.message?.text == "Removed · b.tif")
        #expect(library.frame(again) != nil && library.frame(ids[1]) == nil)
        #expect(paths(app) == ["a.tif", "c.tif"])
        library.undo()
        #expect(paths(app) == ["a.tif", "b.tif", "c.tif"])
        #expect(library.rolls.first?.frameIDs == [ids[2], again, ids[1]])
    }

    @Test func undoingARemovalWithNothingToBringBackSaysSo() async throws {
        let app = try await TestApp()
        let library = app.model.library
        let url = try small("a.tif", in: app)
        let id = try await add([url], to: app)[0]
        library.addRoll(named: "Trip", with: [id])
        library.forget([id])
        let again = try await add([url], to: app)[0]
        library.undo()
        #expect(app.model.frames.map(\.id) == [again])
        #expect(library.rolls.first?.frameIDs == [again])
        #expect(library.message?.text == "a.tif has been added again and was left alone")
        #expect(library.redoLabel == nil)
    }

    @Test func aPhotoThatWasAddedAgainGetsBackWhatItLacks() async throws {
        let app = try await TestApp()
        let model = app.model, library = app.model.library
        let urls = try ["a.tif", "b.tif"].map { try small($0, in: app) }
        let ids = try await add(urls, to: app)
        library.select(Set(ids), focus: ids[0])
        library.adjustExposure(by: 1)
        library.setFlag(.pick)
        library.setRating(4)
        let old = try ids.map { try #require(library.frame($0)) }
        library.forget(ids)
        let again = try await add(urls, to: app)
        // a is only open, b gets a look and stars of its own.
        library.select([again[1]], focus: again[1])
        library.adjustExposure(by: -1)
        library.setRating(2)
        let own = try #require(library.frame(again[1]))
        library.openInDarkroom(again[0])
        try await app.wait("the photo") { !model.isLoadingFrame }
        library.setTab(.lightTable)
        #expect(library.frame(again[0])?.edit == nil && model.activeFrameID == again[0])
        // Its own marks and look were steps too.
        while library.undoLabel?.hasPrefix("Removed") == false { library.undo() }
        let i = try #require(library.index(of: again[1]))
        model.frames[i].edit = own.edit
        model.frames[i].history = own.history
        model.frames[i].rating = own.rating

        library.undo()
        #expect(Set(model.frames.map(\.id)) == Set(again))
        let a = try #require(library.frame(again[0])), b = try #require(library.frame(again[1]))
        #expect(a.edit == old[0].edit && a.history == old[0].history && a.flag == .pick && a.rating == 4)
        #expect(b.edit == own.edit && b.history == own.history && b.flag == .pick && b.rating == 2)
        #expect(model.activeFrameID == nil)
        #expect(library.message?.text == "2 photos have been added again and got earlier settings, flags, stars or comments back")
        try await app.wait("the thumbnail") { library.frame(again[0]).map { !model.needsPreview($0) } == true }
        // The look that came back is what the Darkroom opens with.
        library.openInDarkroom(again[0])
        try await app.wait("the photo") { !model.isLoadingFrame }
        #expect(model.exposureEV == old[0].edit?.settings.exposureEV)
    }

    @Test func theMessageNamesWhatOnePhotoGotBack() async throws {
        let app = try await TestApp()
        let library = app.model.library
        let urls = try ["a.tif", "b.tif"].map { try small($0, in: app) }
        let ids = try await add(urls, to: app)
        library.select([ids[0]], focus: ids[0])
        library.setFlag(.reject)
        library.setRating(3)
        library.forget(ids)
        let again = try await add([urls[0]], to: app)[0]
        library.undo()
        #expect(library.message?.text == "Undid: Removed · b.tif. a.tif has been added again and got its earlier flag and stars back")
        library.redo()
        #expect(app.model.frames.map(\.id) == [again])
        #expect(library.frame(again)?.flag == .reject)
    }

    @Test func aMergedPhotoComesBackNextToItsFirstFile() async throws {
        let app = try await TestApp()
        let model = app.model, library = app.model.library
        let url = try small("a.tif", in: app)
        let merged = RollFrame(
            id: UUID(), name: "a (HDR)", sourceURL: url, bracketURLs: [url, url], fullWidth: 0, fullHeight: 0,
            fileRef: CatalogFileRef(url: url), bracketRefs: [CatalogFileRef(url: url), CatalogFileRef(url: url)]
        )
        model.frames.append(merged)
        library.refresh()
        library.forget([merged.id])
        let id = try await add([url], to: app)[0]
        library.undo()
        #expect(Set(model.frames.map(\.id)) == [merged.id, id])
        // And the other way round: the merged photo is no reason to leave the plain one out.
        library.forget([id])
        library.undo()
        #expect(Set(model.frames.map(\.id)) == [merged.id, id])
    }

    // MARK: - A7-11

    @Test func aFailedSaveOnQuitAsks() async throws {
        let app = try await TestApp()
        let model = app.model
        func mustNotAsk(_ failure: String) -> Bool { Issue.record("Asked although it was saved: \(failure)"); return true }
        let id = try await app.open(try small("a.tif", in: app))
        model.exposureEV = 1
        #expect(model.shouldTerminate(quitUnsaved: mustNotAsk) == .terminateNow)
        #expect(savedCatalog(app).frames.first?.edit?.settings.exposureEV == 1)

        // Ending a crop looks for its typing field in the app's windows.
        _ = NSApplication.shared
        // An open crop is applied by the attempt, and after "Don't Quit" everything goes on.
        model.beginCrop()
        try #require(model.cropSession != nil)
        model.cropSession?.turn(clockwise: true)
        try blockSaving(app)
        var failures: [String] = []
        #expect(model.shouldTerminate(quitUnsaved: { failures.append($0); return false }) == .terminateCancel)
        #expect(failures.count == 1 && failures.first?.isEmpty == false)
        #expect(model.cropSession == nil)
        let cropped = try #require(model.library.frame(id)?.edit?.crop)
        try await app.wait("the notice", seconds: 5) { model.unsavedReason != nil }
        model.exposureEV = 2
        #expect(model.library.frame(id)?.edit?.settings.exposureEV == 2)
        #expect(model.shouldTerminate(quitUnsaved: { _ in true }) == .terminateNow)

        try allowSaving(app)
        #expect(model.shouldTerminate(quitUnsaved: mustNotAsk) == .terminateNow)
        #expect(savedCatalog(app).frames.first?.edit?.settings.exposureEV == 2)
        #expect(savedCatalog(app).frames.first?.edit?.crop == cropped)
        #expect(model.cropSession == nil)
        try await app.wait("the notice to go", seconds: 5) { model.unsavedReason == nil }
    }

    /// "Don't Quit" after closing the window: only the alert was left, and closing that asked again for ever.
    @Test func aClosedWindowComesBack() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 200, height: 60), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        window.close()
        #expect(!window.isVisible)
        DarkroomViewModel.showMainWindow(window)
        #expect(window.isVisible)
        window.close()
    }

    /// "Finish Export, Then Quit" after closing the window: the question was the last window, and closing that asked again.
    @Test func waitingForAnExportToQuitDoesNotAskAgain() async throws {
        let app = try await TestApp()
        let model = app.model
        let delegate = LatentAppDelegate()
        #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
        delegate.quitsWithLastWindow = { model.quitsWithLastWindow }
        #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))

        let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 200, height: 60), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main")
        defer { window.close() }
        window.orderFront(nil)
        window.close()
        try await app.open(try app.photo("a.tif", width: 1500, height: 1000))
        model.startExport(to: app.dir.appendingPathComponent("a.tiff"), format: .tiff16)
        #expect(model.shouldTerminate { _ in .finishExport } == .terminateCancel)
        #expect(!delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
        #expect(!window.isVisible)
        // An export that is cancelled doesn't quit, so the window is needed again.
        model.cancelExport()
        try await app.wait("the export", seconds: 120) { model.exportJob == nil }
        #expect(window.isVisible)
        #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
    }

    @Test func theLastResortSavesOnlyWhatIsNew() async throws {
        let app = try await TestApp()
        let catalog = app.catalogDir.appendingPathComponent("catalog-v2.json")
        let id = try await app.open(try small("a.tif", in: app))
        try await app.wait("the background work") { app.model.library.frame(id)?.capture != nil && app.model.previewTask == nil }
        #expect(app.model.shouldTerminate(quitUnsaved: { _ in false }) == .terminateNow)
        let mark = Data("not written again".utf8)
        try mark.write(to: catalog)
        app.model.saveCatalogIfChangedSinceQuitting()
        #expect(try Data(contentsOf: catalog) == mark)
        app.model.exposureEV = 1
        app.model.saveCatalogIfChangedSinceQuitting()
        #expect(savedCatalog(app).frames.first?.edit?.settings.exposureEV == 1)
    }

    @Test func aFailedSaveLeavesTheExportRunningUnlessTheUserQuits() async throws {
        let app = try await TestApp()
        let model = app.model
        try await app.open(try app.photo("a.tif", width: 1500, height: 1000))
        try blockSaving(app)
        model.startExport(to: app.dir.appendingPathComponent("a.tiff"), format: .tiff16)
        #expect(model.shouldTerminate(ask: { _ in .finishExport }, quitUnsaved: { _ in Issue.record("Too early"); return true }) == .terminateCancel)
        #expect(model.quitAfterExport == .ifExported)
        #expect(model.shouldTerminate(ask: { _ in .cancelExport }, quitUnsaved: { _ in false }) == .terminateCancel)
        #expect(model.quitAfterExport == nil)
        #expect(model.exportJob?.cancelFlag.isCancelled == false)
        #expect(model.shouldTerminate(ask: { _ in .cancelExport }, quitUnsaved: { _ in true }) == .terminateLater)
        #expect(model.exportJob?.cancelFlag.isCancelled == true)
        // The answer to macOS can't be given in a test.
        model.quitAfterExport = nil
        try await app.wait("the export", seconds: 120) { model.exportJob == nil }
    }

    // MARK: - A7-9

    @Test func aCatalogThatCannotBeReadIsNeverWrittenAndQuittingDoesNotAsk() async throws {
        let first = try await TestApp()
        try await first.open(try small("a.tif", in: first))
        first.model.saveCatalogNow()
        let data = try Data(contentsOf: first.catalogDir.appendingPathComponent("catalog-v2.json"))
        func setMode(_ mode: Int, _ dir: URL) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: dir.appendingPathComponent("catalog-v2.json").path)
        }
        let app = try await TestApp { dir in
            try data.write(to: dir.appendingPathComponent("catalog-v2.json"))
            try setMode(0, dir)
        }
        #expect(app.model.frames.isEmpty)
        try await app.open(try small("b.tif", in: app))
        #expect(app.model.unsavedReason?.contains("couldn't read its catalog") == true)
        #expect(app.model.shouldTerminate(quitUnsaved: { _ in Issue.record("Asked"); return true }) == .terminateNow)
        try setMode(0o644, app.catalogDir)
        #expect(try Data(contentsOf: app.catalogDir.appendingPathComponent("catalog-v2.json")) == data)
    }

    // MARK: - N13

    @Test func theCatalogWarningStaysUntilItIsDismissed() async throws {
        let app = try await TestApp { try Data("broken".utf8).write(to: $0.appendingPathComponent("catalog-v2.json")) }
        #expect(app.model.catalogWarning?.contains("damaged") == true)
        try await app.open(try small("a.tif", in: app))
        #expect(app.model.catalogWarning?.contains("damaged") == true)
        #expect(app.model.errorMessage == nil)
        let broken = app.dir.appendingPathComponent("b.tif")
        try Data("not a photo".utf8).write(to: broken)
        try await app.open(broken)
        #expect(app.model.errorMessage != nil && app.model.catalogWarning != nil)
        app.model.catalogWarning = nil
        app.model.saveCatalogNow()
        let next = try await TestApp(reusing: app)
        #expect(next.model.catalogWarning == nil)
    }
}

}

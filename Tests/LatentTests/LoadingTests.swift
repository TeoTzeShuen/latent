import AppKit
import FilmSimCore
import Foundation
import Testing
@testable import Latent

/// Inside `WorkSafetyTests` so that the two take turns: every app that starts reloads the shared add-ons, which drops developed pictures.
extension WorkSafetyTests {

/// REVIEW.md M33, M34, M36, M41: missing and changed files, memory, and decodes nobody waits for.
@MainActor @Suite struct LoadingTests {
    private func launch(reusing other: TestApp? = nil, prepare: (URL) throws -> Void = { _ in }) async throws -> TestApp {
        let app = try await TestApp(reusing: other, prepare: prepare)
        app.model.previewGrainEnabled = false
        return app
    }

    private func settled(_ app: TestApp) async throws {
        try await app.wait("the checks and previews") {
            app.model.sweepTask == nil && app.model.previewTask == nil && !app.model.isLoadingFrame
        }
    }

    private func diskConnected() {
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didMountNotification, object: nil)
    }

    private func cameBackToTheApp() {
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    // MARK: - M33

    /// A folder outside the catalog's reach stands in for a disk: bookmarks follow a renamed file, so it is copied and deleted.
    private func unplug(_ url: URL) throws -> Data {
        let data = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        return data
    }

    @Test func aPhotoOnAReconnectedDiskIsBack() async throws {
        let app = try await launch()
        let model = app.model
        let url = try app.photo("a.tif")
        let id = try await app.open(url)
        try await app.open(try app.photo("b.tif"))
        try await settled(app)
        let data = try unplug(url)
        model.library.openInDarkroom(id)
        #expect(model.library.frame(id)?.isOffline == true)
        #expect(model.displayedAfterTexture == nil)

        try data.write(to: url)
        diskConnected()
        try await app.wait("the open photo", seconds: 20) { model.displayedAfterTexture != nil }
        #expect(model.library.frame(id)?.isOffline == false)
        #expect(model.errorMessage == nil)
    }

    @Test func aPhotoThatComesBackWhileTheLightTableIsShownOpensAgain() async throws {
        let app = try await launch()
        let model = app.model
        let url = try app.photo("a.tif")
        try await app.open(url)
        try await settled(app)
        let data = try unplug(url)
        model.selectFrame(try #require(model.activeFrameID))
        model.library.setTab(.lightTable)
        try data.write(to: url)
        diskConnected()
        try await app.wait("the check", seconds: 20) { model.activeFrame?.isOffline == false }
        model.library.setTab(.darkroom)
        try await app.wait("the open photo", seconds: 20) { model.displayedAfterTexture != nil }
    }

    @Test func theOpenPhotoLoadsAfterItWasLocatedFromTheLightTable() async throws {
        let app = try await launch()
        let model = app.model
        let url = try app.photo("a.tif")
        let id = try await app.open(url)
        try await settled(app)
        let data = try unplug(url)
        model.selectFrame(id)
        model.library.setTab(.lightTable)
        let found = app.dir.appendingPathComponent("found.tif")
        try data.write(to: found)
        model.relink(id, to: found)
        #expect(model.library.frame(id)?.isOffline == false)
        model.library.setTab(.darkroom)
        try await app.wait("the open photo", seconds: 20) { model.displayedAfterTexture != nil }
    }

    // MARK: - M34

    @Test func fullResolutionMemoryIsFreedWhenThePhotoIsClosed() async throws {
        let app = try await launch()
        let model = app.model
        let worker = try #require(model.worker)
        let a = try await app.open(try app.photo("a.tif"))
        let b = try await app.open(try app.photo("b.tif", width: 600, height: 40))
        /// What the worker has of photo a: the developed picture, and with other settings the session it was made in.
        func held() async throws -> (developed: LinearImage?, session: FilmRenderSession?) {
            let frame = try #require(model.library.frame(a))
            let source = FrameSource(
                url: frame.sourceURL, bracketURLs: nil, decodeMode: .cameraWB, highlightMode: .reconstruct, stamp: frame.fileStamp
            )
            var other = model.currentDevelopOptions
            other.seed += 1
            return (await worker.exportInput(frameID: a, source: source, options: model.currentDevelopOptions).developed,
                    await worker.exportInput(frameID: a, source: source, options: other).session)
        }
        func develop() async throws {
            model.developFullResolution()
            try await app.wait("the develop") { !model.isDeveloping }
            #expect(model.showingFullRes)
            #expect(try await held().developed != nil)
        }
        model.selectFrame(a)
        try await app.wait("a") { !model.isLoadingFrame }
        weak var session: FilmRenderSession?
        var decodes = 0, decodesAfterExport = 0
        try await app.undisturbed {
            try await develop()
            session = try await held().session
            #expect(session != nil)

            // The Light Table alone changes nothing. With another photo in focus the picture stays, the session goes.
            model.library.setTab(.lightTable)
            #expect(model.library.focusID == a)
            try await Task.sleep(for: .milliseconds(200))
            #expect(session != nil)
            model.library.select([b], focus: b)
            try await app.wait("the session to go", seconds: 20) { session == nil }
            model.library.select([a], focus: a)
            model.library.setTab(.darkroom)
            #expect(model.showingFullRes)
            #expect(model.displayedAfterTexture?.texture.width == 600)
            decodes = await model.decoder.started
            model.startExport(to: app.dir.appendingPathComponent("a.tiff"), format: .tiff16)
            try await app.wait("the export") { model.exportJob == nil }
            decodesAfterExport = await model.decoder.started
        }
        #expect(decodesAfterExport == decodes)
        try await develop()

        session = try await held().session
        #expect(session != nil)
        model.releaseActiveFrame()
        try await app.wait("the session to go", seconds: 20) { session == nil }
        #expect(try await held().developed == nil)

        model.selectFrame(a)
        try await app.wait("a") { !model.isLoadingFrame }
        try await develop()
        session = try await held().session
        #expect(session != nil)
        model.selectFrame(b)
        try await app.wait("b") { !model.isLoadingFrame }
        try await app.wait("the session to go", seconds: 20) { session == nil }
        #expect(try await held().developed == nil)
    }

    // MARK: - M36

    @Test func aChangedFileIsReadAgainEverywhere() async throws {
        let app = try await launch()
        let model = app.model
        let url = try app.photo("a.tif")
        let id = try await app.open(url)
        model.exposureEV = 1
        model.commitPendingHistory()
        try await settled(app)
        try await app.wait("the thumbnail") { model.library.frame(id).map { !model.needsPreview($0) } == true && model.thumbnails.exists(id) }
        let thumbnail = try Data(contentsOf: model.catalogStore.previewURL(for: id))
        let loupe = try #require(await model.loupeImage(id, .film))
        #expect(loupe.width == 600 && loupe.height == 400)
        let key = model.loupeKey(id, .film)

        // Opened again.
        _ = try app.photo("a.tif", width: 900, height: 300)
        try await app.open(try app.photo("b.tif"))
        model.library.openInDarkroom(id)
        try await app.wait("the new file") { !model.isLoadingFrame }
        #expect(model.activeFullSize == (900, 300))
        #expect(model.activeProxySize == (900, 300))
        #expect(model.exposureEV == 1)
        #expect(model.loupeKey(id, .film) != key)
        let newLoupe = try #require(await model.loupeImage(id, .film))
        #expect(newLoupe.width == 900 && newLoupe.height == 300)
        try await app.wait("the new thumbnail") { (try? Data(contentsOf: model.catalogStore.previewURL(for: id))) != thumbnail }
        #expect(await model.smallCopy(of: id)?.image.width == 640)

        // While it is open, on coming back to the app.
        try await settled(app)
        _ = try app.photo("a.tif", width: 300, height: 500)
        cameBackToTheApp()
        try await app.wait("the reload") { model.activeFullSize == (300, 500) }
        #expect(model.statusNotice == "The photo’s file has changed, so it was loaded again.")

        // While it is open, on Develop and Export.
        try await settled(app)
        _ = try app.photo("a.tif", width: 500, height: 300)
        model.developFullResolution()
        #expect(!model.isDeveloping)
        try await app.wait("the reload") { !model.isLoadingFrame }
        model.developFullResolution()
        try await app.wait("the develop") { !model.isDeveloping }
        #expect(model.lastMetrics?.width == 500)
        _ = try app.photo("a.tif", width: 700, height: 300)
        let out = app.dir.appendingPathComponent("out.tiff")
        model.startExport(to: out, format: .tiff16)
        try await app.wait("the export") { model.exportJob == nil && !model.isLoadingFrame }
        #expect(try RawLoader.load(url: out, colorSpace: .linearDisplayP3).width == 700)
        #expect(model.activeFullSize == (700, 300))
        #expect(model.activeFrame?.edit?.settings.exposureEV == 1)
    }

    /// Of a photo that isn't open, across a restart.
    @Test func aThumbnailOfAChangedFileIsMadeAgainAfterARestart() async throws {
        let app = try await launch()
        let id = try await app.open(try app.photo("a.tif"))
        try await app.wait("the thumbnail") { app.model.thumbnails.exists(id) }
        try await settled(app)
        app.model.library.setTab(.lightTable)
        app.model.saveCatalogNow()
        _ = try app.photo("a.tif", width: 200, height: 600)
        let again = try await launch(reusing: app)
        try await again.wait("the check") { again.model.library.frame(id)?.fileStamp != nil }
        try await again.wait("the new thumbnail") { again.model.library.frame(id)?.fullWidth == 200 }
    }

    /// A catalog as the version before this one wrote it: thumbnail keys and copies without the photo's file date.
    @Test func thumbnailsOfAnOlderVersionAreKeptUnlessThePhotoIsNewer() async throws {
        let first = try await launch()
        let kept = try await first.open(try first.photo("kept.tif"))
        let changed = try await first.open(try first.photo("changed.tif"))
        try await first.wait("the thumbnails") { first.model.thumbnails.exists(kept) && first.model.thumbnails.exists(changed) }
        try await settled(first)
        first.model.library.setTab(.lightTable)
        for i in first.model.frames.indices {
            first.model.frames[i].previewKey = first.model.frames[i].previewKey.map { String($0.prefix { $0 != "@" }) }
        }
        first.model.saveCatalogNow()
        let url = first.dir.appendingPathComponent("changed.tif")
        _ = try first.photo("changed.tif", width: 200, height: 600)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: url.path)

        let app = try await launch(reusing: first)
        try await app.wait("the new thumbnail") { app.model.library.frame(changed)?.fullWidth == 200 }
        try await settled(app)
        // Only the changed photo was decoded.
        #expect(await app.model.decoder.started == 1)
        #expect(app.model.frames.allSatisfy { !app.model.needsPreview($0) && $0.previewKey?.contains("@") == true })
        #expect(app.model.library.frame(kept)?.fullWidth == 600)
    }

    // MARK: - M41

    /// A photo that keeps the decoder busy for a while.
    private func big(in app: TestApp) throws -> URL {
        let url = app.dir.appendingPathComponent("0.tif")
        try ImageExporter.export(LinearImage(width: 3000, height: 2000, pixels: [Float](repeating: 0.2, count: 24_000_000)), to: url)
        return url
    }

    /// The imported photos once their previews are built, without the proxies that left in memory.
    private func undecoded(_ urls: [URL], in app: TestApp) async throws -> [UUID] {
        let ids = urls.map { url in app.model.frames.first { $0.name == url.lastPathComponent }!.id }
        try await app.wait("the thumbnails") { ids.allSatisfy(app.model.thumbnails.exists) }
        try await settled(app)
        for id in ids { await app.model.worker?.removeCachedProxies(frameID: id) }
        return ids
    }

    @Test func photosPassedInTheLoupeAreNotDecoded() async throws {
        let app = try await launch()
        let model = app.model
        let urls = try [big(in: app)] + (1..<8).map { try app.photo("\($0).tif", width: 600, height: 40) }
        model.importFiles(urls: urls)
        try await app.wait("the photos") { model.library.ids.count == 8 }
        let ids = try await undecoded(urls, in: app)
        let before = await model.decoder.started

        let first = Task { await model.loupeImage(ids[0], .detail) }
        try await Task.sleep(for: .milliseconds(100))
        for id in ids[1...6] {
            let passed = Task { await model.loupeImage(id, .film) }
            try await Task.sleep(for: .milliseconds(10))
            passed.cancel()
        }
        #expect(await model.loupeImage(ids[7], .film) != nil)
        _ = await first.value
        #expect(await model.decoder.started - before == 2)
    }

    @Test func aPhotoPassedInTheDarkroomIsNotDecoded() async throws {
        let app = try await launch()
        let model = app.model
        let big = try big(in: app)
        let urls = try ["a.tif", "b.tif", "c.tif"].map { try app.photo($0, width: 600, height: 40) }
        model.importFiles(urls: [big] + urls)
        try await app.wait("the photos") { model.library.ids.count == 4 }
        let ids = try await undecoded([big] + urls, in: app)
        let before = await model.decoder.started

        // Something else has the decoder.
        let busy = Task { await model.loupeImage(ids[0], .detail) }
        try await Task.sleep(for: .milliseconds(100))
        for id in ids[1...3] {
            model.library.openInDarkroom(id)
            try await Task.sleep(for: .milliseconds(20))
        }
        try await app.wait("c") { !model.isLoadingFrame }
        #expect(model.activeFrameID == ids[3])
        #expect(model.displayedAfterTexture != nil)
        _ = await busy.value
        #expect(await model.decoder.started - before == 2)
    }
}

}

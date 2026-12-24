import AppKit
import FilmSimCore
import Foundation
import SwiftUI
import Testing
import simd
@testable import Latent

private extension RawDecodeQueue {
    /// Keeps the decoder busy, as an export does, until `release` is signalled.
    func block(until release: DispatchSemaphore) { _ = release.wait(timeout: .now() + 60) }
}

/// What is on screen belongs to the photo it is shown for, and a control does what it says.
// Takes turns with the other app tests: each app start reloads the shared add-ons, which drops developed pictures.
extension WorkSafetyTests {
@MainActor @Suite struct DarkroomViewTests {
    /// Preview grain takes most of a render, whatever the photo's size.
    private func launch() async throws -> TestApp {
        let app = try await TestApp()
        app.model.previewGrainEnabled = false
        app.model.showFilmStrip = true
        app.model.showHistogram = true
        app.model.compareMode = .after
        return app
    }

    private func table(_ count: Int, in app: TestApp) async throws -> [UUID] {
        app.model.importFiles(urls: try (0..<count).map { try app.photo("\($0).tif", width: 600, height: 40) })
        let library = app.model.library
        try await app.wait("the photos") { library.ids.count == count }
        library.setTab(.lightTable)
        if library.isLoupeOpen { library.toggleLoupe() }
        library.sort = .name
        library.groupByDay = false
        library.filter = LibraryFilter()
        library.refresh()
        return library.ids
    }

    // MARK: - The Grain switch is about the preview only

    @Test func theGrainSwitchLeavesDevelopAndExportAlone() async throws {
        let app = try await launch()
        let model = app.model
        try await app.open(try app.photo("a.tif", width: 300, height: 200))
        #expect(model.currentPreviewOptions.grainMode == .none)
        #expect(model.currentDevelopOptions.grainMode == .crystal)
        #expect(model.activeFrame?.edit == nil)

        // Flipping it is no edit, and the developed picture is still good for an export.
        let source = FrameSource(
            url: model.activeFrame?.sourceURL, bracketURLs: nil, decodeMode: model.decodeMode, highlightMode: model.highlightMode,
            stamp: model.activeFrame?.fileStamp
        )
        let worker = try #require(model.worker), id = try #require(model.activeFrameID)
        var isReusable = false
        try await app.undisturbed {
            model.previewGrainEnabled = false
            model.developFullResolution()
            try await app.wait("the develop") { !model.isDeveloping }
            #expect((model.lastMetrics?.simulatedCrystals ?? 0) > 0)
            let developed = model.displayedAfterTexture?.texture
            model.previewGrainEnabled = true
            try await app.wait("the preview") { model.displayedAfterTexture?.texture !== developed }
            isReusable = await worker.exportInput(frameID: id, source: source, options: model.currentDevelopOptions).developed != nil
        }
        #expect(isReusable)
        #expect(model.activeFrame?.edit == nil)
        #expect(!model.canUndo)
        model.previewGrainEnabled = false
        #expect(model.currentDevelopOptions.grainMode == .crystal)

        // Grain Scale 0 still means none, in every pixel.
        model.grainScale = 0
        model.developFullResolution()
        try await app.wait("the develop") { !model.isDeveloping }
        #expect(model.lastMetrics?.simulatedCrystals == 0)
    }

    // MARK: - M40

    @Test func theFilmStripFollowsTheTab() async throws {
        let app = try await launch()
        let model = app.model
        let film = "stock:liminal_640t"
        let ids = try await table(2, in: app)
        try await app.wait("the previews") { model.batchProgress == nil }
        model.library.openInDarkroom(ids[0])
        try await app.wait("the photo") { !model.isLoadingFrame }
        model.stripItemAppeared(film, in: .darkroom)
        try await app.wait("the Darkroom's strip") { model.stripThumbnails[film] != nil }

        // SwiftUI shows the new tab's strip before it takes the old one away.
        let old = model.stripThumbnails[film]
        model.exposureEV = 2
        model.library.setTab(.lightTable)
        model.stripItemAppeared(film, in: .lightTable)
        model.stripItemDisappeared(film, in: .darkroom)
        try await app.wait("the Light Table's strip", seconds: 5) { model.stripThumbnails[film] !== old }
    }

    // MARK: - Collapsing the strip's groups

    @Test func aCollapsedStripGroupKeepsOnlyItsTag() async throws {
        let app = try await launch()
        let model = app.model
        let before = model.collapsedStripGroups
        defer { model.collapsedStripGroups = before }
        model.collapsedStripGroups = []
        let strip = FilmStripView(model: model, tab: .darkroom)
        let open = strip.elements.map(\.id)
        let group = try #require(model.filmStripItems.first).group
        let films = model.filmStripItems.filter { $0.group == group }.map(\.id)

        model.collapsedStripGroups = [group.tag]
        #expect(strip.elements.map(\.id) == open.filter { !films.contains($0) })
        guard case let .tag(_, collapsedItems) = strip.elements.first else { Issue.record("no tag"); return }
        #expect(collapsedItems?.map(\.id) == films)

        // The next start remembers it.
        #expect(try await TestApp(reusing: app).model.collapsedStripGroups == [group.tag])
        model.collapsedStripGroups = []
        #expect(strip.elements.map(\.id) == open)
    }

    // MARK: - M42

    @Test func sideBySideALookChangeIsForTheFocusedPhoto() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(4, in: app)
        library.select([ids[0], ids[1], ids[2]], focus: ids[1])
        library.toggleLoupe()
        #expect(library.loupeIDs.count == 3)

        library.adjustExposure(by: 1)
        #expect(app.model.frames.filter { $0.edit != nil }.map(\.name) == ["1.tif"])
        #expect(library.message?.text == "Exposure +⅓ EV · 1.tif")
        #expect(library.undoLabel == "Exposure +⅓ EV · 1.tif")
        library.undo()
        #expect(app.model.frames.allSatisfy { $0.edit == nil })

        // In the grid the selection still changes as a whole.
        library.toggleLoupe()
        #expect(library.selectedIDs.count == 3)
        library.adjustExposure(by: 1)
        #expect(app.model.frames.filter { $0.edit != nil }.count == 3)
        #expect(library.message?.text == "Exposure +⅓ EV · 3 photos")
    }

    // MARK: - M44, N8: zoom

    @Test func noZoomStepLeavesThePhotoOffCentreAtFit() async throws {
        let app = try await launch()
        let model = app.model
        try await app.open(try app.photo("a.tif", width: 300, height: 200))
        model.viewportSize = CGSize(width: 900, height: 650)
        let moved = ViewportTransform(zoom: 3, pan: SIMD2(0.4, 0.3))
        for step: (DarkroomViewModel) -> Void in [
            { $0.setZoom(pixelScale: 1) }, { $0.zoomSliderPosition = 0 },
            { m in for _ in 0..<4 { m.stepZoom(in: false) } }, { $0.resetZoom() },
        ] {
            model.transform = moved
            step(model)
            #expect(model.transform == ViewportTransform())
            #expect(model.zoomLabel == "Fit")
        }
    }

    @Test func developChangesNeitherTheZoomNorItsPercentage() async throws {
        let app = try await launch()
        let model = app.model
        try await app.open(try app.photo("a.tif", width: 3000, height: 200))
        model.grainScale = 0
        model.viewportSize = CGSize(width: 600, height: 400)
        model.setZoom(pixelScale: 1)
        #expect(model.zoomLabel == "100%")
        let before = model.transform
        try await app.wait("the preview") { model.displayedAfterTexture != nil }
        model.developFullResolution()
        try await app.wait("the develop") { !model.isDeveloping }
        #expect(model.showingFullRes)
        #expect(model.transform == before)
        #expect(model.zoomLabel == "100%")
    }

    @Test func aHundredPercentIsOnePhotoPixelPerScreenPixel() async throws {
        let app = try await launch()
        let model = app.model
        try await app.open(try app.photo("a.tif", width: 3000, height: 2000))
        model.viewportSize = CGSize(width: 600, height: 400)
        for (scale, zoom): (CGFloat, Float) in [(1, 5), (2, 2.5)] {
            model.viewportScale = scale
            model.setZoom(pixelScale: 1)
            #expect(abs(model.transform.zoom - zoom) < 0.001)
            #expect(model.zoomLabel == "100%")
            model.stepZoom(in: true)
            #expect(model.zoomLabel == "150%")
            model.setZoom(pixelScale: 2)
            #expect(model.zoomLabel == "200%")
        }
        // The cropped picture is what is fitted: a third as wide, so a third of the zoom.
        model.applyCrop(FrameCrop(rect: .init(centerX: 0.5, centerY: 0.5, width: 1.0 / 3, height: 2.0 / 9), ratio: .fixed(3, 2)), label: "Crop")
        model.viewportScale = 1
        model.setZoom(pixelScale: 1)
        #expect(abs(model.transform.zoom - 5.0 / 3) < 0.001)
        #expect(model.zoomLabel == "100%")

        // 200% is in reach however small the canvas, and it is where the slider ends.
        model.applyCrop(nil, label: "Crop Off")
        model.viewportSize = CGSize(width: 300, height: 200)
        model.setZoom(pixelScale: 2)
        #expect(model.zoomLabel == "200%")
        #expect(model.zoomSliderPosition == 1)
        model.stepZoom(in: true)
        #expect(model.zoomLabel == "200%")
    }

    // MARK: - White border

    /// The setting is saved in the test runner's defaults: puts it back.
    private func withBorderSettingRestored(_ body: () async throws -> Void) async throws {
        let key = DarkroomViewModel.showWhiteBorderKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        try await body()
    }

    @Test func theWhiteBorderIsSavedGoesToFitAndIsNotInCropMode() async throws {
        try await withBorderSettingRestored {
            let app = try await launch()
            let model = app.model
            model.showWhiteBorder = false
            try await app.open(try app.photo("a.tif", width: 600, height: 400))
            for on in [true, false, true] {
                model.transform = ViewportTransform(zoom: 3, pan: SIMD2(0.2, 0.1))
                model.showWhiteBorder = on
                #expect(model.transform == ViewportTransform())
                #expect(UserDefaults.standard.bool(forKey: DarkroomViewModel.showWhiteBorderKey) == on)
            }
            try await app.wait("the preview") { model.displayedAfterTexture != nil && model.canCrop }
            #expect(model.effectiveWhiteBorder)
            model.beginCrop()
            #expect(model.isCropping && !model.effectiveWhiteBorder)
            model.cropCancel()
            #expect(model.effectiveWhiteBorder)
        }
    }

    @Test func aHundredPercentWithTheWhiteBorderIsStillOnePhotoPixelPerScreenPixel() async throws {
        try await withBorderSettingRestored {
            let app = try await launch()
            let model = app.model
            model.showWhiteBorder = true
            try await app.open(try app.photo("a.tif", width: 3000, height: 2000))

            // The canvas fills the window; 1000 x 700 of it is free of toolbar and panels.
            let safeArea = EdgeInsets(top: 50, leading: 200, bottom: 100, trailing: 0)
            let border = ViewportLayout.borderWidth(freeArea: CGSize(width: 1000, height: 700))
            #expect(border == 35)
            let insets = DarkroomRootView(model: model).canvasInsets(safeArea, border: border)
            let view = MetalCanvasNSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 850))
            var reported: (size: CGSize, scale: CGFloat)?
            view.onViewportSizeChange = { reported = ($0, $1) }
            view.batchUpdate(
                afterTexture: nil, beforeTexture: nil, transform: ViewportTransform(), compareMode: .after, splitX: 0.5, beforeGain: 1,
                nearestFilter: false, interactionEnabled: true, maxZoom: 20, insets: insets, borderWidth: border,
                microscopeActive: false, microscopeCenter: .zero, microscopeFovFraction: .zero, crop: nil, editDegrees: nil
            )
            try await app.wait("the canvas's size") { reported != nil }
            let (size, scale) = try #require(reported)
            // Without margin and border.
            #expect(size == CGSize(width: 1000 - 2 * (24 + 35), height: 700 - 2 * (24 + 35)))
            model.viewportSize = size
            model.viewportScale = scale
            model.setZoom(pixelScale: 1)
            #expect(model.zoomLabel == "100%")
            let frame = ViewportLayout(
                canvasSize: view.bounds.size, insets: insets, imageSize: CGSize(width: 3000, height: 2000),
                zoom: model.transform.zoom, pan: model.transform.pan
            ).imageFrame
            #expect(abs(frame.width * scale - 3000) < 0.01)
        }
    }

    @Test func bDoesNothingOutsideTheDarkroomAndTypingStaysTyping() async throws {
        let app = try await launch()
        let library = app.model.library
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 200, height: 60), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main-test")
        defer { window.close() }
        func swallowed() throws -> Bool {
            LibraryKeys.handle(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "b", charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11
            )), app.model)
        }
        for (tab, expected) in [(LatentTab.lightTable, true), (.export, true), (.darkroom, false)] {
            library.setTab(tab)
            #expect(try swallowed() == expected, "\(tab)")
        }
        let field = NSTextField(string: "")
        window.contentView?.addSubview(field)
        for tab in [LatentTab.lightTable, .export, .darkroom] {
            library.setTab(tab)
            window.makeFirstResponder(field)
            #expect(try !swallowed(), "typing in \(tab)")
        }
    }

    @Test func scrollingOutToFitCentresThePhoto() throws {
        let view = MetalCanvasNSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        var reported: ViewportTransform?
        view.onTransformChange = { reported = $0 }
        view.batchUpdate(
            afterTexture: nil, beforeTexture: nil, transform: ViewportTransform(zoom: 3, pan: SIMD2(0.4, 0.3)), compareMode: .after,
            splitX: 0.5, beforeGain: 1, nearestFilter: false, interactionEnabled: true, maxZoom: 20, insets: .init(),
            microscopeActive: false, microscopeCenter: .zero, microscopeFovFraction: .zero, crop: nil, editDegrees: nil
        )
        func scroll(_ lines: Int32) throws {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0))
            view.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
        }
        try scroll(-1)
        let step = try #require(reported)
        #expect(step.zoom < 3 && step.zoom > 1)
        #expect(step.pan == SIMD2(0.4, 0.3))
        for _ in 0..<40 { try scroll(-1) }
        #expect(reported == ViewportTransform())
        for _ in 0..<200 { try scroll(1) }
        #expect(reported?.zoom == 20)
    }

    // MARK: - N10

    @Test func aSlowLoadNeverShowsThePreviousPhoto() async throws {
        let app = try await launch()
        let model = app.model
        let second = try app.photo("b.tif")
        let known = try await app.open(second)
        try await app.wait("the preview") { model.thumbnails.exists(known) }
        try await app.open(try app.photo("a.tif"))
        model.setZoom(pixelScale: 3)
        model.applyCrop(FrameCrop(quarterTurns: 1), label: "Crop")
        model.stripItemAppeared("stock:liminal_640t", in: .darkroom)
        try await app.wait("histogram and strip") { model.histogram != nil && !model.stripThumbnails.isEmpty }
        let release = DispatchSemaphore(value: 0)
        let busy = Task { await model.decoder.block(until: release) }
        await model.worker?.removeCachedProxies(frameID: known)
        model.selectFrame(known)
        // For a moment the last photo stays as it was, not with the new one's crop, zoom and exposure.
        #expect(model.crop == nil)
        #expect(model.heldCanvas?.crop?.quarterTurns == 1)
        #expect(!model.canCrop && !model.canDevelop)
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.heldCanvas == nil)
        #expect(model.isLoadingFrame)
        #expect(model.displayedAfterTexture == nil)
        #expect(model.histogram == nil)
        #expect(model.stripThumbnails.isEmpty)
        #expect(model.activeFullSize == (0, 0))
        try await app.wait("the saved preview", seconds: 5) { model.loadingPreview != nil }
        model.compareMode = .split
        #expect(model.loadingPreview == nil)
        model.compareMode = .after
        #expect(!model.canCrop && !model.canDevelop)
        model.beginCrop()
        #expect(!model.isCropping)
        model.toggleMicroscope()
        #expect(!model.isRenderingMicroscope && model.microscopeTexture == nil)
        model.toggleMicroscope()
        release.signal()
        await busy.value
        try await app.wait("the photo") { !model.isLoadingFrame }
        #expect(model.displayedAfterTexture != nil)
        #expect(model.loadingPreview == nil)
    }

    @Test func switchingBetweenCachedPhotosDoesNotFlicker() async throws {
        let app = try await launch()
        let model = app.model
        let a = try await app.open(try app.photo("a.tif"))
        let b = try await app.open(try app.photo("b.tif"))
        for id in [a, b, a] {
            let last = model.displayedAfterTexture?.texture
            let start = ContinuousClock.now
            model.selectFrame(id)
            #expect(model.heldCanvas != nil)
            while model.isLoadingFrame, model.displayedAfterTexture != nil { try await Task.sleep(for: .milliseconds(2)) }
            // Next to other tests the load may take longer than the moment the last photo stays.
            #expect(model.displayedAfterTexture != nil || ContinuousClock.now - start >= .milliseconds(150))
            try await app.wait("the photo") { !model.isLoadingFrame }
            #expect(model.heldCanvas == nil)
            #expect(model.displayedAfterTexture?.texture !== last)
        }
        // The photo that is open already isn't held against itself.
        model.selectFrame(a)
        #expect(model.heldCanvas == nil)
        try await app.wait("the photo") { !model.isLoadingFrame }
    }

    /// N23. Tri-X loses exposure beyond 1/10 s and below 1/1000 s, colour film below 1/10000 s.
    @Test func aSavedShutterTimeIsKeptAndNamedInTheHistory() async throws {
        let app = try await launch()
        let model = app.model
        let id = try await app.open(try app.photo("a.tif", width: 600, height: 40))
        var edit = model.defaultFrameEdit()
        edit.settings.shutterSeconds = 47.5
        model.frames[try #require(model.library.index(of: id))].edit = edit
        model.selectFrame(id)
        try await app.wait("the photo") { !model.isLoadingFrame }
        #expect(model.manualShutterSeconds == 47.5)
        #expect(model.currentPreviewOptions.shutterSeconds == 47.5)
        model.manualShutterSeconds = ShutterTime.steps[ShutterTime.nearestStep(to: 1.0 / 8)]
        model.commitPendingHistory()
        #expect(model.activeFrame?.edit?.settings.shutterSeconds == 0.125)
        #expect(model.undoMenuTitle == "Undo Reciprocity Shutter 1/8 s")
    }

    // MARK: - Toolbar

    /// At the smallest width of the window, the smallest with the zoom slider, and the smallest with words for tabs. What doesn't fit, Develop first, would go into
    /// the overflow menu.
    @Test(arguments: [CGFloat(1180), 1290, 1420]) func theToolbarFitsInEveryTab(width: CGFloat) async throws {
        let app = try await launch()
        let model = app.model
        model.showRollSidebar = true
        try await app.open(try app.photo("DSC01234.tif", width: 600, height: 40))
        let host = NSHostingView(rootView: DarkroomRootView(model: model).frame(minWidth: 1180, minHeight: 720))
        host.sceneBridgingOptions = .all
        let window = NSWindow(
            contentRect: NSRect(x: -9000, y: -9000, width: width, height: 720), styleMask: [.titled, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.contentView = host
        window.setContentSize(NSSize(width: width, height: 720))
        window.orderFrontRegardless()
        defer { window.close() }
        for tab in [LatentTab.darkroom, .lightTable, .export] {
            model.library.setTab(tab)
            try await Task.sleep(for: .seconds(1))
            #expect(window.frame.width == width)
            #expect(model.isWindowNarrow == (width < 1420))
            #expect(model.isWindowTight == (width < 1290))
            #expect(FloatingTabs.shared.frame.width == (width < 1420 ? 134 : 266))
            let items = (window.toolbar?.items ?? []).filter { !$0.itemIdentifier.rawValue.contains("splitViewSeparator") }
            #expect(items.count > 3)
            #expect(items.filter { !$0.isVisible }.map(\.label) == [], "\(tab)")
        }
        model.library.setTab(.lightTable)
    }
}
}

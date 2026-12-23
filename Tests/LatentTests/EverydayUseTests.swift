import AppKit
import FilmSimCore
import SwiftUI
import Testing
@testable import Latent

private final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

/// The inspector in a window that is never shown.
@MainActor private final class InspectorWindow {
    let window: NSWindow

    init(_ model: DarkroomViewModel) {
        _ = NSApplication.shared
        let size = CGSize(width: 300, height: 2400)
        window = KeyWindow(
            contentRect: CGRect(x: -20_000, y: -20_000, width: size.width, height: size.height), styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: InspectorSidebar(model: model))
        update()
    }

    func update() { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }

    var sliders: [LatentNSSlider] {
        func all(in view: NSView) -> [LatentNSSlider] { ((view as? LatentNSSlider).map { [$0] } ?? []) + view.subviews.flatMap(all) }
        return all(in: window.contentView!)
    }

    func slider(_ label: String) throws -> LatentNSSlider {
        update()
        return try #require(sliders.first { $0.accessibilityLabel() == label }, "No slider \(label)")
    }
}

/// Stands in for a slider's target; acts once.
@MainActor private final class DragAction: NSObject {
    private let action: () -> Void
    private(set) var runs = 0
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func run() {
        runs += 1
        if runs == 1 { action() }
    }
}

private extension LatentNSSlider {
    /// As the mouse (or an arrow key) moves it.
    func move(to value: Float) {
        floatValue = value
        sendAction(action, to: target)
    }
}

/// REVIEW.md A8-13, A9-8, A9-14, A10-9, A10-10, A10-11, N11, N12: small things that get in the way every day.
extension WorkSafetyTests {
@MainActor @Suite struct EverydayUseTests {
    private func launch() async throws -> TestApp {
        let app = try await TestApp()
        app.model.previewGrainEnabled = false
        app.model.showFilmStrip = true
        app.model.compareMode = .after
        app.model.collapsedSections = []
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
        library.advanceAfterRating = true
        library.filter = LibraryFilter()
        library.refresh()
        return library.ids
    }

    private func settled(_ app: TestApp) async throws {
        try await app.wait("the checks and previews") {
            app.model.sweepTask == nil && app.model.previewTask == nil && !app.model.isLoadingFrame
        }
    }

    private func unreadable(_ name: String, in app: TestApp) throws -> URL {
        let url = app.dir.appendingPathComponent(name)
        try Data(repeating: 7, count: 5000).write(to: url)
        return url
    }

    /// Installs a film with an id no other test uses.
    private func install(_ id: String, in app: TestApp) throws {
        let url = app.dir.appendingPathComponent("\(id).latentstock")
        try AddonLibrary.shared.exportStockTemplate(from: "liminal_640t", to: url)
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["id"] = id
        json["name"] = id
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        app.model.importAddons(urls: [url])
    }

    private func uninstall(_ id: String, from model: DarkroomViewModel) throws {
        model.removeUserAddon(at: try #require(model.loadedStocks.first { $0.profile.id == id }?.source.fileURL))
    }

    // MARK: - A10-9: one drag, one step

    @Test func aSliderDragWithAPauseIsOneStep() async throws {
        let app = try await launch()
        let model = app.model
        try await app.open(try app.photo("a.tif", width: 600, height: 40))
        let inspector = InspectorWindow(model)
        defer { inspector.window.close() }
        let slider = try inspector.slider("Exposure")
        let steps = { model.activeHistorySteps.map { ($0.edit.settings.exposureEV * 100).rounded() / 100 } }

        slider.onDragChange?(true)
        slider.move(to: 1)
        try await Task.sleep(for: .milliseconds(800))
        slider.move(to: 2)
        try await Task.sleep(for: .milliseconds(800))
        #expect(steps() == [0])
        #expect(model.canUndo)
        slider.onDragChange?(false)
        #expect(steps() == [0, 2])

        // Arrow keys: a step once they rest, also right before a drag.
        slider.move(to: 1.95)
        slider.move(to: 1.9)
        #expect(steps() == [0, 2])
        try await app.wait("the step", seconds: 5) { steps() == [0, 2, 1.9] }
        slider.move(to: 1.85)
        slider.onDragChange?(true)
        slider.move(to: -1)
        slider.onDragChange?(false)
        #expect(steps() == [0, 2, 1.9, 1.85, -1])

        // Back where it started is no step.
        slider.onDragChange?(true)
        slider.move(to: 1)
        slider.move(to: -1)
        slider.onDragChange?(false)
        #expect(steps().count == 5)
    }

    @Test func aDragThatEndsAnotherWayIsKept() async throws {
        let app = try await launch()
        let model = app.model
        let a = try await app.open(try app.photo("a.tif", width: 600, height: 40))
        let b = try await app.open(try app.photo("b.tif", width: 600, height: 40))
        let inspector = InspectorWindow(model)
        defer { inspector.window.close() }
        let slider = try inspector.slider("Exposure")

        slider.onDragChange?(true)
        slider.move(to: 1)
        model.undo()
        #expect(model.exposureEV == 0)
        #expect(model.activeHistorySteps.count == 2)
        slider.move(to: 2)
        model.selectFrame(a)
        #expect(model.library.frame(b)?.history?.current.settings.exposureEV == 2)
        slider.onDragChange?(false)
        #expect(model.library.frame(a)?.edit == nil)
        try await app.wait("the photo") { !model.isLoadingFrame }
        inspector.update()
        slider.onDragChange?(true)
        slider.move(to: 3)
        model.saveCatalogNow()
        #expect(model.activeFrame?.history?.current.settings.exposureEV == 3)
        slider.onDragChange?(false)
    }

    @Test func aSliderThatGoesAwayDuringItsDragHoldsNothing() async throws {
        let app = try await launch()
        let model = app.model
        try await app.open(try app.photo("a.tif", width: 600, height: 40))
        let inspector = InspectorWindow(model)
        defer { inspector.window.close() }
        let slider = try inspector.slider("Exposure")
        // Called by the slider itself, between its `mouseDown` and the end of the drag.
        let gone = DragAction {
            model.exposureEV = 1
            #expect(slider.isDragging)
            #expect(model.activeHistorySteps.count == 1)
            slider.removeFromSuperview()
            #expect(!slider.isDragging)
            #expect(model.activeHistorySteps.count == 2)
        }
        slider.target = gone
        slider.action = #selector(DragAction.run)
        slider.mouseDown(with: try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: slider.convert(NSPoint(x: slider.bounds.maxX - 30, y: slider.bounds.midY), to: nil),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: inspector.window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1
        )))
        #expect(gone.runs > 0)
        // The half-second rule is back.
        model.scanContrast = 1.2
        try await app.wait("the step", seconds: 5) { model.activeHistorySteps.count == 3 }
    }

    @Test func everySliderOfThePhotoHoldsItsStep() async throws {
        let app = try await launch()
        let model = app.model
        try await app.open(try app.photo("a.tif", width: 600, height: 40))
        let pack = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Packs/KodakStarterPack")
        let files = ["Papers/kodak_2383.latentpaper", "Stocks/trix_400.latentstock"].map { pack.appendingPathComponent($0).standardizedFileURL }
        model.importAddons(urls: files)
        let paper = try #require(model.loadedPapers.first?.profile.id)
        let blackAndWhite = try #require(model.stocks.first { $0.kind == .bwNegative }?.id)
        let inspector = InspectorWindow(model)
        defer { inspector.window.close() }
        model.useNativeWB = false
        model.useAutoShutter = false
        var seen: Set<String> = []
        for (stock, readout) in [("liminal_640t", ReadoutMode.scanner), ("liminal_640t", .print(paperID: paper)), (blackAndWhite, .scanner)] {
            model.stockID = stock
            model.readout = readout
            inspector.update()
            for slider in inspector.sliders {
                let label = slider.accessibilityLabel() ?? "?"
                seen.insert(label)
                #expect(slider.onDragChange != nil, "\(label)")
                #expect(slider.isEnabled, "\(label)")
            }
        }
        #expect(seen.count == 13, "\(seen.sorted())")
    }

    // MARK: - A9-8: a held key marks one photo

    @Test func aHeldKeyActsOnce() async throws {
        let app = try await launch()
        let model = app.model, library = app.model.library
        let ids = try await table(5, in: app)
        let window = KeyWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 200, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main-test")
        defer { window.close() }
        let field = NSTextField(string: "")
        window.contentView?.addSubview(field)
        func press(_ key: String, code: UInt16 = 0, repeats: Int = 0) throws -> [Bool] {
            try (0...repeats).map { n in
                let event = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: key, charactersIgnoringModifiers: key, isARepeat: n > 0, keyCode: code
                ))
                return LibraryKeys.handle(event, model)
            }
        }
        window.makeFirstResponder(nil)
        library.select([ids[0]], focus: ids[0])
        #expect(try press(" ", repeats: 1) == [true, true])
        #expect(library.isLoupeOpen)
        #expect(try press("x", repeats: 3) == [true, true, true, true])
        #expect(model.frames.filter { $0.flag == .reject }.count == 1)
        #expect(library.focusID == ids[1])
        #expect(try press("4", repeats: 3) == [true, true, true, true])
        #expect(model.frames.filter { $0.rating == 4 }.count == 1)
        #expect(try press("z", repeats: 1) == [true, true])
        #expect(library.isZoomed)
        library.isZoomed = false
        // Arrow keys go on stepping.
        #expect(try press("\u{F703}", code: 124, repeats: 1) == [true, true])
        #expect(library.focusID == ids[4])
        #expect(try press("\u{1b}", code: 53, repeats: 1) == [true, true])
        #expect(!library.isLoupeOpen)
        #expect(!library.selection.isEmpty)
        // Keys that are not handled here go on to whoever has the keyboard, and so does typing.
        #expect(try press("q", repeats: 1) == [false, false])
        window.makeFirstResponder(field)
        #expect(try press("x", repeats: 1) == [false, false])
        window.makeFirstResponder(nil)

        library.openInDarkroom(ids[0])
        try await app.wait("the photo") { model.canCrop }
        #expect(try press("r", repeats: 2) == [true, true, true])
        #expect(model.isCropping)
        let session = try #require(model.cropSession)
        session.choose(chip: "3:2")
        #expect(try press("x", repeats: 1) == [true, true])
        #expect(session.editor.crop.ratio == .fixed(2, 3))
        #expect(try press("\u{F703}", code: 124, repeats: 1) == [false, false])
        model.endCropSession(apply: false)
    }

    // MARK: - A10-11: no change, no work

    @Test func aChangeThatChangesNothingKeepsTheDevelopedPicture() async throws {
        let app = try await launch()
        let model = app.model
        try await app.open(try app.photo("a.tif", width: 300, height: 200))
        try install("test_everyday_film", in: app)
        let film = "liminal_640t"
        model.resetSettings()
        model.commitPendingHistory()
        func develop() async throws {
            model.developFullResolution()
            try await app.wait("the develop") { !model.isDeveloping }
            #expect(model.showingFullRes)
        }
        try await develop()
        let developed = try #require(model.displayedAfterTexture?.texture)
        // The film shown is the default one: choosing it still counts as an edit.
        model.stockID = film
        #expect(model.activeFrame?.edit != nil)
        model.exposureEV = 0
        model.readout = model.readout
        model.halationEnabled = true
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.showingFullRes)
        #expect(model.displayedAfterTexture?.texture === developed)

        // Nor does it stop a develop that is running.
        model.exposureEV = 1
        #expect(!model.showingFullRes)
        model.developFullResolution()
        #expect(model.isDeveloping)
        model.exposureEV = 1
        model.stockID = film
        try await app.wait("the develop") { !model.isDeveloping }
        #expect(model.showingFullRes)

        // A real change, and the Grain switch, go back to the preview.
        model.previewGrainEnabled = true
        #expect(!model.showingFullRes)
        try await develop()
        model.previewGrainEnabled = true
        #expect(model.showingFullRes)
        model.stockID = "test_everyday_film"
        #expect(!model.showingFullRes)
    }

    @Test func theLightTableKeepsTheDevelopedPictureToo() async throws {
        let app = try await launch()
        let model = app.model, library = app.model.library
        try install("test_everyday_table", in: app)
        let id = try await app.open(try app.photo("a.tif", width: 300, height: 200))
        model.stockID = "liminal_640t"
        model.copySettings()
        func film(_ id: String) throws -> FilmStripItem { try #require(model.filmStripItems.first { $0.id == "stock:\(id)" }) }
        try await app.undisturbed {
            model.developFullResolution()
            try await app.wait("the develop") { !model.isDeveloping }
            library.pasteLook(withoutExposure: true)
            #expect(model.showingFullRes)
            library.setTab(.lightTable)
            library.select([id], focus: id)
            library.applyFilm(try film("liminal_640t"))
            #expect(model.activeFrameID == id)
            #expect(library.undoLabel == nil)
            library.setTab(.darkroom)
            #expect(model.showingFullRes)
        }
        library.setTab(.lightTable)
        library.applyFilm(try film("test_everyday_table"))
        #expect(model.activeFrameID == nil)
        #expect(library.frame(id)?.edit?.settings.stockID == "test_everyday_table")
        library.setTab(.darkroom)
        try await app.wait("the photo") { !model.isLoadingFrame }
        #expect(model.stockID == "test_everyday_table")

        // A new version of the film that is shown is a change.
        model.developFullResolution()
        try await app.wait("the develop") { !model.isDeveloping }
        try install("test_everyday_table", in: app)
        #expect(!model.showingFullRes)
    }

    @Test func choosingTheStandInIsSavedAndKeepsThePicture() async throws {
        let app = try await launch()
        let model = app.model
        let id = try await app.open(try app.photo("a.tif", width: 300, height: 200))
        try install("test_everyday_standin", in: app)
        try uninstall("test_everyday_standin", from: model)
        try await settled(app)
        let standIn = model.stockID
        #expect(standIn != "test_everyday_standin")
        model.developFullResolution()
        try await app.wait("the develop") { !model.isDeveloping }
        let shown = model.showingFullRes
        model.stockID = standIn
        #expect(model.activeFrame?.edit?.settings.stockID == standIn)
        #expect(model.showingFullRes == shown)
        try await app.wait("the thumbnail", seconds: 10) { model.library.frame(id).map { !model.needsPreview($0) } == true }
    }

    // MARK: - A10-10: Halation

    @Test func halationComesBackAsItWasLeft() async throws {
        let app = try await launch()
        let model = app.model
        let a = try await app.open(try app.photo("a.tif", width: 600, height: 40))
        let inspector = InspectorWindow(model)
        defer { inspector.window.close() }
        let slider = try inspector.slider("Strength")
        /// To two decimals: the slider's steps are not exact in binary.
        func strength() -> Float { (model.halationScale * 100).rounded() / 100 }
        func drag(_ values: Float...) {
            slider.onDragChange?(true)
            values.forEach(slider.move)
            slider.onDragChange?(false)
        }
        // An older switched-off value.
        drag(0.5)
        model.halationEnabled = false
        model.halationEnabled = true
        #expect(strength() == 0.5)

        drag(1, 1.8)
        drag(1, 0.05, 0)
        #expect(!model.halationEnabled)
        inspector.update()
        #expect(slider.isEnabled)
        drag(0.3, 0)
        model.halationEnabled = true
        #expect(strength() == 1.8)

        // Arrow keys: the value they started from, and one that was only just set.
        slider.move(to: 1.75)
        model.halationEnabled = false
        model.halationEnabled = true
        #expect(strength() == 1.75)
        model.commitPendingHistory()
        for value: Float in [1, 0.05, 0] { slider.move(to: value) }
        model.halationEnabled = true
        #expect(strength() == 1.75)
        model.halationEnabled = false

        // Another photo, whose halation is off, knows nothing of it.
        let b = try await app.open(try app.photo("b.tif", width: 600, height: 40))
        var edit = model.defaultFrameEdit()
        edit.settings.halationScale = 0
        model.frames[try #require(model.library.index(of: b))].edit = edit
        model.selectFrame(b)
        #expect(!model.halationEnabled)
        model.halationEnabled = true
        #expect(strength() == 1)
        // And the first photo still does.
        model.selectFrame(a)
        model.halationEnabled = true
        #expect(strength() == 1.75)
        try await app.wait("the photo") { !model.isLoadingFrame }
    }

    // MARK: - N11: recipes of a photo with a missing film

    @Test func aRecipeKeepsTheMissingFilmAndPaper() async throws {
        let app = try await launch()
        let model = app.model
        let id = try await app.open(try app.photo("a.tif", width: 600, height: 40))
        var edit = model.defaultFrameEdit()
        edit.settings.stockID = "gone_film"
        edit.settings.readout = .print(paperID: "gone_paper")
        model.frames[try #require(model.library.index(of: id))].edit = edit
        model.selectFrame(id)
        try await app.wait("the photo") { !model.isLoadingFrame }
        try AddonLibrary.shared.ensureDirectoriesExist()
        let url = AddonLibrary.shared.recipesDirectory.appendingPathComponent("everyday_gone.latentrecipe")
        defer { try? FileManager.default.removeItem(at: url); model.reloadAddons() }
        model.saveRecipe(to: url)
        #expect(model.errorMessage == nil)
        #expect(model.suggestedRecipeFileName == "gone_film_recipe.latentrecipe")
        let recipe = try #require(model.loadedRecipes.first { $0.recipe.id == "everyday_gone" }?.recipe)
        #expect(recipe.stockID == "gone_film")
        #expect(recipe.readout == .print(paperID: "gone_paper"))

        // Applying it says what is missing and changes nothing.
        model.applyRecipe(recipe)
        #expect(model.errorMessage == "Recipe 'everyday_gone' requires stock 'gone_film', which is not installed.")
        #expect(model.activeFrame?.edit == edit)
        let item = try #require(model.filmStripItems.first { $0.id == "recipe:everyday_gone" })
        model.library.setTab(.lightTable)
        model.library.applyFilm(item)
        #expect(model.errorMessage == "Recipe 'everyday_gone' needs stock 'gone_film', which is not installed.")
    }

    /// macOS doesn't know the ending, and once the panel is open it added another to the suggested name.
    @Test func addonSavePanelsKeepOneEnding() async throws {
        let app = try await TestApp()
        let panel = DarkroomViewModel.addonSavePanel(title: "Save", fileName: "a_recipe.latentrecipe")
        panel.directoryURL = app.dir
        panel.setFrameOrigin(NSPoint(x: -6000, y: -6000))
        panel.begin { _ in }
        defer { panel.orderOut(nil) }
        try await app.wait("the panel") { panel.url?.lastPathComponent.hasPrefix("a_recipe") == true }
        #expect(panel.url?.lastPathComponent == "a_recipe.latentrecipe")
    }

    // MARK: - A9-14, N12: a photo that can't be read

    @Test func aPhotoThatCannotBeReadSaysSoInPlainWords() async throws {
        let app = try await launch()
        let model = app.model
        let raw = try await app.open(try unreadable("bad.dng", in: app))
        #expect(model.errorMessage == "“bad.dng” can't be read. It may be damaged, or a type Latent doesn't support.")
        #expect(model.previewFailures.contains(raw))
        let tiff = try await app.open(try unreadable("bad.tif", in: app))
        #expect(model.errorMessage == "“bad.tif” can't be read. It may be damaged, or a type Latent doesn't support.")
        #expect(model.previewFailures.contains(tiff))

        // Once it can be read, it is a photo like any other.
        _ = try app.photo("bad.tif")
        model.selectFrame(tiff)
        try await app.wait("the photo") { !model.isLoadingFrame }
        #expect(model.displayedAfterTexture != nil)
        #expect(!model.previewFailures.contains(tiff))
        try await app.wait("the thumbnail", seconds: 20) { model.thumbnails.exists(tiff) }
    }

    @Test func aBracketThatDoesNotFitKeepsItsOwnMessage() async throws {
        let app = try await launch()
        let model = app.model
        model.mergeBracketFiles(urls: [try app.photo("a.tif", width: 60, height: 40), try app.photo("b.tif", width: 40, height: 60)])
        try await app.wait("the merge") { !model.isLoadingFrame }
        #expect(model.errorMessage?.contains("Bracket dimensions mismatch") == true)
    }

    /// Without previews, which would have found out before.
    @Test func theLoupeAndTheStripFindOutThemselves() async throws {
        let app = try await launch()
        let model = app.model
        model.library.buildPreviewsOnImport = false
        defer { model.library.buildPreviewsOnImport = true }
        model.library.setTab(.lightTable)
        model.importFiles(urls: [try unreadable("bad.dng", in: app), try unreadable("bad2.dng", in: app)])
        try await app.wait("the photos") { model.library.ids.count == 2 }
        try await settled(app)
        model.cancelBatchPreviews()
        model.previewFailures.removeAll()
        let ids = model.library.ids
        // A photo that was only passed is not unreadable.
        let passed = Task { await model.loupeImage(ids[0], .film) }
        passed.cancel()
        _ = await passed.value
        #expect(!model.previewFailures.contains(ids[0]))
        #expect(await model.loupeImage(ids[0], .film) == nil)
        #expect(model.previewFailures.contains(ids[0]))
        #expect(await model.smallCopy(of: ids[1]) == nil)
        #expect(model.previewFailures.contains(ids[1]))
    }

    @Test func theStripOnlyWaitsForWhatIsComing() async throws {
        let app = try await launch()
        let model = app.model
        let film = try #require(model.filmStripItems.first)
        let missing = FilmStripItem(
            id: "recipe:x", title: "x", group: .recipes,
            kind: .recipe(DarkroomRecipe(id: "x", name: "x", stockID: "gone_film"), fileURL: nil)
        )
        #expect(!model.isStripThumbnailComing(film))
        let url = try app.photo("a.tif")
        let good = try await app.open(url)
        let bad = try await app.open(try unreadable("bad.dng", in: app))
        for tab in [LatentTab.darkroom, .lightTable] {
            for (id, isComing) in [(good, true), (bad, false)] {
                if tab == .darkroom {
                    model.library.openInDarkroom(id)
                    try await app.wait("the photo") { !model.isLoadingFrame }
                } else {
                    model.library.setTab(.lightTable)
                    model.library.select([id], focus: id)
                }
                #expect(model.isStripThumbnailComing(film) == isComing)
                #expect(!model.isStripThumbnailComing(missing))
            }
        }
        try await settled(app)
        try FileManager.default.removeItem(at: url)
        model.library.openInDarkroom(good)
        #expect(!model.isStripThumbnailComing(film))
        model.library.setTab(.lightTable)
        #expect(!model.isStripThumbnailComing(film))
    }

    // MARK: - N9: Find

    @Test func findPutsTheCursorInTheSearchField() async throws {
        let app = try await launch()
        let library = app.model.library
        _ = try await table(1, in: app)
        _ = NSApplication.shared
        struct Table: View {
            let model: DarkroomViewModel
            var body: some View { NavigationStack { Color.clear.toolbar { LightTableToolbar(model: model) } } }
        }
        let window = KeyWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 1400, height: 400), styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        defer { window.close() }
        let host = NSHostingView(rootView: Table(model: app.model))
        host.sceneBridgingOptions = .all
        window.contentView = host
        window.orderBack(nil)
        func update() { RunLoop.main.run(until: Date().addingTimeInterval(0.3)) }
        update()
        #expect(window.toolbar?.items.isEmpty == false)
        for _ in 0..<2 {
            window.makeFirstResponder(nil)
            update()
            LibraryKeys.focusSearch(in: window)
            let editor = try #require(window.firstResponder as? NSTextView)
            #expect(editor.isFieldEditor)
            editor.insertText("dsc", replacementRange: editor.selectedRange())
            update()
            #expect(library.filter.search == "dsc")
        }

        // Return goes back to the photos, and holding it doesn't open one.
        window.identifier = NSUserInterfaceItemIdentifier("main-find")
        for isARepeat in [false, true] {
            let key = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: isARepeat, keyCode: 36
            ))
            #expect(LibraryKeys.handle(key, app.model))
            #expect(!(window.firstResponder is NSText))
            #expect(library.tab == .lightTable)
        }
        #expect(library.filter.search == "dsc")
    }

    // MARK: - A8-13: leaving right after an edit

    @Test func leavingRightAfterAnEditStillUpdatesTheThumbnail() async throws {
        let app = try await launch()
        let model = app.model
        let a = try await app.open(try app.photo("a.tif"))
        let b = try await app.open(try app.photo("b.tif"))
        model.selectFrame(a)
        try await settled(app)
        try await app.wait("the thumbnails") { [a, b].allSatisfy { model.library.frame($0).map { !model.needsPreview($0) } == true } }
        let old = try Data(contentsOf: model.catalogStore.previewURL(for: a))
        let decodes = await model.decoder.started

        // Before the edit is even rendered.
        model.exposureEV = 2
        model.selectFrame(b)
        try await app.wait("the thumbnail", seconds: 20) { model.library.frame(a).map { !model.needsPreview($0) } == true }
        #expect(try Data(contentsOf: model.catalogStore.previewURL(for: a)) != old)
        #expect(await model.decoder.started == decodes)
    }
}
}

import AppKit
import FilmSimCore
import ImageIO
import Observation
import os
import Testing
@testable import Latent

/// Phase E3 of docs/specs/batch-export.md: the Export tab without its views.
/// Inside `WorkSafetyTests` so that no other test types into a field or takes the main thread's time meanwhile.
extension WorkSafetyTests {
@MainActor @Suite struct ExportTabTests {
    // MARK: - Helpers

    /// The app with photos "0.tif", "1.tif", ... on the Light Table, and an empty folder "out" that the tab exports to.
    private func launch(photos count: Int) async throws -> (app: TestApp, ids: [UUID], out: URL) {
        // Ending the typing before a start looks through the app's windows.
        _ = NSApplication.shared
        let app = try await TestApp()
        app.model.previewGrainEnabled = false
        let library = app.model.library
        library.setTab(.lightTable)
        app.model.importFiles(urls: try (0..<count).map { try app.photo("\($0).tif", height: 40) })
        try await app.wait("the photos") { library.ids.count == count }
        library.sort = .name
        library.groupByDay = false
        library.filter = LibraryFilter()
        library.refresh()
        try await app.wait("the checks and previews") { app.model.sweepTask == nil && app.model.previewTask == nil }
        let out = app.dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        app.model.exportTab.setFolder(out)
        return (app, library.ids, out)
    }

    private func edit(_ app: TestApp, _ id: UUID, _ change: (inout CatalogFrameEdit) -> Void = { _ in }) throws {
        let i = try #require(app.model.library.index(of: id))
        var edit = app.model.frames[i].edit ?? app.model.defaultFrameEdit()
        change(&edit)
        app.model.frames[i].edit = edit
    }

    /// A film add-on whose ID no other test uses.
    private func installFilm(_ id: String, named name: String, in app: TestApp) throws {
        let url = app.dir.appendingPathComponent("\(id).latentstock")
        try AddonLibrary.shared.exportStockTemplate(from: "liminal_640t", to: url)
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["id"] = id
        json["name"] = name
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        app.model.importAddons(urls: [url])
    }

    private func uninstallFilm(_ id: String, from app: TestApp) throws {
        app.model.removeUserAddon(at: try #require(app.model.loadedStocks.first { $0.profile.id == id }?.source.fileURL))
    }

    private func openPhoto(_ id: UUID, _ app: TestApp) async throws {
        app.model.library.openInDarkroom(id)
        try await app.wait("the photo") { app.model.activeFrameID == id && !app.model.isLoadingFrame }
    }

    private func names(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// Starts without expecting a question.
    private func start(_ app: TestApp) async throws -> BatchExport {
        await app.model.exportTab.start { question in
            Issue.record("Asked: \(question)")
            return .cancel
        }
        return try #require(app.model.batch)
    }

    private func end(_ batch: BatchExport, _ app: TestApp) async throws {
        try await app.wait("the batch", seconds: 120) { !batch.isRunning }
    }

    private func states(_ app: TestApp) -> [ExportTabModel.Row.State] { app.model.exportTab.rows.map(\.state) }

    // MARK: - Tabs

    @Test func theSelectionSurvivesTheTabs() async throws {
        let (app, ids, _) = try await launch(photos: 4)
        let library = app.model.library
        let three = Set(ids[0...2])
        func expect(_ selection: Set<UUID>, _ focus: UUID, _ comment: Comment) {
            #expect(library.selection == selection, comment)
            #expect(library.focusID == focus, comment)
        }
        library.select(three, focus: ids[1])
        library.setTab(.export)
        expect(three, ids[1], "Light Table to Export")
        library.setTab(.lightTable)
        expect(three, ids[1], "and back")

        library.setTab(.export)
        library.setTab(.darkroom)
        #expect(app.model.activeFrameID == ids[1])
        try await app.wait("the photo") { !app.model.isLoadingFrame }
        library.setTab(.export)
        expect(three, ids[1], "Darkroom to Export, open photo selected")
        library.setTab(.lightTable)
        expect(three, ids[1], "Export to Light Table with a photo open")

        try await openPhoto(ids[3], app)
        library.setTab(.export)
        expect([ids[3]], ids[3], "Darkroom to Export, open photo not selected")

        library.select(three, focus: ids[0])
        try await openPhoto(ids[2], app)
        library.setTab(.lightTable)
        expect([ids[2]], ids[2], "Darkroom to Light Table")

        // The list doesn't have the open photo.
        library.select(three, focus: ids[0])
        try await openPhoto(ids[3], app)
        library.filter.search = "0"
        library.setTab(.export)
        expect([ids[0]], ids[0], "Darkroom to Export, open photo not listed")
    }

    @Test func latentNeverStartsInTheTab() async throws {
        let (app, _, _) = try await launch(photos: 1)
        for tab in [LatentTab.lightTable, .darkroom] {
            app.model.library.setTab(tab)
            app.model.library.setTab(.export)
            #expect(app.model.library.tab == .export)
            #expect(UserDefaults.standard.string(forKey: "tab") == "lightTable")
        }
        #expect(try await TestApp(reusing: app).model.library.tab == .lightTable)
    }

    @Test func nothingMarksOrChangesPhotosInTheTab() async throws {
        let (app, ids, _) = try await launch(photos: 2)
        let model = app.model, library = app.model.library
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 200, height: 60), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main-test")
        defer { window.close() }
        func press(_ key: String, code: UInt16 = 0) throws -> Bool {
            LibraryKeys.handle(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code
            )), model)
        }
        library.select(Set(ids), focus: ids[0])
        library.setRating(2)
        model.copySettings(from: ids[1])
        library.setTab(.export)
        // With a target, Delete would open a dialog and wait for an answer.
        try #require(library.targets.isEmpty)
        #expect(library.selectedIDs == ids)
        for key in ["p", "x", "u", "0", "3", "5", "r", "m", "\\", "z"] { #expect(try press(key), "\(key)") }
        for (key, code) in [("\u{7f}", 51), ("\u{F728}", 117)] { #expect(try press(key, code: UInt16(code)), "\(code)") }
        // Left to the window: pressing the button that has the focus, scrolling, and leaving a menu.
        #expect(try !press(" ", code: 49))
        #expect(try !press("\r", code: 36))
        #expect(try !press("\u{F701}", code: 125))
        #expect(try !press("\u{1b}", code: 53))
        library.pasteLook()
        library.pasteLook(withoutExposure: true)
        library.resetLook()
        library.adjustExposure(by: 1)
        library.removeTargets()
        model.copiedFromName = nil
        library.copyLook()
        #expect(model.copiedFromName == nil)
        if let film = model.filmStripItems.first { model.selectStripItem(film) }
        #expect(library.tab == .export)
        #expect(!library.isLoupeOpen)
        #expect(!model.isCropping)
        #expect(model.frames.map(\.rating) == [2, 2])
        #expect(model.frames.allSatisfy { $0.flag == nil && $0.edit == nil })
        #expect(library.selectedIDs == ids)

        #expect(model.undoCommand.run == nil)
        #expect(model.redoCommand.run == nil)
        #expect(try press("g"))
        #expect(library.tab == .lightTable)
        #expect(model.undoCommand.title.hasPrefix("Undo Rated"))
        model.undoCommand.run?()
        #expect(model.frames.map(\.rating) == [0, 0])
        #expect(model.redoCommand.run != nil)
        library.setTab(.export)
        #expect(try press("d"))
        #expect(library.tab == .darkroom)
        #expect(model.undoCommand.title == model.undoMenuTitle)
    }

    @Test func theExportCommandFitsTheTab() async throws {
        let (app, ids, _) = try await launch(photos: 1)
        let model = app.model
        #expect(model.exportCommand.title == "Export Photos…")
        model.exportCommand.run?()
        #expect(model.library.tab == .export)
        #expect(model.exportCommand.run == nil)
        model.library.setTab(.darkroom)
        #expect(model.exportCommand.title == "Export Image…")
        try await openPhoto(ids[0], app)
        #expect((model.exportCommand.run != nil) == model.canDevelop)
        #expect(model.canDevelop)
    }

    @Test func theFilmStripRestsInTheTab() async throws {
        let (app, ids, _) = try await launch(photos: 2)
        let model = app.model, film = "stock:liminal_640t"
        let wasShown = model.showFilmStrip
        model.showFilmStrip = true
        defer { model.showFilmStrip = wasShown }
        try await openPhoto(ids[0], app)
        model.stripItemAppeared(film, in: .darkroom)
        try await app.wait("the strip") { model.stripThumbnails[film] != nil }
        let shown = model.stripThumbnails[film]
        model.library.setTab(.export)
        #expect(model.stripFrameID == nil)
        model.scheduleStripRender(delay: 0)
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.stripThumbnails[film] === shown)

        // The next photo turns out to be unreadable while the tab is open: its strip mustn't show the last one's pictures.
        try Data(repeating: 7, count: 5000).write(to: app.dir.appendingPathComponent("1.tif"))
        model.library.openInDarkroom(ids[1])
        model.library.setTab(.export)
        try await app.wait("the photo") { !model.isLoadingFrame }
        model.library.setTab(.darkroom)
        #expect(model.stripThumbnails.isEmpty)
    }

    @Test func addingPhotosGoesToTheLightTable() async throws {
        let (app, _, _) = try await launch(photos: 1)
        let library = app.model.library
        library.setTab(.export)
        app.model.importFiles(urls: [try app.photo("new.tif", height: 40)])
        try await app.wait("the photo") { app.model.frames.count == 2 }
        try await app.wait("the Light Table") { library.tab == .lightTable }
        #expect(library.selectedIDs.compactMap(library.frame).map(\.name) == ["new.tif"])
    }

    @Test func anAddonAddedInTheTabIsAnnouncedThere() async throws {
        let (app, _, _) = try await launch(photos: 1)
        app.model.library.setTab(.export)
        app.model.library.dismissMessage()
        try installFilm("test_tab_film", named: "Film", in: app)
        #expect(app.model.library.message?.text.hasPrefix("Imported") == true)
        try uninstallFilm("test_tab_film", from: app)
    }

    // MARK: - The list

    @Test func theListBeforeDuringAndAfterABatch() async throws {
        let (app, ids, out) = try await launch(photos: 5)
        let model = app.model, tab = app.model.exportTab
        // 0 without a film, 1 fails, 2 has an add-on missing, 3 cropped, 4 fine.
        try installFilm("test_tab_list", named: "Kodak Test 400 (Daylight)", in: app)
        for id in ids[1...4] { try edit(app, id) }
        try edit(app, ids[2]) { $0.settings.stockID = "no_such_film" }
        try edit(app, ids[3]) { $0.crop = FrameCrop(quarterTurns: 1) }
        try edit(app, ids[4]) { $0.settings.stockID = "test_tab_list" }
        model.library.select(Set(ids), focus: ids[0])
        model.library.setTab(.export)
        #expect(tab.headline == nil)
        #expect(tab.rows.map(\.name) == ["0.tif", "1.tif", "2.tif", "3.tif", "4.tif"])
        let missing = ExportTabModel.Row.State.leftOut("Its stock 'no_such_film' isn’t installed.")
        #expect(states(app) == [.ready, .ready, missing, .ready, .ready])
        #expect(tab.rows.map(\.film) == ["Liminal 640T", "Liminal 640T", "no_such_film", "Liminal 640T", "Test 400"])
        #expect(tab.rows.map(\.hasFilm) == [false, true, true, true, true])
        #expect(tab.rows.map(\.size) == ["600 × 40", "600 × 40", "600 × 40", "40 × 600", "600 × 40"])
        #expect(tab.exportableCount == 4)
        #expect(tab.idsWithoutFilm == [ids[0]])
        #expect(tab.defaultFilmName == "Liminal 640T")
        #expect(tab.canStart)

        let batch = try await start(app)
        let gate = Gate(batch, at: .decode, of: "0.tif")
        try await app.wait("the first photo") { gate.isReached }
        let good = try Data(contentsOf: app.dir.appendingPathComponent("1.tif"))
        try Data(repeating: 7, count: 5000).write(to: app.dir.appendingPathComponent("1.tif"))
        // Whatever happens to the photos meanwhile, the list shows what is exported.
        model.library.select([ids[4]], focus: ids[4])
        try edit(app, ids[0]) { $0.settings.stockID = "test_tab_list" }
        try edit(app, ids[2]) { $0.settings.stockID = "liminal_640t" }
        try edit(app, ids[3]) { $0.crop = nil }
        #expect(tab.rows.map(\.name) == ["0.tif", "1.tif", "3.tif", "4.tif", "2.tif"])
        #expect(states(app) == [.running, .waiting, .waiting, .waiting, missing])
        #expect(tab.rows.map(\.film) == ["Liminal 640T", "Liminal 640T", "Liminal 640T", "Test 400", "no_such_film"])
        #expect(tab.rows.map(\.hasFilm) == [false, true, true, true, true])
        #expect(tab.rows[2].size == "40 × 600")
        #expect(tab.exportableCount == 0)
        #expect(tab.idsWithoutFilm.isEmpty)
        #expect(tab.headline == "1 of 4")
        #expect(!tab.isEditable)
        #expect(!tab.canStart)

        gate.open()
        try await end(batch, app)
        #expect(tab.rows.map(\.name) == ["1.tif", "0.tif", "3.tif", "4.tif", "2.tif"])
        if case .failed = states(app)[0] {} else { Issue.record("\(states(app))") }
        #expect(states(app).dropFirst() == [.done, .done, .done, missing])
        #expect(tab.headline == "Exported 3 of 4 photos, 1 failed · 1 left out")

        try good.write(to: app.dir.appendingPathComponent("1.tif"))
        batch.retryFailed()
        #expect(tab.rows.map(\.name).first == "0.tif")
        try await end(batch, app)
        #expect(states(app) == [.done, .done, .done, .done, missing])
        #expect(try names(out).count == 4)
        try uninstallFilm("test_tab_list", from: app)
    }

    /// The list can be long, and the progress changes many times a second.
    @Test func onlyTheHeadlineFollowsTheProgress() async throws {
        let (app, ids, _) = try await launch(photos: 1)
        let tab = app.model.exportTab
        app.model.library.selectAll()
        let batch = try await start(app)
        let gate = Gate(batch, at: .decode, of: "0.tif")
        try await app.wait("the photo") { gate.isReached }
        let rowsChanged = OSAllocatedUnfairLock(initialState: false), headlineChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = tab.rows } onChange: { rowsChanged.withLock { $0 = true } }
        withObservationTracking { _ = tab.headline } onChange: { headlineChanged.withLock { $0 = true } }
        let written = Gate(batch, at: .write, of: "0.tif")
        gate.open()
        try await app.wait("the develop") { written.isReached }
        #expect(batch.progress > 0)
        #expect(headlineChanged.withLock { $0 })
        #expect(!rowsChanged.withLock { $0 })
        written.open()
        try await end(batch, app)
        #expect(rowsChanged.withLock { $0 })
        #expect(ids.count == 1)
    }

    @Test func leavingOutPhotosWithoutAFilm() async throws {
        let (app, ids, _) = try await launch(photos: 4)
        let library = app.model.library, tab = app.model.exportTab
        library.select(Set(ids[0...2]), focus: ids[0])
        // None has a film: nothing would be left.
        tab.leaveOutPhotosWithoutFilm()
        #expect(library.selectedIDs == Array(ids[0...2]))
        try edit(app, ids[1])
        try edit(app, ids[2])
        tab.leaveOutPhotosWithoutFilm()
        #expect(library.selectedIDs == [ids[1], ids[2]])
        #expect(library.focusID == ids[1])
        #expect(tab.idsWithoutFilm.isEmpty)
        library.select([ids[0], ids[1], ids[2]], focus: ids[2])
        tab.leaveOutPhotosWithoutFilm()
        #expect(library.focusID == ids[2])

        library.select([], focus: ids[3])
        #expect(!tab.canStart)
        tab.useAll()
        #expect(library.selectedIDs == ids)
        #expect(library.focusID == ids[3])
        #expect(tab.exportableCount == 4)
    }

    @Test func theNameOfTheList() async throws {
        let (app, ids, _) = try await launch(photos: 2)
        let library = app.model.library, tab = app.model.exportTab
        library.source = .all
        #expect(tab.listName == "All Photos")
        library.filter.flags = [.picks]
        #expect(tab.listName == "Picks")
        library.filter.minimumRating = 1
        #expect(tab.listName == "All Photos (filtered)")
        library.filter = LibraryFilter()
        library.filter.flags = [.picks, .rejects]
        #expect(tab.listName == "All Photos (filtered)")
        library.filter = LibraryFilter()
        library.addRoll(named: "Kyoto", with: ids)
        library.source = .roll(library.rolls[0].id)
        #expect(tab.listName == "Kyoto")
        library.filter.flags = [.picks]
        #expect(tab.listName == "Kyoto (filtered)")
    }

    @Test(arguments: [
        (0, "less than a minute left"), (59.9, "less than a minute left"), (60, "about 1 min left"), (60.1, "about 2 min left"),
        (330, "about 6 min left"), (3541, "about 1 h left"), (3600, "about 1 h left"), (4790, "about 1 h 20 min left")
    ]) func theTimeLeft(seconds: Double, text: String) {
        #expect(ExportTabModel.text(timeLeft: seconds) == text)
    }

    @Test func theHeadlineSaysWhatTheBatchWaitsFor() async throws {
        let (app, ids, _) = try await launch(photos: 4)
        let model = app.model, tab = app.model.exportTab
        try await openPhoto(ids[3], app)
        model.library.setTab(.export)
        model.library.select(Set(ids), focus: ids[0])
        let batch = try await start(app)
        let gate = Gate(batch, at: .write, of: "0.tif")
        try await app.wait("the first photo") { gate.isReached }
        model.developFullResolution()
        #expect(model.isDeveloping)
        // It still waits for the photo itself.
        #expect(tab.headline == "1 of 4")
        gate.open()
        try await app.wait("the develop's turn") { batch.current == nil }
        #expect(tab.headline == "2 of 4 · continues after Develop")
        let last = Gate(batch, at: .write, of: "2.tif")
        try await app.wait("the third photo") { last.isReached }
        #expect(tab.headline == "3 of 4 · less than a minute left")
        // With settings that need a develop of their own.
        model.exposureEV = 1
        model.startExport(to: app.dir.appendingPathComponent("single.tiff"), format: .tiff16)
        #expect(model.exportJob != nil)
        last.open()
        try await app.wait("the export's turn") { batch.current == nil }
        #expect(tab.headline == "4 of 4 · continues after the single export")
        try await end(batch, app)
        #expect(tab.headline == "Exported 4 photos")
    }

    // MARK: - Results

    @Test func resultsStayUntilNewBatch() async throws {
        let (app, ids, _) = try await launch(photos: 2)
        let model = app.model, tab = app.model.exportTab
        tab.savesSecond = true
        model.library.select([ids[1]], focus: ids[1])
        // In another tab the end is announced.
        var batch = try await start(app)
        #expect(!tab.canShowInFinder)
        try await end(batch, app)
        #expect(!batch.isEndSeen)
        // Only the notice is hidden.
        batch.isEndSeen = true
        #expect(states(app) == [.done])
        #expect(tab.headline == "Exported 1 photo")
        batch.isEndSeen = false
        model.library.setTab(.export)
        #expect(batch.isEndSeen)
        #expect(states(app) == [.done])
        #expect(!tab.canStart)
        #expect(tab.filesForFinder.map(\.lastPathComponent) == ["1_liminal_640t.tiff"])
        #expect(tab.canShowInFinder)

        tab.newBatch()
        #expect(model.batch == nil)
        #expect(tab.rows.map(\.id) == [ids[1]])
        #expect(tab.canStart)
        model.library.select([ids[0]], focus: ids[0])
        batch = try await start(app)
        // A running one stays.
        tab.newBatch()
        #expect(model.batch === batch)
        // Opening the tab while it runs doesn't hide an end that is still to come.
        model.library.setTab(.lightTable)
        model.library.setTab(.export)
        #expect(!batch.isEndSeen)
        try await end(batch, app)
        #expect(batch.isEndSeen)
    }

    // MARK: - What is remembered

    @Test func theSubfolderIsPrefilledWithTheRoll() async throws {
        let (app, ids, _) = try await launch(photos: 1)
        let library = app.model.library, tab = app.model.exportTab
        library.addRoll(named: "Kyoto", with: ids)
        library.addRoll(named: "Nara", with: ids)
        func open(_ source: LibrarySource) {
            library.setTab(.lightTable)
            library.source = source
            library.setTab(.export)
        }
        open(.all)
        #expect(tab.subfolder == "")
        open(.roll(library.rolls[0].id))
        #expect(tab.subfolder == "Kyoto")
        // What was typed stays as long as the roll is the same.
        tab.subfolder = "Prints"
        open(.roll(library.rolls[0].id))
        #expect(tab.subfolder == "Prints")
        open(.roll(library.rolls[1].id))
        #expect(tab.subfolder == "Nara")
        // Also from the tab's own sidebar.
        library.source = .roll(library.rolls[0].id)
        #expect(tab.subfolder == "Kyoto")
        library.source = .roll(library.rolls[1].id)
        #expect(tab.subfolder == "Nara")
        library.selectAll()
        let batch = try await start(app)
        open(.all)
        #expect(tab.subfolder == "Nara")
        try await end(batch, app)
        open(.all)
        #expect(tab.subfolder == "Nara")
        tab.newBatch()
        #expect(tab.subfolder == "")
        tab.subfolder = "Prints"
        open(.roll(library.rolls[1].id))
        tab.subfolder = "Prints"
        library.selectAll()
        try await end(try await start(app), app)
        tab.newBatch()
        #expect(tab.subfolder == "Nara")
    }

    @Test func choicesAreRemembered() throws {
        let defaults = MemoryDefaults()
        var small = ExportSettings(format: .jpeg)
        (small.limitsSize, small.longEdge, small.quality) = (true, 2048, 90)
        let fresh = ExportTabModel(defaults: defaults)
        #expect(fresh.first.settings == ExportSettings())
        #expect(fresh.second.settings == small)
        #expect(small.colorSpace == .linearSRGB)
        #expect(!fresh.savesSecond && !fresh.includeLocation)
        #expect(fresh.secondSubfolder == "JPEG 2048")
        #expect(fresh.folder == nil)
        #expect(!fresh.isFolderMissing)

        fresh.first.settings.format = .png16
        fresh.second.settings.quality = 70
        fresh.savesSecond = true
        fresh.secondSubfolder = ""
        fresh.includeLocation = true
        fresh.subfolder = "Kyoto"
        fresh.setFolder(URL(fileURLWithPath: "/usr/share", isDirectory: true))
        // The save dialog has its own.
        #expect(ExportSettings.stored(in: defaults) == ExportSettings())
        let next = ExportTabModel(defaults: defaults)
        #expect(next.first.settings.format == .png16)
        #expect(next.second.settings.quality == 70)
        #expect(next.savesSecond && next.includeLocation)
        #expect(next.secondSubfolder == "")
        #expect(next.subfolder == "")
        #expect(next.folder?.path == "/usr/share")

        // One damaged value costs only itself.
        let keys = [
            ExportTabModel.Key.first, ExportTabModel.Key.second, ExportTabModel.Key.savesSecond, ExportTabModel.Key.secondSubfolder,
            ExportTabModel.Key.includeLocation, ExportTabModel.Key.folder
        ]
        for damaged in keys {
            for damage in [Data("{".utf8), 7.5] as [Any] {
                let copy = MemoryDefaults()
                for key in keys { copy.set(key == damaged ? damage : defaults.object(forKey: key), forKey: key) }
                let tab = ExportTabModel(defaults: copy)
                let comment = Comment(rawValue: damaged)
                #expect(tab.first.settings.format == (damaged == keys[0] ? .tiff16 : .png16), comment)
                #expect(tab.second.settings.quality == (damaged == keys[1] ? 90 : 70), comment)
                #expect(tab.second.settings.limitsSize, comment)
                #expect(tab.savesSecond == (damaged != keys[2]), comment)
                #expect(tab.secondSubfolder == (damaged == keys[3] ? "JPEG 2048" : ""), comment)
                #expect(tab.includeLocation == (damaged != keys[4]), comment)
                #expect((tab.folder == nil) == (damaged == keys[5]), comment)
            }
        }
    }

    @Test func theFolderIsFoundAgain() async throws {
        let (app, ids, out) = try await launch(photos: 1)
        let fm = FileManager.default
        let library = app.model.library
        library.select(Set(ids), focus: ids[0])
        // From the next launch on, as after a disk was away.
        let next = try await TestApp(reusing: app)
        let tab = next.model.exportTab
        #expect(tab.folder?.path == out.path)
        let moved = app.dir.appendingPathComponent("moved")
        try fm.moveItem(at: out, to: moved)
        next.model.library.setTab(.export)
        try await next.wait("the moved folder", seconds: 20) { tab.folder?.lastPathComponent == "moved" }
        #expect(!tab.isFolderMissing)
        #expect(ExportTabModel(defaults: app.exportTabDefaults).folder?.lastPathComponent == "moved")

        // Gone, and nothing makes it anew.
        let kept = try Data(contentsOf: app.dir.appendingPathComponent("0.tif"))
        try fm.removeItem(at: moved)
        await tab.lookForFolder()
        #expect(tab.isFolderMissing)
        #expect(tab.folder?.lastPathComponent == "moved")
        #expect(!fm.fileExists(atPath: moved.path))
        // A file of that name is no folder.
        try kept.write(to: moved)
        await tab.lookForFolder()
        #expect(tab.isFolderMissing)
        try fm.removeItem(at: moved)

        // Back: noticed when the app comes to the front, but only with the tab open.
        try fm.createDirectory(at: moved, withIntermediateDirectories: false)
        next.model.library.setTab(.lightTable)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(200))
        #expect(tab.isFolderMissing)
        next.model.library.setTab(.export)
        try await next.wait("the folder", seconds: 20) { !tab.isFolderMissing }
        try fm.removeItem(at: moved)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await next.wait("the folder to go", seconds: 20) { tab.isFolderMissing }
        try fm.createDirectory(at: moved, withIntermediateDirectories: false)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didMountNotification, object: nil)
        try await next.wait("the folder to come back", seconds: 20) { !tab.isFolderMissing }
    }

    // MARK: - The question

    @Test func whatIsAsked() throws {
        func question(_ problem: String? = nil, clashes: Int = 0, needed: Int64 = 0, skip: Int64 = 0, free: Int64? = nil) -> ExportQuestion? {
            ExportQuestion(problem: problem, clashes: clashes, needed: needed, neededWithSkip: skip, free: free)
        }
        let gb: Int64 = 1_000_000_000
        #expect(question() == nil)
        #expect(question(needed: 12 * gb) == nil)
        #expect(question(needed: 5 * gb, free: 5 * gb) == nil)

        let problem = try #require(question("The folder “out” can’t be found.", clashes: 3, needed: 2, free: 1))
        #expect(problem.title == "The export can’t start")
        #expect(problem.text == "The folder “out” can’t be found.")
        #expect(problem.answers == [.ok])

        let clash = try #require(question(clashes: 12, needed: 2, free: 2))
        #expect(clash.title == "12 files are already there")
        #expect(question(clashes: 1)?.title == "1 file is already there")
        #expect(clash.answers.map(\.rawValue) == ["Keep Both", "Replace", "Skip", "Cancel"])
        #expect(clash.text.contains("never replaces photos that are in Latent"))
        #expect(!clash.text.contains("space"))

        let space = try #require(question(needed: 12 * gb, free: 5 * gb))
        #expect(space.title == "There may not be enough free space")
        #expect(space.text == "Up to 12 GB may be needed, and 5 GB is free.")
        #expect(space.answers.map(\.rawValue) == ["Export Anyway", "Cancel"])

        let both = try #require(question(clashes: 2, needed: 12 * gb, skip: 6 * gb, free: 5 * gb))
        #expect(both.title == "2 files are already there")
        #expect(both.answers == clash.answers)
        #expect(both.text == clash.text + "\n\nThere may not be enough free space: up to 12 GB may be needed, and 5 GB is free.")
        #expect(question(clashes: 2, needed: 12 * gb, skip: gb, free: 5 * gb)?.text.hasSuffix("5 GB is free, which should be enough for Skip.") == true)
    }

    @Test(arguments: [ExportQuestion.Answer.keepBoth, .replace, .skip, .cancel])
    func theAnswerCounts(answer: ExportQuestion.Answer) async throws {
        let (app, ids, out) = try await launch(photos: 2)
        let model = app.model, tab = app.model.exportTab
        let old = out.appendingPathComponent("0_liminal_640t.tiff")
        try Data("old".utf8).write(to: old)
        model.library.select(Set(ids), focus: ids[0])
        model.library.setTab(.export)
        var asked: [ExportQuestion] = []
        await tab.start { question in
            asked.append(question)
            #expect(tab.isChecking)
            #expect(!tab.isEditable)
            // A second click does nothing.
            await tab.start { _ in
                Issue.record("Asked twice")
                return .cancel
            }
            // What was checked is exported, whatever is selected by now.
            model.library.select([], focus: ids[0])
            model.library.setTab(.lightTable)
            return answer
        }
        #expect(asked.map(\.title) == ["1 file is already there"])
        #expect(!tab.isChecking)
        guard answer != .cancel else {
            #expect(model.batch == nil)
            #expect(tab.isEditable)
            #expect(try names(out) == ["0_liminal_640t.tiff"])
            return
        }
        let batch = try #require(model.batch)
        try await end(batch, app)
        #expect(batch.photos.map(\.id) == ids)
        #expect(try names(out) == (answer == .keepBoth ? ["0_liminal_640t-2.tiff"] : []) + ["0_liminal_640t.tiff", "1_liminal_640t.tiff"])
        #expect(try (Data(contentsOf: old) == Data("old".utf8)) == (answer != .replace))
        #expect(states(app).contains(.skipped) == (answer == .skip))
    }

    @Test func aProblemIsShownAndNothingStarts() async throws {
        let (app, ids, out) = try await launch(photos: 1)
        let tab = app.model.exportTab
        app.model.library.select(Set(ids), focus: ids[0])
        try FileManager.default.removeItem(at: out)
        #expect(!tab.isFolderMissing)
        var asked: [ExportQuestion] = []
        await tab.start {
            asked.append($0)
            return .ok
        }
        #expect(asked.map(\.text) == ["The folder “out” can’t be found."])
        #expect(app.model.batch == nil)
        #expect(tab.isFolderMissing)
        #expect(tab.isEditable)
        // It can be tried again without choosing it again.
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        #expect(tab.canStart)
        try await end(try await start(app), app)
        #expect(!tab.isFolderMissing)

        // Another problem has nothing to do with the folder.
        tab.newBatch()
        tab.savesSecond = true
        tab.secondSubfolder = ""
        tab.second.settings.format = .tiff16
        await tab.start {
            asked.append($0)
            return .ok
        }
        #expect(asked.last?.text.hasPrefix("Both versions would have the same names") == true)
        #expect(app.model.batch == nil)
        #expect(!tab.isFolderMissing)
    }

    // MARK: - What is exported

    @Test func bothVersionsAndTheLocationReachTheFiles() async throws {
        let (app, _, out) = try await launch(photos: 0)
        let plain = try app.photo("plain.tif", height: 40), photo = app.dir.appendingPathComponent("gps.tif")
        let source = try #require(CGImageSourceCreateWithURL(plain as CFURL, nil))
        let destination = try #require(CGImageDestinationCreateWithURL(photo as CFURL, "public.tiff" as CFString, 1, nil))
        CGImageDestinationAddImageFromSource(destination, source, 0, [
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 1.0, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 2.0, kCGImagePropertyGPSLongitudeRef: "E"
            ] as [CFString: Any]
        ] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        app.model.importFiles(urls: [photo])
        try await app.wait("the photo") { app.model.library.ids.count == 1 }
        app.model.library.selectAll()

        let tab = app.model.exportTab
        tab.subfolder = "Kyoto"
        tab.savesSecond = true
        tab.first.settings.format = .png16
        tab.second.settings.longEdge = 300
        func written(_ path: String) throws -> [CFString: Any] {
            let file = try #require(CGImageSourceCreateWithURL(out.appendingPathComponent(path) as CFURL, nil), "\(path)")
            return try #require(CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any])
        }
        for includesLocation in [false, true] {
            tab.includeLocation = includesLocation
            // The checkbox alone decides, whatever the versions say.
            tab.first.settings.includeLocation = !includesLocation
            tab.second.settings.includeLocation = !includesLocation
            tab.subfolder = "Kyoto \(includesLocation)"
            try await end(try await start(app), app)
            for (path, width) in [("gps_liminal_640t.png", 600), ("JPEG 2048/gps_liminal_640t.jpeg", 300)] {
                let properties = try written("Kyoto \(includesLocation)/\(path)")
                #expect(properties[kCGImagePropertyPixelWidth] as? Int == width)
                #expect((properties[kCGImagePropertyGPSDictionary] != nil) == includesLocation, "\(path)")
            }
            tab.newBatch()
        }

        tab.savesSecond = false
        tab.subfolder = "One"
        try await end(try await start(app), app)
        #expect(try names(out.appendingPathComponent("One")) == ["gps_liminal_640t.png"])
    }
}
}

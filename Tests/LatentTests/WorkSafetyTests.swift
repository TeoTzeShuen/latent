import AppKit
import FilmSimCore
import Foundation
import Testing
@testable import Latent

/// Nothing the user did may get lost, and nothing may land on a photo they didn't mean.
@MainActor @Suite(.serialized) struct WorkSafetyTests {
    // MARK: - Helpers

    /// Without preview grain, which takes most of a render, whatever the photo's size.
    private func launch() async throws -> TestApp {
        let app = try await TestApp()
        app.model.previewGrainEnabled = false
        return app
    }

    /// Photos on the Light Table, in the order of `names`.
    private func table(_ names: [String], in app: TestApp) async throws -> [UUID] {
        app.model.importFiles(urls: try names.map { try app.photo($0, width: 600, height: 40) })
        try await app.wait("the photos") { app.model.frames.count == names.count && app.model.library.ids.count == names.count }
        let library = app.model.library
        library.setTab(.lightTable)
        library.isLoupeOpen ? library.toggleLoupe() : ()
        library.sort = .name
        library.groupByDay = false
        library.advanceAfterRating = true
        library.filter = LibraryFilter()
        library.refresh()
        return library.ids
    }

    private func rejected(_ app: TestApp) -> [String] {
        app.model.frames.filter { $0.flag == .reject }.map(\.name).sorted()
    }

    /// A film add-on file whose id no other test uses.
    private func filmFile(_ id: String, in app: TestApp) throws -> URL {
        let url = app.dir.appendingPathComponent("\(id).latentstock")
        try AddonLibrary.shared.exportStockTemplate(from: "liminal_640t", to: url)
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["id"] = id
        json["name"] = id
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        return url
    }

    private func uninstall(_ id: String, from model: DarkroomViewModel) throws {
        model.removeUserAddon(at: try #require(model.loadedStocks.first { $0.profile.id == id }?.source.fileURL))
    }

    private func waitForExport(_ app: TestApp) async throws {
        try await app.wait("the export", seconds: 120) { app.model.exportJob == nil }
    }

    // MARK: - H12: side by side under a filter

    @Test func rejectingSideBySideStaysWithTheComparedPhotos() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(["0.tif", "1.tif", "2.tif", "3.tif", "4.tif", "5.tif"], in: app)
        library.filter.flags = [.picks, .unflagged]
        library.select([ids[0], ids[2], ids[4]], focus: ids[0])
        library.toggleLoupe()

        library.setFlag(.reject)
        #expect(library.loupeIDs == [ids[2], ids[4]])
        #expect(library.focusID == ids[2])
        // A star keeps the last one listed; the loupe must not advance to a photo that wasn't compared.
        library.setFlag(.reject)
        #expect(library.loupeIDs == [ids[4]])
        library.setRating(3)
        #expect(library.focusID == ids[4])

        library.setFlag(.reject)
        #expect(library.targets.isEmpty)
        #expect(!library.isLoupeOpen)
        library.setFlag(.reject)
        library.setRating(5)
        #expect(rejected(app) == ["0.tif", "2.tif", "4.tif"])
        #expect(app.model.frames.filter { $0.rating > 0 }.map(\.name) == ["4.tif"])
    }

    @Test func rejectingTheLastComparedPhotoFirstMovesBackToTheOthers() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(["0.tif", "1.tif", "2.tif", "3.tif"], in: app)
        library.filter.flags = [.picks, .unflagged]
        library.select([ids[0], ids[2]], focus: ids[2])
        library.toggleLoupe()
        library.setFlag(.reject)
        #expect(library.targets == [ids[0]])
    }

    @Test func rejectingOneAtATimeStillMovesOn() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(["0.tif", "1.tif", "2.tif", "3.tif"], in: app)
        library.filter.flags = [.picks, .unflagged]
        library.select([ids[0]], focus: ids[0])
        library.toggleLoupe()
        library.setFlag(.reject)
        #expect(library.isLoupeOpen)
        #expect(library.targets == [ids[1]])
        library.setFlag(.pick)
        #expect(library.targets == [ids[2]])
        // In the grid the ring moves on; the next photo isn't selected yet.
        library.toggleLoupe()
        library.setFlag(.reject)
        #expect(library.focusID == ids[3])
        #expect(rejected(app) == ["0.tif", "2.tif"])
    }

    @Test func aFilterInTheGridKeepsTheFocusInTheSelection() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(["0.tif", "1.tif", "2.tif", "3.tif"], in: app)
        library.select([ids[3]], focus: ids[3])
        library.setRating(5)
        library.select([ids[1]], focus: ids[1])
        library.setRating(5)
        library.select([ids[0], ids[3]], focus: ids[0])
        library.filter.minimumRating = 5
        #expect(library.selectedIDs == [ids[3]])
        #expect(library.focusID == ids[3])
    }

    // MARK: - M28: a photo that can't be read

    @Test func aPhotoThatCannotBeReadShowsNothing() async throws {
        let app = try await launch()
        let model = app.model
        model.showHistogram = true
        model.showFilmStrip = true
        try await app.open(try app.photo("good.tif"))
        model.stripItemAppeared("stock:liminal_640t", in: .darkroom)
        try await app.wait("histogram and strip") { model.histogram != nil && !model.stripThumbnails.isEmpty }

        let bad = app.dir.appendingPathComponent("bad.dng")
        try Data(repeating: 7, count: 5000).write(to: bad)
        let id = try await app.open(bad)
        #expect(model.displayedAfterTexture == nil)
        #expect(model.displayedBeforeTexture == nil)
        #expect(model.histogram == nil)
        #expect(model.stripThumbnails.isEmpty)
        #expect(model.activeFullSize == (0, 0))
        #expect(model.errorMessage?.hasPrefix("“bad.dng” can't be read") == true)
        #expect(!model.canCrop)
        #expect(!model.canDevelop)
        let error = model.errorMessage
        model.developFullResolution()
        #expect(!model.isDeveloping)

        // An edit must not bring the other photo back, or save its picture as a thumbnail.
        model.exposureEV = 1
        try await Task.sleep(for: .seconds(2))
        #expect(model.displayedAfterTexture == nil)
        #expect(model.histogram == nil)
        #expect(model.stripThumbnails.isEmpty)
        #expect(!model.thumbnails.exists(id))
        #expect(model.errorMessage == error)
    }

    @Test func aPhotoThatFailsToReloadShowsNothing() async throws {
        let app = try await launch()
        let url = try app.photo("a.tif")
        try await app.open(url)
        try Data(repeating: 7, count: 5000).write(to: url)
        app.model.highlightMode = .clip
        try await app.wait("the reload") { !app.model.isLoadingFrame }
        #expect(app.model.displayedAfterTexture == nil)
        app.model.exposureEV = 1
        try await Task.sleep(for: .milliseconds(500))
        #expect(app.model.displayedAfterTexture == nil)
    }

    // MARK: - M29, M30: exports

    @Test func anExportKeepsItsPhotoAndSettingsWhateverHappensMeanwhile() async throws {
        let app = try await launch()
        let model = app.model
        let other = try app.photo("other.tif")
        let url = try app.photo("big.tif", width: 1500, height: 1000)
        let id = try await app.open(url)
        model.exposureEV = 0.5
        model.commitPendingHistory()
        model.copySettings()
        let start = try #require(model.activeFrame?.edit)
        let out = app.dir.appendingPathComponent("busy.tiff")

        model.startExport(to: out, format: .tiff16)
        #expect(model.exportJob?.fileName == "busy.tiff")
        // A second export or a develop is refused, not queued, and the first goes on.
        #expect(!model.canDevelop)
        model.startExport(to: app.dir.appendingPathComponent("second.tiff"), format: .tiff16)
        model.developFullResolution()
        #expect(model.exportJob?.fileName == "busy.tiff")
        #expect(!model.isDeveloping)
        model.exposureEV = -1
        model.applyCrop(FrameCrop(quarterTurns: 1), label: "Crop")
        model.highlightMode = .clip
        model.undo()
        model.pasteSettings()
        try await app.open(other)
        #expect(model.displayedAfterTexture != nil)
        model.library.setTab(.lightTable)
        model.library.select([id], focus: id)
        model.library.adjustExposure(by: 1)
        model.library.forget([id])
        try await waitForExport(app)
        #expect(model.exportNotice == "Exported busy.tiff")
        #expect(!FileManager.default.fileExists(atPath: app.dir.appendingPathComponent("second.tiff").path))

        // The same export with nothing else going on.
        let calm = try await launch()
        let calmID = try await calm.open(url)
        calm.model.frames[try #require(calm.model.library.index(of: calmID))].edit = start
        calm.model.selectFrame(calmID)
        try await calm.wait("the photo") { !calm.model.isLoadingFrame }
        let reference = calm.dir.appendingPathComponent("calm.tiff")
        calm.model.startExport(to: reference, format: .tiff16)
        try await waitForExport(calm)
        #expect(try Data(contentsOf: out) == Data(contentsOf: reference))
    }

    @Test func aDevelopIsReusedByTheExportAndTheOtherWayRound() async throws {
        let app = try await launch()
        let model = app.model
        model.previewGrainEnabled = true
        try await app.open(try app.photo("a.tif"))
        try await app.undisturbed {
            model.startExport(to: app.dir.appendingPathComponent("a.tiff"), format: .tiff16)
            try await waitForExport(app)
            model.developFullResolution()
            try await app.wait("the develop") { !model.isDeveloping }
        }
        #expect(model.showingFullRes)
        #expect(model.lastMetrics?.grainMilliseconds == 0)
        model.startExport(to: app.dir.appendingPathComponent("b.png"), format: .png16)
        try await waitForExport(app)
        #expect(model.exportNotice == "Exported b.png")
    }

    @Test func cancelStopsAnExportAndKeepsTheOldFile() async throws {
        let app = try await launch()
        try await app.open(try app.photo("a.tif", width: 1500, height: 1000))
        let out = app.dir.appendingPathComponent("a.tiff")
        try Data("old".utf8).write(to: out)
        app.model.startExport(to: out, format: .tiff16)
        app.model.cancelExport()
        try await waitForExport(app)
        #expect(app.model.exportNotice == "Export cancelled")
        #expect(try Data(contentsOf: out) == Data("old".utf8))
    }

    @Test func aFailedExportSaysSo() async throws {
        let app = try await launch()
        try await app.open(try app.photo("a.tif"))
        app.model.startExport(to: app.dir.appendingPathComponent("missing folder/a.tiff"), format: .tiff16)
        try await waitForExport(app)
        #expect(app.model.exportNotice?.hasPrefix("Export of a.tiff failed: ") == true)
    }

    @Test func quittingDuringAnExportAsks() async throws {
        let app = try await launch()
        let model = app.model
        func mustNotAsk(_ question: QuitQuestion) -> QuitChoice { Issue.record("Asked without an export"); return .stay }
        #expect(model.shouldTerminate(ask: mustNotAsk) == .terminateNow)
        try await app.open(try app.photo("a.tif", width: 1500, height: 1000))
        model.developFullResolution()
        #expect(model.isDeveloping)
        #expect(model.shouldTerminate(ask: mustNotAsk) == .terminateNow)
        model.cancelDevelop()
        try await app.wait("the develop") { !model.isDeveloping }

        model.startExport(to: app.dir.appendingPathComponent("a.tiff"), format: .tiff16)
        #expect(model.shouldTerminate { _ in .stay } == .terminateCancel)
        #expect(model.quitAfterExport == nil)
        #expect(model.shouldTerminate { _ in .finishExport } == .terminateCancel)
        #expect(model.quitAfterExport == .ifExported)
        #expect(model.shouldTerminate { _ in .cancelExport } == .terminateLater)
        #expect(model.quitAfterExport == .always)
        #expect(model.exportJob?.cancelFlag.isCancelled == true)
        // The answer to macOS can't be given in a test.
        model.quitAfterExport = nil
        try await waitForExport(app)
        #expect(!FileManager.default.fileExists(atPath: app.dir.appendingPathComponent("a.tiff").path))
    }

    // MARK: - M32, M35: add-ons

    @Test func aMissingFilmStaysSavedUntilAnotherIsChosen() async throws {
        let app = try await launch()
        let model = app.model
        let film = try filmFile("test_missing", in: app)
        try await app.open(try app.photo("a.tif"))
        model.importAddons(urls: [film])
        #expect(model.stockID == "test_missing")
        model.commitPendingHistory()
        try uninstall("test_missing", from: model)
        #expect(model.stockID != "test_missing")
        #expect(model.warningNotice?.contains("test_missing") == true)

        model.applyCrop(FrameCrop(quarterTurns: 1), label: "Crop")
        model.previewGrainEnabled.toggle()
        model.exposureEV = 0.7
        model.commitPendingHistory()
        #expect(model.activeFrame?.edit?.settings.stockID == "test_missing")
        #expect(model.activeFrame?.edit?.settings.exposureEV == 0.7)
        #expect(model.activeHistorySteps.allSatisfy { !$0.label.contains("Film Stock") || $0.edit.settings.stockID == "test_missing" })
        model.copySettings()
        #expect(model.copiedEdit?.settings.stockID == "test_missing")

        // Closed and opened again, then installed again: the look is back, with the edits made meanwhile.
        try await app.open(try app.photo("b.tif"))
        try await app.open(app.dir.appendingPathComponent("a.tif"))
        #expect(model.warningNotice?.contains("test_missing") == true)
        model.importAddons(urls: [film])
        #expect(model.stockID == "test_missing")
        #expect(model.exposureEV == 0.7)
        #expect(model.warningNotice == nil)

        // Choosing a film, even the stand-in, replaces it.
        try uninstall("test_missing", from: model)
        let standIn = model.stockID
        model.stockID = standIn
        #expect(model.activeFrame?.edit?.settings.stockID == standIn)
    }

    @Test func aMissingPaperStaysSaved() async throws {
        let app = try await launch()
        let model = app.model
        let id = try await app.open(try app.photo("a.tif"))
        var edit = model.defaultFrameEdit()
        edit.settings.readout = .print(paperID: "not_installed")
        model.frames[try #require(model.library.index(of: id))].edit = edit
        model.selectFrame(id)
        try await app.wait("the photo") { !model.isLoadingFrame }
        #expect(model.readout == .scanner)
        model.exposureEV = 1
        #expect(model.activeFrame?.edit?.settings.readout == .print(paperID: "not_installed"))
        model.readout = .negative
        #expect(model.activeFrame?.edit?.settings.readout == .negative)
    }

    @Test func importingAPackLeavesTheOpenPhotoAlone() async throws {
        let app = try await launch()
        let model = app.model
        let pack = app.dir.appendingPathComponent("Pack", isDirectory: true)
        try FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: filmFile("test_pack_a", in: app), to: pack.appendingPathComponent("test_pack_a.latentstock"))
        try await app.open(try app.photo("a.tif"))
        let before = model.stockID

        // A folder with a single film in it is still a folder, also when it is dropped or holds photos.
        model.importAddons(urls: [pack])
        #expect(model.stocks.contains { $0.id == "test_pack_a" })
        model.importFiles(urls: [pack])
        try await app.wait("the import") { model.statusNotice?.hasPrefix("Imported") == true }
        try await Task.sleep(for: .milliseconds(200))
        try FileManager.default.moveItem(at: filmFile("test_pack_b", in: app), to: pack.appendingPathComponent("test_pack_b.latentstock"))
        model.importAddons(urls: [pack])
        model.importAddons(urls: [pack.appendingPathComponent("test_pack_a.latentstock"), pack.appendingPathComponent("test_pack_b.latentstock")])
        #expect(model.stockID == before)
        #expect(model.activeFrame?.edit == nil)

        // One film on its own is applied.
        model.importAddons(urls: [pack.appendingPathComponent("test_pack_a.latentstock")])
        #expect(model.activeFrame?.edit?.settings.stockID == "test_pack_a")
        model.commitPendingHistory()

        // A pack that brings back the photo's film changes nothing else.
        let edit = model.activeFrame?.edit
        let steps = model.activeHistorySteps
        try uninstall("test_pack_a", from: model)
        #expect(model.stockID == before)
        model.importAddons(urls: [pack])
        #expect(model.stockID == "test_pack_a")
        #expect(model.activeFrame?.edit == edit)
        #expect(model.activeHistorySteps == steps)
    }

    // MARK: - M39: undo on the Light Table

    @Test func lightTableUndoLeavesNewerDarkroomChangesAlone() async throws {
        let app = try await launch()
        let model = app.model, library = app.model.library
        let ids = try await table(["a.tif", "b.tif", "c.tif"], in: app)
        library.select([ids[0], ids[1]], focus: ids[0])
        library.adjustExposure(by: 1)

        // Pasted onto from the sidebar while another photo is open.
        library.openInDarkroom(ids[2])
        try await app.wait("the photo") { !model.isLoadingFrame }
        model.scanContrast = 1.4
        model.copySettings()
        model.pasteSettings(to: ids[0])
        let pasted = try #require(library.frame(ids[0]))
        library.setTab(.lightTable)
        library.undo()
        #expect(library.frame(ids[0])?.edit == pasted.edit)
        #expect(library.frame(ids[0])?.history == pasted.history)
        #expect(library.frame(ids[1])?.edit == nil)
        #expect(library.message?.text.contains("a.tif has newer changes") == true)
        library.redo()
        #expect(library.frame(ids[0])?.edit == pasted.edit)
        #expect(library.frame(ids[1])?.edit?.settings.exposureEV == 1)

        // Undone in the Darkroom: its history is newer too.
        library.openInDarkroom(ids[1])
        try await app.wait("the photo") { !model.isLoadingFrame }
        model.undo()
        let undone = try #require(library.frame(ids[1]))
        library.setTab(.lightTable)
        library.undo()
        #expect(library.frame(ids[1])?.history == undone.history)
        #expect(library.message?.text == "b.tif has newer changes and was left alone")
    }

    @Test func undoingARemovalTwiceKeepsEditsMadeInBetween() async throws {
        let app = try await launch()
        let model = app.model, library = app.model.library
        let ids = try await table(["a.tif", "b.tif"], in: app)
        library.forget([ids[0]])
        library.undo()
        library.openInDarkroom(ids[0])
        try await app.wait("the photo") { !model.isLoadingFrame }
        model.exposureEV = 2
        library.setTab(.lightTable)
        library.redo()
        #expect(library.frame(ids[0]) == nil)
        library.undo()
        #expect(library.frame(ids[0])?.edit?.settings.exposureEV == 2)
    }

    // MARK: - M43: ⌘Z while typing

    @Test func commandZWhileTypingUndoesTheTyping() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 200, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let field = NSTextField(string: "")
        field.frame = NSRect(x: 10, y: 10, width: 150, height: 24)
        window.contentView?.addSubview(field)
        func key(_ character: String, _ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: 6
            ))
        }
        // Not typing: the menu's Undo gets it.
        window.makeFirstResponder(nil)
        #expect(!LibraryKeys.undoTyping(try key("z", .command)))

        window.makeFirstResponder(field)
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText("dsc", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(LibraryKeys.undoTyping(try key("z", .command)))
        #expect(field.stringValue == "")
        #expect(LibraryKeys.undoTyping(try key("Z", [.command, .shift])))
        #expect(field.stringValue == "dsc")
        // Nothing left to undo is still not a photo action, and other keys are left alone.
        #expect(LibraryKeys.undoTyping(try key("z", .command)))
        #expect(LibraryKeys.undoTyping(try key("z", .command)))
        #expect(!LibraryKeys.undoTyping(try key("v", .command)))
        #expect(!LibraryKeys.undoTyping(try key("z", [])))
    }

    @Test func theStockWindowKeepsPhotoKeysFromTheMenu() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 200, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        #expect(!window.isStockWindow)
        window.identifier = NSUserInterfaceItemIdentifier("stocks-AppWindow-1")
        #expect(window.isStockWindow)
        // The search is in the toolbar.
        @MainActor final class Search: NSObject, NSToolbarDelegate {
            let field = NSTextField(string: "")
            func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.init("search")] }
            func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.init("search")] }
            func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool) -> NSToolbarItem? {
                let item = NSToolbarItem(itemIdentifier: id)
                item.view = field
                return item
            }
        }
        let search = Search(), field = search.field, toolbar = NSToolbar(identifier: "stocks")
        toolbar.delegate = search
        window.toolbar = toolbar
        window.setContentSize(NSSize(width: 400, height: 60))
        window.layoutIfNeeded()
        func keeps(_ character: String, _ modifiers: NSEvent.ModifierFlags = []) throws -> Bool {
            LibraryKeys.keepsFromMenu(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: 0
            )), in: window)
        }
        window.makeFirstResponder(nil)
        for key in ["m", "\\", "p", "1", "d", "z"] { #expect(try keeps(key), "\(key)") }
        #expect(try keeps("|", .shift))
        #expect(try keeps("z", .command))
        #expect(try keeps("Z", [.command, .shift]))
        // The list's own keys, and the shortcuts that mean the same everywhere.
        for key in [" ", "\r", "\t", "\u{1b}", "\u{7f}", "\u{F700}", "\u{F701}"] { #expect(try !keeps(key), "\(key)") }
        #expect(try !keeps("w", .command))
        #expect(try !keeps("i", [.command, .shift]))
        // ⌘F goes to the search. There every key is typing.
        #expect(try keeps("f", .command))
        #expect(field.currentEditor() != nil && window.firstResponder === field.currentEditor())
        for key in ["m", "\\", "p", "1", "d"] { #expect(try !keeps(key), "\(key)") }
    }
}

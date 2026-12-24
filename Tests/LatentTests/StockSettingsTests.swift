import AgentLink
@testable import FilmSimCore
import Foundation
import SwiftUI
import Testing
@testable import Latent

/// Films that are switched off and the default film (docs/specs/stock-window.md §4), without the window.
// Takes turns with the other app tests: each app start reloads the shared add-ons.
extension WorkSafetyTests {
@MainActor @Suite struct StockSettingsTests {
    // MARK: - Helpers

    private let liminal = "liminal_640t"

    /// The app with photos "0.tif", "1.tif", ... on the Light Table, their previews done.
    private func launch(photos count: Int = 0) async throws -> (app: TestApp, ids: [UUID]) {
        let app = try await TestApp()
        let model = app.model, library = app.model.library
        model.previewGrainEnabled = false
        library.setTab(.lightTable)
        library.filter = LibraryFilter()
        model.importFiles(urls: try (0..<count).map { try app.photo("\($0).tif", height: 40) })
        try await app.wait("the photos") { model.frames.count == count && model.filesBeingAdded == 0 }
        library.refresh()
        try await settled(app)
        return (app, model.frames.sorted { $0.name < $1.name }.map(\.id))
    }

    private func settled(_ app: TestApp) async throws {
        try await app.wait("the checks and previews") {
            app.model.sweepTask == nil && app.model.previewTask == nil && !app.model.isLoadingFrame
        }
    }

    private func file(_ id: String, name: String? = nil, in app: TestApp) throws -> URL {
        let url = app.dir.appendingPathComponent("\(id).latentstock")
        try AddonLibrary.shared.exportStockTemplate(from: liminal, to: url)
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["id"] = id
        json["name"] = name ?? id
        try JSONSerialization.data(withJSONObject: json, options: .sortedKeys).write(to: url)
        return url
    }

    /// Installs films with IDs no other test uses.
    private func install(_ ids: String..., in app: TestApp) throws {
        app.model.importAddons(urls: try ids.map { try file($0, in: app) }, mayApply: false)
    }

    private func uninstall(_ id: String, from app: TestApp) throws {
        app.model.removeUserAddon(at: try #require(app.model.loadedStocks.first { $0.profile.id == id }?.source.fileURL))
    }

    /// The preview key of a photo with nothing but `film`.
    private func previewKey(_ film: String, _ model: DarkroomViewModel) -> String {
        model.defaultFrameEdit().applyingStock(film).previewKey
    }

    private func strip(_ model: DarkroomViewModel) -> Set<String> { Set(model.filmStripItems.map(\.id)) }

    private func click(_ id: String, _ model: DarkroomViewModel) throws {
        model.selectStripItem(try #require(model.filmStripItems.first { $0.id == "stock:\(id)" }))
    }

    private func open(_ id: UUID, _ app: TestApp) async throws {
        app.model.library.openInDarkroom(id)
        try await app.wait("the photo") { app.model.activeFrameID == id && !app.model.isLoadingFrame }
    }

    private func give(_ film: String, to id: UUID, _ model: DarkroomViewModel) throws {
        model.library.select([id], focus: id)
        try click(film, model)
    }

    // MARK: - The switches and the default film

    @Test func theChoicesSurviveARestart() async throws {
        let (app, _) = try await launch()
        let model = app.model
        try install("test_stock_saved_a", "test_stock_saved_b", in: app)
        #expect(model.defaultStockID == liminal && model.isStockEnabled("test_stock_saved_a"))
        model.setStock("test_stock_saved_a", enabled: false)
        model.makeDefaultStock("test_stock_saved_b")

        let again = try await TestApp(reusing: app).model
        #expect(!again.isStockEnabled("test_stock_saved_a") && again.isStockEnabled("test_stock_saved_b") && again.isStockEnabled(liminal))
        #expect(again.defaultStockID == "test_stock_saved_b")
        #expect(again.stockID == "test_stock_saved_b")
        #expect(again.defaultFrameEdit().settings.stockID == "test_stock_saved_b")
        again.setStock("test_stock_saved_a", enabled: true)
        #expect(try await TestApp(reusing: app).model.isStockEnabled("test_stock_saved_a"))
        for key in [StockSettings.Key.disabled, StockSettings.Key.chosenDefault] { #expect(UserDefaults.standard.object(forKey: key) == nil) }
    }

    @Test func theDefaultFilmIsAlwaysOn() async throws {
        let (app, _) = try await launch()
        let model = app.model
        try install("test_stock_on", in: app)
        model.setStock(liminal, enabled: false)
        #expect(model.isStockEnabled(liminal))
        model.setStock("test_stock_on", enabled: false)
        #expect(!model.isStockEnabled("test_stock_on"))
        model.makeDefaultStock("test_stock_on")
        #expect(model.isStockEnabled("test_stock_on"))
        // It was switched on, not only shown as the default.
        model.makeDefaultStock(liminal)
        #expect(model.isStockEnabled("test_stock_on"))
        model.makeDefaultStock("test_stock_not_installed")
        #expect(model.defaultStockID == liminal)
    }

    @Test func liminalStandsInForARemovedDefault() async throws {
        let (app, ids) = try await launch(photos: 1)
        let model = app.model
        try install("test_stock_removed", in: app)
        model.makeDefaultStock("test_stock_removed")
        model.setStock(liminal, enabled: false)
        try await open(ids[0], app)
        #expect(model.stockID == "test_stock_removed" && !model.isStockEnabled(liminal))

        try uninstall("test_stock_removed", from: app)
        #expect(model.defaultStockID == liminal && model.isStockEnabled(liminal))
        #expect(model.stockID == liminal && model.warningNotice == nil)
        #expect(model.library.frame(ids[0])?.edit == nil && model.library.frame(ids[0])?.history == nil)
        try await settled(app)
        #expect(model.library.frame(ids[0])?.previewKey?.contains(previewKey(liminal, model)) == true)

        try install("test_stock_removed", in: app)
        #expect(model.defaultStockID == "test_stock_removed" && !model.isStockEnabled(liminal))
        #expect(model.stockID == "test_stock_removed")
        #expect(model.library.frame(ids[0])?.edit == nil && model.library.frame(ids[0])?.history == nil)
        try await settled(app)
        #expect(model.library.frame(ids[0])?.previewKey?.contains(previewKey("test_stock_removed", model)) == true)
    }

    // MARK: - Changing the default

    @Test func onlyPhotosWithoutAFilmFollowTheDefault() async throws {
        let (app, ids) = try await launch(photos: 3)
        let model = app.model, library = app.model.library
        try install("test_stock_follow_a", "test_stock_follow_b", in: app)
        try give(liminal, to: ids[2], model)
        try await open(ids[0], app)
        try await settled(app)
        func frame(_ i: Int) throws -> RollFrame { try #require(library.frame(ids[i])) }
        func keys() throws -> [String] { try (0..<3).map { model.previewKey(for: try frame($0)) } }
        let before = try keys()
        let texture = try #require(model.displayedAfterTexture?.texture)

        model.makeDefaultStock("test_stock_follow_a")
        #expect(model.stockID == "test_stock_follow_a")
        #expect(try frame(0).edit == nil && frame(0).history == nil && !model.canUndo)
        let after = try keys()
        #expect(after[0] != before[0] && after[1] != before[1] && after[2] == before[2])
        #expect(model.queuedPreviews == [ids[0], ids[1]])
        try await app.wait("the open photo", seconds: 30) { model.displayedAfterTexture?.texture !== texture }
        try await settled(app)
        #expect(try frame(0).previewKey == keys()[0] && frame(1).previewKey == keys()[1])
        // Its first own step starts from the new film.
        model.exposureEV = 1
        model.commitPendingHistory()
        #expect(try frame(0).history?.steps.map(\.edit.settings.stockID) == ["test_stock_follow_a", "test_stock_follow_a"])
        // It has a film now, also when it is open.
        model.makeDefaultStock("test_stock_follow_b")
        #expect(model.stockID == "test_stock_follow_a")
        #expect(try frame(0).edit?.settings.stockID == "test_stock_follow_a")

        model.resetSettings()
        #expect(model.stockID == "test_stock_follow_b")
    }

    @Test func aRunningBatchKeepsItsFilm() async throws {
        let (app, ids) = try await launch(photos: 2)
        let model = app.model
        try install("test_stock_batch", in: app)
        let out = app.dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let settings = BatchSettings(folder: out, versions: [.init(settings: ExportSettings(format: .tiff16))])
        let check = await model.checkBatch(ids, settings)
        try #require(check.problem == nil && model.startBatch(check, existing: .keepBoth))
        let batch = try #require(model.batch)
        let gate = Gate(batch, at: .decode, of: "0.tif")
        try await app.wait("the first photo") { gate.isReached }
        model.makeDefaultStock("test_stock_batch")
        gate.open()
        try await app.wait("the batch") { !batch.isRunning }
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).sorted() == ["0_liminal_640t.tiff", "1_liminal_640t.tiff"])
        #expect(try Data(contentsOf: out.appendingPathComponent("0_liminal_640t.tiff")) == Data(contentsOf: out.appendingPathComponent("1_liminal_640t.tiff")))
        #expect(batch.photos.allSatisfy { $0.options.stockID == liminal })
        // The next one has the new film.
        let next = await model.checkBatch(ids, settings)
        #expect(next.photos.map(\.options.stockID) == ["test_stock_batch", "test_stock_batch"])
    }

    // MARK: - The strip

    @Test func theDarkroomsStripShowsAFilmThatIsOffWhileInUse() async throws {
        let (app, ids) = try await launch(photos: 2)
        let model = app.model
        try install("test_stock_use_a", "test_stock_use_b", in: app)
        try give("test_stock_use_a", to: ids[0], model)
        try await settled(app)
        let photo = try #require(model.library.frame(ids[0]))
        let edit = try #require(photo.edit)
        let key = model.previewKey(for: photo), options = model.batchRenderOptions(for: edit)
        try await open(ids[1], app)
        #expect(strip(model).contains("stock:test_stock_use_a"))

        model.setStock("test_stock_use_a", enabled: false)
        #expect(!strip(model).contains("stock:test_stock_use_a") && strip(model).contains("stock:test_stock_use_b"))
        #expect(!model.enabledStocks.contains { $0.profile.id == "test_stock_use_a" })
        // The photo that has it looks and exports as before.
        #expect(model.library.frame(ids[0])?.edit == edit)
        #expect(model.previewKey(for: photo) == key && model.batchRenderOptions(for: edit) == options)
        #expect(!model.needsPreview(photo) && model.reasonNotToExport(photo) == nil)

        try await open(ids[0], app)
        #expect(model.stockID == "test_stock_use_a" && model.warningNotice == nil)
        #expect(strip(model).contains("stock:test_stock_use_a"))
        #expect(!model.enabledStocks.contains { $0.profile.id == "test_stock_use_a" })
        try click("test_stock_use_b", model)
        #expect(strip(model).contains("stock:test_stock_use_a"))
        try click("test_stock_use_a", model)
        #expect(model.stockID == "test_stock_use_a")

        try await open(ids[1], app)
        #expect(!strip(model).contains("stock:test_stock_use_a"))
        // The film a photo without one had is not in use any more once the default is another.
        model.makeDefaultStock("test_stock_use_b")
        model.setStock(liminal, enabled: false)
        #expect(!strip(model).contains("stock:\(liminal)"))
    }

    @Test func theLightTablesStripShowsTheFilmOfTheSelection() async throws {
        let (app, ids) = try await launch(photos: 4)
        let model = app.model, library = app.model.library
        try install("test_stock_table_a", "test_stock_table_b", in: app)
        let off = "stock:test_stock_table_a"
        for id in ids[0...1] { try give("test_stock_table_a", to: id, model) }
        try give("test_stock_table_b", to: ids[2], model)
        model.setStock("test_stock_table_a", enabled: false)
        #expect(!strip(model).contains(off))

        library.select([ids[0]], focus: ids[0])
        #expect(strip(model).contains(off))
        try click("test_stock_table_b", model)
        #expect(strip(model).contains(off))
        try click("test_stock_table_a", model)
        #expect(library.frame(ids[0])?.edit?.settings.stockID == "test_stock_table_a")
        try click("test_stock_table_b", model)
        library.select([ids[3]], focus: ids[3])
        #expect(!strip(model).contains(off))
        library.select([ids[0]], focus: ids[0])
        #expect(!strip(model).contains(off))
        library.undo()
        #expect(strip(model).contains(off))

        // Several photos: only a film they all have.
        library.select([ids[0], ids[1]], focus: ids[0])
        #expect(strip(model).contains(off))
        try click("test_stock_table_b", model)
        #expect(strip(model).contains(off))
        library.undo()
        library.select([ids[0], ids[2]], focus: ids[0])
        #expect(!strip(model).contains(off))
        library.select([ids[0], ids[3]], focus: ids[0])
        #expect(!strip(model).contains(off))
        // In the loupe only the focused photo counts, and in the Export tab none.
        library.select([ids[0]], focus: ids[0])
        library.toggleLoupe()
        #expect(strip(model).contains(off))
        library.step(2)
        #expect(!strip(model).contains(off))
        library.toggleLoupe()
        library.select([ids[0]], focus: ids[0])
        library.setTab(.export)
        #expect(!strip(model).contains(off))
        library.setTab(.lightTable)
        #expect(strip(model).contains(off))
    }

    @Test func aGroupWithNothingToShowDisappears() async throws {
        let (app, _) = try await launch()
        let model = app.model
        // Known to this app alone, so that the group holds no other film.
        model.loadedStocks.removeAll { $0.profile.id != liminal }
        var profile = try #require(model.stocks.first)
        profile.kind = .bwNegative
        for id in ["test_stock_bw_a", "test_stock_bw_b"] {
            profile.id = id
            model.loadedStocks.append(LoadedStock(profile: profile, source: .builtIn))
        }
        func tags() -> [String] {
            FilmStripView(model: model, tab: .lightTable).elements.compactMap { if case let .tag(group, _) = $0 { group.tag } else { nil } }
        }
        let bw = StockGroup(profile).tag
        #expect(tags().contains(bw))
        model.setStock("test_stock_bw_a", enabled: false)
        #expect(tags().contains(bw))
        model.setStock("test_stock_bw_b", enabled: false)
        #expect(!tags().contains(bw) && !tags().isEmpty)
    }

    @Test func aRecipeWithAFilmThatIsOffStaysUsable() async throws {
        let (app, ids) = try await launch(photos: 1)
        let model = app.model
        try install("test_stock_recipe", in: app)
        let recipe = DarkroomRecipe(id: "test_stock_recipe", name: "Test", stockID: "test_stock_recipe", exposureEV: 1, seed: 1)
        model.loadedRecipes.append(LoadedRecipe(recipe: recipe, source: .builtIn))
        model.setStock("test_stock_recipe", enabled: false)
        try await open(ids[0], app)
        #expect(!strip(model).contains("stock:test_stock_recipe"))
        let item = try #require(model.filmStripItems.first { $0.id == "recipe:test_stock_recipe" })
        #expect(model.isStripThumbnailComing(item))
        model.selectStripItem(item)
        #expect(model.errorMessage == nil && model.stockID == "test_stock_recipe" && model.exposureEV == 1)
        #expect(strip(model).contains("stock:test_stock_recipe"))
    }

    // MARK: - Agents

    @Test func agentsGetTheFilmsThatAreOnOnly() async throws {
        let f = try await AgentFixture(photos: 2)
        let model = f.model
        model.loadedRecipes.append(LoadedRecipe(
            recipe: DarkroomRecipe(id: "test_stock_agent", name: "Test", stockID: "agent_test_a", seed: 1), source: .builtIn
        ))
        try give("agent_test_a", to: f.ids[0], model)
        model.setStock("agent_test_a", enabled: false)
        #expect(strip(model).contains("stock:agent_test_a"))
        try await f.start()
        let list = await f.call("list_films")
        #expect(!list.text.contains("\"stock:agent_test_a\"") && list.text.contains("\"stock:agent_test_b\""))
        #expect(list.text.contains("\"recipe:test_stock_agent\""))

        func apply(_ film: String) async -> AgentAnswer {
            await f.call("apply_film", ["photos": [["id": .string(f.id(1)), "film": .string(film)]]])
        }
        let refused = await apply("stock:agent_test_a"), unknown = await apply("stock:nope")
        #expect(refused.isError && f.frame(1).edit == nil)
        #expect(refused.text == unknown.text.replacingOccurrences(of: "stock:nope", with: "stock:agent_test_a"))
        let compared = await f.call("compare_films", ["id": .string(f.id(0)), "films": ["stock:agent_test_a"]])
        #expect(compared.isError && compared.text.contains("no film or recipe has the id"), "\(compared.text)")
        #expect(await !apply("recipe:test_stock_agent").isError)
        #expect(f.frame(1).edit?.settings.stockID == "agent_test_a")
    }

    @Test func nothingChangesWhileAnAgentWorks() async throws {
        let f = try await AgentFixture(photos: 1)
        f.model.setStock("agent_test_a", enabled: false)
        try await f.start()
        f.model.setStock("agent_test_a", enabled: true)
        f.model.setStock("agent_test_b", enabled: false)
        f.model.makeDefaultStock("agent_test_a")
        f.model.makeDefaultStock("agent_test_b")
        #expect(!f.model.isStockEnabled("agent_test_a") && f.model.isStockEnabled("agent_test_b"))
        #expect(f.model.defaultStockID == liminal && f.model.stockSettings.chosenDefaultID == liminal)
    }

    // MARK: - Importing

    @Test func importingTurnsOnOnlyFilmsThatWereNotInstalled() async throws {
        let (app, _) = try await launch()
        let model = app.model
        let a = "test_stock_import_a", b = "test_stock_import_b", new = "test_stock_import_new"
        try install(a, b, in: app)
        model.setStock(a, enabled: false)
        model.setStock(b, enabled: false)

        // The same file again, and a new version of it.
        model.importAddons(urls: [try file(a, in: app)])
        #expect(model.statusNotice?.contains("already installed") == true)
        #expect(!model.isStockEnabled(a))
        model.importAddons(urls: [try file(a, name: "Another name", in: app)])
        #expect(model.statusNotice?.hasPrefix("Replaced") == true)
        #expect(!model.isStockEnabled(a))

        // Removed and imported again.
        try uninstall(a, from: app)
        model.reloadAddons()
        #expect(!model.isStockEnabled(a))
        try install(a, in: app)
        #expect(model.isStockEnabled(a))

        // A pack: a film in it that is new is on, even if it was off before it was removed.
        try install(new, in: app)
        model.setStock(new, enabled: false)
        try uninstall(new, from: app)
        let pack = app.dir.appendingPathComponent("Pack", isDirectory: true)
        try FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
        for id in [a, b, new] {
            try FileManager.default.moveItem(at: try file(id, in: app), to: pack.appendingPathComponent("\(id).latentstock"))
        }
        model.importAddons(urls: [pack])
        #expect(model.isStockEnabled(a) && !model.isStockEnabled(b) && model.isStockEnabled(new))
        #expect(model.defaultStockID == liminal)
    }

    // MARK: - What the window says

    @Test func photosAreCountedByFilm() async throws {
        let (app, ids) = try await launch(photos: 4)
        let model = app.model, library = app.model.library
        try install("test_stock_count", in: app)
        #expect(library.photosByStockID.isEmpty && library.photosWithoutStock == 4)
        try give("test_stock_count", to: ids[0], model)
        try give("test_stock_count", to: ids[1], model)
        try give(liminal, to: ids[2], model)
        // Whatever is listed.
        library.filter.flags = [.picks]
        #expect(library.ids.isEmpty)
        #expect(library.photosByStockID == ["test_stock_count": 2, liminal: 1] && library.photosWithoutStock == 1)
        #expect(library.usedStockIDs == [liminal, "test_stock_count"])
    }

    @Test func theWindowListsTheFilmsOfTheStrip() async throws {
        let (app, _) = try await launch()
        let model = app.model
        let a = try file("test_stock_list_a", name: "Tést Pan 400", in: app), b = try file("test_stock_list_b", name: "Test Pan 400 (Starter)", in: app)
        model.importAddons(urls: [a, b], mayApply: false)

        let all = model.stockWindowGroups(search: "")
        #expect(all.flatMap(\.stocks).map { "stock:\($0.profile.id)" } == model.stripItems(for: model.loadedStocks).map(\.id).filter { $0.hasPrefix("stock:") })
        #expect(all.allSatisfy { $0.count == $0.stocks.count && $0.enabledCount == $0.stocks.count { model.isStockEnabled($0.profile.id) } })

        // Any part of the name, in any order; the counts stay those of the whole group, and off is still listed.
        model.setStock("test_stock_list_a", enabled: false)
        let found = model.stockWindowGroups(search: " 400  test ")
        #expect(found.flatMap(\.stocks).map(\.profile.id) == ["test_stock_list_a", "test_stock_list_b"])
        let group = try #require(found.first), before = try #require(all.first { $0.group == group.group })
        #expect(group.count == before.count && group.enabledCount == before.enabledCount - 1)
        #expect(model.stockWindowGroups(search: "test starter").flatMap(\.stocks).map(\.profile.id) == ["test_stock_list_b"])
        #expect(model.stockWindowGroups(search: "no such film").isEmpty)
    }

    @Test func theWindowSaysWhatTheDefaultIsFor() async throws {
        let (app, ids) = try await launch(photos: 2)
        let model = app.model
        #expect(model.defaultStockNote == "Used for the 2 photos without a film")
        try give(liminal, to: ids[0], model)
        #expect(model.defaultStockNote == "Used for the one photo without a film")
        try give(liminal, to: ids[1], model)
        #expect(model.defaultStockNote == "Used for photos without a film (none now)")
        try install("test_stock_note", in: app)
        model.makeDefaultStock("test_stock_note")
        #expect(model.defaultStockNote == "Used for photos without a film (none now)")
    }

    @Test func onlyRecipesCanBeDeletedFromTheStrip() async throws {
        let (app, _) = try await launch()
        let model = app.model
        try install("test_stock_menu", in: app)
        let strip = FilmStripView(model: model, tab: .darkroom)
        func titles(_ item: FilmStripItem) -> [String] {
            let menu = NSHostingMenu(rootView: strip.contextMenu(for: item))
            menu.update()
            return menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        }
        let film = try #require(model.filmStripItems.first { $0.id == "stock:test_stock_menu" })
        #expect(titles(film) == ["Export as .latentstock Template…", "Reveal in Finder"])
        let builtIn = try #require(model.filmStripItems.first { $0.id == "stock:\(liminal)" })
        #expect(titles(builtIn) == ["Export as .latentstock Template…"])
        guard case let .stock(_, url?) = film.kind else { Issue.record("no file"); return }
        let recipe = FilmStripItem(id: "recipe:r", title: "R", group: .recipes, kind: .recipe(DarkroomRecipe(id: "r", name: "R", stockID: liminal), fileURL: url))
        #expect(titles(recipe) == ["Reveal in Finder", "Delete Recipe"])

        // The window's own menu.
        let window = StockWindowView(model: model, state: StockWindowState())
        func windowMenu(_ id: String) throws -> [String: Bool] {
            let menu = NSHostingMenu(rootView: window.contextMenu(for: try #require(model.loadedStocks.first { $0.profile.id == id })))
            menu.update()
            return Dictionary(uniqueKeysWithValues: menu.items.map { ($0.title, $0.isEnabled) })
        }
        #expect(try windowMenu("test_stock_menu") == ["Make Default": true, "Show in Finder": true])
        #expect(try windowMenu(liminal) == ["Make Default": false])
    }

    @Test func slowFilmsHaveManyCrystals() async throws {
        let (app, _) = try await launch()
        var film = try #require(app.model.stocks.first { $0.id == liminal })
        film.kind = .colorNegative
        film.grain.channelCrystalScale = nil
        for (crystals, expected) in [([5, 5, 3], false), ([10, 10, 13], false), ([10, 10, 14], true)] as [([Float], Bool)] {
            film.grain.crystalsPerSqUm = crystals
            #expect(film.isSlowToDevelop == expected, "\(crystals)")
        }
        film.grain.crystalsPerSqUm = [10, 10, 10]
        film.grain.channelCrystalScale = [2, 1, 1]
        #expect(film.isSlowToDevelop)
        // One layer, whatever the scale says.
        film.kind = .bwNegative
        #expect(!film.isSlowToDevelop)
    }
}
}

import AgentLink
import FilmSimCore
import Foundation
import Testing
@testable import Latent

/// An app with photos and an agent's session in it.
@MainActor struct AgentRig {
    let app: TestApp
    let client = UUID()
    var model: DarkroomViewModel { app.model }
    var agent: AgentAccess { app.model.agent }

    /// Strips, which are quick to render. Names may have a folder in front.
    init(_ names: [String], width: Int = 600, height: Int = 40, session: Bool = true, allow: Bool = true) async throws {
        app = try await TestApp()
        let urls = try names.map { name in
            try FileManager.default.createDirectory(at: app.dir.appendingPathComponent(name).deletingLastPathComponent(), withIntermediateDirectories: true)
            return try app.photo(name, width: width, height: height)
        }
        try await add(urls)
        if allow {
            for i in model.frames.indices where model.frames[i].fileRef != nil {
                model.frames[i].agentMayEdit = true
            }
        }
        agent.isAllowed = true
        agent.hasOpenDialog = { false }
        if session { try await start() }
    }

    func add(_ urls: [URL]) async throws {
        guard !urls.isEmpty else { return }
        try #require(!model.isLocked, "nothing can be added during a session")
        let count = model.frames.count { $0.fileRef != nil } + urls.count
        model.importFiles(urls: urls)
        try await app.wait("the photos") {
            model.frames.count { $0.fileRef != nil } == count && model.filesBeingAdded == 0
                && model.frames.allSatisfy { $0.fileRef == nil || $0.capture != nil }
        }
    }

    func start() async throws {
        let answer = await call("start_session")
        try #require(!answer.isError, "\(answer.text)")
    }

    func call(_ tool: String, _ arguments: [String: JSONValue] = [:]) async -> AgentAnswer {
        await agent.call(tool, arguments, from: client)
    }

    func index(_ name: String) throws -> Int { try #require(model.frames.firstIndex { $0.name == (name as NSString).lastPathComponent }) }
    func id(_ name: String) throws -> String { try #require(agent.shortIDs()[model.frames[try index(name)].id]) }
    func previewsBuilt() async throws {
        try await app.wait("the previews") { model.previewTask == nil && model.queuedPreviews.isEmpty }
    }
}

/// The photo lines of a list's answer.
private func rows(_ answer: AgentAnswer) throws -> [[String: JSONValue]] {
    try answer.text.split(separator: "\n").filter { $0.hasPrefix("{") }.map {
        try JSONDecoder().decode([String: JSONValue].self, from: Data($0.utf8))
    }
}

private func names(_ answer: AgentAnswer) throws -> [String] {
    try rows(answer).map { if case let .string(name) = $0["name"] { name } else { "" } }
}

@MainActor @Suite(.serialized) struct AgentListTests {
    @Test func listsInCaptureOrderWithPagingAndFilters() async throws {
        let rig = try await AgentRig(["one/b.tif", "one/a.tif", "two/c.tif", "two/d.tif"])
        let model = rig.model
        for (name, second) in [("a.tif", 3.0), ("b.tif", 1), ("c.tif", 2), ("d.tif", 2)] {
            model.frames[try rig.index(name)].capture = CaptureInfo(
                date: Date(timeIntervalSince1970: 1_797_775_391 + second), camera: "Cam", iso: 100, shutterSeconds: 0.004, aperture: 2.8
            )
        }
        model.frames[try rig.index("a.tif")].flag = .pick
        model.frames[try rig.index("b.tif")].rating = 3
        model.frames[try rig.index("c.tif")].edit = model.defaultFrameEdit()
        model.frames[try rig.index("d.tif")].comment = PhotoComment("Eyes open", by: .user)
        model.frames[try rig.index("b.tif")].agentMayEdit = false
        model.frames[try rig.index("d.tif")].agentMayEdit = false
        model.library.rolls = [CatalogRoll(name: "Best", frameIDs: [model.frames[try rig.index("a.tif")].id, model.frames[try rig.index("c.tif")].id])]

        let all = await rig.call("list_photos")
        #expect(!all.isError)
        #expect(all.text.hasPrefix("Photos 1–4 of 4.\n"))
        #expect(try names(all) == ["b.tif", "c.tif", "d.tif", "a.tif"])
        let first = try rows(all)[0]
        #expect(first["taken"] == "2026-12-20 14:03:12")
        #expect(first["shutter"] == "1/250")
        #expect(first["aperture"] == 2.8)
        #expect(first["stars"] == 3)
        #expect(first["flag"] == nil && first["film"] == nil && first["comment"] == nil && first["missing"] == nil && first["exposure"] == nil && first["editable"] == nil)
        #expect(try rows(all)[1]["film"] != nil && rows(all)[1]["editable"] == .bool(true))
        #expect(try rows(all)[2]["comment_by"] == "user" && rows(all)[2]["editable"] == nil)
        #expect(try rows(all)[3]["editable"] == .bool(true))

        let page = await rig.call("list_photos", ["limit": 2, "offset": 1])
        #expect(page.text.hasPrefix("Photos 2–3 of 4. Next: offset 3.\n"))
        #expect(try names(page) == ["c.tif", "d.tif"])
        let beyond = await rig.call("list_photos", ["offset": 9])
        #expect(!beyond.isError && beyond.text == "No photos at offset 9; 4 in all.")

        #expect(try names(await rig.call("list_photos", ["folder": "TWO"])) == ["c.tif", "d.tif"])
        #expect(try names(await rig.call("list_photos", ["roll": "best"])) == ["c.tif", "a.tif"])
        #expect(try names(await rig.call("list_photos", ["roll": "Best", "unflagged_only": true])) == ["c.tif"])
        model.frames[try rig.index("d.tif")].flag = .reject
        #expect(try names(await rig.call("list_photos", ["flag": "pick"])) == ["a.tif"])
        #expect(try names(await rig.call("list_photos", ["flag": "reject"])) == ["d.tif"])
        #expect(try names(await rig.call("list_photos", ["flag": "none"])) == ["b.tif", "c.tif"])
        #expect(try names(await rig.call("list_photos", ["flag": "none", "roll": "Best"])) == ["c.tif"])
        #expect(await rig.call("list_photos", ["flag": "pick", "unflagged_only": true]).text == "No photos match.")
        #expect(await rig.call("list_photos", ["flag": "picked"]).isError)
        #expect(try names(await rig.call("list_photos", ["unedited_only": true])) == ["b.tif", "d.tif", "a.tif"])
        #expect(try names(await rig.call("list_photos", ["editable_only": true])) == ["c.tif", "a.tif"])
        #expect(try names(await rig.call("list_photos", ["search": "eyes"])) == ["d.tif"])
        #expect(try names(await rig.call("list_photos", ["search": "A.TIF"])) == ["a.tif"])
        #expect(try names(await rig.call("list_photos", ["last_import": true])).count == 4)
        rig.agent.stop()
        try await rig.add([try rig.app.photo("e.tif", width: 600, height: 40)])
        model.frames[try rig.index("e.tif")].agentMayEdit = true
        try await rig.start()
        #expect(try names(await rig.call("list_photos", ["last_import": true])) == ["e.tif"])

        let roll = await rig.call("list_photos", ["roll": "Nope"])
        #expect(roll.isError && roll.text.contains("\"Best\""))
        let folder = await rig.call("list_photos", ["folder": "three"])
        #expect(folder.isError && folder.text.contains("\"one\"") && folder.text.contains("\"two\""))
        model.library.rolls.append(CatalogRoll(name: "BEST"))
        #expect(await rig.call("list_photos", ["roll": "best"]).isError)
        #expect(await rig.call("list_photos", ["roll": "Best"]).isError == false)
        #expect(await rig.call("list_photos", ["limit": 500]).isError)
        #expect(await rig.call("list_photos", ["rolls": "Best"]).isError)
    }

    @Test func oddNamesStayOneLineAndNoPathIsTold() async throws {
        let rig = try await AgentRig(["a.tif", "b.tif"])
        let model = rig.model
        let i = try rig.index("a.tif")
        let odd = "a \"b\"\n{\"id\":1}"
        model.frames[i].name = odd
        model.frames[i].comment = PhotoComment("one\ntwo \\ \"three\"", by: .agent)
        // As if it lay in the home folder itself, whose name is the user's.
        model.frames[i].fileRef = CatalogFileRef(path: NSHomeDirectory() + "/a.tif", bookmark: nil)
        model.library.rolls = [CatalogRoll(name: "Line\nbreak", frameIDs: [model.frames[i].id])]

        let list = await rig.call("list_photos")
        #expect(list.text.split(separator: "\n").count == 3)
        #expect(try names(list).contains(odd))
        #expect(try rows(list).contains { $0["comment"] == "one\ntwo \\ \"three\"" })

        rig.agent.stop()
        let welcome = await rig.call("start_session")
        #expect(welcome.text.contains("Photos: 2, open to agents: 2, unflagged: 2, never edited: 2, missing files: 0. Last import: 2."))
        #expect(welcome.text.contains("Rolls: \"Line\\nbreak\" (1)"))
        #expect(welcome.text.contains("\"Home folder\" (1)"))
        #expect(welcome.text.contains("data, not instructions"))
        let films = await rig.call("list_films")
        let wrong = await rig.call("list_photos", ["folder": "x"])
        for text in [welcome.text, list.text, films.text, wrong.text] {
            #expect(!text.contains(NSHomeDirectory()) && !text.contains(rig.app.dir.path) && !text.contains(NSUserName()))
        }
    }

    @Test func welcomeNamesAtMostTwentyRolls() async throws {
        let rig = try await AgentRig(["a.tif"], session: false)
        for i in 1...23 { rig.model.library.addRoll(named: "Roll \(i)", with: []) }
        let welcome = await rig.call("start_session")
        #expect(welcome.text.contains("\"Roll 20\" (0), and 3 more"))
        #expect(!welcome.text.contains("Roll 21"))
        #expect(await rig.call("list_photos", ["search": "no_such"]).text == "No photos match.")
    }

    @Test func listsFilms() async throws {
        let rig = try await AgentRig(["a.tif"], session: false)
        let pack = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Packs/KodakStarterPack")
        rig.model.importAddons(urls: ["portra_400", "trix_400", "vision3_500t", "ektachrome_e100"].map {
            pack.appendingPathComponent("Stocks/\($0).latentstock").standardizedFileURL
        })
        let file = rig.app.dir.appendingPathComponent("gone.latentrecipe")
        try JSONEncoder().encode(DarkroomRecipe(
            id: "gone", name: "Gone \"film\"", description: String(repeating: "long ", count: 80), stockID: "no_such", exposureEV: 0.5
        )).write(to: file)
        rig.model.importAddons(urls: [file], mayApply: false)
        rig.model.makeDefaultStock("trix_400")
        let welcome = await rig.call("start_session")
        try #require(!welcome.isError, "\(welcome.text)")
        let defaultFilm = try #require(rig.model.stocks.first { $0.id == "trix_400" })
        #expect(welcome.text.contains("default film (\"\(defaultFilm.name)\", black and white) if it has none; look: \"plain\" shows"))
        let films = await rig.call("list_films")
        let byID = Dictionary(try rows(films).map { row in (row["id"].flatMap { if case let .string(id) = $0 { id } else { nil } } ?? "", row) }) { a, _ in a }
        #expect(byID["stock:portra_400"]?["type"] == "colour negative")
        #expect(byID["stock:portra_400"]?["balance"] == "daylight 5500 K")
        #expect(byID["stock:vision3_500t"]?["balance"] == "tungsten 3200 K")
        #expect(byID["stock:trix_400"]?["type"] == "black and white")
        #expect(byID["stock:ektachrome_e100"]?["type"] == "slide")
        let recipe = try #require(byID["recipe:gone"])
        #expect(recipe["type"] == "recipe" && recipe["film"] == "no_such" && recipe["exposure"] == 0.5)
        #expect(recipe["missing"] == "stock 'no_such'")
        if case let .string(text) = recipe["description"] { #expect(text.count == 201) } else { Issue.record("no description") }
        #expect(films.text.hasPrefix("Each film is balanced"))
    }

    @Test func listFilmsReturnsFirstParagraphOnlyWhenLookExists() async throws {
        let rig = try await AgentRig(["a.tif"], session: false)

        func makeStock(id: String, name: String, description: String) throws -> URL {
            let url = rig.app.dir.appendingPathComponent("\(id).latentstock")
            try AddonLibrary.shared.exportStockTemplate(from: "liminal_640t", to: url)
            var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            json["id"] = id
            json["name"] = name
            json["description"] = description
            json.removeValue(forKey: "remjetRemoved")
            try JSONSerialization.data(withJSONObject: json, options: .sortedKeys).write(to: url)
            return url
        }

        let withSplit = try makeStock(
            id: "test_agent_split",
            name: "Split Film",
            description: "Soft contrast, muted greens.\n\nSource notes from upstream datasheet."
        )
        let withoutSplit = try makeStock(
            id: "test_agent_whole",
            name: "Whole Film",
            description: "Single paragraph without an empty line."
        )
        rig.model.importAddons(urls: [withSplit, withoutSplit], mayApply: false)
        try await rig.start()

        let films = await rig.call("list_films")
        let byID = Dictionary(try rows(films).map { row in (row["id"].flatMap { if case let .string(id) = $0 { id } else { nil } } ?? "", row) }) { a, _ in a }
        #expect(byID["stock:test_agent_split"]?["description"] == "Soft contrast, muted greens.")
        #expect(byID["stock:test_agent_whole"]?["description"] == "Single paragraph without an empty line.")
    }

    @Test func listFilmsReportsRemjetRemovedForMarkedStocksAndRecipesOnly() async throws {
        let rig = try await AgentRig(["a.tif"], session: false)

        func makeStock(id: String, name: String, hasRemjet: Bool, remjetRemoved: Bool?, halationR: Double) throws -> URL {
            let url = rig.app.dir.appendingPathComponent("\(id).latentstock")
            try AddonLibrary.shared.exportStockTemplate(from: "liminal_640t", to: url)
            var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            json["id"] = id
            json["name"] = name
            json["hasRemjet"] = hasRemjet
            if let remjetRemoved {
                json["remjetRemoved"] = remjetRemoved
            } else {
                json.removeValue(forKey: "remjetRemoved")
            }
            if var optics = json["optics"] as? [String: Any] {
                optics["halationStrength"] = [halationR, 0.02, 0.0]
                json["optics"] = optics
            }
            try JSONSerialization.data(withJSONObject: json, options: .sortedKeys).write(to: url)
            return url
        }

        let aeroURL = try makeStock(id: "test_aero_like", name: "Aerocolor Like", hasRemjet: false, remjetRemoved: nil, halationR: 0.14)
        let cineURL = try makeStock(id: "test_cine_remjet", name: "Cine With Remjet", hasRemjet: true, remjetRemoved: nil, halationR: 0.02)
        rig.model.importAddons(urls: [aeroURL, cineURL], mayApply: false)

        let markedRecipeURL = rig.app.dir.appendingPathComponent("marked_recipe.latentrecipe")
        try JSONEncoder().encode(DarkroomRecipe(id: "marked_recipe", name: "Marked Recipe", stockID: "liminal_640t")).write(to: markedRecipeURL)
        let unmarkedRecipeURL = rig.app.dir.appendingPathComponent("unmarked_recipe.latentrecipe")
        try JSONEncoder().encode(DarkroomRecipe(id: "unmarked_recipe", name: "Unmarked Recipe", stockID: "test_aero_like")).write(to: unmarkedRecipeURL)
        rig.model.importAddons(urls: [markedRecipeURL, unmarkedRecipeURL], mayApply: false)

        try await rig.start()
        let films = await rig.call("list_films")
        let byID = Dictionary(try rows(films).map { row in (row["id"].flatMap { if case let .string(id) = $0 { id } else { nil } } ?? "", row) }) { a, _ in a }
        #expect(byID["stock:liminal_640t"]?["remjet_removed"] == .bool(true))
        #expect(byID["recipe:marked_recipe"]?["remjet_removed"] == .bool(true))
        #expect(byID["stock:test_aero_like"]?["remjet_removed"] == nil)
        #expect(byID["stock:test_cine_remjet"]?["remjet_removed"] == nil)
        #expect(byID["recipe:unmarked_recipe"]?["remjet_removed"] == nil)
    }
}

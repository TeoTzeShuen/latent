import AgentLink
@testable import FilmSimCore
import Foundation
import Testing
@testable import Latent

enum EditedBefore: CaseIterable {
    case cropOnly, undone, reset, film
}

enum BadCall: CaseIterable {
    case flagWord, starsRange, starsType, starsFraction, commentType, commentLong, nothing, unknownArgument, unknownNull, noID, idType,
         sameTwice, empty, tooMany, notAList, extraTop, filmAndExposureMissing, filmNullWithExposure, exposureRange, exposureType
}

@Suite @MainActor struct AgentChangesTests {
    // MARK: - Flags, stars and comments

    @Test func whatIsUnsetCanBeSetAndOwnValuesChangedInTheSameSessionOnly() async throws {
        let f = try await AgentFixture(photos: 1)
        try await f.start()
        var answer = await f.mark(0, ["flag": "pick", "stars": 4, "comment": "Sharpest"])
        #expect(!answer.isError && answer.text.hasPrefix("All 1 done."), "\(answer.text)")
        #expect(f.frame(0).flag == .pick && f.frame(0).rating == 4 && f.frame(0).comment == PhotoComment("Sharpest", by: .agent))
        // The comment it has is reason enough.
        answer = await f.mark(0, ["flag": "reject", "stars": 1])
        #expect(!answer.isError && f.frame(0).flag == .reject && f.frame(0).rating == 1)
        answer = await f.mark(0, ["comment": "Blinked"])
        #expect(f.frame(0).comment?.text == "Blinked")
        answer = await f.mark(0, ["flag": "none", "stars": 0, "comment": ""])
        #expect(!answer.isError && f.frame(0).flag == nil && f.frame(0).rating == 0 && f.frame(0).comment == nil, "\(answer.text)")
        await f.mark(0, ["flag": "pick", "stars": 2, "comment": "Again"])
        await f.call("finish_session")

        // Closed after finishing until the user allows it again.
        f.library.setAgentMayEdit(true, for: [f.ids[0]])
        try await f.start()
        // Clearing comment alone while flagged is refused.
        answer = await f.mark(0, ["comment": ""])
        #expect(answer.isError && answer.text.contains("comment (a flag needs a reason; remove the flag too)"), "\(answer.text)")
        // Agent's comment, flag and stars from an earlier session may be replaced or cleared on an allowed photo.
        answer = await f.mark(0, ["flag": "reject", "stars": 5, "comment": "Other"])
        #expect(!answer.isError && f.frame(0).flag == .reject && f.frame(0).rating == 5 && f.frame(0).comment?.text == "Other", "\(answer.text)")
        answer = await f.mark(0, ["flag": "none", "stars": 0, "comment": ""])
        #expect(!answer.isError && f.frame(0).flag == nil && f.frame(0).rating == 0 && f.frame(0).comment == nil, "\(answer.text)")
    }

    @Test(arguments: ["flag", "stars", "comment", "lightroom"]) func eachKindTheUserHasIsKeptByItself(_ kind: String) async throws {
        let f = try await AgentFixture(photos: 1)
        f.library.select([f.ids[0]], focus: f.ids[0])
        switch kind {
        case "flag": f.library.setFlag(.reject)
        case "stars": f.library.setRating(5)
        case "comment": f.library.setComments([f.ids[0]: "Mine"], by: .user)
        default: f.library.applyImportedMarks([f.ids[0]: PhotoMarks(flag: .reject, rating: 5)])
        }
        let mine = f.frame(0)
        try await f.start()
        let answer = await f.mark(0, ["flag": "pick", "stars": 3, "comment": "Theirs"])
        let now = f.frame(0)
        switch kind {
        case "flag":
            #expect(!answer.isError && now.flag == .pick && now.rating == 3 && now.comment?.text == "Theirs", "\(answer.text)")
        case "stars":
            #expect(!answer.isError && now.flag == .pick && now.rating == 3 && now.comment?.text == "Theirs", "\(answer.text)")
        case "comment":
            #expect(!answer.isError && answer.text.contains("REFUSED: comment (written by the user)"), "\(answer.text)")
            #expect(answer.text.contains("final message"), "\(answer.text)")
            #expect(now.flag == .pick && now.rating == 3 && now.comment == mine.comment)
        default:
            #expect(!answer.isError && now.flag == .pick && now.rating == 3 && now.comment?.text == "Theirs", "\(answer.text)")
        }
        // Whatever it tries next, the user's comment is never modified or removed.
        for flag in ["pick", "reject", "none"] {
            for stars in [0, 2] {
                for comment in ["", "x"] {
                    await f.mark(0, ["flag": .string(flag), "stars": .number(Double(stars))])
                    await f.mark(0, ["flag": .string(flag), "comment": .string(comment)])
                    await f.mark(0, ["stars": .number(Double(stars)), "comment": .string(comment)])
                    let frame = f.frame(0)
                    if mine.comment != nil { #expect(frame.comment == mine.comment) }
                }
            }
        }
    }

    @Test func aFlagNeedsItsReason() async throws {
        let f = try await AgentFixture(photos: 1)
        try await f.start()
        var answer = await f.mark(0, ["flag": "pick"])
        #expect(answer.isError && f.frame(0).flag == nil, "\(answer.text)")
        answer = await f.mark(0, ["flag": "pick", "comment": "   "])
        #expect(f.frame(0).flag == nil)
        await f.mark(0, ["flag": "pick", "comment": "Sharp"])
        answer = await f.mark(0, ["comment": ""])
        #expect(answer.isError && f.frame(0).comment?.text == "Sharp", "\(answer.text)")
        answer = await f.mark(0, ["comment": .string(String(repeating: "a", count: 301))])
        #expect(answer.isError && f.frame(0).comment?.text == "Sharp")
        answer = await f.mark(0, ["comment": .string(String(repeating: "a", count: 300))])
        #expect(!answer.isError && f.frame(0).comment?.text.count == 300)
        // Counted as `maxLength` counts: one letter under 300 accents is too long.
        answer = await f.mark(0, ["comment": .string("a" + String(repeating: "\u{301}", count: 300))])
        #expect(answer.isError && f.frame(0).comment?.text.count == 300)
    }

    @Test func aReasonNobodyCanSeeIsNone() async throws {
        let f = try await AgentFixture(photos: 1)
        try await f.start()
        let answer = await f.mark(0, ["flag": "pick", "comment": "\u{200b}\u{2060}"])
        #expect(f.frame(0).flag == nil && f.frame(0).comment == nil, "\(answer.text)")
    }

    // MARK: - Films

    private func films(_ f: AgentFixture) -> [String] {
        f.model.filmStripItems.map(\.id).filter { $0.hasPrefix("stock:") && $0 != "stock:\(f.model.defaultFrameEdit().settings.stockID)" }
    }

    @discardableResult private func apply(_ f: AgentFixture, _ i: Int, _ film: JSONValue, exposure: Double? = nil) async -> AgentAnswer {
        var photo: [String: JSONValue] = ["id": .string(f.id(i)), "film": film]
        if let exposure { photo["exposure"] = .number(exposure) }
        return await f.call("apply_film", ["photos": [.object(photo)]])
    }

    @Test(arguments: EditedBefore.allCases) func aPhotoEditedBeforeKeepsItsLook(_ how: EditedBefore) async throws {
        let f = try await AgentFixture(photos: 1)
        let i = try #require(f.model.frames.firstIndex { $0.id == f.ids[0] })
        let defaults = f.model.defaultFrameEdit()
        var brighter = defaults
        brighter.settings.exposureEV = 1
        var history = EditHistory(baseline: defaults, label: "Import")
        switch how {
        case .cropOnly:
            var cropped = defaults
            cropped.crop = FrameCrop(rect: .init(centerX: 0.25, centerY: 0.5, width: 0.5, height: 1))
            f.model.frames[i].edit = cropped
        case .undone:
            history.record(brighter, label: "Exposure")
            history.undo()
            f.model.frames[i].edit = defaults
            f.model.frames[i].history = history
        case .reset:
            history.record(brighter, label: "Exposure")
            history.record(defaults, label: "Reset Settings")
            f.model.frames[i].edit = defaults
            f.model.frames[i].history = history
        case .film:
            f.library.select([f.ids[0]], focus: f.ids[0])
            f.library.adjustExposure(by: 1.0 / 3)
        }
        let mine = f.frame(0)
        let targetStock = String(films(f)[0].dropFirst("stock:".count))
        try await f.start()
        let answer = await apply(f, 0, .string(films(f)[0]), exposure: 0.5)
        #expect(!answer.isError, "\(answer.text)")
        var expected = (mine.edit ?? defaults).applyingStock(targetStock)
        expected.settings.exposureEV = 0.5
        #expect(f.frame(0).edit == expected)
        let restored = await apply(f, 0, .null)
        #expect(!restored.isError, "\(restored.text)")
        #expect(f.frame(0).edit == mine.edit && f.frame(0).history == mine.history)
    }

    @Test func ownFilmCanBeChangedAndTakenAway() async throws {
        let f = try await AgentFixture(photos: 1)
        let choices = films(f)
        try await f.start()
        var answer = await apply(f, 0, .string(choices[0]), exposure: 1)
        #expect(!answer.isError, "\(answer.text)")
        #expect("stock:" + (f.frame(0).edit?.settings.stockID ?? "") == choices[0] && f.frame(0).edit?.settings.exposureEV == 1)
        #expect(f.frame(0).history?.steps.last?.label.hasPrefix("Agent: ") == true)
        answer = await apply(f, 0, .string(choices[1]))
        var expected = f.model.defaultFrameEdit().applyingStock(String(choices[1].dropFirst("stock:".count)))
        #expect(!answer.isError && f.frame(0).edit == expected)
        #expect(f.frame(0).history?.steps.last?.label.hasPrefix("Agent: ") == true)
        expected.settings.exposureEV = -4
        await apply(f, 0, .string(choices[1]), exposure: -4)
        #expect(f.frame(0).edit == expected)
        answer = await apply(f, 0, .null)
        #expect(!answer.isError && f.frame(0).edit == nil && f.frame(0).history == nil)
        #expect(f.agent.changedCount == 0)
        await f.call("finish_session")
        #expect(f.agentRolls.isEmpty)
    }

    @Test func theDefaultFilmChosenOnPurposeIsAChoice() async throws {
        let f = try await AgentFixture(photos: 1)
        let defaults = f.model.defaultFrameEdit()
        try await f.start()
        let answer = await apply(f, 0, .string("stock:\(defaults.settings.stockID)"))
        #expect(!answer.isError && f.frame(0).edit == defaults)
        #expect(f.frame(0).history?.steps.map { $0.label.hasPrefix("Agent: ") } == [true])
        await f.call("finish_session")
        #expect(f.agentRolls.first?.frameIDs == [f.ids[0]])
        // Closed after finishing until the user allows it again.
        let closed = await apply(f, 0, .null)
        #expect(closed.isError)
        f.library.setAgentMayEdit(true, for: [f.ids[0]])
        try await f.start()
        #expect(await apply(f, 0, .null).isError == false)
        #expect(f.frame(0).edit == defaults)
    }

    @Test func recipesAndMissingAddons() async throws {
        let f = try await AgentFixture(photos: 2)
        let stock = String(films(f)[0].dropFirst("stock:".count))
        let good = DarkroomRecipe(id: "good", name: "Good", stockID: stock, seed: 7)
        let bad = DarkroomRecipe(id: "bad", name: "Bad", stockID: "not_installed", seed: 7)
        f.model.loadedRecipes = [LoadedRecipe(recipe: good, source: .builtIn), LoadedRecipe(recipe: bad, source: .builtIn)]
        try await f.start()
        let answer = await f.call("apply_film", ["photos": [
            ["id": .string(f.id(0)), "film": "recipe:good"], ["id": .string(f.id(1)), "film": "recipe:bad"],
        ]])
        #expect(!answer.isError && answer.text.hasPrefix("1 of 2"), "\(answer.text)")
        #expect(answer.text.contains("needs stock 'not_installed'") && answer.text.contains("Good"))
        #expect(f.frame(0).edit == f.model.defaultFrameEdit().applyingRecipe(good) && f.frame(1).edit == nil)
        #expect(await apply(f, 1, "stock:none_such").isError && f.frame(1).edit == nil)
    }

    @Test func theOpenPhotoGetsTheAgentsFilm() async throws {
        let f = try await AgentFixture(photos: 1)
        f.library.openInDarkroom(f.ids[0])
        try await f.app.wait("the photo") { !f.model.isLoadingFrame && f.model.activeFrameID == f.ids[0] }
        let film = "stock:\(f.model.defaultFrameEdit().settings.stockID)"
        try await f.start()
        #expect(f.library.tab == .lightTable)
        #expect(await apply(f, 0, .string(film), exposure: 1).isError == false)
        let edit = f.frame(0).edit
        await f.call("finish_session")
        f.library.openInDarkroom(f.ids[0])
        try await f.app.wait("the photo again") { !f.model.isLoadingFrame && f.model.activeFrameID == f.ids[0] }
        #expect(f.model.exposureEV == 1)
        f.model.saveCatalogNow()
        #expect(f.frame(0).edit == edit)
    }

    // MARK: - Calls

    @Test func aCallIsOneUndoStepAndUndoRestoresWhatWas() async throws {
        let f = try await AgentFixture()
        f.library.select([f.ids[2]], focus: f.ids[2])
        f.library.setRating(5)
        let idx2 = try #require(f.library.index(of: f.ids[2]))
        f.model.frames[idx2].agentMayEdit = false
        let before = f.model.frames.map { [$0.flag as AnyHashable?, $0.rating, $0.comment?.text, $0.edit == nil, $0.history == nil] }
        let film = films(f)[0]
        try await f.start()
        var answer = await f.call("set_marks", ["photos": [
            ["id": .string(f.id(0)), "flag": "pick", "comment": "Sharp"],
            ["id": .string(f.id(1)), "stars": 2],
            ["id": .string(f.id(2)), "stars": 1],
            ["id": "00000000", "stars": 1],
        ]])
        #expect(!answer.isError && answer.text.hasPrefix("2 of 4"), "\(answer.text)")
        #expect(answer.text.contains("\(f.id(0)) \"p0.tif\": picked, comment") && answer.text.contains("\(f.id(1)) \"p1.tif\": 2 stars"))
        #expect(answer.text.contains("\(f.id(2)) \"p2.tif\": REFUSED: not open to agents") && answer.text.contains("\"00000000\": REFUSED: no photo"))
        answer = await f.call("apply_film", ["photos": [
            ["id": .string(f.id(0)), "film": .string(film)], ["id": .string(f.id(1)), "film": .string(film)],
        ]])
        await f.call("finish_session")
        let after = f.model.frames.map(\.edit)

        // The roll, the films, the marks.
        f.library.undo()
        #expect(f.agentRolls.isEmpty)
        f.library.undo()
        #expect(f.frame(0).edit == nil && f.frame(1).edit == nil && f.frame(0).flag == .pick)
        f.library.undo()
        #expect(f.model.frames.map { [$0.flag as AnyHashable?, $0.rating, $0.comment?.text, $0.edit == nil, $0.history == nil] } == before)
        f.library.redo()
        f.library.redo()
        #expect(f.frame(0).flag == .pick && f.frame(1).rating == 2 && f.frame(2).rating == 5)
        #expect(f.model.frames.map(\.edit) == after)
    }

    @Test(arguments: BadCall.allCases) func aMistakeInACallChangesNothing(_ bad: BadCall) async throws {
        let f = try await AgentFixture(photos: 2)
        try await f.start()
        // The first photo is fine; the mistake is in the second.
        let first: JSONValue = ["id": .string(f.id(0)), "stars": 3]
        let film: JSONValue = ["id": .string(f.id(0)), "film": .string(films(f)[0])]
        let second = JSONValue.string(f.id(1))
        func marks(_ item: [String: JSONValue]) -> (String, [String: JSONValue]) {
            ("set_marks", ["photos": [first, .object(["id": second].merging(item) { _, new in new })]])
        }
        func looks(_ item: [String: JSONValue]) -> (String, [String: JSONValue]) {
            ("apply_film", ["photos": [film, .object(["id": second].merging(item) { _, new in new })]])
        }
        let call: (String, [String: JSONValue]) = switch bad {
        case .flagWord: marks(["flag": "maybe"])
        case .starsRange: marks(["stars": 6])
        case .starsType: marks(["stars": "3"])
        case .starsFraction: marks(["stars": 2.5])
        case .commentType: marks(["comment": 3])
        case .commentLong: marks(["comment": .string(String(repeating: "a", count: 301))])
        case .nothing: marks([:])
        case .unknownArgument: marks(["stars": 1, "rating": 1])
        case .unknownNull: marks(["stars": 1, "colour": .null])
        case .noID: ("set_marks", ["photos": [first, ["stars": 1]]])
        case .idType: ("set_marks", ["photos": [first, ["id": 12345678, "stars": 1]]])
        case .sameTwice: ("set_marks", ["photos": [first, ["id": .string(f.ids[0].uuidString.lowercased()), "stars": 1]]])
        case .empty: ("set_marks", ["photos": []])
        case .tooMany: ("set_marks", ["photos": .array(Array(repeating: first, count: 201))])
        case .notAList: ("set_marks", ["photos": first])
        case .extraTop: ("set_marks", ["photos": [first], "all": true])
        case .filmAndExposureMissing: looks([:])
        case .filmNullWithExposure: looks(["film": .null, "exposure": 1])
        case .exposureRange: looks(["film": .string(films(f)[0]), "exposure": 4.5])
        case .exposureType: looks(["film": .string(films(f)[0]), "exposure": "1"])
        }
        let answer = await f.call(call.0, call.1)
        #expect(answer.isError && !answer.text.isEmpty, "\(answer.text)")
        #expect(f.model.frames.allSatisfy { $0.flag == nil && $0.rating == 0 && $0.comment == nil && $0.edit == nil })
        #expect(f.library.undoLabel == nil && f.agent.changedCount == 0 && f.model.isLocked)
    }

    @Test func idsAreReadInAnyCaseButNotShortened() async throws {
        let f = try await AgentFixture(photos: 1)
        try await f.start()
        for id in [String(f.id(0).prefix(7)), "", "ZZZZZZZZ"] {
            let answer = await f.call("set_marks", ["photos": [["id": .string(id), "stars": 1]]])
            #expect(answer.isError && f.frame(0).rating == 0, "\(answer.text)")
        }
        let answer = await f.call("set_marks", ["photos": [["id": .string(f.id(0).lowercased()), "stars": 1]]])
        #expect(!answer.isError && f.frame(0).rating == 1)
    }

    // MARK: - Permission rules and apply_film on photo's own look

    @Test func disallowedPhotosRefuseEveryKindIncludingClears() async throws {
        let f = try await AgentFixture(photos: 2, allow: false)
        let idx0 = try #require(f.library.index(of: f.ids[0]))
        f.model.frames[idx0].agentMayEdit = true
        let stock = films(f)[0]
        let stockID = String(stock.dropFirst("stock:".count))
        let recipe = DarkroomRecipe(id: "r", name: "R", stockID: stockID, seed: 3)
        f.model.loadedRecipes = [LoadedRecipe(recipe: recipe, source: .builtIn)]
        try await f.start()
        let expected = "not open to agents; the user can allow it in the Light Table"
        let calls: [(String, [String: JSONValue])] = [
            ("set_marks", ["photos": [["id": .string(f.id(1)), "flag": "pick", "comment": "Why"]]]),
            ("set_marks", ["photos": [["id": .string(f.id(1)), "flag": "none"]]]),
            ("set_marks", ["photos": [["id": .string(f.id(1)), "stars": 3]]]),
            ("set_marks", ["photos": [["id": .string(f.id(1)), "stars": 0]]]),
            ("set_marks", ["photos": [["id": .string(f.id(1)), "comment": "Note"]]]),
            ("set_marks", ["photos": [["id": .string(f.id(1)), "comment": ""]]]),
            ("apply_film", ["photos": [["id": .string(f.id(1)), "film": .string(stock)]]]),
            ("apply_film", ["photos": [["id": .string(f.id(1)), "film": "recipe:r"]]]),
            ("apply_film", ["photos": [["id": .string(f.id(1)), "film": .null]]]),
            ("apply_film", ["photos": [["id": .string(f.id(1)), "exposure": 1]]]),
        ]
        for (tool, args) in calls {
            let answer = await f.call(tool, args)
            #expect(answer.isError && answer.text.contains(expected), "\(tool) \(args): \(answer.text)")
        }
        #expect(f.frame(1).flag == nil && f.frame(1).rating == 0 && f.frame(1).comment == nil && f.frame(1).edit == nil)
    }

    @Test func flagWithUserCommentKeepsCommentAndAsksForReason() async throws {
        let f = try await AgentFixture(photos: 1)
        f.library.setComments([f.ids[0]: "Keep this note"], by: .user)
        let original = f.frame(0).comment
        try await f.start()
        var answer = await f.mark(0, ["flag": "pick"])
        #expect(!answer.isError && answer.text.contains("final message"), "\(answer.text)")
        #expect(f.frame(0).flag == .pick && f.frame(0).comment == original)

        answer = await f.mark(0, ["flag": "reject", "comment": "Agent note"])
        #expect(!answer.isError && answer.text.contains("REFUSED: comment (written by the user)"), "\(answer.text)")
        #expect(answer.text.contains("final message"), "\(answer.text)")
        #expect(f.frame(0).flag == .reject && f.frame(0).comment == original)

        answer = await f.mark(0, ["comment": ""])
        #expect(answer.isError && answer.text.contains("comment (written by the user)"), "\(answer.text)")
        #expect(f.frame(0).comment == original)
    }

    @Test func applyFilmPreservesUserLookAndExposureBuildsOnCurrent() async throws {
        let f = try await AgentFixture(photos: 1)
        let choices = films(f)
        let stockA = String(choices[0].dropFirst("stock:".count))
        let stockB = String(choices[1].dropFirst("stock:".count))
        let idx = try #require(f.library.index(of: f.ids[0]))
        var start = f.model.defaultFrameEdit()
        start.crop = FrameCrop(quarterTurns: 1, rect: .init(centerX: 0.4, centerY: 0.5, width: 0.6, height: 0.8))
        start.settings.whiteBalanceKelvin = 4200
        start.settings.whiteBalanceDuv = 0.01
        start.settings.exposureEV = 0.75
        start.decodeMode = .autoWB
        start.highlightMode = .clip
        var userHistory = EditHistory(baseline: f.model.defaultFrameEdit(), label: "Import")
        userHistory.record(start, label: "User look")
        f.model.frames[idx].edit = start
        f.model.frames[idx].history = userHistory
        let recipe = DarkroomRecipe(id: "rec", name: "Rec", stockID: stockA, exposureEV: -0.5, whiteBalanceKelvin: 6000)
        f.model.loadedRecipes = [LoadedRecipe(recipe: recipe, source: .builtIn)]

        try await f.start()
        // 1. Stock change preserves crop, WB, exposure, decode/highlight mode.
        var answer = await apply(f, 0, .string(choices[0]))
        #expect(!answer.isError, "\(answer.text)")
        #expect(f.frame(0).edit == start.applyingStock(stockA))

        // 2. Exposure alone builds on the CURRENT look (stockA), not start.
        answer = await f.call("apply_film", ["photos": [["id": .string(f.id(0)), "exposure": 1.25]]])
        #expect(!answer.isError, "\(answer.text)")
        var withExposure = start.applyingStock(stockA)
        withExposure.settings.exposureEV = 1.25
        #expect(f.frame(0).edit == withExposure)
        #expect(f.frame(0).history?.steps.last?.label == "Agent: Exposure +1.25 EV")

        // 3. Second film choice starts from session start (nothing left of stockA or +1.25 EV).
        answer = await apply(f, 0, .string(choices[1]))
        #expect(!answer.isError, "\(answer.text)")
        #expect(f.frame(0).edit == start.applyingStock(stockB))

        // 4. Recipe replaces recipe settings while keeping crop, decode, highlight mode, and seed.
        answer = await apply(f, 0, "recipe:rec")
        #expect(!answer.isError, "\(answer.text)")
        #expect(f.frame(0).edit == start.applyingRecipe(recipe))
        #expect(f.frame(0).edit?.crop == start.crop)
        #expect(f.frame(0).edit?.decodeMode == start.decodeMode)
        #expect(f.frame(0).edit?.highlightMode == start.highlightMode)
        #expect(f.frame(0).edit?.settings.seed == start.settings.seed)

        // 5. film: null restores exact look and history from start of session.
        answer = await apply(f, 0, .null)
        #expect(!answer.isError, "\(answer.text)")
        #expect(f.frame(0).edit == start)
        #expect(f.frame(0).history == userHistory)
        #expect(f.agent.changedCount == 0)
    }
}

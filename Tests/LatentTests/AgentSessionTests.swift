import AgentLink
@testable import FilmSimCore
import Foundation
import Testing
@testable import Latent

/// A test app with some photos on the Light Table and agents allowed, and one agent to call with.
@MainActor struct AgentFixture {
    let app: TestApp
    /// In the order of the names.
    let ids: [UUID]
    let client = UUID()
    var model: DarkroomViewModel { app.model }
    var agent: AgentAccess { app.model.agent }
    var library: LibraryModel { app.model.library }

    init(photos count: Int = 3, allow: Bool = true) async throws {
        let launched = try await TestApp()
        app = launched
        let model = launched.model
        model.previewGrainEnabled = false
        // Only one film is built in: two more, known to this app alone.
        var profile = try #require(model.stocks.first)
        for id in ["agent_test_a", "agent_test_b"] {
            profile.id = id
            profile.name = id
            model.loadedStocks.append(LoadedStock(profile: profile, source: .builtIn))
        }
        let names = (0..<count).map { "p\($0).tif" }
        model.importFiles(urls: try names.map { try launched.photo($0, width: 600, height: 40) })
        try await launched.wait("the photos") { model.frames.count == count && model.filesBeingAdded == 0 }
        ids = try names.map { name in try #require(model.frames.first { $0.sourceURL?.lastPathComponent == name }).id }
        if allow {
            for i in model.frames.indices where ids.contains(model.frames[i].id) {
                model.frames[i].agentMayEdit = true
            }
        }
        model.library.setTab(.lightTable)
        model.library.filter = LibraryFilter()
        model.library.refresh()
        model.agent.isAllowed = true
        model.agent.hasOpenDialog = { false }
    }

    func id(_ i: Int) -> String { String(ids[i].uuidString.prefix(8)) }
    func frame(_ i: Int) -> RollFrame { library.frame(ids[i])! }

    @discardableResult func call(_ tool: String, _ arguments: [String: JSONValue] = [:], from other: UUID? = nil) async -> AgentAnswer {
        await agent.call(tool, arguments, from: other ?? client)
    }

    func start() async throws {
        let answer = await call("start_session")
        try #require(!answer.isError, "\(answer.text)")
    }

    /// `set_marks` on one photo.
    @discardableResult func mark(_ i: Int, _ values: [String: JSONValue]) async -> AgentAnswer {
        await call("set_marks", ["photos": [.object(values.merging(["id": .string(id(i))]) { a, _ in a })]])
    }

    /// What is on disk.
    func saved() -> LatentCatalog { CatalogStore(directory: app.catalogDir).loadReadOnly().catalog }
    var agentRolls: [CatalogRoll] { library.rolls.filter { $0.name.hasPrefix("Agent · ") } }
}

/// Holds a call while it runs, until it is opened.
@MainActor final class CallGate {
    private(set) var isWaiting = false
    private var held: CheckedContinuation<Void, Never>?

    func wait() async {
        isWaiting = true
        await withCheckedContinuation { held = $0 }
    }

    func open() {
        held?.resume()
        held = nil
    }
}

extension AgentFixture {
    /// Holds the next calls until the gate is opened.
    func holdCalls() -> CallGate {
        let gate = CallGate()
        agent.beforeRun = { await gate.wait() }
        return gate
    }
}

enum Refusal: CaseIterable {
    case starting, unsaved, dialog, export, batchQuit, develop, crop, adding
}

enum Ending: CaseIterable {
    case finish, stop, clientLeft, idle, notAllowed, quitting
}

@Suite @MainActor struct AgentSessionTests {
    @Test(arguments: Refusal.allCases) func noSessionStarts(_ refusal: Refusal) async throws {
        let f = try await AgentFixture(photos: 1)
        let worker = f.model.worker
        let expected: String
        switch refusal {
        case .starting: f.model.worker = nil; expected = "still starting"
        case .unsaved: return try await readOnlyCatalogRefuses()
        case .dialog: f.agent.hasOpenDialog = { true }; expected = "dialog is open"
        case .export: f.model.exportJob = ExportJob(fileName: "a.tif"); expected = "exporting"
        case .batchQuit: f.model.quitAfterExport = .ifExported; expected = "exporting"
        case .develop: f.model.isDeveloping = true; expected = "developing"
        case .crop:
            f.model.cropSession = CropSession(frameID: f.ids[0], entry: nil, sourceWidth: 600, sourceHeight: 40, fullWidth: 600, fullHeight: 40)
            expected = "cropped"
        case .adding: f.model.filesBeingAdded = 1; expected = "being added"
        }
        let answer = await f.call("start_session")
        #expect(answer.isError && answer.text.contains(expected), "\(answer.text)")
        #expect(!f.model.isLocked)
        f.model.worker = worker
        f.model.exportJob = nil
        f.model.quitAfterExport = nil
        f.model.cropSession = nil
    }

    private func readOnlyCatalogRefuses() async throws {
        let app = try await TestApp { try Data("{\"schemaVersion\": 999}".utf8).write(to: $0.appendingPathComponent("catalog-v2.json")) }
        app.model.agent.isAllowed = true
        app.model.agent.hasOpenDialog = { false }
        try #require(app.model.unsavedReason != nil)
        let answer = await app.model.agent.call("start_session", [:], from: UUID())
        #expect(answer.isError && answer.text.contains("can’t save changes"), "\(answer.text)")
        #expect(!app.model.isLocked)
    }

    @Test func callsNeedASessionAndThePermission() async throws {
        let f = try await AgentFixture(photos: 1)
        for tool in AgentTool.allCases where tool != .startSession {
            let answer = await f.call(tool.rawValue)
            #expect(answer.isError && answer.text.contains("start_session"), "\(tool): \(answer.text)")
        }
        #expect(await f.call("delete_everything").isError)
        f.agent.isAllowed = false
        let refused = await f.call("start_session")
        #expect(refused.isError && refused.text == AgentAccess.notAllowedText)
        #expect(!f.model.isLocked)
    }

    @Test func aSecondAgentIsRefusedAndDoesNotKeepTheFirstOneAlive() async throws {
        let f = try await AgentFixture(photos: 1)
        f.agent.idleLimit = .milliseconds(400)
        try await f.start()
        #expect(await f.call("start_session").isError)
        let other = UUID()
        let refused = await f.call("start_session", from: other)
        #expect(refused.isError && refused.text.contains("Another agent"))
        #expect(await f.call("set_marks", ["photos": [["id": .string(f.id(0)), "stars": 1]]], from: other).text == "Another agent is using Latent.")
        #expect(f.frame(0).rating == 0)
        f.agent.clientLeft(other)
        #expect(f.model.isLocked)
        // It keeps calling, and the first one's time runs out all the same.
        let end = Date().addingTimeInterval(20)
        while f.model.isLocked, Date() < end {
            await f.call("list_films", from: other)
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(!f.model.isLocked)
        #expect(await f.call("start_session", from: other).isError == false)
    }

    @Test(arguments: Ending.allCases) func howeverItEndsTheWorkStaysSavedInARoll(_ ending: Ending) async throws {
        let f = try await AgentFixture()
        if ending == .idle { f.agent.idleLimit = .milliseconds(300) }
        try await f.start()
        await f.mark(0, ["flag": "pick", "comment": "Sharp"])
        await f.mark(1, ["stars": 3])
        // Taken back again: not a change.
        await f.mark(2, ["stars": 2])
        await f.mark(2, ["stars": 0])
        #expect(f.agent.changedCount == 2)
        switch ending {
        case .finish:
            let answer = await f.call("finish_session")
            #expect(!answer.isError && answer.text.contains("2 photos"), "\(answer.text)")
        case .stop: f.agent.stop()
        case .clientLeft: f.agent.clientLeft(f.client)
        case .idle: try await f.app.wait("the session to idle out", seconds: 20) { !f.model.isLocked }
        case .notAllowed: f.agent.isAllowed = false
        case .quitting: #expect(f.model.shouldTerminate(quitUnsaved: { _ in false }) == .terminateNow)
        }
        #expect(!f.model.isLocked)
        #expect(f.frame(0).flag == .pick && f.frame(0).comment == PhotoComment("Sharp", by: .agent))
        #expect(f.frame(1).rating == 3)
        let roll = try #require(f.agentRolls.first)
        #expect(f.agentRolls.count == 1 && Set(roll.frameIDs) == Set(f.ids[0...1]))
        let saved = f.saved()
        #expect(saved.rolls == f.library.rolls)
        #expect(saved.frames.first { $0.id == f.ids[0] }?.flag == .pick)
        #expect(f.library.source == .roll(roll.id) && Set(f.library.ids) == Set(f.ids[0...1]))
        let note = try #require(f.library.message?.text)
        #expect(note.contains("The agent changed 2 photos."))
        // All allowed photos (including untouched photo 2) are closed and saved, with no undo step to reopen them.
        #expect(f.ids.allSatisfy { f.library.frame($0)?.agentMayEdit == false })
        #expect(saved.frames.allSatisfy { ($0.agentMayEdit ?? false) == false })
        if ending == .notAllowed || ending == .quitting {
            #expect(f.library.message?.action == nil)
        } else {
            #expect(f.library.message?.action == .allowAgain(f.ids))
        }
        while f.library.undoLabel != nil { f.library.undo() }
        #expect(f.ids.allSatisfy { f.library.frame($0)?.agentMayEdit == false })

        let later = await f.call("set_marks", ["photos": [["id": .string(f.id(2)), "stars": 1]]])
        #expect(later.isError && f.frame(2).rating == 0)
        switch ending {
        case .stop: #expect(later.text.contains("The user stopped"))
        case .idle: #expect(later.text.contains("5 minutes"))
        case .notAllowed: #expect(later.text == AgentAccess.notAllowedText)
        default: #expect(later.text.contains("There is no session"))
        }
    }

    @Test func noChangesNoRoll() async throws {
        let f = try await AgentFixture(photos: 1)
        let rolls = f.library.rolls
        try await f.start()
        let answer = await f.call("finish_session")
        #expect(answer.text == "No photo was changed.")
        #expect(f.library.rolls == rolls && f.library.undoLabel == nil)
        #expect(f.frame(0).agentMayEdit == true)
        #expect(f.library.message?.action == nil)
    }

    @Test func noAllowedPhotosRefusesStartAndDoesNotLock() async throws {
        let expected = "No photo is open to agents. Ask the user to select photos in the Light Table and turn on “Allow agent edits”."
        let empty = try await AgentFixture(photos: 0, allow: false)
        let emptyAnswer = await empty.call("start_session")
        #expect(emptyAnswer.isError && emptyAnswer.text == expected)
        #expect(!empty.model.isLocked)

        let closed = try await AgentFixture(photos: 2, allow: false)
        let closedAnswer = await closed.call("start_session")
        #expect(closedAnswer.isError && closedAnswer.text == expected)
        #expect(!closed.model.isLocked)
    }

    @Test func revertedChangesLeaveAllowedPhotosOpen() async throws {
        let f = try await AgentFixture(photos: 2)
        try await f.start()
        await f.mark(0, ["stars": 2])
        await f.mark(0, ["stars": 0])
        await f.call("apply_film", ["photos": [["id": .string(f.id(1)), "exposure": 1]]])
        await f.call("apply_film", ["photos": [["id": .string(f.id(1)), "film": .null]]])
        #expect(f.agent.changedCount == 0)
        let answer = await f.call("finish_session")
        #expect(answer.text == "No photo was changed.")
        #expect(f.ids.allSatisfy { f.library.frame($0)?.agentMayEdit == true })
        #expect(f.agentRolls.isEmpty && f.library.message?.action == nil)
    }

    @Test func allowAgainReopensSurvivingAllowedPhotosAndRespectsLockAndSetting() async throws {
        let f = try await AgentFixture(photos: 3, allow: false)
        for i in [0, 1] {
            let idx = try #require(f.library.index(of: f.ids[i]))
            f.model.frames[idx].agentMayEdit = true
        }
        try await f.start()
        await f.mark(0, ["stars": 3])
        await f.call("finish_session")
        #expect(f.ids.allSatisfy { f.library.frame($0)?.agentMayEdit == false })
        #expect(f.library.message?.action == .allowAgain([f.ids[0], f.ids[1]]))

        // Refused when agents are turned off.
        f.agent.isAllowed = false
        f.library.allowAgain([f.ids[0], f.ids[1]])
        #expect(f.ids.allSatisfy { f.library.frame($0)?.agentMayEdit == false })
        f.agent.isAllowed = true

        // Refused while locked by another session.
        let idx2 = try #require(f.library.index(of: f.ids[2]))
        f.model.frames[idx2].agentMayEdit = true
        try await f.start()
        f.library.allowAgain([f.ids[0], f.ids[1]])
        #expect(f.frame(0).agentMayEdit == false && f.frame(1).agentMayEdit == false)
        await f.call("finish_session")
        // That session changed nothing, so photo 2 stays open.
        #expect(f.frame(2).agentMayEdit == true)
        f.model.frames[idx2].agentMayEdit = false

        // Restores both surviving allowed photos as one undo step.
        f.library.allowAgain([f.ids[0], f.ids[1]])
        #expect(f.frame(0).agentMayEdit == true && f.frame(1).agentMayEdit == true && f.frame(2).agentMayEdit == false)
        #expect(f.library.undoLabel == "Allowed agent edits · 2 photos")
        #expect(f.library.message?.canUndo == true)

        // Skips deleted photos and dismisses the Allow Again message when <= 1 photo remains.
        f.library.closeAllAgentPermissions()
        f.library.forget([f.ids[1]])
        f.library.show("The agent changed 1 photo.", allowAgain: [f.ids[0], f.ids[1]])
        f.library.allowAgain([f.ids[0], f.ids[1]])
        #expect(f.library.frame(f.ids[0])?.agentMayEdit == true)
        #expect(f.library.message == nil)

        // Dismisses stale Allow Again message when 2 survive but only 1 still needed re-allowing.
        f.library.closeAllAgentPermissions()
        f.library.setAgentMayEdit(true, for: [f.ids[0]])
        f.library.show("The agent changed 2 photos.", allowAgain: [f.ids[0], f.ids[2]])
        f.library.allowAgain([f.ids[0], f.ids[2]])
        #expect(f.library.frame(f.ids[0])?.agentMayEdit == true && f.library.frame(f.ids[2])?.agentMayEdit == true)
        #expect(f.library.message == nil)
    }

    @Test func aRunningCallIsNotIdle() async throws {
        let f = try await AgentFixture(photos: 1)
        f.agent.idleLimit = .milliseconds(200)
        try await f.start()
        let gate = f.holdCalls()
        let call = Task { await f.mark(0, ["stars": 1]) }
        try await f.app.wait("the call") { gate.isWaiting }
        try await Task.sleep(for: .milliseconds(600))
        #expect(f.model.isLocked)
        gate.open()
        #expect(await call.value.isError == false)
        try await f.app.wait("the session to idle out", seconds: 20) { !f.model.isLocked }
        #expect(f.frame(0).rating == 1)
    }

    @Test(arguments: [Ending.stop, .clientLeft, .notAllowed]) func anEndAnswersTheRunningCallAtOnceAndDropsIt(_ ending: Ending) async throws {
        let f = try await AgentFixture(photos: 1)
        try await f.start()
        let gate = f.holdCalls()
        let call = Task { await f.mark(0, ["stars": 1]) }
        try await f.app.wait("the call") { gate.isWaiting }
        switch ending {
        case .stop: f.agent.stop()
        case .clientLeft: f.agent.clientLeft(f.client)
        default: f.agent.isAllowed = false
        }
        // The gate is still shut.
        let answer = await call.value
        #expect(answer.isError)
        if ending == .stop { #expect(answer.text.contains("The user stopped")) }
        gate.open()
        try await Task.sleep(for: .milliseconds(50))
        #expect(f.frame(0).rating == 0 && !f.model.isLocked && f.agentRolls.isEmpty)
    }

    @Test func aCallThatTakesTooLongIsAnsweredAndGoesOn() async throws {
        let f = try await AgentFixture(photos: 1)
        try await f.start()
        f.agent.callLimit = .milliseconds(100)
        let gate = f.holdCalls()
        let answer = await f.mark(0, ["stars": 1])
        #expect(answer.isError && answer.text.contains("still working"), "\(answer.text)")
        #expect(f.model.isLocked)
        gate.open()
        try await f.app.wait("the work") { f.frame(0).rating == 1 }
    }

    @Test func rollNamesAreNumberedAndTheLightTableShowsTheRoll() async throws {
        let day = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 12)))
        #expect(AgentAccess.rollName(on: day, taken: []) == "Agent · 24 Dec")
        #expect(AgentAccess.rollName(on: day, taken: ["Agent · 24 Dec"]) == "Agent · 24 Dec (2)")
        #expect(AgentAccess.rollName(on: day, taken: ["Agent · 24 Dec", "Agent · 24 Dec (2)"]) == "Agent · 24 Dec (3)")

        let f = try await AgentFixture()
        for i in 0..<3 {
            f.library.setAgentMayEdit(true, for: [f.ids[i]])
            try await f.start()
            await f.mark(i, ["stars": 1])
            await f.call("finish_session")
            let roll = try #require(f.agentRolls.last)
            #expect(roll.frameIDs == [f.ids[i]] && f.library.source == .roll(roll.id) && f.library.ids == [f.ids[i]])
            #expect(f.library.tab == .lightTable && !f.library.isLoupeOpen)
        }
        let names = f.agentRolls.map(\.name)
        #expect(names.count == 3 && names[1] == names[0] + " (2)" && names[2] == names[0] + " (3)")
    }

    private struct State: Equatable {
        var names: [String]
        var files: [CatalogFileRef?]
        var flags: [PhotoFlag?]
        var stars: [Int]
        var comments: [PhotoComment?]
        var edits: [CatalogFrameEdit?]
        var histories: [EditHistory?]
        var rolls: [CatalogRoll]
    }

    private func state(_ model: DarkroomViewModel) -> State {
        State(
            names: model.frames.map(\.name), files: model.frames.map(\.fileRef), flags: model.frames.map(\.flag),
            stars: model.frames.map(\.rating), comments: model.frames.map(\.comment), edits: model.frames.map(\.edit),
            histories: model.frames.map(\.history), rolls: model.library.rolls
        )
    }

    @Test func nothingTheUserCanDoChangesAnythingWhileLocked() async throws {
        let f = try await AgentFixture()
        let library = f.library, model = f.model
        // Something to undo, to redo, to paste and to remove.
        library.select(Set(f.ids), focus: f.ids[0])
        library.setRating(2)
        library.setFlag(.pick)
        library.undo()
        library.adjustExposure(by: 1.0 / 3)
        library.addRoll(named: "Mine", with: [f.ids[0]])
        library.select(Set(f.ids), focus: f.ids[0])
        model.copySettings(from: f.ids[0])
        let addon = f.app.dir.appendingPathComponent("mine.latentrecipe")
        try Data("{}".utf8).write(to: addon)
        let extra = try f.app.photo("extra.tif", width: 600, height: 40)

        try await f.start()
        let before = state(model)
        let roll = try #require(library.rolls.first)
        let film = try #require(model.filmStripItems.first { $0.id != "stock:liminal_640t" })
        library.setFlag(.reject)
        library.setRating(5)
        library.applyFilm(film)
        library.adjustExposure(by: 1)
        library.pasteLook()
        library.pasteLook(withoutExposure: true)
        library.resetLook()
        library.undo()
        library.redo()
        library.addRoll(named: "Another", with: f.ids)
        library.moveRolls(from: [0], to: 0)
        library.add([f.ids[1]], to: roll.id)
        library.deleteRoll(roll)
        library.forget([f.ids[0]])
        library.allowAgain(f.ids)
        library.typeComment("typed", for: f.ids[0])
        library.commitComment()
        library.applyImportedMarks([f.ids[1]: PhotoMarks(flag: .reject, rating: 4)])
        library.openInDarkroom(f.ids[1])
        library.setTab(.darkroom)
        model.undo()
        model.redo()
        model.jumpToHistoryStep(0)
        model.pasteSettings(to: f.ids[1])
        model.resetSettings(for: f.ids[0])
        model.applyRecipe(DarkroomRecipe(id: "x", name: "X", stockID: "liminal_640t", seed: 1))
        model.saveRecipe(to: f.app.dir.appendingPathComponent("new.latentrecipe"))
        model.removeUserAddon(at: addon)
        model.importAddons(urls: [addon])
        model.importFiles(urls: [extra])
        model.importFiles(urls: [extra], fromFinder: true)
        model.loadSyntheticChart()
        model.relink(f.ids[0], to: extra)
        model.mergeBracketFiles(urls: [extra, extra])
        try await Task.sleep(for: .milliseconds(100))
        #expect(state(model) == before)
        #expect(library.tab == .lightTable)
        #expect(FileManager.default.fileExists(atPath: addon.path))
        #expect(!FileManager.default.fileExists(atPath: f.app.dir.appendingPathComponent("new.latentrecipe").path))
        #expect(f.agent.notice != nil && f.agent.changedCount == 0)
    }

    @Test func aCommentBeingTypedWhenTheSessionStartsIsTheUsers() async throws {
        let f = try await AgentFixture(photos: 1)
        f.library.typeComment("Mine", for: f.ids[0])
        try await f.start()
        #expect(f.frame(0).comment == PhotoComment("Mine", by: .user))
        let answer = await f.mark(0, ["comment": "Theirs"])
        #expect(answer.isError)
        #expect(f.frame(0).comment == PhotoComment("Mine", by: .user))
    }
}

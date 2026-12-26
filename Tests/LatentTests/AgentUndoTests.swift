import AgentLink
@testable import FilmSimCore
import Foundation
import Testing
@testable import Latent

@Suite @MainActor struct AgentUndoTests {
    private func testFilmID(_ fixture: AgentFixture, index: Int = 0) -> String {
        let choices = fixture.model.filmStripItems.map(\.id).filter {
            $0.hasPrefix("stock:") && $0 != "stock:\(fixture.model.defaultFrameEdit().settings.stockID)"
        }
        return choices[index]
    }

    private func stockID(from filmID: String) -> String {
        String(filmID.dropFirst("stock:".count))
    }

    @discardableResult
    private func apply(_ f: AgentFixture, _ i: Int, _ film: JSONValue, exposure: Double? = nil) async -> AgentAnswer {
        var photo: [String: JSONValue] = ["id": .string(f.id(i)), "film": film]
        if let exposure { photo["exposure"] = .number(exposure) }
        return await f.call("apply_film", ["photos": [.object(photo)]])
    }

    // MARK: - Section 4 merge table

    @Test func unchangedMarksAndLookRestoreToBefore() async throws {
        let f = try await AgentFixture(photos: 2)
        let filmA = testFilmID(f, index: 0)
        let stockA = stockID(from: filmA)

        // Photo 0: unedited before agent.
        // Photo 1: user marks + user edit before agent.
        let idx1 = try #require(f.library.index(of: f.ids[1]))
        var userEdit = f.model.defaultFrameEdit()
        userEdit.settings.exposureEV = 0.5
        userEdit.settings.whiteBalanceKelvin = 4400
        var userHistory = EditHistory(baseline: f.model.defaultFrameEdit(), label: "Import")
        userHistory.record(userEdit, label: "User warm")
        f.model.frames[idx1].edit = userEdit
        f.model.frames[idx1].history = userHistory
        f.model.frames[idx1].flag = .reject
        f.model.frames[idx1].rating = 2
        f.model.frames[idx1].comment = PhotoComment("Agent note v1", by: .agent)

        let orig0 = f.frame(0)
        let orig1 = f.frame(1)

        try await f.start()
        try #require(!(await f.mark(0, ["flag": "pick", "stars": 4, "comment": "Sharp"])).isError)
        try #require(!(await apply(f, 0, .string(filmA), exposure: 1.0)).isError)
        try #require(!(await f.mark(1, ["flag": "pick", "stars": 5, "comment": "Agent note v2"])).isError)
        try #require(!(await apply(f, 1, .string(filmA), exposure: -0.5)).isError)
        await f.call("finish_session")

        #expect(f.frame(0).edit?.settings.stockID == stockA)
        #expect(f.frame(1).edit?.settings.stockID == stockA)

        f.library.select(Set(f.ids), focus: f.ids[0])
        f.library.undoAgentEdits()

        let after0 = f.frame(0)
        #expect(after0.flag == orig0.flag)
        #expect(after0.rating == orig0.rating)
        #expect(after0.comment == orig0.comment)
        #expect(after0.edit == nil)
        #expect(after0.history == nil)
        #expect(after0.agentEdit == nil)
        #expect(!after0.hasUndoableAgentEdit(defaultEdit: f.model.defaultFrameEdit()))

        let after1 = f.frame(1)
        #expect(after1.flag == orig1.flag)
        #expect(after1.rating == orig1.rating)
        #expect(after1.comment == orig1.comment)
        #expect(after1.edit == userEdit)
        #expect(after1.history == userHistory)
        #expect(after1.agentEdit == nil)
        #expect(f.library.message?.text == "Undid agent edits · 2 photos.")
        #expect(f.library.message?.canUndo == true)
    }

    @Test func changedMarksAreKeptAndMessageReportsCount() async throws {
        let f = try await AgentFixture(photos: 3)
        try await f.start()
        for i in 0..<3 {
            try #require(!(await f.mark(i, ["flag": "pick", "stars": 3, "comment": .string("Agent \(i)")])).isError)
        }
        await f.call("finish_session")

        // Photo 0: user changes flag only.
        f.library.select([f.ids[0]], focus: f.ids[0])
        f.library.setFlag(.reject)

        // Photo 1: user changes stars and comment.
        f.library.select([f.ids[1]], focus: f.ids[1])
        f.library.setRating(5)
        f.library.setComments([f.ids[1]: "My comment"], by: .user)

        // Single photo message.
        f.library.select([f.ids[0]], focus: f.ids[0])
        f.library.undoAgentEdits()
        #expect(f.frame(0).flag == .reject)
        #expect(f.frame(0).rating == 0)
        #expect(f.frame(0).comment == nil)
        #expect(f.frame(0).agentEdit == nil)
        #expect(f.library.message?.text == "Undid agent edits · p0.tif. Kept a newer flag, stars or comment.")

        // Multiple photos message (photo 1 kept newer marks, photo 2 restored cleanly).
        f.library.select([f.ids[1], f.ids[2]], focus: f.ids[1])
        f.library.undoAgentEdits()
        #expect(f.frame(1).flag == nil)
        #expect(f.frame(1).rating == 5)
        #expect(f.frame(1).comment == PhotoComment("My comment", by: .user))
        #expect(f.frame(2).flag == nil && f.frame(2).rating == 0 && f.frame(2).comment == nil)
        #expect(f.library.message?.text == "Undid agent edits · 2 photos. 1 kept a newer flag, stars or comment.")
    }

    @Test func changedLookRecordsBeforeLookAsHistoryStepKeepingUserLook() async throws {
        let f = try await AgentFixture(photos: 2)
        let filmA = testFilmID(f, index: 0)
        let filmB = testFilmID(f, index: 1)
        let stockB = stockID(from: filmB)

        // Photo 0: unedited before agent.
        // Photo 1: edited before agent.
        let idx1 = try #require(f.library.index(of: f.ids[1]))
        var userBefore = f.model.defaultFrameEdit()
        userBefore.settings.exposureEV = -0.25
        var histBefore = EditHistory(baseline: f.model.defaultFrameEdit(), label: "Import")
        histBefore.record(userBefore, label: "Before")
        f.model.frames[idx1].edit = userBefore
        f.model.frames[idx1].history = histBefore

        try await f.start()
        try #require(!(await apply(f, 0, .string(filmA), exposure: 1.0)).isError)
        try #require(!(await apply(f, 1, .string(filmA), exposure: 1.0)).isError)
        await f.call("finish_session")

        // User changes both looks after the session.
        let idx0 = try #require(f.library.index(of: f.ids[0]))
        var newer0 = f.frame(0).edit!
        newer0.settings.exposureEV = 2.0
        f.model.frames[idx0].edit = newer0
        f.model.frames[idx0].history?.record(newer0, label: "User brighter 0")

        var newer1 = f.frame(1).edit!.applyingStock(stockB)
        newer1.settings.exposureEV = 1.5
        f.model.frames[idx1].edit = newer1
        f.model.frames[idx1].history?.record(newer1, label: "User look 1")

        f.library.select(Set(f.ids), focus: f.ids[0])
        f.library.undoAgentEdits()

        let after0 = f.frame(0)
        #expect(after0.edit == f.model.defaultFrameEdit())
        #expect(after0.history?.steps.last?.label == "Undo Agent Edits")
        #expect(after0.history?.steps.contains { $0.label == "User brighter 0" } == true)
        #expect(after0.agentEdit == nil)

        let after1 = f.frame(1)
        #expect(after1.edit == userBefore)
        #expect(after1.history?.steps.last?.label == "Undo Agent Edits")
        #expect(after1.history?.steps.contains { $0.label == "User look 1" } == true)
        #expect(after1.agentEdit == nil)
    }

    // MARK: - Multi-round & user edit between rounds

    @Test func twoRoundsThenUndoRestoresPreRound1AndRound2NullRestoresRound1() async throws {
        let f = try await AgentFixture(photos: 1)
        let filmA = testFilmID(f, index: 0)
        let filmB = testFilmID(f, index: 1)

        // User's original look before Round 1.
        let idx = try #require(f.library.index(of: f.ids[0]))
        var originalEdit = f.model.defaultFrameEdit()
        originalEdit.settings.exposureEV = 0.25
        originalEdit.settings.whiteBalanceKelvin = 4800
        var originalHistory = EditHistory(baseline: f.model.defaultFrameEdit(), label: "Import")
        originalHistory.record(originalEdit, label: "User original")
        f.model.frames[idx].edit = originalEdit
        f.model.frames[idx].history = originalHistory

        // Round 1.
        try await f.start()
        try #require(!(await f.mark(0, ["flag": "pick", "comment": "Round 1"])).isError)
        try #require(!(await apply(f, 0, .string(filmA), exposure: 1.0)).isError)
        await f.call("finish_session")

        let round1Frame = f.frame(0)
        #expect(round1Frame.agentEdit?.before.edit == originalEdit)
        #expect(round1Frame.agentEdit?.historyBefore == originalHistory)

        // Allow Again and run Round 2.
        if case let .allowAgain(ids) = f.library.message?.action {
            f.library.allowAgain(ids)
        } else {
            Issue.record("Expected Allow Again message after Round 1")
        }
        try await f.start()
        try #require(!(await apply(f, 0, .string(filmB), exposure: -0.5)).isError)
        // Session.original is Round 1's state, whereas agentEdit.before is pre-Round-1.
        #expect(f.agent.session?.original[f.ids[0]]?.edit == round1Frame.edit)
        #expect(f.frame(0).agentEdit?.before.edit == originalEdit)
        #expect(f.agent.session?.original[f.ids[0]]?.edit != f.frame(0).agentEdit?.before.edit)

        // film: null in Round 2 restores Round 1's result (NOT pre-Round-1).
        try #require(!(await apply(f, 0, .null)).isError)
        #expect(f.frame(0).edit == round1Frame.edit)
        #expect(f.frame(0).history == round1Frame.history)

        // Apply filmB again and finish Round 2.
        try #require(!(await apply(f, 0, .string(filmB), exposure: -0.5)).isError)
        await f.call("finish_session")

        // One Undo Agent Edits returns to the user's original version before Round 1.
        f.library.select([f.ids[0]], focus: f.ids[0])
        f.library.undoAgentEdits()
        #expect(f.frame(0).edit == originalEdit)
        #expect(f.frame(0).history == originalHistory)
        #expect(f.frame(0).flag == nil)
        #expect(f.frame(0).comment == nil)
        #expect(f.frame(0).agentEdit == nil)
    }

    @Test func userChangeBetweenRoundsBecomesTheCopyOfThatKindOnly() async throws {
        let f = try await AgentFixture(photos: 1)
        let filmA = testFilmID(f, index: 0)
        let filmB = testFilmID(f, index: 1)
        f.library.select([f.ids[0]], focus: f.ids[0])
        f.library.adjustExposure(by: 1.0 / 3)
        let mine = f.frame(0)

        try await f.start()
        try #require(!(await f.mark(0, ["flag": "pick", "comment": "R1"])).isError)
        try #require(!(await apply(f, 0, .string(filmA))).isError)
        await f.call("finish_session")

        // User changes stars between Round 1 and Round 2.
        f.library.select([f.ids[0]], focus: f.ids[0])
        f.library.setRating(4)

        f.library.setAgentMayEdit(true, for: [f.ids[0]])
        try await f.start()
        try #require(!(await apply(f, 0, .string(filmB), exposure: 0.75)).isError)
        await f.call("finish_session")

        f.library.undoAgentEdits()
        #expect(f.frame(0).flag == nil)
        #expect(f.frame(0).rating == 4)
        #expect(f.frame(0).comment == nil)
        #expect(f.frame(0).edit == mine.edit)
        #expect(f.frame(0).history == mine.history)
        #expect(f.frame(0).agentEdit == nil)
    }

    // MARK: - Light Table Undo / Redo consistency

    @Test func undoAndRedoOfUndoAgentEditsRestoresAgentVersionAndCopy() async throws {
        let f = try await AgentFixture(photos: 1)
        let filmA = testFilmID(f, index: 0)

        try await f.start()
        try #require(!(await f.mark(0, ["flag": "pick", "stars": 4, "comment": "Agent pick"])).isError)
        try #require(!(await apply(f, 0, .string(filmA), exposure: 0.5)).isError)
        await f.call("finish_session")

        let agentFrame = f.frame(0)
        #expect(agentFrame.agentEdit != nil)

        f.library.select([f.ids[0]], focus: f.ids[0])
        f.library.undoAgentEdits()
        #expect(f.frame(0).edit == nil && f.frame(0).flag == nil && f.frame(0).agentEdit == nil)
        #expect(!f.library.canUndoAgentEdits)

        // ⌘Z brings back the agent's version AND agentEdit.
        f.library.undo()
        #expect(f.frame(0).edit == agentFrame.edit)
        #expect(f.frame(0).history == agentFrame.history)
        #expect(f.frame(0).flag == .pick)
        #expect(f.frame(0).rating == 4)
        #expect(f.frame(0).comment == agentFrame.comment)
        #expect(f.frame(0).agentEdit == agentFrame.agentEdit)
        #expect(f.library.canUndoAgentEdits)

        // ⇧⌘Z redoes Undo Agent Edits.
        f.library.redo()
        #expect(f.frame(0).edit == nil && f.frame(0).flag == nil && f.frame(0).agentEdit == nil)
    }

    @Test func undoAndRedoOfAgentStepsKeepsAgentEditAndFilterInSync() async throws {
        let f = try await AgentFixture(photos: 2)
        let filmA = testFilmID(f, index: 0)

        try await f.start()
        try #require(!(await f.mark(0, ["flag": "pick", "comment": "Good"])).isError)
        try #require(!(await f.call("apply_film", ["photos": [
            ["id": .string(f.id(0)), "film": .string(filmA)],
            ["id": .string(f.id(1)), "film": .string(filmA)],
        ]])).isError)
        await f.call("finish_session")

        let afterAll0 = f.frame(0).agentEdit
        let afterAll1 = f.frame(1).agentEdit
        #expect(afterAll0 != nil && afterAll1 != nil)

        // Check "Edited by agent" filter includes both.
        f.library.filter.agent = .edited
        #expect(Set(f.library.ids) == Set(f.ids))

        // Undo the session roll step (no-op on agentEdit) and switch back to All Photos
        // since finish_session had focused the agent roll.
        f.library.undo()
        f.library.source = .all
        #expect(f.frame(0).agentEdit == afterAll0)

        // Undo apply_film -> photo 1 has no agent edits left; photo 0 still has flag/comment.
        f.library.undo()
        #expect(f.frame(1).agentEdit == nil)
        #expect(!f.frame(1).hasUndoableAgentEdit)
        #expect(f.frame(0).agentEdit != nil)
        #expect(f.library.ids == [f.ids[0]])

        // Undo set_marks -> photo 0 has agentEdit == nil too; filter excludes both.
        f.library.undo()
        #expect(f.frame(0).agentEdit == nil)
        #expect(!f.frame(0).hasUndoableAgentEdit)
        #expect(f.library.ids.isEmpty)
        #expect(!f.library.hasAnyAgentEdit)

        // ⇧⌘Z twice brings both agentEdit records back.
        f.library.redo()
        #expect(f.frame(0).agentEdit != nil)
        #expect(f.library.ids == [f.ids[0]])
        f.library.redo()
        #expect(f.frame(0).agentEdit == afterAll0)
        #expect(f.frame(1).agentEdit == afterAll1)
        #expect(Set(f.library.ids) == Set(f.ids))
    }

    @Test func undoOfAgentLookSkipsConflictingPhotoWithoutTouchingItsAgentEdit() async throws {
        let f = try await AgentFixture(photos: 2)
        let filmA = testFilmID(f, index: 0)

        try await f.start()
        try #require(!(await f.call("apply_film", ["photos": [
            ["id": .string(f.id(0)), "film": .string(filmA)],
            ["id": .string(f.id(1)), "film": .string(filmA)],
        ]])).isError)
        await f.call("finish_session")

        // Change photo 0 in Darkroom-style history so undoing apply_film skips it.
        let idx0 = try #require(f.library.index(of: f.ids[0]))
        var changed = f.frame(0).edit!
        changed.settings.exposureEV = 1.75
        f.model.frames[idx0].edit = changed
        f.model.frames[idx0].history?.record(changed, label: "Darkroom tweak")
        let keptAgentEdit0 = f.frame(0).agentEdit

        f.library.undo() // roll
        f.library.undo() // apply_film

        #expect(f.frame(0).edit == changed)
        #expect(f.frame(0).agentEdit == keptAgentEdit0)
        #expect(f.frame(1).edit == nil)
        #expect(f.frame(1).agentEdit == nil)
    }

    @Test func undoOfMarksAfterSkippedLookPreservesAgentEditAndUndoAgentEdits() async throws {
        let f = try await AgentFixture(photos: 1)
        let filmA = testFilmID(f, index: 0)

        try await f.start()
        try #require(!(await f.mark(0, ["flag": "pick", "comment": "Good"])).isError)
        try #require(!(await apply(f, 0, .string(filmA))).isError)
        await f.call("finish_session")

        // Darkroom tweak on look causes undoing .look to skip photo 0.
        let idx = try #require(f.library.index(of: f.ids[0]))
        var tweaked = try #require(f.frame(0).edit)
        tweaked.settings.exposureEV = 1.5
        f.model.frames[idx].edit = tweaked
        f.model.frames[idx].history?.record(tweaked, label: "Darkroom tweak")
        let fullAgentEdit = try #require(f.frame(0).agentEdit)

        f.library.undo() // roll
        f.library.source = .all
        f.library.undo() // apply_film (skipped)
        f.library.undo() // set_marks

        // Flag/comment reverted, but agentEdit MUST stay so the agent film edit remains undoable.
        #expect(f.frame(0).flag == nil && f.frame(0).comment == nil)
        #expect(f.frame(0).edit == tweaked)
        #expect(f.frame(0).agentEdit == fullAgentEdit)
        #expect(f.frame(0).agentEditKinds(defaultEdit: f.model.defaultFrameEdit()) == ["film"])

        // Redoing set_marks keeps agentEdit intact with both film and marks undoable.
        f.library.redo()
        #expect(f.frame(0).flag == .pick && f.frame(0).agentEdit == fullAgentEdit)
        #expect(f.frame(0).agentEditKinds(defaultEdit: f.model.defaultFrameEdit()) == ["film", "flag", "comment"])

        // Undo set_marks again, then Undo Agent Edits: restores default look as a history step without false "kept newer" warning.
        f.library.undo()
        f.library.select([f.ids[0]], focus: f.ids[0])
        f.library.undoAgentEdits()
        #expect(f.frame(0).edit == f.model.defaultFrameEdit())
        #expect(f.frame(0).history?.steps.last?.label == "Undo Agent Edits")
        #expect(f.frame(0).history?.steps.contains { $0.label == "Darkroom tweak" } == true)
        #expect(f.frame(0).agentEdit == nil)
        #expect(f.library.message?.text == "Undid agent edits · p0.tif.")
    }

    @Test func undoOfUndoAgentEditsSkipsPhotoEditedInDarkroom() async throws {
        let f = try await AgentFixture(photos: 1)
        let filmA = testFilmID(f, index: 0)

        try await f.start()
        try #require(!(await f.mark(0, ["flag": "pick", "comment": "Agent"])).isError)
        try #require(!(await apply(f, 0, .string(filmA))).isError)
        await f.call("finish_session")

        f.library.select([f.ids[0]], focus: f.ids[0])
        f.library.undoAgentEdits()
        #expect(f.frame(0).edit == nil && f.frame(0).agentEdit == nil)

        // User edits the photo in Darkroom after Undo Agent Edits.
        let idx = try #require(f.library.index(of: f.ids[0]))
        var userEdit = f.model.defaultFrameEdit()
        userEdit.settings.exposureEV = 0.75
        var userHistory = EditHistory(baseline: f.model.defaultFrameEdit(), label: "Import")
        userHistory.record(userEdit, label: "User Darkroom edit")
        f.model.frames[idx].edit = userEdit
        f.model.frames[idx].history = userHistory

        // ⌘Z over Undo Agent Edits must leave the photo alone so the newer Darkroom edit isn't lost.
        f.library.undo()
        #expect(f.frame(0).edit == userEdit)
        #expect(f.frame(0).history == userHistory)
        #expect(f.frame(0).flag == nil && f.frame(0).agentEdit == nil)
        #expect(f.library.message?.text.contains("left alone") == true)
    }

    // MARK: - Guards, durability, restart, legacy & defaultEdit

    @Test func refusedWhileLockedAndLeavesPermissionAndRollsUntouched() async throws {
        let f = try await AgentFixture(photos: 1)
        let filmA = testFilmID(f, index: 0)

        try await f.start()
        try #require(!(await f.mark(0, ["flag": "pick", "comment": "Agent"])).isError)
        try #require(!(await apply(f, 0, .string(filmA))).isError)
        // Crash durability: agentEdit is present and saved before finish_session.
        #expect(f.frame(0).agentEdit != nil)
        f.model.saveCatalogNow()
        let midSession = f.saved().frames.first { $0.id == f.ids[0] }
        let savedEdit = try #require(midSession?.agentEdit)
        let liveEdit = try #require(f.frame(0).agentEdit)
        #expect(savedEdit.before == liveEdit.before)
        #expect(savedEdit.historyBefore == liveEdit.historyBefore)
        #expect(savedEdit.after == liveEdit.after)
        #expect(abs(savedEdit.date.timeIntervalSince(liveEdit.date)) < 1)

        // Refused while agent holds lock.
        f.library.select([f.ids[0]], focus: f.ids[0])
        f.library.undoAgentEdits()
        #expect(f.frame(0).flag == .pick)
        #expect(f.frame(0).agentEdit != nil)

        await f.call("finish_session")
        let rollsBefore = f.library.rolls
        f.library.setAgentMayEdit(true, for: [f.ids[0]])
        f.library.undoAgentEdits()
        #expect(f.frame(0).agentMayEdit == true)
        #expect(f.library.rolls == rollsBefore)
    }

    @Test func undoAgentEditsPersistsAcrossRestart() async throws {
        let f = try await AgentFixture(photos: 1)
        let filmA = testFilmID(f, index: 0)

        try await f.start()
        try #require(!(await f.mark(0, ["flag": "pick", "stars": 3, "comment": "Keep check"])).isError)
        try #require(!(await apply(f, 0, .string(filmA), exposure: 0.5)).isError)
        await f.call("finish_session")
        f.model.saveCatalogNow()

        let relaunched = try await TestApp(reusing: f.app)
        let lib = relaunched.model.library
        lib.select([f.ids[0]], focus: f.ids[0])
        #expect(lib.canUndoAgentEdits)
        lib.undoAgentEdits()
        relaunched.model.saveCatalogNow()

        let restored = try #require(lib.frame(f.ids[0]))
        #expect(restored.flag == nil && restored.rating == 0 && restored.comment == nil)
        #expect(restored.edit == nil && restored.history == nil && restored.agentEdit == nil)
        let onDisk = CatalogStore(directory: f.app.catalogDir).loadReadOnly().catalog.frames.first { $0.id == f.ids[0] }
        #expect(onDisk?.agentEdit == nil && onDisk?.edit == nil && onDisk?.flag == nil)
    }

    @Test func legacyPreV5AgentHistoryWithoutCopyIsNotUndoable() async throws {
        let f = try await AgentFixture(photos: 1)
        let idx = try #require(f.library.index(of: f.ids[0]))
        let defaults = f.model.defaultFrameEdit()
        var legacy = defaults
        legacy.settings.exposureEV = 1.0
        var history = EditHistory(baseline: defaults, label: "Import")
        history.record(legacy, label: "Agent: Exposure +1.00 EV")
        f.model.frames[idx].edit = legacy
        f.model.frames[idx].history = history
        f.model.frames[idx].agentEdit = nil
        f.library.refresh()

        #expect(!f.frame(0).hasUndoableAgentEdit(defaultEdit: defaults))
        f.library.select([f.ids[0]], focus: f.ids[0])
        f.library.undoAgentEdits()
        #expect(f.frame(0).edit == legacy)
        #expect(f.frame(0).history == history)
    }

    @Test func defaultEditRefinementAndFilterClearWhenAgentsOff() async throws {
        let f = try await AgentFixture(photos: 2)
        let filmA = testFilmID(f, index: 0)
        let defaults = f.model.defaultFrameEdit()

        // Photo 0: agent applies filmA from unedited; user resets to defaultEdit -> not undoable.
        // Photo 1: agent sets flag only; agents OFF + filter == .edited -> undo clears filter.
        try await f.start()
        try #require(!(await apply(f, 0, .string(filmA))).isError)
        try #require(!(await f.mark(1, ["flag": "pick", "comment": "Nice"])).isError)
        await f.call("finish_session")

        let idx0 = try #require(f.library.index(of: f.ids[0]))
        f.model.frames[idx0].edit = defaults
        f.model.frames[idx0].history?.record(defaults, label: "Reset Settings")
        #expect(!f.frame(0).hasUndoableAgentEdit(defaultEdit: defaults))
        #expect(f.frame(0).agentEditKinds(defaultEdit: defaults).isEmpty)

        f.agent.isAllowed = false
        f.library.filter.agent = .edited
        f.library.refresh()
        #expect(f.library.ids == [f.ids[1]])

        f.library.select([f.ids[1]], focus: f.ids[1])
        f.library.undoAgentEdits()
        #expect(f.library.filter.agent == .any)
        #expect(!f.library.hasAnyAgentEdit)
    }
}

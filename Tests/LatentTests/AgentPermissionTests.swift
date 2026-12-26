import AppKit
import FilmSimCore
import Foundation
import SwiftUI
import Testing
@testable import Latent

extension WorkSafetyTests {
@MainActor @Suite struct AgentPermissionTests {
    private func app(photos names: [String] = ["a.tif", "b.tif", "c.tif"]) async throws -> TestApp {
        let app = try await TestApp()
        app.model.previewGrainEnabled = false
        if !names.isEmpty {
            app.model.importFiles(urls: try names.map { try app.photo($0, width: 600, height: 40) })
            try await app.wait("the photos") { app.model.library.ids.count == names.count }
        }
        app.model.library.setTab(.lightTable)
        app.model.library.sort = .name
        app.model.library.groupByDay = false
        app.model.library.filter = LibraryFilter()
        app.model.library.refresh()
        app.model.agent.isAllowed = true
        app.model.agent.hasOpenDialog = { false }
        try await app.wait("the files to be read") { app.model.filesBeingAdded == 0 }
        return app
    }

    private func mainWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 800, height: 600),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main-agent-perm")
        window.orderBack(nil)
        return window
    }

    private func keyEvent(
        _ characters: String, keyCode: UInt16 = 0, window: NSWindow, isRepeat: Bool = false
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: isRepeat, keyCode: keyCode
        ))
    }

    private func makeEdit(stock: String = "liminal_640t", ev: Float = 0, seed: UInt32 = 1) -> CatalogFrameEdit {
        CatalogFrameEdit(settings: DarkroomRecipe(id: "frame-edit", name: "Frame Edit", stockID: stock, exposureEV: ev, seed: seed))
    }

    // MARK: - Mixed selection, toggle, undo, redo

    @Test func mixedSelectionToggleUndoAndRedo() async throws {
        let app = try await app()
        let library = app.model.library
        let ids = library.ids
        var redrawn: [[UUID]?] = []
        library.redraw = { redrawn.append($0) }

        // Start with mixed state: only first photo allowed.
        library.setAgentMayEdit(true, for: [ids[0]])
        #expect(library.frame(ids[0])?.agentMayEdit == true)
        #expect(library.frame(ids[1])?.agentMayEdit == false)
        #expect(library.frame(ids[2])?.agentMayEdit == false)

        // Select all (mixed) -> toggle allows all.
        library.select(Set(ids), focus: ids[0])
        library.toggleAgentMayEdit()
        #expect(ids.allSatisfy { library.frame($0)?.agentMayEdit == true })
        #expect(library.undoLabel == "Allowed agent edits · 2 photos")
        #expect(library.message?.canUndo == true)

        // Toggle again (all allowed) -> closes all.
        library.toggleAgentMayEdit()
        #expect(ids.allSatisfy { library.frame($0)?.agentMayEdit == false })
        #expect(library.undoLabel == "Closed to agents · 3 photos")

        // Undo restores all allowed.
        library.undo()
        #expect(ids.allSatisfy { library.frame($0)?.agentMayEdit == true })
        #expect(library.redoLabel == "Closed to agents · 3 photos")

        // Undo again restores exact prior mixed permissions.
        library.undo()
        #expect(library.frame(ids[0])?.agentMayEdit == true)
        #expect(library.frame(ids[1])?.agentMayEdit == false)
        #expect(library.frame(ids[2])?.agentMayEdit == false)

        // Redo reapplies allow all, then close all.
        library.redo()
        #expect(ids.allSatisfy { library.frame($0)?.agentMayEdit == true })
        library.redo()
        #expect(ids.allSatisfy { library.frame($0)?.agentMayEdit == false })
        #expect(!redrawn.isEmpty)
    }

    // MARK: - A key handling

    @Test func aKeyRespectsAgentsTabTypingRepeatAndLock() async throws {
        let app = try await app(photos: ["a.tif", "b.tif"])
        let library = app.model.library
        let ids = library.ids
        let window = mainWindow()
        defer { window.close() }
        library.select(Set(ids), focus: ids[0])

        // On Light Table with agents allowed: toggles permission.
        let a = try keyEvent("a", window: window)
        #expect(LibraryKeys.handle(a, app.model))
        #expect(ids.allSatisfy { library.frame($0)?.agentMayEdit == true })

        // Held down (isARepeat == true): swallowed and does not toggle again.
        let aRepeat = try keyEvent("a", window: window, isRepeat: true)
        #expect(LibraryKeys.handle(aRepeat, app.model))
        #expect(ids.allSatisfy { library.frame($0)?.agentMayEdit == true })

        // Typing in a text field: ignored by LibraryKeys.
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)
        #expect(window.firstResponder is NSText)
        #expect(!LibraryKeys.handle(try keyEvent("a", window: window), app.model))
        #expect(ids.allSatisfy { library.frame($0)?.agentMayEdit == true })
        window.makeFirstResponder(nil)

        // Agents off: does nothing.
        app.model.agent.isAllowed = false
        #expect(LibraryKeys.handle(try keyEvent("a", window: window), app.model))
        #expect(ids.allSatisfy { library.frame($0)?.agentMayEdit == true })
        app.model.agent.isAllowed = true

        // In Darkroom: does nothing.
        library.setTab(.darkroom)
        #expect(!LibraryKeys.handle(try keyEvent("a", window: window), app.model))
        #expect(ids.allSatisfy { library.frame($0)?.agentMayEdit == true })

        // In Export: swallowed and does nothing.
        library.setTab(.export)
        #expect(LibraryKeys.handle(try keyEvent("a", window: window), app.model))
        #expect(ids.allSatisfy { library.frame($0)?.agentMayEdit == true })

        // Back on Light Table, while locked by an agent session: does nothing.
        library.setTab(.lightTable)
        let start = await app.model.agent.call("start_session", [:], from: UUID())
        #expect(!start.isError)
        try #require(app.model.isLocked)
        #expect(LibraryKeys.handle(try keyEvent("a", window: window), app.model))
        #expect(ids.allSatisfy { library.frame($0)?.agentMayEdit == true })
        app.model.agent.stop()
    }

    // MARK: - Persistence & giveBack

    @Test func agentMayEditPersistsAcrossRestart() async throws {
        let app = try await app(photos: ["a.tif", "b.tif"])
        let ids = app.model.library.ids
        app.model.library.setAgentMayEdit(true, for: [ids[0]])
        #expect(app.model.saveCatalogNow() == nil)

        let relaunched = try await TestApp(reusing: app)
        #expect(relaunched.model.library.frame(ids[0])?.agentMayEdit == true)
        #expect(relaunched.model.library.frame(ids[1])?.agentMayEdit == false)
    }

    @Test func removedAndReaddedPhotoGetsAgentPermissionAndEditBack() async throws {
        let app = try await app(photos: ["a.tif"])
        let library = app.model.library
        let originalID = library.ids[0]
        let fileURL = try #require(library.frame(originalID)?.sourceURL)
        let agentEdit = AgentEdit(
            before: AgentEdit.State(flag: nil, rating: nil, comment: nil, edit: nil),
            historyBefore: nil,
            after: AgentEdit.State(flag: .pick, rating: 4, comment: PhotoComment("Sharp", by: .agent), edit: makeEdit(ev: 0.5)),
            date: Date(timeIntervalSince1970: 1_766_707_200)
        )

        library.setAgentMayEdit(true, for: [originalID])
        let idx = try #require(library.index(of: originalID))
        app.model.frames[idx].agentEdit = agentEdit
        library.refresh()

        library.forget([originalID])
        #expect(library.ids.isEmpty)

        app.model.importFiles(urls: [fileURL])
        try await app.wait("re-imported photo") { library.ids.count == 1 }
        let newID = library.ids[0]
        #expect(newID != originalID)
        #expect(library.frame(newID)?.agentMayEdit == false)
        #expect(library.frame(newID)?.agentEdit == nil)

        library.undo()
        #expect(library.ids == [newID])
        #expect(library.frame(newID)?.agentMayEdit == true)
        #expect(library.frame(newID)?.agentEdit == agentEdit)
        #expect(library.message?.text.contains("agent permission") == true)
    }

    // MARK: - closeAllAgentPermissions

    @Test func closeAllAgentPermissionsStripsUndoAndRedoSteps() async throws {
        let app = try await app(photos: ["a.tif", "b.tif", "c.tif"])
        let library = app.model.library
        let ids = library.ids

        // Photo A allowed (step in undoSteps).
        library.setAgentMayEdit(true, for: [ids[0]])
        // Photo B allowed then removed (removal frame carries agentMayEdit = true in undoSteps).
        library.setAgentMayEdit(true, for: [ids[1]])
        library.forget([ids[1]])
        // Photo C allowed then undone (permission step in redoSteps).
        library.setAgentMayEdit(true, for: [ids[2]])
        library.undo()
        // Add an unrelated undo step (flag on A) to verify it stays intact.
        library.select([ids[0]], focus: ids[0])
        library.setFlag(.pick)

        #expect(library.frame(ids[0])?.agentMayEdit == true)
        #expect(library.undoLabel == "Picked · a.tif")
        #expect(library.redoLabel == nil)

        library.closeAllAgentPermissions()
        #expect(app.model.frames.allSatisfy { !$0.agentMayEdit })
        // No new undo step was added.
        #expect(library.undoLabel == "Picked · a.tif")

        // Undo flag, then undo removal of B: B must come back closed to agents.
        library.undo()
        #expect(library.frame(ids[0])?.flag == nil)
        #expect(library.undoLabel == "Removed · b.tif")
        library.undo()
        #expect(library.frame(ids[1])?.agentMayEdit == false)
        #expect(library.undoLabel == nil)
        #expect(app.model.frames.allSatisfy { !$0.agentMayEdit })

        // Redoing removal and unrelated flag cannot reopen any photo.
        library.redo()
        library.redo()
        #expect(library.redoLabel == nil)
        #expect(app.model.frames.allSatisfy { !$0.agentMayEdit })
    }

    // MARK: - RollFrame helpers & filter clearing

    @Test func rollFrameAgentEditHelpersReportUndoableKinds() async throws {
        let app = try await app(photos: ["a.tif"])
        let id = app.model.library.ids[0]
        let idx = try #require(app.model.library.index(of: id))
        let base = makeEdit(stock: "liminal_640t", ev: 0, seed: 1)
        let evOnly = makeEdit(stock: "liminal_640t", ev: 0.5, seed: 1)
        let stockChanged = makeEdit(stock: "trix_400", ev: 0, seed: 1)
        let thirdEdit = makeEdit(stock: "portra_400", ev: 1.0, seed: 2)

        #expect(!app.model.frames[idx].hasUndoableAgentEdit)
        #expect(app.model.frames[idx].agentEditKinds.isEmpty)

        // Exposure-only look change.
        app.model.frames[idx].edit = evOnly
        app.model.frames[idx].agentEdit = AgentEdit(
            before: .init(edit: base), after: .init(edit: evOnly), date: Date()
        )
        #expect(app.model.frames[idx].hasUndoableAgentEdit)
        #expect(app.model.frames[idx].agentEditKinds == ["exposure"])

        // Film + flag + stars + comment.
        let agentComment = PhotoComment("Nice", by: .agent)
        app.model.frames[idx].edit = stockChanged
        app.model.frames[idx].flag = .pick
        app.model.frames[idx].rating = 4
        app.model.frames[idx].comment = agentComment
        app.model.frames[idx].agentEdit = AgentEdit(
            before: .init(flag: nil, rating: nil, comment: nil, edit: base),
            after: .init(flag: .pick, rating: 4, comment: agentComment, edit: stockChanged),
            date: Date()
        )
        #expect(app.model.frames[idx].agentEditKinds == ["film", "flag", "stars", "comment"])

        // User changed flag/stars/comment since agent edit; look changed to a third edit stays undoable.
        app.model.frames[idx].flag = .reject
        app.model.frames[idx].rating = 2
        app.model.frames[idx].comment = PhotoComment("User", by: .user)
        app.model.frames[idx].edit = thirdEdit
        #expect(app.model.frames[idx].agentEditKinds == ["film"])

        // User reverted everything back to before.
        app.model.frames[idx].edit = base
        app.model.frames[idx].flag = nil
        app.model.frames[idx].rating = 0
        app.model.frames[idx].comment = nil
        #expect(!app.model.frames[idx].hasUndoableAgentEdit)
        #expect(app.model.frames[idx].agentEditKinds.isEmpty)
    }

    @Test func disablingAgentsClearsFilterOnlyWhenNoUndoableEdits() async throws {
        let app = try await app(photos: ["a.tif"])
        let library = app.model.library
        let id = library.ids[0]

        library.filter.agent = .allowed
        app.model.agent.isAllowed = false
        #expect(library.filter.agent == .any)

        // With an undoable edit in the catalog, filter stays visible and active.
        app.model.agent.isAllowed = true
        let idx = try #require(library.index(of: id))
        app.model.frames[idx].flag = .pick
        app.model.frames[idx].agentEdit = AgentEdit(
            before: .init(flag: nil), after: .init(flag: .pick), date: Date()
        )
        library.refresh()
        #expect(library.hasAnyAgentEdit)

        library.filter.agent = .edited
        app.model.agent.isAllowed = false
        #expect(library.filter.agent == .edited)

        // Even with undoable edits, disabling agents clears the .allowed filter so the grid isn't stranded.
        app.model.agent.isAllowed = true
        library.filter.agent = .allowed
        app.model.agent.isAllowed = false
        #expect(library.filter.agent == .any)
    }

    // MARK: - Cell accessibility, menus & filter bar width

    @Test func photoCellViewAccessibilityLabelTracksAgentPermission() {
        let cell = PhotoCellView(frame: NSRect(x: 0, y: 0, width: 172, height: 212))
        cell.show(PhotoCellView.Content(name: "IMG_1.dng", agentMayEdit: false), image: nil)
        #expect(cell.accessibilityLabel()?.contains("agent can edit") == false)

        cell.show(PhotoCellView.Content(name: "IMG_1.dng", agentMayEdit: true), image: nil)
        #expect(cell.accessibilityLabel()?.contains("agent can edit") == true)
    }

    @Test func photoCommandsAndFilterBarAtMinimumWidth() async throws {
        let app = try await app(photos: ["a.tif"])
        let model = app.model
        let library = model.library
        library.select(Set(library.ids), focus: library.ids[0])

        func photoMenuItems() -> [String: NSMenuItem] {
            let menu = NSHostingMenu(rootView: PhotoCommands(model: model))
            menu.update()
            return Dictionary(uniqueKeysWithValues: menu.items.filter { !$0.isSeparatorItem }.map { ($0.title, $0) })
        }

        let allowed = photoMenuItems()
        #expect(allowed["Allow Agent Edits"]?.isEnabled == true)
        #expect(allowed["Undo Agent Edits"]?.isEnabled == false)

        model.agent.isAllowed = false
        #expect(photoMenuItems()["Allow Agent Edits"]?.isEnabled == false)
        model.agent.isAllowed = true

        library.setTab(.darkroom)
        #expect(photoMenuItems()["Allow Agent Edits"]?.isEnabled == false)
        library.setTab(.lightTable)

        // FilterBar at narrowest main window content width (1180 - 210 sidebar - 280 inspector = 690 pt).
        library.filter.agent = .allowed
        model.batchProgress = (done: 3, total: 10)
        let host = NSHostingView(rootView: FilterBar(model: model).frame(maxWidth: 690))
        let window = mainWindow()
        defer { window.close() }
        window.setContentSize(NSSize(width: 690, height: 60))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width <= 690)
    }

    @Test func settingsAgentsFooterReflectsPermissionRule() {
        let text = LatentSettingsView.agentsFooterText
        #expect(text.contains("allow in the Light Table"))
        #expect(text.contains("never changes your comments"))
        #expect(!text.contains("never changes a flag"))
        #expect(!text.contains("doesn’t have yet"))
    }
}
}

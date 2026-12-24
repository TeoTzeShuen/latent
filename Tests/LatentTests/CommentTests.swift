import AppKit
import FilmSimCore
import SwiftUI
import Testing
@testable import Latent

private final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

/// The Light Table's inspector in a window far off screen.
@MainActor private final class CommentWindow {
    let window: NSWindow

    init(_ model: DarkroomViewModel) {
        _ = NSApplication.shared
        window = KeyWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 300, height: 900), styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main-test")
        window.contentView = NSHostingView(rootView: LightTableInspector(model: model))
        window.orderBack(nil)
        update()
    }

    func update() { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }

    func field() throws -> CommentTextView {
        func find(in view: NSView) -> CommentTextView? {
            (view as? CommentTextView) ?? view.subviews.lazy.compactMap(find).first
        }
        update()
        return try #require(window.contentView.flatMap(find), "No comment field")
    }

    /// The field with the keyboard.
    func beginTyping() throws -> CommentTextView {
        let view = try field()
        window.makeFirstResponder(view)
        try #require(window.firstResponder === view)
        return view
    }

    func key(_ characters: String, code: UInt16 = 0, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
        ))
    }

    func click(at point: NSPoint) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }
}

extension NSTextView {
    fileprivate func type(_ text: String) { insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
}

/// Comments in the app: undo, never losing what was typed, and the field itself.
@Suite @MainActor struct CommentTests {
    private func launch() async throws -> TestApp {
        let app = try await TestApp()
        app.model.previewGrainEnabled = false
        return app
    }

    /// Photos on the Light Table, in the order of `names`, the first one selected.
    private func table(_ names: [String], in app: TestApp) async throws -> [UUID] {
        app.model.importFiles(urls: try names.map { try app.photo($0, width: 600, height: 40) })
        let library = app.model.library
        try await app.wait("the photos") { app.model.frames.count == names.count && library.ids.count == names.count }
        library.setTab(.lightTable)
        if library.isLoupeOpen { library.toggleLoupe() }
        library.sort = .name
        library.groupByDay = false
        library.filter = LibraryFilter()
        library.refresh()
        let ids = library.ids
        library.select([ids[0]], focus: ids[0])
        return ids
    }

    private func comment(_ id: UUID, _ app: TestApp) -> PhotoComment? { app.model.library.frame(id)?.comment }

    private func savedComment(_ id: UUID, _ app: TestApp) -> String? {
        CatalogStore(directory: app.catalogDir).loadReadOnly().catalog.frames.first { $0.id == id }?.comment?.text
    }

    // MARK: - Undo

    @Test func settingSeveralCommentsIsOneUndoStep() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(["a.tif", "b.tif", "c.tif"], in: app)
        library.setFlag(.pick)
        let flagged = library.undoLabel
        let first = PhotoComment("soft", by: .agent), second = PhotoComment("sharp", by: .agent)
        library.setComments([ids[0]: " soft ", ids[1]: "sharp"], by: .agent)
        #expect(ids.map { comment($0, app) } == [first, second, nil])

        library.undo()
        #expect(ids.map { comment($0, app) } == [nil, nil, nil])
        #expect(library.undoLabel == flagged)
        library.redo()
        #expect(ids.map { comment($0, app) } == [first, second, nil])

        library.setRating(3)
        let rated = library.undoLabel
        library.setComments([ids[0]: "soft", ids[1]: "sharp\n"], by: .user)
        #expect(library.undoLabel == rated)
        #expect(ids.map { comment($0, app) } == [first, second, nil])

        library.setComments([ids[0]: "  \n"], by: .user)
        #expect(comment(ids[0], app) == nil && comment(ids[1], app) == second)
        library.undo()
        #expect(comment(ids[0], app) == first)
    }

    @Test func oneTypingSessionIsOneUndoStepByTheUser() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(["a.tif"], in: app)
        library.setFlag(.pick)
        let flagged = library.undoLabel
        for text in ["k", "ke", "keep"] { library.typeComment(text, for: ids[0]) }
        library.commitComment()
        #expect(comment(ids[0], app) == PhotoComment("keep", by: .user))
        library.undo()
        #expect(comment(ids[0], app) == nil)
        #expect(library.undoLabel == flagged)
    }

    @Test func typingBackToTheOriginalTextIsNoStepAndKeepsTheAuthor() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(["a.tif"], in: app)
        library.setComments([ids[0]: "from the agent"], by: .agent)
        library.setFlag(.pick)
        let flagged = library.undoLabel
        for text in ["from the agen", "from the agent!", "from the agent "] { library.typeComment(text, for: ids[0]) }
        library.commitComment()
        #expect(comment(ids[0], app) == PhotoComment("from the agent", by: .agent))
        #expect(library.undoLabel == flagged)

        // Changed for real, it is the user's.
        library.typeComment("mine now", for: ids[0])
        library.commitComment()
        #expect(comment(ids[0], app) == PhotoComment("mine now", by: .user))
        library.undo()
        #expect(comment(ids[0], app) == PhotoComment("from the agent", by: .agent))
    }

    @Test func undoWhileTypingUndoesTheTypedComment() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(["a.tif"], in: app)
        library.setFlag(.pick)
        let flagged = library.undoLabel
        library.typeComment("half a thought", for: ids[0])
        #expect(library.undoLabel == "Comment · a.tif")
        #expect(library.redoLabel == nil)
        library.undo()
        #expect(comment(ids[0], app) == nil && library.commentDraft == nil)
        #expect(library.frame(ids[0])?.flag == .pick)
        #expect(library.undoLabel == flagged)
        library.redo()
        #expect(comment(ids[0], app)?.text == "half a thought")
    }

    // MARK: - Never losing typing

    @Test func typedTextLandsOnThePhotoItWasTypedFor() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(["a.tif", "b.tif"], in: app)
        let a = ids[0], b = ids[1]
        let leaving: [(String, () -> Void)] = [
            ("select", { library.select([b], focus: b) }),
            ("focus", { library.focus(b) }),
            ("darkroom", { library.setTab(.darkroom) }),
            ("export", { library.setTab(.export) }),
            ("open another", { library.openInDarkroom(b) }),
            ("loupe", { library.toggleLoupe() }),
            ("several", { library.select([a, b], focus: a) }),
        ]
        for (name, leave) in leaving {
            library.setTab(.lightTable)
            if library.isLoupeOpen { library.toggleLoupe() }
            library.select([a], focus: a)
            library.typeComment("after \(name)", for: a)
            leave()
            #expect(library.commentDraft == nil, "\(name)")
            #expect(comment(a, app)?.text == "after \(name)", "\(name)")
            #expect(comment(b, app) == nil, "\(name)")
            try await app.wait("the photo") { !app.model.isLoadingFrame }
        }
    }

    @Test func quittingSavesWhatIsBeingTyped() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(["a.tif", "b.tif"], in: app)
        library.typeComment("typed, then quit", for: ids[0])
        #expect(app.model.shouldTerminate(quitUnsaved: { _ in false }) == .terminateNow)
        #expect(savedComment(ids[0], app) == "typed, then quit")
        #expect(savedComment(ids[1], app) == nil)

        library.typeComment("typed after the question", for: ids[1])
        app.model.saveCatalogIfChangedSinceQuitting()
        #expect(savedComment(ids[1], app) == "typed after the question")

        let again = try await TestApp(reusing: app)
        #expect(comment(ids[0], again)?.text == "typed, then quit")
        #expect(comment(ids[1], again)?.text == "typed after the question")
    }

    // MARK: - Removing and copying

    @Test func removingAPhotoWhileTypingAndUndoingKeepsTheComment() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(["a.tif", "b.tif"], in: app)
        library.typeComment("goes and comes back", for: ids[0])
        library.forget([ids[0]])
        #expect(library.frame(ids[0]) == nil && library.commentDraft == nil)
        library.undo()
        #expect(comment(ids[0], app) == PhotoComment("goes and comes back", by: .user))
        #expect(comment(ids[1], app) == nil)
    }

    @Test func aPhotoThatWasAddedAgainGetsItsCommentBackUnlessItHasOne() async throws {
        let app = try await launch()
        let model = app.model, library = app.model.library
        let ids = try await table(["a.tif", "b.tif"], in: app)
        let urls = try ids.map { try #require(library.frame($0)?.sourceURL) }
        library.setComments([ids[0]: "old a", ids[1]: "old b"], by: .agent)
        library.forget(ids)
        model.importFiles(urls: urls)
        try await app.wait("the photos") { model.frames.count == 2 && library.ids.count == 2 }
        let again = try urls.map { url in
            try #require(model.frames.first { $0.sourceURL?.lastPathComponent == url.lastPathComponent }?.id)
        }
        #expect(Set(again).isDisjoint(with: ids))
        // Set directly: a step of its own would be undone before the removal.
        library.select([again[0]], focus: again[0])
        library.setFlag(.pick)
        library.undo()
        let own = PhotoComment("new b", by: .user)
        model.frames[try #require(library.index(of: again[1]))].comment = own
        library.undo()
        #expect(comment(again[0], app) == PhotoComment("old a", by: .agent))
        #expect(comment(again[1], app) == own)
        #expect(library.message?.text.contains("got its earlier comment back") == true, "\(library.message?.text ?? "nil")")
        // The flag undone before that knows nothing of the comment and must not take it away.
        library.redo()
        #expect(library.frame(again[0])?.flag == .pick)
        #expect(comment(again[0], app) == PhotoComment("old a", by: .agent))
    }

    @Test func pastedSettingsBringNoComment() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(["a.tif", "b.tif"], in: app)
        library.setComments([ids[0]: "only mine"], by: .user)
        library.adjustExposure(by: 1)
        library.copyLook()
        library.select([ids[1]], focus: ids[1])
        library.pasteLook()
        #expect(library.frame(ids[1])?.edit?.settings.exposureEV == 1)
        #expect(comment(ids[1], app) == nil)
        #expect(comment(ids[0], app)?.text == "only mine")
    }

    // MARK: - The field

    @Test func theLetterKeysOnlyTypeAndEscapeSaves() async throws {
        let app = try await launch()
        let model = app.model, library = app.model.library
        let ids = try await table(["a.tif", "b.tif"], in: app)
        let shown = CommentWindow(model)
        defer { shown.window.close() }
        library.setRating(2)
        library.setFlag(.reject)
        library.select([ids[0]], focus: ids[0])
        library.setFlag(nil)
        library.setRating(0)
        library.select([ids[0]], focus: ids[0])
        let step = library.undoLabel
        let view = try shown.beginTyping()

        let keys: [(String, UInt16)] = [
            ("p", 35), ("x", 7), ("u", 32), ("0", 29), ("1", 18), ("2", 19), ("3", 20), ("4", 21), ("5", 23), ("g", 5), ("d", 2),
            (" ", 49), ("\u{7F}", 51), ("\u{F702}", 123), ("\u{F703}", 124), ("\u{F701}", 125), ("\u{F700}", 126), ("\r", 36),
        ]
        for (characters, code) in keys {
            #expect(!LibraryKeys.handle(try shown.key(characters, code: code), model), "key \(code)")
        }
        #expect(library.frame(ids[0])?.flag == nil && library.frame(ids[0])?.rating == 0)
        #expect(library.tab == .lightTable && !library.isLoupeOpen)
        #expect(library.selection == [ids[0]] && library.focusID == ids[0])
        #expect(model.frames.count == 2)

        view.type("px5")
        #expect(library.commentDraft?.id == ids[0] && library.commentDraft?.text == "px5")
        shown.update()
        view.insertNewline(nil)
        #expect(view.string == "px5\n")
        #expect(library.commentDraft?.text == "px5\n")
        #expect(shown.window.firstResponder === view)
        #expect(comment(ids[0], app) == nil)

        #expect(LibraryKeys.handle(try shown.key("z", code: 6, .command), model))
        #expect(view.string != "px5\n")
        // What is saved later must be what the field shows now.
        #expect((library.commentDraft?.text ?? "") == view.string)
        library.commitComment()
        // Only the typing was undone: the last step before it is still there, under whatever the field saved.
        if comment(ids[0], app) != nil { library.undo() }
        #expect(library.undoLabel == step)
        #expect(library.frame(ids[1])?.flag == nil)

        shown.window.makeFirstResponder(nil)
        let fresh = try shown.beginTyping()
        fresh.selectAll(nil)
        fresh.type("saved by escape")
        fresh.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(comment(ids[0], app) == PhotoComment("saved by escape", by: .user))
        #expect(library.commentDraft == nil)
        #expect(!(shown.window.firstResponder is NSText))
        // The keys work again.
        #expect(LibraryKeys.handle(try shown.key("p", code: 35), model))
        #expect(library.frame(ids[0])?.flag == .pick)
    }

    @Test func aClickOutsideTheFieldEndsTheTypingAndOneInsideDoesNot() async throws {
        let app = try await launch()
        let model = app.model
        let ids = try await table(["a.tif"], in: app)
        let shown = CommentWindow(model)
        defer { shown.window.close() }
        let view = try shown.beginTyping()
        view.type("clicked away")
        shown.update()
        let scroll = try #require(view.enclosingScrollView)
        let frame = scroll.convert(scroll.bounds, to: nil)

        #expect(!LibraryKeys.handle(try shown.click(at: NSPoint(x: frame.midX, y: frame.midY)), model))
        #expect(shown.window.firstResponder === view)
        #expect(model.library.commentDraft?.text == "clicked away")
        #expect(comment(ids[0], app) == nil)

        let outside = NSPoint(x: frame.midX, y: frame.minY - 20)
        #expect(!LibraryKeys.handle(try shown.click(at: outside), model))
        #expect(!(shown.window.firstResponder is NSText))
        #expect(model.library.commentDraft == nil)
        #expect(comment(ids[0], app)?.text == "clicked away")
    }

    @Test func selectingAnotherPhotoWhileTypingShowsItsOwnComment() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(["a.tif", "b.tif"], in: app)
        let shown = CommentWindow(app.model)
        defer { shown.window.close() }
        let view = try shown.beginTyping()
        view.type("about a")
        library.select([ids[1]], focus: ids[1])
        shown.update()
        let other = try shown.field()
        #expect(other !== view)
        #expect(other.string == "")
        #expect(comment(ids[0], app)?.text == "about a")
        #expect(comment(ids[1], app) == nil)
        library.commitComment()
        #expect(comment(ids[1], app) == nil)
    }

    @Test func hidingTheInspectorWhileTypingLosesNothing() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(["a.tif"], in: app)
        let shown = CommentWindow(app.model)
        defer { shown.window.close() }
        let view = try shown.beginTyping()
        view.type("hidden while typing")
        shown.window.contentView = NSView()
        shown.update()
        library.commitComment()
        #expect(comment(ids[0], app)?.text == "hidden while typing")
    }

    @Test func theFieldGrowsFromTwoLinesUpToALimit() async throws {
        let app = try await launch()
        let library = app.model.library
        let ids = try await table(["a.tif"], in: app)
        let shown = CommentWindow(app.model)
        defer { shown.window.close() }
        func height(lines: Int) throws -> CGFloat {
            library.setComments([ids[0]: (0..<lines).map { "line \($0)" }.joined(separator: "\n")], by: .user)
            shown.update()
            return try #require(try shown.field().enclosingScrollView).frame.height
        }
        let empty = try height(lines: 0)
        let six = try height(lines: 6), thirty = try height(lines: 30), sixty = try height(lines: 60)
        let twoLines = 2 * NSLayoutManager().defaultLineHeight(for: CommentTextView.textFont) + 2 * CommentTextView.inset.height
        #expect(abs(empty - twoLines) <= 3, "\(empty) for \(twoLines)")
        #expect(six > empty, "\(six) after \(empty)")
        #expect(thirty > six, "\(thirty) after \(six)")
        #expect(thirty == sixty, "\(thirty), \(sixty)")
    }
}

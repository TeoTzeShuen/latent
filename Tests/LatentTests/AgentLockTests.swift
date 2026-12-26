import AgentLink
import AppKit
import FilmSimCore
import Foundation
import SwiftUI
import Testing
@testable import Latent

/// What the user sees and can do while an agent works.
extension WorkSafetyTests {
@MainActor @Suite struct AgentLockTests {
    private func app(photos count: Int = 0) async throws -> TestApp {
        let app = try await TestApp()
        app.model.previewGrainEnabled = false
        if count > 0 {
            app.model.importFiles(urls: try (0..<count).map { try app.photo("\($0).tif", height: 40) })
            try await app.wait("the photos") { app.model.library.ids.count == count }
            for i in app.model.frames.indices where app.model.frames[i].fileRef != nil {
                app.model.frames[i].agentMayEdit = true
            }
        }
        app.model.library.setTab(.lightTable)
        app.model.agent.isAllowed = true
        app.model.agent.hasOpenDialog = { false }
        try await app.wait("the files to be read") { app.model.filesBeingAdded == 0 }
        return app
    }

    private func start(_ app: TestApp) async throws {
        let answer = await app.model.agent.call("start_session", [:], from: UUID())
        #expect(!answer.isError, "\(answer)")
        try #require(app.model.isLocked)
    }

    /// Far off screen, so nothing shows while the tests run.
    private func window(_ app: TestApp) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 700, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false
        )
        window.toolbar = NSToolbar()
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main-lock")
        window.contentView?.addSubview(NSButton(title: "Underneath", target: nil, action: nil))
        window.contentView?.addSubview(AgentLockSpot.Spot(model: app.model))
        window.orderFrontRegardless()
        return window
    }

    private func cover(in window: NSWindow) -> AgentCover? {
        window.contentView?.superview?.subviews.compactMap { $0 as? AgentCover }.first
    }

    // MARK: - The filter

    @Test func onlyQuittingHidingMinimisingFullScreenAndWindowsKeepTheirKeys() {
        func swallows(_ key: String, _ modifiers: NSEvent.ModifierFlags, _ type: NSEvent.EventType = .keyDown) -> Bool {
            AgentLock.swallows(type, key: key, modifiers: modifiers, in: .main, at: .content)
        }
        let allowed: [(String, NSEvent.ModifierFlags)] = [
            ("q", .command), ("h", .command), ("h", [.command, .option]), ("m", .command), ("f", [.command, .control]), ("`", .command),
        ]
        for (key, modifiers) in allowed {
            #expect(!swallows(key, modifiers), "\(key)")
            #expect(!swallows(key, modifiers, .keyUp), "\(key)")
            #expect(!swallows(key, modifiers.union(.capsLock)), "\(key)")
        }
        let all: [NSEvent.ModifierFlags] = [[], .shift, .command, [.command, .shift], [.command, .option], [.command, .control], .control, .option]
        let keys = "abcdefghijklmnopqrstuvwxyz0123456789,./\\`[]".map(String.init) + [" ", "\r", "\u{1b}", "\u{7f}", "\t", "\u{F700}"]
        for key in keys {
            for modifiers in all where !allowed.contains(where: { $0.0 == key && $0.1 == modifiers }) {
                #expect(swallows(key, modifiers), "\(key) \(modifiers.rawValue)")
                #expect(swallows(key, modifiers, .keyUp), "\(key) \(modifiers.rawValue)")
            }
        }
        #expect(swallows("", [], .flagsChanged))
    }

    @Test func otherWindowsKeepOnlyTheirTitleBars() {
        func swallows(_ type: NSEvent.EventType, _ window: AgentLock.Window, _ place: AgentLock.Place) -> Bool {
            AgentLock.swallows(type, key: nil, modifiers: [], in: window, at: place)
        }
        for type in [NSEvent.EventType.leftMouseDown, .rightMouseDown, .otherMouseDown] {
            #expect(!swallows(type, .main, .content)) // the cover takes it
            #expect(!swallows(type, .none, .content))
            #expect(swallows(type, .other, .content))
            #expect(!swallows(type, .other, .titleBar))
            #expect(!swallows(type, .other, .windowButton))
            #expect(swallows(type, .fullScreenToolbar, .titleBar))
            #expect(!swallows(type, .fullScreenToolbar, .windowButton))
        }
        for type in [NSEvent.EventType.scrollWheel, .magnify, .rotate, .swipe, .smartMagnify, .gesture, .pressure] {
            #expect(swallows(type, .other, .content))
            #expect(swallows(type, .main, .content))
        }
    }

    @Test func placesInAWindow() {
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 300, height: 200), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.orderFrontRegardless()
        let close = window.standardWindowButton(.closeButton)!
        let onButton = close.convert(NSPoint(x: close.bounds.midX, y: close.bounds.midY), to: nil)
        #expect(AgentLock.place(onButton, in: window) == .windowButton)
        #expect(AgentLock.place(NSPoint(x: 150, y: window.contentLayoutRect.maxY + 5), in: window) == .titleBar)
        #expect(AgentLock.place(NSPoint(x: 150, y: 100), in: window) == .content)
        #expect(AgentLock.kind(of: window) == .other)
        #expect(AgentLock.kind(of: nil) == .none)
    }

    // MARK: - Keys, menus and drops

    @Test func keysChangeNothing() async throws {
        let app = try await app(photos: 3)
        let library = app.model.library
        let window = window(app)
        defer { window.close() }
        library.select(Set(library.ids), focus: library.ids[0])
        try await start(app)
        let before = (app.model.frames.map { [$0.flag == nil ? "" : "f", "\($0.rating)"] }, library.ids, library.selection, library.tab, library.isLoupeOpen)
        let keys: [(String, UInt16)] = [("p", 35), ("x", 7), ("u", 32), ("1", 18), ("5", 23), ("\u{7f}", 51), ("\r", 36), ("d", 2), ("g", 5), (" ", 49), ("\u{1b}", 53)]
        for (key, code) in keys {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code
            ))
            #expect(LibraryKeys.handle(event, app.model), "\(code)")
        }
        #expect(app.model.isLocked) // Escape, Return and Space don't stop
        #expect(app.model.frames.map { [$0.flag == nil ? "" : "f", "\($0.rating)"] } == before.0)
        #expect(library.ids == before.1)
        #expect(library.selection == before.2)
        #expect(library.tab == before.3)
        #expect(library.isLoupeOpen == before.4)
    }

    @Test func everyMenuCommandIsDisabled() async throws {
        let app = try await app(photos: 2)
        let model = app.model
        model.library.select(Set(model.library.ids), focus: model.library.ids[0])
        model.library.setFlag(.pick) // something to undo

        func items(_ menu: NSMenu) -> [NSMenuItem] {
            menu.update()
            return menu.items.filter { !$0.isSeparatorItem }.flatMap { [$0] + ($0.submenu.map(items) ?? []) }
        }
        func menus() -> [(String, [NSMenuItem])] {
            let views: [(String, NSMenu)] = [
                ("View", NSHostingMenu(rootView: ViewCommands(model: model))),
                ("File", NSHostingMenu(rootView: FileCommands(model: model))),
                ("Undo", NSHostingMenu(rootView: UndoCommands(model: model))),
                ("Find", NSHostingMenu(rootView: FindCommands(model: model))),
                ("Photo", NSHostingMenu(rootView: PhotoCommands(model: model))),
                ("Darkroom", NSHostingMenu(rootView: DarkroomCommands(model: model))),
                ("Stock", NSHostingMenu(rootView: StockCommands(model: model))),
            ]
            return views.map { ($0.0, items($0.1)) }
        }
        let open = menus()
        #expect(open.flatMap(\.1).count > 40)
        #expect(open.flatMap(\.1).count(where: \.isEnabled) > 25)
        for (name, list) in open { #expect(list.contains { $0.isEnabled }, "\(name)") }
        #expect(model.undoCommand.run != nil)
        #expect(model.exportCommand.run != nil)

        try await start(app)
        let locked = menus()
        #expect(locked.flatMap(\.1).count > 40)
        for (name, list) in locked {
            #expect(!list.isEmpty, "\(name)")
            // SwiftUI leaves a submenu’s own item enabled; it opens onto disabled commands and does nothing itself.
            for item in list where item.submenu == nil { #expect(!item.isEnabled, "\(name): \(item.title)") }
        }
        #expect(model.undoCommand.run == nil)
        #expect(model.redoCommand.run == nil)
        #expect(model.exportCommand.run == nil)
    }

    @Test func droppedAndOpenedFilesWait() async throws {
        let app = try await app(photos: 1)
        let window = window(app)
        defer { window.close() }
        let url = try app.photo("late.tif", height: 40)
        try await start(app)
        try await app.wait("the cover") { cover(in: window) != nil }
        #expect(try #require(cover(in: window)).registeredDraggedTypes.contains(.fileURL))
        app.model.importFiles(urls: [url], fromFinder: true)
        #expect(app.model.frames.allSatisfy { $0.sourceURL != url })
        #expect(app.model.agent.notice != nil)
    }

    @Test func rollsAreLeftAlone() async throws {
        let app = try await app(photos: 2)
        let library = app.model.library
        library.addRoll(named: "Mine", with: [library.ids[0]])
        let roll = try #require(library.rolls.first)
        library.source = .roll(roll.id)
        library.select([library.ids[0]], focus: library.ids[0])
        try await start(app)
        library.dismissMessage()
        library.add(library.ids, to: roll.id)
        library.removeTargets()
        library.deleteRoll(roll)
        library.moveRolls(from: [0], to: 1)
        #expect(library.rolls == [roll])
        #expect(library.source == .roll(roll.id))
        #expect(library.message == nil)
    }

    // MARK: - The cover

    @Test func theCoverTakesEveryClickButTheWindowButtons() async throws {
        let app = try await app(photos: 1)
        let window = window(app)
        defer { window.close() }
        let frameView = try #require(window.contentView?.superview)
        #expect(cover(in: window) == nil)
        try await start(app)
        try await app.wait("the cover") { cover(in: window) != nil }
        let cover = try #require(cover(in: window))
        #expect(frameView.subviews.last === cover)
        #expect(cover.frame == frameView.bounds)
        cover.layoutSubtreeIfNeeded()
        func center(_ type: NSWindow.ButtonType) throws -> NSPoint {
            let button = try #require(window.standardWindowButton(type))
            return button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        }
        for type in [NSWindow.ButtonType.miniaturizeButton, .zoomButton] {
            #expect(frameView.hitTest(try center(type)) === window.standardWindowButton(type))
        }
        let buttons = [window.standardWindowButton(.miniaturizeButton)!, window.standardWindowButton(.zoomButton)!].map { $0.convert($0.bounds, to: nil) }
        for x in stride(from: 6.0, to: frameView.bounds.width - 5, by: 13) {
            for y in stride(from: 6.0, to: frameView.bounds.height - 5, by: 11) {
                let point = NSPoint(x: x, y: y)
                // The rounded corners are the window frame's, to resize with.
                if buttons.contains(where: { $0.contains(point) }) || (min(x, frameView.bounds.width - x) < 24 && min(y, frameView.bounds.height - y) < 24) { continue }
                #expect(frameView.hitTest(point)?.isDescendant(of: cover) == true, "\(point) \(frameView.hitTest(point)?.className ?? "nil")")
            }
        }
        // The edges still resize.
        #expect(frameView.hitTest(NSPoint(x: 1, y: 250)) === frameView)

        #expect(window.standardWindowButton(.closeButton)?.isEnabled == false)
        window.performClose(nil)
        #expect(window.isVisible)

        // Something that puts itself on top, like the tab control, doesn't stay there.
        frameView.addSubview(NSView())
        cover.hold()
        #expect(frameView.subviews.last === cover)

        // Opened again, the window has its cover.
        window.orderOut(nil)
        window.orderFrontRegardless()
        #expect(self.cover(in: window) === cover)

        app.model.agent.stop()
        try await app.wait("the cover to go") { self.cover(in: window) == nil }
        #expect(window.standardWindowButton(.closeButton)?.isEnabled == true)
    }

    @Test func stopEndsTheSessionAndEscapeDoesNot() async throws {
        let app = try await app(photos: 1)
        let window = window(app)
        defer { window.close() }
        try await start(app)
        try await app.wait("the cover") { cover(in: window) != nil }
        let cover = try #require(cover(in: window))
        cover.layoutSubtreeIfNeeded()
        let escape = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        #expect(LibraryKeys.handle(escape, app.model))
        #expect(app.model.isLocked)

        // A click near the bottom of the card, where the button is.
        let card = try #require(cover.subviews.first)
        try await app.wait("the card") { card.frame.height > 50 }
        let point = cover.convert(NSPoint(x: card.frame.midX, y: card.frame.minY + 36), to: nil)
        #expect(window.contentView?.superview?.hitTest(point)?.isDescendant(of: card) == true)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
        }
        try await app.wait("the session to end", seconds: 10) { !app.model.isLocked }
    }

    @Test func theCount() {
        #expect(AgentLockView.countText(0) == nil)
        #expect(AgentLockView.countText(1) == "1 photo marked so far")
        #expect(AgentLockView.countText(12) == "12 photos marked so far")
    }

    /// The real window: the cover lies over the toolbar.
    @Test func theCoverOverTheAppsWindow() async throws {
        let app = try await app(photos: 6)
        let window = NSWindow(contentViewController: NSHostingController(rootView: DarkroomRootView(model: app.model).preferredColorScheme(.dark)))
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main-root")
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.setFrame(NSRect(x: -20000, y: -20000, width: 1180, height: 720), display: true)
        defer {
            app.model.agent.stop()
            FloatingTabs.shared.removeFromSuperview()
            window.close()
        }
        window.orderFrontRegardless()
        try await Task.sleep(for: .seconds(2))
        try await start(app)
        try await app.wait("the cover") { cover(in: window) != nil }
        app.model.agent.activity = "Choosing films"
        app.model.agent.notice = "Files can’t be added while an agent works. Add them again when it has finished."
        try await Task.sleep(for: .seconds(2))
        let frameView = try #require(window.contentView?.superview)
        let cover = try #require(cover(in: window))
        cover.hold()
        #expect(frameView.subviews.last === cover)
        for item in window.toolbar?.items ?? [] where item.view != nil {
            let view = item.view!
            #expect(view.isAccessibilityHidden(), "\(item.itemIdentifier.rawValue)")
            let middle = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            if view.window === window, view.bounds.width > 0, middle.x < window.frame.width {
                #expect(frameView.hitTest(middle)?.isDescendant(of: cover) == true, "\(item.itemIdentifier.rawValue)")
            }
        }
        // The toolbar's own controls are disabled too.
        func controls(_ view: NSView) -> [NSControl] { ((view as? NSControl).map { [$0] } ?? []) + view.subviews.flatMap(controls) }
        for control in (window.toolbar?.items ?? []).flatMap({ $0.view.map(controls) ?? [] }) where control is NSTextField {
            #expect(!control.isEnabled)
        }
    }
}
}

import AppKit
import FilmSimCore
import Foundation
import Testing
@testable import Latent

/// With a window the pane follows the tab control a moment later (`FloatingTabs.slide`). What comes right after must not notice.
extension WorkSafetyTests {
@MainActor @Suite struct TabSwitchTests {
    private func table(_ count: Int) async throws -> (app: TestApp, ids: [UUID]) {
        let app = try await TestApp()
        app.model.previewGrainEnabled = false
        app.model.importFiles(urls: try (0..<count).map { try app.photo("\($0).tif", height: 40) })
        let library = app.model.library
        try await app.wait("the photos") { library.ids.count == count }
        library.setTab(.lightTable)
        library.sort = .name
        library.groupByDay = false
        library.filter = LibraryFilter()
        library.refresh()
        return (app, library.ids)
    }

    /// A window with the tab control in it.
    private func tabsWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main-tabs")
        window.contentView?.addSubview(TabItem.Spot(frame: NSRect(origin: .zero, size: FloatingTabs.size(narrow: false))))
        return window
    }

    private func close(_ window: NSWindow) {
        FloatingTabs.shared.finish()
        FloatingTabs.shared.removeFromSuperview()
        window.close()
    }

    @Test func keysTypedQuicklyActOnTheNewTab() async throws {
        let (app, ids) = try await table(4)
        let library = app.model.library
        let window = tabsWindow()
        defer { close(window) }
        func press(_ key: String) throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0
            ))
            #expect(LibraryKeys.handle(event, app.model))
        }
        library.select(Set(ids), focus: ids[1])
        try press("d")
        #expect(library.tab == .lightTable) // the control slides first
        #expect(FloatingTabs.shared.control.selectedSegment == 1)
        try press("p")
        #expect(library.tab == .darkroom)
        #expect(ids.filter { library.frame($0)?.flag == .pick } == [ids[1]])

        try press("g")
        try press("d")
        try press("g")
        try await app.wait("the Light Table") { library.tab == .lightTable }
        #expect(FloatingTabs.shared.control.selectedSegment == 0)
    }

    @Test func importingFromTheDarkroomSelectsTheFirstPhoto() async throws {
        let (app, ids) = try await table(3)
        let library = app.model.library
        let window = tabsWindow()
        defer { close(window) }
        library.openInDarkroom(ids[2])
        // Both are in the catalog already, and so is the open one, which going back to the Light Table selects.
        app.model.importFiles(urls: try ids[0...1].map { try #require(library.frame($0)?.sourceURL) })
        try await app.wait("the Light Table") { library.tab == .lightTable }
        try await Task.sleep(for: .milliseconds(100))
        #expect(library.selection == [ids[0]])
    }
}
}

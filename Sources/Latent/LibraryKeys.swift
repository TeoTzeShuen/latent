import AppKit

/// Single-letter keys of the Light Table, and the culling keys there and in the Darkroom. A local event monitor sees them before menus
/// and focused controls do, and leaves them alone while text is being typed.
@MainActor
enum LibraryKeys {
    private static var monitor: Any?

    static func install(_ model: DarkroomViewModel) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: AgentLock.events) { event in
            MainActor.assumeIsolated { handle(event, model) } ? nil : event
        }
    }

    /// ⌘F: puts the cursor in the search, the only text field in the Light Table's or the Stock window's toolbar. SwiftUI's `@FocusState`
    /// doesn't reach a field in a toolbar.
    static func focusSearch(in window: NSWindow? = NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }) {
        guard let window, let items = window.toolbar?.items,
              let field = items.lazy.compactMap({ $0.view.flatMap(editableField) }).first, field.window === window else { return }
        window.makeFirstResponder(field)
    }

    private static func editableField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap(editableField).first
    }

    /// ⌘Z (⇧⌘Z) while text is being typed, in any window, belongs to the typing: the Edit menu's Undo is about photos.
    /// Returns false when no text is being edited.
    static func undoTyping(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers == .command || modifiers == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "z",
              let text = event.window?.firstResponder as? NSText, text.isEditable else { return false }
        if modifiers.contains(.shift) {
            if text.undoManager?.canRedo == true { text.undoManager?.redo() }
        } else if text.undoManager?.canUndo == true {
            text.undoManager?.undo()
        }
        return true
    }

    /// Returns true when the key was for this monitor, and nothing else should see it. Clicks only come by so that a tab change that is
    /// still waiting is done before them, and to end the typing of a comment. While an agent works, `AgentLock` decides instead.
    static func handle(_ event: NSEvent, _ model: DarkroomViewModel) -> Bool {
        if model.isLocked { return AgentLock.swallows(event) }
        // The other kinds are only for the lock.
        guard [.keyDown, .leftMouseDown, .rightMouseDown].contains(event.type) else { return false }
        FloatingTabs.shared.finish()
        guard event.type == .keyDown else {
            CommentTextView.endTyping(clicked: event, model.library)
            return false
        }
        if undoTyping(event) { return true }
        if let window = event.window, window.isStockWindow { return keepsFromMenu(event, in: window) }
        guard let window = event.window, window.identifier?.rawValue.hasPrefix("main") == true,
              window.attachedSheet == nil, NSApp.modalWindow == nil,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        let library = model.library
        let onTable = library.tab == .lightTable
        if let text = window.firstResponder as? NSText {
            // In the search field: Return keeps the search, Escape clears it; both go back to the photos.
            guard onTable, text.isFieldEditor, event.keyCode == 36 || event.keyCode == 53 else { return false }
            if event.keyCode == 53 { library.filter.search = "" }
            window.makeFirstResponder(nil)
            library.focusGrid()
            return true
        }

        // Crop mode first: X there turns the box, it must never reject the photo.
        guard let action = model.isCropping && !onTable ? cropAction(event, model) : action(event, model) else { return false }
        // Held down, a key acts once: X would reject one photo after another. Only the arrow keys go on.
        if !event.isARepeat || arrows.contains(event.keyCode) { action() }
        return true
    }

    /// In the Stock window, outside its search field: the menu's Undo and its commands without ⌘ are about photos in the window behind,
    /// so nothing gets these keys. ⌘F goes to its own search.
    static func keepsFromMenu(_ event: NSEvent, in window: NSWindow) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if key == "f", modifiers == .command {
            focusSearch(in: window)
            return true
        }
        if window.firstResponder is NSText { return false }
        if key == "z", modifiers.subtracting(.shift) == .command { return true }
        // Space, Return, Tab, Escape and the arrows (from F700 on) are the list's.
        let forTheList = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        return modifiers.subtracting(.shift).isEmpty && key.unicodeScalars.allSatisfy { !forTheList.contains($0) && $0.value < 0xF700 }
    }

    /// left, right, down, up
    private static let arrows: Set<UInt16> = [123, 124, 125, 126]

    /// What the key does outside crop mode; nil if it isn't handled here.
    private static func action(_ event: NSEvent, _ model: DarkroomViewModel) -> (() -> Void)? {
        let library = model.library
        if library.tab == .export { return exportAction(event, library) }
        let onTable = library.tab == .lightTable
        switch event.charactersIgnoringModifiers?.lowercased() {
        // Crop: only in the Darkroom (this monitor already leaves text fields alone).
        case "r" where !onTable: return { model.beginCrop() }
        case "g": return { library.switchTab(to: .lightTable) }
        case "d": return { library.switchTab(to: .darkroom) }
        case "p": return { library.setFlag(.pick) }
        case "x": return { library.setFlag(.reject) }
        case "u": return { library.setFlag(nil) }
        case "a" where onTable: return { if model.agent.isAllowed { library.toggleAgentMayEdit() } }
        case let key? where key.count == 1 && "012345".contains(key): return { library.setRating(Int(key)!) }
        case " " where onTable: return { library.toggleLoupe() }
        case "\\" where onTable: return { if library.isLoupeOpen { library.showsBefore.toggle() } }
        case "z" where onTable && library.isLoupeOpen: return { library.isZoomed.toggle() }
        // The microscope's and the white border's keys: they are the Darkroom's.
        case "m" where onTable, "b" where onTable: return {}
        default: return onTable ? specialAction(event.keyCode, library) : nil
        }
    }

    /// The Export tab: only `G` and `D`. The other keys have nothing to act on there and are kept from beeping.
    private static func exportAction(_ event: NSEvent, _ library: LibraryModel) -> (() -> Void)? {
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "g": return { library.switchTab(to: .lightTable) }
        case "d": return { library.switchTab(to: .darkroom) }
        case let key? where key.count == 1 && "pxu012345rmb\\za".contains(key): return {}
        // delete. Space and return belong to the control that has the keyboard focus.
        default: return [51, 117].contains(event.keyCode) ? {} : nil
        }
    }

    /// The keys of crop mode: Return and `R` finish (Return also does Level in Tilt to Horizon), Escape cancels, `H` starts Tilt to
    /// Horizon, `X` swaps portrait and landscape, `G` still goes to the Light Table. Other letters, digits and the compare key do
    /// nothing, so `P`, `U`, `0`–`5`, `M` and `\` can't flag, rate or change the view behind the crop.
    private static func cropAction(_ event: NSEvent, _ model: DarkroomViewModel) -> (() -> Void)? {
        guard let session = model.cropSession else { return nil }
        switch event.keyCode {
        case 36, 76: return { model.cropDone() } // return, enter
        case 53: return { model.cropCancel() } // escape
        default: break
        }
        guard let key = event.charactersIgnoringModifiers?.lowercased(), key.count == 1 else { return nil }
        switch key {
        case "r": return { if session.mode == .crop { model.cropDone() } }
        case "h": return { if session.mode == .crop { model.startHorizon() } }
        case "x": return { if session.mode == .crop { session.swapOrientation() } }
        case "g": return { model.library.switchTab(to: .lightTable) }
        case let k where k.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) || k == "\\": return {}
        default: return nil
        }
    }

    private static func specialAction(_ code: UInt16, _ library: LibraryModel) -> (() -> Void)? {
        switch code {
        case 36, 76: // return, enter
            return { library.switchTab(to: .darkroom) }
        case 51, 117: // delete
            return { library.removeTargets() }
        case 53: // escape
            return {
                if library.isZoomed { library.isZoomed = false }
                else if library.isLoupeOpen { library.toggleLoupe() }
                else { library.select([], focus: library.focusID) }
            }
        case _ where arrows.contains(code):
            if library.isLoupeOpen { return { library.step(code == 123 || code == 126 ? -1 : 1) } }
            // After Escape, the first arrow picks the selection up where it was. Otherwise the grid moves the selection itself.
            guard library.selection.isEmpty, let id = library.focusID else { return nil }
            return { library.select([id], focus: id) }
        default:
            return nil
        }
    }
}

import AppKit

/// Single-letter keys of the Light Table and the culling keys in both tabs. A local event monitor sees them before menus
/// and focused controls do, and leaves them alone while text is being typed.
@MainActor
enum LibraryKeys {
    private static var monitor: Any?

    static func install(_ model: DarkroomViewModel) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { handle(event, model) } ? nil : event
        }
    }

    private static func handle(_ event: NSEvent, _ model: DarkroomViewModel) -> Bool {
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

        switch event.charactersIgnoringModifiers?.lowercased() {
        case "g": library.setTab(.lightTable)
        case "d": library.setTab(.darkroom)
        case "p": library.setFlag(.pick)
        case "x": library.setFlag(.reject)
        case "u": library.setFlag(nil)
        case let key? where key.count == 1 && "012345".contains(key): library.setRating(Int(key)!)
        case " " where onTable: library.toggleLoupe()
        case "\\" where onTable:
            if library.isLoupeOpen { library.showsBefore.toggle() }
        case "z" where onTable && library.isLoupeOpen: library.isZoomed.toggle()
        // The microscope's key: nothing to look at in the grid.
        case "m" where onTable: break
        default: return handleSpecial(event.keyCode, library, onTable)
        }
        return true
    }

    private static func handleSpecial(_ code: UInt16, _ library: LibraryModel, _ onTable: Bool) -> Bool {
        guard onTable else { return false }
        switch code {
        case 36, 76: // return, enter
            library.setTab(.darkroom)
        case 51, 117: // delete
            library.removeTargets()
        case 53: // escape
            if library.isZoomed { library.isZoomed = false }
            else if library.isLoupeOpen { library.toggleLoupe() }
            else { library.select([], focus: library.focusID) }
        case 123, 124, 125, 126: // left, right, down, up
            if library.isLoupeOpen {
                library.step(code == 123 || code == 126 ? -1 : 1)
            } else if library.selection.isEmpty, let id = library.focusID {
                // After Escape, the first arrow picks the selection up where it was.
                library.select([id], focus: id)
            } else {
                return false // The grid moves the selection itself.
            }
        default:
            return false
        }
        return true
    }
}

import AppKit
import FilmSimCore
import SwiftUI

@MainActor
final class LatentAppDelegate: NSObject, NSApplicationDelegate {
    var onOpenURLs: (([URL]) -> Void)? {
        didSet {
            drainPendingOpenURLs()
        }
    }
    var onShouldTerminate: (() -> NSApplication.TerminateReply)?
    var onWillTerminate: (() -> Void)?
    var quitsWithLastWindow: (() -> Bool)?
    private var pendingOpenURLs: [URL] = []

    private func drainPendingOpenURLs() {
        guard !pendingOpenURLs.isEmpty, let handler = onOpenURLs else { return }
        let urls = pendingOpenURLs
        pendingOpenURLs.removeAll()
        handler(urls)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        applyIconIfUnbundled()
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: nil)
        NSApp.activate(ignoringOtherApps: true)
        drainPendingOpenURLs()
    }

    /// The Stock window goes with the main one, which is then the last window as ever. Not at once: when a file is opened from the
    /// Finder, SwiftUI closes the main window and shows it again right away.
    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window.identifier?.rawValue.hasPrefix("main") == true else { return }
        Task {
            if window.isVisible { return }
            for stockWindow in NSApp.windows where stockWindow.isStockWindow { stockWindow.close() }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let handler = onOpenURLs {
            handler(urls)
        } else {
            pendingOpenURLs.append(contentsOf: urls)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        onShouldTerminate?() ?? .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        quitsWithLastWindow?() ?? true
    }

    /// A bare `swift run` binary has no icon of its own. Never set one in the .app: it would replace the Liquid Glass icon
    /// (Assets.car) with a flat picture that ignores the dark, clear and tinted styles.
    private func applyIconIfUnbundled() {
        guard Bundle.main.bundleURL.pathExtension != "app",
              let url = Bundle.module.url(forResource: "AppIcon", withExtension: "png", subdirectory: "Resources"),
              let image = NSImage(contentsOf: url) else { return }
        NSApp.applicationIconImage = image
    }
}

@main
struct LatentApp: App {
    @NSApplicationDelegateAdaptor(LatentAppDelegate.self) private var appDelegate
    private let model = DarkroomViewModel()
    private let stockWindow = StockWindowState()

    var body: some Scene {
        // Single main window: Finder "Open With" of several files must not spawn a window per file
        // (all windows would share the one model anyway).
        Window("Latent", id: "main") {
            Group {
                if let pending = model.pendingCatalogUpdate {
                    CatalogUpdateView(model: model, pending: pending)
                } else {
                    DarkroomRootView(model: model)
                        .onAppear {
                            LibraryKeys.install(model)
                            model.agent.serve(in: model.catalogStore.directory)
                            appDelegate.onOpenURLs = { urls in
                                model.importFiles(urls: urls, fromFinder: true)
                            }
                            appDelegate.onShouldTerminate = { model.shouldTerminate() }
                            appDelegate.onWillTerminate = { model.saveCatalogIfChangedSinceQuitting() }
                            appDelegate.quitsWithLastWindow = { model.quitsWithLastWindow }
                        }
                }
            }
            .preferredColorScheme(.dark)
            .frame(minWidth: 1180, minHeight: 720)
        }
        .defaultSize(width: 1460, height: 920)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(before: .toolbar) { ViewCommands(model: model) }
            CommandGroup(replacing: .newItem) { FileCommands(model: model) }
            CommandGroup(replacing: .undoRedo) { UndoCommands(model: model) }
            CommandGroup(after: .pasteboard) { FindCommands(model: model) }
            CommandMenu("Photo") { PhotoCommands(model: model) }
            CommandMenu("Darkroom") { DarkroomCommands(model: model) }
            CommandMenu("Stock") { StockCommands(model: model) }
        }

        Window("Stocks", id: StockWindowView.windowID) {
            StockWindowView(model: model, state: stockWindow)
                .preferredColorScheme(.dark)
        }
        .defaultSize(
            width: model.stockSettings.showInspector ? StockWindowGeometry.shownWidth : StockWindowGeometry.hiddenWidth,
            height: 690
        )
        .windowToolbarStyle(.unified)
        .windowResizability(.contentMinSize)
        // Next to a full-screen main window, not in a space of its own.
        .windowManagerRole(.associated)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        // The Stock menu opens it, not the Window menu as well.
        .commandsRemoved()

        Settings {
            LatentSettingsView(model: model)
        }
    }
}

// The content of each menu, as views of their own: all of it is disabled while an agent works, and tests can build them.

struct ViewCommands: View {
    let model: DarkroomViewModel

    var body: some View {
        Group {
            Button("Light Table") { model.library.switchTab(to: .lightTable) }
                .disabled(model.library.tab == .lightTable)
            Button("Darkroom") { model.library.switchTab(to: .darkroom) }
                .disabled(model.library.tab == .darkroom)
            Button("Export") { model.library.switchTab(to: .export) }
                .disabled(model.library.tab == .export)
            Toggle("Group by Day", isOn: Binding(
                get: { model.library.groupByDay }, set: { model.library.groupByDay = $0 }
            ))
            Divider()

            Button(model.showRollSidebar ? "Hide Sidebar" : "Show Sidebar") {
                model.showRollSidebar.toggle()
            }
            .keyboardShortcut("s", modifiers: [.command, .control])

            Button(model.showInspector ? "Hide Inspector" : "Show Inspector") {
                model.showInspector.toggle()
            }
            .keyboardShortcut("i", modifiers: [.command, .control])
            .disabled(model.library.tab == .export)

            Button(model.showInfoOverlay ? "Hide Render Info" : "Show Render Info") {
                model.showInfoOverlay.toggle()
            }
            .keyboardShortcut("i", modifiers: .command)

            Button(model.showHistogram ? "Hide Histogram" : "Show Histogram") {
                model.showHistogram.toggle()
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])

            Button(model.showWhiteBorder ? "Hide White Border" : "Show White Border") {
                model.showWhiteBorder.toggle()
            }
            .keyboardShortcut("b", modifiers: [])
            .disabled(model.library.tab != .darkroom || model.isCropping)

            Button(model.showFilmStrip ? "Hide Film Strip" : "Show Film Strip") {
                model.showFilmStrip.toggle()
            }
            .keyboardShortcut("f", modifiers: [.command, .option])
            .disabled(model.library.tab == .export)

            Divider()
        }
        .disabled(model.isLocked)
    }
}

struct FileCommands: View {
    let model: DarkroomViewModel

    var body: some View {
        Group {
            Button("Add Photos or Folder…") {
                model.presentOpenPanel()
            }
            .keyboardShortcut("o", modifiers: .command)

            Button("Merge HDR Brackets…") {
                model.presentMergeBracketsPanel()
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])

            Button("Load HDR Test Chart") {
                model.loadSyntheticChart()
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])

            Divider()

            Button("Save Darkroom Recipe…") {
                model.presentSaveRecipePanel()
            }
            .keyboardShortcut("s", modifiers: [.command, .option])

            Divider()

            Button("Develop Full-Res (Crystal)") {
                model.developFullResolution()
            }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(model.library.tab != .darkroom || !model.canDevelop)

            let export = model.exportCommand
            Button(export.title) { export.run?() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(export.run == nil)
        }
        .disabled(model.isLocked)
    }
}

struct UndoCommands: View {
    let model: DarkroomViewModel

    var body: some View {
        Group {
            let undo = model.undoCommand, redo = model.redoCommand
            Button(undo.title) { undo.run?() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(undo.run == nil)
            Button(redo.title) { redo.run?() }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(redo.run == nil)
        }
        .disabled(model.isLocked)
    }
}

struct FindCommands: View {
    let model: DarkroomViewModel

    var body: some View {
        Group {
            Divider()
            Button("Find") { LibraryKeys.focusSearch() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(model.library.tab != .lightTable)
        }
        .disabled(model.isLocked)
    }
}

struct PhotoCommands: View {
    let model: DarkroomViewModel

    var body: some View {
        Group {
            let library = model.library
            let none = library.targets.isEmpty
            Button("Select All Photos") { library.selectAll() }
                .disabled(library.tab != .lightTable || library.ids.isEmpty)
            Divider()
            Button("Pick") { library.setFlag(.pick) }.disabled(none)
            Button("Reject") { library.setFlag(.reject) }.disabled(none)
            Button("Unflag") { library.setFlag(nil) }.disabled(none)
            Menu("Stars") {
                ForEach(0...5, id: \.self) { n in
                    Button(n == 0 ? "None" : String(repeating: "★", count: n)) { library.setRating(n) }
                }
            }
            .disabled(none)
            Divider()
            let allAllowed = !none && library.targets.allSatisfy { library.frame($0)?.agentMayEdit == true }
            Toggle("Allow Agent Edits", isOn: Binding(
                get: { allAllowed },
                set: { _ in library.toggleAgentMayEdit() }
            ))
            .disabled(none || library.tab != .lightTable || !model.agent.isAllowed)
            Button("Undo Agent Edits") { library.undoAgentEdits() }
                .disabled(none || library.tab != .lightTable || !library.canUndoAgentEdits)
            Divider()
            Button("New Roll from Selection…") { library.newRoll(with: library.targets) }.disabled(none)
            Button("Read Lightroom Flags and Ratings") { model.importLightroomMarks(for: library.targets) }.disabled(none)
            Divider()
            Button("Remove…") { library.removeTargets() }.disabled(none)
        }
        .disabled(model.isLocked)
    }
}

struct DarkroomCommands: View {
    let model: DarkroomViewModel

    var body: some View {
        Group {
            // These act on the Darkroom's canvas. On the Light Table \ and Z are the loupe's, handled by LibraryKeys.
            let noCanvas = model.library.tab != .darkroom || model.isCropping
            // The R key itself is handled by LibraryKeys, which also keeps it out of text fields and the Light Table.
            Button(model.isCropping ? "Done Cropping" : "Crop & Tilt") {
                model.isCropping ? model.endCropSession(apply: true) : model.beginCrop()
            }
            // Not while the horizon line is showing: like the panel's Done, it would drop the line.
            .disabled(model.isCropping ? model.cropSession?.mode == .horizon : !model.canCrop)

            Divider()

            Button(model.microscopeEnabled ? "Hide Grain Microscope" : "Show Grain Microscope") {
                model.toggleMicroscope()
            }
            .keyboardShortcut("m", modifiers: [])
            .disabled(noCanvas)

            Button("Toggle Before / After") {
                model.toggleBeforeAfter()
            }
            .keyboardShortcut("\\", modifiers: [])
            .disabled(noCanvas)

            Button("Split Compare") {
                model.compareMode = (model.compareMode == .split) ? .after : .split
            }
            .keyboardShortcut("\\", modifiers: .shift)
            .disabled(noCanvas)

            Divider()

            Button("Copy Settings") {
                model.library.copyLook()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(model.library.targets.isEmpty)

            Button(model.copiedFromName.map { "Paste Settings from \($0)" } ?? "Paste Settings") {
                model.library.pasteLook()
            }
            .keyboardShortcut("v", modifiers: [.command, .shift])
            .disabled(model.copiedEdit == nil || model.library.targets.isEmpty)

            Button("Paste Without Exposure and White Balance") {
                model.library.pasteLook(withoutExposure: true)
            }
            .keyboardShortcut("v", modifiers: [.command, .shift, .option])
            .disabled(model.copiedEdit == nil || model.library.targets.isEmpty)

            Button("Reset Settings") {
                model.library.resetLook()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model.library.targets.isEmpty)

            Button("Build Missing Previews") {
                model.generateMissingPreviews()
            }
            .disabled(model.batchProgress != nil)

            Divider()

            Button("Zoom to Fit") {
                model.resetZoom()
            }
            .keyboardShortcut("0", modifiers: .command)
            .disabled(noCanvas)

            Button("Zoom 100%") {
                model.setZoom(pixelScale: 1)
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(noCanvas)

            Button("Zoom 200%") {
                model.setZoom(pixelScale: 2)
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(noCanvas)
        }
        .disabled(model.isLocked)
    }
}

struct StockCommands: View {
    let model: DarkroomViewModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            Button("Manage Stocks…") {
                // Here, not where it was last: that may be another space than a full-screen main window's.
                for window in NSApp.windows where window.isStockWindow { window.collectionBehavior.insert(.moveToActiveSpace) }
                openWindow(id: StockWindowView.windowID)
            }

            Divider()

            Button("Import Add-on (Stock / Paper / LUT / Recipe)…") {
                model.presentImportAddonPanel()
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])

            Button("Open Add-ons Folder") {
                model.openAddonsFolder()
            }

            Button("Reload Add-ons") {
                model.reloadAddons()
            }
        }
        .disabled(model.isLocked)
    }
}

/// A menu command that depends on the tab. `run` is nil when it is disabled.
struct TabCommand {
    let title: String
    let run: (@MainActor () -> Void)?
}

extension DarkroomViewModel {
    /// In crop mode ⌘Z steps back inside the session (one drag, ratio, angle or Level). In the Export tab the change would be out of sight.
    var undoCommand: TabCommand {
        if isLocked { return TabCommand(title: "Undo", run: nil) }
        if isCropping { return TabCommand(title: "Undo Crop Step", run: cropSession?.editor.canUndo == true ? cropUndo : nil) }
        return switch library.tab {
        case .lightTable: TabCommand(title: library.undoLabel.map { "Undo \($0)" } ?? "Undo", run: library.undoLabel == nil ? nil : library.undo)
        case .darkroom: TabCommand(title: undoMenuTitle, run: canUndo ? undo : nil)
        case .export: TabCommand(title: "Undo", run: nil)
        }
    }

    var redoCommand: TabCommand {
        if isLocked { return TabCommand(title: "Redo", run: nil) }
        if isCropping { return TabCommand(title: "Redo Crop Step", run: cropSession?.editor.canRedo == true ? cropRedo : nil) }
        return switch library.tab {
        case .lightTable: TabCommand(title: library.redoLabel.map { "Redo \($0)" } ?? "Redo", run: library.redoLabel == nil ? nil : library.redo)
        case .darkroom: TabCommand(title: redoMenuTitle, run: canRedo ? redo : nil)
        case .export: TabCommand(title: "Redo", run: nil)
        }
    }

    /// ⇧⌘E: the save dialog for the open photo, or the tab for the selected ones.
    var exportCommand: TabCommand {
        if isLocked { return TabCommand(title: "Export Image…", run: nil) }
        return switch library.tab {
        case .darkroom: TabCommand(title: "Export Image…", run: canDevelop ? presentExportPanel : nil)
        case .lightTable: TabCommand(title: "Export Photos…") { [library] in library.switchTab(to: .export) }
        case .export: TabCommand(title: "Export Photos…", run: nil)
        }
    }
}

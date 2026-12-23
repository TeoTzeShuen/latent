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
        NSApp.activate(ignoringOtherApps: true)
        drainPendingOpenURLs()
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

    var body: some Scene {
        // Single main window: Finder "Open With" of several files must not spawn a window per file
        // (all windows would share the one model anyway).
        Window("Latent", id: "main") {
            DarkroomRootView(model: model)
                .preferredColorScheme(.dark)
                .frame(minWidth: 1180, minHeight: 720)
                .onAppear {
                    LibraryKeys.install(model)
                    appDelegate.onOpenURLs = { urls in
                        model.importFiles(urls: urls, fromFinder: true)
                    }
                    appDelegate.onShouldTerminate = { model.shouldTerminate() }
                    appDelegate.onWillTerminate = { model.saveCatalogIfChangedSinceQuitting() }
                    appDelegate.quitsWithLastWindow = { model.quitsWithLastWindow }
                }
        }
        .defaultSize(width: 1460, height: 920)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(before: .toolbar) {
                Button("Light Table") { model.library.setTab(.lightTable) }
                    .disabled(model.library.tab == .lightTable)
                Button("Darkroom") { model.library.setTab(.darkroom) }
                    .disabled(model.library.tab == .darkroom)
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

                Button(model.showInfoOverlay ? "Hide Render Info" : "Show Render Info") {
                    model.showInfoOverlay.toggle()
                }
                .keyboardShortcut("i", modifiers: .command)

                Button(model.showHistogram ? "Hide Histogram" : "Show Histogram") {
                    model.showHistogram.toggle()
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])

                Button(model.showFilmStrip ? "Hide Film Strip" : "Show Film Strip") {
                    model.showFilmStrip.toggle()
                }
                .keyboardShortcut("f", modifiers: [.command, .option])

                Divider()
            }

            CommandGroup(replacing: .newItem) {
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

                Button("Import Add-on (Stock / Paper / LUT / Recipe)…") {
                    model.presentImportAddonPanel()
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])

                Button("Save Darkroom Recipe…") {
                    model.presentSaveRecipePanel()
                }
                .keyboardShortcut("s", modifiers: [.command, .option])

                Button("Open Add-ons Folder") {
                    model.openAddonsFolder()
                }

                Button("Reload Add-ons") {
                    model.reloadAddons()
                }

                Divider()

                Button("Develop Full-Res (Crystal)") {
                    model.developFullResolution()
                }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(model.library.tab != .darkroom || !model.canDevelop)

                Button("Export Image…") {
                    model.presentExportPanel()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(model.library.tab != .darkroom || !model.canDevelop)
            }

            CommandGroup(replacing: .undoRedo) {
                let library = model.library
                let onTable = library.tab == .lightTable
                // In crop mode ⌘Z steps back inside the session (one drag, ratio, angle or Level).
                let cropping = model.isCropping
                Button(cropping ? "Undo Crop Step" : onTable ? library.undoLabel.map { "Undo \($0)" } ?? "Undo" : model.undoMenuTitle) {
                    cropping ? model.cropUndo() : onTable ? library.undo() : model.undo()
                }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(cropping ? model.cropSession?.editor.canUndo != true : onTable ? library.undoLabel == nil : !model.canUndo)

                Button(cropping ? "Redo Crop Step" : onTable ? library.redoLabel.map { "Redo \($0)" } ?? "Redo" : model.redoMenuTitle) {
                    cropping ? model.cropRedo() : onTable ? library.redo() : model.redo()
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(cropping ? model.cropSession?.editor.canRedo != true : onTable ? library.redoLabel == nil : !model.canRedo)
            }

            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Find") { LibraryKeys.focusSearch() }
                    .keyboardShortcut("f", modifiers: .command)
                    .disabled(model.library.tab != .lightTable)
            }

            CommandMenu("Photo") {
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
                Button("New Roll from Selection…") { library.newRoll(with: library.targets) }.disabled(none)
                Button("Read Lightroom Flags and Ratings") { model.importLightroomMarks(for: library.targets) }.disabled(none)
                Divider()
                Button("Remove…") { library.removeTargets() }.disabled(none)
            }

            CommandMenu("Darkroom") {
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
        }

        Settings {
            LatentSettingsView(model: model)
        }
    }
}

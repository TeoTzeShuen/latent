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
    var onWillTerminate: (() -> Void)?
    private var pendingOpenURLs: [URL] = []

    private func drainPendingOpenURLs() {
        guard !pendingOpenURLs.isEmpty, let handler = onOpenURLs else { return }
        let urls = pendingOpenURLs
        pendingOpenURLs.removeAll()
        handler(urls)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        applyCustomIconIfPresent()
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

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// Loads the bundled `AppIcon.icns` or `AppIcon.png`, falling back to local workspace paths if present.
    private func applyCustomIconIfPresent() {
        let bundledCandidates: [URL?] = [
            Bundle.module.url(forResource: "AppIcon", withExtension: "icns", subdirectory: "Resources"),
            Bundle.module.url(forResource: "AppIcon", withExtension: "png", subdirectory: "Resources"),
            Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
            Bundle.main.url(forResource: "AppIcon", withExtension: "png")
        ]
        for case let url? in bundledCandidates {
            if let img = NSImage(contentsOf: url) {
                NSApp.applicationIconImage = img
                return
            }
        }

        let fm = FileManager.default
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        let candidates: [URL] = [
            cwd.appendingPathComponent("AppIcon.icns"),
            cwd.appendingPathComponent("AppIcon.png"),
            cwd.appendingPathComponent("Assets/AppIcon.icns"),
            cwd.appendingPathComponent("Assets/AppIcon.png"),
            cwd.appendingPathComponent("Sources/Latent/Resources/AppIcon.icns"),
            cwd.appendingPathComponent("Sources/Latent/Resources/AppIcon.png")
        ]
        for url in candidates where fm.fileExists(atPath: url.path) {
            if let img = NSImage(contentsOf: url) {
                NSApp.applicationIconImage = img
                return
            }
        }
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
                .frame(minWidth: 1120, minHeight: 720)
                .onAppear {
                    appDelegate.onOpenURLs = { urls in
                        model.importFiles(urls: urls)
                    }
                    appDelegate.onWillTerminate = {
                        model.saveCatalogNow()
                    }
                }
        }
        .defaultSize(width: 1460, height: 920)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(before: .toolbar) {
                Button(model.showRollSidebar ? "Hide Light Table" : "Show Light Table") {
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
                Button("Open RAW…") {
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
                .disabled(model.isDeveloping || model.isLoadingFrame || model.activeFrameID == nil)

                Button("Export Image…") {
                    model.presentExportPanel()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(model.isDeveloping || model.isLoadingFrame || model.activeFrameID == nil)
            }

            CommandGroup(replacing: .undoRedo) {
                Button(model.undoMenuTitle) {
                    model.undo()
                }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!model.canUndo)

                Button(model.redoMenuTitle) {
                    model.redo()
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!model.canRedo)
            }

            CommandMenu("Darkroom") {
                Button(model.microscopeEnabled ? "Hide Grain Microscope" : "Show Grain Microscope") {
                    model.toggleMicroscope()
                }
                .keyboardShortcut("m", modifiers: [])

                Button("Toggle Before / After") {
                    model.toggleBeforeAfter()
                }
                .keyboardShortcut("\\", modifiers: [])

                Button("Split Compare") {
                    model.compareMode = (model.compareMode == .split) ? .after : .split
                }
                .keyboardShortcut("\\", modifiers: .shift)

                Divider()

                Button("Copy Settings") {
                    model.copySettings()
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(model.activeFrameID == nil)

                Button(model.copiedFromName.map { "Paste Settings from \($0)" } ?? "Paste Settings") {
                    model.pasteSettings()
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])
                .disabled(!model.canPasteSettings)

                Button("Reset Settings") {
                    model.resetSettings()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(model.activeFrameID == nil)

                Button("Generate Missing Previews") {
                    model.generateMissingPreviews()
                }
                .disabled(model.batchProgress != nil || model.framesMissingPreviews.isEmpty)

                Divider()

                Button("Zoom to Fit") {
                    model.resetZoom()
                }
                .keyboardShortcut("0", modifiers: .command)

                Button("Zoom 100%") {
                    model.setZoom(1.0, actualPixels: true)
                }
                .keyboardShortcut("1", modifiers: .command)

                Button("Zoom 200%") {
                    model.setZoom(2.0, actualPixels: true)
                }
                .keyboardShortcut("2", modifiers: .command)
            }
        }

        Settings {
            LatentSettingsView(model: model)
        }
    }
}

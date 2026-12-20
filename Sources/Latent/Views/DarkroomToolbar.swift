import AppKit
import FilmSimCore
import SwiftUI

/// The main window's unified toolbar. Leading: (system sidebar toggle), compare, zoom (the window title follows them, as in Photomator).
/// Trailing: microscopes, history, export, the "…" menu and Develop.
struct DarkroomToolbar: ToolbarContent {
    @Bindable var model: DarkroomViewModel

    var body: some ToolbarContent {
        // The Light Table toggle is NavigationSplitView's own sidebar button.
        ToolbarItemGroup(placement: .navigation) {
            Toggle(isOn: beforeBinding) {
                Label("Before", systemImage: "rectangle.lefthalf.filled")
            }
            .help("Show the unprocessed scan (\\)")

            Toggle(isOn: splitBinding) {
                Label("Split", systemImage: "rectangle.split.2x1")
            }
            .help("Split before / after (⇧\\)")

            zoomControl
        }

        ToolbarItem(placement: .primaryAction) {
            ControlGroup {
                Toggle(isOn: microscopeBinding) {
                    Label("Grain Microscope", systemImage: "scope")
                }
                .help("Grain Microscope (M)")

                Toggle(isOn: cutawayBinding) {
                    Label("3D Cutaway", systemImage: "cube.transparent")
                }
                .help("3D Emulsion Cutaway")
                .disabled(model.activeFrameID == nil)
            }
        }

        // Separate items (not a ControlGroup) so the History popover anchors to its own button.
        ToolbarItem(placement: .primaryAction) {
            Button {
                model.showHistoryPopover.toggle()
            } label: {
                Label("History", systemImage: "clock.arrow.circlepath")
            }
            .help("Edit history (⌘Z / ⇧⌘Z)")
            .popover(isPresented: $model.showHistoryPopover, arrowEdge: .bottom) {
                HistoryList(model: model)
            }
        }

        ToolbarItem(placement: .primaryAction) {
            Button {
                model.presentExportPanel()
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .help("Export TIFF / PNG (⇧⌘E)")
            .disabled(model.isLoadingFrame || model.isDeveloping || model.activeFrameID == nil)
        }

        ToolbarItem(placement: .primaryAction) {
            moreMenu
        }

        ToolbarItem(placement: .primaryAction) {
            developButton
        }
    }

    // MARK: - Pieces

    private var zoomControl: some View {
        HStack(spacing: 4) {
            Button {
                model.stepZoom(in: false)
            } label: {
                Image(systemName: "minus")
            }
            .buttonStyle(.borderless)
            .help("Zoom out")
            .accessibilityLabel("Zoom out")

            Slider(value: $model.zoomSliderPosition, in: 0...1)
                .controlSize(.small)
                .frame(width: 90)
                .help("Zoom")
                .accessibilityLabel("Zoom")

            Button {
                model.stepZoom(in: true)
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .help("Zoom in")
            .accessibilityLabel("Zoom in")

            Menu {
                Button("Zoom to Fit") { model.resetZoom() }
                Button("100%") { model.setZoom(1.0, actualPixels: true) }
                Button("200%") { model.setZoom(2.0, actualPixels: true) }
            } label: {
                Text(model.zoomLabel)
                    .monospacedDigit()
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 46)
            .help("Zoom presets (⌘0 / ⌘1 / ⌘2)")
            .accessibilityLabel("Zoom presets, \(model.zoomLabel)")
        }
        .padding(.horizontal, 6)
    }

    private var moreMenu: some View {
        Menu {
            Button("Copy Settings") { model.copySettings() }
                .disabled(model.activeFrameID == nil)
            Button(model.copiedFromName.map { "Paste Settings from \($0)" } ?? "Paste Settings") { model.pasteSettings() }
                .disabled(!model.canPasteSettings)
            Button("Reset Settings") { model.resetSettings() }
                .disabled(model.activeFrameID == nil)
            Divider()
            Button("Save Darkroom Recipe…") { model.presentSaveRecipePanel() }
            Button("Import Add-on…") { model.presentImportAddonPanel() }
            Button("Open Add-ons Folder") { model.openAddonsFolder() }
            Button("Reload Add-ons") { model.reloadAddons() }
            Divider()
            Button("Generate Missing Previews") { model.generateMissingPreviews() }
                .disabled(model.batchProgress != nil || model.framesMissingPreviews.isEmpty)
        } label: {
            Label("More", systemImage: "ellipsis.circle")
        }
        .help("More actions")
    }

    @ViewBuilder
    private var developButton: some View {
        if model.isDeveloping {
            Button {
                model.cancelDevelop()
            } label: {
                Label("Cancel", systemImage: "xmark")
                    .labelStyle(.titleAndIcon)
            }
            .help("Cancel development")
        } else {
            Button {
                model.developFullResolution()
            } label: {
                Label("Develop", systemImage: "sparkles")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(AmberPillButtonStyle())
            .help("Develop the full-resolution crystal render (⌘D)")
            .disabled(model.isLoadingFrame || model.activeFrameID == nil)
        }
    }

    // MARK: - Bindings onto model actions

    private var beforeBinding: Binding<Bool> {
        Binding(
            get: { model.compareMode == .before },
            set: { model.compareMode = $0 ? .before : .after }
        )
    }

    private var splitBinding: Binding<Bool> {
        Binding(
            get: { model.compareMode == .split },
            set: { model.compareMode = $0 ? .split : .after }
        )
    }

    private var microscopeBinding: Binding<Bool> {
        Binding(
            get: { model.microscopeEnabled },
            set: { if $0 != model.microscopeEnabled { model.toggleMicroscope() } }
        )
    }

    /// The cutaway samples the 2D microscope's reticle and closes with it, so opening it turns the 2D microscope on.
    private var cutawayBinding: Binding<Bool> {
        Binding(
            get: { model.is3DMicroscopeOpen },
            set: { open in
                if open {
                    if !model.microscopeEnabled { model.toggleMicroscope() }
                    model.open3DMicroscope()
                } else {
                    model.close3DMicroscope()
                }
            }
        )
    }
}

extension DarkroomViewModel {
    /// Window title: the active frame's name.
    var windowTitle: String {
        activeFrame?.name ?? "Latent"
    }

    /// Window subtitle: full size · stock · readout.
    var windowSubtitle: String {
        guard let frame = activeFrame else { return "" }
        var parts: [String] = []
        if frame.fullWidth > 0 {
            parts.append("\(frame.fullWidth.formatted()) × \(frame.fullHeight.formatted())")
        }
        parts.append(activeStockName)
        parts.append(readoutDisplayName)
        return parts.joined(separator: " · ")
    }

    var readoutDisplayName: String {
        switch readout {
        case .scanner:
            return "Scanner"
        case .negative:
            return "Negative"
        case let .print(paperID):
            return loadedPapers.first(where: { $0.profile.id == paperID })?.profile.name ?? paperID
        case let .lut(id):
            return loadedLUTs.first(where: { $0.lut.id == id }).map { "LUT: \($0.lut.title)" } ?? id
        }
    }
}

/// Filled amber pill for the toolbar's Develop button. A custom style because the system toolbar restyles the built-in
/// prominent styles into plain glass buttons.
private struct AmberPillButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(Color.black.opacity(0.85))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(DarkroomTheme.amber.opacity(configuration.isPressed ? 0.75 : 1.0))
            )
            .opacity(isEnabled ? 1.0 : 0.4)
            .contentShape(Capsule())
    }
}

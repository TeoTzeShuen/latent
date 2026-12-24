import AppKit
import FilmSimCore
import SwiftUI

/// The main window's unified toolbar. Leading: (system sidebar toggle), compare, zoom (the window title follows them, as in Photomator).
/// Trailing: microscopes, history, export, the "…" menu and Develop.
/// Narrow windows need the room for Develop, which would end up in the overflow menu: there the tabs are icons, and in the narrowest only
/// the presets are left of the zoom.
struct DarkroomToolbar: ToolbarContent {
    @Bindable var model: DarkroomViewModel

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) { TabSwitch(library: model.library, isNarrow: model.isWindowNarrow) }.sharedBackgroundVisibility(.hidden)

        // The sidebar toggle is NavigationSplitView's own button.
        // Glass of its own, as for the tabs: the toolbar's bulges when it is clicked.
        ToolbarItem(placement: .navigation) {
            HStack(spacing: 2) {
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
            .toggleStyle(FlatToggleStyle())
            .disabled(model.isCropping)
            .padding(.leading, 3)
            .frame(height: 36)
            .glassEffect(.regular, in: Capsule())
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .primaryAction) {
            ControlGroup {
                Toggle(isOn: microscopeBinding) {
                    Label("Grain Microscope", systemImage: "scope")
                }
                .tint(DarkroomTheme.amberFill)
                .help("Grain Microscope (M)")

                Toggle(isOn: cutawayBinding) {
                    Label("3D Cutaway", systemImage: "cube.transparent")
                }
                .tint(DarkroomTheme.amberFill)
                .help("3D Emulsion Cutaway")
                .disabled(model.activeFrameID == nil)
            }
            .disabled(model.isCropping)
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
            .help("Export TIFF, PNG or JPEG (⇧⌘E)")
            .disabled(!model.canDevelop)
        }

        ToolbarItem(placement: .primaryAction) {
            moreMenu
        }

        ToolbarItem(placement: .primaryAction) {
            developButton
        }

        // Without this, macOS merges Develop into the inspector button's glass whenever it is disabled or shows Cancel.
        ToolbarSpacer(.fixed, placement: .primaryAction)

        ToolbarItem(placement: .primaryAction) {
            Button {
                model.showInspector.toggle()
            } label: {
                Label("Inspector", systemImage: "sidebar.trailing")
            }
            .help("Show or hide the inspector (⌃⌘I)")
        }
    }

    // MARK: - Pieces

    private var zoomControl: some View {
        HStack(spacing: 4) {
            if !model.isWindowTight {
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
                    .tint(DarkroomTheme.amber)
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
            }

            Menu {
                Button("Zoom to Fit") { model.resetZoom() }
                Button("100%") { model.setZoom(pixelScale: 1) }
                Button("200%") { model.setZoom(pixelScale: 2) }
                Divider()
                Toggle("White Border", isOn: $model.showWhiteBorder)
            } label: {
                if model.zoomLabel == "Fit" {
                    // An NSImage, because VoiceOver reads the image's description here and not SwiftUI's accessibility labels.
                    Image(nsImage: NSImage(systemSymbolName: "square.arrowtriangle.4.outward", accessibilityDescription: "Zoom presets, Fit")!)
                        .imageScale(.large)
                } else {
                    Text(model.zoomLabel)
                        .monospacedDigit()
                }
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
            Button("Build Missing Previews") { model.generateMissingPreviews() }
                .disabled(model.batchProgress != nil)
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
                    .foregroundStyle(model.canDevelop ? AnyShapeStyle(.black.opacity(0.85)) : AnyShapeStyle(.secondary))
            }
            .buttonStyle(.glassProminent)
            .tint(DarkroomTheme.amber)
            .help(model.exportJob != nil ? "Available when the export is done"
                : model.batch?.isRunning == true ? "Develop after the photo that is being exported (⌘D)"
                : "Develop the full-resolution crystal render (⌘D)")
            .disabled(!model.canDevelop)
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

/// An icon that turns amber when it is on, without the toolbar's press effect.
private struct FlatToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            configuration.label
                .labelStyle(.iconOnly)
                .font(.system(size: 15))
                .frame(width: 35, height: 28)
                .background(configuration.isOn ? DarkroomTheme.amberFill : .clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
}

extension DarkroomViewModel {
    /// Window title: the list's name, in the Darkroom the active frame's.
    var windowTitle: String {
        switch library.tab {
        case .lightTable: library.sourceTitle
        case .darkroom: activeFrame?.name ?? "Latent"
        case .export: "Export"
        }
    }

    /// Window subtitle: how many photos, in the Darkroom size of the picture (after any crop) · stock · readout.
    var windowSubtitle: String {
        switch library.tab {
        case .lightTable:
            let selected = library.selection.count
            return Self.photoCount(library.ids.count) + (selected > 0 ? " · \(selected) selected" : "")
        case .darkroom:
            return pictureSubtitle
        case .export:
            if let batch { return Self.photoCount(batch.photos.count + batch.leftOut.count) }
            let selected = library.selection.count, leftOut = selected - exportTab.exportableCount
            return Self.photoCount(selected) + (leftOut > 0 ? " · \(leftOut) can’t be exported" : "")
        }
    }

    private static func photoCount(_ count: Int) -> String { "\(count) photo\(count == 1 ? "" : "s")" }

    private var pictureSubtitle: String {
        guard let frame = activeFrame else { return "" }
        var parts: [String] = []
        if let size = frame.croppedSize {
            parts.append("\(size.width.formatted()) × \(size.height.formatted())")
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

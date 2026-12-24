import AppKit
import FilmSimCore
import SwiftUI
import UniformTypeIdentifiers

struct DarkroomRootView: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        NavigationSplitView(columnVisibility: sidebarVisibility) {
            Group {
                switch model.library.tab {
                case .lightTable, .export: LibrarySidebar(model: model)
                case .darkroom: FrameListSidebar(model: model)
                }
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 236, max: 340)
        } detail: {
            Group {
                switch model.library.tab {
                case .lightTable:
                    LightTableView(model: model)
                        .toolbar { LightTableToolbar(model: model) }
                case .darkroom:
                    darkroom
                        .toolbar { DarkroomToolbar(model: model) }
                case .export:
                    ExportTabView(model: model)
                        .toolbar { ExportToolbar(model: model) }
                }
            }
                .overlay { dropHighlight }
                .overlay(alignment: .top) { errorBanner }
                .navigationTitle(model.windowTitle)
                .navigationSubtitle(model.windowSubtitle)
        }
        .onGeometryChange(for: Bool.self, of: { $0.size.width < 1420 }, action: { model.isWindowNarrow = $0 })
        .onGeometryChange(for: Bool.self, of: { $0.size.width < 1290 }, action: { model.isWindowTight = $0 })
        // While an agent works, `AgentCover` takes the mouse; this is for tools that press controls without it.
        .disabled(model.isLocked)
        .accessibilityHidden(model.isLocked)
        .background(AgentLockSpot(model: model))
        .onDrop(of: [.fileURL], isTargeted: $model.isDropTargeted) { providers in
            handleFileDrop(providers: providers)
        }
    }

    /// The sidebar follows `showRollSidebar` (toolbar toggle, View menu ⌃⌘S).
    private var sidebarVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { model.showRollSidebar ? .all : .detailOnly },
            set: { model.showRollSidebar = ($0 != .detailOnly) }
        )
    }

    @ViewBuilder
    private var dropHighlight: some View {
        if model.isDropTargeted, !model.isLocked {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(DarkroomTheme.amber, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                .background(DarkroomTheme.amber.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                .padding(14)
                .overlay {
                    Label("Drop RAW files, folders or add-ons", systemImage: "film.stack")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DarkroomTheme.amber)
                        .floatingCapsule()
                }
                .allowsHitTesting(false)
        }
    }

    private var errorBanner: some View {
        VStack(spacing: 8) {
            // Names photos and files, so it can be long.
            if let warning = model.catalogWarning { banner(warning, lines: 8) { model.catalogWarning = nil } }
            if let err = model.errorMessage { banner(err, lines: 3) { model.errorMessage = nil } }
        }
        .padding(.top, 12)
        .padding(.horizontal, 16)
    }

    private func banner(_ text: String, lines: Int, dismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.octagon.fill")
                .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.35))
            Text(text)
                .lineLimit(lines)
            Button(action: dismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
            .accessibilityLabel("Dismiss")
        }
        .font(.system(size: 11.5))
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        // A capsule for one line; its ends would cut into the text of many.
        .floatingBackground(RoundedRectangle(cornerRadius: 14))
        .frame(maxWidth: 620)
    }

    private var darkroom: some View {
        ZStack {
            canvas

            if model.activeFrameID == nil {
                VStack(spacing: 10) {
                    Text("No photo open")
                        .font(.system(size: 15, weight: .semibold))
                    Button("Choose One on the Light Table") { model.library.switchTab(to: .lightTable) }
                }
            }

            if model.isDecodingRaw {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Decoding linear RAW…")
                }
                .font(.system(size: 12))
                .floatingCapsule()
            }
        }
        .overlay(alignment: .topLeading) {
            if model.effectiveShowHistogram, let histogram = model.histogram, model.activeFrameID != nil {
                HistogramOverlay(histogram: histogram)
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if model.effectiveMicroscope {
                GrainMicroscopePanel(model: model)
                    .frame(width: 300)
                    .padding(12)
            }
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 10) {
                if let session = model.cropSession {
                    if session.mode == .horizon {
                        HorizonCapsule(model: model, session: session)
                    } else if session.isRotating {
                        RotationReadout(text: session.angleText)
                    }
                }
                CanvasProgressCapsules(model: model)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
        }
        .overlay(alignment: .bottomLeading) {
            if model.showInfoOverlay {
                RenderInfoOverlay(model: model)
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { UnsavedNotice(model: model) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.effectiveShowFilmStrip {
                FilmStripView(model: model, tab: .darkroom)
            }
        }
        .inspector(isPresented: inspectorPresented) {
            InspectorSidebar(model: model)
                .inspectorColumnWidth(min: 280, ideal: 300, max: 380)
        }
    }

    /// Crop mode opens the inspector for the crop controls and closes it again afterwards, without changing the setting
    /// that is saved.
    private var inspectorPresented: Binding<Bool> {
        Binding(
            get: { model.effectiveShowInspector },
            set: { if !model.isCropping { model.showInspector = $0 } }
        )
    }

    /// The photo, drawn across the whole window behind the toolbar and panels. The safe area says which edges they cover.
    private var canvas: some View {
        GeometryReader { geo in
            let session = model.cropSession
            // `geo` is the free area: what the toolbar and panels leave.
            let border = model.effectiveWhiteBorder ? ViewportLayout.borderWidth(freeArea: geo.size) : 0
            let insets = canvasInsets(geo.safeAreaInsets, cropping: session != nil, border: border)
            let held = model.heldCanvas
            let transform = held?.transform ?? model.transform
            MetalViewportRepresentable(
                context: model.metalContext,
                afterTexture: model.displayedAfterTexture,
                beforeTexture: model.displayedBeforeTexture,
                // Crop mode shows the whole photo, turned, at fit; the zoom the user had is kept for afterwards.
                transform: session == nil ? transform : ViewportTransform(),
                compareMode: model.effectiveCompareMode,
                splitX: model.splitX,
                beforeGain: held?.beforeGain ?? model.beforeGain,
                nearestFilter: session == nil && transform.zoom > 4.0,
                interactionEnabled: session == nil && held == nil,
                maxZoom: model.maxZoom,
                insets: insets,
                borderWidth: border,
                microscopeActive: model.effectiveMicroscope,
                microscopeCenter: model.microscopeCenter,
                microscopeFovFraction: model.microscopeFovFraction,
                crop: session != nil ? nil : held != nil ? held?.crop : model.crop,
                editDegrees: session?.displayedDegrees,
                onTransformChange: { model.transform = $0 },
                onSplitXChange: { model.splitX = $0 },
                onMicroscopePoint: { x, y in
                    model.setMicroscopePoint(normX: x, normY: y)
                },
                onViewportSizeChange: { size, scale in
                    model.viewportSize = size
                    model.viewportScale = scale
                }
            )
            .ignoresSafeArea()
            if let preview = model.loadingPreview {
                loadingPicture(preview, in: geo, insets: insets, border: border)
            }
            if let session {
                CropOverlayRepresentable(
                    session: session, editor: session.editor, mode: session.mode, horizon: session.horizon,
                    degrees: session.displayedDegrees, isRotating: session.isRotating,
                    animating: session.animatedDegrees != nil, insets: insets
                )
                .ignoresSafeArea()
            }
        }
    }

    /// The saved preview where the photo will be. The canvas below is empty meanwhile.
    private func loadingPicture(_ image: CGImage, in geo: GeometryProxy, insets: ViewportLayout.Insets, border: CGFloat) -> some View {
        let covered = geo.safeAreaInsets
        let frame = ViewportLayout(
            canvasSize: CGSize(
                width: geo.size.width + covered.leading + covered.trailing, height: geo.size.height + covered.top + covered.bottom
            ),
            insets: insets, imageSize: CGSize(width: image.width, height: image.height),
            zoom: model.transform.zoom, pan: model.transform.pan
        ).imageFrame
        return Image(decorative: image, scale: 1)
            .resizable()
            .interpolation(.high)
            .frame(width: frame.width, height: frame.height)
            .padding(border)
            .background(border > 0 ? Color.white : .clear)
            .position(x: frame.midX, y: frame.midY)
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }

    /// Covered edges plus a small margin, so the fitted photo doesn't touch the panels. A white border takes its width and a wider
    /// margin. Crop mode keeps more room for the handles and for the capsule at the bottom.
    func canvasInsets(_ safeArea: EdgeInsets, cropping: Bool = false, border: CGFloat = 0) -> ViewportLayout.Insets {
        let margin: CGFloat = cropping ? 36 : border > 0 ? 24 + border : 8
        if cropping {
            return ViewportLayout.Insets(
                top: safeArea.top + margin, left: safeArea.leading + margin,
                bottom: safeArea.bottom + margin + 44, right: safeArea.trailing + margin
            )
        }
        return ViewportLayout.Insets(
            top: safeArea.top + margin,
            left: safeArea.leading + margin,
            bottom: safeArea.bottom + margin,
            right: safeArea.trailing + margin
        )
    }

    private func handleFileDrop(providers: [NSItemProvider]) -> Bool {
        let group = DispatchGroup()
        let collector = DroppedURLCollector()

        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    if let data = item as? Data,
                       let url = URL(dataRepresentation: data, relativeTo: nil) {
                        collector.append(url)
                    } else if let url = item as? URL {
                        collector.append(url)
                    }
                }
            }
        }

        group.notify(queue: .main) {
            let urls = collector.urls()
            if !urls.isEmpty {
                model.importFiles(urls: urls)
            }
        }
        return true
    }
}

private final class DroppedURLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URL] = []

    func append(_ url: URL) {
        // Finder may hand over file reference URLs (`file:///.file/id=...`); convert to a path URL first.
        let resolved = ((url as NSURL).filePathURL ?? url).standardizedFileURL
        lock.lock()
        items.append(resolved)
        lock.unlock()
    }

    func urls() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

/// Why changes aren't being saved. Has its own strip above the photos, so that it can stay without covering anything; each tab
/// reserves it inside its inspector, which doesn't pass a safe area on.
struct UnsavedNotice: View {
    let model: DarkroomViewModel

    var body: some View {
        if let reason = model.unsavedReason {
            Label {
                Text(reason).lineLimit(3)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(DarkroomTheme.amber)
            }
            .font(.system(size: 11.5))
            .floatingCapsule()
            .padding(.vertical, 6)
            .padding(.horizontal, 16)
        }
    }
}

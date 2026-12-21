import AppKit
import FilmSimCore
import SwiftUI
import UniformTypeIdentifiers

struct DarkroomRootView: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        NavigationSplitView(columnVisibility: sidebarVisibility) {
            Group {
                if model.library.tab == .lightTable {
                    LibrarySidebar(model: model)
                } else {
                    FrameListSidebar(model: model)
                }
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 236, max: 340)
        } detail: {
            Group {
                if model.library.tab == .lightTable {
                    LightTableView(model: model)
                        .toolbar { LightTableToolbar(model: model) }
                } else {
                    darkroom
                        .toolbar { DarkroomToolbar(model: model) }
                }
            }
                .overlay { dropHighlight }
                .overlay(alignment: .top) { errorBanner }
                .navigationTitle(model.windowTitle)
                .navigationSubtitle(model.windowSubtitle)
        }
        .onGeometryChange(for: Bool.self, of: { $0.size.width < 1330 }, action: { model.isWindowNarrow = $0 })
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
        if model.isDropTargeted {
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

    @ViewBuilder
    private var errorBanner: some View {
        if let err = model.errorMessage {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.35))
                Text(err)
                    .lineLimit(3)
                Button {
                    model.errorMessage = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Dismiss")
                .accessibilityLabel("Dismiss")
            }
            .font(.system(size: 11.5))
            .floatingCapsule()
            .frame(maxWidth: 620)
            .padding(.top, 12)
            .padding(.horizontal, 16)
        }
    }

    private var darkroom: some View {
        ZStack {
            canvas

            if model.activeFrameID == nil {
                VStack(spacing: 10) {
                    Text("No photo open")
                        .font(.system(size: 15, weight: .semibold))
                    Button("Choose One on the Light Table") { model.library.setTab(.lightTable) }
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
            if model.showHistogram, let histogram = model.histogram, model.activeFrameID != nil {
                HistogramOverlay(histogram: histogram)
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if model.microscopeEnabled {
                GrainMicroscopePanel(model: model)
                    .frame(width: 300)
                    .padding(12)
            }
        }
        .overlay(alignment: .bottom) {
            CanvasProgressCapsules(model: model)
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
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.showFilmStrip {
                FilmStripView(model: model)
            }
        }
        .inspector(isPresented: $model.showInspector) {
            InspectorSidebar(model: model)
                .inspectorColumnWidth(min: 280, ideal: 300, max: 380)
        }
    }

    /// The photo, drawn across the whole window behind the toolbar and panels. The safe area says which edges they cover.
    private var canvas: some View {
        GeometryReader { geo in
            MetalViewportRepresentable(
                context: model.metalContext,
                afterTexture: model.displayedAfterTexture,
                beforeTexture: model.displayedBeforeTexture,
                transform: model.transform,
                compareMode: model.compareMode,
                splitX: model.splitX,
                beforeGain: model.beforeGain,
                nearestFilter: model.transform.zoom > 4.0,
                interactionEnabled: true,
                insets: canvasInsets(geo.safeAreaInsets),
                microscopeActive: model.microscopeEnabled,
                microscopeCenter: model.microscopeCenter,
                microscopeFovFraction: model.microscopeFovFraction,
                onTransformChange: { model.transform = $0 },
                onSplitXChange: { model.splitX = $0 },
                onMicroscopePoint: { x, y in
                    model.setMicroscopePoint(normX: x, normY: y)
                },
                onViewportSizeChange: { model.viewportSize = $0 }
            )
            .ignoresSafeArea()
        }
    }

    /// Covered edges plus a small margin, so the fitted photo doesn't touch the panels.
    private func canvasInsets(_ safeArea: EdgeInsets) -> ViewportLayout.Insets {
        let margin: CGFloat = 8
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

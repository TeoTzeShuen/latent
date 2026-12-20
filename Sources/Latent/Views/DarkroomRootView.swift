import AppKit
import FilmSimCore
import SwiftUI
import UniformTypeIdentifiers

struct DarkroomRootView: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        NavigationSplitView(columnVisibility: sidebarVisibility) {
            LightTableSidebar(model: model)
                .navigationSplitViewColumnWidth(min: 210, ideal: 236, max: 340)
        } detail: {
            detail
                .background(DarkroomTheme.panelBg)
                .toolbar {
                    DarkroomToolbar(model: model)
                }
                .navigationTitle(model.windowTitle)
                .navigationSubtitle(model.windowSubtitle)
        }
        .tint(DarkroomTheme.amber)
        .onDrop(of: [.fileURL], isTargeted: $model.isDropTargeted) { providers in
            handleFileDrop(providers: providers)
        }
    }

    /// The Light Table column follows `showRollSidebar` (toolbar toggle, View menu ⌃⌘S).
    private var sidebarVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { model.showRollSidebar ? .all : .detailOnly },
            set: { model.showRollSidebar = ($0 != .detailOnly) }
        )
    }

    private var detail: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    ZStack {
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

                        if model.isDecodingRaw {
                            ProgressView("Decoding linear RAW…")
                                .padding(.horizontal, 18)
                                .padding(.vertical, 12)
                                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                        }

                        if model.isDropTargeted {
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(DarkroomTheme.amber, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                                .background(DarkroomTheme.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                                .padding(14)
                                .overlay {
                                    Label("Drop RAW files to load onto Light Table", systemImage: "film.stack")
                                        .font(.headline)
                                        .foregroundStyle(DarkroomTheme.amber)
                                        .padding(12)
                                        .background(.black.opacity(0.75), in: Capsule())
                                }
                                .allowsHitTesting(false)
                        }

                        if let err = model.errorMessage {
                            VStack {
                                HStack(spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                    Text(err)
                                        .font(.caption)
                                        .lineLimit(2)
                                    Button("Dismiss") { model.errorMessage = nil }
                                        .buttonStyle(.borderless)
                                        .font(.caption.weight(.semibold))
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
                                .padding(.top, 10)
                                Spacer()
                            }
                        }
                    }
                    .overlay(alignment: .bottom) {
                        CanvasProgressCapsules(model: model)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 14)
                    }
                    .overlay(alignment: .topTrailing) {
                        if model.showInfoOverlay {
                            RenderInfoOverlay(model: model)
                                .padding(12)
                                .allowsHitTesting(false)
                        }
                    }

                    if model.microscopeEnabled {
                        Divider().overlay(DarkroomTheme.subtleBorder)
                        GrainMicroscopePanel(model: model)
                            .frame(width: 356)
                    }
                }

                if model.showFilmStrip {
                    FilmStripView(model: model)
                }
            }

            InspectorSidebar(model: model)
                .frame(width: 292)
                .padding(.vertical, 8)
                .padding(.horizontal, 8)
        }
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

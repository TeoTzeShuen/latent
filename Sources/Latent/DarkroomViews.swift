import AppKit
import FilmSimCore
import SwiftUI
import UniformTypeIdentifiers

private enum DarkroomTheme {
    static let amber = Color(red: 0.95, green: 0.67, blue: 0.25)
    static let panelBg = Color(red: 0.10, green: 0.10, blue: 0.115)
    static let cardBg = Color(red: 0.145, green: 0.145, blue: 0.165)
    static let subtleBorder = Color.white.opacity(0.08)
}

struct DarkroomRootView: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        HStack(spacing: 0) {
            if model.showRollSidebar {
                LightTableSidebar(model: model)
                    .frame(width: 224)
                Divider().overlay(DarkroomTheme.subtleBorder)
            }

            VStack(spacing: 0) {
                ViewportToolbar(model: model, showRollSidebar: $model.showRollSidebar)
                Divider().overlay(DarkroomTheme.subtleBorder)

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

                    if model.microscopeEnabled {
                        Divider().overlay(DarkroomTheme.subtleBorder)
                        GrainMicroscopePanel(model: model)
                            .frame(width: 356)
                    }
                }

                Divider().overlay(DarkroomTheme.subtleBorder)
                TelemetryStatusBar(model: model)
            }

            Divider().overlay(DarkroomTheme.subtleBorder)

            InspectorSidebar(model: model)
                .frame(width: 304)
        }
        .background(DarkroomTheme.panelBg)
        .onDrop(of: [.fileURL], isTargeted: $model.isDropTargeted) { providers in
            handleFileDrop(providers: providers)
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

// MARK: - Left Sidebar (Light Table / Film Roll)

private struct LightTableSidebar: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("Light Table", systemImage: "film.stack")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer()
                Button {
                    model.presentMergeBracketsPanel()
                } label: {
                    Image(systemName: "square.stack.3d.up")
                }
                .buttonStyle(.borderless)
                .help("Merge Exposure Brackets to HDR (⇧⌘M)")

                Button {
                    model.presentOpenPanel()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help("Open Camera RAW (⌘O)")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)

            Divider().overlay(DarkroomTheme.subtleBorder)

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(model.frames) { frame in
                        let isSelected = frame.id == model.activeFrameID
                        Button {
                            model.selectFrame(frame.id)
                        } label: {
                            HStack(spacing: 10) {
                                if let thumbnail = model.thumbnails[frame.id] {
                                    Image(nsImage: thumbnail)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 44, height: 32)
                                        .clipped()
                                        .clipShape(RoundedRectangle(cornerRadius: 3))
                                        .opacity(frame.isOffline ? 0.5 : 1)
                                } else {
                                    Image(systemName: frame.sourceURL == nil ? "checkerboard.rectangle" : "camera.aperture")
                                        .font(.system(size: 15))
                                        .foregroundStyle(isSelected ? DarkroomTheme.amber : .secondary)
                                        .frame(width: 44, height: 32)
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(frame.name)
                                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .opacity(frame.isOffline ? 0.5 : 1)

                                    HStack(spacing: 6) {
                                        if frame.fullWidth > 0 {
                                            Text("\(frame.fullWidth)×\(frame.fullHeight)")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        }
                                        if frame.isDeveloped {
                                            Text("CRYSTAL")
                                                .font(.system(size: 9, weight: .bold))
                                                .foregroundStyle(DarkroomTheme.amber)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(DarkroomTheme.amber.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
                                        }
                                        if frame.isOffline {
                                            Text("OFFLINE")
                                                .font(.system(size: 9, weight: .bold))
                                                .foregroundStyle(Color.red.opacity(0.85))
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(Color.red.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
                                        }
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(isSelected ? DarkroomTheme.cardBg : Color.clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .strokeBorder(isSelected ? DarkroomTheme.amber.opacity(0.45) : Color.clear, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Copy Settings") {
                                model.copySettings(from: frame.id)
                            }
                            Button("Paste Settings") {
                                model.pasteSettings(to: frame.id)
                            }
                            .disabled(model.copiedEdit == nil)
                            Button("Reset Settings") {
                                model.resetSettings(for: frame.id)
                            }
                            Divider()
                            if frame.isOffline {
                                Button("Locate…") {
                                    model.locateFrame(frame.id)
                                }
                            }
                            Button("Remove from Light Table") {
                                model.removeFrame(frame.id)
                            }
                        }
                    }
                }
                .padding(10)
            }

            Divider().overlay(DarkroomTheme.subtleBorder)

            VStack(spacing: 8) {
                Button {
                    model.presentOpenPanel()
                } label: {
                    Label("Open RAW…", systemImage: "folder.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.regular)

                Button {
                    model.loadSyntheticChart()
                } label: {
                    Label("HDR Test Chart", systemImage: "sun.max.trianglebadge.exclamationmark")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }
            .padding(12)
        }
        .background(DarkroomTheme.panelBg)
    }
}

// MARK: - Top Viewport Toolbar

private struct ViewportToolbar: View {
    @Bindable var model: DarkroomViewModel
    @Binding var showRollSidebar: Bool

    var body: some View {
        HStack(spacing: 12) {
            Button {
                showRollSidebar.toggle()
            } label: {
                Image(systemName: "sidebar.left")
            }
            .buttonStyle(.borderless)
            .help("Toggle Light Table")

            Divider().frame(height: 16)

            Picker("Compare", selection: $model.compareMode) {
                ForEach(CompareMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 174)

            Spacer()

            HStack(spacing: 6) {
                Button("Fit") { model.resetZoom() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("100%") { model.setZoom(1.0, actualPixels: true) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("200%") { model.setZoom(2.0, actualPixels: true) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                Text(String(format: "%.1f×", model.transform.zoom))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 38, alignment: .trailing)
            }

            Divider().frame(height: 16)

            Button {
                model.toggleMicroscope()
            } label: {
                Label("Microscope", systemImage: "scope")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.borderedProminent)
            .tint(model.microscopeEnabled ? DarkroomTheme.amber : Color.white.opacity(0.12))
            .foregroundStyle(model.microscopeEnabled ? .black : .primary)
            .controlSize(.small)
            .help("Toggle live sub-micron Silver Halide Grain Microscope (M)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(DarkroomTheme.panelBg)
    }
}

// MARK: - Grain Microscope Panel

private struct GrainMicroscopePanel: View {
    @Bindable var model: DarkroomViewModel

    private var pitchUmPerPx: Float {
        (model.microscopeFovMm * 1000.0) / 512.0
    }

    private var scaleBarUm: Float {
        model.microscopeFovMm <= 0.45 ? 50.0 : 100.0
    }

    private var scaleBarFraction: CGFloat {
        CGFloat(min(0.6, scaleBarUm / max(model.microscopeFovMm * 1000.0, 1.0)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Grain Microscope", systemImage: "scope")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DarkroomTheme.amber)
                    .textCase(.uppercase)
                Spacer()
                if model.isRenderingMicroscope {
                    ProgressView().controlSize(.mini)
                }
                Button {
                    model.open3DMicroscope()
                } label: {
                    Label("3D", systemImage: "cube.transparent")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .tint(model.is3DMicroscopeOpen ? DarkroomTheme.amber : Color.white.opacity(0.14))
                .foregroundStyle(model.is3DMicroscopeOpen ? .black : .primary)
                .help("Open 3D Emulsion Cutaway Window")
                Button {
                    model.microscopeEnabled = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderless)
            }

            ZStack(alignment: .bottomLeading) {
                MetalViewportRepresentable(
                    context: model.metalContext,
                    afterTexture: model.microscopeTexture,
                    beforeTexture: nil,
                    transform: ViewportTransform(),
                    compareMode: .after,
                    nearestFilter: false,
                    interactionEnabled: false
                )
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(DarkroomTheme.amber.opacity(0.35), lineWidth: 1)
                )

                // Physical micron scale bar + live 3D cutaway patch border overlay
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        if model.is3DMicroscopeOpen {
                            let rect = model.microscope3DRectIn2D
                            let boxW = max(6.0, rect.width * geo.size.width)
                            let boxH = max(6.0, rect.height * geo.size.height)
                            let boxX = rect.origin.x * geo.size.width
                            let boxY = rect.origin.y * geo.size.height
                            let labelAbove = boxY >= 20.0

                            // Crisp double-stroked optical border around the exact 3D micro-patch
                            Rectangle()
                                .stroke(Color.black.opacity(0.75), lineWidth: 3.0)
                                .frame(width: boxW, height: boxH)
                                .overlay(
                                    Rectangle()
                                        .stroke(DarkroomTheme.amber, lineWidth: 1.5)
                                )
                                .position(x: boxX + boxW * 0.5, y: boxY + boxH * 0.5)

                            Text(String(format: "3D %.0f µm", model.microscope3DFovUm))
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1.5)
                                .background(DarkroomTheme.amber, in: RoundedRectangle(cornerRadius: 3))
                                .shadow(color: .black.opacity(0.65), radius: 2)
                                .position(
                                    x: min(max(boxX + boxW * 0.5, 34.0), geo.size.width - 34.0),
                                    y: labelAbove ? (boxY - 10.0) : (boxY + boxH + 10.0)
                                )
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(Int(scaleBarUm)) µm")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white)
                                .shadow(color: .black, radius: 2)
                            Rectangle()
                                .fill(DarkroomTheme.amber)
                                .frame(width: max(24, geo.size.width * scaleBarFraction), height: 2.5)
                                .shadow(color: .black, radius: 2)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    }
                }
                .allowsHitTesting(false)
            }
            .aspectRatio(1, contentMode: .fit)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Field of View")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "%.2f mm • %.2f µm/px", model.microscopeFovMm, pitchUmPerPx))
                        .font(.system(size: 11, design: .monospaced))
                }
                Slider(value: $model.microscopeFovMm, in: 0.15...0.80, step: 0.01)
                    .tint(DarkroomTheme.amber)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Film Position")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "X %.1f%%  Y %.1f%%", model.microscopeCenter.x * 100, model.microscopeCenter.y * 100))
                        .font(.system(size: 11, design: .monospaced))
                }
                if let m = model.microscopeMetrics {
                    HStack {
                        Text("Patch Crystals")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(DarkroomViewModel.formatCrystals(m.simulatedCrystals)) • \(DarkroomViewModel.formatMs(m.gpuMilliseconds))")
                            .font(.system(size: 11, design: .monospaced))
                    }
                }
            }
            .padding(10)
            .background(DarkroomTheme.cardBg, in: RoundedRectangle(cornerRadius: 8))

            Text("Click or drag anywhere on the frame to move the optical reticle. Hold Option to pan while zoomed.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Spacer()
        }
        .padding(14)
        .background(DarkroomTheme.panelBg)
    }
}

// MARK: - Bottom Telemetry Bar

private struct TelemetryStatusBar: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        HStack(spacing: 12) {
            if let gpu = model.gpuInfo {
                Label(gpu.name, systemImage: "cpu")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            if let batch = model.batchProgress {
                Divider().frame(height: 14)
                HStack(spacing: 8) {
                    ProgressView(value: Double(batch.done), total: Double(max(batch.total, 1)))
                        .progressViewStyle(.linear)
                        .tint(DarkroomTheme.amber)
                        .frame(width: 150)
                    Text("Generating previews \(batch.done)/\(batch.total)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(DarkroomTheme.amber)
                    Button("Cancel") {
                        model.cancelBatchPreviews()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            if model.isDeveloping {
                Divider().frame(height: 14)
                HStack(spacing: 8) {
                    ProgressView(value: Double(model.developProgress), total: 1.0)
                        .progressViewStyle(.linear)
                        .tint(DarkroomTheme.amber)
                        .frame(width: 150)
                    Text("\(model.developBannerText) \(Int(model.developProgress * 100))%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(DarkroomTheme.amber)
                    Button("Cancel") {
                        model.cancelDevelop()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            } else if let notice = model.statusNotice {
                Divider().frame(height: 14)
                Text(notice)
                    .font(.system(size: 11))
                    .foregroundStyle(DarkroomTheme.amber)
                    .lineLimit(1)
            }

            Spacer()

            if let m = model.lastMetrics {
                HStack(spacing: 10) {
                    Text(model.showingFullRes ? "FULL-RES CRYSTAL" : "PROXY \(m.width)×\(m.height)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(model.showingFullRes ? DarkroomTheme.amber : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (model.showingFullRes ? DarkroomTheme.amber.opacity(0.16) : Color.white.opacity(0.06)),
                            in: RoundedRectangle(cornerRadius: 4)
                        )

                    Text(DarkroomViewModel.formatMs(m.gpuMilliseconds) + " GPU")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)

                    if m.simulatedCrystals > 0 {
                        Text(DarkroomViewModel.formatCrystals(m.simulatedCrystals))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(DarkroomTheme.panelBg)
    }
}

// MARK: - Right Inspector

private struct InspectorSidebar: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    stockSection
                    mediumSection
                    exposureColorSection
                    opticsChemistrySection
                    grainSection
                    historySection
                    recipesAndAddonsSection
                }
                .padding(14)
            }

            Divider().overlay(DarkroomTheme.subtleBorder)

            VStack(spacing: 8) {
                if model.isDeveloping {
                    Button(role: .destructive) {
                        model.cancelDevelop()
                    } label: {
                        Label("Cancel Development", systemImage: "xmark.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                } else {
                    Button {
                        model.developFullResolution()
                    } label: {
                        Label("Develop Full-Res (Crystal)", systemImage: "sparkles")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DarkroomTheme.amber)
                    .foregroundStyle(.black)
                    .controlSize(.large)
                    .disabled(model.isLoadingFrame || model.activeFrameID == nil)
                }

                Button {
                    model.presentExportPanel()
                } label: {
                    Label("Export TIFF / PNG…", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.regular)
                .disabled(model.isLoadingFrame || model.isDeveloping || model.activeFrameID == nil)
            }
            .padding(14)
        }
        .background(DarkroomTheme.panelBg)
    }

    private var stockSection: some View {
        InspectorGroup(title: "Film Stock") {
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Button {
                        model.presentImportAddonPanel()
                    } label: {
                        Label("Import…", systemImage: "plus")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Import a .latentstock, .latentpaper, .cube LUT, or .latentrecipe")

                    Button {
                        model.openAddonsFolder()
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Open Add-ons folder in Finder")

                    Button {
                        model.reloadAddons()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Reload installed add-ons")

                    Spacer()

                    Text("\(model.loadedStocks.count)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                ForEach(model.loadedStocks, id: \.profile.id) { item in
                    let stock = item.profile
                    let selected = (stock.id == model.stockID)
                    Button {
                        model.stockID = stock.id
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Text(stock.name)
                                        .font(.system(size: 12, weight: .semibold))
                                        .lineLimit(1)
                                    if item.source.isUser {
                                        Text("USER")
                                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                                            .foregroundStyle(DarkroomTheme.amber)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(DarkroomTheme.amber.opacity(0.16), in: RoundedRectangle(cornerRadius: 3))
                                    }
                                }
                                Text("ISO \(stock.iso) • \(Int(stock.balancedKelvin))K • RMS \(String(format: "%.1f", stock.grain.targetRMS48))")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(stock.kind == .bwNegative ? "B&W" : (stock.kind == .colorReversal ? "E-6" : (stock.balancedKelvin < 4000 ? "T" : "D")))
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(selected ? .black : .secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    selected ? DarkroomTheme.amber : Color.white.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 4)
                                )
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(selected ? DarkroomTheme.cardBg : Color.white.opacity(0.03))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .strokeBorder(selected ? DarkroomTheme.amber.opacity(0.65) : DarkroomTheme.subtleBorder, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Export as .latentstock Template…") {
                            model.exportStockTemplate(stockID: stock.id)
                        }
                        if let fileURL = item.source.fileURL {
                            Divider()
                            Button("Reveal in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                            }
                            Button("Remove User Stock", role: .destructive) {
                                model.removeUserAddon(at: fileURL)
                            }
                        }
                    }
                }

                if let firstWarn = model.addonWarnings.first {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(DarkroomTheme.amber)
                        Text("\(model.addonWarnings.count) add-on issue(s): \(firstWarn.fileName) — \(firstWarn.message)")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DarkroomTheme.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                }
            }
        }
    }

    private var mediumSection: some View {
        InspectorGroup(title: "Print Medium & Gauge") {
            VStack(spacing: 10) {
                HStack {
                    Text("Readout")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Readout", selection: $model.readout) {
                        Text("Scanner").tag(ReadoutMode.scanner)
                        if !model.loadedPapers.isEmpty {
                            Divider()
                            ForEach(model.loadedPapers, id: \.profile.id) { item in
                                Text(item.source.isUser ? "\(item.profile.name) ★" : item.profile.name)
                                    .tag(ReadoutMode.print(paperID: item.profile.id))
                            }
                        }
                        if !model.loadedLUTs.isEmpty {
                            Divider()
                            ForEach(model.loadedLUTs, id: \.lut.id) { item in
                                Text("LUT: \(item.lut.title)")
                                    .tag(ReadoutMode.lut(id: item.lut.id))
                            }
                        }
                        Divider()
                        Text("Negative").tag(ReadoutMode.negative)
                    }
                    .labelsHidden()
                    .frame(width: 165)
                }

                if model.readout.isScannerLike && model.activeStock?.kind != .colorReversal {
                    HStack {
                        Text("Scanner")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("Scanner", selection: $model.scannerProfile) {
                            ForEach(ScannerProfile.allCases, id: \.self) { sp in
                                Text(sp.displayName).tag(sp)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 165)
                    }
                }

                if case .lut = model.readout {
                    HStack {
                        Text("LUT Input")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("LUT Input", selection: $model.lutInputSpace) {
                            ForEach(CubeLUTInputSpace.allCases, id: \.self) { sp in
                                Text(sp.displayName).tag(sp)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 165)
                    }
                }

                if case .print = model.readout {
                    HStack {
                        Text("Viewing Light")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("Viewing Light", selection: $model.viewingKelvin) {
                            Text("Paper Default").tag(Optional<Float>.none)
                            Divider()
                            Text("D65 (6500K)").tag(Optional<Float>.some(6500))
                            Text("D55 (5500K)").tag(Optional<Float>.some(5500))
                            Text("D50 (5000K)").tag(Optional<Float>.some(5000))
                            Text("Gallery (3200K)").tag(Optional<Float>.some(3200))
                        }
                        .labelsHidden()
                        .frame(width: 165)
                    }

                    SliderRow(
                        label: "Enlarger Flare",
                        valueText: model.enlargerFlare < 1e-4 ? "Off" : String(format: "%.1f%%", model.enlargerFlare * 100.0),
                        value: $model.enlargerFlare,
                        range: 0.0...0.05,
                        step: 0.002,
                        defaultValue: 0.0
                    )

                    SliderRow(
                        label: "Enlarger MTF",
                        valueText: model.enlargerMtfSigmaMm < 1e-4 ? "Sharp" : String(format: "%.0f µm", model.enlargerMtfSigmaMm * 1000.0),
                        value: $model.enlargerMtfSigmaMm,
                        range: 0.0...0.04,
                        step: 0.002,
                        defaultValue: 0.0
                    )
                } else if model.activeStock?.kind == .colorReversal {
                    HStack {
                        Text("Light Table")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("Light Table", selection: $model.viewingKelvin) {
                            Text("D50 Slide (5000K)").tag(Optional<Float>.none)
                            Divider()
                            Text("D65 (6500K)").tag(Optional<Float>.some(6500))
                            Text("D55 (5500K)").tag(Optional<Float>.some(5500))
                            Text("Projector (3200K)").tag(Optional<Float>.some(3200))
                        }
                        .labelsHidden()
                        .frame(width: 165)
                    }
                }

                if model.activeStock?.kind == .bwNegative {
                    SliderRow(
                        label: "Callier Q",
                        valueText: model.callierSpecularity < 0.05
                            ? "Diffused"
                            : String(format: "%.0f%% Cond.", model.callierSpecularity * 100.0),
                        value: $model.callierSpecularity,
                        range: 0.0...1.0,
                        step: 0.05,
                        defaultValue: 0.0
                    )
                }

                Picker("Gauge", selection: $model.gauge) {
                    Text("Half").tag(FilmGauge.halfFrame)
                    Text("35mm").tag(FilmGauge.fullFrame35mm)
                    Text("120").tag(FilmGauge.mediumFormat120)
                    Text("4×5").tag(FilmGauge.largeFormat4x5)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
        }
    }

    private var exposureColorSection: some View {
        InspectorGroup(title: "Exposure & Color") {
            VStack(spacing: 10) {
                SliderRow(
                    label: "Exposure",
                    valueText: String(format: "%+.2f EV", model.exposureEV),
                    value: $model.exposureEV,
                    range: -4.0...4.0,
                    step: 0.05,
                    defaultValue: 0.0
                )

                if model.activeFrame?.sourceURL != nil {
                    if model.activeMetadata.isFloatHDRSource {
                        HStack(spacing: 6) {
                            Text("FLOAT HDR")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(DarkroomTheme.amber, in: RoundedRectangle(cornerRadius: 3))
                            if let peak = model.activeMetadata.peakLinearValue {
                                Text(String(format: "Peak %.2f (%.1f EV)", peak, log2(max(peak, 0.01) / 0.18)))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                    } else {
                        HStack {
                            Text("RAW WB")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("RAW WB", selection: $model.decodeMode) {
                                Text("Camera").tag(RawDecodeMode.cameraWB)
                                Text("Ambient").tag(RawDecodeMode.physicalAmbient)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 150)
                        }

                        HStack {
                            Text("Highlights")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("Highlights", selection: $model.highlightMode) {
                                ForEach(RawHighlightMode.allCases, id: \.self) { m in
                                    Text(m.displayName).tag(m)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 150)
                        }
                    }

                    if let cct = model.activeMetadata.asShotKelvin {
                        HStack(spacing: 6) {
                            let duvStr = model.activeMetadata.asShotDuv.map { String(format: " Δuv %+.4f", $0) } ?? ""
                            Text("Ambient \(Int(cct.rounded()))K\(duvStr)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            if model.decodeMode != .physicalAmbient {
                                Button("Apply") {
                                    model.applyRawAmbientWB()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .help("Set Scene Light to the camera's extracted ambient CCT and Δuv")
                            }
                        }
                    }
                }

                HStack {
                    Text("Illuminant")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Illuminant", selection: $model.illuminantPreset) {
                        ForEach(SceneIlluminantPreset.allCases, id: \.self) { p in
                            Text(p.displayName).tag(p)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 165)
                }

                if model.illuminantPreset == .blackbodyDaylight {
                    let wbLabel = (model.decodeMode == .physicalAmbient && model.activeFrame?.sourceURL != nil)
                        ? "Auto Ambient Reference (D65)"
                        : "Native Stock Balance (\(Int(model.activeStock?.balancedKelvin ?? 5500))K)"
                    Toggle(wbLabel, isOn: $model.useNativeWB)
                        .font(.caption)
                        .tint(DarkroomTheme.amber)

                    if !model.useNativeWB {
                        SliderRow(
                            label: "Scene Light",
                            valueText: "\(Int(model.manualKelvin)) K",
                            value: $model.manualKelvin,
                            range: 2400...10000,
                            step: 50,
                            defaultValue: model.activeStock?.balancedKelvin ?? 5500
                        )

                        SliderRow(
                            label: "Tint (Δuv)",
                            valueText: String(format: "%+.4f", model.manualDuv),
                            value: $model.manualDuv,
                            range: -0.015...0.015,
                            step: 0.0005,
                            defaultValue: 0.0
                        )
                    }
                }

                HStack {
                    Text("Lens Filter")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Lens Filter", selection: $model.opticalFilter) {
                        ForEach(OpticalFilter.allCases, id: \.self) { f in
                            Text(f.displayName).tag(f)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 165)
                }

                if model.readout.isScannerLike {
                    SliderRow(
                        label: "Scan Contrast",
                        valueText: String(format: "%.2f", model.scanContrast),
                        value: $model.scanContrast,
                        range: 0.60...1.50,
                        step: 0.02,
                        defaultValue: 1.0
                    )
                }
            }
        }
    }

    private var opticsChemistrySection: some View {
        InspectorGroup(title: "Optics & Chemistry") {
            VStack(spacing: 10) {
                SliderRow(
                    label: "Halation",
                    valueText: String(format: "%.2f×", model.halationScale),
                    value: $model.halationScale,
                    range: 0.0...2.5,
                    step: 0.05,
                    defaultValue: 1.0
                )

                if model.halationScale > 0.01 {
                    HStack {
                        Text("Halation PSF")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("Halation PSF", selection: $model.halationModel) {
                            Text("Fresnel FFT").tag(HalationModel.fresnelFFT)
                            Text("Gaussian").tag(HalationModel.gaussianMultiBounce)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 155)
                    }

                    Toggle("EXIF Chief-Ray Corner Tilt", isOn: $model.chiefRayTilt)
                        .font(.caption)
                        .tint(DarkroomTheme.amber)
                }

                Toggle("DIR Interlayer Couplers", isOn: $model.enableDIR)
                    .font(.caption)
                    .tint(DarkroomTheme.amber)

                SliderRow(
                    label: "Push / Pull",
                    valueText: abs(model.pushPullStops) < 0.05 ? "Normal" : String(format: "%+.1f EV", model.pushPullStops),
                    value: $model.pushPullStops,
                    range: -2.0...3.0,
                    step: 0.25,
                    defaultValue: 0.0
                )

                SliderRow(
                    label: "Dev Exhaustion",
                    valueText: String(format: "%.0f%%", model.developerExhaustion * 100.0),
                    value: $model.developerExhaustion,
                    range: 0.0...1.0,
                    step: 0.05,
                    defaultValue: 0.0
                )

                let exifShutterLabel: String = {
                    guard let s = model.activeMetadata.shutterSeconds, s > 0 else { return "Auto (EXIF)" }
                    if s >= 0.5 { return String(format: "Auto (%.1fs)", s) }
                    return String(format: "Auto (1/%ds)", max(1, Int((1.0 / s).rounded())))
                }()
                Toggle("Reciprocity: \(exifShutterLabel)", isOn: $model.useAutoShutter)
                    .font(.caption)
                    .tint(DarkroomTheme.amber)

                if !model.useAutoShutter {
                    SliderRow(
                        label: "Shutter Time",
                        valueText: model.manualShutterSeconds < 1.0
                            ? String(format: "%.2f s", model.manualShutterSeconds)
                            : String(format: "%.0f s", model.manualShutterSeconds),
                        value: $model.manualShutterSeconds,
                        range: 0.5...120.0,
                        step: 0.5,
                        defaultValue: 1.0
                    )
                }
            }
        }
    }

    private var grainSection: some View {
        InspectorGroup(title: "Silver Halide Grain") {
            VStack(spacing: 10) {
                HStack {
                    Text("Live Preview")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Preview Grain", selection: $model.previewGrainMode) {
                        Text("Fast").tag(GrainMode.fast)
                        Text("Off").tag(GrainMode.none)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 120)
                }

                SliderRow(
                    label: "Grain Scale",
                    valueText: String(format: "%.2f×", model.grainScale),
                    value: $model.grainScale,
                    range: 0.0...2.0,
                    step: 0.05,
                    defaultValue: 1.0
                )

                if model.activeStock?.kind != .bwNegative {
                    SliderRow(
                        label: "Micro-DIR",
                        valueText: String(format: "%.0f%%", model.microDirStrength * 100),
                        value: $model.microDirStrength,
                        range: 0.0...1.0,
                        step: 0.05,
                        defaultValue: 0.0
                    )
                }

                HStack {
                    Text("Crystal Seed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("#\(model.seed)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Button {
                        model.randomizeSeed()
                    } label: {
                        Image(systemName: "die.face.5")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Randomize silver halide crystal field")
                }
            }
        }
    }

    private var historySection: some View {
        InspectorGroup(title: "History") {
            let steps = model.activeHistorySteps
            if steps.count <= 1 {
                Text("No edits yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                let cursor = model.activeHistoryCursor
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(Array(steps.enumerated().reversed()), id: \.offset) { index, step in
                            let isCurrent = index == cursor
                            Button {
                                model.jumpToHistoryStep(index)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(step.label)
                                        .font(.caption)
                                        .lineLimit(1)
                                        .foregroundStyle(isCurrent ? DarkroomTheme.amber : Color.primary)
                                    Spacer(minLength: 4)
                                    Text(step.date, style: .relative)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(
                                    isCurrent ? DarkroomTheme.amber.opacity(0.12) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 4)
                                )
                                .contentShape(Rectangle())
                                .opacity(index > cursor ? 0.45 : 1)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
        }
    }

    private var recipesAndAddonsSection: some View {
        InspectorGroup(title: "Recipes & LUTs") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Button {
                        model.presentSaveRecipePanel()
                    } label: {
                        Label("Save Recipe…", systemImage: "square.and.arrow.down")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button {
                        model.presentImportAddonPanel()
                    } label: {
                        Label("Import .cube / Pack…", systemImage: "tray.and.arrow.down")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                if model.loadedRecipes.isEmpty {
                    Text("Drop .latentstock, .latentpaper, .cube, or .latentrecipe files anywhere to install.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 4) {
                        ForEach(model.loadedRecipes, id: \.recipe.id) { item in
                            Button {
                                model.applyRecipe(item.recipe)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.recipe.name)
                                            .font(.system(size: 11, weight: .medium))
                                            .lineLimit(1)
                                        Text("\(item.recipe.stockID) • \(item.recipe.readout.rawValue)")
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 9))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .strokeBorder(DarkroomTheme.subtleBorder, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                if let url = item.source.fileURL {
                                    Button("Reveal in Finder") {
                                        NSWorkspace.shared.activateFileViewerSelecting([url])
                                    }
                                    Button("Delete Recipe", role: .destructive) {
                                        model.removeUserAddon(at: url)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct InspectorGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            content()
        }
        .padding(10)
        .background(DarkroomTheme.cardBg.opacity(0.6), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(DarkroomTheme.subtleBorder, lineWidth: 1)
        )
    }
}

private struct SliderRow: View {
    let label: String
    let valueText: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let step: Float
    let defaultValue: Float

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .onTapGesture(count: 2) {
                        value = defaultValue
                    }
                    .help("Double-click to reset")
                Spacer()
                Text(valueText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.primary)
            }
            Slider(value: $value, in: range, step: step)
                .tint(DarkroomTheme.amber)
                .controlSize(.small)
        }
    }
}

import AppKit
import FilmSimCore
import SwiftUI

// MARK: - Left Sidebar (Light Table / Film Roll)

/// Native sidebar list of the catalog's frames. Arrow keys move the selection; the context menu carries the
/// per-frame commands; the bottom bar adds photos.
struct LightTableSidebar: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        List(selection: selection) {
            Section {
                ForEach(model.frames) { frame in
                    LightTableRow(model: model, frame: frame)
                        .tag(frame.id)
                        .contextMenu { contextMenu(for: frame) }
                }
            } header: {
                HStack {
                    Text("Light Table")
                    Spacer()
                    if !model.frames.isEmpty {
                        Text("\(model.frames.count) frame\(model.frames.count == 1 ? "" : "s")")
                            .fontWeight(.regular)
                            .monospacedDigit()
                    }
                }
                // Lines the count up with the rows' trailing edge; the header alone runs to the column edge.
                .padding(.trailing, 12)
            }
        }
        // Selection uses the system accent colour: an app accent needs an asset catalog (actool, Xcode only), and
        // a hand-drawn highlight would lose the native list's keyboard and VoiceOver behaviour.
        .listStyle(.sidebar)
        .overlay {
            if model.frames.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 26))
                        .foregroundStyle(.tertiary)
                    Text("Drop RAW files here")
                        .font(.callout)
                        .foregroundStyle(DarkroomTheme.secondaryText)
                    Button("Open RAW…") { model.presentOpenPanel() }
                        .controlSize(.small)
                }
                .padding()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomBar
        }
    }

    private var selection: Binding<UUID?> {
        Binding(
            get: { model.activeFrameID },
            set: { id in
                if let id, id != model.activeFrameID { model.selectFrame(id) }
            }
        )
    }

    private var bottomBar: some View {
        HStack(spacing: 4) {
            Menu {
                Button("Open RAW…") { model.presentOpenPanel() }
                Button("Merge HDR Brackets…") { model.presentMergeBracketsPanel() }
                Divider()
                Button("HDR Test Chart") { model.loadSyntheticChart() }
            } label: {
                Image(systemName: "plus")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Add photos (⌘O), merge brackets (⇧⌘M) or load the HDR test chart (⇧⌘T)")
            .accessibilityLabel("Add to Light Table")
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func contextMenu(for frame: RollFrame) -> some View {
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

private struct LightTableRow: View {
    @Bindable var model: DarkroomViewModel
    let frame: RollFrame

    var body: some View {
        HStack(spacing: 9) {
            thumbnail
                .frame(width: 46, height: 34)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .opacity(frame.isOffline ? 0.45 : 1)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(frame.name)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if frame.isDeveloped {
                        Circle()
                            .fill(DarkroomTheme.amber)
                            .frame(width: 6, height: 6)
                            .help("Developed at full resolution")
                            .accessibilityLabel("Developed")
                    }
                }
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(frame.isOffline ? AnyShapeStyle(Color.red.opacity(0.85)) : AnyShapeStyle(DarkroomTheme.secondaryText))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .opacity(frame.isOffline ? 0.7 : 1)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var thumbnail: some View {
        if let image = model.thumbnails[frame.id] {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            ZStack {
                Color(white: 0.2)
                Image(systemName: frame.sourceURL == nil ? "checkerboard.rectangle" : "camera.aperture")
                    .font(.system(size: 14))
                    .foregroundStyle(DarkroomTheme.secondaryText)
            }
        }
    }

    private var subtitle: String {
        if frame.isOffline { return "Offline · Locate…" }
        var parts: [String] = []
        if frame.fullWidth > 0 {
            parts.append("\(frame.fullWidth)×\(frame.fullHeight)")
        }
        if let stock = stockName { parts.append(stock) }
        return parts.joined(separator: " · ")
    }

    /// The frame's stock: live for the active frame, from its saved edit otherwise.
    private var stockName: String? {
        if frame.id == model.activeFrameID { return model.activeStock.map(Self.shortName) }
        guard let id = frame.edit?.settings.stockID else { return nil }
        return model.stocks.first(where: { $0.id == id }).map(Self.shortName) ?? id
    }

    /// "Kodak Portra 400" → "Portra 400"; "Liminal 640T (Remjet-Free Tungsten)" → "Liminal 640T".
    private static func shortName(_ stock: FilmStockProfile) -> String {
        var name = stock.name
        if let paren = name.firstIndex(of: "(") {
            name = String(name[..<paren]).trimmingCharacters(in: .whitespaces)
        }
        if name.hasPrefix("Kodak ") { name.removeFirst(6) }
        return name
    }
}

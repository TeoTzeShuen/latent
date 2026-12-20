import AppKit
import FilmSimCore
import SwiftUI

// MARK: - Left Sidebar (Light Table / Film Roll)

struct LightTableSidebar: View {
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

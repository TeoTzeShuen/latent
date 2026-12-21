import FilmSimCore
import SwiftUI
import UniformTypeIdentifiers

/// The Light Table's sources: the whole library, rolls and folders.
struct LibrarySidebar: View {
    let model: DarkroomViewModel
    private var library: LibraryModel { model.library }

    var body: some View {
        List(selection: selection) {
            Section("Library") {
                row(.all, "All Photos", "photo.on.rectangle")
                row(.lastImport, "Last Import", "square.and.arrow.down")
                if library.counts[.missing, default: 0] > 0 {
                    row(.missing, "Missing Files", "exclamationmark.triangle")
                }
            }
            Section("Rolls") {
                ForEach(library.rolls) { roll in
                    row(.roll(roll.id), roll.name, "film")
                        .onDrop(of: [.plainText], isTargeted: nil) { providers in
                            addDropped(providers, to: roll.id)
                        }
                        .contextMenu {
                            Button("Rename…") { library.renameRoll(roll) }
                            Button("Delete Roll", role: .destructive) { library.deleteRoll(roll) }
                        }
                }
                .onMove { library.moveRolls(from: $0, to: $1) }
                if library.rolls.isEmpty {
                    Text("Group photos into rolls with +")
                        .font(.system(size: 11))
                        .foregroundStyle(DarkroomTheme.secondaryText)
                }
            }
            if !library.folders.isEmpty {
                Section("Folders") {
                    ForEach(library.folders, id: \.self) { path in
                        row(.folder(path), (path as NSString).lastPathComponent, "folder")
                            .help(path)
                            .contextMenu {
                                Button("Show in Finder") {
                                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
                                }
                            }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
    }

    private var selection: Binding<LibrarySource?> {
        Binding(
            get: { library.source },
            set: { if let source = $0 { library.source = source } }
        )
    }

    private func row(_ source: LibrarySource, _ title: String, _ symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .lineLimit(1)
            .badge(library.counts[source, default: 0])
            .listItemTint(.monochrome)
            .tag(source)
    }

    private func addDropped(_ providers: [NSItemProvider], to roll: UUID) -> Bool {
        Task {
            var ids: [UUID] = []
            for provider in providers {
                let text: String? = await withCheckedContinuation { done in
                    _ = provider.loadObject(ofClass: NSString.self) { object, _ in done.resume(returning: object as? String) }
                }
                if let id = text.flatMap(PhotoDrag.id(from:)) { ids.append(id) }
            }
            if !ids.isEmpty { library.add(ids, to: roll) }
        }
        return true
    }

    private var bottomBar: some View {
        HStack(spacing: 4) {
            Menu {
                Button("Add Photos or Folder…") { model.presentOpenPanel() }
                Divider()
                Button("New Roll…") { library.newRoll(with: []) }
                Button("New Roll from Selection…") { library.newRoll(with: library.selectedIDs) }
                    .disabled(library.selection.isEmpty)
                Divider()
                Button("Merge HDR Brackets…") { model.presentMergeBracketsPanel() }
                Button("HDR Test Chart") { model.loadSyntheticChart() }
            } label: {
                Image(systemName: "plus")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Add photos (⌘O), make a roll or merge brackets (⇧⌘M)")
            .accessibilityLabel("Add to Light Table")
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

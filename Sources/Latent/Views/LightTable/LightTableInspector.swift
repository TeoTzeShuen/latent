import FilmSimCore
import SwiftUI

/// Flags, comment, look and capture details of the selected photos.
struct LightTableInspector: View {
    let model: DarkroomViewModel
    private var library: LibraryModel { model.library }

    var body: some View {
        let photos = library.targets.compactMap(library.frame)
        ScrollView {
            if photos.isEmpty {
                Text("No photo selected")
                    .font(.system(size: 12))
                    .foregroundStyle(DarkroomTheme.secondaryText)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
            } else {
                VStack(spacing: 8) {
                    preview(photos)
                    cull(photos)
                    comment(photos)
                    look(photos)
                    mcp(photos)
                    info(photos)
                }
                .padding(10)
            }
        }
    }

    private func card(_ title: String?, note: String? = nil, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if let title {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.system(size: 12.5, weight: .semibold))
                    Spacer(minLength: 0)
                    if let note { Text(note).font(.system(size: 11)).foregroundStyle(DarkroomTheme.secondaryText) }
                }
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 14))
    }

    private func preview(_ photos: [RollFrame]) -> some View {
        let focusFirst = photos.filter { $0.id == library.focusID } + photos.filter { $0.id != library.focusID }
        return card(nil) {
            VStack(spacing: 9) {
                HStack(spacing: -46) {
                    ForEach(Array(focusFirst.prefix(4).enumerated()), id: \.element.id) { i, photo in
                        if let image = model.thumbnails.image(photo.id) {
                            Image(decorative: image, scale: 1)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                .shadow(color: .black.opacity(0.6), radius: 4, y: 2)
                                .zIndex(Double(-i))
                        }
                    }
                }
                .frame(height: 104)
                .frame(maxWidth: .infinity)
                Text(photos.count == 1 ? photos[0].name : "\(photos.count) photos selected")
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func cull(_ photos: [RollFrame]) -> some View {
        let flags = Set(photos.map(\.flag))
        let ratings = Set(photos.map(\.rating))
        return card("Cull") {
            HStack {
                HStack(spacing: 2) {
                    flagButton(.pick, "Pick", "flag.fill", flags)
                    flagButton(nil, "Unflag", "circle", flags)
                    flagButton(.reject, "Reject", "xmark", flags)
                }
                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
                Spacer()
                if ratings.count > 1 { Text("Mixed").foregroundStyle(DarkroomTheme.secondaryText) }
                StarRating(rating: ratings.count == 1 ? ratings.first! : 0, size: 13) { library.setRating($0) }
            }
            .font(.system(size: 11.5))
        }
    }

    private func flagButton(_ flag: PhotoFlag?, _ title: String, _ symbol: String, _ current: Set<PhotoFlag?>) -> some View {
        let isOn = current == [flag]
        return Button { library.setFlag(flag) } label: {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .frame(width: 30, height: 24)
                .background(isOn ? DarkroomTheme.amberFill : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func comment(_ photos: [RollFrame]) -> some View {
        let isAgents = photos[0].comment?.author == .agent && photos.allSatisfy { $0.comment == photos[0].comment }
        return card("Comment", note: isAgents && library.changedCommentID == nil ? "Agent" : nil) {
            if photos.count == 1 {
                CommentField(library: library, photo: photos[0]).id(photos[0].id)
            } else {
                Text(common(photos) { $0.comment?.text })
                    .font(.system(size: 11.5))
                    .foregroundStyle(DarkroomTheme.secondaryText)
                    .lineLimit(8)
                    .textSelection(.enabled)
            }
        }
    }

    private func look(_ photos: [RollFrame]) -> some View {
        let isUntouched = photos.allSatisfy { $0.edit == nil }
        return card("Look") {
            row("Film", common(photos) { photo in
                photo.edit.map { edit in model.stocks.first { $0.id == edit.settings.stockID }?.name ?? edit.settings.stockID }
                    ?? "Not edited yet"
            })
            HStack(spacing: 6) {
                Text("Exposure").foregroundStyle(DarkroomTheme.secondaryText)
                Spacer()
                Text(common(photos) { String(format: "%+.2f EV", $0.edit?.settings.exposureEV ?? 0) }).monospacedDigit()
                Button("−⅓") { library.adjustExposure(by: -1.0 / 3) }.accessibilityLabel("Exposure down a third")
                Button("+⅓") { library.adjustExposure(by: 1.0 / 3) }.accessibilityLabel("Exposure up a third")
            }
            .font(.system(size: 11.5))
            .controlSize(.small)
            HStack(spacing: 6) {
                Button { library.copyLook() } label: { Text("Copy").frame(maxWidth: .infinity) }
                    .disabled(photos.count > 1)
                    .help("Copy settings (⇧⌘C)")
                Button { library.pasteLook() } label: { Text("Paste").frame(maxWidth: .infinity) }
                    .disabled(model.copiedEdit == nil)
                    .help(model.copiedFromName.map { "Paste settings from \($0) (⇧⌘V)" } ?? "Copy a photo's settings first")
                Button { library.resetLook() } label: { Text("Reset").frame(maxWidth: .infinity) }
                    .disabled(isUntouched)
                    .help("Back to default settings (⇧⌘R)")
            }
            .controlSize(.small)
        }
    }

    @ViewBuilder
    private func mcp(_ photos: [RollFrame]) -> some View {
        let defaultEdit = model.defaultFrameEdit()
        let undoable = photos.filter { $0.hasUndoableAgentEdit(defaultEdit: defaultEdit) }
        if model.agent.isAllowed || !undoable.isEmpty {
            let allAllowed = photos.allSatisfy(\.agentMayEdit)
            let isMixed = !allAllowed && photos.contains(where: \.agentMayEdit)
            card("MCP") {
                if model.agent.isAllowed {
                    HStack(spacing: 6) {
                        Text("Allow agent edits")
                        Spacer()
                        if isMixed {
                            Text("Mixed").foregroundStyle(DarkroomTheme.secondaryText)
                        }
                        Toggle("Allow agent edits", isOn: Binding(
                            get: { allAllowed },
                            set: { library.setAgentMayEdit($0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(DarkroomTheme.amberFill)
                        .controlSize(.small)
                        .disabled(model.isLocked)
                        .accessibilityLabel("Allow agent edits")
                        .accessibilityValue(isMixed ? "Mixed" : allAllowed ? "On" : "Off")
                    }
                    .font(.system(size: 11.5))
                }
                if !undoable.isEmpty {
                    let summary: String = {
                        if photos.count == 1, let edit = undoable[0].agentEdit {
                            let kinds = undoable[0].agentEditKinds(defaultEdit: defaultEdit).joined(separator: ", ")
                            return "\(Self.agentDate.string(from: edit.date)) · \(kinds)"
                        }
                        return "\(undoable.count) of \(photos.count) photos"
                    }()
                    row("Last agent edit", summary)
                    Button { library.undoAgentEdits() } label: {
                        Text("Undo Agent Edits").frame(maxWidth: .infinity)
                    }
                    .controlSize(.small)
                    .disabled(model.isLocked)
                }
            }
        }
    }

    private func info(_ photos: [RollFrame]) -> some View {
        card("Info") {
            row("Captured", common(photos) { photo in
                photo.capture?.date.map { photos.count == 1 ? Self.dateTime.string(from: $0) : Self.day.string(from: $0) }
            })
            row("Camera", common(photos) { $0.capture?.camera })
            row("Lens", common(photos) { $0.capture?.lens })
            row("Exposure", common(photos) { Self.exposure($0.capture) })
            row("Size", common(photos) { $0.croppedSize.map { "\($0.width) × \($0.height)" } })
            row("Folder", common(photos) { ($0.folderPath as NSString).lastPathComponent })
            row("Rolls", common(photos) { photo in
                let names = library.rolls.filter { $0.frameIDs.contains(photo.id) }.map(\.name)
                return names.isEmpty ? "None" : names.joined(separator: ", ")
            })
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).foregroundStyle(DarkroomTheme.secondaryText)
            Spacer(minLength: 0)
            Text(value).lineLimit(2).multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(.system(size: 11.5))
    }

    /// The value every photo shares, "Mixed", or a dash when there is none.
    private func common(_ photos: [RollFrame], _ value: (RollFrame) -> String?) -> String {
        let first = value(photos[0])
        return photos.allSatisfy { value($0) == first } ? first ?? "–" : "Mixed"
    }

    private static let agentDate: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "d MMM"
        return format
    }()

    private static let day: DateFormatter = {
        let format = DateFormatter()
        format.dateStyle = .medium
        format.timeZone = .gmt
        return format
    }()

    private static let dateTime: DateFormatter = {
        let format = DateFormatter()
        format.dateStyle = .medium
        format.timeStyle = .short
        format.timeZone = .gmt
        return format
    }()

    /// "1/163 s · f/1.8 · ISO 50 · 6.9 mm"
    private static func exposure(_ info: CaptureInfo?) -> String? {
        guard let info else { return nil }
        let parts = [
            info.shutterSeconds.map { $0 >= 0.3 ? String(format: "%g s", $0) : "1/\(Int((1 / max($0, 1e-6)).rounded())) s" },
            info.aperture.map { "f/" + String(format: "%.2g", $0) },
            info.iso.map { "ISO \($0)" },
            info.focalLengthMm.map { String(format: "%.3g mm", $0) },
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

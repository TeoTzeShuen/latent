import AppKit
import FilmSimCore
import SwiftUI

/// Rendered loupe pictures, newest last, a few dozen at most.
@MainActor
@Observable
final class LoupeStore {
    struct Key: Hashable {
        var id: UUID
        /// The look it was rendered with.
        var look: String
        var kind: DarkroomViewModel.LoupeKind
    }

    private var images: [Key: CGImage] = [:]
    @ObservationIgnored private var order: [Key] = []

    func image(_ key: Key) -> CGImage? { images[key] }

    /// Full-size pictures are ~40 MB each; only the current one is kept.
    func insert(_ image: CGImage, for key: Key) {
        if key.kind == .detail {
            for old in order where old.kind == .detail { images[old] = nil }
            order.removeAll { $0.kind == .detail }
        }
        images[key] = image
        order.append(key)
        if order.count > 24 { images[order.removeFirst()] = nil }
    }
}

/// One photo large, or two to four side by side, with the culling bar.
struct LoupeView: View {
    let model: DarkroomViewModel
    private var library: LibraryModel { model.library }

    var body: some View {
        let ids = library.loupeIDs
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ForEach(ids, id: \.self) { id in
                    LoupePhoto(model: model, id: id, isCompared: ids.count > 1)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            CullingBar(model: model)
                .padding(.bottom, 14)
        }
        .overlay(alignment: .topLeading) {
            if library.showsBefore || library.isZoomed {
                Text(library.isZoomed ? "Focus check, without the film look" : "Without the film look")
                    .font(.system(size: 11.5))
                    .floatingCapsule()
                    .padding(12)
            }
        }
        // Loads what is shown, then the neighbours, so the next photo is ready.
        .task(id: wanted) {
            for key in wanted where model.loupeStore.image(key) == nil {
                guard !Task.isCancelled else { return }
                if let image = await model.loupeImage(key.id, key.kind) {
                    model.loupeStore.insert(image, for: key)
                } else if key.kind == .detail, !Task.isCancelled {
                    library.isZoomed = false
                }
            }
        }
    }

    private var wanted: [LoupeStore.Key] {
        let shown = library.loupeIDs
        var keys = shown.compactMap { model.loupeKey($0, library.showsBefore ? .before : .film) }
        if library.isZoomed, let focus = library.focusID, let key = model.loupeKey(focus, .detail) { keys.insert(key, at: 0) }
        if shown.count == 1, let i = library.loupeRange.firstIndex(of: shown[0]) {
            let range = library.loupeRange
            for j in [i + 1, i - 1, i + 2] where range.indices.contains(j) {
                if let key = model.loupeKey(range[j], library.showsBefore ? .before : .film) { keys.append(key) }
            }
        }
        return keys
    }
}

extension DarkroomViewModel {
    func loupeKey(_ id: UUID, _ kind: LoupeKind) -> LoupeStore.Key? {
        library.frame(id).map { LoupeStore.Key(id: id, look: previewKey(for: $0), kind: kind) }
    }
}

private struct LoupePhoto: View {
    let model: DarkroomViewModel
    let id: UUID
    let isCompared: Bool

    var body: some View {
        let library = model.library
        let frame = library.frame(id)
        let isFocused = library.focusID == id
        VStack(spacing: 8) {
            if isFocused, library.isZoomed, let image = model.loupeKey(id, .detail).flatMap(model.loupeStore.image) {
                ZoomedPhoto(image: image)
                    .id(id)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            } else {
                picture(rejected: frame?.flag == .reject)
                    .overlay {
                        if isCompared, isFocused {
                            Rectangle().strokeBorder(DarkroomTheme.amber, lineWidth: 3)
                        }
                    }
                    .overlay {
                        if isFocused, library.isZoomed { ProgressView().controlSize(.small).floatingCapsule() }
                    }
                    .onTapGesture { library.select(library.selection, focus: id) }
            }
            if isCompared, let frame {
                HStack(spacing: 6) {
                    if let flag = frame.flag {
                        Image(systemName: flag == .pick ? "flag.fill" : "xmark")
                            .foregroundStyle(flag == .pick ? .white : .red)
                            .accessibilityLabel(flag == .pick ? "Picked" : "Rejected")
                    }
                    Text(frame.name).lineLimit(1).truncationMode(.middle)
                    if frame.rating > 0 {
                        Text(String(repeating: "★", count: frame.rating))
                            .foregroundStyle(DarkroomTheme.amber)
                            .accessibilityLabel("\(frame.rating) stars")
                    }
                }
                .font(.system(size: 11.5))
                .foregroundStyle(DarkroomTheme.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(frame?.name ?? "Photo")
    }

    /// The best picture available now: the large render, else the thumbnail.
    @ViewBuilder
    private func picture(rejected: Bool) -> some View {
        let kind: DarkroomViewModel.LoupeKind = model.library.showsBefore ? .before : .film
        if let image = model.loupeKey(id, kind).flatMap(model.loupeStore.image) ?? model.thumbnails.image(id) {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                // Side by side, dimming tells rejects apart; alone, the photo stays readable.
                .opacity(rejected && isCompared ? 0.35 : 1)
        } else if model.library.frame(id)?.isOffline == true {
            VStack(spacing: 10) {
                Text("File missing").foregroundStyle(DarkroomTheme.secondaryText)
                Button("Locate…") { model.locateFrame(id) }
            }
        } else if model.previewFailures.contains(id) {
            Text("Can't be read").foregroundStyle(DarkroomTheme.secondaryText)
        } else {
            ProgressView().controlSize(.small)
        }
    }
}

/// The photo at one image pixel per screen pixel, scrollable, starting in the middle.
private struct ZoomedPhoto: NSViewRepresentable {
    let image: CGImage

    private final class CenteredScrollView: NSScrollView {
        private var isPlaced = false
        override func layout() {
            super.layout()
            guard !isPlaced, let document = documentView, contentView.bounds.width > 1 else { return }
            isPlaced = true
            let visible = contentView.bounds.size
            contentView.scroll(to: contentView.constrainBoundsRect(NSRect(
                x: (document.frame.width - visible.width) / 2, y: (document.frame.height - visible.height) / 2,
                width: visible.width, height: visible.height
            )).origin)
        }
    }

    /// Keeps a photo smaller than the view in the middle.
    private final class CenteringClipView: NSClipView {
        override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
            var rect = super.constrainBoundsRect(proposed)
            guard let size = documentView?.frame.size else { return rect }
            if size.width < rect.width { rect.origin.x = (size.width - rect.width) / 2 }
            if size.height < rect.height { rect.origin.y = (size.height - rect.height) / 2 }
            return rect
        }
    }

    /// Drag to move around.
    private final class PannableImageView: NSImageView {
        override func mouseDragged(with event: NSEvent) {
            guard let clip = enclosingScrollView?.contentView else { return }
            let o = clip.bounds.origin
            let target = NSRect(origin: NSPoint(x: o.x - event.deltaX, y: o.y + event.deltaY), size: clip.bounds.size)
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
        }
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let size = NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        let view = PannableImageView(frame: NSRect(origin: .zero, size: size))
        view.image = NSImage(cgImage: image, size: size)
        view.imageScaling = .scaleAxesIndependently
        let scroll = CenteredScrollView()
        let clip = CenteringClipView()
        clip.drawsBackground = false
        scroll.contentView = clip
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}

/// Reject, pick, stars and position, with their keys.
private struct CullingBar: View {
    let model: DarkroomViewModel

    var body: some View {
        let library = model.library
        let frame = library.focusID.flatMap(library.frame)
        HStack(spacing: 12) {
            button("Grid", key: "space", symbol: nil, isOn: false) { library.toggleLoupe() }
            divider
            button("Reject", key: "X", symbol: "xmark", isOn: frame?.flag == .reject) {
                library.setFlag(frame?.flag == .reject ? nil : .reject)
            }
            button("Pick", key: "P", symbol: "flag.fill", isOn: frame?.flag == .pick) {
                library.setFlag(frame?.flag == .pick ? nil : .pick)
            }
            divider
            StarRating(rating: frame?.rating ?? 0, size: 15) { library.setRating($0) }
            divider
            Text(position)
                .monospacedDigit()
                .foregroundStyle(DarkroomTheme.secondaryText)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 16)
        .frame(height: 42)
        .floatingBackground(Capsule())
        .fixedSize()
    }

    private var position: String {
        let library = model.library
        if library.loupeIDs.count > 1 { return "Comparing \(library.loupeIDs.count)" }
        let range = library.loupeRange
        let i = library.focusID.flatMap(range.firstIndex) ?? 0
        return "\(i + 1) of \(range.count)"
    }

    private var divider: some View {
        Divider().frame(height: 18)
    }

    private func button(_ title: String, key: String, symbol: String?, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol) }
                Text(title)
                Text(key)
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(isOn ? DarkroomTheme.amberFill : .clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Five stars; clicking the current rating clears it.
struct StarRating: View {
    let rating: Int
    var size: CGFloat = 12
    let set: (Int) -> Void

    var body: some View {
        HStack(spacing: 3) {
            ForEach(1...5, id: \.self) { n in
                Button {
                    set(n == rating ? 0 : n)
                } label: {
                    Image(systemName: "star.fill")
                        .font(.system(size: size))
                        .foregroundStyle(n <= rating ? DarkroomTheme.amber : .white.opacity(0.25))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(n) star\(n == 1 ? "" : "s")")
                .accessibilityAddTraits(n <= rating ? .isSelected : [])
            }
        }
    }
}

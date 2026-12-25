import AppKit
import FilmSimCore
import SwiftUI

/// One thumbnail in the film strip: an installed stock or a saved recipe.
struct FilmStripItem: Identifiable {
    enum Group: Hashable, Comparable {
        case stock(StockGroup)
        case recipes

        var tag: String {
            switch self {
            case let .stock(g): return g.tag
            case .recipes: return "RECIPES"
            }
        }

        var tagColor: Color {
            switch self {
            case let .stock(g): return g.tagColor
            case .recipes: return Color(red: 0.54, green: 0.49, blue: 0.94)
            }
        }

        var title: String {
            switch self {
            case let .stock(g): return g.title
            case .recipes: return "Recipes"
            }
        }
    }

    enum Kind {
        case stock(id: String, fileURL: URL?)
        case recipe(DarkroomRecipe, fileURL: URL?)
    }

    let id: String
    let title: String
    let group: Group
    let kind: Kind
    let remjetRemoved: Bool

    init(id: String, title: String, group: Group, kind: Kind, remjetRemoved: Bool = false) {
        self.id = id
        self.title = title
        self.group = group
        self.kind = kind
        self.remjetRemoved = remjetRemoved
    }
}

/// Bottom strip of film stocks and recipes, each rendered from the active frame (Photomator's preset strip).
/// A click on a group's tag collapses the group to that tag.
struct FilmStripView: View {
    @Bindable var model: DarkroomViewModel
    let tab: LatentTab

    private static let cellWidth: CGFloat = 92
    private static let cellHeight: CGFloat = 70
    private static let tagWidth: CGFloat = 26
    private static let corner: CGFloat = 8
    private static let groupGap: CGFloat = 8
    private static let trayPadding: CGFloat = 8
    /// Concentric with the thumbnails' corners.
    private static let trayShape = RoundedRectangle(cornerRadius: corner + trayPadding)

    static func tooltip(for item: FilmStripItem) -> String {
        item.remjetRemoved ? "\(item.title)\n\(RemjetBadge.tooltip)" : item.title
    }

    static func accessibilityLabel(for item: FilmStripItem) -> String {
        item.remjetRemoved ? "\(item.title), \(RemjetBadge.accessibilityText)" : item.title
    }

    /// Flattened so `LazyHStack` can track each thumbnail's visibility on its own.
    enum Element: Identifiable {
        /// `collapsedItems` is nil while the group is open.
        case tag(FilmStripItem.Group, collapsedItems: [FilmStripItem]?)
        case item(FilmStripItem, isLastInGroup: Bool)

        var id: String {
            switch self {
            case let .tag(group, _): return "tag:\(group.title)"
            case let .item(item, _): return item.id
            }
        }
    }

    var elements: [Element] {
        let items = model.filmStripItems
        var out: [Element] = []
        for (i, item) in items.enumerated() {
            let isCollapsed = model.collapsedStripGroups.contains(item.group.tag)
            if i == 0 || items[i - 1].group != item.group {
                out.append(.tag(item.group, collapsedItems: isCollapsed ? items.filter { $0.group == item.group } : nil))
            }
            guard !isCollapsed else { continue }
            let isLast = i == items.count - 1 || items[i + 1].group != item.group
            out.append(.item(item, isLastInGroup: isLast))
        }
        return out
    }

    /// `LazyHStack` doesn't report its full width, so add it up.
    private var contentWidth: CGFloat {
        elements.reduce(2 * Self.trayPadding - Self.groupGap) { width, element in
            switch element {
            case let .tag(_, collapsed): return width + Self.tagWidth + (collapsed == nil ? 0 : Self.groupGap)
            case let .item(_, isLast): return width + Self.cellWidth + (isLast ? Self.groupGap : 0)
            }
        }
    }

    var body: some View {
        if tab == .lightTable {
            VStack(spacing: 0) {
                caption
                    .padding(.horizontal, 14)
                    .padding(.vertical, 5)
                    .floatingBackground(Capsule())
                strip
            }
        } else {
            strip
        }
    }

    /// On the Light Table a click changes the whole selection, so say how many photos that is.
    private var caption: some View {
        let count = model.library.selection.count
        let name = model.library.focusID.flatMap(model.library.frame)?.name ?? ""
        return Text(count > 1 ? "Apply a film to **\(count) photos** · previewing \(name)" : "Apply a film to \(name)")
            .font(.system(size: 11.5))
            .lineLimit(1)
    }

    private var strip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 0) {
                ForEach(elements) { element in
                    switch element {
                    case let .tag(group, collapsedItems):
                        tagView(group, collapsedItems: collapsedItems)
                            .padding(.trailing, collapsedItems == nil ? 0 : Self.groupGap)
                    case let .item(item, isLast):
                        cell(item)
                            .clipShape(
                                UnevenRoundedRectangle(
                                    topLeadingRadius: 0, bottomLeadingRadius: 0,
                                    bottomTrailingRadius: isLast ? Self.corner : 0,
                                    topTrailingRadius: isLast ? Self.corner : 0
                                )
                            )
                            .padding(.trailing, isLast ? Self.groupGap : 0)
                            .onAppear { model.stripItemAppeared(item.id, in: tab) }
                            .onDisappear { model.stripItemDisappeared(item.id, in: tab) }
                    }
                }
            }
            .padding(.horizontal, Self.trayPadding)
        }
        .frame(height: Self.cellHeight + 2 * Self.trayPadding)
        // Hug the thumbnails when they fit, scroll when they don't.
        .frame(maxWidth: contentWidth)
        .clipShape(Self.trayShape)
        .floatingBackground(Self.trayShape)
        .padding(10)
        .frame(maxWidth: .infinity)
    }

    private func tagView(_ group: FilmStripItem.Group, collapsedItems: [FilmStripItem]?) -> some View {
        let isCollapsed = collapsedItems != nil
        let trailing = isCollapsed ? Self.corner : 0
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: Self.corner, bottomLeadingRadius: Self.corner,
            bottomTrailingRadius: trailing, topTrailingRadius: trailing
        )
        // The film in use must not vanish without a trace.
        let hidesSelection = collapsedItems?.contains(where: isSelected) ?? false
        return Button {
            withAnimation(.easeInOut(duration: 0.18)) { _ = model.collapsedStripGroups.formSymmetricDifference([group.tag]) }
        } label: {
            VStack(spacing: 0) {
                Text(group.tag)
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.6)
                    .fixedSize()
                    .rotationEffect(.degrees(-90))
                    .frame(width: Self.tagWidth)
                    .frame(maxHeight: .infinity)
                Image(systemName: "chevron.right")
                    .font(.system(size: 7, weight: .bold))
                    .rotationEffect(.degrees(isCollapsed ? 0 : 180))
                    .padding(.bottom, 5)
            }
            .foregroundStyle(.black.opacity(0.85))
            .frame(width: Self.tagWidth, height: Self.cellHeight)
            .background(group.tagColor)
            .clipShape(shape)
            .overlay {
                if hidesSelection {
                    shape.strokeBorder(.black, lineWidth: 3.5)
                    shape.strokeBorder(DarkroomTheme.amber, lineWidth: 2.5)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help(isCollapsed ? "Expand \(group.title)" : "Collapse \(group.title)")
        .accessibilityLabel(isCollapsed ? "Expand \(group.title)" : "Collapse \(group.title)")
    }

    private func cell(_ item: FilmStripItem) -> some View {
        let selected = isSelected(item)
        return Button {
            model.selectStripItem(item)
        } label: {
            ZStack(alignment: .bottomLeading) {
                if let image = model.stripThumbnails[item.id] {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: Self.cellWidth, height: Self.cellHeight)
                        .clipped()
                } else {
                    Rectangle()
                        .fill(Color(white: 0.17))
                        .overlay(ProgressView().controlSize(.mini).opacity(model.isStripThumbnailComing(item) ? 1 : 0))
                }
                Text(item.title)
                    .font(.system(size: 9.5, weight: .medium))
                    // Film names often differ only at the end.
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.top, 10)
                    .padding(.bottom, 3)
                    .frame(width: Self.cellWidth, alignment: .leading)
                    // Full strength before the bottom, so that the upper of two lines reads on a bright photo.
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.6)))
            }
            .frame(width: Self.cellWidth, height: Self.cellHeight)
            .overlay(alignment: .topTrailing) {
                if item.remjetRemoved {
                    RemjetBadge(height: 16)
                        .padding(.top, 5)
                        .padding(.trailing, 5)
                }
            }
            .overlay(
                Rectangle()
                    .strokeBorder(selected ? DarkroomTheme.amber : Color.black.opacity(0.35), lineWidth: selected ? 2.5 : 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Self.tooltip(for: item))
        .accessibilityLabel(Self.accessibilityLabel(for: item))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu { contextMenu(for: item) }
    }

    private func isSelected(_ item: FilmStripItem) -> Bool {
        guard case let .stock(id, _) = item.kind else { return false }
        guard tab == .lightTable else { return id == model.stockID }
        return model.library.commonStockID == id
    }

    @ViewBuilder
    func contextMenu(for item: FilmStripItem) -> some View {
        switch item.kind {
        case let .stock(id, fileURL):
            Button("Export as .latentstock Template…") {
                model.exportStockTemplate(stockID: id)
            }
            if let fileURL {
                Divider()
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                }
            }
        case let .recipe(_, fileURL):
            if let fileURL {
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                }
                Button("Delete Recipe", role: .destructive) {
                    model.removeUserAddon(at: fileURL)
                }
            }
        }
    }
}

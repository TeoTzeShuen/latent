import Foundation

/// What the Light Table needs to know about a photo to list it.
public struct LibraryPhoto: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    /// Path of the folder the file is in.
    public var folder: String
    public var date: Date
    public var addedAt: Date
    public var flag: PhotoFlag?
    public var rating: Int
    public var comment: String?
    /// nil = never edited.
    public var stockID: String?
    public var camera: String?
    public var importID: UUID?
    public var isMissing: Bool
    public var agentMayEdit: Bool
    public var hasAgentEdit: Bool

    public init(
        id: UUID, name: String, folder: String, date: Date, addedAt: Date, flag: PhotoFlag? = nil, rating: Int = 0,
        comment: String? = nil, stockID: String? = nil, camera: String? = nil, importID: UUID? = nil, isMissing: Bool = false,
        agentMayEdit: Bool = false, hasAgentEdit: Bool = false
    ) {
        self.id = id
        self.name = name
        self.folder = folder
        self.date = date
        self.addedAt = addedAt
        self.flag = flag
        self.rating = rating
        self.comment = comment
        self.stockID = stockID
        self.camera = camera
        self.importID = importID
        self.isMissing = isMissing
        self.agentMayEdit = agentMayEdit
        self.hasAgentEdit = hasAgentEdit
    }
}

public enum LibrarySource: Hashable, Sendable {
    case all
    case lastImport
    case missing
    case roll(UUID)
    case folder(String)
}

public enum LibraryFlagFilter: Hashable, Sendable, CaseIterable {
    case picks, unflagged, rejects

    func matches(_ flag: PhotoFlag?) -> Bool {
        switch self {
        case .picks: return flag == .pick
        case .unflagged: return flag == nil
        case .rejects: return flag == .reject
        }
    }
}

public enum LibraryFilmFilter: Hashable, Sendable {
    case any
    case notEdited
    case stock(String)
}

public enum LibraryAgentFilter: Hashable, Sendable {
    case any
    case allowed
    case edited
}

public struct LibraryFilter: Sendable, Equatable {
    /// Empty = every flag.
    public var flags: Set<LibraryFlagFilter> = []
    public var minimumRating = 0
    public var film: LibraryFilmFilter = .any
    public var agent: LibraryAgentFilter = .any
    public var camera: String?
    public var search = ""

    public init() {}

    public var isActive: Bool { self != LibraryFilter() }

    public func matches(_ item: LibraryPhoto) -> Bool {
        if !flags.isEmpty, !flags.contains(where: { $0.matches(item.flag) }) { return false }
        if item.rating < minimumRating { return false }
        switch film {
        case .any: break
        case .notEdited: if item.stockID != nil { return false }
        case let .stock(id): if item.stockID != id { return false }
        }
        switch agent {
        case .any: break
        case .allowed: if !item.agentMayEdit { return false }
        case .edited: if !item.hasAgentEdit { return false }
        }
        if let camera, item.camera != camera { return false }
        return search.isEmpty || item.name.localizedCaseInsensitiveContains(search)
            || item.comment?.localizedCaseInsensitiveContains(search) == true
    }
}

public enum LibrarySort: String, Sendable, CaseIterable {
    case captureTime, dateAdded, name, rating
}

/// A run of photos under one header; `day` is nil when the list isn't grouped.
public struct LibrarySection: Sendable, Equatable {
    /// Start of the day, in GMT (see `CaptureInfo.date`).
    public var day: Date?
    public var ids: [UUID]

    public init(day: Date?, ids: [UUID]) {
        self.day = day
        self.ids = ids
    }
}

public enum LibraryQuery {
    /// The newest import's id.
    public static func lastImportID(_ items: [LibraryPhoto]) -> UUID? {
        items.filter { $0.importID != nil }.max { $0.addedAt < $1.addedAt }?.importID
    }

    public static func contents(of source: LibrarySource, items: [LibraryPhoto], rolls: [CatalogRoll]) -> [LibraryPhoto] {
        switch source {
        case .all: return items
        case .lastImport:
            guard let last = lastImportID(items) else { return [] }
            return items.filter { $0.importID == last }
        case .missing: return items.filter(\.isMissing)
        case let .roll(id):
            let members = Set(rolls.first { $0.id == id }?.frameIDs ?? [])
            return items.filter { members.contains($0.id) }
        case let .folder(path): return items.filter { $0.folder == path }
        }
    }

    public static func sections(
        items: [LibraryPhoto], source: LibrarySource, rolls: [CatalogRoll], filter: LibraryFilter,
        sort: LibrarySort, groupByDay: Bool
    ) -> [LibrarySection] {
        let shown = contents(of: source, items: items, rolls: rolls).filter(filter.matches)
        let sorted = shown.sorted { a, b in
            switch sort {
            case .captureTime: break
            case .dateAdded: if a.addedAt != b.addedAt { return a.addedAt < b.addedAt }
            case .name: return nameOrder(a, b)
            case .rating: if a.rating != b.rating { return a.rating > b.rating }
            }
            return a.date != b.date ? a.date < b.date : nameOrder(a, b)
        }
        guard sort == .captureTime, groupByDay else {
            return sorted.isEmpty ? [] : [LibrarySection(day: nil, ids: sorted.map(\.id))]
        }
        var sections: [LibrarySection] = []
        for item in sorted {
            let day = Date(timeIntervalSince1970: (item.date.timeIntervalSince1970 / 86400).rounded(.down) * 86400)
            if sections.last?.day == day {
                sections[sections.count - 1].ids.append(item.id)
            } else {
                sections.append(LibrarySection(day: day, ids: [item.id]))
            }
        }
        return sections
    }

    private static func nameOrder(_ a: LibraryPhoto, _ b: LibraryPhoto) -> Bool {
        let order = a.name.localizedStandardCompare(b.name)
        return order == .orderedSame ? a.id.uuidString < b.id.uuidString : order == .orderedAscending
    }
}

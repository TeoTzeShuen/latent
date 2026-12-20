import Foundation

/// Per-frame edit state. `settings` reuses DarkroomRecipe (validation + forward-compatible optional fields).
public struct CatalogFrameEdit: Codable, Sendable, Equatable {
    /// id = "frame-edit", name = "Frame Edit"; seed is always non-nil when written by the app.
    public var settings: DarkroomRecipe
    public var decodeMode: RawDecodeMode
    public var highlightMode: RawHighlightMode

    public init(
        settings: DarkroomRecipe,
        decodeMode: RawDecodeMode = .cameraWB,
        highlightMode: RawHighlightMode = .clip
    ) {
        self.settings = settings
        self.decodeMode = decodeMode
        self.highlightMode = highlightMode
    }
}

/// A reference to a photo on disk: bookmark (survives rename/move) with the last known path as fallback.
public struct CatalogFileRef: Codable, Sendable, Equatable {
    /// Absolute POSIX path at last successful resolution.
    public var path: String
    /// `URL.bookmarkData()`; nil if creation failed.
    public var bookmark: Data?

    public init(path: String, bookmark: Data?) {
        self.path = path
        self.bookmark = bookmark
    }

    /// Fills `path` and a best-effort bookmark.
    public init(url: URL) {
        self.path = url.path
        self.bookmark = try? url.bookmarkData()
    }

    /// Resolves the bookmark first (no UI, no mounting); if it points at an existing file use it, else fall
    /// back to `path` if a file exists there; else nil (offline). `refreshed` is non-nil when the bookmark was
    /// stale or the resolved path differs from `path`, so the caller can store the updated reference.
    public func resolve() -> (url: URL, refreshed: CatalogFileRef?)? {
        let fm = FileManager.default
        if let bookmark {
            var stale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withoutUI, .withoutMounting],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ), fm.fileExists(atPath: url.path) {
                let moved = url.resolvingSymlinksInPath().path != URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                return (url, (stale || moved) ? CatalogFileRef(url: url) : nil)
            }
        }
        if fm.fileExists(atPath: path) {
            return (URL(fileURLWithPath: path), nil)
        }
        return nil
    }
}

public struct CatalogFrame: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var file: CatalogFileRef
    /// HDR bracket merges (first element == file).
    public var brackets: [CatalogFileRef]?
    public var addedAt: Date
    /// 0 until first load.
    public var fullWidth: Int
    public var fullHeight: Int
    /// nil = never edited, use defaults.
    public var edit: CatalogFrameEdit?
    /// nil = no history recorded yet (Phase 1 catalogs).
    public var history: EditHistory?

    public init(
        id: UUID = UUID(),
        name: String,
        file: CatalogFileRef,
        brackets: [CatalogFileRef]? = nil,
        addedAt: Date = Date(),
        fullWidth: Int = 0,
        fullHeight: Int = 0,
        edit: CatalogFrameEdit? = nil,
        history: EditHistory? = nil
    ) {
        self.id = id
        self.name = name
        self.file = file
        self.brackets = brackets
        self.addedAt = addedAt
        self.fullWidth = fullWidth
        self.fullHeight = fullHeight
        self.edit = edit
        self.history = history
    }
}

public struct LatentCatalog: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1
    public static let empty = LatentCatalog()

    public var schemaVersion: Int
    public var activeFrameID: UUID?
    public var frames: [CatalogFrame]

    public init(
        schemaVersion: Int = LatentCatalog.currentSchemaVersion,
        activeFrameID: UUID? = nil,
        frames: [CatalogFrame] = []
    ) {
        self.schemaVersion = schemaVersion
        self.activeFrameID = activeFrameID
        self.frames = frames
    }
}

public struct CatalogLoadResult: Sendable {
    public var catalog: LatentCatalog
    /// Human-readable; shown in the UI.
    public var warning: String?

    public init(catalog: LatentCatalog, warning: String? = nil) {
        self.catalog = catalog
        self.warning = warning
    }
}

public struct CatalogStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public static func defaultDirectory() -> URL {
        if let env = ProcessInfo.processInfo.environment["LATENT_CATALOG_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Latent", isDirectory: true)
            .appendingPathComponent("Catalog", isDirectory: true)
    }

    public var catalogURL: URL { directory.appendingPathComponent("catalog.json") }
    public var backupURL: URL { directory.appendingPathComponent("catalog.bak.json") }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public func load() -> CatalogLoadResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: catalogURL.path) else {
            return CatalogLoadResult(catalog: .empty, warning: nil)
        }
        let decoder = Self.makeDecoder()

        if let data = try? Data(contentsOf: catalogURL),
           let catalog = try? decoder.decode(LatentCatalog.self, from: data) {
            try? data.write(to: backupURL, options: .atomic)
            return Self.validated(catalog, warnings: [])
        }

        // catalog.json is unreadable or corrupt: move it aside so a later save can't overwrite it.
        let asideNote: String
        if let aside = moveCorruptCatalogAside() {
            asideNote = "The damaged file was kept as \(aside.lastPathComponent)."
        } else {
            asideNote = "The damaged file could not be moved aside."
        }

        if let data = try? Data(contentsOf: backupURL),
           let catalog = try? decoder.decode(LatentCatalog.self, from: data) {
            return Self.validated(
                catalog,
                warnings: ["The catalog was damaged and has been restored from backup. \(asideNote)"]
            )
        }
        return CatalogLoadResult(
            catalog: .empty,
            warning: "The catalog was damaged and no usable backup exists, so the Light Table is empty. \(asideNote)"
        )
    }

    public func save(_ catalog: LatentCatalog) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try Self.makeEncoder().encode(catalog)
        try data.write(to: catalogURL, options: .atomic)
    }

    // MARK: - Private

    private func moveCorruptCatalogAside() -> URL? {
        let fm = FileManager.default
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        var target = directory.appendingPathComponent("catalog.corrupt-\(stamp).json")
        var n = 1
        while fm.fileExists(atPath: target.path) {
            n += 1
            target = directory.appendingPathComponent("catalog.corrupt-\(stamp)-\(n).json")
        }
        do {
            try fm.moveItem(at: catalogURL, to: target)
            return target
        } catch {
            return nil
        }
    }

    /// Frames whose edit fails validation keep their place but lose the edit (falls back to defaults).
    private static func validated(_ catalog: LatentCatalog, warnings: [String]) -> CatalogLoadResult {
        var catalog = catalog
        var warnings = warnings
        var reset: [String] = []
        var historyReset: [String] = []
        for i in catalog.frames.indices {
            if let history = catalog.frames[i].history, !history.isValid {
                catalog.frames[i].history = nil
                historyReset.append(catalog.frames[i].name)
            }
            guard let edit = catalog.frames[i].edit else { continue }
            if (try? edit.settings.validate()) == nil {
                catalog.frames[i].edit = nil
                reset.append(catalog.frames[i].name)
            }
        }
        if !reset.isEmpty {
            warnings.append("Invalid saved settings were reset to defaults for: \(reset.joined(separator: ", ")).")
        }
        if !historyReset.isEmpty {
            warnings.append("History was reset for: \(historyReset.joined(separator: ", ")).")
        }
        return CatalogLoadResult(catalog: catalog, warning: warnings.isEmpty ? nil : warnings.joined(separator: " "))
    }
}

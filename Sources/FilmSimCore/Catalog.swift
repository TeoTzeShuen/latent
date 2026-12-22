import Foundation
import Synchronization

/// Per-frame edit state. `settings` reuses DarkroomRecipe (validation + forward-compatible optional fields).
public struct CatalogFrameEdit: Codable, Sendable, Equatable {
    /// id = "frame-edit", name = "Frame Edit"; seed is always non-nil when written by the app.
    public var settings: DarkroomRecipe
    public var decodeMode: RawDecodeMode
    public var highlightMode: RawHighlightMode
    /// Crop, 90° turns and tilt of this photo; nil = the whole frame. Belongs to the photo, not to recipes.
    public var crop: FrameCrop?

    public init(
        settings: DarkroomRecipe,
        decodeMode: RawDecodeMode = .cameraWB,
        highlightMode: RawHighlightMode = .clip,
        crop: FrameCrop? = nil
    ) {
        self.settings = settings
        self.decodeMode = decodeMode
        self.highlightMode = highlightMode
        self.crop = crop
    }
}

extension CatalogFrameEdit {
    /// Settings to paste onto a frame: everything from `self` except the grain seed, which stays the target's
    /// (`target?.settings.seed ?? defaultSeed`) so a pasted roll doesn't share one fixed grain pattern, and the crop,
    /// which stays the target's too.
    public func pasted(onto target: CatalogFrameEdit?, defaultSeed: UInt32 = 42) -> CatalogFrameEdit {
        var result = self
        result.settings.seed = target?.settings.seed ?? defaultSeed
        result.crop = target?.crop
        return result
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
            ), fm.fileExists(atPath: url.path), !Self.isInTrash(url) {
                let moved = url.resolvingSymlinksInPath().path != URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                return (url, (stale || moved) ? CatalogFileRef(url: url) : nil)
            }
        }
        if fm.fileExists(atPath: path) {
            return (URL(fileURLWithPath: path), nil)
        }
        return nil
    }

    /// A bookmark follows a file into the Trash; a trashed photo counts as missing rather than being loaded from there.
    static func isInTrash(_ url: URL) -> Bool {
        url.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }
}

extension CatalogFileRef {
    /// Relinks an HDR bracket set after the user located its first file at `chosen`.
    /// Element 0 is `chosen`. Every other ref maps to `chosen`'s directory + that ref's last path component
    /// if a file exists there, else nil (still missing).
    public static func relinkBrackets(_ refs: [CatalogFileRef], chosen: URL) -> [URL?] {
        let directory = chosen.deletingLastPathComponent()
        return refs.enumerated().map { index, ref in
            if index == 0 { return chosen }
            let candidate = directory.appendingPathComponent((ref.path as NSString).lastPathComponent)
            return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
        }
    }
}

public enum PhotoFlag: String, Codable, Sendable {
    case pick
    case reject
}

/// Capture details read from the photo file once, for sorting, filtering and the Info panel.
public struct CaptureInfo: Codable, Sendable, Equatable {
    /// Camera clock time stored as if it were GMT, so day groups don't move with the Mac's time zone.
    /// Falls back to the file's modification date.
    public var date: Date?
    public var camera: String?
    public var lens: String?
    public var iso: Int?
    public var shutterSeconds: Double?
    public var aperture: Double?
    public var focalLengthMm: Double?

    public init(
        date: Date? = nil, camera: String? = nil, lens: String? = nil, iso: Int? = nil,
        shutterSeconds: Double? = nil, aperture: Double? = nil, focalLengthMm: Double? = nil
    ) {
        self.date = date
        self.camera = camera
        self.lens = lens
        self.iso = iso
        self.shutterSeconds = shutterSeconds
        self.aperture = aperture
        self.focalLengthMm = focalLengthMm
    }
}

/// A user-made album. A photo can be in several rolls.
public struct CatalogRoll: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var frameIDs: [UUID]

    public init(id: UUID = UUID(), name: String, frameIDs: [UUID] = []) {
        self.id = id
        self.name = name
        self.frameIDs = frameIDs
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
    public var flag: PhotoFlag?
    /// 1–5; nil = unrated.
    public var rating: Int?
    /// Shared by the photos added together ("Last Import").
    public var importID: UUID?
    /// nil = not read from the file yet.
    public var capture: CaptureInfo?
    /// `PreviewKey` of the edit the saved thumbnail shows; nil or different = the thumbnail is out of date.
    public var previewKey: String?

    public init(
        id: UUID = UUID(),
        name: String,
        file: CatalogFileRef,
        brackets: [CatalogFileRef]? = nil,
        addedAt: Date = Date(),
        fullWidth: Int = 0,
        fullHeight: Int = 0,
        edit: CatalogFrameEdit? = nil,
        history: EditHistory? = nil,
        flag: PhotoFlag? = nil,
        rating: Int? = nil,
        importID: UUID? = nil,
        capture: CaptureInfo? = nil,
        previewKey: String? = nil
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
        self.flag = flag
        self.rating = rating
        self.importID = importID
        self.capture = capture
        self.previewKey = previewKey
    }
}

public struct LatentCatalog: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 3
    public static let empty = LatentCatalog()

    public var schemaVersion: Int
    public var activeFrameID: UUID?
    public var frames: [CatalogFrame]
    public var rolls: [CatalogRoll]

    public init(
        schemaVersion: Int = LatentCatalog.currentSchemaVersion,
        activeFrameID: UUID? = nil,
        frames: [CatalogFrame] = [],
        rolls: [CatalogRoll] = []
    ) {
        self.schemaVersion = schemaVersion
        self.activeFrameID = activeFrameID
        self.frames = frames
        self.rolls = rolls
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        activeFrameID = try c.decodeIfPresent(UUID.self, forKey: .activeFrameID)
        frames = try c.decode([CatalogFrame].self, forKey: .frames)
        // Absent in schema 1.
        rolls = try c.decodeIfPresent([CatalogRoll].self, forKey: .rolls) ?? []
    }
}

public struct CatalogLoadResult: Sendable {
    public var catalog: LatentCatalog
    /// Human-readable; shown in the UI.
    public var warning: String?
    /// The file was written by a newer Latent: saving it from here would drop what this version doesn't know about.
    public var isReadOnly: Bool

    public init(catalog: LatentCatalog, warning: String? = nil, isReadOnly: Bool = false) {
        self.catalog = catalog
        self.warning = warning
        self.isReadOnly = isReadOnly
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

    public var catalogURL: URL { directory.appendingPathComponent("catalog-v2.json") }
    public var backupURL: URL { directory.appendingPathComponent("catalog-v2.bak.json") }
    /// Schema 1 files. Older builds ignore the schema number and drop fields they don't know, so schema 2 has its own file
    /// and these are only ever read.
    public var legacyCatalogURL: URL { directory.appendingPathComponent("catalog.json") }
    public var legacyBackupURL: URL { directory.appendingPathComponent("catalog.bak.json") }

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

    // MARK: - One copy of Latent at a time

    private static let heldLocks = Mutex<[String: Int32]>([:])

    /// Reserves the catalog for this process until it ends, however it ends. False: another running copy of Latent has it.
    /// The lock is on the folder itself (`flock`), so there is no file that could be left behind or synced to another Mac, and
    /// it says nothing about other Macs. `patience`: a copy that is just quitting still has to write its last save.
    public func reserve(patience: TimeInterval = 3) -> Bool {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let key = directory.resolvingSymlinksInPath().path
        return Self.heldLocks.withLock { held in
            if held[key] != nil { return true }
            let fd = open(key, O_RDONLY | O_CLOEXEC)
            // Without a folder or on a disk that has no locks, work as if alone; saving reports its own errors.
            guard fd >= 0 else { return true }
            let end = Date().addingTimeInterval(patience)
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK || errno == EINTR else { break }
                guard Date() < end else {
                    close(fd)
                    return false
                }
                usleep(50_000)
            }
            held[key] = fd
            return true
        }
    }

    /// Reads the catalog while another running copy of Latent has it reserved. Changes nothing on disk.
    public func loadReadOnly() -> CatalogLoadResult {
        let files = [catalogURL, backupURL].lazy.compactMap { try? Data(contentsOf: $0) }
        var result = files.compactMap { Self.decoded($0, warnings: []) }.first ?? loadLegacy()
        let reason = "Another copy of Latent is already open. Changes made here won't be saved. To save, quit both and open one."
        result.warning = [reason, result.warning].compactMap { $0 }.joined(separator: " ")
        result.isReadOnly = true
        return result
    }

    public func load() -> CatalogLoadResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: catalogURL.path) else {
            // Moved aside as damaged by a launch that never got to save, or deleted by hand. On a first run there is no backup.
            if let data = try? Data(contentsOf: backupURL),
               let result = Self.decoded(data, warnings: ["The catalog file was missing and has been restored from backup."]) {
                return result
            }
            return loadLegacy()
        }

        if let data = try? Data(contentsOf: catalogURL), let result = Self.decoded(data, warnings: []) {
            if !result.isReadOnly { try? data.write(to: backupURL, options: .atomic) }
            return result
        }

        // catalog.json is unreadable or corrupt: move it aside so a later save can't overwrite it.
        let asideNote: String
        if let aside = moveCorruptCatalogAside() {
            asideNote = "The damaged file was kept as \(aside.lastPathComponent)."
        } else {
            asideNote = "The damaged file could not be moved aside."
        }

        if let data = try? Data(contentsOf: backupURL),
           let result = Self.decoded(data, warnings: ["The catalog was damaged and has been restored from backup. \(asideNote)"]) {
            return result
        }
        let legacy = loadLegacy()
        if !legacy.catalog.frames.isEmpty {
            return CatalogLoadResult(
                catalog: legacy.catalog,
                warning: "The catalog was damaged and an older one was used instead. \(asideNote)"
            )
        }
        return CatalogLoadResult(
            catalog: .empty,
            warning: "The catalog was damaged and no usable backup exists, so the Light Table is empty. \(asideNote)"
        )
    }

    private struct SchemaProbe: Decodable { let schemaVersion: Int }

    /// The catalog in `data` (the main file or its backup); nil if it can't be read. One from a newer Latent is read-only.
    private static func decoded(_ data: Data, warnings: [String]) -> CatalogLoadResult? {
        let decoder = makeDecoder()
        let catalog = try? decoder.decode(LatentCatalog.self, from: data)
        if let version = (try? decoder.decode(SchemaProbe.self, from: data))?.schemaVersion,
           version > LatentCatalog.currentSchemaVersion {
            let warning = "This catalog was saved by a newer version of Latent. Changes made here won't be saved."
            var result = validated(catalog ?? .empty, warnings: warnings + [warning])
            result.isReadOnly = true
            return result
        }
        return catalog.map { validated($0, warnings: warnings) }
    }

    /// Reads a schema 1 catalog without touching its files.
    private func loadLegacy() -> CatalogLoadResult {
        guard FileManager.default.fileExists(atPath: legacyCatalogURL.path) else {
            return CatalogLoadResult(catalog: .empty)
        }
        let decoder = Self.makeDecoder()
        for (url, warnings) in [
            (legacyCatalogURL, []),
            (legacyBackupURL, ["The previous catalog was damaged; its backup was used."]),
        ] {
            if let data = try? Data(contentsOf: url),
               var catalog = try? decoder.decode(LatentCatalog.self, from: data) {
                catalog.schemaVersion = LatentCatalog.currentSchemaVersion
                return Self.validated(catalog, warnings: warnings)
            }
        }
        return CatalogLoadResult(
            catalog: .empty,
            warning: "The previous catalog (\(legacyCatalogURL.lastPathComponent)) could not be read. It was left in place."
        )
    }

    public func save(_ catalog: LatentCatalog) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try Self.makeEncoder().encode(catalog)
        try data.write(to: catalogURL, options: .atomic)
    }

    // MARK: - Previews

    public var previewsDirectory: URL { directory.appendingPathComponent("Previews", isDirectory: true) }

    public func previewURL(for frameID: UUID) -> URL {
        previewsDirectory.appendingPathComponent("\(frameID.uuidString).jpg")
    }

    public func savePreview(_ data: Data, for frameID: UUID) throws {
        try FileManager.default.createDirectory(at: previewsDirectory, withIntermediateDirectories: true)
        try data.write(to: previewURL(for: frameID), options: .atomic)
    }

    public func removePreview(for frameID: UUID) {
        try? FileManager.default.removeItem(at: previewURL(for: frameID))
    }

    /// Whether `result` is the user's whole catalog, so that thumbnails of photos it doesn't have can go. While a damaged catalog is
    /// kept for recovery, its photos' thumbnails are kept too: those of missing photos can't be made again.
    public func canPrune(after result: CatalogLoadResult) -> Bool {
        let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        return !result.isReadOnly && result.warning == nil && files?.contains(catalogURL.lastPathComponent) == true
            && files?.contains { $0.hasPrefix("catalog.corrupt-") } == false
    }

    /// Deletes `*.jpg` files in Previews/ whose name isn't a kept UUID. Touches nothing else.
    public func prunePreviews(keeping frameIDs: Set<UUID>) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: previewsDirectory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension.lowercased() == "jpg" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  !frameIDs.contains(id) else { continue }
            try? fm.removeItem(at: file)
        }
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

    /// Frames whose edit fails validation keep their place but lose the edit (falls back to defaults). An invalid crop is
    /// dropped on its own: the rest of the edit (and of each history step) is kept.
    private static func validated(_ catalog: LatentCatalog, warnings: [String]) -> CatalogLoadResult {
        var catalog = catalog
        var warnings = warnings
        var reset: [String] = []
        var historyReset: [String] = []
        var cropDropped: [String] = []
        for i in catalog.frames.indices {
            var droppedCrop = false
            if catalog.frames[i].history?.dropInvalidCrops() == true { droppedCrop = true }
            if let history = catalog.frames[i].history, !history.isValid {
                catalog.frames[i].history = nil
                historyReset.append(catalog.frames[i].name)
            }
            guard let edit = catalog.frames[i].edit else {
                if droppedCrop { cropDropped.append(catalog.frames[i].name) }
                continue
            }
            if (try? edit.settings.validate()) == nil {
                catalog.frames[i].edit = nil
                reset.append(catalog.frames[i].name)
            } else if let crop = edit.crop, !crop.isValid {
                catalog.frames[i].edit?.crop = nil
                droppedCrop = true
            }
            if droppedCrop { cropDropped.append(catalog.frames[i].name) }
        }
        if !reset.isEmpty {
            warnings.append("Invalid saved settings were reset to defaults for: \(reset.joined(separator: ", ")).")
        }
        if !historyReset.isEmpty {
            warnings.append("History was reset for: \(historyReset.joined(separator: ", ")).")
        }
        if !cropDropped.isEmpty {
            warnings.append("An invalid crop was removed from: \(cropDropped.joined(separator: ", ")).")
        }
        return CatalogLoadResult(catalog: catalog, warning: warnings.isEmpty ? nil : warnings.joined(separator: " "))
    }
}

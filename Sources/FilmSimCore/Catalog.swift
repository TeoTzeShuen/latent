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

/// What the user or an agent wrote about a photo. Stays in the catalog.
public struct PhotoComment: Codable, Sendable, Equatable {
    public enum Author: String, Codable, Sendable {
        case user, agent
    }

    public let text: String
    public let author: Author

    /// Without the blanks around the text; nil if nothing else is in it.
    public init?(_ text: String, by author: Author) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        self.text = text
        self.author = author
    }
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

public struct AgentEdit: Codable, Sendable, Equatable {
    public struct State: Codable, Sendable, Equatable {
        public var flag: PhotoFlag?
        public var rating: Int?
        public var comment: PhotoComment?
        public var edit: CatalogFrameEdit?

        public init(
            flag: PhotoFlag? = nil,
            rating: Int? = nil,
            comment: PhotoComment? = nil,
            edit: CatalogFrameEdit? = nil
        ) {
            self.flag = flag
            self.rating = rating
            self.comment = comment
            self.edit = edit
        }
    }

    /// As the user left it.
    public var before: State
    public var historyBefore: EditHistory?
    /// As the agent left it, to tell the user's later changes apart.
    public var after: State
    public var date: Date

    public init(before: State, historyBefore: EditHistory? = nil, after: State, date: Date = Date()) {
        self.before = before
        self.historyBefore = historyBefore
        self.after = after
        self.date = date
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
    public var comment: PhotoComment?
    /// Shared by the photos added together ("Last Import").
    public var importID: UUID?
    /// nil = not read from the file yet.
    public var capture: CaptureInfo?
    /// `PreviewKey` of the edit the saved thumbnail shows; nil or different = the thumbnail is out of date.
    public var previewKey: String?
    /// Agents may change this photo. nil = no.
    public var agentMayEdit: Bool?
    /// The user's version and the agent's, while there are agent edits to undo.
    public var agentEdit: AgentEdit?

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
        comment: PhotoComment? = nil,
        importID: UUID? = nil,
        capture: CaptureInfo? = nil,
        previewKey: String? = nil,
        agentMayEdit: Bool? = nil,
        agentEdit: AgentEdit? = nil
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
        self.comment = comment
        self.importID = importID
        self.capture = capture
        self.previewKey = previewKey
        self.agentMayEdit = agentMayEdit
        self.agentEdit = agentEdit
    }
}

public struct LatentCatalog: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 5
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

// MARK: - Reading a catalog that doesn't decode as a whole

private extension KeyedDecodingContainer {
    /// The value, or nil if it is absent or can't be read; `lost` lists what can't be read.
    func salvage<T: Decodable>(_ type: T.Type, _ key: Key, _ lost: inout Set<String>) -> T? {
        do {
            return try decodeIfPresent(type, forKey: key)
        } catch {
            lost.insert(key.stringValue)
            return nil
        }
    }
}

/// A photo without the parts that can't be read. Only one without a readable ID or file is left out.
private struct SalvagedFrame: Decodable {
    private enum Key: String, CodingKey {
        case id, name, file, brackets, addedAt, fullWidth, fullHeight, edit, history, flag, rating, comment, importID, capture, previewKey, agentMayEdit, agentEdit
    }

    var frame: CatalogFrame?
    var name: String?
    var lost: Set<String> = []

    init(from decoder: Decoder) {
        guard let c = try? decoder.container(keyedBy: Key.self) else { return }
        let file = c.salvage(CatalogFileRef.self, .file, &lost)
        name = c.salvage(String.self, .name, &lost) ?? file.map { ($0.path as NSString).lastPathComponent }
        guard let id = c.salvage(UUID.self, .id, &lost), let file, let name else { return }
        frame = CatalogFrame(
            id: id, name: name, file: file,
            brackets: c.salvage([CatalogFileRef].self, .brackets, &lost),
            addedAt: c.salvage(Date.self, .addedAt, &lost) ?? Date(),
            fullWidth: c.salvage(Int.self, .fullWidth, &lost) ?? 0,
            fullHeight: c.salvage(Int.self, .fullHeight, &lost) ?? 0,
            edit: c.salvage(CatalogFrameEdit.self, .edit, &lost),
            history: c.salvage(EditHistory.self, .history, &lost),
            flag: c.salvage(PhotoFlag.self, .flag, &lost),
            rating: c.salvage(Int.self, .rating, &lost),
            comment: c.salvage(PhotoComment.self, .comment, &lost),
            importID: c.salvage(UUID.self, .importID, &lost),
            capture: c.salvage(CaptureInfo.self, .capture, &lost),
            previewKey: c.salvage(String.self, .previewKey, &lost),
            agentMayEdit: c.salvage(Bool.self, .agentMayEdit, &lost),
            agentEdit: c.salvage(AgentEdit.self, .agentEdit, &lost)
        )
    }
}

/// A roll with the photos that can be read. Only one without a readable ID is left out.
private struct SalvagedRoll: Decodable {
    private enum Key: String, CodingKey { case id, name, frameIDs }
    private struct PhotoID: Decodable {
        var id: UUID?
        init(from decoder: Decoder) { id = try? UUID(from: decoder) }
    }

    var roll: CatalogRoll?
    var name: String?
    var isWhole = false

    init(from decoder: Decoder) {
        guard let c = try? decoder.container(keyedBy: Key.self) else { return }
        var lost: Set<String> = []
        name = c.salvage(String.self, .name, &lost)
        let photos = c.salvage([PhotoID].self, .frameIDs, &lost) ?? []
        guard let id = c.salvage(UUID.self, .id, &lost) else { return }
        roll = CatalogRoll(id: id, name: name ?? "Roll", frameIDs: photos.compactMap(\.id))
        isWhole = lost.isEmpty && photos.allSatisfy { $0.id != nil }
    }
}

private struct SalvagedCatalog: Decodable {
    var catalog = LatentCatalog()
    var warnings: [String] = []

    private enum Key: String, CodingKey { case activeFrameID, frames, rolls }

    /// Throws if there is no list of photos, or none of them can be read: then the backup is the better choice.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let frames = try c.decode([SalvagedFrame].self, forKey: .frames)
        catalog.frames = frames.compactMap(\.frame)
        guard frames.isEmpty || !catalog.frames.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .frames, in: c, debugDescription: "No photo can be read")
        }
        var lost: Set<String> = []
        catalog.activeFrameID = c.salvage(UUID.self, .activeFrameID, &lost)
        let rolls = c.salvage([SalvagedRoll].self, .rolls, &lost) ?? []
        let ids = Set(catalog.frames.map(\.id))
        catalog.rolls = rolls.compactMap(\.roll).map { roll in
            CatalogRoll(id: roll.id, name: roll.name, frameIDs: roll.frameIDs.filter(ids.contains))
        }

        func warn(_ text: String, _ names: [String?]) {
            if !names.isEmpty { warnings.append("\(text): \(CatalogStore.list(names)).") }
        }
        let kept = frames.filter { $0.frame != nil }
        warn("Photos that couldn't be read were left out", frames.filter { $0.frame == nil }.map(\.name))
        warn("Saved settings couldn't be read and were reset for", kept.filter { $0.lost.contains("edit") }.map(\.name))
        warn("The history couldn't be read and was reset for", kept.filter { $0.lost.contains("history") }.map(\.name))
        warn("Other details, such as the flag or stars, couldn't be read for",
             kept.filter { !$0.lost.subtracting(["edit", "history"]).isEmpty }.map(\.name))
        warn("Rolls that couldn't be read were left out", rolls.filter { $0.roll == nil }.map(\.name))
        warn("Parts of these rolls couldn't be read", rolls.filter { $0.roll != nil && !$0.isWhole }.map(\.name))
        if lost.contains("rolls") { warnings.append("The rolls couldn't be read.") }
        if warnings.isEmpty { warnings.append("A part of the catalog couldn't be read.") }
    }
}

public struct CatalogUpdate: Sendable, Equatable {
    public let sourceURL: URL
    public let fromVersion: Int
    public let photoCount: Int

    public init(sourceURL: URL, fromVersion: Int, photoCount: Int) {
        self.sourceURL = sourceURL
        self.fromVersion = fromVersion
        self.photoCount = photoCount
    }
}

public enum CatalogUpdateError: LocalizedError, Sendable {
    case readOnly(String)

    public var errorDescription: String? {
        switch self {
        case .readOnly(let message): return message
        }
    }
}

public struct CatalogLoadResult: Sendable {
    public var catalog: LatentCatalog
    /// Human-readable; shown in the UI.
    public var warning: String?
    /// The file on disk must stay as it is: a newer Latent wrote it and saving from here would drop what this version doesn't know
    /// about, or it can't be read now, or no copy of a damaged one could be kept.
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
        var result = files.compactMap { Self.decoded($0, warnings: [])?.result }.first ?? loadLegacy()
        let reason = "Another copy of Latent is already open. Changes made here won't be saved. To save, quit both and open one."
        result.warning = [reason, result.warning].compactMap { $0 }.joined(separator: " ")
        result.isReadOnly = true
        return result
    }

    /// Checks whether the catalog on disk is from an older schema version without changing anything on disk.
    public func pendingUpdate() -> CatalogUpdate? {
        var mainDamaged = false
        let mainData: Data?
        do {
            mainData = try Self.contents(of: catalogURL)
        } catch {
            return nil
        }
        if let mainData {
            if let probed = Self.probeUpdate(at: catalogURL, data: mainData) {
                return probed.update
            }
            mainDamaged = true
        }

        let backupData: Data?
        do {
            backupData = try Self.contents(of: backupURL)
        } catch {
            return nil
        }
        if let backupData, let probed = Self.probeUpdate(at: backupURL, data: backupData) {
            return probed.update
        }

        guard FileManager.default.fileExists(atPath: legacyCatalogURL.path) else { return nil }
        for url in [legacyCatalogURL, legacyBackupURL] {
            guard let data = try? Data(contentsOf: url),
                  let probed = Self.probeUpdate(at: url, data: data)
            else { continue }
            if mainDamaged && probed.reading.result.catalog.frames.isEmpty { return nil }
            return probed.update
        }
        return nil
    }

    /// Saves a byte-for-byte copy of `pending.sourceURL`, loads the catalog, and writes it out at the current schema version.
    public func update(from pending: CatalogUpdate, now: Date = Date()) throws -> CatalogLoadResult {
        let original = try Data(contentsOf: pending.sourceURL)
        let copyVersion: Int
        if let version = (try? Self.makeDecoder().decode(SchemaProbe.self, from: original))?.schemaVersion {
            if version >= LatentCatalog.currentSchemaVersion {
                throw CatalogUpdateError.readOnly("The catalog on disk changed before it could be updated.")
            }
            copyVersion = version
        } else {
            copyVersion = pending.fromVersion
        }
        _ = try keepCopy(original, prefix: "catalog-v\(copyVersion)-", now: now)
        var result = load()
        if result.isReadOnly {
            throw CatalogUpdateError.readOnly(result.warning ?? "The catalog couldn't be updated.")
        }
        result.catalog.schemaVersion = LatentCatalog.currentSchemaVersion
        try save(result.catalog)
        return result
    }

    public func load() -> CatalogLoadResult {
        let data: Data?
        do {
            data = try Self.contents(of: catalogURL)
        } catch {
            return openWithoutSaving("Latent couldn't read its catalog. \(error.localizedDescription)")
        }
        guard let data else {
            // Moved aside as damaged by a launch that never got to save, or deleted by hand. On a first run there is no backup.
            do {
                return try loadBackup("The catalog file was missing and has been restored from backup.") ?? loadLegacy()
            } catch {
                return openWithoutSaving("The catalog file is missing and its backup couldn't be read. \(error.localizedDescription)")
            }
        }

        if let reading = Self.decoded(data, warnings: []) {
            if reading.isComplete, !reading.result.isReadOnly { try? data.write(to: backupURL, options: .atomic) }
            // One from a newer Latent says so itself.
            let isDamaged = !reading.isComplete && !reading.result.isReadOnly
            return keepingOriginal(data, of: reading, after: isDamaged ? "Parts of the catalog were damaged." : nil)
        }

        // The catalog is damaged: move it aside so a later save can't overwrite it.
        let aside = corruptURL()
        do {
            try FileManager.default.moveItem(at: catalogURL, to: aside)
        } catch {
            return openWithoutSaving("The catalog is damaged and couldn't be moved aside. \(error.localizedDescription)")
        }
        let asideNote = "The damaged file was kept as \(aside.lastPathComponent)."

        do {
            if let result = try loadBackup("The catalog was damaged and has been restored from backup. \(asideNote)") { return result }
        } catch {
            return openWithoutSaving("The catalog was damaged and its backup couldn't be read. \(error.localizedDescription) \(asideNote)")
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

    /// nil: there is no such file. Any other error says nothing about what is in it.
    private static func contents(of url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    /// nil: there is no backup, or it is damaged. Throws if it can't be read.
    private func loadBackup(_ warning: String) throws -> CatalogLoadResult? {
        guard let data = try Self.contents(of: backupURL) else { return nil }
        return Self.decoded(data, warnings: []).map { keepingOriginal(data, of: $0, after: warning) }
    }

    /// The files stay as they are: nothing is saved, and the last backup is shown if it can be read.
    private func openWithoutSaving(_ reason: String) -> CatalogLoadResult {
        let backup = (try? Data(contentsOf: backupURL)).flatMap { Self.decoded($0, warnings: [])?.result }
        var result = backup ?? loadLegacy()
        let shown = backup != nil ? "This is the last backup." : result.catalog.frames.isEmpty ? nil : "This is an older catalog."
        result.warning = [reason, "Changes made here won't be saved.", shown, result.warning].compactMap { $0 }.joined(separator: " ")
        result.isReadOnly = true
        return result
    }

    /// Keeps `data` as a copy if not all of it is in the catalog that was read from it, since the next save leaves that out for good.
    /// The warning says `what` happened and where the copy is before it lists photos: the window cuts off a long text.
    private func keepingOriginal(_ data: Data, of reading: Reading, after what: String?) -> CatalogLoadResult {
        var result = reading.result
        var kept: String?
        if !reading.isComplete, !result.isReadOnly {
            do {
                kept = "The original file was kept as \(try keepCopy(data).lastPathComponent)."
            } catch {
                kept = "Changes made here won't be saved, because no copy of the damaged catalog could be kept. \(error.localizedDescription)"
                result.isReadOnly = true
            }
        }
        let parts = [what, kept, result.warning].compactMap { $0 }
        result.warning = parts.isEmpty ? nil : parts.joined(separator: " ")
        return result
    }

    private struct SchemaProbe: Decodable { let schemaVersion: Int }

    /// `isComplete`: everything in the file is in the catalog.
    private struct Reading { var result: CatalogLoadResult; var isComplete: Bool }

    private static func probeUpdate(at url: URL, data: Data) -> (reading: Reading, update: CatalogUpdate?)? {
        guard let reading = decoded(data, warnings: []) else { return nil }
        guard let version = (try? makeDecoder().decode(SchemaProbe.self, from: data))?.schemaVersion,
              version < LatentCatalog.currentSchemaVersion
        else { return (reading, nil) }
        return (reading, CatalogUpdate(sourceURL: url, fromVersion: version, photoCount: reading.result.catalog.frames.count))
    }

    /// The catalog in `data` (the main file or its backup), without what can't be read; nil if that is all of it. One from a newer
    /// Latent is read-only.
    private static func decoded(_ data: Data, warnings: [String]) -> Reading? {
        let decoder = makeDecoder()
        let whole = try? decoder.decode(LatentCatalog.self, from: data)
        let salvaged = whole == nil ? try? decoder.decode(SalvagedCatalog.self, from: data) : nil
        let catalog = whole ?? salvaged?.catalog
        let lost = salvaged?.warnings ?? []
        if let version = (try? decoder.decode(SchemaProbe.self, from: data))?.schemaVersion,
           version > LatentCatalog.currentSchemaVersion {
            let warning = "This catalog was saved by a newer version of Latent. Changes made here won't be saved."
            var reading = validated(catalog ?? .empty, warnings: warnings + [warning] + lost)
            reading.result.isReadOnly = true
            return reading
        }
        return catalog.map {
            var reading = validated($0, warnings: warnings + lost)
            if salvaged != nil { reading.isComplete = false }
            return reading
        }
    }

    /// Reads a schema 1 catalog without touching its files.
    private func loadLegacy() -> CatalogLoadResult {
        guard FileManager.default.fileExists(atPath: legacyCatalogURL.path) else {
            return CatalogLoadResult(catalog: .empty)
        }
        for (url, warnings) in [
            (legacyCatalogURL, []),
            (legacyBackupURL, ["The previous catalog was damaged; its backup was used."]),
        ] {
            if let data = try? Data(contentsOf: url),
               var result = Self.decoded(data, warnings: warnings)?.result {
                result.catalog.schemaVersion = LatentCatalog.currentSchemaVersion
                return result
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
            && files?.contains { $0.hasPrefix(Self.corruptPrefix) } == false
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

    private static let corruptPrefix = "catalog.corrupt-"

    /// An unused name for a damaged catalog. `canPrune` knows it by its start.
    private func corruptURL() -> URL {
        datedURL(prefix: Self.corruptPrefix)
    }

    private func datedURL(prefix: String, now: Date = Date()) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: now)
        var target = directory.appendingPathComponent("\(prefix)\(stamp).json")
        var n = 1
        while FileManager.default.fileExists(atPath: target.path) {
            n += 1
            target = directory.appendingPathComponent("\(prefix)\(stamp)-\(n).json")
        }
        return target
    }

    /// Launches that end without saving read the same file again, and one copy of it is enough.
    private func keepCopy(_ data: Data, prefix: String = corruptPrefix, now: Date = Date()) throws -> URL {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        if let same = files.first(where: {
            $0.lastPathComponent.hasPrefix(prefix)
                && (try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize == data.count && (try? Data(contentsOf: $0)) == data
        }) {
            return same
        }
        let copy = datedURL(prefix: prefix, now: now)
        try data.write(to: copy, options: .atomic)
        return copy
    }

    /// "a.dng, b.dng and 3 more"; nil = no name could be read.
    static func list(_ names: [String?]) -> String {
        let known = names.compactMap { $0 }
        let shown = known.prefix(5).joined(separator: ", ")
        let rest = names.count - min(known.count, 5)
        if rest == 0 { return shown }
        return shown.isEmpty ? "\(rest) without a name" : "\(shown) and \(rest) more"
    }

    /// The same photo twice under one ID is kept once; a different photo under that ID gets its own.
    private static func separateDuplicates(_ catalog: inout LatentCatalog) -> (dropped: [String], renumbered: [String]) {
        func paths(_ frame: CatalogFrame) -> [String] {
            ([frame.file] + (frame.brackets ?? [])).map { URL(fileURLWithPath: $0.path).standardizedFileURL.path }
        }
        var seen: [UUID: [CatalogFrame]] = [:]
        var dropped: [String] = []
        var renumbered: [String] = []
        catalog.frames = catalog.frames.compactMap { frame in
            let others = seen[frame.id] ?? []
            if others.contains(where: { paths($0) == paths(frame) }) {
                dropped.append(frame.name)
                return nil
            }
            seen[frame.id] = others + [frame]
            guard !others.isEmpty else { return frame }
            var frame = frame
            frame.id = UUID()
            // The saved thumbnail is the first one's.
            frame.previewKey = nil
            renumbered.append(frame.name)
            return frame
        }
        return (dropped, renumbered)
    }

    /// Frames whose edit fails validation keep their place but lose the edit (falls back to defaults). An invalid crop is
    /// dropped on its own: the rest of the edit (and of each history step) is kept.
    private static func validated(_ catalog: LatentCatalog, warnings: [String]) -> Reading {
        var catalog = catalog
        var warnings = warnings
        let before = warnings.count
        let (dropped, renumbered) = separateDuplicates(&catalog)
        var reset: [String] = []
        var historyReset: [String] = []
        var cropDropped: [String] = []
        var agentEditDropped: [String] = []
        func isValidEdit(_ edit: CatalogFrameEdit?) -> Bool {
            guard let edit else { return true }
            return (try? edit.settings.validate()) != nil && (edit.crop?.isValid ?? true)
        }
        for i in catalog.frames.indices {
            var droppedCrop = false
            if catalog.frames[i].history?.dropInvalidCrops() == true { droppedCrop = true }
            if let history = catalog.frames[i].history, !history.isValid {
                catalog.frames[i].history = nil
                historyReset.append(catalog.frames[i].name)
            }
            if let agentEdit = catalog.frames[i].agentEdit {
                let historyValid = agentEdit.historyBefore.map {
                    $0.isValid && $0.steps.allSatisfy { $0.edit.crop?.isValid ?? true }
                } ?? true
                if !isValidEdit(agentEdit.before.edit) || !isValidEdit(agentEdit.after.edit) || !historyValid {
                    catalog.frames[i].agentEdit = nil
                    agentEditDropped.append(catalog.frames[i].name)
                }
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
        if !dropped.isEmpty {
            warnings.append("Photos listed twice were kept once: \(list(dropped)).")
        }
        if !renumbered.isEmpty {
            warnings.append("Photos mixed up with another one were separated from it: \(list(renumbered)).")
        }
        if !reset.isEmpty {
            warnings.append("Invalid saved settings were reset to defaults for: \(list(reset)).")
        }
        if !historyReset.isEmpty {
            warnings.append("History was reset for: \(list(historyReset)).")
        }
        if !cropDropped.isEmpty {
            warnings.append("An invalid crop was removed from: \(list(cropDropped)).")
        }
        if !agentEditDropped.isEmpty {
            warnings.append("Saved agent undo data was invalid and was removed for: \(list(agentEditDropped)).")
        }
        return Reading(
            result: CatalogLoadResult(catalog: catalog, warning: warnings.isEmpty ? nil : warnings.joined(separator: " ")),
            isComplete: warnings.count == before
        )
    }
}

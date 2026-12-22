import CoreServices
import Foundation
import SQLite3

/// Reads flags and star ratings from Lightroom Classic catalogs. Lightroom keeps flags only there, not in XMP.
/// Lightroom's files are never locked or written. While it is open, the latest changes are only in `<catalog>-wal`, which SQLite
/// can't read without writing next to the catalog, so a temporary copy of both files is read instead.
public enum LightroomCatalog {
    public enum ReadError: Error { case unreadable(String) }

    /// Every Lightroom Classic catalog Spotlight knows on this Mac, most recently changed first.
    public static func discover() -> [URL] {
        guard let query = MDQueryCreate(kCFAllocatorDefault, "kMDItemFSName == '*.lrcat'" as CFString, nil, nil),
              MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        var found: [(url: URL, date: Date)] = []
        for i in 0..<MDQueryGetResultCount(query) {
            guard let raw = MDQueryGetResultAtIndex(query, i) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
            guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String else { continue }
            let url = URL(fileURLWithPath: path)
            found.append((url, lastChanged(url)))
        }
        return found.sorted { $0.date > $1.date }.map(\.url)
    }

    /// Includes changes that aren't in the main file yet.
    static func lastChanged(_ catalog: URL) -> Date {
        [catalog, walURL(catalog)].compactMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
            .max() ?? .distantPast
    }

    private static func walURL(_ catalog: URL) -> URL { URL(fileURLWithPath: catalog.path + "-wal") }

    /// Marks of every photo in the catalog, by `pathKey`. Photos without marks are included; virtual copies are not.
    public static func readMarks(_ catalog: URL) throws -> [String: PhotoMarks] {
        guard fileSize(walURL(catalog)) > 0 else { return try query(catalog, name: catalog.lastPathComponent, immutable: true) }
        let folder = try ScratchFolder.make("LatentLightroom")
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent("catalog.db")
        try copyWithWAL(catalog, to: copy)
        return try query(copy, name: catalog.lastPathComponent, immutable: false)
    }

    private static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Copies the catalog and its -wal so that they belong together. Within an APFS volume the copies are clones: instant, and they
    /// take no space. From another volume the data is copied, if there is room for it. `afterCopy` is for tests.
    static func copyWithWAL(_ catalog: URL, to copy: URL, afterCopy: () -> Void = {}) throws {
        let fm = FileManager.default
        // Lightroom may add to the -wal meanwhile: SQLite ignores an incomplete end. But once the main file has changed or the -wal
        // has started over (its header is new), the two copies may be from different moments.
        func state() -> [AnyHashable?] {
            let main = try? fm.attributesOfItem(atPath: catalog.path)
            let wal = try? FileHandle(forReadingFrom: walURL(catalog))
            defer { try? wal?.close() }
            return [main?[.modificationDate] as? Date, main?[.size] as? NSNumber, try? wal?.read(upToCount: 32)]
        }
        for attempt in 0..<5 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.2) }
            let before = state()
            for (from, to) in [(catalog, copy), (walURL(catalog), walURL(copy))] {
                try? fm.removeItem(at: to)
                // Lightroom removes the -wal when it quits.
                guard fm.fileExists(atPath: from.path) else { continue }
                if clonefile(from.path, to.path, 0) != 0 {
                    let free = try copy.deletingLastPathComponent()
                        .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
                    guard free > fileSize(from) + 1 << 30 else { throw ReadError.unreadable(catalog.lastPathComponent) }
                    try fm.copyItem(at: from, to: to)
                }
            }
            afterCopy()
            if state() == before { return }
        }
        throw ReadError.unreadable(catalog.lastPathComponent)
    }

    private static func query(_ catalog: URL, name: String, immutable: Bool) throws -> [String: PhotoMarks] {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#%")
        let path = catalog.path.addingPercentEncoding(withAllowedCharacters: allowed) ?? catalog.path
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2("file:\(path)\(immutable ? "?immutable=1" : "")", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            throw ReadError.unreadable(name)
        }
        let sql = """
            SELECT r.absolutePath || d.pathFromRoot || f.baseName || '.' || f.extension, i.pick, i.rating
            FROM Adobe_images i
            JOIN AgLibraryFile f ON f.id_local = i.rootFile
            JOIN AgLibraryFolder d ON d.id_local = f.folder
            JOIN AgLibraryRootFolder r ON r.id_local = d.rootFolder
            WHERE i.masterImage IS NULL
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw ReadError.unreadable(name)
        }
        var result: [String: PhotoMarks] = [:]
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 0) {
                let pick = sqlite3_column_double(statement, 1)
                result[pathKey(String(cString: text))] = PhotoMarks(
                    flag: pick > 0 ? .pick : pick < 0 ? .reject : nil,
                    rating: PhotoMarks.whole(sqlite3_column_double(statement, 2)) ?? 0
                )
            }
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw ReadError.unreadable(name) }
        return result
    }

    /// Marks for `paths` (keyed by the given path) and the names of the catalogs they came from. A photo in several
    /// catalogs takes the most recently changed one's word, so an old backup can't bring back a removed flag.
    public static func marks(for paths: [String], in catalogs: [URL]) -> (marks: [String: PhotoMarks], sources: [String]) {
        var remaining = Dictionary(paths.map { (pathKey($0), $0) }, uniquingKeysWith: { a, _ in a })
        var marks: [String: PhotoMarks] = [:]
        var sources: [String] = []
        for catalog in catalogs where !remaining.isEmpty {
            guard let all = try? readMarks(catalog) else { continue }
            var used = false
            for (key, path) in remaining {
                guard let mark = all[key] else { continue }
                remaining[key] = nil
                marks[path] = mark
                used = used || !mark.isEmpty
            }
            if used { sources.append(catalog.deletingPathExtension().lastPathComponent) }
        }
        return (marks, sources)
    }

    /// Mac volumes ignore case, and file systems differ in how they store accents.
    static func pathKey(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }
}

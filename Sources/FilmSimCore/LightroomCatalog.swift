import CoreServices
import Foundation
import SQLite3

/// Reads flags and star ratings from Lightroom Classic catalogs. Lightroom keeps flags only there, not in XMP.
/// Catalogs are opened immutable: no locks, no journal, nothing written, and it works while Lightroom has them open.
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
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            found.append((url, date ?? .distantPast))
        }
        return found.sorted { $0.date > $1.date }.map(\.url)
    }

    /// Marks of every photo in the catalog, by `pathKey`. Photos without marks are included; virtual copies are not.
    public static func readMarks(_ catalog: URL) throws -> [String: PhotoMarks] {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#%")
        let path = catalog.path.addingPercentEncoding(withAllowedCharacters: allowed) ?? catalog.path
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2("file:\(path)?immutable=1", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            throw ReadError.unreadable(catalog.lastPathComponent)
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
            throw ReadError.unreadable(catalog.lastPathComponent)
        }
        var result: [String: PhotoMarks] = [:]
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 0) {
                let pick = sqlite3_column_double(statement, 1)
                result[pathKey(String(cString: text))] = PhotoMarks(
                    flag: pick > 0 ? .pick : pick < 0 ? .reject : nil,
                    rating: Int(sqlite3_column_double(statement, 2))
                )
            }
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw ReadError.unreadable(catalog.lastPathComponent) }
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

import Foundation

/// Size and modification date of a file (or of all files of a bracket merge). Anything made from the file is out of date
/// once this has changed.
public struct FileStamp: Hashable, Sendable {
    public let text: String
    /// Of the newest file.
    public let modified: Date

    /// nil if any of the files isn't there.
    public init?(_ urls: [URL]) {
        var parts: [String] = []
        var newest = 0.0
        for url in urls {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            parts.append("\(info.st_size)-\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)")
            newest = max(newest, Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        }
        text = parts.joined(separator: "+")
        modified = Date(timeIntervalSince1970: newest)
    }

    /// Whether the picture at `made` was saved after the photo's file.
    public func isOlder(than made: URL) -> Bool {
        FileStamp([made]).map { modified <= $0.modified } ?? false
    }
}

import Foundation

/// Folders for data that must not outlive this run, in the Mac's temporary folder.
public enum ScratchFolder {
    /// A new folder. First deletes the ones with the same `name` that a crashed run left behind.
    public static func make(_ name: String, in parent: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let fm = FileManager.default
        let prefix = "\(name)-"
        for old in (try? fm.contentsOfDirectory(atPath: parent.path)) ?? [] where old.hasPrefix(prefix) {
            // "name-<process id>-<UUID>"
            guard let pid = old.dropFirst(prefix.count).split(separator: "-").first.flatMap({ Int32($0) }), pid > 0,
                  kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? fm.removeItem(at: parent.appendingPathComponent(old))
        }
        let folder = parent.appendingPathComponent("\(prefix)\(getpid())-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

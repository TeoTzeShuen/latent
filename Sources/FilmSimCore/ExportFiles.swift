import Foundation

/// The files and folders of an export on disk.
public enum ExportFiles {
    // MARK: - Names

    /// One folder name from what was typed, or from a roll's name. "" = no subfolder. Never hidden, and never "." or "..".
    public static func folderName(_ text: String) -> String {
        // Finder shows a ":" on disk as "/", and has no ":" of its own.
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "/", with: ":")
        return String(name.drop { $0 == "." || $0.isWhitespace })
    }

    /// The name of an exported photo without ending: "DSC01234_portra400". An add-on's ID can be any text.
    public static func baseName(photo: String, film: String) -> String {
        "\(photo)_\(film)".replacingOccurrences(of: "/", with: ":")
    }

    /// The names in a folder; none if it isn't there yet.
    public static func names(in folder: URL) throws -> Set<String> {
        do {
            return Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return []
        }
    }

    // MARK: - Disk

    /// What Finder shows as available: with what macOS clears by itself when needed. nil if it can't be told.
    public static func freeSpace(at folder: URL) -> Int64? {
        // A new URL, because a URL remembers its values.
        let values = try? URL(fileURLWithPath: folder.path, isDirectory: true)
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // The first is 0 on network and some external disks.
        return [values?.volumeAvailableCapacityForImportantUsage, values?.volumeAvailableCapacity.map(Int64.init)].compactMap { $0 }.max()
    }

    /// Why nothing can be saved in a folder.
    public enum Obstacle: Error, LocalizedError, Equatable, Sendable {
        case gone(URL)
        case notWritable(URL)
        case full(URL)

        public var message: String {
            switch self {
            case let .gone(folder): "The folder “\(Self.name(folder))” can’t be found."
            case let .notWritable(folder): "Latent isn’t allowed to save files in the folder “\(Self.name(folder))”."
            case let .full(folder): "There isn’t enough free space on the disk with the folder “\(Self.name(folder))”."
            }
        }

        public var errorDescription: String? { message }

        private static func name(_ folder: URL) -> String {
            FileManager.default.displayName(atPath: folder.path)
        }
    }

    /// What keeps files from being saved in `folder`, before the start or after a write failed with `error`. nil = the folder is fine, so
    /// the error was only that file's.
    /// - Parameter bytes: what one photo needs (`ExportPlan.Entry.estimatedBytes`), not the whole batch: this compares with the
    ///   space that is free right now, without what macOS could still clear.
    public static func obstacle(in folder: URL, needing bytes: Int64, after error: Error? = nil) -> Obstacle? {
        var info = stat()
        guard stat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return .gone(folder) }
        guard access(folder.path, W_OK | X_OK) == 0 else { return .notWritable(folder) }
        if let error, isDiskFull(error) { return .full(folder) }
        var disk = statfs()
        if statfs(folder.path, &disk) == 0, Int64(disk.f_bavail) * Int64(disk.f_bsize) < bytes { return .full(folder) }
        return nil
    }

    private static func isDiskFull(_ error: Error) -> Bool {
        let error = error as NSError
        switch error.domain {
        case NSPOSIXErrorDomain where [ENOSPC, EDQUOT].contains(Int32(error.code)): return true
        case NSCocoaErrorDomain where error.code == NSFileWriteOutOfSpaceError: return true
        default: return error.underlyingErrors.contains(where: isDiskFull)
        }
    }

    // MARK: - Putting finished files into place

    /// Moves the finished files of a photo to their names, all or none, and returns where they are. `finished` are temporary files in the
    /// order of `entry.files`, each on the disk of its folder. Only files with `replaces` are replaced, and only if they are still as they
    /// were at the check. If any other name is taken by now, all files get the next number that is free. Throws `POSIXError`; then
    /// everything is as before.
    ///
    /// A file that is replaced ends up in the place of the finished one, so delete the temporary folder afterwards.
    public static func place(_ finished: [URL], for entry: ExportPlan.Entry) throws -> [URL] {
        precondition(finished.count == entry.files.count)
        let first = entry.urls
        if try place(finished, at: first, replacing: entry.files.map(\.replaces)) { return first }
        // Every number taken is as good as impossible, but two versions in one folder (a link) would never find one.
        for number in (entry.number + 1)...(entry.number + 10_000) {
            let targets = entry.urls(number: number)
            if try place(finished, at: targets, replacing: targets.map { _ in nil }) { return targets }
        }
        throw POSIXError(.EEXIST)
    }

    /// false, with everything as before, if a name is taken.
    private static func place(_ finished: [URL], at targets: [URL], replacing stamps: [FileStamp?]) throws -> Bool {
        var undo: [() -> Void] = []
        defer { undo.reversed().forEach { $0() } }

        // An empty file claims a name on every kind of disk; only some can rename without replacing. All names first, then the files.
        var replaces: [Bool] = []
        for (target, stamp) in zip(targets, stamps) {
            let isReplaced = stamp != nil && FileStamp([target]) == stamp
            replaces.append(isReplaced)
            if isReplaced { continue }
            let claim = open(target.path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
            if claim < 0, errno == EEXIST { return false }
            try check(claim)
            close(claim)
            undo.append { unlink(target.path) }
        }
        for index in targets.indices {
            let (file, target) = (finished[index], targets[index])
            if replaces[index] {
                try swap(file, target)
                undo.append { try? swap(file, target) }
                // Now nobody else can change it any more.
                guard FileStamp([file]) == stamps[index] else { return false }
            } else {
                try check(rename(file.path, target.path))
                undo.append { rename(target.path, file.path) }
            }
        }
        undo = []
        return true
    }

    /// Exchanges two files, so that the replaced one can be brought back.
    private static func swap(_ file: URL, _ target: URL) throws {
        if renamex_np(file.path, target.path, UInt32(RENAME_SWAP)) == 0 { return }
        guard errno == ENOTSUP || errno == EINVAL else { return try check(-1) }
        // ExFAT and network disks can't do it in one step.
        let aside = file.path + ".replaced"
        try check(rename(target.path, aside))
        do {
            try check(rename(file.path, target.path))
        } catch {
            rename(aside, target.path)
            throw error
        }
        try check(rename(aside, file.path))
    }

    private static func check(_ result: Int32) throws {
        if result < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

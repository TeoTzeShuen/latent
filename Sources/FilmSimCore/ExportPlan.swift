import Foundation

/// Which files a batch writes, and under which names. Worked out once before the start, from what is in the folders at that moment.
public struct ExportPlan: Sendable, Equatable {
    public struct Photo: Sendable, Equatable {
        public var id: UUID
        /// File name without ending, such as "DSC01234_portra400" (see `ExportFiles.baseName`).
        public var baseName: String
        /// Size after the crop, 0 if not known.
        public var width: Int
        public var height: Int

        public init(id: UUID, baseName: String, width: Int, height: Int) {
            self.id = id
            self.baseName = baseName
            self.width = width
            self.height = height
        }
    }

    public struct Version: Sendable, Equatable {
        public var settings: ExportSettings
        /// Complete, with the subfolders.
        public var folder: URL

        public init(settings: ExportSettings, folder: URL) {
            self.settings = settings
            self.folder = folder
        }
    }

    /// What to do with files that are there already.
    public enum ExistingFiles: Sendable, CaseIterable {
        case keepBoth, replace, skip
    }

    /// What is written of one photo.
    public struct Entry: Sendable, Equatable {
        public let id: UUID
        public let baseName: String
        /// 1 = the name as it is, 2 = with "-2" at the end, and so on. The same for all versions.
        public let number: Int
        /// Empty if nothing is needed, so the photo isn't developed.
        public var files: [File]

        public var urls: [URL] { urls(number: number) }

        func urls(number: Int) -> [URL] {
            files.map { $0.folder.appendingPathComponent("\(stem(baseName, number)).\($0.fileExtension)", isDirectory: false) }
        }

        public var estimatedBytes: Int64 { files.reduce(0) { $0 + $1.estimatedBytes } }
    }

    public struct File: Sendable, Equatable {
        /// Index in `versions`.
        public let version: Int
        public let folder: URL
        public let fileExtension: String
        public let estimatedBytes: Int64
        /// The file the user agreed to replace, as it was at the check. nil = nothing is replaced.
        public var replaces: FileStamp?
    }

    /// In the order of the photos.
    public let entries: [Entry]
    /// Files of this batch that exist already, the same whatever the choice.
    public let clashes: Int
    /// Only of the files that will be written.
    public var estimatedBytes: Int64 { entries.reduce(0) { $0 + $1.estimatedBytes } }

    /// - Parameters:
    ///   - existing: the names in each version's folder (see `ExportFiles.names`).
    ///   - mayReplace: asked for each file that Replace would replace; nil if it never may, such as a photo in the catalog or a folder.
    public init(
        photos: [Photo], versions: [Version], existing: [Set<String>], choice: ExistingFiles, mayReplace: (URL) -> FileStamp?
    ) {
        let onDisk = existing.map { Set($0.map(folded)) }
        let endings = versions.map(\.settings.format.fileExtension)
        let bytes = Self.estimatedBytes(of: photos, versions: versions)

        // All versions of a photo have the same stem and each version always the same ending, so one set of stems is enough.
        // `natural` is how the names would be in empty folders: what the question counts, and the only files Replace may replace.
        var natural = Set<String>(), taken = Set<String>()
        var clashes = 0
        var entries: [Entry] = []
        for (index, photo) in photos.enumerated() {
            let base = folded(photo.baseName)
            func exists(_ number: Int, _ version: Int) -> Bool {
                onDisk[version].contains(folded("\(stem(base, number)).\(endings[version])"))
            }
            func firstNumber(where isFree: (Int) -> Bool) -> Int { (1...).first(where: isFree)! }
            func nextFree() -> Int {
                firstNumber { number in
                    !taken.contains(stem(base, number)) && !versions.indices.contains { exists(number, $0) }
                }
            }

            var number = firstNumber { !natural.contains(stem(base, $0)) }
            natural.insert(stem(base, number))
            let present = versions.indices.filter { exists(number, $0) }
            clashes += present.count

            var files = versions.indices.map {
                File(version: $0, folder: versions[$0].folder, fileExtension: endings[$0], estimatedBytes: bytes[index][$0], replaces: nil)
            }
            switch choice {
            case .keepBoth:
                number = nextFree()
            case .skip:
                files.removeAll { present.contains($0.version) }
            case .replace:
                let urls = Entry(id: photo.id, baseName: photo.baseName, number: number, files: files).urls
                for version in present { files[version].replaces = mayReplace(urls[version]) }
                // A photo before this one may have moved on to this number.
                if taken.contains(stem(base, number)) || present.contains(where: { files[$0].replaces == nil }) {
                    for version in present { files[version].replaces = nil }
                    number = nextFree()
                }
            }
            taken.insert(stem(base, number))
            entries.append(Entry(id: photo.id, baseName: photo.baseName, number: number, files: files))
        }
        self.entries = entries
        self.clashes = clashes
    }

    /// Whether two versions would get the same path: same folder, same ending. Such a batch can't start.
    public static func versionsCollide(_ versions: [Version]) -> Bool {
        let paths = versions.map {
            folded("\($0.folder.resolvingSymlinksInPath().standardizedFileURL.path)/.\($0.settings.format.fileExtension)")
        }
        return Set(paths).count < paths.count
    }

    // MARK: - Size

    /// Size of the finished file. For TIFF, which isn't compressed, right to a few kilobytes. For PNG and JPEG a cautious guess: of 30
    /// developed pictures, the ones with the most grain took 5.7 bytes a pixel as PNG, and as JPEG 0.6 at quality 90 and 2.6 at 100.
    public static func estimatedBytes(width: Int, height: Int, settings: ExportSettings) -> Int64 {
        var pixels = Double(width) * Double(height)
        let longEdge = max(width, height)
        if settings.limitsSize, longEdge > settings.longEdge {
            let scale = Double(max(settings.longEdge, 1)) / Double(longEdge)
            pixels *= scale * scale
        }
        let bytesPerPixel: Double
        switch settings.format {
        case .tiff16, .png16: bytesPerPixel = 6
        case .tiff32: bytesPerPixel = 12
        case .jpeg: bytesPerPixel = settings.quality >= 100 ? 3 : 0.1 + 0.008 * Double(max(settings.quality, 0))
        }
        return Int64(pixels * bytesPerPixel) + 20_000
    }

    /// Per photo and version. A photo of unknown size counts like the average of the others, or 40 megapixels.
    private static func estimatedBytes(of photos: [Photo], versions: [Version]) -> [[Int64]] {
        let known = photos.filter { $0.width > 0 && $0.height > 0 }
        let unknown = versions.map { version in
            known.isEmpty
                ? estimatedBytes(width: 7746, height: 5164, settings: version.settings)
                : known.map { estimatedBytes(width: $0.width, height: $0.height, settings: version.settings) }.reduce(0, +)
                    / Int64(known.count)
        }
        return photos.map { photo in
            guard photo.width > 0, photo.height > 0 else { return unknown }
            return versions.map { estimatedBytes(width: photo.width, height: photo.height, settings: $0.settings) }
        }
    }
}

private func stem(_ baseName: String, _ number: Int) -> String {
    number == 1 ? baseName : "\(baseName)-\(number)"
}

/// The usual Mac disk doesn't tell upper from lower case. (Nor "é" from "e" + accent, but Swift compares strings like that anyway.)
private func folded(_ name: String) -> String {
    name.folding(options: .caseInsensitive, locale: nil)
}

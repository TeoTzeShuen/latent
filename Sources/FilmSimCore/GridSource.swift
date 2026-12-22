import Foundation

/// A small scene-linear copy of a photo (RGB half floats), so a new look can be rendered as a thumbnail without decoding
/// the RAW again.
public struct GridSource: Sendable {
    public static let maxLongEdge = 640
    /// The digit goes up when RAW decoding changes, so that copies made by the old decoder aren't used.
    private static let magic = Data("LTGS2".utf8)

    private struct Header: Codable {
        var width: Int
        var height: Int
        var fullWidth: Int
        var fullHeight: Int
        var colorSpace: String
        var metadata: RawImageMetadata
        /// `FileStamp.text` of the photo's file; nil in copies made by older versions.
        var file: String?
    }

    public let image: LinearImage
    public let fullWidth: Int
    public let fullHeight: Int
    let file: String?

    /// Downsamples `proxy` to the grid size. `stamp`: the photo's file, as it was when it was decoded.
    public init(proxy: LinearImage, fullWidth: Int, fullHeight: Int, stamp: FileStamp? = nil) {
        image = proxy.downsampled(maxLongEdge: Self.maxLongEdge)
        self.fullWidth = fullWidth
        self.fullHeight = fullHeight
        file = stamp?.text
    }

    public func encoded() throws -> Data {
        let header = try JSONEncoder().encode(Header(
            width: image.width, height: image.height, fullWidth: fullWidth, fullHeight: fullHeight,
            colorSpace: image.colorSpace.rawValue, metadata: image.metadata, file: file
        ))
        var data = Self.magic
        withUnsafeBytes(of: UInt32(header.count).littleEndian) { data.append(contentsOf: $0) }
        data.append(header)
        let limit = Float(Float16.greatestFiniteMagnitude)
        let count = image.width * image.height
        let half = [Float16](unsafeUninitializedCapacity: count * 3) { out, initialized in
            image.pixels.withUnsafeBufferPointer { px in
                for i in 0..<count {
                    for c in 0..<3 {
                        out[i * 3 + c] = Float16(min(max(px[i * 4 + c], -limit), limit))
                    }
                }
            }
            initialized = count * 3
        }
        half.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    /// nil if `data` isn't a complete grid source.
    public init?(data: Data) {
        let start = Self.magic.count + 4
        guard data.count > start, data.prefix(Self.magic.count) == Self.magic else { return nil }
        let length = Int(data.dropFirst(Self.magic.count).prefix(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard data.count >= start + length,
              let header = try? JSONDecoder().decode(Header.self, from: data.dropFirst(start).prefix(length)),
              let space = WorkingColorSpace(rawValue: header.colorSpace),
              header.width > 0, header.height > 0,
              header.width <= Self.maxLongEdge, header.height <= Self.maxLongEdge else { return nil }
        let count = header.width * header.height
        let body = data.dropFirst(start + length)
        guard body.count == count * 6 else { return nil }
        var half = [Float16](repeating: 0, count: count * 3)
        _ = half.withUnsafeMutableBytes { body.copyBytes(to: $0) }
        let pixels = [Float](unsafeUninitializedCapacity: count * 4) { out, initialized in
            for i in 0..<count {
                out[i * 4] = Float(half[i * 3])
                out[i * 4 + 1] = Float(half[i * 3 + 1])
                out[i * 4 + 2] = Float(half[i * 3 + 2])
                out[i * 4 + 3] = 1
            }
            initialized = count * 4
        }
        image = LinearImage(
            width: header.width, height: header.height, colorSpace: space, pixels: pixels, metadata: header.metadata
        )
        fullWidth = header.fullWidth
        fullHeight = header.fullHeight
        file = header.file
    }
}

/// Grid sources on disk: a cache, safe to delete at any time.
public struct GridSourceStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func url(frameID: UUID, decodeMode: RawDecodeMode, highlightMode: RawHighlightMode) -> URL {
        directory.appendingPathComponent("\(frameID.uuidString)-\(decodeMode.rawValue)-\(highlightMode.rawValue).lin")
    }

    /// nil if there is no copy, or if the photo's file has changed since it was made (`stamp` is the file as it is now).
    public func load(frameID: UUID, decodeMode: RawDecodeMode, highlightMode: RawHighlightMode, stamp: FileStamp? = nil) -> GridSource? {
        let url = url(frameID: frameID, decodeMode: decodeMode, highlightMode: highlightMode)
        guard let source = (try? Data(contentsOf: url)).flatMap(GridSource.init(data:)) else { return nil }
        guard let stamp, source.file != stamp.text else { return source }
        // A copy made by an older version doesn't say what file it was made from: it counts if it is newer than the photo.
        return source.file == nil && stamp.isOlder(than: url) ? source : nil
    }

    public func save(_ source: GridSource, frameID: UUID, decodeMode: RawDecodeMode, highlightMode: RawHighlightMode) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try source.encoded().write(
            to: url(frameID: frameID, decodeMode: decodeMode, highlightMode: highlightMode), options: .atomic
        )
    }

    public func remove(frameID: UUID) {
        for file in files() where file.url.lastPathComponent.hasPrefix(frameID.uuidString) {
            try? FileManager.default.removeItem(at: file.url)
        }
    }

    /// Deletes copies of photos no longer in the catalog, then the oldest ones until the rest fit in `maxBytes`.
    public func trim(keeping frameIDs: Set<UUID>?, maxBytes: Int) {
        var total = 0
        for file in files().sorted(by: { $0.date > $1.date }) {
            let known = frameIDs.map { ids in UUID(uuidString: String(file.url.lastPathComponent.prefix(36))).map(ids.contains) ?? false } ?? true
            total += file.size
            if !known || total > maxBytes {
                try? FileManager.default.removeItem(at: file.url)
                total -= file.size
            }
        }
    }

    private func files() -> [(url: URL, size: Int, date: Date)] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        return urls.filter { $0.pathExtension == "lin" }.map { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return (url, values?.fileSize ?? 0, values?.contentModificationDate ?? .distantPast)
        }
    }
}

import CoreImage
import Foundation

/// DNGs compressed as JPEG XL, such as Lightroom's HDR merges. LibRaw can't unpack them without Adobe's SDK, macOS can.
enum JPEGXLDNG {
    /// The picture in camera colours, as stored: black is 0 and the file's WhiteLevel 1.0. Four values per pixel, the last one unused.
    struct Samples {
        var width: Int
        var height: Int
        var pixels: [Float]
        /// Stored as floating-point numbers, so values above 1.0 are real.
        var isFloat: Bool
    }

    /// nil if the file isn't such a DNG or macOS can't read it.
    static func decode(url: URL) -> Samples? {
        guard let file = try? Data(contentsOf: url, options: .mappedIfSafe), var tiff = TIFF(file), let main = tiff.directory(at: tiff.firstDirectory) else {
            return nil
        }
        let directories = [main] + (main.first { $0.tag == 330 }.map(tiff.integers) ?? []).compactMap(tiff.directory)
        func value(_ tag: Int, in directory: [TIFF.Entry]) -> Int? { directory.first { $0.tag == tag }.flatMap { tiff.integers($0).first } }
        // SubfileType 0 is the full picture, compression 52546 JPEG XL.
        guard let picture = directories.first(where: { value(254, in: $0) ?? 0 == 0 }), value(259, in: picture) == 52546 else { return nil }
        // macOS cuts off at the WhiteLevel, but in a float file there is light above it. Twice the level is as far as 16-bit floats
        // reach over Lightroom's 32768, and macOS ignores levels over 65536.
        let isFloat = value(339, in: picture) == 3
        var room: Float = 1
        if isFloat, value(50714, in: picture) ?? 0 == 0, let white = picture.first(where: { $0.tag == 50717 }), tiff.doubleWhiteLevel(white) {
            room = 2
        }
        guard let changed = tiff.directory(at: tiff.firstDirectory),
              let raw = CIRAWFilter(imageData: tiff.withoutColourInformation(changed), identifierHint: "com.adobe.raw-image") else { return nil }
        // Nothing but unpacking.
        raw.baselineExposure = 0
        raw.shadowBias = 0
        raw.boostAmount = 0
        raw.boostShadowAmount = 0
        raw.localToneMapAmount = 0
        raw.contrastAmount = 0
        raw.sharpnessAmount = 0
        raw.detailAmount = 0
        raw.moireReductionAmount = 0
        raw.luminanceNoiseReductionAmount = 0
        raw.colorNoiseReductionAmount = 0
        raw.isGamutMappingEnabled = false
        raw.isLensCorrectionEnabled = false
        raw.extendedDynamicRangeAmount = 2
        guard let output = raw.outputImage, let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return nil }
        let (width, height) = (Int(output.extent.width), Int(output.extent.height))
        guard width > 0, height > 0 else { return nil }
        let context = CIContext(options: [.workingFormat: CIFormat.RGBAf, .workingColorSpace: space, .cacheIntermediates: false])
        let pixels = [Float](unsafeUninitializedCapacity: width * height * 4) { buffer, initializedCount in
            context.render(output, toBitmap: buffer.baseAddress!, rowBytes: width * 16, bounds: output.extent, format: .RGBAf, colorSpace: space)
            for i in 0..<width * height * 4 { buffer[i] *= room }
            initializedCount = width * height * 4
        }
        return Samples(width: width, height: height, pixels: pixels, isFloat: isFloat)
    }
}

/// As much of the TIFF format as `JPEGXLDNG` and `CaptureDetails` need.
struct TIFF {
    struct Entry {
        var tag: Int
        var type: Int
        var count: Int
        /// Where the entry and its value are in the file.
        var position: Int
        var offset: Int
        /// The 12 bytes of the entry.
        var bytes: Data
    }

    private(set) var file: Data
    let isLittleEndian: Bool

    init?(_ file: Data) {
        guard file.count > 8, [Data("II*\0".utf8), Data("MM\0*".utf8)].contains(file.prefix(4)) else { return nil }
        self.file = file
        isLittleEndian = file.first == 0x49
    }

    var firstDirectory: Int { integer(at: 4, size: 4) }

    private func integer(at offset: Int, size: Int) -> Int {
        guard offset >= 0, offset + size <= file.count else { return 0 }
        let bytes = file[(file.startIndex + offset)..<(file.startIndex + offset + size)]
        return (isLittleEndian ? Array(bytes.reversed()) : Array(bytes)).reduce(0) { $0 << 8 | Int($1) }
    }

    func directory(at offset: Int) -> [Entry]? {
        let count = integer(at: offset, size: 2)
        guard offset >= 8, count > 0, offset + 2 + count * 12 <= file.count else { return nil }
        return (0..<count).map { i in
            let start = offset + 2 + i * 12
            let (type, n) = (integer(at: start + 2, size: 2), integer(at: start + 4, size: 4))
            let size = n * [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8, 4][type < 14 ? type : 0]
            let bytes = file.subdata(in: (file.startIndex + start)..<(file.startIndex + start + 12))
            let offset = size > 4 ? integer(at: start + 8, size: 4) : start + 8
            return Entry(tag: integer(at: start, size: 2), type: type, count: n, position: start, offset: offset, bytes: bytes)
        }
    }

    /// The values of a SHORT, LONG or RATIONAL entry, rounded down.
    func integers(_ entry: Entry) -> [Int] {
        guard let size = [3: 2, 4: 4, 5: 8, 13: 4][entry.type], entry.offset + entry.count * size <= file.count else { return [] }
        return (0..<entry.count).map { i in
            let at = entry.offset + i * size
            return size == 8 ? integer(at: at, size: 4) / max(integer(at: at + 4, size: 4), 1) : integer(at: at, size: size)
        }
    }

    private func bytes(_ value: Int, _ size: Int) -> Data {
        let big = (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * (size - 1 - $0))) }
        return Data(isLittleEndian ? big.reversed() : big)
    }

    /// Doubles the values of a WhiteLevel entry, unless that goes over 65536. They are written to the end of the file as LONGs.
    mutating func doubleWhiteLevel(_ entry: Entry) -> Bool {
        let values = integers(entry)
        guard [3, 4].contains(entry.type), !values.isEmpty, values.allSatisfy({ $0 <= 32768 }) else { return false }
        let new = values.reduce(into: Data()) { $0 += bytes($1 * 2, 4) }
        file = file + Data(count: file.count % 2)
        let field = new.count > 4 ? bytes(file.count, 4) : new
        if new.count > 4 { file += new }
        let start = file.startIndex + entry.position
        file.replaceSubrange((start + 2)..<(start + 12), with: bytes(4, 2) + bytes(entry.count, 4) + field)
        return true
    }

    /// The file with a new first directory: the layout of the picture stays, but its camera now sees linear sRGB. What macOS
    /// makes of that in linear sRGB are the stored values, untouched by its own colours, profiles and orientation.
    func withoutColourInformation(_ main: [Entry]) -> Data {
        // Not kept: 271 and 272 camera, 274 orientation, 700 Lightroom's settings, 50721 and up colours and profiles.
        let kept = main.filter { e in
            (e.tag < 700 && ![271, 272, 274].contains(e.tag)) || [33421, 33422, 50706, 50707, 50829].contains(e.tag) || (50710...50720).contains(e.tag)
        }
        func rationals(_ values: [Double]) -> Data {
            values.reduce(into: Data()) { $0 += bytes(Int(($1 * 1_000_000).rounded()), 4) + bytes(1_000_000, 4) }
        }
        let xyzToSRGB = [3.2404542, -1.5371385, -0.4985314, -0.9692660, 1.8760108, 0.0415560, 0.0556434, -0.2040259, 1.0572252]
        let added: [(tag: Int, type: Int, count: Int, value: Data)] = [
            (50708, 2, 7, Data("Latent\0".utf8)), // camera model
            (50721, 10, 9, rationals(xyzToSRGB)), // colour matrix
            (50728, 5, 3, rationals([1, 1, 1])), // neutral
            (50730, 10, 1, rationals([0])), // baseline exposure
            (50778, 3, 1, bytes(21, 2)) // the matrix is for D65
        ]
        var out = file + Data(count: file.count % 2)
        var entries = kept.map { (tag: $0.tag, bytes: $0.bytes) }
        for a in added {
            var field = a.value
            if field.count > 4 {
                field = bytes(out.count, 4)
                out += a.value + Data(count: a.value.count % 2)
            }
            entries.append((a.tag, bytes(a.tag, 2) + bytes(a.type, 2) + bytes(a.count, 4) + field + Data(count: 4 - field.count)))
        }
        entries.sort { $0.tag < $1.tag }
        let start = bytes(out.count, 4)
        out += entries.reduce(into: bytes(entries.count, 2)) { $0 += $1.bytes } + Data(count: 4)
        out.replaceSubrange((out.startIndex + 4)..<(out.startIndex + 8), with: start)
        return out
    }
}

import Foundation
import ImageIO

/// A flag and star rating found outside Latent.
public struct PhotoMarks: Sendable, Equatable {
    public var flag: PhotoFlag?
    /// 0 = unrated.
    public var rating: Int

    public init(flag: PhotoFlag? = nil, rating: Int = 0) {
        self.flag = flag
        self.rating = min(max(rating, 0), 5)
    }

    public var isEmpty: Bool { flag == nil && rating == 0 }

    /// nil for a number no rating can be: not a number, infinite or beyond `Int`.
    static func whole(_ value: Double) -> Int? { Int(exactly: value.rounded(.towardZero)) }
}

/// Reads capture details and XMP marks from a photo without decoding it. Never writes.
public enum PhotoMetadata {
    public struct Result: Sendable {
        public var capture: CaptureInfo
        public var marks: PhotoMarks
    }

    public static func read(_ url: URL) -> Result {
        var capture = CaptureInfo()
        var marks = PhotoMarks()
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                capture = captureInfo(props)
            }
            if let xmp = CGImageSourceCopyMetadataAtIndex(source, 0, nil) {
                marks = self.marks(xmp)
            }
        }
        if capture.date == nil {
            capture.date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        // A sidecar is newer than what the camera or an earlier export put in the file.
        if let sidecar = sidecarMarks(for: url), !sidecar.isEmpty { marks = sidecar }
        return Result(capture: capture, marks: marks)
    }

    /// `IMG_1.xmp` (Adobe) or `IMG_1.DNG.xmp` (darktable and others) next to the photo.
    static func sidecarMarks(for url: URL) -> PhotoMarks? {
        for candidate in [url.deletingPathExtension().appendingPathExtension("xmp"), url.appendingPathExtension("xmp")] {
            if let data = try? Data(contentsOf: candidate), let xmp = CGImageMetadataCreateFromXMPData(data as CFData) {
                return marks(xmp)
            }
        }
        return nil
    }

    private static func marks(_ xmp: CGImageMetadata) -> PhotoMarks {
        func number(_ path: String) -> Int? {
            (CGImageMetadataCopyStringValueWithPath(xmp, nil, path as CFString) as String?)
                .flatMap(Double.init).flatMap(PhotoMarks.whole)
        }
        let rating = number("xmp:Rating") ?? 0
        let pick = number("xmpDM:pick") ?? 0
        // Adobe Bridge writes a reject as rating -1.
        let flag: PhotoFlag? = pick > 0 ? .pick : (pick < 0 || rating < 0) ? .reject : nil
        return PhotoMarks(flag: flag, rating: rating)
    }

    private static func captureInfo(_ props: [CFString: Any]) -> CaptureInfo {
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        func double(_ key: CFString) -> Double? { (exif[key] as? NSNumber)?.doubleValue }
        let date = (exif[kCGImagePropertyExifDateTimeOriginal] ?? tiff[kCGImagePropertyTIFFDateTime]) as? String
        return CaptureInfo(
            date: date.flatMap(parseEXIFDate),
            camera: (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespaces),
            lens: exif[kCGImagePropertyExifLensModel] as? String,
            iso: (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first?.intValue,
            shutterSeconds: double(kCGImagePropertyExifExposureTime),
            aperture: double(kCGImagePropertyExifFNumber),
            focalLengthMm: double(kCGImagePropertyExifFocalLength)
        )
    }

    /// "2026:03:14 20:12:52", kept as wall-clock time in GMT.
    static func parseEXIFDate(_ text: String) -> Date? {
        let n = text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        guard n.count >= 6, n[0] > 0 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar.date(from: DateComponents(
            year: n[0], month: n[1], day: n[2], hour: n[3], minute: n[4], second: n[5]
        ))
    }
}

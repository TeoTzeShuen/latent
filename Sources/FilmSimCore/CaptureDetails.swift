import Foundation
import ImageIO

/// The capture details an export takes over from its original. A list of what is copied, not of what is left out, so that serial numbers,
/// names, maker notes and the orientation (the pixels are already upright) can't slip through.
/// Unchecked because the compiler can't see that the dictionaries hold only immutable strings, numbers and arrays of them.
public struct CaptureDetails: @unchecked Sendable {
    private let properties: [CFString: Any]
    private let gps: [CFString: Any]

    /// Reads the file without decoding the picture. A file ImageIO can't read gives empty details.
    public init(of url: URL) {
        let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        let all = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any] ?? [:]
        func dictionary(_ key: CFString) -> [CFString: Any] { all[key] as? [CFString: Any] ?? [:] }
        let (exif, tiff) = (dictionary(kCGImagePropertyExifDictionary), dictionary(kCGImagePropertyTIFFDictionary))

        let exifKeys = [
            kCGImagePropertyExifLensModel, kCGImagePropertyExifISOSpeedRatings, kCGImagePropertyExifExposureTime,
            kCGImagePropertyExifFNumber, kCGImagePropertyExifFocalLength
        ]
        var keptExif = exif.filter { exifKeys.contains($0.key) }
        if (keptExif[kCGImagePropertyExifLensModel] as? String ?? "").isEmpty {
            keptExif[kCGImagePropertyExifLensModel] = dictionary(kCGImagePropertyExifAuxDictionary)[kCGImagePropertyExifAuxLensModel]
        }
        // No other date stands in for a missing one: it could be the day of an edit or a scan.
        if let date = exif[kCGImagePropertyExifDateTimeOriginal] as? String, PhotoMetadata.parseEXIFDate(date) != nil {
            keptExif[kCGImagePropertyExifDateTimeOriginal] = date
            keptExif[kCGImagePropertyExifOffsetTimeOriginal] = exif[kCGImagePropertyExifOffsetTimeOriginal] ?? Self.timeZoneTag(of: url)
        }
        let keptTiff = tiff.filter { [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel].contains($0.key) }

        properties = [kCGImagePropertyExifDictionary: keptExif, kCGImagePropertyTIFFDictionary: keptTiff]
        gps = dictionary(kCGImagePropertyGPSDictionary)
    }

    /// Properties for `CGImageDestinationAddImage`.
    func imageProperties(includeLocation: Bool) -> [CFString: Any] {
        guard includeLocation, !gps.isEmpty else { return properties }
        return properties.merging([kCGImagePropertyGPSDictionary: gps]) { $1 }
    }

    /// OffsetTimeOriginal such as "+01:00", straight from the Exif directory: ImageIO leaves it out for raw files. Works for the many raw
    /// formats that are TIFF files inside, DNG and ARW among them.
    private static func timeZoneTag(of url: URL) -> String? {
        guard let file = try? Data(contentsOf: url, options: .mappedIfSafe), let tiff = TIFF(file),
              let pointer = tiff.directory(at: tiff.firstDirectory)?.first(where: { $0.tag == 34665 }),
              let exif = tiff.integers(pointer).first.flatMap(tiff.directory),
              let entry = exif.first(where: { $0.tag == 36881 }), entry.count == 7, entry.offset + 6 <= file.count else { return nil }
        let text = String(decoding: file[entry.offset..<(entry.offset + 6)], as: UTF8.self)
        return text.wholeMatch(of: /[+-]\d\d:\d\d/) == nil ? nil : text
    }
}

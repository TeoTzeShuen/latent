import Foundation
import ImageIO
import Testing
@testable import FilmSimCore

// Size, stored settings and capture details of exported files. Their colours are tested in ExportAndRawTests.

private func properties(_ url: URL) throws -> [CFString: Any] {
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
}

private func dictionary(_ key: CFString, in properties: [CFString: Any]) -> [CFString: Any] {
    properties[key] as? [CFString: Any] ?? [:]
}

/// Paths of all XMP tags, such as "exif:GPSLatitude".
private func xmpPaths(_ url: URL) throws -> [String] {
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    var paths: [String] = []
    if let xmp = CGImageSourceCopyMetadataAtIndex(source, 0, nil) {
        CGImageMetadataEnumerateTagsUsingBlock(xmp, nil, [kCGImageMetadataEnumerateRecursively: true] as CFDictionary) { path, _ in
            paths.append(path as String)
            return true
        }
    }
    return paths
}

private func plainImage(_ width: Int = 40, _ height: Int = 30) -> LinearImage {
    LinearImage(width: width, height: height, pixels: [Float](repeating: 0.2, count: width * height * 4))
}

/// Exports a small picture with the capture details of `original`.
private func export(detailsOf original: URL, format: ExportFormat, location: Bool = false, to dir: URL) throws -> URL {
    var settings = ExportSettings(format: format)
    settings.includeLocation = location
    let url = dir.appendingPathComponent("\(format.rawValue)-\(location).\(format.fileExtension)")
    try ImageExporter.export(plainImage(), to: url, settings: settings, details: CaptureDetails(of: original))
    return url
}

private func isUpright(_ properties: [CFString: Any]) -> Bool {
    let both = [properties[kCGImagePropertyOrientation], dictionary(kCGImagePropertyTIFFDictionary, in: properties)[kCGImagePropertyTIFFOrientation]]
    return both.allSatisfy { $0 == nil || $0 as? Int == 1 }
}

// MARK: - Settings

@Test func everyFormatRemembersItsColourSpace() {
    var settings = ExportSettings()
    #expect(settings.format == .tiff16 && settings.quality == 90 && !settings.limitsSize && settings.longEdge == 2048 && !settings.includeLocation)
    for format in ExportFormat.allCases {
        #expect(ExportSettings(format: format).colorSpace == (format == .jpeg ? .linearSRGB : .linearDisplayP3))
    }
    settings.colorSpace = .linearSRGB
    settings.format = .jpeg
    settings.colorSpace = .linearDisplayP3
    settings.format = .png16
    #expect(settings.colorSpace == .linearDisplayP3)
    settings.format = .tiff16
    #expect(settings.colorSpace == .linearSRGB)
    settings.format = .jpeg
    #expect(settings.colorSpace == .linearDisplayP3)

    // Choosing the default again is the same as never having touched it.
    settings = ExportSettings(format: .jpeg)
    settings.colorSpace = .linearDisplayP3
    settings.colorSpace = .linearSRGB
    #expect(settings == ExportSettings(format: .jpeg))
}

@Test func exportSettingsSurviveStoring() throws {
    var settings = ExportSettings(format: .jpeg)
    settings.quality = 75
    settings.limitsSize = true
    settings.longEdge = 1234
    settings.includeLocation = true
    settings.colorSpace = .linearDisplayP3
    settings.format = .tiff32
    settings.colorSpace = .linearSRGB
    let stored = try JSONEncoder().encode(settings)
    var read = try JSONDecoder().decode(ExportSettings.self, from: stored)
    #expect(read == settings)
    read.format = .jpeg
    #expect(read.colorSpace == .linearDisplayP3)

    let damaged = String(decoding: stored, as: UTF8.self).replacingOccurrences(of: "tiff32", with: "heic")
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(ExportSettings.self, from: Data(damaged.utf8)) }
}

@Test func jpegQualityChangesTheFileAndIsClamped() throws {
    let image = RawLoader.makeSyntheticChart(width: 300, height: 200)
    try withTempDir { dir in
        func file(_ quality: Int) throws -> Data {
            var settings = ExportSettings(format: .jpeg)
            settings.quality = quality
            let url = dir.appendingPathComponent("\(quality).jpg")
            try ImageExporter.export(image, to: url, settings: settings, details: nil)
            return try Data(contentsOf: url)
        }
        let (low, middle, high) = (try file(0), try file(60), try file(100))
        #expect(low.count < middle.count && middle.count < high.count)
        #expect(try file(-5) == low)
        #expect(try file(400) == high)
    }
}

// MARK: - Size

@Test(arguments: [
    (300, 200, 150, 150, 100), (200, 300, 150, 100, 150), (120, 120, 50, 50, 50), // landscape, portrait, square
    (300, 200, 300, 300, 200), (300, 200, 5000, 300, 200), // exact and larger: unchanged
    (300, 1, 100, 100, 1), (1, 300, 100, 1, 100), (300, 200, 0, 1, 1)
])
func theLongEdgeLimitsTheSize(width: Int, height: Int, longEdge: Int, newWidth: Int, newHeight: Int) throws {
    var settings = ExportSettings(format: .png16)
    settings.longEdge = longEdge
    try withTempDir { dir in
        let (full, limited) = (dir.appendingPathComponent("full.png"), dir.appendingPathComponent("limited.png"))
        try ImageExporter.export(plainImage(width, height), to: full, settings: settings, details: nil)
        settings.limitsSize = true
        try ImageExporter.export(plainImage(width, height), to: limited, settings: settings, details: nil)
        for (url, w, h) in [(full, width, height), (limited, newWidth, newHeight)] {
            let properties = try properties(url)
            #expect(properties[kCGImagePropertyPixelWidth] as? Int == w)
            #expect(properties[kCGImagePropertyPixelHeight] as? Int == h)
        }
    }
}

// MARK: - Capture details

/// A JPEG with everything a camera and an editor may put in one. What must not come along says "PRIVATE".
private func writeOriginal(to url: URL, dateTimeOriginal: String? = "2026:03:14 20:12:52") throws {
    var exif: [CFString: Any] = [
        kCGImagePropertyExifDateTimeDigitized: "2025:02:02 02:02:02", kCGImagePropertyExifOffsetTimeOriginal: "+05:30",
        kCGImagePropertyExifLensModel: "Test 50mm F1.4", kCGImagePropertyExifISOSpeedRatings: [400],
        kCGImagePropertyExifExposureTime: 0.004, kCGImagePropertyExifFNumber: 5.6, kCGImagePropertyExifFocalLength: 50,
        kCGImagePropertyExifFocalLenIn35mmFilm: 75, kCGImagePropertyExifSubjectArea: [10, 10, 4, 4],
        kCGImagePropertyExifCameraOwnerName: "PRIVATE owner", kCGImagePropertyExifBodySerialNumber: "PRIVATE body",
        kCGImagePropertyExifLensSerialNumber: "PRIVATE lens", kCGImagePropertyExifUserComment: "PRIVATE comment"
    ]
    exif[kCGImagePropertyExifDateTimeOriginal] = dateTimeOriginal
    let all: [CFString: Any] = [
        kCGImagePropertyOrientation: 6,
        kCGImagePropertyExifDictionary: exif,
        kCGImagePropertyTIFFDictionary: [
            kCGImagePropertyTIFFMake: "Testmake", kCGImagePropertyTIFFModel: "Testmodel", kCGImagePropertyTIFFDateTime: "2024:01:01 01:01:01",
            kCGImagePropertyTIFFOrientation: 6, kCGImagePropertyTIFFArtist: "PRIVATE artist", kCGImagePropertyTIFFCopyright: "PRIVATE copyright",
            kCGImagePropertyTIFFSoftware: "PRIVATE software", kCGImagePropertyTIFFImageDescription: "PRIVATE description"
        ] as [CFString: Any],
        kCGImagePropertyGPSDictionary: [
            kCGImagePropertyGPSLatitude: 1.0, kCGImagePropertyGPSLatitudeRef: "N",
            kCGImagePropertyGPSLongitude: 2.0, kCGImagePropertyGPSLongitudeRef: "E"
        ] as [CFString: Any]
    ]
    let context = try #require(CGContext(
        data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), all as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
}

@Test(arguments: ExportFormat.allCases)
func captureDetailsComeAlongAndNothingElseDoes(format: ExportFormat) throws {
    try withTempDir { dir in
        let original = dir.appendingPathComponent("original.jpg")
        try writeOriginal(to: original)
        let before = try properties(original)
        for word in ["owner", "body", "lens", "comment", "artist", "copyright", "software", "description"] {
            #expect("\(before)".contains("PRIVATE \(word)"), "The original has no \(word) to leave out")
        }
        #expect(before[kCGImagePropertyOrientation] as? Int == 6)

        for location in [false, true] {
            let url = try export(detailsOf: original, format: format, location: location, to: dir)
            let after = try properties(url)
            let exif = dictionary(kCGImagePropertyExifDictionary, in: after)
            let tiff = dictionary(kCGImagePropertyTIFFDictionary, in: after)
            #expect(exif[kCGImagePropertyExifDateTimeOriginal] as? String == "2026:03:14 20:12:52")
            #expect(exif[kCGImagePropertyExifOffsetTimeOriginal] as? String == "+05:30")
            #expect(exif[kCGImagePropertyExifLensModel] as? String == "Test 50mm F1.4")
            #expect(exif[kCGImagePropertyExifISOSpeedRatings] as? [Int] == [400])
            #expect(exif[kCGImagePropertyExifExposureTime] as? Double == 0.004)
            #expect(exif[kCGImagePropertyExifFNumber] as? Double == 5.6)
            #expect(exif[kCGImagePropertyExifFocalLength] as? Double == 50)
            #expect(tiff[kCGImagePropertyTIFFMake] as? String == "Testmake")
            #expect(tiff[kCGImagePropertyTIFFModel] as? String == "Testmodel")

            // ImageIO adds the last three by itself.
            let expected = [
                kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal, kCGImagePropertyExifLensModel,
                kCGImagePropertyExifISOSpeedRatings, kCGImagePropertyExifExposureTime, kCGImagePropertyExifFNumber, kCGImagePropertyExifFocalLength,
                kCGImagePropertyExifColorSpace, kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension
            ]
            #expect(Set(exif.keys).subtracting(expected).isEmpty, "\(exif.keys)")
            #expect(tiff[kCGImagePropertyTIFFDateTime] == nil)
            #expect(isUpright(after))
            #expect(!"\(after)".contains("PRIVATE"))
            #expect(try Data(contentsOf: url).range(of: Data("PRIVATE".utf8)) == nil)

            let gps = dictionary(kCGImagePropertyGPSDictionary, in: after)
            #expect(gps[kCGImagePropertyGPSLatitude] as? Double == (location ? 1 : nil))
            #expect(gps[kCGImagePropertyGPSLongitude] as? Double == (location ? 2 : nil))
            #expect(gps.isEmpty != location)
            #expect(try xmpPaths(url).contains { $0.contains("GPS") } == location)
        }
    }
}

@Test(arguments: ExportFormat.allCases, [nil, "0000:00:00 00:00:00"] as [String?])
func aMissingDateStaysMissing(format: ExportFormat, dateTimeOriginal: String?) throws {
    try withTempDir { dir in
        let original = dir.appendingPathComponent("original.jpg")
        try writeOriginal(to: original, dateTimeOriginal: dateTimeOriginal)
        #expect(dictionary(kCGImagePropertyTIFFDictionary, in: try properties(original))[kCGImagePropertyTIFFDateTime] != nil)
        let url = try export(detailsOf: original, format: format, to: dir)
        let after = try properties(url)
        let times = dictionary(kCGImagePropertyExifDictionary, in: after).keys.filter { ($0 as String).contains("Time") }
        #expect(times == [kCGImagePropertyExifExposureTime])
        #expect(dictionary(kCGImagePropertyTIFFDictionary, in: after)[kCGImagePropertyTIFFDateTime] == nil)
        #expect(try !xmpPaths(url).contains { $0.contains("Date") })
    }
}

@Test func anUnreadableOriginalGivesNoDetails() throws {
    try withTempDir { dir in
        let text = dir.appendingPathComponent("text.dng")
        try Data("not a picture".utf8).write(to: text)
        for original in [text, dir.appendingPathComponent("missing.dng")] {
            let after = try properties(try export(detailsOf: original, format: .jpeg, location: true, to: dir))
            #expect(dictionary(kCGImagePropertyTIFFDictionary, in: after)[kCGImagePropertyTIFFModel] == nil)
            #expect(after[kCGImagePropertyGPSDictionary] == nil)
        }
    }
}

// The failure messages of the next two tests must not show where or when a real photo was taken, so they compare first.

@Test(.enabled(if: sampleExists("sampleiPhone.dng")), arguments: ExportFormat.allCases)
func anIPhoneRawKeepsItsTimeZoneAndLocationOnlyOnRequest(format: ExportFormat) throws {
    let original = sampleURL("sampleiPhone.dng")
    let before = dictionary(kCGImagePropertyGPSDictionary, in: try properties(original))
    try withTempDir { dir in
        let without = try export(detailsOf: original, format: format, to: dir)
        let hasGPS = try properties(without)[kCGImagePropertyGPSDictionary] != nil || xmpPaths(without).contains { $0.contains("GPS") }
        #expect(!hasGPS)

        let after = try properties(try export(detailsOf: original, format: format, location: true, to: dir))
        let gps = dictionary(kCGImagePropertyGPSDictionary, in: after)
        for key in [kCGImagePropertyGPSLatitude, kCGImagePropertyGPSLongitude] {
            let isSame = if let a = before[key] as? Double, let b = gps[key] as? Double { abs(a - b) < 1e-6 } else { false }
            #expect(isSame)
        }
        // ImageIO doesn't report the time zone of a raw file.
        let zone = dictionary(kCGImagePropertyExifDictionary, in: after)[kCGImagePropertyExifOffsetTimeOriginal] as? String
        let hasTimeZone = zone?.wholeMatch(of: /[+-]\d\d:\d\d/) != nil
        #expect(hasTimeZone)
    }
}

@Test(.enabled(if: sampleExists("sampleLarge.ARW")), arguments: ExportFormat.allCases)
func aRotatedRawKeepsItsDetailsButNotTheOrientation(format: ExportFormat) throws {
    let original = sampleURL("sampleLarge.ARW")
    let before = try properties(original)
    #expect(before[kCGImagePropertyOrientation] as? Int == 8)
    try withTempDir { dir in
        let after = try properties(try export(detailsOf: original, format: format, to: dir))
        #expect(isUpright(after))
        let (old, new) = (dictionary(kCGImagePropertyExifDictionary, in: before), dictionary(kCGImagePropertyExifDictionary, in: after))
        let date = old[kCGImagePropertyExifDateTimeOriginal] as? String
        let isSameDate = date != nil && new[kCGImagePropertyExifDateTimeOriginal] as? String == date
        #expect(isSameDate)
        #expect(dictionary(kCGImagePropertyTIFFDictionary, in: after)[kCGImagePropertyTIFFModel] as? String == "ILCE-7RM2")
        #expect(new[kCGImagePropertyExifLensModel] as? String == "FE 24-70mm F2.8 GM II")
        #expect(new[kCGImagePropertyExifISOSpeedRatings] as? [Int] == [250])
        #expect(new[kCGImagePropertyExifExposureTime] as? Double == 0.0125)
        #expect(new[kCGImagePropertyExifFNumber] as? Double == 2.8)
        #expect(new[kCGImagePropertyExifFocalLength] as? Double == 70)
        let cameraData = [kCGImagePropertyExifMakerNote, kCGImagePropertyExifBodySerialNumber, kCGImagePropertyExifFocalLenIn35mmFilm]
        #expect(cameraData.allSatisfy { new[$0] == nil })
    }
}

/// macOS answers for a pipe as some network disks do for a file.
@Test func aDiskThatCannotSyncIsNoError() throws {
    let pipe = Pipe()
    let descriptor = pipe.fileHandleForWriting.fileDescriptor
    #expect(fsync(descriptor) == -1)
    #expect([ENOTSUP, EINVAL].contains(errno))
    try ImageExporter.sync(descriptor)
    #expect(throws: POSIXError(.EBADF)) { try ImageExporter.sync(-1) }
}

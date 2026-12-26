import CoreGraphics
import Foundation
import ImageIO
import simd
import Testing
@testable import FilmSimCore

// MARK: - Helpers

/// ColorSync's names for the working spaces, written out here so a mix-up in `WorkingColorSpace` can't hide itself.
private func linearSpace(_ space: WorkingColorSpace) -> CGColorSpace {
    switch space {
    case .linearSRGB: return CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    case .linearDisplayP3: return CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    case .linearRec2020: return CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!
    }
}

private func convert(_ c: SIMD3<Float>, from: CGColorSpace, to: CGColorSpace) throws -> SIMD3<Float> {
    let color = try #require(CGColor(colorSpace: from, components: [CGFloat(c.x), CGFloat(c.y), CGFloat(c.z), 1]))
    let out = try #require(color.converted(to: to, intent: .relativeColorimetric, options: nil)?.components)
    return SIMD3(Float(out[0]), Float(out[1]), Float(out[2]))
}

private func pixel(_ image: LinearImage, _ x: Int, _ y: Int) -> SIMD3<Float> {
    let i = (y * image.width + x) * 4
    return SIMD3(image.pixels[i], image.pixels[i + 1], image.pixels[i + 2])
}

private func maxDiff(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
    simd_reduce_max(simd_abs(a - b))
}

// MARK: - Export

/// Largest difference allowed in linear light. Measured: 0.00004 in 16-bit, 0.00006 in float (ColorSync rounds its matrices differently), and
/// 0.013 in JPEG at quality 90, which is 1 to 2 of its 255 steps in the light patches.
private func tolerance(_ format: ExportFormat) -> Float { format == .jpeg ? 0.02 : 0.002 }

/// 32 px wide, so that JPEG's 8 and 16 px blocks don't mix them in the middle.
private let patchSize = 32

private extension [Float] {
    func repeated(_ count: Int) -> [Float] { (0..<count).flatMap { _ in self } }
}

private func patchImage(_ patches: [SIMD3<Float>], colorSpace: WorkingColorSpace) -> LinearImage {
    let row = patches.flatMap { [$0.x, $0.y, $0.z, 1].repeated(patchSize) }
    return LinearImage(width: patches.count * patchSize, height: patchSize, colorSpace: colorSpace, pixels: row.repeated(patchSize))
}

/// Opens the file the way Preview does, through ImageIO and ColorSync, and returns the middle of each patch in the linear `target` space.
/// Also checks the bit depth and that the embedded profile is the one of `space`.
private func openPatches(_ url: URL, count: Int, format: ExportFormat, space: WorkingColorSpace, in target: CGColorSpace) throws -> [SIMD3<Float>] {
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let cg = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))

    let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    let depth = switch format {
    case .jpeg: 8
    case .tiff16, .png16: 16
    case .tiff32: 32
    }
    #expect(properties[kCGImagePropertyDepth] as? Int == depth)
    let profile = try #require(properties[kCGImagePropertyProfileName] as? String, "No embedded profile")
    let expectedName = switch space {
    case .linearSRGB: "sRGB"
    case .linearDisplayP3: "P3"
    case .linearRec2020: "2020"
    }
    #expect(profile.contains(expectedName), "\(space) \(format) is tagged '\(profile)'")

    let width = count * patchSize
    let context = try #require(CGContext(
        data: nil, width: width, height: patchSize, bitsPerComponent: 32, bytesPerRow: width * 16, space: target,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ))
    context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: patchSize))
    let opened = try #require(context.data).bindMemory(to: SIMD4<Float>.self, capacity: width * patchSize)
    return (0..<count).map { i in
        let p = opened[patchSize / 2 * width + i * patchSize + patchSize / 2]
        return SIMD3(p.x, p.y, p.z)
    }
}

@Test(arguments: WorkingColorSpace.allCases, ExportFormat.allCases)
func exportedColoursOpenCorrectlyInAppleSoftware(space: WorkingColorSpace, format: ExportFormat) throws {
    let patches: [SIMD3<Float>] = [
        SIMD3(0.18, 0.18, 0.18), SIMD3(0.90, 0.05, 0.02), SIMD3(0.04, 0.80, 0.10),
        SIMD3(0.03, 0.08, 0.85), SIMD3(0.70, 0.30, 0.05), SIMD3(0.01, 0.02, 0.05)
    ]
    try withTempDir { dir in
        // The exporter makes the folder.
        let url = dir.appendingPathComponent("new folder/patches.\(format.fileExtension)")
        try ImageExporter.export(patchImage(patches, colorSpace: space), to: url, format: format)
        let target = linearSpace(.linearSRGB)
        let opened = try openPatches(url, count: patches.count, format: format, space: space, in: target)
        for (patch, got) in zip(patches, opened) {
            let expected = try convert(patch, from: linearSpace(space), to: target)
            #expect(maxDiff(got, expected) < tolerance(format), "\(space) \(format) patch \(patch): opened as \(got), expected \(expected)")
        }
    }
}

/// From a P3 picture, as Latent develops it. The last three patches lie outside sRGB or above white.
@Test(arguments: ExportFormat.allCases, [WorkingColorSpace.linearDisplayP3, .linearSRGB])
func exportSettingsConvertTheColours(format: ExportFormat, space: WorkingColorSpace) throws {
    let patches: [SIMD3<Float>] = [
        SIMD3(1, 1, 1), SIMD3(0.18, 0.18, 0.18), SIMD3(0.40, 0.30, 0.20), SIMD3(0.01, 0.02, 0.05),
        SIMD3(0.95, 0.02, 0.02), SIMD3(0.02, 0.90, 0.02), SIMD3(1.80, 1.20, 0.60)
    ]
    var settings = ExportSettings(format: format)
    settings.colorSpace = space
    try withTempDir { dir in
        let url = dir.appendingPathComponent("patches.\(format.fileExtension)")
        try ImageExporter.export(patchImage(patches, colorSpace: .linearDisplayP3), to: url, settings: settings, details: nil)
        let opened = try openPatches(url, count: patches.count, format: format, space: space, in: linearSpace(space))
        for (patch, got) in zip(patches, opened) {
            let unclipped = try convert(patch, from: linearSpace(.linearDisplayP3), to: linearSpace(space))
            let expected = format == .tiff32 ? unclipped : simd_clamp(unclipped, .zero, .one)
            #expect(maxDiff(got, expected) < tolerance(format), "\(space) \(format) patch \(patch): opened as \(got), expected \(expected)")
        }
        if format == .tiff32 {
            #expect(opened[6].x > 1.5)
            #expect((opened[4].y < -0.01 && opened[5].x < -0.01) == (space == .linearSRGB))
        }
    }
}

@Test(arguments: [ExportFormat.tiff16, .tiff32, .png16])
func fullSizeP3SettingsWriteTheSameFileAsBefore(format: ExportFormat) throws {
    let image = RawLoader.makeSyntheticChart(width: 90, height: 60, colorSpace: .linearDisplayP3)
    try withTempDir { dir in
        let (plain, withSettings) = (dir.appendingPathComponent("plain"), dir.appendingPathComponent("settings"))
        try ImageExporter.export(image, to: plain, format: format)
        try ImageExporter.export(image, to: withSettings, settings: ExportSettings(format: format), details: nil)
        #expect(try Data(contentsOf: plain) == Data(contentsOf: withSettings))
    }
}

/// Over 16,384 px on a side Metal ends the process instead of making the texture, so Latent has to refuse the picture first.
@Test func picturesOverTheMetalSizeLimitDoNotAbort() async {
    await #expect(processExitsWith: .success) {
        let pipeline = try FilmPipeline(context: makeTestContext(), addons: coreAddons)
        let options = RenderOptions(halationScale: 0, grainMode: .none)
        func grey(_ width: Int, _ height: Int) -> LinearImage {
            LinearImage(width: width, height: height, pixels: [Float](repeating: 0.18, count: width * height * 4))
        }
        // The largest size works, with halation and grain too.
        for (width, height) in [(16_384, 8), (8, 16_384)] {
            #expect(try pipeline.render(grey(width, height), options: options).image.width == width)
            #expect(try pipeline.render(grey(width, height), options: RenderOptions()).image.height == height)
        }
        func message(_ body: () throws -> Void) -> String? {
            do { try body(); return nil } catch { return error.localizedDescription }
        }
        for (width, height) in [(16_385, 8), (8, 16_385), (16_400, 8)] {
            let expected = "This picture is \(width) × \(height) px. Latent can develop pictures up to 16,384 px on the longest side."
            #expect(message { _ = try pipeline.render(grey(width, height), options: options) } == expected)
            #expect(message { _ = try pipeline.render(grey(width, height)) } == expected)
            #expect(message { _ = try FilmRenderSession(pipeline: pipeline, image: grey(width, height)) } == expected)
        }
        #expect(message { _ = try pipeline.renderMicroscope(grey(64, 48), options: options, outputSize: 16_385) }?.contains("16385 × 16385 px") == true)
        #expect(message {
            _ = try BayerHDRReconstructor.shared().reconstruct(
                cfa: [UInt16](repeating: 100, count: 16_386 * 8), width: 16_386, height: 8, bayerPattern: SIMD4(0, 1, 1, 2), maximum: 1000,
                wbGain: .one, camToWork: [1, 0, 0, 0, 1, 0, 0, 0, 1], flip: 0, colorSpace: .linearSRGB, metadata: RawImageMetadata()
            )
        }?.contains("16386 × 8 px") == true)
    }
}

// MARK: - Downsampling

@Test func downsamplingANonUniformImageIsTheAreaAverage() {
    let (w, h) = (97, 61)
    var state: UInt32 = 1
    var pixels = [Float](repeating: 1, count: w * h * 4)
    for i in pixels.indices where i % 4 != 3 {
        state = state &* 1_664_525 &+ 1_013_904_223
        pixels[i] = Float(state >> 8) / Float(1 << 24)
    }
    let small = LinearImage(width: w, height: h, pixels: pixels).downsampled(maxLongEdge: 23)
    #expect(small.width == 23 && small.height == 14)

    let (sx, sy) = (Double(w) / Double(small.width), Double(h) / Double(small.height))
    var worst = 0.0
    for y in 0..<small.height {
        for x in 0..<small.width {
            for c in 0..<3 {
                var sum = 0.0
                for v in 0..<h {
                    let rows = max(0, min(Double(v + 1), Double(y + 1) * sy) - max(Double(v), Double(y) * sy))
                    for u in 0..<w where rows > 0 {
                        let columns = max(0, min(Double(u + 1), Double(x + 1) * sx) - max(Double(u), Double(x) * sx))
                        sum += Double(pixels[(v * w + u) * 4 + c]) * rows * columns
                    }
                }
                worst = max(worst, abs(Double(small.pixels[(y * small.width + x) * 4 + c]) - sum / (sx * sy)))
            }
        }
    }
    #expect(worst < 1e-5, "Largest difference from the area average: \(worst)")
}

// MARK: - Synthetic RAW files

/// Writes minimal DNGs with known scene values, so RAW decoding is tested without `samples/`.
private struct SyntheticDNG {
    enum Samples { case uint16, float16, float24, float32 }

    /// What the camera records for a scene white under D65. Uneven, so white balance and highlight headroom have work to do.
    static let sensitivity = SIMD3<Float>(0.5, 1.0, 0.6)
    static let xyzToSRGB: [Float] = [3.2404542, -1.5371385, -0.4985314, -0.9692660, 1.8760108, 0.0415560, 0.0556434, -0.2040259, 1.0572252]

    var width: Int
    var height: Int
    var samples = Samples.uint16
    /// As recorded by the camera, 1.0 = sensor white: an RGGB mosaic, brightness if `monochrome`, or three values per pixel if `linear`.
    var raw: [Float]
    /// Demosaiced, like the HDR merges of Lightroom.
    var linear = false
    /// Deflate with the floating-point predictor. Only for float samples.
    var compressed = false
    /// What the file stores for black and white. Black is a fraction of white.
    var black: Float = 0
    var whiteLevel: Int
    var monochrome = false
    /// Camera response to the light the photo was taken in.
    var asShotNeutral = sensitivity
    var exposureTime: Float = 0.01
    /// EXIF orientation.
    var orientation: UInt16 = 1
    /// BaselineExposure in EV, nil for a file without the tag.
    var baselineExposure: Float?

    /// A camera whose pixels see `scene` (linear sRGB) through an RGGB filter, or all three colours if `linear`.
    init(width: Int, height: Int, samples: Samples = .uint16, linear: Bool = false, scene: (Int, Int) -> SIMD3<Float>) {
        self.width = width
        self.height = height
        self.samples = samples
        self.linear = linear
        whiteLevel = samples == .uint16 ? 60_000 : 1
        raw = (0..<width * height).flatMap { i in
            let (x, y) = (i % width, i / width)
            return (linear ? [0, 1, 2] : [(x & 1) + (y & 1)]).map { scene(x, y)[$0] * Self.sensitivity[$0] }
        }
    }

    /// A camera without colour filters, such as a Leica Monochrom. Like those files, it has no white balance or colour matrix.
    init(monochromeWidth width: Int, height: Int, brightness: (Int, Int) -> Float) {
        self.width = width
        self.height = height
        monochrome = true
        whiteLevel = 60_000
        raw = (0..<width * height).map { brightness($0 % width, $0 / width) }
    }

    func write(to url: URL) throws {
        var strip = Data()
        for value in raw.map({ (black + $0 * (1 - black)) * Float(whiteLevel) }) {
            switch samples {
            case .uint16: strip.append(le: UInt16(min(max(value, 0), Float(whiteLevel)).rounded()))
            case .float16: strip.append(le: Float16(value).bitPattern)
            case .float24:
                // 1 sign, 7 exponent (bias 63) and 16 mantissa bits.
                let bits = value.bitPattern
                let packed = value == 0 ? 0 : ((bits >> 23) &- 127 &+ 63) << 16 | (bits >> 7) & 0xFFFF
                strip.append(contentsOf: [UInt8(packed & 0xFF), UInt8(packed >> 8 & 0xFF), UInt8(packed >> 16 & 0xFF)])
            case .float32: strip.append(le: value.bitPattern)
            }
        }
        let bits: UInt16 = switch samples { case .uint16, .float16: 16; case .float24: 24; case .float32: 32 }
        let channels = linear ? 3 : 1
        if compressed { strip = try Self.deflate(strip, rowLength: width * channels, bytes: Int(bits) / 8, channels: channels) }

        var entries: [(tag: UInt16, type: UInt16, count: Int, value: Data)] = []
        func bytes(_ tag: UInt16, _ v: [UInt8]) { entries.append((tag, 1, v.count, Data(v))) }
        func text(_ tag: UInt16, _ v: String) { entries.append((tag, 2, v.utf8.count + 1, Data(v.utf8) + [0])) }
        func short(_ tag: UInt16, _ v: UInt16...) { entries.append((tag, 3, v.count, v.reduce(into: Data()) { $0.append(le: $1) })) }
        func long(_ tag: UInt16, _ v: Int) { var d = Data(); d.append(le: UInt32(v)); entries.append((tag, 4, 1, d)) }
        func rational(_ tag: UInt16, signed: Bool = false, _ v: [Float]) {
            var d = Data()
            for x in v { d.append(le: Int32((Double(x) * 1e6).rounded())); d.append(le: Int32(1_000_000)) }
            entries.append((tag, signed ? 10 : 5, v.count, d))
        }
        long(254, 0); long(256, width); long(257, height)
        short(258, bits); short(259, compressed ? 8 : 1)
        short(262, monochrome || linear ? 34892 : 32803) // LinearRaw or CFA
        text(271, "Test"); text(272, "Synth")
        long(273, 0) // strip offset, filled in below
        short(274, orientation); short(277, UInt16(channels)); long(278, height); long(279, strip.count); short(284, 1)
        rational(33434, [exposureTime]); rational(33437, [4]) // exposure time, f-number
        rational(37386, [35]) // focal length
        bytes(50706, [1, 4, 0, 0]); bytes(50707, [1, 4, 0, 0]); text(50708, "Test Synth")
        rational(50714, [black * Float(whiteLevel)]); long(50717, whiteLevel)
        if samples != .uint16 { short(339, 3) }
        if let baselineExposure { rational(50730, signed: true, [baselineExposure]) }
        if compressed { short(317, 3) }
        if !monochrome {
            if !linear { short(33421, 2, 2); bytes(33422, [0, 1, 1, 2]); bytes(50710, [0, 1, 2]); short(50711, 1) }
            let matrix = (0..<9).map { Self.xyzToSRGB[$0] * Self.sensitivity[$0 / 3] }
            rational(50721, signed: true, matrix); short(50778, 21) // XYZ to camera under D65
            rational(50728, [asShotNeutral.x, asShotNeutral.y, asShotNeutral.z])
        }

        entries.sort { $0.tag < $1.tag }
        let extraStart = 8 + 2 + 12 * entries.count + 4
        let stripStart = extraStart + entries.reduce(0) { $0 + ($1.value.count > 4 ? $1.value.count + $1.value.count % 2 : 0) }
        var file = Data([0x49, 0x49, 42, 0, 8, 0, 0, 0])
        var extra = Data()
        file.append(le: UInt16(entries.count))
        for e in entries {
            file.append(le: e.tag); file.append(le: e.type); file.append(le: UInt32(e.count))
            if e.tag == 273 {
                file.append(le: UInt32(stripStart))
            } else if e.value.count > 4 {
                file.append(le: UInt32(extraStart + extra.count))
                extra.append(e.value)
                if e.value.count % 2 == 1 { extra.append(0) }
            } else {
                file.append(e.value + Data(count: 4 - e.value.count))
            }
        }
        file.append(le: UInt32(0))
        try (file + extra + strip).write(to: url)
    }

    /// Adobe's floating-point predictor (each row as differences between bytes, all high bytes first), then a zlib stream.
    private static func deflate(_ samples: Data, rowLength: Int, bytes: Int, channels: Int) throws -> Data {
        var predicted = Data(capacity: samples.count)
        for row in stride(from: 0, to: samples.count, by: rowLength * bytes) {
            let planes = (0..<bytes).flatMap { b in (0..<rowLength).map { samples[row + $0 * bytes + bytes - 1 - b] } }
            predicted.append(contentsOf: planes.indices.map { $0 < channels ? planes[$0] : planes[$0] &- planes[$0 - channels] })
        }
        var (a, b) = (UInt32(1), UInt32(0)) // Adler-32
        for byte in predicted { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
        let checksum = Swift.withUnsafeBytes(of: (b << 16 | a).bigEndian) { Data($0) }
        return Data([0x78, 0x9C]) + (try (predicted as NSData).compressed(using: .zlib) as Data) + checksum
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(le value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

private func decode(
    _ dng: SyntheticDNG, space: WorkingColorSpace = .linearDisplayP3, wb: RawDecodeMode = .cameraWB, highlights: RawHighlightMode = .clip, halfSize: Bool = false
) throws -> LinearImage {
    var image: LinearImage?
    try withTempDir { dir in
        let url = dir.appendingPathComponent("synthetic.dng")
        try dng.write(to: url)
        image = try RawLoader.load(url: url, colorSpace: space, decodeMode: wb, highlightMode: highlights, halfSize: halfSize)
    }
    return try #require(image)
}

/// Six colours (linear sRGB), each 32 px wide: the last one is far over sensor white.
private let scenePatches: [SIMD3<Float>] = [
    SIMD3(0.18, 0.18, 0.18), SIMD3(0.60, 0.08, 0.06), SIMD3(0.08, 0.50, 0.12), SIMD3(0.05, 0.10, 0.60), SIMD3(0.40, 0.25, 0.10), SIMD3(4, 4, 4)
]

private func patchScene() -> SyntheticDNG {
    SyntheticDNG(width: 192, height: 64) { x, _ in scenePatches[x / 32] }
}

// MARK: - RAW decoding

@Test(arguments: WorkingColorSpace.allCases)
func rawColoursAreRightInTheWorkingSpace(space: WorkingColorSpace) throws {
    let image = try decode(patchScene(), space: space)
    #expect(image.width == 192 && image.height == 64)
    for (i, patch) in scenePatches.dropLast().enumerated() {
        let expected = try convert(patch, from: linearSpace(.linearSRGB), to: linearSpace(space))
        let got = pixel(image, i * 32 + 16, 32)
        #expect(maxDiff(got, expected) < 0.003, "\(space) patch \(patch): \(got), expected \(expected)")
    }
}

/// Recovering highlights may only change the clipped patch.
@Test(arguments: RawHighlightMode.allCases)
func highlightModesLeaveMidtonesAlone(mode: RawHighlightMode) throws {
    let image = try decode(patchScene(), highlights: mode)
    for (i, patch) in scenePatches.dropLast().enumerated() {
        let expected = try convert(patch, from: linearSpace(.linearSRGB), to: linearSpace(.linearDisplayP3))
        let got = pixel(image, i * 32 + 16, 32)
        #expect(maxDiff(got, expected) < 0.003, "\(mode) patch \(patch): \(got), expected \(expected)")
    }
    let clipped = simd_reduce_max(pixel(image, 5 * 32 + 16, 32))
    #expect(mode == .clip ? clipped <= 1.0001 : clipped > 1.01, "\(mode): the clipped patch decodes as \(clipped)")
}

/// The same grey card next to a dim, a nearly clipped and a clipped light must decode the same.
@Test(arguments: RawHighlightMode.allCases)
func rawExposureDoesNotDependOnTheBrightestPixel(mode: RawHighlightMode) throws {
    for light: Float in [0.5, 0.8, 1.0] {
        let dng = SyntheticDNG(width: 128, height: 64) { x, _ in SIMD3(repeating: x < 64 ? 0.18 : light) }
        let grey = pixel(try decode(dng, highlights: mode), 32, 32)
        #expect(maxDiff(grey, SIMD3(repeating: 0.18)) < 0.002, "Light at \(light) of sensor white, \(mode): grey is \(grey)")
    }
}

@Test(arguments: RawHighlightMode.allCases)
func monochromeRawKeepsItsTones(mode: RawHighlightMode) throws {
    // 512 brightness steps from black to 70% of sensor white.
    let ramp = { (x: Int) in 0.002 + 0.698 * Float(x) / 511 }
    let image = try decode(SyntheticDNG(monochromeWidth: 512, height: 32) { x, _ in ramp(x) }, highlights: mode)
    let row = (0..<512).map { pixel(image, $0, 16) }
    let worst = row.enumerated().map { maxDiff($1, SIMD3(repeating: ramp($0))) }.max()!
    let tones = Set(row.map(\.y)).count
    #expect(tones == 512, "\(mode): \(tones) of 512 tones left")
    #expect(worst < 0.001, "\(mode): off by up to \(worst)")
}

@Test(arguments: [SyntheticDNG.Samples.float16, .float24, .float32])
private func floatDNGKeepsItsScale(samples: SyntheticDNG.Samples) throws {
    let image = try decode(SyntheticDNG(width: 128, height: 64, samples: samples) { x, _ in SIMD3(repeating: x < 64 ? 0.18 : 8) })
    let (grey, light) = (pixel(image, 32, 32), pixel(image, 96, 32))
    #expect(maxDiff(grey, SIMD3(repeating: 0.18)) < 0.002, "\(samples): 0.18 grey decodes as \(grey)")
    #expect(maxDiff(light, SIMD3(repeating: 8)) < 0.08, "\(samples): 8.0 highlight decodes as \(light)")
}

/// All six patches below sensor white, so that an integer DNG can hold them too. Float files may store them at another scale.
@Test(arguments: [SyntheticDNG.Samples.float16, .float24, .float32], [false, true])
private func floatDNGDecodesLikeAnIntegerOne(samples: SyntheticDNG.Samples, linear: Bool) throws {
    let scene = { (x: Int, _: Int) in x < 160 ? scenePatches[x / 32] : SIMD3<Float>(repeating: 0.4) }
    let integer = SyntheticDNG(width: 192, height: 64, linear: linear, scene: scene)
    var float = SyntheticDNG(width: 192, height: 64, samples: samples, linear: linear, scene: scene)
    func compare(_ what: String, orientation: UInt16 = 1, wb: RawDecodeMode = .cameraWB, halfSize: Bool = false) throws {
        var reference = integer
        (reference.orientation, float.orientation) = (orientation, orientation)
        let expected = try decode(reference, wb: wb, halfSize: halfSize)
        let image = try decode(float, wb: wb, halfSize: halfSize)
        try #require(image.width == expected.width && image.height == expected.height, "\(what): \(image.width)x\(image.height)")
        #expect(image.metadata.isFloatHDRSource && image.metadata.fullWidth == expected.metadata.fullWidth, "\(what)")
        for i in 0..<6 {
            // The middle of each patch, wherever the orientation puts it.
            let (along, across) = ((2 * i + 1) * max(image.width, image.height) / 12, min(image.width, image.height) / 2)
            let (x, y) = image.width > image.height ? (along, across) : (across, along)
            let (got, want) = (pixel(image, x, y), pixel(expected, x, y))
            #expect(maxDiff(got, want) < 0.002, "\(what), patch \(i): \(got), integer file: \(want)")
        }
    }
    try compare("plain")
    for orientation: UInt16 in [3, 6, 8] { try compare("orientation \(orientation)", orientation: orientation) }
    for wb in [RawDecodeMode.autoWB, .physicalAmbient] { try compare("\(wb)", wb: wb) }
    try compare("half size", halfSize: true)
    float.compressed = true
    try compare("compressed")
    float.black = 0.05
    try compare("black level")
    float.whiteLevel = 4
    try compare("white level 4")
}

/// There is nothing to recover, and the shadows must not suffer from a light 15 stops above them.
@Test(arguments: RawHighlightMode.allCases, [false, true])
func floatDNGKeepsShadowsNextToABrightLight(mode: RawHighlightMode, linear: Bool) throws {
    let levels: [Float] = [0.002, 0.18, 64]
    let dng = SyntheticDNG(width: 192, height: 64, samples: .float32, linear: linear) { x, _ in SIMD3(repeating: levels[x / 64]) }
    let image = try decode(dng, highlights: mode)
    for (i, level) in levels.enumerated() {
        let got = pixel(image, i * 64 + 32, 32)
        #expect(maxDiff(got / level, SIMD3(repeating: 1)) < 0.005, "\(mode): \(level) decodes as \(got)")
    }
}

/// Lightroom's HDR merges are stored dark, with the missing stops in BaselineExposure. In a camera's own RAW the tag is a matter
/// of taste and stays ignored.
@Test(arguments: [SyntheticDNG.Samples.uint16, .float16], [Float(1.97), -0.77])
private func baselineExposureCountsInFloatDNGsOnly(samples: SyntheticDNG.Samples, ev: Float) throws {
    var dng = SyntheticDNG(width: 64, height: 64, samples: samples) { _, _ in SIMD3(repeating: 0.05) }
    dng.baselineExposure = ev
    let expected = samples == .uint16 ? 0.05 : 0.05 * exp2(ev)
    #expect(maxDiff(pixel(try decode(dng), 32, 32), SIMD3(repeating: expected)) < 0.001)
}

// MARK: - JPEG XL

/// Made with samples/hdr-bracket-test/make_bracket.py: three exposures of one chart, and what Lightroom Classic 16 merged them to.
private let lightroomMerge = "hdr-bracket-test/bracket_1_minus2-HDR.dng"
private let middleBracket = "hdr-bracket-test/bracket_2_zero.dng"

/// The mean of 40x40 px around `x`, `y` of the chart.
private func patch(_ image: LinearImage, _ x: Int, _ y: Int) -> SIMD3<Float> {
    var sum = SIMD3<Float>()
    for dy in -20..<20 { for dx in -20..<20 { sum += pixel(image, x + dx, y + dy) } }
    return sum / 1600
}

@Test(.enabled(if: sampleExists(lightroomMerge)), arguments: RawHighlightMode.allCases)
func lightroomHDRMergeOpensAtTheRightBrightness(mode: RawHighlightMode) throws {
    let image = try RawLoader.load(url: sampleURL(lightroomMerge), highlightMode: mode, halfSize: true)
    try #require(image.width == 3000 && image.height == 2000)
    #expect(image.metadata.isFloatHDRSource && image.metadata.fullWidth == nil)
    for (i, ev) in (-7...4).enumerated() {
        let grey = patch(image, 216 + 233 * i, 420)
        let off = simd_float3(log2(grey.x), log2(grey.y), log2(grey.z)) - log2(0.18 * exp2(Float(ev)))
        #expect(simd_reduce_max(simd_abs(off)) < 0.1, "\(mode), grey patch \(ev) EV: off by \(off) EV")
    }
}

/// Same colours as the RAW it was made from, whatever the white balance mode and working space.
@Test(.enabled(if: sampleExists(lightroomMerge) && sampleExists(middleBracket)), arguments: [RawDecodeMode.cameraWB, .physicalAmbient], WorkingColorSpace.allCases)
func lightroomHDRMergeKeepsTheColoursOfItsRAWs(wb: RawDecodeMode, space: WorkingColorSpace) throws {
    let merged = try RawLoader.load(url: sampleURL(lightroomMerge), colorSpace: space, decodeMode: wb)
    let single = try RawLoader.load(url: sampleURL(middleBracket), colorSpace: space, decodeMode: wb)
    for i in 0..<12 {
        let (got, want) = (patch(merged, 216 + 233 * i, 870), patch(single, 216 + 233 * i, 870))
        #expect(maxDiff(got, want) < 0.03 * simd_reduce_max(want) + 0.002, "\(wb) \(space), colour \(i): \(got), in the RAW \(want)")
    }
}

/// Orientation, and values above the file's white, tried on the same file with single tags changed.
@Test(.enabled(if: sampleExists(lightroomMerge)))
func jpegXLDNGIsTurnedAndKeepsValuesAboveWhite() throws {
    var file = try Data(contentsOf: sampleURL(lightroomMerge))
    let tiff = try #require(TIFF(file))
    let main = try #require(tiff.directory(at: tiff.firstDirectory))
    let orientation = try #require(main.first { $0.tag == 274 })
    let subdirectories = tiff.integers(try #require(main.first { $0.tag == 330 }))
    let picture = try #require(tiff.directory(at: subdirectories[0]))
    let white = try #require(picture.first { $0.tag == 50717 })
    try #require(tiff.isLittleEndian && tiff.integers(white) == [32768, 32768, 32768])
    file[orientation.offset] = 6 // 90 degrees clockwise
    let size = white.type == 3 ? 2 : 4
    for c in 0..<3 { file[white.offset + c * size + 1] = 0x40 } // 0x8000 -> 0x4000, so everything is twice as bright
    try withTempDir { dir in
        let url = dir.appendingPathComponent("turned.dng")
        try file.write(to: url)
        let image = try RawLoader.load(url: url)
        try #require(image.width == 2000 && image.height == 3000)
        let brightest = patch(image, 2000 - 1 - 420, 216 + 233 * 11)
        #expect(maxDiff(brightest / 5.76, .one) < 0.07, "+4 EV patch: \(brightest)")
    }
}

/// A grey card in tungsten light (CIE illuminant A, 2856 K).
@Test func rawMetadataAndAmbientDecodeOfATungstenPhoto() throws {
    let white = Spectral.whitePointXYZ(spectrum: Spectral.planckianSpectrum(kelvin: 2856))
    let m = SyntheticDNG.xyzToSRGB
    let light = SIMD3<Float>(
        m[0] * white.x + m[1] * white.y + m[2] * white.z,
        m[3] * white.x + m[4] * white.y + m[5] * white.z,
        m[6] * white.x + m[7] * white.y + m[8] * white.z
    )
    var dng = SyntheticDNG(width: 64, height: 64) { _, _ in 0.18 * light }
    let neutral = light * SyntheticDNG.sensitivity
    dng.asShotNeutral = neutral / simd_reduce_max(neutral)

    let balanced = try decode(dng)
    let kelvin = try #require(balanced.metadata.asShotKelvin)
    let duv = try #require(balanced.metadata.asShotDuv)
    #expect(abs(kelvin - 2856) < 15 && abs(duv) < 0.0005, "As-shot white: \(kelvin) K, Duv \(duv)")
    #expect(balanced.metadata.aperture == 4 && balanced.metadata.focalLengthMm == 35)
    #expect(abs((balanced.metadata.shutterSeconds ?? 0) - 0.01) < 1e-6)
    let grey = pixel(balanced, 32, 32)
    #expect(simd_reduce_max(grey) / simd_reduce_min(grey) < 1.005, "Camera white balance leaves a cast: \(grey)")

    // Ambient keeps the colour of the light.
    let ambient = pixel(try decode(dng, wb: .physicalAmbient), 32, 32)
    let expected = try convert(0.18 * light, from: linearSpace(.linearSRGB), to: linearSpace(.linearDisplayP3))
    #expect(maxDiff(ambient, expected) < 0.003, "Ambient decode: \(ambient), expected \(expected)")
}

@Test func halfSizeRawKeepsExposureAndReportsTheFullSize() throws {
    let half = try decode(patchScene(), halfSize: true)
    #expect(half.width == 96 && half.height == 32)
    #expect(half.metadata.fullWidth == 192 && half.metadata.fullHeight == 64)
    #expect(maxDiff(pixel(half, 8, 16), SIMD3(repeating: 0.18)) < 0.002)
}

/// Grey-world white balance must not count the clipped quarter of the frame, which has lost its colour.
@Test(arguments: RawHighlightMode.allCases)
func autoWhiteBalanceIgnoresClippedPixels(mode: RawHighlightMode) throws {
    let dng = SyntheticDNG(width: 256, height: 64) { x, _ in SIMD3(repeating: x < 64 ? 4 : 0.2) }
    let grey = pixel(try decode(dng, wb: .autoWB, highlights: mode), 160, 32)
    #expect(maxDiff(grey, SIMD3(repeating: 0.2)) < 0.002, "\(mode): 0.2 grey decodes as \(grey)")
}

// MARK: - Exposure brackets

/// Merges brackets of `scene`, given in linear sRGB at the exposure of the middle frame.
private func mergeBrackets(
    stops: [Float], space: WorkingColorSpace = .linearDisplayP3, wb: RawDecodeMode = .cameraWB, highlights: RawHighlightMode = .clip,
    neutrals: [SIMD3<Float>] = [], orientation: UInt16 = 1, samples: SyntheticDNG.Samples = .uint16, scene: (Int, Int) -> SIMD3<Float>
) throws -> LinearImage {
    var merged: LinearImage?
    try withTempDir { dir in
        let urls = try stops.enumerated().map { i, ev in
            var dng = SyntheticDNG(width: 256, height: 192, samples: samples) { x, y in scene(x, y) * powf(2, ev) }
            dng.exposureTime = 0.01 * powf(2, ev)
            dng.orientation = orientation
            if !neutrals.isEmpty { dng.asShotNeutral = neutrals[i] }
            let url = dir.appendingPathComponent("\(i).dng")
            try dng.write(to: url)
            return url
        }
        merged = try RawLoader.mergeExposureBrackets(urls: urls, colorSpace: space, decodeMode: wb, highlightMode: highlights)
    }
    return try #require(merged)
}

private let redLamp = SIMD3<Float>(3, 0.15, 0.1)

/// A dark scene with a white lamp and a red one of `size` px. The red one clips a single channel in the middle frame.
private func nightScene(size: Int = 40) -> (Int, Int) -> SIMD3<Float> {
    { x, y in
        if x >= 160, x < 200, y >= 40, y < 80 { return SIMD3(repeating: 3) }
        if x >= 80 - size / 2, x < 80 + size / 2, y >= 60 - size / 2, y < 60 + size / 2 { return redLamp }
        return SIMD3(repeating: y < 96 ? 0.01 : 0.04)
    }
}

/// With correct EXIF, a coloured lamp must not change the exposure ratio between the frames.
@Test(arguments: [RawHighlightMode.clip, .reconstruct, .gpuBayer], [12, 40, 72])
func bracketMergeIsNotMisledByAColouredLamp(mode: RawHighlightMode, size: Int) throws {
    let merged = try mergeBrackets(stops: [-2, 0, 2], highlights: mode, scene: nightScene(size: size))
    let white = pixel(merged, 180, 60)
    #expect(maxDiff(white, SIMD3(repeating: 3)) < 0.03, "\(mode), \(size) px red lamp: the white lamp of 3.0 merges as \(white)")
    let red = pixel(merged, 80, 60)
    let expected = try convert(redLamp, from: linearSpace(.linearSRGB), to: linearSpace(.linearDisplayP3))
    #expect(maxDiff(red, expected) < 0.03, "\(mode), \(size) px red lamp: \(red), expected \(expected)")
}

@Test func bracketsOfFloatDNGsMerge() throws {
    let merged = try mergeBrackets(stops: [-2, 0, 2], samples: .float16, scene: nightScene())
    let expected = try convert(redLamp, from: linearSpace(.linearSRGB), to: linearSpace(.linearDisplayP3))
    #expect(maxDiff(pixel(merged, 180, 60), SIMD3(repeating: 3)) < 0.03 && maxDiff(pixel(merged, 80, 60), expected) < 0.03)
    #expect(maxDiff(pixel(merged, 20, 144), SIMD3(repeating: 0.04)) < 0.0005)
}

/// In Rec.2020 a clipped sRGB red is only 0.63, so the clipping has to be found in the sensor data.
@Test(arguments: WorkingColorSpace.allCases, [RawHighlightMode.clip, .reconstruct, .gpuBayer])
func bracketMergeLeavesOutClippedColoursInEveryColourSpace(space: WorkingColorSpace, mode: RawHighlightMode) throws {
    let merged = try mergeBrackets(stops: [-2, 0, 2], space: space, highlights: mode, scene: nightScene())
    let red = pixel(merged, 80, 60)
    let expected = try convert(redLamp, from: linearSpace(.linearSRGB), to: linearSpace(space))
    #expect(maxDiff(red, expected) < 0.03, "\(space) \(mode): \(red), expected \(expected)")
}

/// The sensor data has to be turned the way the picture is.
@Test(arguments: [(1, 80, 60), (3, 175, 131), (6, 131, 80), (8, 60, 175)])
func bracketMergeFindsClippedColoursInRotatedPhotos(orientation: UInt16, x: Int, y: Int) throws {
    let merged = try mergeBrackets(stops: [-2, 0, 2], space: .linearRec2020, orientation: orientation, scene: nightScene())
    let expected = try convert(redLamp, from: linearSpace(.linearSRGB), to: linearSpace(.linearRec2020))
    for (dx, dy) in [(0, 0), (-14, 0), (14, 0), (0, -14), (0, 14)] {
        let red = pixel(merged, x + dx, y + dy)
        #expect(maxDiff(red, expected) < 0.03, "Orientation \(orientation) at \(dx), \(dy): \(red), expected \(expected)")
    }
}

/// The camera's white balance changed between the frames, or auto white balance would. The middle frame decides for all.
@Test(arguments: [RawDecodeMode.cameraWB, .autoWB], [RawHighlightMode.clip, .reconstruct, .gpuBayer])
func bracketFramesShareTheWhiteBalanceOfTheReference(wb: RawDecodeMode, mode: RawHighlightMode) throws {
    let neutral = SyntheticDNG.sensitivity
    // The coloured light clips in the brightest frame, so auto white balance finds another colour there.
    let merged = try mergeBrackets(
        stops: [-2, 0, 2], wb: wb, highlights: mode, neutrals: [neutral, neutral, SIMD3(0.6, 1, 0.45)]
    ) { x, y in x >= 192 ? SIMD3(0.1, 0.5, 0.9) : SIMD3(repeating: y < 96 ? 0.01 : 0.18) }
    // The same scene without the odd frame.
    let reference = try mergeBrackets(stops: [-0.01, 0], wb: wb, highlights: mode) { x, y in
        x >= 192 ? SIMD3(0.1, 0.5, 0.9) : SIMD3(repeating: y < 96 ? 0.01 : 0.18)
    }
    for y in [48, 144] {
        let (got, expected) = (pixel(merged, 100, y), pixel(reference, 100, y))
        #expect(maxDiff(got / expected, SIMD3(repeating: 1)) < 0.01, "\(wb) \(mode): \(got), expected \(expected)")
    }
}

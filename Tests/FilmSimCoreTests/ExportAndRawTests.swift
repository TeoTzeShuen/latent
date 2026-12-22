import CoreGraphics
import Foundation
import ImageIO
import simd
import Testing
@testable import FilmSimCore

// MARK: - Helpers

private func withTempDir(_ body: (URL) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("latent-raw-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try body(dir)
}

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

/// Opens the file the way Preview does, through ImageIO and ColorSync, and compares with the colours that were exported.
@Test(arguments: WorkingColorSpace.allCases, ExportFormat.allCases)
func exportedColoursOpenCorrectlyInAppleSoftware(space: WorkingColorSpace, format: ExportFormat) throws {
    let patches: [SIMD3<Float>] = [
        SIMD3(0.18, 0.18, 0.18), SIMD3(0.90, 0.05, 0.02), SIMD3(0.04, 0.80, 0.10),
        SIMD3(0.03, 0.08, 0.85), SIMD3(0.70, 0.30, 0.05), SIMD3(0.01, 0.02, 0.05)
    ]
    let image = LinearImage(width: patches.count, height: 1, colorSpace: space, pixels: patches.flatMap { [$0.x, $0.y, $0.z, 1] })
    try withTempDir { dir in
        let url = dir.appendingPathComponent(format == .png16 ? "patches.png" : "patches.tiff")
        try ImageExporter.export(image, to: url, format: format)
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let cg = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))

        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let profile = try #require(properties?[kCGImagePropertyProfileName] as? String, "No embedded profile")
        let expectedName = switch space {
        case .linearSRGB: "sRGB"
        case .linearDisplayP3: "P3"
        case .linearRec2020: "2020"
        }
        #expect(profile.contains(expectedName), "\(space) \(format) is tagged '\(profile)'")

        let target = linearSpace(.linearSRGB)
        let context = try #require(CGContext(
            data: nil, width: patches.count, height: 1, bitsPerComponent: 32, bytesPerRow: patches.count * 16, space: target,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: patches.count, height: 1))
        let opened = try #require(context.data).bindMemory(to: SIMD4<Float>.self, capacity: patches.count)

        for (i, patch) in patches.enumerated() {
            let expected = try convert(patch, from: linearSpace(space), to: target)
            let got = SIMD3(opened[i].x, opened[i].y, opened[i].z)
            withKnownIssue("M12: 16-bit Rec.2020 exports open too dark in Apple software") {
                #expect(maxDiff(got, expected) < 0.002, "\(space) \(format) patch \(patch): opened as \(got), expected \(expected)")
            } when: {
                space == .linearRec2020 && format != .tiff32
            }
        }
    }
}

/// Over 16,384 px on a side the Metal texture can't be created. That may be an error, but must not end the process.
@Test func picturesOverTheMetalSizeLimitDoNotAbort() async {
    // The largest size that works, so that the known issue below can't hide a broken setup.
    await #expect(processExitsWith: .success) {
        let image = LinearImage(width: 16_384, height: 8, pixels: [Float](repeating: 0.18, count: 16_384 * 8 * 4))
        _ = try FilmPipeline(context: makeTestContext(), addons: coreAddons).render(image, options: RenderOptions(halationScale: 0, grainMode: .none))
    }
    await withKnownIssue("H10: pictures over 16,384 px abort the process") {
        await #expect(processExitsWith: .success) {
            let image = LinearImage(width: 16_400, height: 8, pixels: [Float](repeating: 0.18, count: 16_400 * 8 * 4))
            let pipeline = try FilmPipeline(context: makeTestContext(), addons: coreAddons)
            _ = try? pipeline.render(image, options: RenderOptions(halationScale: 0, grainMode: .none))
        }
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

/// Writes minimal uncompressed DNGs with known scene values, so RAW decoding is tested without `samples/`.
private struct SyntheticDNG {
    enum Samples { case uint16, float16, float24, float32 }

    /// What the camera records for a scene white under D65. Uneven, so white balance and highlight headroom have work to do.
    static let sensitivity = SIMD3<Float>(0.5, 1.0, 0.6)
    static let xyzToSRGB: [Float] = [3.2404542, -1.5371385, -0.4985314, -0.9692660, 1.8760108, 0.0415560, 0.0556434, -0.2040259, 1.0572252]

    var width: Int
    var height: Int
    var samples = Samples.uint16
    /// One value per pixel, as recorded by the camera, 1.0 = sensor white: an RGGB mosaic, or brightness if `monochrome`.
    var raw: [Float]
    var monochrome = false
    /// Camera response to the light the photo was taken in.
    var asShotNeutral = sensitivity

    /// A camera whose pixels see `scene` (linear sRGB) through an RGGB filter.
    init(width: Int, height: Int, samples: Samples = .uint16, scene: (Int, Int) -> SIMD3<Float>) {
        self.width = width
        self.height = height
        self.samples = samples
        raw = (0..<width * height).map { i in
            let (x, y) = (i % width, i / width)
            let channel = (x & 1) + (y & 1)
            return scene(x, y)[channel] * Self.sensitivity[channel]
        }
    }

    /// A camera without colour filters, such as a Leica Monochrom. Like those files, it has no white balance or colour matrix.
    init(monochromeWidth width: Int, height: Int, brightness: (Int, Int) -> Float) {
        self.width = width
        self.height = height
        monochrome = true
        raw = (0..<width * height).map { brightness($0 % width, $0 / width) }
    }

    func write(to url: URL) throws {
        var strip = Data()
        for value in raw {
            switch samples {
            case .uint16: strip.append(le: UInt16((min(max(value, 0), 1) * 60_000).rounded()))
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
        short(258, bits); short(259, 1)
        short(262, monochrome ? 34892 : 32803) // LinearRaw or CFA
        text(271, "Test"); text(272, "Synth")
        long(273, 0) // strip offset, filled in below
        short(274, 1); short(277, 1); long(278, height); long(279, strip.count); short(284, 1)
        rational(33434, [0.01]); rational(33437, [4]) // exposure time, f-number
        rational(37386, [35]) // focal length
        bytes(50706, [1, 4, 0, 0]); bytes(50707, [1, 4, 0, 0]); text(50708, "Test Synth")
        rational(50714, [0]); long(50717, samples == .uint16 ? 60_000 : 1) // black and white level
        if samples != .uint16 { short(339, 3) }
        if !monochrome {
            short(33421, 2, 2); bytes(33422, [0, 1, 1, 2]); bytes(50710, [0, 1, 2]); short(50711, 1)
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
        withKnownIssue("H7: a brightest pixel between 75% and 100% of sensor white becomes the new white") {
            #expect(maxDiff(grey, SIMD3(repeating: 0.18)) < 0.002, "Light at \(light) of sensor white, \(mode): grey is \(grey)")
        } when: {
            light == 0.8 && mode != .gpuBayer
        }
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
    withKnownIssue("H8: monochrome RAWs lose nearly all their tones unless highlights are clipped") {
        #expect(tones == 512, "\(mode): \(tones) of 512 tones left")
        #expect(worst < 0.001, "\(mode): off by up to \(worst)")
    } when: {
        mode != .clip
    }
}

@Test(arguments: [SyntheticDNG.Samples.float16, .float24, .float32])
private func floatDNGKeepsItsScale(samples: SyntheticDNG.Samples) throws {
    let image = try decode(SyntheticDNG(width: 128, height: 64, samples: samples) { x, _ in SIMD3(repeating: x < 64 ? 0.18 : 8) })
    let (grey, light) = (pixel(image, 32, 32), pixel(image, 96, 32))
    withKnownIssue("H9: float DNGs are divided by their brightest value") {
        #expect(maxDiff(grey, SIMD3(repeating: 0.18)) < 0.002, "\(samples): 0.18 grey decodes as \(grey)")
        #expect(maxDiff(light, SIMD3(repeating: 8)) < 0.08, "\(samples): 8.0 highlight decodes as \(light)")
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

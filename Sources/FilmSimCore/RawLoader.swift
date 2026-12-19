import CLibRaw
import CoreGraphics
import CoreImage
import Foundation
import ImageIO

public enum RawLoaderError: Error, LocalizedError {
    case initFailed
    case libRawError(stage: String, code: Int32, message: String)
    case unsupportedFormat(String)

    public var errorDescription: String? {
        switch self {
        case .initFailed:
            return "Failed to initialize LibRaw handle"
        case let .libRawError(stage, code, message):
            return "LibRaw failed during \(stage) (code \(code)): \(message)"
        case let .unsupportedFormat(detail):
            return "Unsupported decoded RAW image format: \(detail)"
        }
    }
}

public enum RawLoader {
    /// File extensions supported natively as unbounded float HDR inputs via CoreImage/ImageIO.
    public static let floatHDRExtensions: Set<String> = ["exr", "tif", "tiff"]

    /// Decodes a camera RAW file, OpenEXR (`.exr`), 32-bit float TIFF (`.tif`/`.tiff`),
    /// or floating-point HDR DNG into a strictly linear scene-referred float32 RGBA image
    /// preserving unbounded `> 1.0` linear headroom and extracted camera metadata.
    public static func load(
        url: URL,
        colorSpace: WorkingColorSpace = .linearDisplayP3,
        decodeMode: RawDecodeMode = .cameraWB,
        highlightMode: RawHighlightMode = .clip
    ) throws -> LinearImage {
        let ext = url.pathExtension.lowercased()
        if floatHDRExtensions.contains(ext) {
            return try loadFloatHDRImage(
                url: url,
                colorSpace: colorSpace,
                baseMetadata: RawImageMetadata(
                    decodeMode: decodeMode,
                    highlightMode: highlightMode,
                    isFloatHDRSource: true
                )
            )
        }

        guard let lr = libraw_init(0) else {
            throw RawLoaderError.initFailed
        }
        defer { libraw_close(lr) }

        // Configure strictly linear 16-bit scene-referred extraction with optional unclipped headroom.
        libraw_set_output_bps(lr, 16)
        libraw_set_gamma(lr, 0, 1.0)
        libraw_set_gamma(lr, 1, 1.0)
        libraw_set_no_auto_bright(lr, 1)
        libraw_set_output_color(lr, colorSpace.libRawOutputColor)
        libraw_set_highlight(lr, highlightMode.libRawCode)
        switch decodeMode {
        case .cameraWB:
            lr.pointee.params.use_camera_wb = 1
            lr.pointee.params.use_auto_wb = 0
        case .autoWB:
            lr.pointee.params.use_camera_wb = 0
            lr.pointee.params.use_auto_wb = 1
        case .physicalAmbient:
            // Preserve true ambient light chromaticity using daylight pre_mul calibration reference.
            lr.pointee.params.use_camera_wb = 0
            lr.pointee.params.use_auto_wb = 0
        }
        lr.pointee.params.user_qual = 3 // AHD demosaicing

        try check(libraw_open_file(lr, url.path), stage: "open_file")
        var metadata = extractMetadata(from: lr, decodeMode: decodeMode, highlightMode: highlightMode)
        try check(libraw_unpack(lr), stage: "unpack")

        // Detect floating-point HDR DNGs (e.g. Lightroom 16/32-bit float HDR merge) directly from LibRaw's
        // unpacked buffer without touching ImageIO on integer RAWs, then decode via CoreImage float32
        // without 16-bit integer [0, 1] quantization/clamping.
        let isFloatingPointDNG =
            lr.pointee.rawdata.float_image != nil ||
            lr.pointee.rawdata.float3_image != nil ||
            lr.pointee.rawdata.float4_image != nil ||
            lr.pointee.color.raw_bps == 32
        if isFloatingPointDNG {
            metadata.isFloatHDRSource = true
            if let hdrImage = try? loadFloatHDRImage(url: url, colorSpace: colorSpace, baseMetadata: metadata) {
                return hdrImage
            }
        }

        try check(libraw_dcraw_process(lr), stage: "dcraw_process")

        // When highlight > 0 (unclip / blend / reconstruct), LibRaw normalizes applied WB multipliers
        // by max(pre_mul) instead of min(pre_mul), scaling the 16-bit buffer down by min/max to create
        // headroom inside [0..65535]. Restoring max/min keeps midtones aligned with highlight=0 while
        // unlocking >1.0 linear headroom for film shoulder roll-off and physical halation.
        var headroomScale: Float = 1.0
        if highlightMode != .clip {
            let pm = lr.pointee.color.pre_mul
            let vals = [Double(pm.0), Double(pm.1), Double(pm.2)].filter { $0.isFinite && $0 > 1e-6 }
            if let mn = vals.min(), let mx = vals.max(), mx > mn {
                headroomScale = Float(mx / mn)
            }
        }

        var errCode: Int32 = 0
        guard let memImage = libraw_dcraw_make_mem_image(lr, &errCode) else {
            throw RawLoaderError.libRawError(
                stage: "dcraw_make_mem_image",
                code: errCode,
                message: String(cString: libraw_strerror(errCode))
            )
        }
        defer { libraw_dcraw_clear_mem(memImage) }

        let header = memImage.pointee
        let colors = Int(header.colors)
        guard header.type == LIBRAW_IMAGE_BITMAP, header.bits == 16, (colors == 3 || colors == 1) else {
            throw RawLoaderError.unsupportedFormat(
                "type=\(header.type.rawValue) bits=\(header.bits) colors=\(header.colors)"
            )
        }
        guard let dataOffset = MemoryLayout<libraw_processed_image_t>.offset(of: \.data) else {
            throw RawLoaderError.unsupportedFormat("Cannot locate data offset")
        }

        let rawBytes = UnsafeRawPointer(memImage).advanced(by: dataOffset)
        var image = try unpackBitmap16(
            width: Int(header.width),
            height: Int(header.height),
            colors: colors,
            dataSize: Int(header.data_size),
            rawBytes: rawBytes,
            colorSpace: colorSpace,
            scale: headroomScale
        )
        metadata.peakLinearValue = image.metadata.peakLinearValue
        image.metadata = metadata
        return image
    }

    /// Loads an OpenEXR, 32-bit float TIFF, or floating-point HDR DNG into an unbounded scene-linear
    /// float32 `LinearImage` using native macOS CoreImage + extended-range linear `CGColorSpace`.
    public static func loadFloatHDRImage(
        url: URL,
        colorSpace: WorkingColorSpace = .linearDisplayP3,
        baseMetadata: RawImageMetadata = RawImageMetadata(isFloatHDRSource: true)
    ) throws -> LinearImage {
        let targetCS = colorSpace.linearCGColorSpace
        let ciOptions: [CIImageOption: Any] = [
            .applyOrientationProperty: true,
            .toneMapHDRtoSDR: false
        ]

        let ciImage: CIImage
        let ext = url.pathExtension.lowercased()
        if ext == "dng", let rawFilter = CIRAWFilter(imageURL: url) {
            rawFilter.isGamutMappingEnabled = false
            rawFilter.boostAmount = 0.0
            rawFilter.boostShadowAmount = 0.0
            rawFilter.shadowBias = 0.0
            rawFilter.localToneMapAmount = 0.0
            if let out = rawFilter.outputImage {
                ciImage = out
            } else if let fallback = CIImage(contentsOf: url, options: ciOptions) {
                ciImage = fallback
            } else {
                throw RawLoaderError.unsupportedFormat("CoreImage could not open floating-point DNG at \(url.lastPathComponent)")
            }
        } else if let loaded = CIImage(contentsOf: url, options: ciOptions) {
            ciImage = loaded
        } else {
            throw RawLoaderError.unsupportedFormat("CoreImage could not open HDR image at \(url.lastPathComponent)")
        }

        let extent = ciImage.extent.integral
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width > 0, height > 0 else {
            throw RawLoaderError.unsupportedFormat("Invalid HDR image dimensions \(width)x\(height)")
        }
        let (pixelCount, pixOverflow) = width.multipliedReportingOverflow(by: height)
        let (rgbaCount, rgbaOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        let (rowBytes, rowOverflow) = width.multipliedReportingOverflow(by: 4 * MemoryLayout<Float>.size)
        guard !pixOverflow, !rgbaOverflow, !rowOverflow else {
            throw RawLoaderError.unsupportedFormat("HDR image dimensions overflow: \(width)x\(height)")
        }

        let ciContext = CIContext(options: [
            .workingColorSpace: targetCS,
            .workingFormat: CIFormat.RGBAf,
            .cacheIntermediates: false
        ])

        var rgba = [Float](repeating: 0.0, count: rgbaCount)
        rgba.withUnsafeMutableBytes { dst in
            ciContext.render(
                ciImage,
                toBitmap: dst.baseAddress!,
                rowBytes: rowBytes,
                bounds: extent,
                format: .RGBAf,
                colorSpace: targetCS
            )
        }

        var peak: Float = 0.0
        for i in stride(from: 0, to: rgbaCount, by: 4) {
            for c in 0..<3 {
                let v = rgba[i + c]
                if !v.isFinite {
                    rgba[i + c] = 0.0
                } else if v > peak {
                    peak = v
                }
            }
            rgba[i + 3] = 1.0
        }

        var meta = baseMetadata
        meta.isFloatHDRSource = true
        meta.peakLinearValue = peak
        return LinearImage(width: width, height: height, colorSpace: colorSpace, pixels: rgba, metadata: meta)
    }

    /// Backward-compatible overload mapping `useCameraWB` to `.cameraWB` or `.autoWB`.
    public static func load(
        url: URL,
        colorSpace: WorkingColorSpace = .linearDisplayP3,
        useCameraWB: Bool
    ) throws -> LinearImage {
        try load(url: url, colorSpace: colorSpace, decodeMode: useCameraWB ? .cameraWB : .autoWB, highlightMode: .clip)
    }

    /// Extracts EXIF exposure/lens fields and computes `(asShotKelvin, asShotDuv)` following
    /// Adobe DNG Spec Ch. 6 (dual-illuminant `ColorMatrix1/2`, falling back to `cam_xyz` or `rgb_cam`).
    /// Takes `UnsafePointer<libraw_data_t>` (never by-value) because `libraw_data_t` exceeds 300 KB
    /// and would overflow Swift Concurrency's 512 KB worker thread stacks if copied.
    private static func extractMetadata(
        from lr: UnsafePointer<libraw_data_t>,
        decodeMode: RawDecodeMode,
        highlightMode: RawHighlightMode
    ) -> RawImageMetadata {
        let otherPtr = UnsafeRawPointer(lr).advanced(by: MemoryLayout<libraw_data_t>.offset(of: \.other)!)
            .assumingMemoryBound(to: libraw_imgother_t.self)
        let idataPtr = UnsafeRawPointer(lr).advanced(by: MemoryLayout<libraw_data_t>.offset(of: \.idata)!)
            .assumingMemoryBound(to: libraw_iparams_t.self)
        let colorPtr = UnsafeRawPointer(lr).advanced(by: MemoryLayout<libraw_data_t>.offset(of: \.color)!)
            .assumingMemoryBound(to: libraw_colordata_t.self)

        let rawShutter = otherPtr.pointee.shutter
        let rawISO = otherPtr.pointee.iso_speed
        let rawAperture = otherPtr.pointee.aperture
        let rawFocal = otherPtr.pointee.focal_len

        let shutter = rawShutter > 0 && rawShutter.isFinite ? rawShutter : nil
        let iso = rawISO > 0 && rawISO.isFinite ? rawISO : nil
        let aperture = rawAperture > 0 && rawAperture.isFinite ? rawAperture : nil
        let focal = rawFocal > 0 && rawFocal.isFinite ? rawFocal : nil
        let make = cStringField(idataPtr.pointee.make)
        let model = cStringField(idataPtr.pointee.model)

        let (cct, duv) = extractAsShotCCTDuv(colorPtr: colorPtr)
        return RawImageMetadata(
            decodeMode: decodeMode,
            highlightMode: highlightMode,
            isFloatHDRSource: false,
            peakLinearValue: nil,
            asShotKelvin: cct,
            asShotDuv: duv,
            shutterSeconds: shutter,
            iso: iso,
            aperture: aperture,
            focalLengthMm: focal,
            cameraMake: make,
            cameraModel: model
        )
    }

    private static func cStringField<T>(_ tuple: T) -> String? {
        withUnsafeBytes(of: tuple) { raw -> String? in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return nil }
            let len = strnlen(ptr, raw.count)
            guard len > 0 else { return nil }
            let str = String(decoding: raw.prefix(len), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return str.isEmpty ? nil : str
        }
    }

    private static func extractAsShotCCTDuv(colorPtr: UnsafePointer<libraw_colordata_t>) -> (Float?, Float?) {
        let base = UnsafeRawPointer(colorPtr)
        func fieldPtr<F>(_ keyPath: KeyPath<libraw_colordata_t, F>) -> UnsafePointer<F> {
            base.advanced(by: MemoryLayout<libraw_colordata_t>.offset(of: keyPath)!)
                .assumingMemoryBound(to: F.self)
        }

        let camMulTuple = fieldPtr(\.cam_mul).pointee
        let dngLevelsPtr = fieldPtr(\.dng_levels)
        let asShotTuple = UnsafeRawPointer(dngLevelsPtr)
            .advanced(by: MemoryLayout<libraw_dng_levels_t>.offset(of: \.asshotneutral)!)
            .assumingMemoryBound(to: (Float, Float, Float, Float).self).pointee
        let analogBalTuple = UnsafeRawPointer(dngLevelsPtr)
            .advanced(by: MemoryLayout<libraw_dng_levels_t>.offset(of: \.analogbalance)!)
            .assumingMemoryBound(to: (Float, Float, Float, Float).self).pointee

        let cmul = (Double(camMulTuple.0), Double(camMulTuple.1), Double(camMulTuple.2))
        let asShotN = (Double(asShotTuple.0), Double(asShotTuple.1), Double(asShotTuple.2))
        let camNeutral: SIMD3<Double>
        if asShotN.0 > 1e-6 && asShotN.1 > 1e-6 && asShotN.2 > 1e-6 {
            camNeutral = SIMD3<Double>(asShotN.0, asShotN.1, asShotN.2)
        } else if cmul.0 > 1e-6 && cmul.1 > 1e-6 && cmul.2 > 1e-6 {
            camNeutral = SIMD3<Double>(1.0 / cmul.0, 1.0 / cmul.1, 1.0 / cmul.2)
        } else {
            return (nil, nil)
        }

        // 1. Adobe DNG Spec Ch. 6 dual-illuminant solver when ColorMatrix1 & ColorMatrix2 are populated.
        let dngColorTuple = fieldPtr(\.dng_color).pointee
        let dng0 = dngColorTuple.0
        let dng1 = dngColorTuple.1
        if let t1 = exifLightSourceKelvin(dng0.illuminant),
           let cm1 = extract3x3(dng0.colormatrix),
           isInvertible3x3(cm1) {
            let ab = analogBalance3(analogBalTuple)
            let m1 = composeDNGMatrix(ab: ab, cc: extract3x3(dng0.calibration), cm: cm1)
            if let t2 = exifLightSourceKelvin(dng1.illuminant),
               let cm2 = extract3x3(dng1.colormatrix),
               isInvertible3x3(cm2),
               abs(t1 - t2) > 50.0 {
                let m2 = composeDNGMatrix(ab: ab, cc: extract3x3(dng1.calibration), cm: cm2)
                var tEst = 5500.0
                var lastResult: (Float, Float)? = nil
                let invT1 = 1.0 / t1
                let invT2 = 1.0 / t2
                for _ in 0..<10 {
                    let g = max(0.0, min(1.0, (1.0 / tEst - invT2) / (invT1 - invT2)))
                    var mInterp = [Double](repeating: 0.0, count: 9)
                    for k in 0..<9 {
                        mInterp[k] = g * m1[k] + (1.0 - g) * m2[k]
                    }
                    guard let xyz = solveLinear3x3(mInterp, camNeutral),
                          let est = Spectral.xyzToCCTDuv(xyz) else {
                        break
                    }
                    lastResult = est
                    let nextT = Double(est.kelvin)
                    if abs(nextT - tEst) < 0.25 { break }
                    tEst = nextT
                }
                if let r = lastResult {
                    return (r.0, r.1)
                }
            } else if let xyz = solveLinear3x3(m1, camNeutral),
                      let est = Spectral.xyzToCCTDuv(xyz) {
                return (est.kelvin, est.duv)
            }
        }

        // 2. Single-matrix RAW path via LibRaw `cam_xyz` (XYZ_D65 -> CameraRGB).
        if let camXYZ = extract3x3(fieldPtr(\.cam_xyz).pointee),
           let xyz = solveLinear3x3(camXYZ, camNeutral),
           let est = Spectral.xyzToCCTDuv(xyz) {
            return (est.kelvin, est.duv)
        }

        // 3. Fallback via LibRaw `rgb_cam * (pre_mul / cam_mul)` -> sRGB -> XYZ.
        let preMulTuple = fieldPtr(\.pre_mul).pointee
        let pmul = (Double(preMulTuple.0), Double(preMulTuple.1), Double(preMulTuple.2))
        if let rgbCam = extract3x3From3x4(fieldPtr(\.rgb_cam).pointee),
           pmul.0 > 1e-6 && pmul.1 > 1e-6 && pmul.2 > 1e-6 {
            let ratio = SIMD3<Double>(
                pmul.0 * camNeutral.x,
                pmul.1 * camNeutral.y,
                pmul.2 * camNeutral.z
            )
            let srgb = mul3x3Vec(rgbCam, ratio)
            let s2x = SpectralTables.srgbToXYZ.map { Double($0) }
            let xyz = mul3x3Vec(s2x, srgb)
            if let est = Spectral.xyzToCCTDuv(xyz) {
                return (est.kelvin, est.duv)
            }
        }
        return (nil, nil)
    }

    private static func exifLightSourceKelvin(_ code: UInt16) -> Double? {
        switch code {
        case 1, 4, 9: return 5500.0   // Daylight / Flash / Fine weather
        case 2: return 4200.0         // Fluorescent
        case 3, 17: return 2856.0     // Tungsten / Standard Light A
        case 10, 21: return 6504.0    // Cloudy / D65
        case 11, 22: return 7504.0    // Shade / D75
        case 18: return 4874.0        // Standard Light B
        case 19: return 6774.0        // Standard Light C
        case 20: return 5503.0        // D55
        case 23: return 5003.0        // D50
        case 24: return 3200.0        // ISO Studio Tungsten
        default: return nil
        }
    }

    private static func analogBalance3(_ ab: (Float, Float, Float, Float)) -> SIMD3<Double> {
        SIMD3<Double>(
            ab.0 > 1e-6 && ab.0.isFinite ? Double(ab.0) : 1.0,
            ab.1 > 1e-6 && ab.1.isFinite ? Double(ab.1) : 1.0,
            ab.2 > 1e-6 && ab.2.isFinite ? Double(ab.2) : 1.0
        )
    }

    private static func extract3x3(_ m: ((Float, Float, Float), (Float, Float, Float), (Float, Float, Float), (Float, Float, Float))) -> [Double]? {
        let out = [
            Double(m.0.0), Double(m.0.1), Double(m.0.2),
            Double(m.1.0), Double(m.1.1), Double(m.1.2),
            Double(m.2.0), Double(m.2.1), Double(m.2.2)
        ]
        guard out.allSatisfy({ $0.isFinite }) else { return nil }
        let norm = out.reduce(0.0) { $0 + abs($1) }
        return norm > 1e-6 ? out : nil
    }

    private static func extract3x3(_ m: ((Float, Float, Float, Float), (Float, Float, Float, Float), (Float, Float, Float, Float), (Float, Float, Float, Float))) -> [Double]? {
        let out = [
            Double(m.0.0), Double(m.0.1), Double(m.0.2),
            Double(m.1.0), Double(m.1.1), Double(m.1.2),
            Double(m.2.0), Double(m.2.1), Double(m.2.2)
        ]
        guard out.allSatisfy({ $0.isFinite }) else { return nil }
        let norm = out.reduce(0.0) { $0 + abs($1) }
        return norm > 1e-6 ? out : nil
    }

    private static func extract3x3From3x4(_ m: ((Float, Float, Float, Float), (Float, Float, Float, Float), (Float, Float, Float, Float))) -> [Double]? {
        let out = [
            Double(m.0.0), Double(m.0.1), Double(m.0.2),
            Double(m.1.0), Double(m.1.1), Double(m.1.2),
            Double(m.2.0), Double(m.2.1), Double(m.2.2)
        ]
        guard out.allSatisfy({ $0.isFinite }) else { return nil }
        let norm = out.reduce(0.0) { $0 + abs($1) }
        return norm > 1e-6 ? out : nil
    }

    private static func composeDNGMatrix(ab: SIMD3<Double>, cc: [Double]?, cm: [Double]) -> [Double] {
        var m = cm
        if let cc, isInvertible3x3(cc) {
            var prod = [Double](repeating: 0.0, count: 9)
            for r in 0..<3 {
                for c in 0..<3 {
                    prod[r * 3 + c] = cc[r * 3 + 0] * cm[0 * 3 + c]
                        + cc[r * 3 + 1] * cm[1 * 3 + c]
                        + cc[r * 3 + 2] * cm[2 * 3 + c]
                }
            }
            m = prod
        }
        for c in 0..<3 {
            m[0 * 3 + c] *= ab.x
            m[1 * 3 + c] *= ab.y
            m[2 * 3 + c] *= ab.z
        }
        return m
    }

    private static func isInvertible3x3(_ m: [Double]) -> Bool {
        let det = m[0] * (m[4] * m[8] - m[5] * m[7])
            - m[1] * (m[3] * m[8] - m[5] * m[6])
            + m[2] * (m[3] * m[7] - m[4] * m[6])
        return det.isFinite && abs(det) > 1e-9
    }

    private static func mul3x3Vec(_ m: [Double], _ v: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3<Double>(
            m[0] * v.x + m[1] * v.y + m[2] * v.z,
            m[3] * v.x + m[4] * v.y + m[5] * v.z,
            m[6] * v.x + m[7] * v.y + m[8] * v.z
        )
    }

    private static func solveLinear3x3(_ m: [Double], _ b: SIMD3<Double>) -> SIMD3<Double>? {
        let det = m[0] * (m[4] * m[8] - m[5] * m[7])
            - m[1] * (m[3] * m[8] - m[5] * m[6])
            + m[2] * (m[3] * m[7] - m[4] * m[6])
        guard det.isFinite && abs(det) > 1e-9 else { return nil }
        let inv = 1.0 / det
        let x = ((m[4] * m[8] - m[5] * m[7]) * b.x + (m[2] * m[7] - m[1] * m[8]) * b.y + (m[1] * m[5] - m[2] * m[4]) * b.z) * inv
        let y = ((m[5] * m[6] - m[3] * m[8]) * b.x + (m[0] * m[8] - m[2] * m[6]) * b.y + (m[2] * m[3] - m[0] * m[5]) * b.z) * inv
        let z = ((m[3] * m[7] - m[4] * m[6]) * b.x + (m[1] * m[6] - m[0] * m[7]) * b.y + (m[0] * m[4] - m[1] * m[3]) * b.z) * inv
        guard x.isFinite && y.isFinite && z.isFinite else { return nil }
        return SIMD3<Double>(x, y, z)
    }

    static func unpackBitmap16(
        width: Int,
        height: Int,
        colors: Int,
        dataSize: Int,
        rawBytes: UnsafeRawPointer,
        colorSpace: WorkingColorSpace,
        scale: Float = 1.0
    ) throws -> LinearImage {
        guard width > 0, height > 0 else {
            throw RawLoaderError.unsupportedFormat("Invalid RAW dimensions \(width)x\(height)")
        }
        guard colors == 1 || colors == 3 else {
            throw RawLoaderError.unsupportedFormat("Unsupported channel count \(colors)")
        }
        let (pixelCount, pixOverflow) = width.multipliedReportingOverflow(by: height)
        guard !pixOverflow, pixelCount > 0 else {
            throw RawLoaderError.unsupportedFormat("RAW dimensions overflow: \(width)x\(height)")
        }
        let (sampleCount, sampleOverflow) = pixelCount.multipliedReportingOverflow(by: colors)
        let (expectedBytes, byteOverflow) = sampleCount.multipliedReportingOverflow(by: MemoryLayout<UInt16>.stride)
        let (rgbaCount, rgbaOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        guard !sampleOverflow, !byteOverflow, !rgbaOverflow else {
            throw RawLoaderError.unsupportedFormat("RAW buffer byte count overflow for \(width)x\(height)x\(colors)")
        }
        guard dataSize >= expectedBytes else {
            throw RawLoaderError.unsupportedFormat(
                "Decoded RAW buffer size \(dataSize) smaller than expected \(expectedBytes) bytes"
            )
        }

        let srcU16 = rawBytes.bindMemory(to: UInt16.self, capacity: sampleCount)
        let sampleScale: Float = (1.0 / 65535.0) * (scale.isFinite && scale > 0 ? scale : 1.0)
        // Every element is written below, so skip the zero/one fill of a 194-678 MB buffer.
        let rgba = [Float](unsafeUninitializedCapacity: rgbaCount) { dst, initializedCount in
            if colors == 1 {
                for i in 0..<pixelCount {
                    let v = Float(srcU16[i]) * sampleScale
                    let d = i * 4
                    dst[d] = v
                    dst[d + 1] = v
                    dst[d + 2] = v
                    dst[d + 3] = 1.0
                }
            } else {
                for i in 0..<pixelCount {
                    let s = i * 3
                    let d = i * 4
                    dst[d] = Float(srcU16[s]) * sampleScale
                    dst[d + 1] = Float(srcU16[s + 1]) * sampleScale
                    dst[d + 2] = Float(srcU16[s + 2]) * sampleScale
                    dst[d + 3] = 1.0
                }
            }
            initializedCount = rgbaCount
        }

        return LinearImage(
            width: width,
            height: height,
            colorSpace: colorSpace,
            pixels: rgba,
            metadata: RawImageMetadata(peakLinearValue: scale)
        )
    }

    /// Generates a synthetic linear HDR calibration chart (exposure ramp, color patches, and +6 EV specular lights)
    /// for testing spectral curves, halation, and crystal grain without needing a RAW file.
    public static func makeSyntheticChart(
        width: Int = 1200,
        height: Int = 800,
        colorSpace: WorkingColorSpace = .linearDisplayP3
    ) -> LinearImage {
        precondition(width > 0 && height > 0, "Synthetic chart dimensions must be positive")
        var pixels = [Float](repeating: 0.0, count: width * height * 4)

        let swatches: [(Float, Float, Float)] = [
            (0.60, 0.08, 0.06), // deep red
            (0.10, 0.50, 0.14), // foliage green
            (0.06, 0.16, 0.65), // cobalt blue
            (0.75, 0.58, 0.10), // tungsten gold
            (0.08, 0.55, 0.62), // cyan neon
            (0.68, 0.12, 0.48), // magenta neon
            (0.45, 0.28, 0.20), // skin midtone
            (0.18, 0.18, 0.18)  // 18% middle gray
        ]

        let rampHeight = height / 4
        let patchBottom = height / 2

        // Specular HDR lamps in the lower half (dark night scene + bright sources for halation testing).
        let lights: [(cx: Float, cy: Float, r: Float, color: (Float, Float, Float))] = [
            (Float(width) * 0.25, Float(height) * 0.75, Float(min(width, height)) * 0.035, (24.0, 16.0, 8.0)),
            (Float(width) * 0.50, Float(height) * 0.75, Float(min(width, height)) * 0.040, (32.0, 32.0, 32.0)),
            (Float(width) * 0.75, Float(height) * 0.75, Float(min(width, height)) * 0.030, (28.0, 5.0, 14.0))
        ]

        for y in 0..<height {
            for x in 0..<width {
                var r: Float = 0.004
                var g: Float = 0.005
                var b: Float = 0.008

                if y < rampHeight {
                    // 10-stop logarithmic gray ramp: -6 EV to +4 EV relative to 0.18 middle gray.
                    let t = Float(x) / Float(max(width - 1, 1))
                    let stops = -6.0 + t * 10.0
                    let v = 0.18 * powf(2.0, stops)
                    r = v; g = v; b = v
                } else if y < patchBottom {
                    let idx = min((x * swatches.count) / width, swatches.count - 1)
                    let s = swatches[idx]
                    r = s.0; g = s.1; b = s.2
                } else {
                    let fx = Float(x)
                    let fy = Float(y)
                    for light in lights {
                        let dx = fx - light.cx
                        let dy = fy - light.cy
                        let dist2 = dx * dx + dy * dy
                        if dist2 <= light.r * light.r {
                            r += light.color.0
                            g += light.color.1
                            b += light.color.2
                        }
                    }
                }

                let idx = (y * width + x) * 4
                pixels[idx] = r
                pixels[idx + 1] = g
                pixels[idx + 2] = b
                pixels[idx + 3] = 1.0
            }
        }

        return LinearImage(width: width, height: height, colorSpace: colorSpace, pixels: pixels)
    }

    private static func check(_ code: Int32, stage: String) throws {
        guard code == 0 else {
            throw RawLoaderError.libRawError(
                stage: stage,
                code: code,
                message: String(cString: libraw_strerror(code))
            )
        }
    }
}

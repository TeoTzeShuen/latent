import CLibRaw
import Foundation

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
    /// Decodes a camera RAW file into a strictly linear scene-referred float32 RGBA image.
    public static func load(
        url: URL,
        colorSpace: WorkingColorSpace = .linearDisplayP3,
        useCameraWB: Bool = true
    ) throws -> LinearImage {
        guard let lr = libraw_init(0) else {
            throw RawLoaderError.initFailed
        }
        defer { libraw_close(lr) }

        // Configure strictly linear, unclipped-style 16-bit scene-referred extraction.
        libraw_set_output_bps(lr, 16)
        libraw_set_gamma(lr, 0, 1.0)
        libraw_set_gamma(lr, 1, 1.0)
        libraw_set_no_auto_bright(lr, 1)
        libraw_set_output_color(lr, colorSpace.libRawOutputColor)
        libraw_set_highlight(lr, 0)
        lr.pointee.params.use_camera_wb = useCameraWB ? 1 : 0
        lr.pointee.params.use_auto_wb = useCameraWB ? 0 : 1
        lr.pointee.params.user_qual = 3 // AHD demosaicing

        try check(libraw_open_file(lr, url.path), stage: "open_file")
        try check(libraw_unpack(lr), stage: "unpack")
        try check(libraw_dcraw_process(lr), stage: "dcraw_process")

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
        return try unpackBitmap16(
            width: Int(header.width),
            height: Int(header.height),
            colors: colors,
            dataSize: Int(header.data_size),
            rawBytes: rawBytes,
            colorSpace: colorSpace
        )
    }

    static func unpackBitmap16(
        width: Int,
        height: Int,
        colors: Int,
        dataSize: Int,
        rawBytes: UnsafeRawPointer,
        colorSpace: WorkingColorSpace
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
        let inv65535: Float = 1.0 / 65535.0
        // Every element is written below, so skip the zero/one fill of a 194-678 MB buffer.
        let rgba = [Float](unsafeUninitializedCapacity: rgbaCount) { dst, initializedCount in
            if colors == 1 {
                for i in 0..<pixelCount {
                    let v = Float(srcU16[i]) * inv65535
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
                    dst[d] = Float(srcU16[s]) * inv65535
                    dst[d + 1] = Float(srcU16[s + 1]) * inv65535
                    dst[d + 2] = Float(srcU16[s + 2]) * inv65535
                    dst[d + 3] = 1.0
                }
            }
            initializedCount = rgbaCount
        }

        return LinearImage(width: width, height: height, colorSpace: colorSpace, pixels: rgba)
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

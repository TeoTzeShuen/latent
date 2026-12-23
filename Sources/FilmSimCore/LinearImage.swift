import CoreGraphics
import Foundation

public enum WorkingColorSpace: String, Codable, Sendable, CaseIterable {
    case linearSRGB = "srgb"
    case linearDisplayP3 = "p3"
    case linearRec2020 = "rec2020"

    /// LibRaw `output_color` code for linear RGB extraction.
    public var libRawOutputColor: Int32 {
        switch self {
        case .linearSRGB: return 1
        case .linearDisplayP3: return 7
        case .linearRec2020: return 8
        }
    }

    public var linearCGColorSpace: CGColorSpace {
        let name: CFString
        switch self {
        case .linearSRGB:
            name = CGColorSpace.extendedLinearSRGB
        case .linearDisplayP3:
            name = CGColorSpace.extendedLinearDisplayP3
        case .linearRec2020:
            name = CGColorSpace.extendedLinearITUR_2020
        }
        return CGColorSpace(name: name)!
    }

    public var displayEncodedCGColorSpace: CGColorSpace {
        let name: CFString
        switch self {
        case .linearSRGB:
            name = CGColorSpace.sRGB
        case .linearDisplayP3:
            name = CGColorSpace.displayP3
        case .linearRec2020:
            // Not `itur_2020`: macOS decodes that one with a plain gamma of about 2.4, not with the BT.2020 camera curve.
            name = CGColorSpace.itur_2020_sRGBGamma
        }
        return CGColorSpace(name: name)!
    }
}

/// Controls how `RawLoader` handles white balance when decoding a camera RAW file.
public enum RawDecodeMode: String, Codable, Sendable, CaseIterable {
    /// Applies the camera's as-shot white balance multipliers (neutralizes ambient scene light).
    case cameraWB = "camera"
    /// Applies LibRaw's gray-world auto white balance.
    case autoWB = "auto"
    /// Uses daylight calibration multipliers (`pre_mul`) without camera/auto neutralization,
    /// preserving the physical ambient light color so the virtual film stock responds authentically.
    case physicalAmbient = "ambient"

    public var displayName: String {
        switch self {
        case .cameraWB: return "Camera WB"
        case .autoWB: return "Auto WB"
        case .physicalAmbient: return "Physical Ambient"
        }
    }
}

/// Controls LibRaw highlight recovery / unclipped headroom above sensor white (1.0).
public enum RawHighlightMode: String, Codable, Sendable, CaseIterable {
    /// LibRaw `highlight = 0`: hard-clips saturated highlights at 1.0.
    case clip = "clip"
    /// LibRaw `highlight = 1`: leaves unclipped channels unclipped, rescaled by applied WB ratio (>1.0 headroom).
    case unclip = "unclip"
    /// LibRaw `highlight = 2`: smooth highlight blend with WB-normalized >1.0 linear headroom.
    case blend = "blend"
    /// LibRaw `highlight = 5`: full chromatic highlight reconstruction with WB-normalized >1.0 linear headroom.
    case reconstruct = "reconstruct"
    /// Pure-Metal GPU Bayer opposed-color / guided-Laplacian highlight reconstruction (+1.0..2.5 EV headroom).
    case gpuBayer = "gpu-bayer"

    public var libRawCode: Int32 {
        switch self {
        case .clip: return 0
        case .unclip: return 1
        case .blend: return 2
        case .reconstruct, .gpuBayer: return 5
        }
    }

    public var displayName: String {
        switch self {
        case .clip: return "Clip (1.0)"
        case .unclip: return "Unclip"
        case .blend: return "Blend HDR"
        case .reconstruct: return "Reconstruct"
        case .gpuBayer: return "GPU Bayer HDR"
        }
    }
}

/// Camera optical, exposure, and white-balance metadata extracted during RAW / HDR decode.
public struct RawImageMetadata: Codable, Sendable, Equatable {
    public var decodeMode: RawDecodeMode
    public var highlightMode: RawHighlightMode
    /// True when decoded from a floating-point HDR source (OpenEXR, 32-bit float TIFF, or FP-DNG) without [0,1] clamping.
    public var isFloatHDRSource: Bool
    /// Peak scene-linear channel value present in the decoded image (e.g. >1.0 for HDR / unclipped RAW).
    public var peakLinearValue: Float?
    /// Camera as-shot scene correlated color temperature in Kelvin (from DNG ColorMatrix / cam_xyz / cam_mul).
    public var asShotKelvin: Float?
    /// Camera as-shot CIE 1960 Δuv tint distance from the Planckian locus (+ greenish, - magenta).
    public var asShotDuv: Float?
    public var shutterSeconds: Float?
    public var iso: Float?
    public var aperture: Float?
    public var focalLengthMm: Float?
    /// EXIF 35 mm equivalent of `focalLengthMm`; nil when the file has none.
    public var focalLengthIn35mm: Float?
    public var cameraMake: String?
    public var cameraModel: String?
    /// Output size a full-resolution decode of this file would produce. Set only when a half-size decode
    /// (`RawLoader.load(halfSize: true)`) actually took effect, so callers can still report the true size; nil otherwise.
    public var fullWidth: Int?
    public var fullHeight: Int?

    public init(
        decodeMode: RawDecodeMode = .cameraWB,
        highlightMode: RawHighlightMode = .clip,
        isFloatHDRSource: Bool = false,
        peakLinearValue: Float? = nil,
        asShotKelvin: Float? = nil,
        asShotDuv: Float? = nil,
        shutterSeconds: Float? = nil,
        iso: Float? = nil,
        aperture: Float? = nil,
        focalLengthMm: Float? = nil,
        focalLengthIn35mm: Float? = nil,
        cameraMake: String? = nil,
        cameraModel: String? = nil,
        fullWidth: Int? = nil,
        fullHeight: Int? = nil
    ) {
        self.decodeMode = decodeMode
        self.highlightMode = highlightMode
        self.isFloatHDRSource = isFloatHDRSource
        self.peakLinearValue = peakLinearValue
        self.asShotKelvin = asShotKelvin
        self.asShotDuv = asShotDuv
        self.shutterSeconds = shutterSeconds
        self.iso = iso
        self.aperture = aperture
        self.focalLengthMm = focalLengthMm
        self.focalLengthIn35mm = focalLengthIn35mm
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.fullWidth = fullWidth
        self.fullHeight = fullHeight
    }
}

/// Scene-linear 32-bit float RGBA image buffer (4 floats per pixel, alpha = 1.0).
public struct LinearImage: Sendable {
    public let width: Int
    public let height: Int
    public let colorSpace: WorkingColorSpace
    public var pixels: [Float]
    public var metadata: RawImageMetadata

    public init(
        width: Int,
        height: Int,
        colorSpace: WorkingColorSpace = .linearDisplayP3,
        pixels: [Float],
        metadata: RawImageMetadata = RawImageMetadata()
    ) {
        precondition(width > 0 && height > 0, "Image dimensions must be positive")
        precondition(pixels.count == width * height * 4, "Expected width * height * 4 RGBA float values")
        self.width = width
        self.height = height
        self.colorSpace = colorSpace
        self.pixels = pixels
        self.metadata = metadata
    }

    public var pixelCount: Int { width * height }

    /// Exact separable linear area-box downsampler for fast interactive darkroom previews.
    /// Returns `self` unchanged if the image already fits within `maxLongEdge`.
    public func downsampled(maxLongEdge: Int) -> LinearImage {
        let longEdge = max(width, height)
        guard maxLongEdge > 0, longEdge > maxLongEdge else {
            return self
        }

        let scale = Double(maxLongEdge) / Double(longEdge)
        let dstW = max(1, Int((Double(width) * scale).rounded()))
        let dstH = max(1, Int((Double(height) * scale).rounded()))

        // Pass 1: Horizontal area-box resample (width x height -> dstW x height).
        // Rows are independent, so each row is resampled in parallel and read sequentially.
        var horiz = [Float](repeating: 0.0, count: dstW * height * 4)
        let xRatio = Double(width) / Double(dstW)
        pixels.withUnsafeBufferPointer { srcBuf in
            horiz.withUnsafeMutableBufferPointer { midBuf in
                // Rows write disjoint ranges of `mid`, so sharing the raw pointers across tasks is race-free.
                nonisolated(unsafe) let src = srcBuf.baseAddress!
                nonisolated(unsafe) let mid = midBuf.baseAddress!
                DispatchQueue.concurrentPerform(iterations: height) { y in
                    let rowBase = y * width * 4
                    for dx in 0..<dstW {
                        let fx0 = Double(dx) * xRatio
                        let fx1 = min(Double(width), Double(dx + 1) * xRatio)
                        let ix0 = Int(floor(fx0))
                        let ix1 = min(width - 1, Int(ceil(fx1)) - 1)
                        let invSpan = Float(1.0 / max(fx1 - fx0, 1e-9))

                        var r: Float = 0, g: Float = 0, b: Float = 0
                        for sx in ix0...ix1 {
                            let overlap = Float(min(Double(sx + 1), fx1) - max(Double(sx), fx0))
                            let idx = rowBase + sx * 4
                            r += src[idx] * overlap
                            g += src[idx + 1] * overlap
                            b += src[idx + 2] * overlap
                        }
                        let outIdx = (y * dstW + dx) * 4
                        mid[outIdx] = r * invSpan
                        mid[outIdx + 1] = g * invSpan
                        mid[outIdx + 2] = b * invSpan
                        mid[outIdx + 3] = 1.0
                    }
                }
            }
        }

        // Pass 2: Vertical area-box resample (dstW x height -> dstW x dstH), one output row per iteration.
        var outPixels = [Float](repeating: 0.0, count: dstW * dstH * 4)
        let yRatio = Double(height) / Double(dstH)
        horiz.withUnsafeBufferPointer { midBuf in
            outPixels.withUnsafeMutableBufferPointer { dstBuf in
                nonisolated(unsafe) let mid = midBuf.baseAddress!
                nonisolated(unsafe) let dst = dstBuf.baseAddress!
                DispatchQueue.concurrentPerform(iterations: dstH) { dy in
                    let fy0 = Double(dy) * yRatio
                    let fy1 = min(Double(height), Double(dy + 1) * yRatio)
                    let iy0 = Int(floor(fy0))
                    let iy1 = min(height - 1, Int(ceil(fy1)) - 1)
                    let invSpan = Float(1.0 / max(fy1 - fy0, 1e-9))
                    let dstRow = dy * dstW * 4

                    for sy in iy0...iy1 {
                        let overlap = Float(min(Double(sy + 1), fy1) - max(Double(sy), fy0)) * invSpan
                        let midRow = sy * dstW * 4
                        for dx in 0..<dstW {
                            let dIdx = dstRow + dx * 4
                            let mIdx = midRow + dx * 4
                            dst[dIdx] += mid[mIdx] * overlap
                            dst[dIdx + 1] += mid[mIdx + 1] * overlap
                            dst[dIdx + 2] += mid[mIdx + 2] * overlap
                        }
                    }
                    for dx in 0..<dstW {
                        dst[dstRow + dx * 4 + 3] = 1.0
                    }
                }
            }
        }

        return LinearImage(width: dstW, height: dstH, colorSpace: colorSpace, pixels: outPixels, metadata: metadata)
    }
}

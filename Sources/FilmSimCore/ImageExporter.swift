import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ExportFormat: String, Sendable, CaseIterable {
    case tiff16
    case tiff32
    case png16

    public var utType: UTType {
        switch self {
        case .tiff16, .tiff32: return .tiff
        case .png16: return .png
        }
    }
}

public enum ImageExporterError: Error, LocalizedError {
    case cannotCreateImage
    case cannotCreateDestination(URL)
    case finalizeFailed(URL)

    public var errorDescription: String? {
        switch self {
        case .cannotCreateImage:
            return "Failed to construct CGImage from pixel buffer"
        case let .cannotCreateDestination(url):
            return "Failed to create ImageIO destination at \(url.path)"
        case let .finalizeFailed(url):
            return "Failed to write image file to \(url.path)"
        }
    }
}

public enum ImageExporter {
    /// Exports a `LinearImage` to 16-bit display-encoded TIFF/PNG or 32-bit float linear TIFF.
    public static func export(_ image: LinearImage, to url: URL, format: ExportFormat = .tiff16) throws {
        let dir = url.deletingLastPathComponent()
        if !dir.path.isEmpty {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let cgImage: CGImage
        switch format {
        case .tiff32:
            cgImage = try makeFloat32CGImage(image)
        case .tiff16, .png16:
            cgImage = try makeUInt16DisplayCGImage(image)
        }

        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL,
            format.utType.identifier as CFString,
            1,
            nil
        ) else {
            throw ImageExporterError.cannotCreateDestination(url)
        }

        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw ImageExporterError.finalizeFailed(url)
        }
    }

    private static func makeFloat32CGImage(_ image: LinearImage) throws -> CGImage {
        let bytesPerRow = image.width * 4 * MemoryLayout<Float>.size
        let data = image.pixels.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let provider = CGDataProvider(data: data as CFData) else {
            throw ImageExporterError.cannotCreateImage
        }

        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.noneSkipLast.rawValue |
            CGBitmapInfo.floatComponents.rawValue |
            CGBitmapInfo.byteOrder32Little.rawValue
        )

        guard let cg = CGImage(
            width: image.width,
            height: image.height,
            bitsPerComponent: 32,
            bitsPerPixel: 128,
            bytesPerRow: bytesPerRow,
            space: image.colorSpace.linearCGColorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else {
            throw ImageExporterError.cannotCreateImage
        }
        return cg
    }

    private static func makeUInt16DisplayCGImage(_ image: LinearImage) throws -> CGImage {
        let width = image.width
        let useRec2020OETF = (image.colorSpace == .linearRec2020)
        let bytesPerRow = width * 4 * MemoryLayout<UInt16>.size
        // Encode straight into the buffer handed to CoreGraphics (no intermediate [UInt16] copy), one row per task.
        var data = Data(count: bytesPerRow * image.height)
        data.withUnsafeMutableBytes { raw in
            image.pixels.withUnsafeBufferPointer { srcBuf in
                // Rows write disjoint ranges of `dst`, so sharing the raw pointers across tasks is race-free.
                nonisolated(unsafe) let dst = raw.bindMemory(to: UInt16.self).baseAddress!
                nonisolated(unsafe) let src = srcBuf.baseAddress!
                DispatchQueue.concurrentPerform(iterations: image.height) { y in
                    let rowStart = y * width * 4
                    for base in stride(from: rowStart, to: rowStart + width * 4, by: 4) {
                        if useRec2020OETF {
                            dst[base] = toUInt16(bt2020OETF(src[base]))
                            dst[base + 1] = toUInt16(bt2020OETF(src[base + 1]))
                            dst[base + 2] = toUInt16(bt2020OETF(src[base + 2]))
                        } else {
                            dst[base] = toUInt16(srgbOETF(src[base]))
                            dst[base + 1] = toUInt16(srgbOETF(src[base + 1]))
                            dst[base + 2] = toUInt16(srgbOETF(src[base + 2]))
                        }
                        dst[base + 3] = 65535
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: data as CFData) else {
            throw ImageExporterError.cannotCreateImage
        }

        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.noneSkipLast.rawValue |
            CGBitmapInfo.byteOrder16Little.rawValue
        )

        guard let cg = CGImage(
            width: image.width,
            height: image.height,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: bytesPerRow,
            space: image.colorSpace.displayEncodedCGColorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else {
            throw ImageExporterError.cannotCreateImage
        }
        return cg
    }

    @inline(__always)
    private static func clamp01(_ linear: Float) -> Float {
        guard !linear.isNaN else { return 0.0 }
        if linear <= 0.0 { return 0.0 }
        if linear >= 1.0 { return 1.0 }
        return linear
    }

    @inline(__always)
    static func srgbOETF(_ linear: Float) -> Float {
        let x = clamp01(linear)
        if x <= 0.0031308 {
            return 12.92 * x
        }
        return 1.055 * powf(x, 1.0 / 2.4) - 0.055
    }

    /// Exact ITU-R BT.2020 high-precision OETF.
    @inline(__always)
    static func bt2020OETF(_ linear: Float) -> Float {
        let x = clamp01(linear)
        let beta: Float = 0.018053968510807
        if x < beta {
            return 4.5 * x
        }
        let alpha: Float = 1.09929682680944
        return alpha * powf(x, 0.45) - (alpha - 1.0)
    }

    @inline(__always)
    private static func toUInt16(_ v: Float) -> UInt16 {
        guard v.isFinite else {
            return (v.isInfinite && v > 0) ? 65535 : 0
        }
        let scaled = (v * 65535.0).rounded()
        if scaled <= 0.0 { return 0 }
        if scaled >= 65535.0 { return 65535 }
        return UInt16(scaled)
    }
}

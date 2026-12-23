import CoreGraphics
import Foundation
import ImageIO
import simd
import UniformTypeIdentifiers

public enum ExportFormat: String, Codable, Sendable, CaseIterable {
    case tiff16
    case tiff32
    case png16
    case jpeg

    public var utType: UTType {
        switch self {
        case .tiff16, .tiff32: return .tiff
        case .png16: return .png
        case .jpeg: return .jpeg
        }
    }

    /// "tiff", "png" or "jpeg": the endings the save dialog of macOS puts there by itself, so all exports are named alike.
    public var fileExtension: String { utType.preferredFilenameExtension! }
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
    /// Exports in the image's own colour space and size, without capture details: 32-bit TIFF as linear float, the others display-encoded.
    public static func export(_ image: LinearImage, to url: URL, format: ExportFormat = .tiff16) throws {
        try write(image, to: url, format: format, colorSpace: image.colorSpace, quality: ExportSettings().quality, properties: [:])
    }

    /// Exports with the user's settings: scaled down, converted to the chosen colour space, and with the capture details of the original.
    public static func export(_ image: LinearImage, to url: URL, settings: ExportSettings, details: CaptureDetails?) throws {
        try write(
            settings.limitsSize ? image.downsampled(maxLongEdge: max(settings.longEdge, 1)) : image,
            to: url,
            format: settings.format,
            colorSpace: settings.colorSpace,
            quality: settings.quality,
            properties: details?.imageProperties(includeLocation: settings.includeLocation) ?? [:]
        )
    }

    private static func write(
        _ image: LinearImage, to url: URL, format: ExportFormat, colorSpace: WorkingColorSpace, quality: Int, properties: [CFString: Any]
    ) throws {
        let dir = url.deletingLastPathComponent()
        if !dir.path.isEmpty {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        var properties = properties
        let cgImage: CGImage
        switch format {
        case .tiff32:
            cgImage = try makeCGImage(
                image, in: colorSpace, cgSpace: colorSpace.linearCGColorSpace,
                layout: [.floatComponents, .byteOrder32Little], opaque: Float(1)
            ) { $0 }
        case .tiff16, .png16:
            cgImage = try makeCGImage(
                image, in: colorSpace, cgSpace: colorSpace.displayEncodedCGColorSpace, layout: .byteOrder16Little, opaque: UInt16.max
            ) { toInteger(srgbOETF($0)) }
        case .jpeg:
            cgImage = try makeCGImage(
                image, in: colorSpace, cgSpace: colorSpace.displayEncodedCGColorSpace, layout: [], opaque: UInt8.max
            ) { toInteger(srgbOETF($0)) }
            properties[kCGImageDestinationLossyCompressionQuality] = Double(min(max(quality, 0), 100)) / 100
        }

        // On a full disk ImageIO reports success for a PNG or JPEG whose last megabyte is missing (seen on ExFAT), so it only encodes
        // those and the file is written here. For TIFF, which would need up to 0.5 GB of memory more this way, it reports the error.
        let type = format.utType.identifier as CFString
        // As large as the uncompressed picture, of which only what is used takes memory: macOS never gets back the pieces that a growing
        // buffer leaves behind, about the size of the file each time. A `CGDataConsumer` has such a buffer inside.
        let encoded = format.utType == .tiff ? nil : NSMutableData(capacity: cgImage.bytesPerRow * cgImage.height + 1_000_000)
        errno = 0
        guard let dest = encoded.map({ CGImageDestinationCreateWithData($0, type, 1, nil) })
            ?? CGImageDestinationCreateWithURL(url as CFURL, type, 1, nil) else {
            throw diskFullError() ?? ImageExporterError.cannotCreateDestination(url)
        }

        CGImageDestinationAddImage(dest, cgImage, properties as CFDictionary)
        errno = 0
        guard CGImageDestinationFinalize(dest) else {
            throw diskFullError() ?? ImageExporterError.finalizeFailed(url)
        }
        try encoded?.write(to: url, options: .atomic)
        // Some disks, such as network ones, only now say that they couldn't take it all.
        do {
            let file = try FileHandle(forUpdating: url)
            defer { try? file.close() }
            try sync(file.fileDescriptor)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Some network and FUSE disks can't do it and say so with one of the first two errors, although the file is complete.
    static func sync(_ descriptor: Int32) throws {
        while fsync(descriptor) != 0 {
            switch errno {
            case ENOTSUP, EINVAL: return
            case EINTR: continue
            default: throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    /// ImageIO only says that it failed, but leaves the reason in `errno`.
    private static func diskFullError() -> POSIXError? {
        errno == ENOSPC || errno == EDQUOT ? POSIXError(POSIXErrorCode(rawValue: errno)!) : nil
    }

    /// Row-major matrix between two linear spaces; nil when they are the same, so that the pixels stay as they are.
    private static func matrix(from source: WorkingColorSpace, to target: WorkingColorSpace) -> simd_float3x3? {
        guard source != target else { return nil }
        let sourceToXYZ = Spectral.matMul3(SpectralTables.p3ToXYZ, Spectral.workingToDisplayP3Matrix(source))
        let m = Spectral.matMul3(Spectral.xyzToWorkingMatrix(target), sourceToXYZ)
        return simd_float3x3(rows: [SIMD3(m[0], m[1], m[2]), SIMD3(m[3], m[4], m[5]), SIMD3(m[6], m[7], m[8])])
    }

    /// Converts and encodes straight into the buffer handed to CoreGraphics, one row per task: a second `LinearImage` of 42 MP would take 0.7 GB.
    private static func makeCGImage<Sample: BitwiseCopyable & Sendable>(
        _ image: LinearImage, in colorSpace: WorkingColorSpace, cgSpace: CGColorSpace, layout: CGBitmapInfo, opaque: Sample,
        encode: @Sendable (Float) -> Sample
    ) throws -> CGImage {
        let width = image.width
        let sampleSize = MemoryLayout<Sample>.size
        let bytesPerRow = width * 4 * sampleSize
        let conversion = matrix(from: image.colorSpace, to: colorSpace)
        var data = Data(count: bytesPerRow * image.height)
        data.withUnsafeMutableBytes { raw in
            image.pixels.withUnsafeBufferPointer { srcBuf in
                // Rows write disjoint ranges of `dst`, so sharing the raw pointers across tasks is race-free.
                nonisolated(unsafe) let dst = raw.bindMemory(to: Sample.self).baseAddress!
                nonisolated(unsafe) let src = srcBuf.baseAddress!
                DispatchQueue.concurrentPerform(iterations: image.height) { y in
                    let rowStart = y * width * 4
                    for base in stride(from: rowStart, to: rowStart + width * 4, by: 4) {
                        var rgb = SIMD3(src[base], src[base + 1], src[base + 2])
                        if let conversion { rgb = conversion * rgb }
                        dst[base] = encode(rgb.x)
                        dst[base + 1] = encode(rgb.y)
                        dst[base + 2] = encode(rgb.z)
                        dst[base + 3] = opaque
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: data as CFData), let cg = CGImage(
            width: width,
            height: image.height,
            bitsPerComponent: sampleSize * 8,
            bitsPerPixel: sampleSize * 32,
            bytesPerRow: bytesPerRow,
            space: cgSpace,
            bitmapInfo: layout.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)),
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

    /// 0...1 (what `srgbOETF` gives) to the full range of the integer.
    @inline(__always)
    private static func toInteger<T: FixedWidthInteger>(_ v: Float) -> T {
        T((v * Float(T.max)).rounded())
    }
}

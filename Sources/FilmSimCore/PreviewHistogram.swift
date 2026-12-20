import CoreImage
import Foundation
import Metal

/// RGB + luma histogram of what the viewport shows, in display-encoded (gamma) Display P3, each channel scaled to 0…1.
public struct PreviewHistogram: Sendable, Equatable {
    public var red: [Float]
    public var green: [Float]
    public var blue: [Float]
    public var luma: [Float]

    public init(red: [Float], green: [Float], blue: [Float], luma: [Float]) {
        self.red = red
        self.green = green
        self.blue = blue
        self.luma = luma
    }

    /// Downscales a display texture (linear values in `linearColorSpace`) on the GPU to about `maxLongEdge` pixels,
    /// renders it as 8-bit Display P3 and bins it. Values above 1.0 land in the last bin.
    public static func compute(
        from texture: MTLTexture,
        linearColorSpace: CGColorSpace,
        bins: Int = 128,
        maxLongEdge: Int = 256,
        context: CIContext
    ) throws -> PreviewHistogram {
        guard var image = CIImage(mtlTexture: texture, options: [.colorSpace: linearColorSpace]) else {
            throw PreviewThumbnailError.textureUnreadable
        }
        let extent = image.extent
        let longEdge = max(extent.width, extent.height)
        if longEdge > CGFloat(maxLongEdge) {
            let scale = CGFloat(maxLongEdge) / longEdge
            image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let rect = image.extent.integral
        let width = Int(rect.width), height = Int(rect.height)
        guard width > 0, height > 0, let p3 = CGColorSpace(name: CGColorSpace.displayP3) else {
            throw PreviewThumbnailError.encodingFailed
        }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        context.render(image, toBitmap: &pixels, rowBytes: width * 4, bounds: rect, format: .RGBA8, colorSpace: p3)
        return bin(rgba8: pixels, bins: bins)
    }

    /// Bins interleaved RGBA8 pixels. Each channel is scaled by its largest bin, ignoring the two end bins so clipped
    /// shadows or highlights don't flatten the rest of the curve (they are clamped to 1).
    public static func bin(rgba8 pixels: [UInt8], bins: Int) -> PreviewHistogram {
        precondition(bins > 2 && bins <= 256)
        var r = [Float](repeating: 0, count: bins)
        var g = r, b = r, l = r
        let scale = Float(bins) / 256.0
        var i = 0
        while i + 3 < pixels.count {
            let pr = pixels[i], pg = pixels[i + 1], pb = pixels[i + 2]
            r[Int(Float(pr) * scale)] += 1
            g[Int(Float(pg) * scale)] += 1
            b[Int(Float(pb) * scale)] += 1
            // Rec. 709 weights on the encoded values (a display histogram, not a colorimetric one).
            let y = 0.2126 * Float(pr) + 0.7152 * Float(pg) + 0.0722 * Float(pb)
            l[min(bins - 1, Int(y * scale))] += 1
            i += 4
        }
        func normalized(_ h: [Float]) -> [Float] {
            let peak = h[1..<(bins - 1)].max() ?? 0
            guard peak > 0 else { return h.map { $0 > 0 ? 1 : 0 } }
            return h.map { min($0 / peak, 1) }
        }
        return PreviewHistogram(red: normalized(r), green: normalized(g), blue: normalized(b), luma: normalized(l))
    }
}

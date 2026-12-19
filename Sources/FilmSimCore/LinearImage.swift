import CoreGraphics
import Foundation

public enum WorkingColorSpace: String, Sendable, CaseIterable {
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
            name = CGColorSpace.itur_2020
        }
        return CGColorSpace(name: name)!
    }
}

/// Scene-linear 32-bit float RGBA image buffer (4 floats per pixel, alpha = 1.0).
public struct LinearImage: Sendable {
    public let width: Int
    public let height: Int
    public let colorSpace: WorkingColorSpace
    public var pixels: [Float]

    public init(width: Int, height: Int, colorSpace: WorkingColorSpace = .linearDisplayP3, pixels: [Float]) {
        precondition(width > 0 && height > 0, "Image dimensions must be positive")
        precondition(pixels.count == width * height * 4, "Expected width * height * 4 RGBA float values")
        self.width = width
        self.height = height
        self.colorSpace = colorSpace
        self.pixels = pixels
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

        return LinearImage(width: dstW, height: dstH, colorSpace: colorSpace, pixels: outPixels)
    }
}

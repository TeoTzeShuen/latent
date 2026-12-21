import CoreImage
import CoreGraphics
import Foundation
import Metal

public enum PreviewThumbnailError: Error {
    case textureUnreadable
    case encodingFailed
}

public enum PreviewThumbnail {
    public static let defaultMaxLongEdge = 640

    /// Downscales a display texture (linear values in `linearColorSpace`, e.g. `.rgba16Float`, any storage mode) to fit
    /// `maxLongEdge` (aspect preserved, never upscaled), after an optional exposure gain, and encodes a Display P3 JPEG (quality 0.8).
    public static func jpegData(
        from texture: MTLTexture,
        linearColorSpace: CGColorSpace,
        maxLongEdge: Int = defaultMaxLongEdge,
        exposureEV: Float = 0,
        context: CIContext
    ) throws -> Data {
        guard var image = CIImage(mtlTexture: texture, options: [.colorSpace: linearColorSpace]) else {
            throw PreviewThumbnailError.textureUnreadable
        }
        // CIImage treats Metal textures as bottom-left origin, so texture row 0 would land at the bottom.
        // Flip vertically within the image extent so row 0 is the top of the JPEG.
        let extent = image.extent
        image = image.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -extent.height))

        if exposureEV != 0 { image = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposureEV]) }

        let longEdge = max(extent.width, extent.height)
        if maxLongEdge > 0, longEdge > CGFloat(maxLongEdge) {
            let scale = CGFloat(maxLongEdge) / longEdge
            let filter = CIFilter(name: "CILanczosScaleTransform")
            filter?.setValue(image, forKey: kCIInputImageKey)
            filter?.setValue(scale, forKey: kCIInputScaleKey)
            filter?.setValue(1.0, forKey: kCIInputAspectRatioKey)
            guard let scaled = filter?.outputImage else { throw PreviewThumbnailError.encodingFailed }
            image = scaled
        }

        guard let p3 = CGColorSpace(name: CGColorSpace.displayP3),
              let data = context.jpegRepresentation(
                of: image,
                colorSpace: p3,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8]
              )
        else {
            throw PreviewThumbnailError.encodingFailed
        }
        return data
    }
}

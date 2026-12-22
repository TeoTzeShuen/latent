import CoreImage
import Foundation
import ImageIO
import Testing
@testable import FilmSimCore

private func makeHalfBrightImage(width: Int, height: Int) -> LinearImage {
    var px = [Float](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        let v: Float = y < height / 2 ? 0.8 : 0.02
        for x in 0..<width {
            let i = (y * width + x) * 4
            px[i] = v
            px[i + 1] = v
            px[i + 2] = v
            px[i + 3] = 1
        }
    }
    return LinearImage(width: width, height: height, colorSpace: .linearDisplayP3, pixels: px)
}

private func thumbnailJPEG(width: Int, height: Int, maxLongEdge: Int) throws -> Data {
    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: coreAddons)
    let image = makeHalfBrightImage(width: width, height: height)
    let session = try FilmRenderSession(pipeline: pipeline, image: image)
    return try PreviewThumbnail.jpegData(
        from: session.beforeDisplayTexture,
        linearColorSpace: image.colorSpace.linearCGColorSpace,
        maxLongEdge: maxLongEdge,
        context: CIContext(mtlDevice: ctx.device)
    )
}

private func decode(_ data: Data) throws -> CGImage {
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
}

/// Mean of the red channel over rows [y0, y1) by redrawing into an RGBA8 buffer.
private func meanBrightness(of image: CGImage, rows: Range<Int>) -> Double {
    let w = image.width, h = image.height
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    buf.withUnsafeMutableBytes { raw in
        let ctx = CGContext(
            data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    var sum = 0.0
    for y in rows { for x in 0..<w { sum += Double(buf[(y * w + x) * 4]) } }
    return sum / Double(rows.count * w)
}

@Test func thumbnailIsScaledAndRightSideUp() throws {
    let data = try thumbnailJPEG(width: 400, height: 200, maxLongEdge: 100)
    let image = try decode(data)
    #expect(image.width == 100)
    #expect(image.height == 50)
    let top = meanBrightness(of: image, rows: 2..<10)
    let bottom = meanBrightness(of: image, rows: 40..<48)
    #expect(top > bottom + 80, "top \(top) bottom \(bottom): texture row 0 must be the top of the JPEG")
}

@Test func thumbnailNeverUpscales() throws {
    let data = try thumbnailJPEG(width: 64, height: 32, maxLongEdge: 256)
    let image = try decode(data)
    #expect(image.width == 64)
    #expect(image.height == 32)
}

@Test func catalogStorePreviewFiles() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("PreviewTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    let kept = UUID(), orphan = UUID()

    try store.savePreview(Data("a".utf8), for: kept)
    try store.savePreview(Data("b".utf8), for: orphan)
    #expect(store.previewURL(for: kept) == dir.appendingPathComponent("Previews/\(kept.uuidString).jpg"))
    #expect(fm.fileExists(atPath: store.previewURL(for: kept).path))

    let notJPG = store.previewsDirectory.appendingPathComponent("\(UUID().uuidString).png")
    let notUUID = store.previewsDirectory.appendingPathComponent("notes.jpg")
    try Data("c".utf8).write(to: notJPG)
    try Data("d".utf8).write(to: notUUID)

    store.prunePreviews(keeping: [kept])
    #expect(fm.fileExists(atPath: store.previewURL(for: kept).path))
    #expect(!fm.fileExists(atPath: store.previewURL(for: orphan).path))
    #expect(fm.fileExists(atPath: notJPG.path))
    #expect(fm.fileExists(atPath: notUUID.path))

    store.removePreview(for: kept)
    #expect(!fm.fileExists(atPath: store.previewURL(for: kept).path))
    store.removePreview(for: kept) // missing is ignored
}

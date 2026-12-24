import Foundation
import Metal
import Testing
import simd
@testable import FilmSimCore

private func makePipeline() throws -> FilmPipeline {
    try FilmPipeline(context: makeTestContext(), addons: coreAddons)
}

/// RGBA image with `pixel(x, y)` as its colour.
private func makeImage(width: Int, height: Int, _ pixel: (Int, Int) -> SIMD3<Float>) -> LinearImage {
    var px = [Float](repeating: 1, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let c = pixel(x, y)
            let i = (y * width + x) * 4
            px[i] = c.x
            px[i + 1] = c.y
            px[i + 2] = c.z
        }
    }
    return LinearImage(width: width, height: height, colorSpace: .linearDisplayP3, pixels: px)
}

private func rgb(_ image: LinearImage, _ x: Int, _ y: Int) -> SIMD3<Float> {
    let i = (y * image.width + x) * 4
    return SIMD3(image.pixels[i], image.pixels[i + 1], image.pixels[i + 2])
}

// MARK: - Exact copies

@Test func quarterTurnsMoveEveryPixelWhereTheSpecSays() throws {
    let pipeline = try makePipeline()
    let (w, h) = (40, 24)
    // Every pixel is different, and so are the four corners.
    let image = makeImage(width: w, height: h) { x, y in SIMD3(Float(x), Float(y), Float(x * 100 + y)) }
    for turns in 0...3 {
        let out = try pipeline.cropped(image, crop: turns == 0 ? nil : FrameCrop(quarterTurns: turns))
        let expectedSize = turns % 2 == 0 ? (w, h) : (h, w)
        #expect(out.width == expectedSize.0 && out.height == expectedSize.1, "turns \(turns)")
        var wrong = 0
        for j in 0..<out.height {
            for i in 0..<out.width {
                // Written down from "clockwise": one turn puts the source's left column on top, bottom to top.
                let source: (Int, Int)
                switch turns {
                case 0: source = (i, j)
                case 1: source = (j, h - 1 - i)
                case 2: source = (w - 1 - i, h - 1 - j)
                default: source = (w - 1 - j, i)
                }
                if rgb(out, i, j) != rgb(image, source.0, source.1) { wrong += 1 }
            }
        }
        #expect(wrong == 0, "turns \(turns): \(wrong) pixels differ")
    }
}

@Test func croppedRegionAtZeroDegreesEqualsTheUncroppedRenderBitForBit() throws {
    let pipeline = try makePipeline()
    let (w, h) = (320, 240)
    // A smooth scene with a bright light, so halation reaches across the picture.
    let image = makeImage(width: w, height: h) { x, y in
        let lamp = (abs(x - 60) < 6 && abs(y - 50) < 6) ? Float(40) : 0
        return SIMD3(0.1 + Float(x) / 900 + lamp, 0.15 + Float(y) / 900 + lamp, 0.2 + lamp)
    }
    let session = try FilmRenderSession(pipeline: pipeline, image: image)
    let options = RenderOptions(stockID: "liminal_640t", readout: .scanner, halationScale: 1, grainMode: .fast, grainScale: 1, seed: 7)
    let full = try session.renderImageAndDisplayTexture(options: options).image

    let crop = FrameCrop(rect: .init(centerX: 0.45, centerY: 0.55, width: 0.5, height: 0.3), ratio: .free)
    let mapping = crop.mapping(sourceWidth: Double(w), sourceHeight: Double(h))
    let region = mapping.copyRegion
    let cropped = try pipeline.cropped(full, crop: crop)
    #expect(cropped.width == region.width && cropped.height == region.height)
    #expect(region.width == 160 && region.height == 96)
    var differing = 0
    for j in 0..<cropped.height {
        for i in 0..<cropped.width where rgb(cropped, i, j) != rgb(full, region.x + i, region.y + j) { differing += 1 }
    }
    #expect(differing == 0)

    // Why the film is developed first: developing the cut-out photo instead gives other grain and halation.
    let cutOut = makeImage(width: region.width, height: region.height) { x, y in rgb(image, region.x + x, region.y + y) }
    let separate = try FilmRenderSession(pipeline: pipeline, image: cutOut).renderImageAndDisplayTexture(options: options).image
    var largest: Float = 0
    for j in 0..<cropped.height {
        for i in 0..<cropped.width { largest = max(largest, simd_reduce_max(simd_abs(rgb(cropped, i, j) - rgb(separate, i, j)))) }
    }
    #expect(largest > 0.01)
}

@Test func croppingNothingReturnsTheSameTexture() throws {
    let pipeline = try makePipeline()
    let image = makeImage(width: 16, height: 8) { x, y in SIMD3(Float(x), Float(y), 0) }
    let tex = try pipeline.uploadInputTexture(from: image)
    #expect(try pipeline.cropped(tex, crop: nil) === tex)
    #expect(try pipeline.cropped(tex, crop: FrameCrop()) === tex)
    #expect(try pipeline.cropped(image, crop: nil).pixels == image.pixels)
}

// MARK: - Tilted crops

@Test func aConstantImageStaysConstantRightToTheEdges() throws {
    let pipeline = try makePipeline()
    let image = makeImage(width: 600, height: 400) { _, _ in SIMD3(0.37, 0.05, 6.5) }
    for angle in [7.3, -7.3, 45, -45, 0.1] {
        let out = try pipeline.cropped(image, crop: FrameCrop(angle: angle))
        var worst: Float = 0
        for j in 0..<out.height {
            for i in 0..<out.width {
                let c = rgb(out, i, j)
                worst = max(worst, abs(c.x - 0.37) / 0.37, abs(c.y - 0.05) / 0.05, abs(c.z - 6.5) / 6.5)
            }
        }
        #expect(worst < 1e-5, "angle \(angle): worst relative error \(worst)")
    }
}

@Test func tiltedCropsSampleWhereTheMappingSaysAndNeverBelowZero() throws {
    let pipeline = try makePipeline()
    let (w, h) = (600, 400)
    // A smooth ramp: bilinear-like interpolation is almost exact on it.
    let image = makeImage(width: w, height: h) { x, y in SIMD3((Float(x) + 0.5) / Float(w), (Float(y) + 0.5) / Float(h), 0.5) }
    for crop in [
        FrameCrop(angle: 12, rect: .init(centerX: 0.5, centerY: 0.5, width: 0.5, height: 0.3), ratio: .free),
        FrameCrop(quarterTurns: 1, angle: -17.5, rect: .init(centerX: 0.45, centerY: 0.5, width: 0.4, height: 0.5), ratio: .free),
        FrameCrop(quarterTurns: 3, angle: 33),
    ] {
        let mapping = crop.mapping(sourceWidth: Double(w), sourceHeight: Double(h))
        let out = try pipeline.cropped(image, crop: crop)
        #expect(out.width == mapping.outputSize.width && out.height == mapping.outputSize.height)
        var worst: Float = 0
        for j in stride(from: 0, to: out.height, by: 7) {
            for i in stride(from: 0, to: out.width, by: 7) {
                let p = mapping.sourcePixel(u: (Double(i) + 0.5) / Double(out.width), v: (Double(j) + 0.5) / Double(out.height))
                // Only where all of the filter's taps are inside the photo.
                guard p.x > 4, p.y > 4, p.x < Double(w) - 4, p.y < Double(h) - 4 else { continue }
                let c = rgb(out, i, j)
                worst = max(worst, abs(c.x - Float(p.x / Double(w))), abs(c.y - Float(p.y / Double(h))))
                #expect(c.x >= 0 && c.y >= 0 && c.z >= 0)
            }
        }
        #expect(worst < 5e-4, "\(crop.summaryParts): worst \(worst)")
    }
}

@Test func levellingATiltedLineMakesItHorizontal() throws {
    let pipeline = try makePipeline()
    let (w, h) = (800, 600)
    let slope = tan(5.0 * Double.pi / 180)  // descends to the right: 5° clockwise
    let image = makeImage(width: w, height: h) { x, y in
        let line = Double(h) / 2 + slope * (Double(x) - Double(w) / 2)
        return abs(Double(y) + 0.5 - line) < 2.5 ? SIMD3(1, 1, 1) : SIMD3(0.02, 0.02, 0.02)
    }
    let leveled = FrameCrop().leveled(lineAngle: 5, base: nil, sourceWidth: Double(w), sourceHeight: Double(h))
    #expect(leveled.angle == -5)
    let out = try pipeline.cropped(image, crop: leveled)
    var centres: [Double] = []
    for i in stride(from: 10, to: out.width - 10, by: 20) {
        var weight = 0.0, moment = 0.0
        for j in 0..<out.height {
            let v = Double(rgb(out, i, j).x) - 0.02
            weight += v
            moment += v * Double(j)
        }
        centres.append(moment / weight)
    }
    let spread = (centres.max() ?? 0) - (centres.min() ?? 0)
    // Within 0.1° over the width (about 1.4 px); what remains is the line's own pixel stair-steps.
    #expect(spread < 1.4, "the line should be level; its height varies by \(spread) px")
    // Leaving it unlevelled would not be: the line crosses about 70 px over the width.
    let unlevelled = try pipeline.cropped(image, crop: FrameCrop(angle: 5))
    var tilted: [Double] = []
    for i in [10, unlevelled.width - 10] {
        var weight = 0.0, moment = 0.0
        for j in 0..<unlevelled.height {
            let v = Double(rgb(unlevelled, i, j).x) - 0.02
            weight += v
            moment += v * Double(j)
        }
        tilted.append(moment / weight)
    }
    #expect(abs(tilted[1] - tilted[0]) > 30)
}

// MARK: - The canvas shader

/// Mirrors `DisplayUniforms` in `DisplayBlit.metal`.
private struct DisplayUniformsCopy {
    var viewportSize: SIMD2<Float>
    var imageSize: SIMD2<Float>
    var pan: SIMD2<Float>
    var zoom: Float
    var splitX: Float
    var beforeGain: Float
    var compareMode: UInt32
    var nearestFilter: UInt32
    var hasBefore: UInt32
    var uvOrigin: SIMD2<Float>
    var uvDx: SIMD2<Float>
    var uvDy: SIMD2<Float>
    var borderWidth: Float
}

/// Draws `texture` through `DisplayBlit.metal` into a texture of `size`, as the canvas would. The picture fills it unless
/// `picture` gives another size; `before` turns on the split view, with that texture left of the middle.
func blit(
    _ texture: MTLTexture, size: (width: Int, height: Int), map: (origin: SIMD2<Float>, dx: SIMD2<Float>, dy: SIMD2<Float>),
    picture: (width: Int, height: Int)? = nil, zoom: Float = 1, pan: SIMD2<Float> = .zero, nearest: Bool = false,
    before: MTLTexture? = nil, border: Float = 0, context: MetalContext
) throws -> [SIMD3<Float>] {
    let pso = try context.makeRenderPipeline(
        vertexFunction: "display_blit_vertex", fragmentFunction: "display_blit_fragment", colorPixelFormat: .rgba16Float
    )
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: size.width, height: size.height, mipmapped: false)
    desc.usage = [.renderTarget, .shaderRead]
    desc.storageMode = .shared
    let target = try #require(context.device.makeTexture(descriptor: desc))
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = target
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    let cmd = try #require(context.commandQueue.makeCommandBuffer())
    let enc = try #require(cmd.makeRenderCommandEncoder(descriptor: pass))
    var uniforms = DisplayUniformsCopy(
        viewportSize: SIMD2(Float(size.width), Float(size.height)),
        imageSize: SIMD2(Float((picture ?? size).width), Float((picture ?? size).height)),
        pan: pan, zoom: zoom, splitX: 0.5, beforeGain: 1, compareMode: before == nil ? 0 : 2, nearestFilter: nearest ? 1 : 0,
        hasBefore: before == nil ? 0 : 1,
        uvOrigin: map.origin, uvDx: map.dx, uvDy: map.dy, borderWidth: border
    )
    enc.setRenderPipelineState(pso)
    enc.setFragmentTexture(texture, index: 0)
    enc.setFragmentTexture(before ?? texture, index: 1)
    enc.setFragmentBytes(&uniforms, length: MemoryLayout<DisplayUniformsCopy>.stride, index: 0)
    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    enc.endEncoding()
    cmd.commit()
    cmd.waitUntilCompleted()
    var raw = [UInt16](repeating: 0, count: size.width * size.height * 4)
    target.getBytes(&raw, bytesPerRow: size.width * 8, from: MTLRegionMake2D(0, 0, size.width, size.height), mipmapLevel: 0)
    return (0..<size.width * size.height).map { i in
        SIMD3(Float(Float16(bitPattern: raw[i * 4])), Float(Float16(bitPattern: raw[i * 4 + 1])), Float(Float16(bitPattern: raw[i * 4 + 2])))
    }
}

@Test func canvasShaderShowsTheSamePictureAsTheResamplePass() throws {
    let context = try makeTestContext()
    let pipeline = try FilmPipeline(context: context, addons: coreAddons)
    let (w, h) = (48, 32)
    let image = makeImage(width: w, height: h) { x, y in SIMD3((Float(x) + 0.5) / Float(w), (Float(y) + 0.5) / Float(h), Float(x + y) / 100) }
    let display = try pipeline.copyToDisplayTexture(try pipeline.uploadInputTexture(from: image))

    // No crop: the identity map shows the texture as it is.
    let identity = FrameCrop().mapping(sourceWidth: Double(w), sourceHeight: Double(h))
    let plain = try blit(display, size: (w, h), map: identity.textureMap, context: context)
    var worst: Float = 0
    for j in 0..<h { for i in 0..<w { worst = max(worst, simd_reduce_max(simd_abs(plain[j * w + i] - rgb(image, i, j)))) } }
    #expect(worst < 1e-3)

    // Quarter turns match the exact copy; a tilt matches the mapping (and hence the Lanczos pass) on this smooth ramp.
    for crop in [FrameCrop(quarterTurns: 1), FrameCrop(quarterTurns: 3), FrameCrop(quarterTurns: 2)] {
        let mapping = crop.mapping(sourceWidth: Double(w), sourceHeight: Double(h))
        let size = mapping.outputSize
        let shown = try blit(display, size: size, map: mapping.textureMap, context: context)
        let copy = try pipeline.cropped(image, crop: crop)
        var diff: Float = 0
        for j in 0..<size.height { for i in 0..<size.width { diff = max(diff, simd_reduce_max(simd_abs(shown[j * size.width + i] - rgb(copy, i, j)))) } }
        #expect(diff < 1e-3, "turns \(crop.quarterTurns): \(diff)")
    }
    let tilt = FrameCrop(angle: 9, rect: .init(centerX: 0.5, centerY: 0.5, width: 0.5, height: 0.4), ratio: .free)
    let mapping = tilt.mapping(sourceWidth: Double(w), sourceHeight: Double(h))
    let size = mapping.outputSize
    let shown = try blit(display, size: size, map: mapping.textureMap, context: context)
    var diff: Float = 0
    for j in 0..<size.height {
        for i in 0..<size.width {
            let p = mapping.sourcePixel(u: (Double(i) + 0.5) / Double(size.width), v: (Double(j) + 0.5) / Double(size.height))
            diff = max(diff, abs(shown[j * size.width + i].x - Float(p.x / Double(w))), abs(shown[j * size.width + i].y - Float(p.y / Double(h))))
        }
    }
    #expect(diff < 2e-3)

    // A mapping that reaches past the texture shows the background there.
    let outside = (origin: SIMD2<Float>(0.5, 0.5), dx: SIMD2<Float>(1, 0), dy: SIMD2<Float>(0, 1))
    let overhang = try blit(display, size: (w, h), map: outside, context: context)
    #expect(overhang[0].x > 0.4)  // top left shows the photo's middle
    let corner = overhang[h * w - 1]  // maps to (1.5, 1.5)
    #expect(corner.x < 0.02 && corner.y < 0.02)
}

@Test func theWhiteBorderSurroundsThePictureAndNothingElse() throws {
    let context = try makeTestContext()
    let pipeline = try FilmPipeline(context: context, addons: coreAddons)
    let (w, h) = (100, 80)
    // Nowhere white or as dark as the background.
    let image = makeImage(width: w, height: h) { x, y in SIMD3(0.2 + Float(x) / 400, 0.2 + Float(y) / 400, 0.5) }
    let display = try pipeline.copyToDisplayTexture(try pipeline.uploadInputTexture(from: image))
    let map = FrameCrop().mapping(sourceWidth: Double(w), sourceHeight: Double(h)).textureMap
    let white = SIMD3<Float>(1, 1, 1)

    // Half size in the middle; then zoomed and panned so that only the picture's left and bottom edges are on screen.
    for (zoom, pan, picture): (Float, SIMD2<Float>, CGRect) in [
        (0.5, .zero, CGRect(x: 25, y: 20, width: 50, height: 40)),
        (2, SIMD2(0.3, -0.3), CGRect(x: 10, y: -88, width: 200, height: 160)),
    ] {
        let plain = try blit(display, size: (w, h), map: map, zoom: zoom, pan: pan, context: context)
        let bordered = try blit(display, size: (w, h), map: map, zoom: zoom, pan: pan, border: 8, context: context)
        let background = try blit(display, size: (w, h), map: map, zoom: 0.1, context: context)[0]
        var wrong = 0, wrongWithout = 0
        for y in 0..<h {
            for x in 0..<w {
                let p = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5), i = y * w + x
                let inside = picture.contains(p)
                if inside ? plain[i] == background || plain[i] == white : plain[i] != background { wrongWithout += 1 }
                let expected = inside ? plain[i] : picture.insetBy(dx: -8, dy: -8).contains(p) ? white : background
                if bordered[i] != expected { wrong += 1 }
            }
        }
        #expect(wrongWithout == 0, "zoom \(zoom), no border: \(wrongWithout) pixels")
        #expect(wrong == 0, "zoom \(zoom): \(wrong) pixels")
    }

    // The split line stays on the photo.
    let split = try blit(display, size: (w, h), map: map, zoom: 0.5, before: display, border: 8, context: context)
    #expect(split[16 * w + 50] == white && split[64 * w + 50] == white)
    #expect(split[40 * w + 50] != white && split[40 * w + 50].x > 0.8)  // the line itself, amber
}

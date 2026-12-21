import Foundation
import Testing
@testable import FilmSimCore

/// Deterministic random numbers, so a failure can be reproduced.
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Source sizes: landscape, portrait, square, and a very wide one.
private let sources: [(w: Double, h: Double)] = [(5712, 4284), (4284, 5712), (3000, 3000), (6000, 2000)]

private func randomCrop(_ rng: inout SplitMix, source: (w: Double, h: Double)) -> FrameCrop {
    var crop = FrameCrop(quarterTurns: Int.random(in: 0...3, using: &rng), angle: Double.random(in: -45...45, using: &rng))
    crop.angle = (crop.angle * 10).rounded() / 10
    crop.rect = FrameCrop.Rect(
        centerX: Double.random(in: 0...1, using: &rng), centerY: Double.random(in: 0...1, using: &rng),
        width: Double.random(in: 0.05...1.5, using: &rng), height: Double.random(in: 0.05...1.5, using: &rng)
    )
    return crop
}

// MARK: - Mapping

@Test func mappingGoesThereAndBack() {
    var rng = SplitMix(state: 1)
    for source in sources {
        for _ in 0..<500 {
            let crop = randomCrop(&rng, source: source)
            let mapping = crop.mapping(sourceWidth: source.w, sourceHeight: source.h)
            let u = Double.random(in: -0.2...1.2, using: &rng), v = Double.random(in: -0.2...1.2, using: &rng)
            let back = mapping.pictureUV(ofSourcePixel: mapping.sourcePixel(u: u, v: v))
            #expect(abs(back.x - u) < 1e-9 && abs(back.y - v) < 1e-9)
            let uv = SIMD2<Float>(Float(u), Float(v))
            let again = mapping.pictureUV(ofSourceUV: mapping.sourceUV(ofPictureUV: uv))
            #expect(abs(again.x - uv.x) < 1e-4 && abs(again.y - uv.y) < 1e-4)
        }
    }
}

@Test func mappingFollowsTheSpecFormulaForQuarterTurns() {
    // A box centred on the photo; output positions land where a clockwise turn puts them.
    let (w, h) = (4000.0, 3000.0)
    let turned = FrameCrop(quarterTurns: 1).mapping(sourceWidth: w, sourceHeight: h)
    // After one clockwise turn the picture's top-left shows the source's bottom-left corner.
    let corner = turned.sourcePixel(u: 0, v: 0)
    #expect(abs(corner.x - 0) < 1e-6 && abs(corner.y - h) < 1e-6)
    let right = turned.sourcePixel(u: 1, v: 0)
    #expect(abs(right.x - 0) < 1e-6 && abs(right.y - 0) < 1e-6)
    let size = turned.outputSize
    #expect(size.width == 3000 && size.height == 4000)
}

@Test func noCropIsIdentity() {
    for source in sources {
        let mapping = FrameCrop().mapping(sourceWidth: source.w, sourceHeight: source.h)
        #expect(mapping.outputSize.width == Int(source.w) && mapping.outputSize.height == Int(source.h))
        let region = mapping.copyRegion
        #expect(region.x == 0 && region.y == 0 && region.width == Int(source.w) && region.height == Int(source.h))
        let map = mapping.textureMap
        #expect(abs(map.origin.x) < 1e-6 && abs(map.origin.y) < 1e-6)
        #expect(abs(map.dx.x - 1) < 1e-6 && abs(map.dx.y) < 1e-6 && abs(map.dy.x) < 1e-6 && abs(map.dy.y - 1) < 1e-6)
    }
    #expect(FrameCrop().isNoOp)
    #expect(!FrameCrop(angle: 0.1).isNoOp && !FrameCrop(quarterTurns: 2).isNoOp && !FrameCrop(ratio: .free).isNoOp)
}

@Test func boxesAlwaysEndInsideThePhoto() {
    var rng = SplitMix(state: 2)
    for source in sources {
        for _ in 0..<2000 {
            let crop = randomCrop(&rng, source: source)
            let used = crop.resolvedRect(sourceWidth: source.w, sourceHeight: source.h)
            #expect(crop.fits(used, sourceWidth: source.w, sourceHeight: source.h, tolerance: 1e-6))

            // Moving, in any direction, ends inside as well.
            let moved = crop.moved(
                used, byDisplayDeltaX: Double.random(in: -1.5...1.5, using: &rng), y: Double.random(in: -1.5...1.5, using: &rng),
                sourceWidth: source.w, sourceHeight: source.h
            )
            #expect(crop.fits(moved, sourceWidth: source.w, sourceHeight: source.h, tolerance: 1e-6))
            #expect(moved.width == used.width && moved.height == used.height)

            // Resizing with each handle, free and with a ratio.
            for ratio in [CropRatio.free, .fixed(3, 2), .original] {
                var c = crop
                c.ratio = ratio
                for _ in 0..<3 {
                    let hx = Int.random(in: -1...1, using: &rng), hy = Int.random(in: -1...1, using: &rng)
                    if hx == 0 && hy == 0 { continue }
                    let resized = c.resized(
                        used, handleX: hx, handleY: hy,
                        dx: Double.random(in: -1.2...1.2, using: &rng), dy: Double.random(in: -1.2...1.2, using: &rng),
                        sourceWidth: source.w, sourceHeight: source.h
                    )
                    #expect(c.fits(resized, sourceWidth: source.w, sourceHeight: source.h, tolerance: 1e-9 * source.w))
                    #expect(resized.width > 0 && resized.height > 0)
                }
            }

            // Tilting, from a box that was set by hand at 0°.
            var level = crop
            level.angle = 0
            let base = level.resolvedRect(sourceWidth: source.w, sourceHeight: source.h)
            let tilted = level.tilted(to: crop.angle, base: base, sourceWidth: source.w, sourceHeight: source.h)
            let tiltedUsed = tilted.resolvedRect(sourceWidth: source.w, sourceHeight: source.h)
            #expect(tilted.fits(tiltedUsed, sourceWidth: source.w, sourceHeight: source.h, tolerance: 1e-6))
        }
    }
}

@Test func resizingKeepsTheOppositeEdgeAndTheRatio() {
    let (w, h) = (6000.0, 4000.0)
    var crop = FrameCrop(ratio: .fixed(3, 2))
    crop = crop.selectingRatio(.fixed(3, 2), sourceWidth: w, sourceHeight: h)
    let start = FrameCrop.Rect(centerX: 0.5, centerY: 0.5, width: 0.5, height: 1.0 / 3)
    // Dragging the bottom-right corner out and down.
    let resized = crop.resized(start, handleX: 1, handleY: 1, dx: 0.1, dy: 0.1, sourceWidth: w, sourceHeight: h)
    #expect(abs(resized.width / resized.height - 1.5) < 1e-9)
    // Top-left corner (in source pixels) stays.
    let before = (start.centerX * w - start.width * w / 2, start.centerY * h - start.height * w / 2)
    let after = (resized.centerX * w - resized.width * w / 2, resized.centerY * h - resized.height * w / 2)
    #expect(abs(before.0 - after.0) < 1e-6 && abs(before.1 - after.1) < 1e-6)
    // An edge handle grows the other side about the middle of the opposite edge.
    let edge = crop.resized(start, handleX: 1, handleY: 0, dx: 0.1, dy: 0, sourceWidth: w, sourceHeight: h)
    #expect(abs(edge.width / edge.height - 1.5) < 1e-9)
    #expect(abs(edge.centerY - start.centerY) < 1e-9)
    // The smallest side is 5% of the long edge.
    let tiny = crop.resized(start, handleX: 1, handleY: 1, dx: -5, dy: -5, sourceWidth: w, sourceHeight: h)
    #expect(min(tiny.width, tiny.height) >= FrameCrop.minSide - 1e-9)
}

@Test func tiltingAwayAndBackRestoresTheBox() throws {
    for source in sources {
        let flat = FrameCrop(rect: .init(centerX: 0.55, centerY: 0.45, width: 0.6, height: 0.4), ratio: .free)
        let base = flat.resolvedRect(sourceWidth: source.w, sourceHeight: source.h)
        var current = flat
        for angle in [12.0, -30.5, 44.9, 0.1] {
            current = current.tilted(to: angle, base: base, sourceWidth: source.w, sourceHeight: source.h)
            #expect(current.angle == angle)
        }
        current = current.tilted(to: 0, base: base, sourceWidth: source.w, sourceHeight: source.h)
        let restored = try #require(current.rect)
        #expect(abs(restored.width - base.width) < 1e-12 && abs(restored.height - base.height) < 1e-12)
        #expect(abs(restored.centerX - base.centerX) < 1e-12 && abs(restored.centerY - base.centerY) < 1e-12)
        // Steps of 0.1° and the ±45° limit.
        #expect(current.tilted(to: 3.449, base: base, sourceWidth: source.w, sourceHeight: source.h).angle == 3.4)
        #expect(current.tilted(to: 90, base: base, sourceWidth: source.w, sourceHeight: source.h).angle == 45)
    }
}

@Test func fourQuarterTurnsAreTheStart() {
    let start = FrameCrop(
        angle: 5, rect: .init(centerX: 0.4, centerY: 0.6, width: 0.5, height: 0.3), ratio: .fixed(65, 24)
    )
    var crop = start
    for _ in 0..<4 { crop = crop.turned(clockwise: true) }
    #expect(crop == start)
    for _ in 0..<4 { crop = crop.turned(clockwise: false) }
    #expect(crop == start)
    let once = start.turned(clockwise: true)
    #expect(once.quarterTurns == 1 && once.rect?.width == 0.3 && once.rect?.height == 0.5 && once.ratio == .fixed(24, 65))
    #expect(start.turned(clockwise: false).quarterTurns == 3)
}

// MARK: - Level

/// The box the crop will use, as the picture's displayed aspect after the turn: its total rotation must be unchanged.
private func totalDegrees(_ crop: FrameCrop) -> Double { Double(crop.quarterTurns) * 90 + crop.angle }

@Test func levelRotatesByTheLinesTilt() {
    let (w, h) = (5712.0, 4284.0)
    let start = FrameCrop()
    for (line, expected) in [(3.0, -3.0), (-3.0, 3.0), (44.0, -44.0), (-44.0, 44.0), (0.0, 0.0), (90.0, 0.0)] {
        let leveled = start.leveled(lineAngle: line, base: nil, sourceWidth: w, sourceHeight: h)
        #expect(leveled.quarterTurns == 0)
        #expect(abs(leveled.angle - expected) < 1e-9, "line \(line)")
    }
    // Steeper than 45°: level to vertical. 46° is 44° off vertical the other way; 93° is 3° past vertical.
    #expect(abs(start.leveled(lineAngle: 46, base: nil, sourceWidth: w, sourceHeight: h).angle - 44) < 1e-9)
    #expect(abs(start.leveled(lineAngle: -46, base: nil, sourceWidth: w, sourceHeight: h).angle + 44) < 1e-9)
    #expect(abs(start.leveled(lineAngle: 93, base: nil, sourceWidth: w, sourceHeight: h).angle + 3) < 1e-9)
    #expect(abs(start.leveled(lineAngle: -87, base: nil, sourceWidth: w, sourceHeight: h).angle + 3) < 1e-9)
}

@Test func levelOnAnAlreadyTiltedPhotoAddsToTheAngle() {
    let (w, h) = (4284.0, 5712.0)
    let tilted = FrameCrop(angle: 10, rect: .init(centerX: 0.5, centerY: 0.5, width: 0.5, height: 0.5), ratio: .free)
    let leveled = tilted.leveled(lineAngle: 3, base: tilted.rect, sourceWidth: w, sourceHeight: h)
    #expect(abs(leveled.angle - 7) < 1e-9 && leveled.quarterTurns == 0)
    // The new angle's box comes from the base, shrunk to fit.
    let used = leveled.resolvedRect(sourceWidth: w, sourceHeight: h)
    #expect(leveled.fits(used, sourceWidth: w, sourceHeight: h))
}

@Test func levelPastFortyFiveMovesNinetyDegreesIntoTheTurns() {
    let (w, h) = (6000.0, 4000.0)
    let box = FrameCrop.Rect(centerX: 0.5, centerY: 0.5, width: 0.4, height: 0.2)
    // 40° minus a line at −10° would be 50°: that becomes one more quarter turn at −40°, same total rotation.
    let crop = FrameCrop(angle: 40, rect: box, ratio: .free)
    let leveled = crop.leveled(lineAngle: -10, base: box, sourceWidth: w, sourceHeight: h)
    #expect(leveled.quarterTurns == 1 && abs(leveled.angle + 40) < 1e-9)
    #expect(abs(totalDegrees(leveled) - 50) < 1e-9)
    // The box keeps its displayed width and height.
    #expect(leveled.rect?.width == 0.4 && leveled.rect?.height == 0.2)
    // The other way.
    let back = FrameCrop(angle: -40, rect: box, ratio: .free).leveled(lineAngle: 10, base: box, sourceWidth: w, sourceHeight: h)
    #expect(back.quarterTurns == 3 && abs(back.angle - 40) < 1e-9)
    // A crop without a box fixes the box it had before the turn would flip its shape.
    let auto = FrameCrop(angle: 40).leveled(lineAngle: -10, base: nil, sourceWidth: w, sourceHeight: h)
    #expect(auto.quarterTurns == 1)
    let before = FrameCrop(angle: 40).resolvedRect(sourceWidth: w, sourceHeight: h)
    let after = auto.resolvedRect(sourceWidth: w, sourceHeight: h)
    #expect(abs(before.width / before.height - after.width / after.height) < 1e-9)  // still landscape
    #expect(after.width <= before.width + 1e-12)
}

// MARK: - Ratios and output size

@Test func ratioChoicesSetTheLargestBox() {
    let (w, h) = (6000.0, 4000.0)
    let crop = FrameCrop().selectingRatio(.fixed(65, 24), sourceWidth: w, sourceHeight: h)
    let box = crop.resolvedRect(sourceWidth: w, sourceHeight: h)
    #expect(abs(box.width / box.height - 65.0 / 24) < 1e-9)
    #expect(abs(box.width - 1) < 1e-9)  // the widest box of that shape spans the long edge
    let size = crop.mapping(sourceWidth: w, sourceHeight: h).outputSize
    #expect(size.width == 6000 && size.height == 2215)
    // A portrait box gets a portrait ratio.
    let portrait = FrameCrop(rect: .init(centerX: 0.5, centerY: 0.5, width: 0.3, height: 0.6), ratio: .free)
        .selectingRatio(.fixed(3, 2), sourceWidth: w, sourceHeight: h)
    #expect(portrait.ratio == .fixed(2, 3))
    // Swap turns it, Original and Free.
    #expect(crop.swappingOrientation(sourceWidth: w, sourceHeight: h).ratio == .fixed(24, 65))
    #expect(FrameCrop().swappingOrientation(sourceWidth: w, sourceHeight: h) == FrameCrop())
    #expect(crop.selectingRatio(.original, sourceWidth: w, sourceHeight: h).isNoOp)
    #expect(crop.selectingRatio(.free, sourceWidth: w, sourceHeight: h).rect == box)
    // A fixed ratio on an angled photo stays inside it.
    var tilted = crop
    tilted.angle = 12
    let angled = tilted.selectingRatio(.fixed(1, 1), sourceWidth: w, sourceHeight: h)
    #expect(angled.fits(angled.resolvedRect(sourceWidth: w, sourceHeight: h), sourceWidth: w, sourceHeight: h))
}

@Test func outputSizeIsRoundedAndNeverUpscaled() {
    // Levelled only: the largest box of the original ratio.
    let tilted = FrameCrop(angle: -3.4).mapping(sourceWidth: 5712, sourceHeight: 4284).outputSize
    #expect(tilted.width < 5712 && tilted.height < 4284)
    #expect(abs(Double(tilted.width) / Double(tilted.height) - 5712.0 / 4284) < 1e-3)
    // At least 1 pixel.
    let sliver = FrameCrop(rect: .init(centerX: 0.5, centerY: 0.5, width: 1e-9, height: 1e-9), ratio: .free)
    let one = sliver.mapping(sourceWidth: 100, sourceHeight: 100).outputSize
    #expect(one.width == 1 && one.height == 1)
    // A box made bigger than the photo is shrunk, not rejected.
    let huge = FrameCrop(rect: .init(centerX: 0.5, centerY: 0.5, width: 3, height: 3), ratio: .free)
    let capped = huge.mapping(sourceWidth: 400, sourceHeight: 300).outputSize
    #expect(capped.width <= 400 && capped.height <= 400)
    // Size measured on the full-size image, then applied to a proxy: same shape.
    let crop = FrameCrop(angle: 7, rect: .init(centerX: 0.5, centerY: 0.5, width: 0.5, height: 0.4), ratio: .free)
    let full = crop.mapping(sourceWidth: 5712, sourceHeight: 4284).outputSize
    let proxy = crop.mapping(sourceWidth: 1400, sourceHeight: 1050).outputSize
    #expect(abs(Double(full.width) / Double(proxy.width) - 5712.0 / 1400) < 0.01)
    // Axis-aligned crops snap to whole pixels inside the photo.
    let aligned = FrameCrop(rect: .init(centerX: 0.3333, centerY: 0.5, width: 0.2, height: 0.2), ratio: .free)
        .mapping(sourceWidth: 1000, sourceHeight: 800)
    let region = aligned.copyRegion
    #expect(region.width == 200 && region.height == 200 && region.x >= 0 && region.x + region.width <= 1000)
}

// MARK: - Validation and text

@Test func validationAcceptsGoodCropsAndRejectsBadOnes() {
    #expect(FrameCrop().isValid)
    #expect(FrameCrop(quarterTurns: 3, angle: -45, rect: .init(centerX: 0.5, centerY: 0.5, width: 0.4, height: 0.2), ratio: .fixed(65, 24)).isValid)
    #expect(!FrameCrop(quarterTurns: 4).isValid && !FrameCrop(quarterTurns: -1).isValid)
    #expect(!FrameCrop(angle: 45.5).isValid && !FrameCrop(angle: .nan).isValid && !FrameCrop(angle: .infinity).isValid)
    #expect(!FrameCrop(rect: .init(centerX: 0.5, centerY: 0.5, width: 0, height: 0.2)).isValid)
    #expect(!FrameCrop(rect: .init(centerX: 0.5, centerY: .nan, width: 0.1, height: 0.2)).isValid)
    #expect(!FrameCrop(rect: .init(centerX: 0.5, centerY: 0.5, width: -0.1, height: 0.2)).isValid)
    // The centre must be strictly inside the photo.
    for (x, y) in [(0.0, 0.5), (1.0, 0.5), (0.5, 0.0), (0.5, 1.0), (-0.1, 0.5), (0.5, 1.2)] {
        #expect(!FrameCrop(rect: .init(centerX: x, centerY: y, width: 0.2, height: 0.2)).isValid, "centre \(x), \(y)")
    }
    #expect(FrameCrop(rect: .init(centerX: 0.001, centerY: 0.999, width: 0.2, height: 0.2)).isValid)
    #expect(!FrameCrop(ratio: .fixed(0.05, 1)).isValid && !FrameCrop(ratio: .fixed(101, 100)).isValid)
    #expect(!FrameCrop(ratio: .fixed(11, 1)).isValid && FrameCrop(ratio: .fixed(10, 1)).isValid)
    #expect(FrameCrop(ratio: .fixed(7.5, 6.25)).isValid)
}

@Test func summaryAndHistoryWords() {
    #expect(FrameCrop(angle: -3.4, ratio: .fixed(3, 2)).historyLabel == "Crop 3:2, −3.4°")
    #expect(FrameCrop(angle: 2).historyLabel == "Crop +2.0°")
    #expect(FrameCrop(quarterTurns: 1).historyLabel == "Crop 90°")
    #expect(FrameCrop(rect: .init(centerX: 0.5, centerY: 0.5, width: 0.5, height: 0.5)).historyLabel == "Crop")
    #expect(CropRatio.fixed(65, 24).displayName == "65:24" && CropRatio.fixed(7.5, 6).displayName == "7.5:6")
    #expect(FrameCrop(angle: -3.4, ratio: .fixed(3, 2)).summaryParts == ["3:2", "−3.4°"])
}

// MARK: - Catalog

private func baseEdit() -> CatalogFrameEdit {
    CatalogFrameEdit(
        settings: DarkroomRecipe(
            id: "frame-edit", name: "Frame Edit", stockID: "liminal_640t", exposureEV: 0.5, whiteBalanceKelvin: 5200,
            scanContrast: 1.2, grainScale: 1.5, seed: 1234
        ),
        decodeMode: .autoWB, highlightMode: .blend
    )
}

private let sampleCrop = FrameCrop(
    quarterTurns: 1, angle: -3.4, rect: .init(centerX: 0.5, centerY: 0.5, width: 0.6, height: 0.4), ratio: .fixed(3, 2)
)

@Test func uncroppedEditsKeepTheirPreviewKey() throws {
    // Recorded with the code before `crop` existed: existing thumbnails must stay valid.
    #expect(baseEdit().previewKey == "bc8c40d31312b11d")
    var cropped = baseEdit()
    cropped.crop = sampleCrop
    #expect(cropped.previewKey != baseEdit().previewKey)
    var other = cropped
    other.crop?.angle = -3.5
    #expect(other.previewKey != cropped.previewKey)
    let json = String(decoding: try JSONEncoder().encode(baseEdit()), as: UTF8.self)
    #expect(!json.contains("crop"))
}

@Test func pasteAndLooksKeepTheTargetsCrop() {
    var source = baseEdit()
    source.crop = FrameCrop(angle: 5)
    var target = baseEdit()
    target.settings.stockID = "trix_400"
    target.crop = sampleCrop
    #expect(source.pasted(onto: target).crop == sampleCrop)
    #expect(source.pasted(onto: target).settings.stockID == "liminal_640t")
    #expect(source.pasted(onto: nil).crop == nil)
    #expect(source.pastedWithoutExposureAndWB(onto: target).crop == sampleCrop)
    // Looks applied to a photo leave its framing alone.
    #expect(target.applyingStock("portra_400").crop == sampleCrop)
    #expect(target.applyingRecipe(DarkroomRecipe(id: "r", name: "R", stockID: "portra_400")).crop == sampleCrop)
    #expect(target.adjustingExposure(by: 0.5).crop == sampleCrop)
}

@Test func historyLabelsDescribeCropChanges() {
    let plain = baseEdit()
    var cropped = plain
    cropped.crop = FrameCrop(angle: -3.4, rect: .init(centerX: 0.5, centerY: 0.5, width: 0.6, height: 0.4), ratio: .fixed(3, 2))
    #expect(HistoryLabel.describe(from: plain, to: cropped) == "Crop 3:2, −3.4°")
    #expect(HistoryLabel.describe(from: cropped, to: plain) == "Crop Off")
    var moved = cropped
    moved.crop?.rect?.centerX = 0.55
    #expect(HistoryLabel.describe(from: cropped, to: moved) == "Crop 3:2, −3.4°")
    var both = cropped
    both.settings.exposureEV += 1
    #expect(HistoryLabel.describe(from: plain, to: both) == "Crop + 1 more")
    var exposure = plain
    exposure.settings.exposureEV += 1
    #expect(HistoryLabel.describe(from: plain, to: exposure) == "Exposure 1.50")
}

private func tempCatalogDir() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("CropCatalogTests-\(UUID().uuidString)", isDirectory: true)
}

@Test func cropSurvivesSaveAndLoad() throws {
    let dir = tempCatalogDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    var edit = baseEdit()
    edit.crop = sampleCrop
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    var history = EditHistory(baseline: baseEdit(), label: "Import", date: t0)
    history.record(edit, label: "Crop 3:2, −3.4°", date: t0.addingTimeInterval(5))
    let frame = CatalogFrame(
        name: "a.dng", file: CatalogFileRef(path: "/tmp/a.dng", bookmark: nil),
        addedAt: t0, edit: edit, history: history
    )
    try store.save(LatentCatalog(frames: [frame]))
    let loaded = store.load()
    #expect(loaded.warning == nil)
    #expect(loaded.catalog.schemaVersion == 3)
    #expect(loaded.catalog.frames == [frame])
    #expect(loaded.catalog.frames[0].edit?.crop == sampleCrop)
    #expect(loaded.catalog.frames[0].history?.current.crop == sampleCrop)
}

@Test func olderCatalogsLoadWithTheirEditsIntact() throws {
    let id = UUID()
    // An edit written before crops existed has no "crop" key (an uncropped edit encodes without one).
    var older = baseEdit()
    older.settings.stockID = "trix_400"
    older.settings.exposureEV = 1.5
    older.settings.seed = 7
    let editJSON = String(decoding: try JSONEncoder().encode(older), as: UTF8.self)
    #expect(!editJSON.contains("crop"))
    for version in [1, 2] {
        let dir = tempCatalogDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CatalogStore(directory: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let json = """
            {"schemaVersion": \(version), "activeFrameID": "\(id)", "frames": [{"id": "\(id)", "name": "x.dng",
            "file": {"path": "/tmp/x.dng"}, "addedAt": "2026-12-20T10:00:00Z", "fullWidth": 10, "fullHeight": 20,
            "edit": \(editJSON)}]}
            """
        // Schema 1 lives in the old file name, schema 2 in the current one.
        try Data(json.utf8).write(to: version == 1 ? store.legacyCatalogURL : store.catalogURL)
        let result = store.load()
        #expect(result.warning == nil && !result.isReadOnly, "schema \(version)")
        let edit = try #require(result.catalog.frames.first?.edit)
        #expect(edit.settings.stockID == "trix_400" && edit.settings.exposureEV == 1.5 && edit.settings.seed == 7)
        #expect(edit.decodeMode == .autoWB && edit.highlightMode == .blend && edit.crop == nil)
    }
}

@Test func invalidCropIsDroppedAndTheEditStays() throws {
    let dir = tempCatalogDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = CatalogStore(directory: dir)
    var good = baseEdit()
    good.crop = sampleCrop
    var bad = baseEdit()
    bad.crop = FrameCrop(angle: 80)
    var history = EditHistory(baseline: baseEdit(), label: "Import")
    history.record(good, label: "Crop")
    history.record(bad, label: "Bad")
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let frames = [
        CatalogFrame(name: "good.dng", file: CatalogFileRef(path: "/tmp/g.dng", bookmark: nil), addedAt: t0, edit: good),
        CatalogFrame(name: "bad.dng", file: CatalogFileRef(path: "/tmp/b.dng", bookmark: nil), addedAt: t0, edit: bad, history: history),
    ]
    try store.save(LatentCatalog(frames: frames))
    let result = store.load()
    let loaded = result.catalog.frames
    #expect(loaded[0].edit == good)
    // The edit stays, without its crop.
    #expect(loaded[1].edit?.crop == nil)
    #expect(loaded[1].edit?.settings == bad.settings && loaded[1].edit?.decodeMode == bad.decodeMode)
    // The history keeps all its steps; only the bad crop is gone.
    let kept = try #require(loaded[1].history)
    #expect(kept.steps.count == 3 && kept.cursor == 2)
    #expect(kept.steps[1].edit.crop == sampleCrop && kept.steps[2].edit.crop == nil)
    #expect(kept.current == loaded[1].edit)
    let warning = try #require(result.warning)
    #expect(warning.contains("bad.dng") && !warning.contains("good.dng"))
}

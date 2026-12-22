import FilmSimCore
import Foundation
import Testing
@testable import Latent

/// REVIEW.md H10: Metal can't make textures over 16,384 px on a side, and ends the app when asked to.
@MainActor @Test func aPictureTooLargeToDevelopIsRefusedAndTheAppGoesOn() async throws {
    let app = try await TestApp()
    let model = app.model
    model.previewGrainEnabled = false
    let reason = "This picture is 16400 × 64 px. Latent can develop pictures up to 16,384 px on the longest side."

    let wide = try app.photo("wide.tif", width: 16_400, height: 64)
    let wideID = try await app.open(wide)
    #expect(model.errorMessage == nil)
    #expect(model.displayedAfterTexture != nil)
    #expect(model.activeFullSize == (16_400, 64))

    // A crop is cut out of the developed photo, so it doesn't help.
    for crop in [nil, FrameCrop(quarterTurns: 1)] {
        model.applyCrop(crop, label: "Crop")
        model.developFullResolution()
        try await app.wait("the develop") { !model.isDeveloping }
        #expect(model.errorMessage == "Develop failed: \(reason)")
        #expect(!model.showingFullRes)
        #expect(model.displayedAfterTexture != nil)
        #expect(model.canDevelop)

        let out = app.dir.appendingPathComponent("wide.tiff")
        model.startExport(to: out, format: .tiff16)
        try await app.wait("the export") { model.exportJob == nil }
        #expect(model.exportNotice == "Export of wide.tiff failed: \(reason)")
        #expect(!FileManager.default.fileExists(atPath: out.path))
    }

    // Its Light Table picture, and the loupe at full size.
    try await app.wait("the thumbnail") { model.thumbnails.exists(wideID) }
    #expect(await model.loupeImage(wideID, .detail) != nil)

    try await app.open(try app.photo("next.tif", width: 600, height: 400))
    model.developFullResolution()
    try await app.wait("the develop") { !model.isDeveloping }
    #expect(model.errorMessage == nil)
    #expect(model.showingFullRes)
    #expect(model.lastMetrics?.width == 600)

    // The wide photo between others on the Light Table.
    let names = ["a.tif", "wide2.tif", "z.tif"]
    let urls = try names.map { try app.photo($0, width: $0.hasPrefix("wide") ? 16_400 : 60, height: 64) }
    model.importFiles(urls: urls)
    try await app.wait("the photos") { model.frames.filter { names.contains($0.name) }.count == 3 }
    model.generateMissingPreviews()
    try await app.wait("the previews") { model.batchProgress == nil }
    #expect(model.frames.allSatisfy { model.thumbnails.exists($0.id) })
}

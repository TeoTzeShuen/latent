import CoreGraphics
@testable import FilmSimCore
import Foundation
import Testing
@testable import Latent

/// Stock inspector rendering, options resolution, debouncing, cancellation, and grain cache (docs/specs/stock-inspector.md §3, §5 A1).
extension WorkSafetyTests {
@MainActor @Suite struct StockInspectorTests {
    private let liminal = "liminal_640t"

    private func makeStockFile(
        id: String,
        balancedKelvin: Double? = nil,
        crystalsPerSqUm: [Double]? = nil,
        in app: TestApp
    ) throws -> URL {
        let url = app.dir.appendingPathComponent("\(id).latentstock")
        try AddonLibrary.shared.exportStockTemplate(from: liminal, to: url)
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["id"] = id
        json["name"] = id
        if let balancedKelvin { json["balancedKelvin"] = balancedKelvin }
        if let crystalsPerSqUm, var grain = json["grain"] as? [String: Any] {
            grain["crystalsPerSqUm"] = crystalsPerSqUm
            json["grain"] = grain
        }
        try JSONSerialization.data(withJSONObject: json, options: .sortedKeys).write(to: url)
        return url
    }

    private func install(_ ids: String..., in app: TestApp) throws {
        app.model.importAddons(
            urls: try ids.map { try makeStockFile(id: $0, in: app) },
            mayApply: false
        )
    }

    private func solidPhoto(_ name: String, rgb: (Float, Float, Float), width: Int = 600, height: Int = 400, in app: TestApp) throws -> URL {
        let url = app.dir.appendingPathComponent(name)
        var pixels = [Float](repeating: 1.0, count: width * height * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = rgb.0
            pixels[i + 1] = rgb.1
            pixels[i + 2] = rgb.2
        }
        try ImageExporter.export(LinearImage(width: width, height: height, colorSpace: .linearDisplayP3, pixels: pixels), to: url)
        return url
    }

    private func pixelBytes(of image: CGImage) throws -> [UInt8] {
        let width = image.width
        let height = image.height
        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try #require(CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes
    }

    private func sampleCrop() -> FrameCrop {
        FrameCrop(rect: FrameCrop.Rect(centerX: 0.5, centerY: 0.5, width: 0.7, height: 0.7))
    }

    // MARK: - Options resolution & fallback

    @Test func onlyFilmDiffersFromPhotoSettingsAcrossTabsAndFallback() async throws {
        let app = try await TestApp()
        let model = app.model
        let other = "test_insp_opts_b"
        try install(other, in: app)

        let urlA = try app.photo("a.tif")
        let urlB = try app.photo("b.tif")
        let idA = try await app.open(urlA)
        model.importFiles(urls: [urlB], fromFinder: false)
        try await app.wait("b.tif in catalog") { model.frames.contains { $0.sourceURL?.lastPathComponent == "b.tif" } }
        let idB = try #require(model.frames.first { $0.sourceURL?.lastPathComponent == "b.tif" }?.id)
        model.selectFrame(idA)
        try await app.wait("a.tif active") { model.activeFrameID == idA && !model.isLoadingFrame }

        // Edit A in Darkroom with non-default values, crop, and grain enabled.
        let cropA = sampleCrop()
        model.exposureEV = 1.25
        model.scanContrast = 1.15
        model.halationScale = 0.5
        model.enableDIR = false
        model.previewGrainEnabled = true
        model.crop = cropA

        // Darkroom: only stockID and grainMode differ from currentPreviewOptions; crop preserved.
        let darkroomTarget = model.inspectorPhotoTarget(stockID: other)
        var expectedDarkroom = model.currentPreviewOptions
        expectedDarkroom.stockID = other
        expectedDarkroom.grainMode = .none
        #expect(darkroomTarget.frameID == idA)
        #expect(darkroomTarget.crop == cropA)
        #expect(darkroomTarget.options == expectedDarkroom)

        // Export: uses active open photo and its settings/crop.
        model.library.setTab(.export)
        let exportTarget = model.inspectorPhotoTarget(stockID: other)
        #expect(exportTarget.frameID == idA)
        #expect(exportTarget.crop == cropA)
        #expect(exportTarget.options == expectedDarkroom)

        // Light Table: uses focused photo's saved edit and crop.
        let cropB = FrameCrop(quarterTurns: 1, rect: FrameCrop.Rect(centerX: 0.45, centerY: 0.55, width: 0.6, height: 0.6))
        let settingsB = DarkroomRecipe(
            id: "frame-edit",
            name: "Frame Edit",
            stockID: liminal,
            exposureEV: -0.75,
            scanContrast: 1.3,
            halationScale: 0.25,
            enableDIR: false,
            seed: 99
        )
        let editB = CatalogFrameEdit(settings: settingsB, decodeMode: .cameraWB, highlightMode: .reconstruct, crop: cropB)
        let idxB = try #require(model.library.index(of: idB))
        model.frames[idxB].edit = editB
        model.library.setTab(.lightTable)
        model.library.select([idB], focus: idB)

        let tableTarget = model.inspectorPhotoTarget(stockID: other)
        var expectedTable = try #require(model.batchRenderOptions(for: editB))
        expectedTable.stockID = other
        expectedTable.grainMode = .none
        #expect(tableTarget.frameID == idB)
        #expect(tableTarget.crop == cropB)
        #expect(tableTarget.options == expectedTable)

        // Standard synthetic fallback options.
        var expectedSynthetic = model.defaultFrameEdit().settings.renderOptions(grainMode: .none)
        expectedSynthetic.stockID = other

        // Unreadable photo (previewFailures) falls back to synthetic chart with standard settings.
        model.previewFailures.insert(idB)
        let failedTarget = model.inspectorPhotoTarget(stockID: other)
        #expect(failedTarget.frameID == nil)
        #expect(failedTarget.crop == nil)
        #expect(failedTarget.options == expectedSynthetic)

        // Offline photo falls back to synthetic chart with standard settings.
        model.previewFailures.remove(idB)
        model.frames[idxB].isOffline = true
        let offlineTarget = model.inspectorPhotoTarget(stockID: other)
        #expect(offlineTarget.frameID == nil)
        #expect(offlineTarget.crop == nil)
        #expect(offlineTarget.options == expectedSynthetic)

        // No photo focused falls back to synthetic chart with standard settings.
        model.library.select([], focus: nil)
        let emptyTarget = model.inspectorPhotoTarget(stockID: other)
        #expect(emptyTarget.frameID == nil)
        #expect(emptyTarget.crop == nil)
        #expect(emptyTarget.options == expectedSynthetic)
    }

    // MARK: - Grain independence from photo

    @Test func grainPatchesDoNotDependOnPhoto() async throws {
        let app = try await TestApp()
        let model = app.model
        let inspector = model.stockInspector
        inspector.debounceSeconds = 0.01

        let fastStock = "test_insp_grain_fast"
        let url = try makeStockFile(id: fastStock, crystalsPerSqUm: [8.0, 6.0, 4.0], in: app)
        model.importAddons(urls: [url], mayApply: false)

        // 1. No photo open.
        inspector.selectedStockID = fastStock
        inspector.isActive = true
        try await app.wait("grain with no photo") { inspector.grainImage != nil && inspector.structureImage != nil }
        let grainNone = try #require(inspector.grainImage)
        let structNone = try #require(inspector.structureImage)
        #expect(grainNone.width == 400 && grainNone.height == 400)
        #expect(structNone.width == 400 && structNone.height == 400)
        #expect(grainNone.colorSpace?.name == CGColorSpace.displayP3)
        #expect(structNone.colorSpace?.name == CGColorSpace.displayP3)
        let grainNoneBytes = try pixelBytes(of: grainNone)
        let structNoneBytes = try pixelBytes(of: structNone)
        #expect(grainNoneBytes != structNoneBytes)

        // 2. Heavily edited photo open.
        try await app.open(try app.photo("edited.tif"))
        model.exposureEV = 2.0
        model.scanContrast = 1.5
        model.enableDIR = false
        model.pushPullStops = 1.0
        model.crop = sampleCrop()
        inspector.handleAddonsReloaded()
        try await app.wait("grain with edited photo") { inspector.grainCache[fastStock] != nil }
        let grainEditedBytes = try pixelBytes(of: try #require(inspector.grainImage))
        let structEditedBytes = try pixelBytes(of: try #require(inspector.structureImage))
        #expect(grainEditedBytes == grainNoneBytes)
        #expect(structEditedBytes == structNoneBytes)

        // 3. Completely different solid red photo open.
        try await app.open(try solidPhoto("red.tif", rgb: (0.9, 0.05, 0.05), in: app))
        inspector.handleAddonsReloaded()
        try await app.wait("grain with red photo") { inspector.grainCache[fastStock] != nil }
        let grainRedBytes = try pixelBytes(of: try #require(inspector.grainImage))
        let structRedBytes = try pixelBytes(of: try #require(inspector.structureImage))
        #expect(grainRedBytes == grainNoneBytes)
        #expect(structRedBytes == structNoneBytes)
    }

    // MARK: - Debouncing, cancellation, and isolation

    @Test func debounceSkipsIntermediateFilmsAndLeavesDarkroomUntouched() async throws {
        let app = try await TestApp()
        let model = app.model
        let inspector = model.stockInspector
        inspector.debounceSeconds = 0.25

        let s1 = "test_insp_skip_1"
        let s2 = "test_insp_skip_2"
        let s3 = "test_insp_skip_3"
        let s4 = "test_insp_skip_4"
        let urls = try [s1, s2, s3, s4].map { try makeStockFile(id: $0, crystalsPerSqUm: [8.0, 6.0, 4.0], in: app) }
        model.importAddons(urls: urls, mayApply: false)

        let frameID = try await app.open(try app.photo("skip.tif"))
        model.exposureEV = 0.5
        model.microscopeCenter = SIMD2<Float>(0.3, 0.7)
        model.crop = sampleCrop()
        try await app.wait("initial frame edit") { model.activeFrame?.edit != nil }
        model.commitPendingHistory()

        let savedEdit = model.activeFrame?.edit
        let savedStock = model.stockID
        let savedExposure = model.exposureEV
        let savedCrop = model.crop
        let savedReticle = model.microscopeCenter
        let savedMicroEnabled = model.microscopeEnabled
        let savedHistory = model.activeFrame?.history
        let savedCanUndo = model.canUndo
        let savedCanRedo = model.canRedo

        inspector.isActive = true
        for id in [s1, s2, s3, s4] {
            inspector.selectedStockID = id
            try await Task.sleep(for: .milliseconds(20))
        }

        try await app.wait("last film rendered") {
            inspector.renderedPhotoStockID == s4 && inspector.grainCache[s4] != nil
        }

        #expect(inspector.photoRenderCount == 1)
        #expect(inspector.grainRenderCount == 1)
        #expect(inspector.grainCache[s1] == nil)
        #expect(inspector.grainCache[s2] == nil)
        #expect(inspector.grainCache[s3] == nil)

        // Darkroom state, reticle, undo history, and saved edit are untouched.
        #expect(model.activeFrameID == frameID)
        #expect(model.stockID == savedStock)
        #expect(model.exposureEV == savedExposure)
        #expect(model.crop == savedCrop)
        #expect(model.microscopeCenter == savedReticle)
        #expect(model.microscopeEnabled == savedMicroEnabled)
        #expect(model.activeFrame?.edit == savedEdit)
        #expect(model.activeFrame?.history == savedHistory)
        #expect(model.canUndo == savedCanUndo)
        #expect(model.canRedo == savedCanRedo)
    }

    // MARK: - Cache reuse, reload invalidation, inactive guard, and slider-drag delay

    @Test func grainCacheReusedClearedOnReloadAndInactiveRendersNothing() async throws {
        let app = try await TestApp()
        let model = app.model
        let inspector = model.stockInspector
        inspector.debounceSeconds = 0.02
        inspector.parameterRefreshDelaySeconds = 0.25

        let s1 = "test_insp_cache_1"
        let s2 = "test_insp_cache_2"
        let s3 = "test_insp_cache_3"
        let urls = try [s1, s2, s3].map { try makeStockFile(id: $0, crystalsPerSqUm: [8.0, 6.0, 4.0], in: app) }
        model.importAddons(urls: urls, mayApply: false)
        try await app.open(try app.photo("cache.tif"))

        // While inactive, nothing renders.
        inspector.selectedStockID = s1
        try await Task.sleep(for: .milliseconds(100))
        #expect(inspector.photoRenderCount == 0)
        #expect(inspector.grainRenderCount == 0)
        #expect(inspector.photoImage == nil)
        #expect(inspector.grainImage == nil)
        #expect(inspector.grainCache.isEmpty)

        // Activate: renders s1 photo and grain.
        inspector.isActive = true
        try await app.wait("s1 rendered") { inspector.photoRenderCount == 1 && inspector.grainRenderCount == 1 }
        let cachedGrain1 = try #require(inspector.grainImage)

        // Switch to s2: renders s2 photo and grain.
        inspector.selectedStockID = s2
        try await app.wait("s2 rendered") { inspector.photoRenderCount == 2 && inspector.grainRenderCount == 2 }

        // Switch back to s1: cached grain shown immediately, not re-rendered.
        inspector.selectedStockID = s1
        #expect(inspector.grainImage === cachedGrain1)
        try await app.wait("s1 photo re-rendered") { inspector.photoRenderCount == 3 }
        #expect(inspector.grainRenderCount == 2)

        // Darkroom parameter and crop changes debounce photo refresh and leave grain untouched.
        model.exposureEV = 0.4
        model.exposureEV = 0.8
        #expect(inspector.photoRenderCount == 3)
        try await app.wait("photo refreshed after slider drag") { inspector.photoRenderCount == 4 }
        #expect(inspector.grainRenderCount == 2)

        model.crop = sampleCrop()
        try await app.wait("photo refreshed after crop change") { inspector.photoRenderCount == 5 }
        #expect(inspector.grainRenderCount == 2)

        // Reloading add-ons empties grain cache and triggers re-render when active.
        model.reloadAddons()
        #expect(inspector.grainCache.isEmpty)
        try await app.wait("s1 grain re-rendered after reload") { inspector.grainRenderCount == 3 && inspector.grainCache[s1] != nil }

        // Deactivating stops further renders.
        let photosBeforeOff = inspector.photoRenderCount
        let grainsBeforeOff = inspector.grainRenderCount
        inspector.isActive = false
        inspector.selectedStockID = s3
        try await Task.sleep(for: .milliseconds(100))
        #expect(inspector.photoRenderCount == photosBeforeOff)
        #expect(inspector.grainRenderCount == grainsBeforeOff)
        #expect(inspector.grainCache[s3] == nil)
    }

    @Test func photoFollowsAnEditMadeOnTheLightTable() async throws {
        let app = try await TestApp()
        let model = app.model
        let inspector = model.stockInspector
        inspector.parameterRefreshDelaySeconds = 0.05
        let id = try await app.open(try app.photo("table.tif"))
        model.library.switchTab(to: .lightTable)
        inspector.selectedStockID = model.defaultStockID
        inspector.isActive = true
        try await app.wait("previews done") { model.previewTask == nil && inspector.photoImage != nil }
        try await Task.sleep(for: .milliseconds(300))
        let before = try pixelBytes(of: try #require(inspector.photoImage))

        var edit = model.library.frame(id)?.edit ?? model.defaultFrameEdit()
        edit.settings.exposureEV += 1
        model.library.setLooks([id: (edit: edit, label: "Brighter")], label: "Brighter")
        try await app.wait("panel follows the edit", seconds: 60) {
            guard let image = inspector.photoImage, let now = try? pixelBytes(of: image) else { return false }
            return now != before
        }
    }

    // MARK: - Hold-to-compare default photo

    @Test func holdToCompareDefaultPhotoMatchesDefaultFilmWithPhotoSettings() async throws {
        let app = try await TestApp()
        let model = app.model
        let inspector = model.stockInspector
        inspector.debounceSeconds = 0.02

        let other = "test_insp_cmp_other"
        let url = try makeStockFile(id: other, balancedKelvin: 3200, crystalsPerSqUm: [8.0, 6.0, 4.0], in: app)
        model.importAddons(urls: [url], mayApply: false)

        let frameID = try await app.open(try app.photo("cmp.tif"))
        model.exposureEV = 1.0
        model.scanContrast = 1.2
        model.crop = sampleCrop()
        try await app.wait("proxy settled") { !model.isLoadingFrame }

        inspector.selectedStockID = other
        inspector.isActive = true
        try await app.wait("photo and default photo rendered") {
            inspector.renderedPhotoStockID == other && inspector.defaultPhotoImage != nil
        }

        let worker = try #require(model.worker)
        let source = try #require(await model.inspectorPhotoSource(for: frameID)).source
        let defaultTarget = model.inspectorPhotoTarget(stockID: model.defaultStockID)
        let expectedDefault = try #require(try await worker.renderInspectorPhoto(
            source: source,
            options: defaultTarget.options,
            crop: defaultTarget.crop,
            maxLongEdge: StockInspector.photoMaxLongEdge
        ))

        let actualBytes = try pixelBytes(of: try #require(inspector.defaultPhotoImage))
        let expectedBytes = try pixelBytes(of: expectedDefault)
        #expect(actualBytes == expectedBytes)

        // When the default film itself is selected, photoImage is reused as defaultPhotoImage.
        inspector.selectedStockID = model.defaultStockID
        try await app.wait("default film selected") { inspector.renderedPhotoStockID == model.defaultStockID }
        #expect(inspector.photoImage === inspector.defaultPhotoImage)
    }
}
}

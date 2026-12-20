import Foundation
import Testing
@testable import FilmSimCore

// MARK: - LRUCache

@Test func lruEvictsLeastRecentlyUsed() {
    var cache = LRUCache<String, Int>(capacity: 2)
    cache.insert(1, for: "a")
    cache.insert(2, for: "b")
    cache.insert(3, for: "c")
    #expect(cache.count == 2)
    #expect(cache.peek("a") == nil)
    #expect(cache.peek("b") == 2)
    #expect(cache.peek("c") == 3)

    // Touching b makes c the LRU entry.
    #expect(cache.value(for: "b") == 2)
    cache.insert(4, for: "d")
    #expect(cache.peek("c") == nil)
    #expect(cache.peek("b") == 2)
    #expect(cache.peek("d") == 4)
}

@Test func lruPeekDoesNotTouchAndInsertReplaces() {
    var cache = LRUCache<String, Int>(capacity: 2)
    cache.insert(1, for: "a")
    cache.insert(2, for: "b")
    #expect(cache.peek("a") == 1) // no recency change: a stays LRU
    cache.insert(3, for: "c")
    #expect(cache.peek("a") == nil)

    // Re-inserting an existing key replaces the value, marks it MRU, and does not grow the cache.
    cache.insert(20, for: "b")
    #expect(cache.count == 2)
    cache.insert(4, for: "d")
    #expect(cache.peek("c") == nil)
    #expect(cache.peek("b") == 20)
}

@Test func lruSetCapacityEvictsAndZeroStoresNothing() {
    var cache = LRUCache<Int, String>(capacity: 3)
    cache.insert("one", for: 1)
    cache.insert("two", for: 2)
    cache.insert("three", for: 3)
    _ = cache.value(for: 1) // MRU order is now 2, 3, 1
    cache.setCapacity(1)
    #expect(cache.capacity == 1)
    #expect(cache.count == 1)
    #expect(cache.peek(1) == "one")

    cache.setCapacity(0)
    #expect(cache.count == 0)
    cache.insert("x", for: 9)
    #expect(cache.count == 0)
    #expect(cache.peek(9) == nil)

    var zero = LRUCache<Int, Int>(capacity: 0)
    zero.insert(1, for: 1)
    #expect(zero.count == 0)
    #expect(LRUCache<Int, Int>(capacity: -5).capacity == 0)
}

@Test func lruRemoval() {
    var cache = LRUCache<Int, Int>(capacity: 5)
    for i in 1...5 { cache.insert(i * 10, for: i) }
    #expect(cache.removeValue(for: 3) == 30)
    #expect(cache.removeValue(for: 3) == nil)
    #expect(cache.count == 4)
    cache.removeAll { $0 % 2 == 0 }
    #expect(cache.count == 2)
    #expect(cache.peek(1) == 10)
    #expect(cache.peek(5) == 50)
    #expect(cache.peek(2) == nil)
    // Removed keys leave no ghost entries in the recency order: filling up evicts only live keys.
    cache.insert(60, for: 6)
    cache.insert(70, for: 7)
    cache.insert(80, for: 8)
    cache.insert(90, for: 9)
    #expect(cache.count == 5)
    #expect(cache.peek(1) == nil)
    #expect(cache.peek(5) == 50)
}

// MARK: - DarkroomRecipe.renderOptions

@Test func recipeRenderOptionsRequiredFieldsOnlyUsesDefaults() {
    let recipe = DarkroomRecipe(id: "r", name: "R", stockID: "liminal_640t")
    let opts = recipe.renderOptions(grainMode: .crystal)
    var expected = RenderOptions(stockID: "liminal_640t")
    expected.grainMode = .crystal
    #expect(opts == expected)
    #expect(opts.whiteBalanceKelvin == nil)
    #expect(opts.whiteBalanceDuv == nil)
    #expect(opts.shutterSeconds == nil)
    #expect(opts.seed == 42)
    #expect(opts.illuminantPreset == .blackbodyDaylight)
    #expect(opts.halationModel == .fresnelFFT)
    #expect(opts.scannerProfile == .statusM)
    #expect(opts.lutInputSpace == .srgb)
}

@Test func recipeRenderOptionsCarriesEveryField() {
    let recipe = DarkroomRecipe(
        id: "r", name: "R", stockID: "some_stock",
        readout: .print(paperID: "paper_x"),
        gauge: .mediumFormat120,
        exposureEV: -0.7,
        whiteBalanceKelvin: 4300,
        whiteBalanceDuv: 0.012,
        illuminantPreset: .cieF2,
        opticalFilter: .wratten85B,
        viewingKelvin: 5000,
        scanContrast: 1.2,
        halationScale: 0.5,
        halationModel: .gaussianMultiBounce,
        chiefRayTilt: true,
        enableDIR: false,
        developerExhaustion: 0.3,
        shutterSeconds: 4,
        pushPullStops: 1.5,
        scannerProfile: .adx16,
        lutInputSpace: .cineonLog,
        callierSpecularity: 0.6,
        enlargerMtfSigmaMm: 0.002,
        enlargerFlare: 0.01,
        grainScale: 1.7,
        microDirStrength: 0.4,
        seed: 7
    )
    let opts = recipe.renderOptions(grainMode: .none)
    let expected = RenderOptions(
        stockID: "some_stock",
        readout: .print(paperID: "paper_x"),
        exposureEV: -0.7,
        whiteBalanceKelvin: 4300,
        whiteBalanceDuv: 0.012,
        illuminantPreset: .cieF2,
        opticalFilter: .wratten85B,
        viewingKelvin: 5000,
        halationScale: 0.5,
        halationModel: .gaussianMultiBounce,
        chiefRayTilt: true,
        gauge: .mediumFormat120,
        enableDIR: false,
        developerExhaustion: 0.3,
        shutterSeconds: 4,
        pushPullStops: 1.5,
        scannerProfile: .adx16,
        lutInputSpace: .cineonLog,
        callierSpecularity: 0.6,
        enlargerMtfSigmaMm: 0.002,
        enlargerFlare: 0.01,
        scanContrast: 1.2,
        grainMode: .none,
        grainScale: 1.7,
        microDirStrength: 0.4,
        seed: 7
    )
    #expect(opts == expected)
    #expect(recipe.renderOptions(grainMode: .fast).grainMode == .fast)
}

@Test func recipeRenderOptionsTintFollowsDarkroomWhiteBalanceRules() {
    // The darkroom only forwards tint for manual WB and drops ~zero tint.
    let nativeWithTint = DarkroomRecipe(id: "r", name: "R", stockID: "s", whiteBalanceKelvin: nil, whiteBalanceDuv: 0.02)
    #expect(nativeWithTint.renderOptions(grainMode: .fast).whiteBalanceDuv == nil)
    let manualZeroTint = DarkroomRecipe(id: "r", name: "R", stockID: "s", whiteBalanceKelvin: 5600, whiteBalanceDuv: 0)
    #expect(manualZeroTint.renderOptions(grainMode: .fast).whiteBalanceDuv == nil)
    let manualNoTint = DarkroomRecipe(id: "r", name: "R", stockID: "s", whiteBalanceKelvin: 5600)
    #expect(manualNoTint.renderOptions(grainMode: .fast).whiteBalanceKelvin == 5600)
    #expect(manualNoTint.renderOptions(grainMode: .fast).whiteBalanceDuv == nil)
}

// MARK: - Half-size decode reports the full-resolution size

private func sampleURL(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("samples/\(name)")
}

private func sampleExists(_ name: String) -> Bool {
    FileManager.default.fileExists(atPath: sampleURL(name).path)
}

private func checkHalfSizeMetadata(_ name: String) throws {
    let url = sampleURL(name)
    let full = try RawLoader.load(url: url)
    let half = try RawLoader.load(url: url, halfSize: true)
    #expect(full.metadata.fullWidth == nil && full.metadata.fullHeight == nil)
    #expect(half.width < full.width && half.height < full.height, "half-size did not take effect for \(name)")
    #expect(half.metadata.fullWidth == full.width)
    #expect(half.metadata.fullHeight == full.height)
    #expect((half.metadata.fullWidth ?? 0) > half.width)
    // Everything else in the metadata is identical apart from the peak value measured on different pixel data.
    var a = full.metadata
    var b = half.metadata
    a.peakLinearValue = nil; b.peakLinearValue = nil
    b.fullWidth = nil; b.fullHeight = nil
    #expect(a == b)
}

@Test(.enabled(if: sampleExists("sampleLarge.ARW")))
func halfSizeMetadataReportsFullSizeLargeARW() throws {
    try checkHalfSizeMetadata("sampleLarge.ARW")
}

@Test(.enabled(if: sampleExists("sampleLargeNightbck.ARW")))
func halfSizeMetadataReportsFullSizeNightARW() throws {
    try checkHalfSizeMetadata("sampleLargeNightbck.ARW")
}

@Test(.enabled(if: sampleExists("sampleiPhone.dng")))
func halfSizeMetadataReportsFullSizeiPhoneDNG() throws {
    try checkHalfSizeMetadata("sampleiPhone.dng")
}

import CryptoKit
import Foundation

/// Look changes as pure functions, so the Light Table can apply them to many photos with the same result as doing it
/// photo by photo in the Darkroom.
extension CatalogFrameEdit {
    public static let exposureRange: ClosedRange<Float> = -4...4

    /// Another film; everything else stays. (A nil white balance already means "the film's own".)
    public func applyingStock(_ stockID: String) -> CatalogFrameEdit {
        var result = self
        result.settings.stockID = stockID
        return result
    }

    /// A recipe replaces every setting it holds; decode and highlight modes stay, and so does the seed if the recipe has none.
    public func applyingRecipe(_ recipe: DarkroomRecipe) -> CatalogFrameEdit {
        var settings = recipe
        settings.schemaVersion = 1
        settings.id = self.settings.id
        settings.name = self.settings.name
        settings.author = nil
        settings.description = nil
        settings.seed = recipe.seed ?? self.settings.seed
        var result = self
        result.settings = settings.withDefaultsAsNil()
        return result
    }

    public func adjustingExposure(by ev: Float) -> CatalogFrameEdit {
        var result = self
        let range = Self.exposureRange
        result.settings.exposureEV = min(max(settings.exposureEV + ev, range.lowerBound), range.upperBound)
        return result
    }

    /// `pasted(onto:)`, but the target keeps its own exposure and white balance (including how the RAW was balanced).
    public func pastedWithoutExposureAndWB(onto target: CatalogFrameEdit) -> CatalogFrameEdit {
        var result = pasted(onto: target)
        result.settings.exposureEV = target.settings.exposureEV
        result.settings.whiteBalanceKelvin = target.settings.whiteBalanceKelvin
        result.settings.whiteBalanceDuv = target.settings.whiteBalanceDuv
        result.settings.illuminantPreset = target.settings.illuminantPreset
        result.decodeMode = target.decodeMode
        return result
    }

    /// Identifies the look a thumbnail shows. Equal edits give equal keys in every launch.
    public var previewKey: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self) else { return "" }
        return SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

extension DarkroomRecipe {
    /// Optional values equal to their default become nil, which is how the Darkroom stores them.
    func withDefaultsAsNil() -> DarkroomRecipe {
        var r = self
        if r.whiteBalanceKelvin == nil || abs(r.whiteBalanceDuv ?? 0) <= 1e-5 { r.whiteBalanceDuv = nil }
        if r.illuminantPreset == .blackbodyDaylight { r.illuminantPreset = nil }
        if r.opticalFilter == OpticalFilter.none { r.opticalFilter = nil }
        if r.halationModel == .fresnelFFT { r.halationModel = nil }
        if r.chiefRayTilt == false { r.chiefRayTilt = nil }
        if (r.developerExhaustion ?? 0) <= 1e-4 { r.developerExhaustion = nil }
        if abs(r.pushPullStops ?? 0) <= 1e-4 { r.pushPullStops = nil }
        if r.scannerProfile == .statusM { r.scannerProfile = nil }
        if r.lutInputSpace == .srgb { r.lutInputSpace = nil }
        if (r.callierSpecularity ?? 0) <= 1e-4 { r.callierSpecularity = nil }
        if (r.enlargerMtfSigmaMm ?? 0) <= 1e-5 { r.enlargerMtfSigmaMm = nil }
        if (r.enlargerFlare ?? 0) <= 1e-5 { r.enlargerFlare = nil }
        if (r.microDirStrength ?? 0) <= 1e-4 { r.microDirStrength = nil }
        return r
    }
}

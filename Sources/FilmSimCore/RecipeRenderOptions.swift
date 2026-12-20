import Foundation

extension DarkroomRecipe {
    /// `RenderOptions` equivalent to applying this recipe to the darkroom: the same nil -> default rules as the app's
    /// `assignParameters(from:)`, then read back the way `currentPreviewOptions` does.
    ///
    /// - `whiteBalanceKelvin == nil` means stock-native WB, in which case `whiteBalanceDuv` is ignored (the darkroom
    ///   resets tint to 0 and only forwards it for manual WB). With manual WB, a tint within 1e-5 of zero becomes `nil`.
    /// - `shutterSeconds == nil` -> auto (EXIF); `seed == nil` -> 42.
    public func renderOptions(grainMode: GrainMode) -> RenderOptions {
        let manualDuv = whiteBalanceKelvin != nil ? (whiteBalanceDuv ?? 0) : 0
        return RenderOptions(
            stockID: stockID,
            readout: readout,
            exposureEV: exposureEV,
            whiteBalanceKelvin: whiteBalanceKelvin,
            whiteBalanceDuv: abs(manualDuv) > 1e-5 ? manualDuv : nil,
            illuminantPreset: illuminantPreset ?? .blackbodyDaylight,
            opticalFilter: opticalFilter ?? .none,
            viewingKelvin: viewingKelvin,
            halationScale: halationScale,
            halationModel: halationModel ?? .fresnelFFT,
            chiefRayTilt: chiefRayTilt ?? false,
            gauge: gauge,
            enableDIR: enableDIR,
            developerExhaustion: developerExhaustion ?? 0,
            shutterSeconds: shutterSeconds,
            pushPullStops: pushPullStops ?? 0,
            scannerProfile: scannerProfile ?? .statusM,
            lutInputSpace: lutInputSpace ?? .srgb,
            callierSpecularity: callierSpecularity ?? 0,
            enlargerMtfSigmaMm: enlargerMtfSigmaMm ?? 0,
            enlargerFlare: enlargerFlare ?? 0,
            scanContrast: scanContrast,
            grainMode: grainMode,
            grainScale: grainScale,
            microDirStrength: microDirStrength ?? 0,
            seed: seed ?? 42
        )
    }
}

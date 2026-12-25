import Foundation

public enum FilmKind: String, Codable, Sendable {
    case colorNegative
    case bwNegative
    case colorReversal
}

/// Silver halide crystal habit (outer grain shape) shown in the 3D cutaway.
/// The AgBr lattice is always rock-salt cubic; the habit depends on how the emulsion was grown.
public enum GrainHabit: String, Codable, Sendable {
    /// Twinned {111} plates with hexagonal, triangular or truncated-triangle outlines (T-Grain, Sigma, T-Max, Delta).
    case tabular
    /// {100} cubes (conventional B&W such as Tri-X / HP5+, many papers).
    case cubic
    /// {111} octahedra (classic fast negative emulsions).
    case octahedral

    /// GPU code passed to `Microscope3D.metal` (0 = tabular, 1 = cubic, 2 = octahedral).
    public var gpuCode: UInt32 {
        switch self {
        case .tabular: return 0
        case .cubic: return 1
        case .octahedral: return 2
        }
    }
}

/// Physical viewing / optical readout geometry of a print medium.
public enum PrintMediaType: String, Codable, Sendable {
    /// Transmissive projection print (e.g., Kodak Vision 2383 cinema release print).
    case transmissivePrint
    /// Reflective paper coated with dye-bearing gelatin over diffuse white base (e.g., RA-4 Endura),
    /// evaluated with a Clapper–Yule-type multiple internal reflection formula.
    case reflectivePaper
}

/// Optical parameters of the reflective print formula: Clapper–Yule-type internal reflection with constant path lengths. It is simpler
/// than the Williams & Clapper (1953) model this type is named after, which integrates over the ray angles.
public struct WilliamsClapperParams: Sendable, Equatable {
    /// Air–gelatin first-surface Fresnel reflectance at normal incidence (n ≈ 1.53 → ~0.044).
    public var r1: Float
    /// Diffuse internal reflectance at the gelatin–air boundary including TIR (n ≈ 1.53 → ~0.600).
    public var r2: Float
    /// Fraction of first-surface specular reflection entering the viewer/densitometer (0.0 for 45°/0° glossy exclusion).
    public var specularFraction: Float

    public init(r1: Float = 0.044, r2: Float = 0.600, specularFraction: Float = 0.0) {
        self.r1 = r1
        self.r2 = r2
        self.specularFraction = specularFraction
    }

    public var rSpec: Float { r1 * specularFraction }
    public var transmissionScale: Float { (1.0 - r1) * (1.0 - r2) }

    /// Solves the bare diffuse paper-base reflectance `R_g(λ)` so unexposed paper (`T = 1`)
    /// reproduces `10^-baseDensity[i]` under the same multiple internal reflection.
    public func bareBaseReflectance(fromBaseDensity baseDensity: [Float]) -> [Float] {
        let a = Double(transmissionScale)
        let r2d = Double(r2)
        let rSpecD = Double(rSpec)
        return baseDensity.map { d in
            let r0 = max(pow(10.0, -max(Double(d), 0.0)) - rSpecD, 1e-6)
            let rg = r0 / max(a + r2d * r0, 1e-9)
            return Float(min(max(rg, 1e-6), 0.995))
        }
    }
}

/// Physical on-lens color-conversion / light-balancing optical filter baked spectrally into `sensWeighted[81]`.
public enum OpticalFilter: String, Codable, Sendable, CaseIterable {
    case none = "none"
    /// Kodak Wratten 85B amber conversion filter (+131 mireds: 5500 K daylight -> 3200 K tungsten).
    case wratten85B = "85b"
    /// Kodak Wratten 85 amber conversion filter (+112 mireds: 5500 K daylight -> 3400 K tungsten).
    case wratten85 = "85"
    /// Kodak Wratten 80A deep blue conversion filter (-131 mireds: 3200 K tungsten -> 5500 K daylight).
    case wratten80A = "80a"
    /// Kodak Wratten 81EF warming light-balancing filter (+52 mireds).
    case wratten81EF = "81ef"
    /// Kodak Wratten 82C cooling light-balancing filter (-45 mireds).
    case wratten82C = "82c"

    public var displayName: String {
        switch self {
        case .none: return "None"
        case .wratten85B: return "Wratten 85B (Day→3200K)"
        case .wratten85: return "Wratten 85 (Day→3400K)"
        case .wratten80A: return "Wratten 80A (3200K→Day)"
        case .wratten81EF: return "Wratten 81EF (Warm)"
        case .wratten82C: return "Wratten 82C (Cool)"
        }
    }

    /// Physical mired (MK^-1) color-temperature shift (+ warms / reduces K, - cools / raises K).
    public var miredShift: Double {
        switch self {
        case .none: return 0.0
        case .wratten85B: return 131.0
        case .wratten85: return 112.0
        case .wratten80A: return -131.0
        case .wratten81EF: return 52.0
        case .wratten82C: return -45.0
        }
    }
}

/// Measured CIE 15:2018 scene illuminant SPD presets baked directly into `sensWeighted[81]` (0 ms GPU).
public enum SceneIlluminantPreset: String, Codable, Sendable, CaseIterable {
    /// Continuous Planckian blackbody / CIE D-series controlled by Kelvin & Δuv (default).
    case blackbodyDaylight = "auto"
    /// CIE FL2: Cool White Fluorescent (~4230 K).
    case cieF2 = "f2"
    /// CIE FL7: Broadband Daylight Fluorescent (~6500 K).
    case cieF7 = "f7"
    /// CIE FL11: Narrow Tri-Band Fluorescent (~4000 K, classic cinema green-spike tint).
    case cieF11 = "f11"
    /// CIE LED-B1: Warm Phosphor White LED (~2733 K).
    case ledWarm = "led_warm"
    /// CIE LED-B4: Cool Phosphor White LED (~5110 K).
    case ledCool = "led_cool"
    /// CIE LED-RGB1: Narrowband RGB LED (~2840 K).
    case ledRGB = "led_rgb"
    /// CIE HP1: High-Pressure Sodium streetlamp (~1959 K).
    case highPressureSodium = "hps"
    /// CIE HP4: Metal Halide arc discharge (~4000 K).
    case metalHalide = "metal_halide"

    public var displayName: String {
        switch self {
        case .blackbodyDaylight: return "Kelvin / Daylight"
        case .cieF2: return "CIE F2 Fluorescent (4230K)"
        case .cieF7: return "CIE F7 Daylight Fluor (6500K)"
        case .cieF11: return "CIE F11 Tri-Band Fluor (4000K)"
        case .ledWarm: return "Warm Phosphor LED (2730K)"
        case .ledCool: return "Cool Phosphor LED (5110K)"
        case .ledRGB: return "RGB Narrowband LED"
        case .highPressureSodium: return "High-Pressure Sodium (1960K)"
        case .metalHalide: return "Metal Halide Arc (4000K)"
        }
    }
}

/// Spectral densitometry / virtual film scanner filter profile.
public enum ScannerProfile: String, Codable, Sendable, CaseIterable {
    /// ISO 5-3 Status M color-negative densitometer response (standard C-41 / ECN-2).
    case statusM = "status_m"
    /// SMPTE ST 2065-2 Academy Printing Density (APD) motion-picture film scanner spectral sensitivities.
    case smpteAPD = "apd"
    /// APD spectral sensitivities + the channel scales and CDD→CID matrix of the Academy's ADX-to-ACES transform (not a full ADX16 decode).
    case adx16 = "adx16"
    /// Legacy synthetic Gaussian filters peaked at 640 / 540 / 450 nm (pre-5.10 compatibility).
    case legacyGaussian = "gaussian"

    public var displayName: String {
        switch self {
        case .statusM: return "ISO Status M"
        case .smpteAPD: return "SMPTE APD"
        case .adx16: return "ACES ADX16"
        case .legacyGaussian: return "Legacy Gaussian"
        }
    }
}

/// Input transfer encoding fed into a user 3D `.cube` print/display LUT (`ReadoutMode.lut`).
public enum CubeLUTInputSpace: String, Codable, Sendable, CaseIterable {
    /// Display-referred sRGB OETF [0, 1] (default for creative/display .cube LUTs).
    case srgb = "srgb"
    /// Kodak Cineon 10-bit Log printing density `(95 + D_print / 0.002) / 1023` (for 2383 film print LUTs).
    case cineonLog = "cineon_log"
    /// SMPTE ST 2065-3 ADX10 printing density encoding `[0, 1]`.
    case adx10 = "adx10"
    /// Direct linear scene-referred input `[DOMAIN_MIN, DOMAIN_MAX]`.
    case linear = "linear"

    public var displayName: String {
        switch self {
        case .srgb: return "sRGB Display"
        case .cineonLog: return "Cineon 10-bit Log"
        case .adx10: return "SMPTE ADX10 Log"
        case .linear: return "Linear"
        }
    }

    public var shaderCode: Float {
        switch self {
        case .srgb: return 0.0
        case .cineonLog: return 1.0
        case .adx10: return 2.0
        case .linear: return 3.0
        }
    }
}

/// Physical optical model for film-base halation backscatter.
public enum HalationModel: String, Codable, Sendable, CaseIterable {
    /// 2D Fresnel Total-Internal-Reflection + Beer–Lambert + Mie-scatter PSF via quarter-res Metal FFT.
    case fresnelFFT = "fresnel_fft"
    /// Classic 3-bounce geometric Gaussian pyramid.
    case gaussianMultiBounce = "gaussian"

    public var displayName: String {
        switch self {
        case .fresnelFFT: return "Fresnel-TIR FFT"
        case .gaussianMultiBounce: return "Gaussian Multi-Bounce"
        }
    }
}

public enum FilmGauge: String, Codable, Sendable, CaseIterable {
    case halfFrame = "half"
    case fullFrame35mm = "35mm"
    case mediumFormat120 = "120"
    case largeFormat4x5 = "4x5"

    /// Long-edge physical frame dimension in millimeters.
    public var longEdgeMm: Float {
        switch self {
        case .halfFrame: return 24.0
        case .fullFrame35mm: return 36.0
        case .mediumFormat120: return 56.0
        case .largeFormat4x5: return 120.0
        }
    }
}

public enum ReadoutMode: Hashable, Sendable, Codable {
    case scanner
    case print(paperID: String)
    case lut(id: String)
    case negative

    public static let print2383 = ReadoutMode.print(paperID: "kodak_2383")
    public static let printRA4 = ReadoutMode.print(paperID: "ra4_endura")

    public var rawValue: String {
        switch self {
        case .scanner:
            return "scanner"
        case .negative:
            return "negative"
        case let .print(paperID):
            if paperID == "kodak_2383" { return "print2383" }
            if paperID == "ra4_endura" { return "print_ra4" }
            return "print:\(paperID)"
        case let .lut(id):
            return "lut:\(id)"
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "scanner":
            self = .scanner
        case "negative":
            self = .negative
        case "print2383":
            self = .print2383
        case "print_ra4":
            self = .printRA4
        default:
            if rawValue.hasPrefix("print:") {
                let id = String(rawValue.dropFirst("print:".count))
                guard !id.isEmpty else { return nil }
                self = .print(paperID: id)
            } else if rawValue.hasPrefix("lut:") {
                let id = String(rawValue.dropFirst("lut:".count))
                guard !id.isEmpty else { return nil }
                self = .lut(id: id)
            } else {
                return nil
            }
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let mode = ReadoutMode(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid readout mode '\(raw)'")
        }
        self = mode
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var isScannerLike: Bool {
        switch self {
        case .scanner, .lut: return true
        case .print, .negative: return false
        }
    }
}

public struct EmulsionOptics: Codable, Sendable {
    public var mtfCoreSigmaMm: Float
    public var mtfScatterWeight: Float
    /// Optional per-channel [R, G, B] core scattering Gaussian sigma (mm).
    /// When omitted, falls back to scalar `mtfCoreSigmaMm` across all 3 channels.
    public var mtfCoreSigmaMmRGB: [Float]?
    /// Optional per-channel [R, G, B] wide turbidity flare Gaussian sigma (mm).
    public var mtfFlareSigmaMmRGB: [Float]?
    /// Optional per-channel [R, G, B] wide turbidity flare weights in [0, 1].
    public var mtfFlareWeightRGB: [Float]?
    /// Multi-bounce halation intensity per [R, G, B] layer.
    public var halationStrength: [Float]
    /// Size of the halo, set by the thickness `d` of the film base: `2 * d * tan(theta_c) / 0.54`, or 3.353 * d, with the critical
    /// angle `sin(theta_c) = 1 / 1.49` of acetate. The halo's ring starts at 0.54 times this radius (`2 * d * tan(theta_c)`).
    public var halationRadiusMm: Float
    public var halationBounceDecay: Float

    public init(
        mtfCoreSigmaMm: Float,
        mtfScatterWeight: Float,
        mtfCoreSigmaMmRGB: [Float]? = nil,
        mtfFlareSigmaMmRGB: [Float]? = nil,
        mtfFlareWeightRGB: [Float]? = nil,
        halationStrength: [Float],
        halationRadiusMm: Float,
        halationBounceDecay: Float
    ) {
        self.mtfCoreSigmaMm = mtfCoreSigmaMm
        self.mtfScatterWeight = mtfScatterWeight
        self.mtfCoreSigmaMmRGB = mtfCoreSigmaMmRGB
        self.mtfFlareSigmaMmRGB = mtfFlareSigmaMmRGB
        self.mtfFlareWeightRGB = mtfFlareWeightRGB
        self.halationStrength = halationStrength
        self.halationRadiusMm = halationRadiusMm
        self.halationBounceDecay = halationBounceDecay
    }

    public var resolvedCoreSigmaMm: SIMD3<Float> {
        if let rgb = mtfCoreSigmaMmRGB, rgb.count == 3 {
            return SIMD3<Float>(rgb[0], rgb[1], rgb[2])
        }
        return SIMD3<Float>(repeating: mtfCoreSigmaMm)
    }

    public var resolvedFlareSigmaMm: SIMD3<Float> {
        if let rgb = mtfFlareSigmaMmRGB, rgb.count == 3 {
            return SIMD3<Float>(rgb[0], rgb[1], rgb[2])
        }
        return .zero
    }

    public var resolvedFlareWeight: SIMD3<Float> {
        if let rgb = mtfFlareWeightRGB, rgb.count == 3 {
            return SIMD3<Float>(rgb[0], rgb[1], rgb[2])
        }
        return .zero
    }
}

public struct DIRCouplers: Codable, Sendable {
    /// 3x3 total uniform steady-state inhibition matrix (row = affected layer, col = donor layer).
    /// Diagonal entries represent intra-layer Eberhard self-inhibition; off-diagonal entries represent
    /// inter-layer DIR coupler cross-inhibition.
    public var matrix: [[Float]]
    /// Inter-layer DIR diffusion sigma (mm, typically 6–15 um). Also used for intra-layer when
    /// `intraDiffusionSigmaMm` is omitted.
    public var diffusionSigmaMm: Float
    /// Optional wider intra-layer Eberhard CSF diffusion sigma (mm, typically 25–60 um),
    /// producing physical >100% mid-frequency MTF acutance overshoot.
    public var intraDiffusionSigmaMm: Float?

    public init(matrix: [[Float]], diffusionSigmaMm: Float, intraDiffusionSigmaMm: Float? = nil) {
        self.matrix = matrix
        self.diffusionSigmaMm = diffusionSigmaMm
        self.intraDiffusionSigmaMm = intraDiffusionSigmaMm
    }

    /// Resolved intra-layer Eberhard diffusion sigma (mm).
    public var resolvedIntraDiffusionSigmaMm: Float {
        intraDiffusionSigmaMm ?? diffusionSigmaMm
    }

    /// True when intra-layer Eberhard inhibition uses a distinct diffusion radius from inter-layer DIR.
    public var hasSeparateIntraDiffusion: Bool {
        guard let intra = intraDiffusionSigmaMm else { return false }
        return abs(intra - diffusionSigmaMm) > 1e-6
    }
}

public struct ReciprocityProfile: Codable, Sendable {
    /// Low-intensity reciprocity failure onset in seconds (exposures <= onsetSeconds have zero low-intensity RLF).
    public var onsetSeconds: Float
    /// Per-channel [R, G, B] low-intensity power-law (Schwarzschild-type) slopes (log10 E loss per decade past onset).
    public var lowIntensityExponents: [Float]
    /// Optional high-intensity reciprocity failure onset in seconds (default 1e-4 s = 1/10000 s).
    public var highOnsetSeconds: Float?
    /// Optional per-channel [R, G, B] high-intensity slopes (default [0.06, 0.06, 0.06]).
    public var highIntensityExponents: [Float]?
    /// Pixel-wise irradiance coupling factor alpha in [0, 1] (default 0.35: shadows lose more than highlights).
    public var intensityCoupling: Float?

    public init(
        onsetSeconds: Float = 0.5,
        lowIntensityExponents: [Float],
        highOnsetSeconds: Float? = 1e-4,
        highIntensityExponents: [Float]? = nil,
        intensityCoupling: Float? = 0.35
    ) {
        self.onsetSeconds = onsetSeconds
        self.lowIntensityExponents = lowIntensityExponents
        self.highOnsetSeconds = highOnsetSeconds
        self.highIntensityExponents = highIntensityExponents
        self.intensityCoupling = intensityCoupling
    }
}

public struct PushPullCurve: Codable, Sendable {
    /// Nominal push/pull stops (e.g. -1.0, 0.0, +1.0, +2.0).
    public var stops: Float
    public var hdLogE: [[Float]]
    public var hdDensity: [[Float]]
}

public struct GrainProfile: Codable, Sendable {
    /// Target manufacturer 48-micron circular aperture RMS granularity (1000 * sigma_D) at a net density of 1.0.
    /// For a slide this is read as visual density through all dyes; with `targetRMS48PerLayer` it is the green layer's.
    /// The renderer doesn't read either target: `crystalsPerSqUm` and `channelCrystalScale` are fitted to them.
    public var targetRMS48: Float
    /// Optional [R, G, B] targets for color negatives, whose data sheets plot one granularity curve per Status M reading.
    public var targetRMS48PerLayer: [Float]?
    /// Maximum density fraction contributed by [Fast, Mid, Slow] emulsion sublayers (sums to 1.0).
    public var sublayerWeights: [Float]
    /// Relative photographic speed multipliers for [Fast, Mid, Slow] sublayers.
    public var sublayerSpeeds: [Float]
    /// Physical silver-halide crystal densities (crystals / um^2) per channel for [Fast, Mid, Slow].
    public var crystalsPerSqUm: [Float]
    /// Mean grain / dye-cloud characteristic radius (um) for [Fast, Mid, Slow].
    /// For color negatives this is the constant k of the exponential dye cloud; for B&W, the silver disk radius.
    public var cloudRadiusUm: [Float]
    /// Coupler-pool saturation ratio relative to sublayer D_max (color negatives; 0 = metallic silver / no coupler pool).
    public var couplerPoolRatio: Float
    /// Log-normal size spread sigma for natural grain polymorphism.
    public var sizeSpread: Float
    /// Optional per-channel [R, G, B] crystal density multipliers calibrated against datasheet rms_curve (default [1, 1, 1]).
    public var channelCrystalScale: [Float]?
    /// Optional per-channel [R, G, B] dye-cloud radius multipliers (default [1, 1, 1]).
    public var channelRadiusScale: [Float]?
    /// Optional datasheet RMS granularity vs optical density slope calibration hint.
    public var rmsDensitySlope: Float?

    public var resolvedChannelCrystalScale: SIMD3<Float> {
        if let s = channelCrystalScale, s.count == 3 {
            return SIMD3<Float>(s[0], s[1], s[2])
        }
        return SIMD3<Float>(1, 1, 1)
    }

    public var resolvedChannelRadiusScale: SIMD3<Float> {
        if let s = channelRadiusScale, s.count == 3 {
            return SIMD3<Float>(s[0], s[1], s[2])
        }
        return SIMD3<Float>(1, 1, 1)
    }
}

public struct FilmStockProfile: Codable, Sendable {
    public var schemaVersion: Int?
    public var id: String
    public var name: String
    public var author: String?
    public var description: String?
    public var license: String?
    public var kind: FilmKind
    public var iso: Int
    public var balancedKelvin: Float
    public var midGrayLogE: Float
    /// Optional explicit backing hint for the 3D cutaway (if nil, inferred from `kind` and red halation).
    public var hasRemjet: Bool?
    /// Explicit marker for cinema stocks whose carbon remjet backing has been removed.
    public var remjetRemoved: Bool?
    /// Optional explicit crystal habit for the 3D cutaway (if nil, cubic for B&W and tabular for color).
    public var grainHabit: GrainHabit?
    /// Linear spectral sensitivities [3][81] (R, G, B; identical for B&W).
    public var sensitivity: [[Float]]
    /// Characteristic curve log10(E) knots [3][N].
    public var hdLogE: [[Float]]
    /// Characteristic curve optical density knots [3][N].
    public var hdDensity: [[Float]]
    /// Base + orange mask spectral density [81].
    public var baseDensity: [Float]
    /// Unit dye spectral density [3][81] (C, M, Y; [silver, 0, 0] for B&W).
    public var dyeDensity: [[Float]]
    public var optics: EmulsionOptics
    public var dirCouplers: DIRCouplers
    public var grain: GrainProfile
    /// Optional per-channel power-law reciprocity failure parameters (defaults to estimates by `kind`).
    public var reciprocity: ReciprocityProfile?
    /// Optional multi-development-time datasheet H&D curves for push/pull interpolation.
    public var pushPullCurves: [PushPullCurve]?

    public var resolvedHasRemjet: Bool {
        if remjetRemoved == true { return false }
        return hasRemjet ?? (kind != .bwNegative && optics.halationStrength[0] <= 0.03)
    }

    public var resolvedGrainHabit: GrainHabit {
        grainHabit ?? ((kind == .bwNegative) ? .cubic : .tabular)
    }

    public var resolvedReciprocity: ReciprocityProfile {
        if let r = reciprocity { return r }
        switch kind {
        case .bwNegative:
            // Kodak F-4017 (Tri-X): +1, +2, +3 stops at 1, 10, 100 s; none from 1/10 to 1/1000 s; +1/2, +1 at 1/10,000, 1/100,000 s.
            return ReciprocityProfile(
                onsetSeconds: 0.1,
                lowIntensityExponents: [0.335, 0.335, 0.335],
                highOnsetSeconds: 1e-3,
                highIntensityExponents: [0.144, 0.144, 0.144],
                intensityCoupling: 0.35
            )
        case .colorNegative:
            // Kodak H-1-5219t (500T): none to 1 s; +1 stop and CC10R at 10 s, so red loses 1 stop, green and blue 2/3.
            return ReciprocityProfile(
                onsetSeconds: 1.0,
                lowIntensityExponents: [0.332, 0.214, 0.214],
                highOnsetSeconds: 1e-4,
                highIntensityExponents: [0.06, 0.05, 0.07],
                intensityCoupling: 0.35
            )
        case .colorReversal:
            // Kodak E-4000 (E100): none from 1/10,000 to 10 s; CC10R at 120 s, so red loses 1/3 stop.
            return ReciprocityProfile(
                onsetSeconds: 10.0,
                lowIntensityExponents: [0.0945, 0.0, 0.0],
                highOnsetSeconds: 1e-4,
                highIntensityExponents: [0.05, 0.04, 0.06],
                intensityCoupling: 0.30
            )
        }
    }

    /// Upper limits for values that size a blur, a buffer or a loop; far above any real film, so that a bad file is refused instead of
    /// crashing or stalling the renderer.
    enum Limit {
        static let blurSigmaMm: Float = 0.5
        static let halationRadiusMm: Float = 20
        /// Of all layers together. Rendering time grows with it: Portra 400 has 50.
        static let crystalsPerSqUm: Float = 1000
        static let cloudRadiusUm: Float = 10
        static let sizeSpread: Float = 0.6
        /// Crystals per µm² times the square of their radius: how many clouds lie over each point.
        static let cloudOverlap: Float = 100
        static let curveKnots = 4096
        static let pushPullCurves = 64
    }

    private func checkLimits() throws {
        func check(_ name: String, _ values: [Float]?, _ limit: Float, _ unit: String) throws {
            guard (values ?? []).allSatisfy({ $0 <= limit }) else {
                throw AddonError.invalidProfile("Stock '\(id)' \(name) must be at most \(limit.formatted())\(unit).")
            }
        }
        try check("mtfCoreSigmaMm", [optics.mtfCoreSigmaMm], Limit.blurSigmaMm, " mm")
        try check("mtfCoreSigmaMmRGB", optics.mtfCoreSigmaMmRGB, Limit.blurSigmaMm, " mm")
        try check("mtfFlareSigmaMmRGB", optics.mtfFlareSigmaMmRGB, Limit.blurSigmaMm, " mm")
        try check("halationRadiusMm", [optics.halationRadiusMm], Limit.halationRadiusMm, " mm")
        try check("diffusionSigmaMm", [dirCouplers.diffusionSigmaMm], Limit.blurSigmaMm, " mm")
        try check("intraDiffusionSigmaMm", dirCouplers.intraDiffusionSigmaMm.map { [$0] }, Limit.blurSigmaMm, " mm")
        try check("grain.cloudRadiusUm", grain.cloudRadiusUm, Limit.cloudRadiusUm, " µm")
        try check("grain.sizeSpread", [grain.sizeSpread], Limit.sizeSpread, "")
        let one = SIMD3<Float>(1, 1, 1)
        let (count, radius) = kind == .bwNegative ? (one, one) : (grain.resolvedChannelCrystalScale, grain.resolvedChannelRadiusScale)
        let total = grain.crystalsPerSqUm.reduce(0, +) * (kind == .bwNegative ? 1 : count.sum())
        guard total <= Limit.crystalsPerSqUm else {
            throw AddonError.invalidProfile("Stock '\(id)' grain.crystalsPerSqUm must add up to at most \(Limit.crystalsPerSqUm.formatted()) per µm² over all layers.")
        }
        let channelOverlap = (count * radius * radius).max()
        let overlap = zip(grain.crystalsPerSqUm, grain.cloudRadiusUm).map { $0 * $1 * $1 * channelOverlap }
        guard overlap.allSatisfy({ $0 <= Limit.cloudOverlap }) else {
            throw AddonError.invalidProfile("Stock '\(id)' has too many crystals for their size: grain.crystalsPerSqUm × cloudRadiusUm² must be at most \(Limit.cloudOverlap.formatted()).")
        }
        guard (pushPullCurves ?? []).count <= Limit.pushPullCurves else {
            throw AddonError.invalidProfile("Stock '\(id)' pushPullCurves must have at most \(Limit.pushPullCurves) curves.")
        }
    }

    public func validate() throws {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AddonError.invalidProfile("Stock 'id' must not be empty.")
        }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AddonError.invalidProfile("Stock 'name' must not be empty.")
        }
        guard iso > 0 else {
            throw AddonError.invalidProfile("Stock '\(id)' iso must be > 0.")
        }
        guard balancedKelvin.isFinite && balancedKelvin >= 1000 && balancedKelvin <= 25000 else {
            throw AddonError.invalidProfile("Stock '\(id)' balancedKelvin must be in 1000...25000.")
        }
        guard midGrayLogE.isFinite else {
            throw AddonError.invalidProfile("Stock '\(id)' midGrayLogE must be finite.")
        }
        if hasRemjet == true && remjetRemoved == true {
            throw AddonError.invalidProfile("Stock '\(id)' cannot have both hasRemjet and remjetRemoved set to true.")
        }
        guard sensitivity.count == 3 else {
            throw AddonError.invalidProfile("Stock '\(id)' sensitivity must have 3 channels.")
        }
        for ch in 0..<3 {
            guard sensitivity[ch].count == Spectral.bandCount else {
                throw AddonError.invalidProfile("Stock '\(id)' sensitivity[\(ch)] must have \(Spectral.bandCount) bands.")
            }
            guard sensitivity[ch].allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                throw AddonError.invalidProfile("Stock '\(id)' sensitivity[\(ch)] must be finite and >= 0.")
            }
        }
        guard baseDensity.count == Spectral.bandCount, baseDensity.allSatisfy({ $0.isFinite }) else {
            throw AddonError.invalidProfile("Stock '\(id)' baseDensity must have \(Spectral.bandCount) finite bands.")
        }
        guard dyeDensity.count == 3 else {
            throw AddonError.invalidProfile("Stock '\(id)' dyeDensity must have 3 channels.")
        }
        for ch in 0..<3 {
            guard dyeDensity[ch].count == Spectral.bandCount, dyeDensity[ch].allSatisfy({ $0.isFinite }) else {
                throw AddonError.invalidProfile("Stock '\(id)' dyeDensity[\(ch)] must have \(Spectral.bandCount) finite bands.")
            }
        }
        try FilmStockProfile.validateHDCurves(id: id, logE: hdLogE, density: hdDensity)

        guard optics.mtfCoreSigmaMm.isFinite && optics.mtfCoreSigmaMm >= 0,
              optics.mtfScatterWeight.isFinite && optics.mtfScatterWeight >= 0 && optics.mtfScatterWeight <= 1,
              optics.halationStrength.count == 3 && optics.halationStrength.allSatisfy({ $0.isFinite && $0 >= 0 }),
              optics.halationRadiusMm.isFinite && optics.halationRadiusMm >= 0,
              optics.halationBounceDecay.isFinite && optics.halationBounceDecay >= 0 && optics.halationBounceDecay < 1 else {
            throw AddonError.invalidProfile("Stock '\(id)' has invalid optics parameters.")
        }
        if let rgb = optics.mtfCoreSigmaMmRGB {
            guard rgb.count == 3 && rgb.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                throw AddonError.invalidProfile("Stock '\(id)' mtfCoreSigmaMmRGB must have 3 finite non-negative values.")
            }
        }
        if let rgb = optics.mtfFlareSigmaMmRGB {
            guard rgb.count == 3 && rgb.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                throw AddonError.invalidProfile("Stock '\(id)' mtfFlareSigmaMmRGB must have 3 finite non-negative values.")
            }
        }
        if let rgb = optics.mtfFlareWeightRGB {
            guard rgb.count == 3 && rgb.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) else {
                throw AddonError.invalidProfile("Stock '\(id)' mtfFlareWeightRGB must have 3 values in 0...1.")
            }
        }
        guard dirCouplers.matrix.count == 3,
              dirCouplers.matrix.allSatisfy({ $0.count == 3 && $0.allSatisfy({ $0.isFinite }) }),
              dirCouplers.diffusionSigmaMm.isFinite && dirCouplers.diffusionSigmaMm >= 0 else {
            throw AddonError.invalidProfile("Stock '\(id)' has invalid dirCouplers parameters.")
        }
        if let intra = dirCouplers.intraDiffusionSigmaMm {
            guard intra.isFinite && intra >= 0 else {
                throw AddonError.invalidProfile("Stock '\(id)' intraDiffusionSigmaMm must be finite and >= 0.")
            }
        }
        let rawHD = FilmStockLibrary.bakeHD(logE: hdLogE, density: hdDensity, resolution: 64)
        let dirShifted = FilmStockLibrary.computeDIRShiftedKnots(rawTable: rawHD, dirMatrix: dirCouplers.matrix)
        for ch in 0..<3 {
            guard dirShifted.xs[ch].count >= 2 else {
                throw AddonError.invalidProfile("Stock '\(id)' dirCouplers.matrix collapses channel \(ch) H&D precompensation below 2 monotonic knots.")
            }
        }
        guard grain.targetRMS48.isFinite && grain.targetRMS48 >= 0,
              grain.sublayerWeights.count == 3 && grain.sublayerWeights.allSatisfy({ $0.isFinite && $0 >= 0 }) && grain.sublayerWeights.reduce(0, +) > 0,
              grain.sublayerSpeeds.count == 3 && grain.sublayerSpeeds.allSatisfy({ $0.isFinite && $0 > 0 }),
              grain.crystalsPerSqUm.count == 3 && grain.crystalsPerSqUm.allSatisfy({ $0.isFinite && $0 >= 0 }),
              grain.cloudRadiusUm.count == 3 && grain.cloudRadiusUm.allSatisfy({ $0.isFinite && $0 > 0 }),
              grain.couplerPoolRatio.isFinite && grain.couplerPoolRatio >= 0,
              grain.sizeSpread.isFinite && grain.sizeSpread >= 0 else {
            throw AddonError.invalidProfile("Stock '\(id)' has invalid grain parameters.")
        }
        if let layers = grain.targetRMS48PerLayer {
            guard layers.count == 3 && layers.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                throw AddonError.invalidProfile("Stock '\(id)' grain.targetRMS48PerLayer must have 3 finite values >= 0.")
            }
        }
        if let cs = grain.channelCrystalScale {
            guard cs.count == 3 && cs.allSatisfy({ $0.isFinite && $0 > 0 && $0 <= 16 }) else {
                throw AddonError.invalidProfile("Stock '\(id)' grain.channelCrystalScale must have 3 values in (0, 16].")
            }
        }
        if let rs = grain.channelRadiusScale {
            guard rs.count == 3 && rs.allSatisfy({ $0.isFinite && $0 > 0 && $0 <= 8 }) else {
                throw AddonError.invalidProfile("Stock '\(id)' grain.channelRadiusScale must have 3 values in (0, 8].")
            }
        }
        try checkLimits()
        if let r = reciprocity {
            guard r.onsetSeconds.isFinite && r.onsetSeconds > 0,
                  r.lowIntensityExponents.count == 3 && r.lowIntensityExponents.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 2.0 }) else {
                throw AddonError.invalidProfile("Stock '\(id)' has invalid reciprocity parameters.")
            }
            if let hiOn = r.highOnsetSeconds, !(hiOn.isFinite && hiOn > 0) {
                throw AddonError.invalidProfile("Stock '\(id)' reciprocity highOnsetSeconds must be > 0.")
            }
            if let hiExp = r.highIntensityExponents, !(hiExp.count == 3 && hiExp.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 2.0 })) {
                throw AddonError.invalidProfile("Stock '\(id)' reciprocity highIntensityExponents must have 3 values in 0...2.")
            }
            if let coup = r.intensityCoupling, !(coup.isFinite && coup >= 0 && coup <= 1) {
                throw AddonError.invalidProfile("Stock '\(id)' reciprocity intensityCoupling must be in 0...1.")
            }
        }
        if let curves = pushPullCurves {
            for curve in curves {
                guard curve.stops.isFinite else {
                    throw AddonError.invalidProfile("Stock '\(id)' pushPullCurve stops must be finite.")
                }
                try FilmStockProfile.validateHDCurves(id: "\(id)@\(curve.stops)", logE: curve.hdLogE, density: curve.hdDensity)
            }
        }
    }

    static func validateHDCurves(id: String, logE: [[Float]], density: [[Float]]) throws {
        guard logE.count == 3 && density.count == 3 else {
            throw AddonError.invalidProfile("Profile '\(id)' H&D curves must have 3 channels.")
        }
        for ch in 0..<3 {
            let xs = logE[ch]
            let ys = density[ch]
            guard xs.count >= 2 && xs.count == ys.count else {
                throw AddonError.invalidProfile("Profile '\(id)' hdLogE[\(ch)] and hdDensity[\(ch)] must have matching length >= 2.")
            }
            guard xs.count <= Limit.curveKnots else {
                throw AddonError.invalidProfile("Profile '\(id)' hdLogE[\(ch)] and hdDensity[\(ch)] must have at most \(Limit.curveKnots) knots.")
            }
            guard xs.allSatisfy({ $0.isFinite }) && ys.allSatisfy({ $0.isFinite }) else {
                throw AddonError.invalidProfile("Profile '\(id)' H&D knots[\(ch)] must be finite.")
            }
            for i in 1..<xs.count where xs[i] <= xs[i - 1] {
                throw AddonError.invalidProfile("Profile '\(id)' hdLogE[\(ch)] must be strictly increasing.")
            }
        }
    }
}

public struct PrintPaperProfile: Codable, Sendable {
    public var schemaVersion: Int?
    public var id: String
    public var name: String
    public var author: String?
    public var description: String?
    public var license: String?
    /// Optical medium type (`nil` defaults to `.transmissivePrint` for backward compatibility).
    public var mediaType: PrintMediaType?
    /// Optional air–gelatin Fresnel reflectance `r1` (default 0.044 for n ≈ 1.53).
    public var surfaceFresnelR1: Float?
    /// Optional internal diffuse reflectance `r2` (default 0.600 for n ≈ 1.53).
    public var internalReflectanceR2: Float?
    /// Optional fraction of surface specular glare entering 45°/0° view (default 0.0 for glossy specular exclusion).
    public var surfaceSpecularFraction: Float?
    public var enlargerKelvin: Float
    public var viewingKelvin: Float
    /// Target log10(E) on the print medium for neutral mid-gray [R, G, B].
    public var midGrayLogE: [Float]
    public var sensitivity: [[Float]]
    public var hdLogE: [[Float]]
    public var hdDensity: [[Float]]
    public var baseDensity: [Float]
    public var dyeDensity: [[Float]]

    public var resolvedMediaType: PrintMediaType {
        mediaType ?? .transmissivePrint
    }

    public var williamsClapperParams: WilliamsClapperParams? {
        guard resolvedMediaType == .reflectivePaper else { return nil }
        return WilliamsClapperParams(
            r1: surfaceFresnelR1 ?? 0.044,
            r2: internalReflectanceR2 ?? 0.600,
            specularFraction: surfaceSpecularFraction ?? 0.0
        )
    }

    public func validate() throws {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AddonError.invalidProfile("Print paper 'id' must not be empty.")
        }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AddonError.invalidProfile("Print paper 'name' must not be empty.")
        }
        if let r1 = surfaceFresnelR1, !(r1.isFinite && r1 >= 0 && r1 < 0.5) {
            throw AddonError.invalidProfile("Print paper '\(id)' surfaceFresnelR1 must be in 0..<0.5.")
        }
        if let r2 = internalReflectanceR2, !(r2.isFinite && r2 >= 0 && r2 < 0.95) {
            throw AddonError.invalidProfile("Print paper '\(id)' internalReflectanceR2 must be in 0..<0.95.")
        }
        if let fSpec = surfaceSpecularFraction, !(fSpec.isFinite && fSpec >= 0 && fSpec <= 1) {
            throw AddonError.invalidProfile("Print paper '\(id)' surfaceSpecularFraction must be in 0...1.")
        }
        guard enlargerKelvin.isFinite && enlargerKelvin >= 1000 && enlargerKelvin <= 25000,
              viewingKelvin.isFinite && viewingKelvin >= 1000 && viewingKelvin <= 25000 else {
            throw AddonError.invalidProfile("Print paper '\(id)' Kelvin values must be in 1000...25000.")
        }
        guard midGrayLogE.count == 3 && midGrayLogE.allSatisfy({ $0.isFinite }) else {
            throw AddonError.invalidProfile("Print paper '\(id)' midGrayLogE must have 3 finite values.")
        }
        guard sensitivity.count == 3 else {
            throw AddonError.invalidProfile("Print paper '\(id)' sensitivity must have 3 channels.")
        }
        for ch in 0..<3 {
            guard sensitivity[ch].count == Spectral.bandCount,
                  sensitivity[ch].allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                throw AddonError.invalidProfile("Print paper '\(id)' sensitivity[\(ch)] must have \(Spectral.bandCount) non-negative finite bands.")
            }
        }
        guard baseDensity.count == Spectral.bandCount && baseDensity.allSatisfy({ $0.isFinite }) else {
            throw AddonError.invalidProfile("Print paper '\(id)' baseDensity must have \(Spectral.bandCount) finite bands.")
        }
        guard dyeDensity.count == 3 else {
            throw AddonError.invalidProfile("Print paper '\(id)' dyeDensity must have 3 channels.")
        }
        for ch in 0..<3 {
            guard dyeDensity[ch].count == Spectral.bandCount && dyeDensity[ch].allSatisfy({ $0.isFinite }) else {
                throw AddonError.invalidProfile("Print paper '\(id)' dyeDensity[\(ch)] must have \(Spectral.bandCount) finite bands.")
            }
        }
        try FilmStockProfile.validateHDCurves(id: id, logE: hdLogE, density: hdDensity)
    }

    static let neutralPlaceholder = PrintPaperProfile(
        id: "_placeholder",
        name: "Placeholder",
        enlargerKelvin: 3200,
        viewingKelvin: 6500,
        midGrayLogE: [0, 0, 0],
        sensitivity: Array(repeating: [Float](repeating: 0, count: Spectral.bandCount), count: 3),
        hdLogE: Array(repeating: [-1, 1], count: 3),
        hdDensity: Array(repeating: [0, 2], count: 3),
        baseDensity: [Float](repeating: 0, count: Spectral.bandCount),
        dyeDensity: Array(repeating: [Float](repeating: 0, count: Spectral.bandCount), count: 3)
    )
}

public enum FilmStockError: Error, LocalizedError {
    case unknownStock(String)
    case unknownPrintPaper(String)

    public var errorDescription: String? {
        switch self {
        case let .unknownStock(id):
            return "Unknown film stock '\(id)'. Available: \(FilmStockLibrary.availableStockIDs.joined(separator: ", "))"
        case let .unknownPrintPaper(id):
            return "Unknown print paper '\(id)'"
        }
    }
}

/// Uniformly sampled 1D H&D curve lookup table for fast GPU evaluation.
public struct BakedHDTable: Sendable {
    public let resolution: Int
    public let minLogE: Float
    public let maxLogE: Float
    /// Flattened [channel * resolution + idx] gross density values.
    public let values: [Float]
    /// D_min per channel [R, G, B].
    public let dMin: [Float]
    /// D_max per channel [R, G, B].
    public let dMax: [Float]

    public func sample(channel: Int, logE: Float) -> Float {
        let base = channel * resolution
        guard logE.isFinite else {
            return (logE.isInfinite && logE > 0) ? values[base + resolution - 1] : values[base]
        }
        let t = (logE - minLogE) / max(maxLogE - minLogE, 1e-6)
        let clamped = min(max(t, 0.0), 1.0) * Float(resolution - 1)
        let i0 = Int(clamped)
        let i1 = min(i0 + 1, resolution - 1)
        let frac = clamped - Float(i0)
        return values[base + i0] * (1.0 - frac) + values[base + i1] * frac
    }
}

public enum FilmStockLibrary {
    public static var availableStockIDs: [String] {
        AddonLibrary.shared.availableStockIDs
    }

    public static var availablePrintPaperIDs: [String] {
        AddonLibrary.shared.availablePrintPaperIDs
    }

    public static func loadStock(id: String) throws -> FilmStockProfile {
        try AddonLibrary.shared.stock(id: id)
    }

    public static func loadPrintPaper(id: String) throws -> PrintPaperProfile {
        try AddonLibrary.shared.printPaper(id: id)
    }

    /// Bakes a 3-channel H&D table using monotone cubic (PCHIP) interpolation.
    public static func bakeHD(
        logE: [[Float]],
        density: [[Float]],
        resolution: Int = 512
    ) -> BakedHDTable {
        let minX = logE.compactMap { $0.first }.min() ?? -4.0
        let maxX = logE.compactMap { $0.last }.max() ?? 1.0

        var values = [Float](repeating: 0.0, count: 3 * resolution)
        var dMin = [Float](repeating: 0.0, count: 3)
        var dMax = [Float](repeating: 0.0, count: 3)

        for ch in 0..<3 {
            let xs = logE[ch]
            let ys = density[ch]
            dMin[ch] = ys.min() ?? 0.0
            dMax[ch] = ys.max() ?? 2.5
            let interp = PCHIP1D(xs: xs, ys: ys)
            for i in 0..<resolution {
                let x = minX + (maxX - minX) * Float(i) / Float(resolution - 1)
                values[ch * resolution + i] = interp.evaluate(x)
            }
        }
        return BakedHDTable(resolution: resolution, minLogE: minX, maxLogE: maxX, values: values, dMin: dMin, dMax: dMax)
    }

    /// Converts an integral Status M / Status A H&D table into analytical dye concentrations `(c_C, c_M, c_Y)`
    /// above base (`dMin = [0, 0, 0]`) so re-measuring through `statusFilters` reproduces the datasheet net
    /// integral H&D curves (within 0.002 D for the bundled stocks) without double-counting secondary dye absorptions.
    /// When `williamsClapper` is non-nil (reflective RA-4 papers), solves single-pass dye concentrations
    /// through the multiple internal reflection formula of `WilliamsClapperParams`.
    /// Returns `rawTable` unchanged for degenerate or zero-dye profiles.
    public static func bakeAnalyticalHD(
        rawTable: BakedHDTable,
        baseDensity: [Float],
        dyeDensity: [[Float]],
        statusFilters: [[Float]],
        williamsClapper: WilliamsClapperParams? = nil
    ) -> BakedHDTable {
        let bands = Spectral.bandCount
        guard baseDensity.count == bands,
              dyeDensity.count == 3, dyeDensity.allSatisfy({ $0.count == bands }),
              statusFilters.count == 3, statusFilters.allSatisfy({ $0.count == bands }) else {
            return rawTable
        }

        let baseD = baseDensity.map { Double($0) }
        let dyeD = dyeDensity.map { $0.map { Double($0) } }
        let filtD = statusFilters.map { $0.map { Double($0) } }
        let isWC = (williamsClapper != nil)
        let wcRg = williamsClapper?.bareBaseReflectance(fromBaseDensity: baseDensity).map { Double($0) } ?? []
        let wcA = Double(williamsClapper?.transmissionScale ?? 1.0)
        let wcR2 = Double(williamsClapper?.r2 ?? 0.0)
        let wcRSpec = Double(williamsClapper?.rSpec ?? 0.0)

        // Baseline integral status density at c = (0, 0, 0) and Jacobian validity check.
        var tBase = [Double](repeating: 0.0, count: bands)
        var dReflBase = [Double](repeating: 0.0, count: bands)
        var sBase = SIMD3<Double>(repeating: 0.0)
        for i in 0..<bands {
            let r: Double
            let dr: Double
            if isWC {
                let u = wcRg[i]
                let denom = max(1.0 - wcR2 * u, 1e-6)
                r = wcRSpec + (wcA * u) / denom
                dr = 2.0 * (wcA * u) / (denom * denom)
            } else {
                let t = pow(10.0, -max(baseD[i], 0.0))
                r = t
                dr = t
            }
            tBase[i] = r
            dReflBase[i] = dr
            sBase.x += filtD[0][i] * r
            sBase.y += filtD[1][i] * r
            sBase.z += filtD[2][i] * r
        }
        guard sBase.x > 1e-12 && sBase.y > 1e-12 && sBase.z > 1e-12 else {
            return rawTable
        }
        let dBaseStatus = SIMD3<Double>(-log10(sBase.x), -log10(sBase.y), -log10(sBase.z))

        // Verify the 3x3 dye matrix is well-conditioned under statusFilters (skips neutralPlaceholder / monochrome).
        var j0 = [Double](repeating: 0.0, count: 9)
        for k in 0..<3 {
            let invS = 1.0 / sBase[k]
            for j in 0..<3 {
                var sum = 0.0
                for i in 0..<bands {
                    sum += filtD[k][i] * dReflBase[i] * dyeD[j][i]
                }
                j0[k * 3 + j] = sum * invS
            }
        }
        let det0 = det3x3(j0)
        guard det0.isFinite && abs(det0) > 1e-6 && j0[0] > 0.05 && j0[4] > 0.05 && j0[8] > 0.05 else {
            return rawTable
        }

        let res = rawTable.resolution
        let isDecreasing = (res >= 2) && (rawTable.values[0] > rawTable.values[res - 1])
        let indices: [Int] = isDecreasing ? Array((0..<res).reversed()) : Array(0..<res)
        var values = [Float](repeating: 0.0, count: 3 * res)
        var prevC = SIMD3<Double>(repeating: 0.0)
        var dMax = [Float](repeating: 0.0, count: 3)

        for idx in indices {
            let targetNet = SIMD3<Double>(
                max(0.0, Double(rawTable.values[0 * res + idx] - rawTable.dMin[0])),
                max(0.0, Double(rawTable.values[1 * res + idx] - rawTable.dMin[1])),
                max(0.0, Double(rawTable.values[2 * res + idx] - rawTable.dMin[2]))
            )
            if max(targetNet.x, max(targetNet.y, targetNet.z)) < 1e-9 {
                prevC = .zero
                continue
            }

            let targetAbs = dBaseStatus + targetNet
            var c = prevC
            var jac = [Double](repeating: 0.0, count: 9)

            for _ in 0..<22 {
                var s = SIMD3<Double>(repeating: 0.0)
                for k in 0..<9 { jac[k] = 0.0 }
                for i in 0..<bands {
                    let r: Double
                    let ta: Double
                    if isWC {
                        let dSingle = c.x * dyeD[0][i] + c.y * dyeD[1][i] + c.z * dyeD[2][i]
                        let active = dSingle > 0.0 ? 1.0 : 0.0
                        let t2 = pow(10.0, -2.0 * max(dSingle, 0.0))
                        let u = wcRg[i] * t2
                        let denom = max(1.0 - wcR2 * u, 1e-6)
                        r = wcRSpec + (wcA * u) / denom
                        ta = active > 0.0 || dSingle == 0.0 ? (2.0 * (wcA * u) / (denom * denom)) : 0.0
                    } else {
                        let d = baseD[i] + c.x * dyeD[0][i] + c.y * dyeD[1][i] + c.z * dyeD[2][i]
                        let active = d > 0.0 ? 1.0 : 0.0
                        let t = pow(10.0, -max(d, 0.0))
                        r = t
                        ta = t * active
                    }
                    let w0 = filtD[0][i], w1 = filtD[1][i], w2 = filtD[2][i]
                    s.x += w0 * r
                    s.y += w1 * r
                    s.z += w2 * r
                    if ta > 0.0 {
                        let d0 = dyeD[0][i], d1 = dyeD[1][i], d2 = dyeD[2][i]
                        jac[0] += w0 * ta * d0; jac[1] += w0 * ta * d1; jac[2] += w0 * ta * d2
                        jac[3] += w1 * ta * d0; jac[4] += w1 * ta * d1; jac[5] += w1 * ta * d2
                        jac[6] += w2 * ta * d0; jac[7] += w2 * ta * d1; jac[8] += w2 * ta * d2
                    }
                }
                s = SIMD3<Double>(max(s.x, 1e-15), max(s.y, 1e-15), max(s.z, 1e-15))
                let f = SIMD3<Double>(-log10(s.x), -log10(s.y), -log10(s.z)) - targetAbs
                if max(abs(f.x), max(abs(f.y), abs(f.z))) < 1e-8 {
                    break
                }
                for k in 0..<3 {
                    let invS = 1.0 / s[k]
                    jac[k * 3 + 0] *= invS
                    jac[k * 3 + 1] *= invS
                    jac[k * 3 + 2] *= invS
                }

                // Active-set projection for non-negative dye concentrations: if a channel is at 0 and
                // residual f[k] > 0 (neighboring dye cross-talk already exceeds target), hold c[k] == 0
                // and solve accurately on the remaining free channels.
                var freeMask = (true, true, true)
                let fullStep = solve3x3(jac, f)
                if c.x <= 1e-12 && fullStep.x > 0 { freeMask.0 = false }
                if c.y <= 1e-12 && fullStep.y > 0 { freeMask.1 = false }
                if c.z <= 1e-12 && fullStep.z > 0 { freeMask.2 = false }

                let step: SIMD3<Double>
                if freeMask.0 && freeMask.1 && freeMask.2 {
                    step = fullStep
                } else {
                    step = solveActiveSet3x3(jac, f, free: freeMask)
                }

                if !(step.x.isFinite && step.y.isFinite && step.z.isFinite) {
                    break
                }
                let nextC = SIMD3<Double>(
                    max(0.0, c.x - step.x),
                    max(0.0, c.y - step.y),
                    max(0.0, c.z - step.z)
                )
                let delta = max(abs(nextC.x - c.x), max(abs(nextC.y - c.y), abs(nextC.z - c.z)))
                c = nextC
                if delta < 1e-9 {
                    break
                }
            }

            // Guarantee non-decreasing monotone analytical dye concentrations across the curve.
            c = SIMD3<Double>(max(c.x, prevC.x), max(c.y, prevC.y), max(c.z, prevC.z))
            prevC = c
            values[0 * res + idx] = Float(c.x)
            values[1 * res + idx] = Float(c.y)
            values[2 * res + idx] = Float(c.z)
            dMax[0] = max(dMax[0], Float(c.x))
            dMax[1] = max(dMax[1], Float(c.y))
            dMax[2] = max(dMax[2], Float(c.z))
        }

        return BakedHDTable(
            resolution: res,
            minLogE: rawTable.minLogE,
            maxLogE: rawTable.maxLogE,
            values: values,
            dMin: [0.0, 0.0, 0.0],
            dMax: dMax
        )
    }

    private static func det3x3(_ m: [Double]) -> Double {
        m[0] * (m[4] * m[8] - m[5] * m[7])
            - m[1] * (m[3] * m[8] - m[5] * m[6])
            + m[2] * (m[3] * m[7] - m[4] * m[6])
    }

    private static func solve3x3(_ m: [Double], _ b: SIMD3<Double>) -> SIMD3<Double> {
        let det = det3x3(m)
        guard abs(det) > 1e-12 else {
            return SIMD3<Double>(
                m[0] > 1e-9 ? b.x / m[0] : 0.0,
                m[4] > 1e-9 ? b.y / m[4] : 0.0,
                m[8] > 1e-9 ? b.z / m[8] : 0.0
            )
        }
        let invDet = 1.0 / det
        let c00 = (m[4] * m[8] - m[5] * m[7]) * invDet
        let c01 = (m[2] * m[7] - m[1] * m[8]) * invDet
        let c02 = (m[1] * m[5] - m[2] * m[4]) * invDet
        let c10 = (m[5] * m[6] - m[3] * m[8]) * invDet
        let c11 = (m[0] * m[8] - m[2] * m[6]) * invDet
        let c12 = (m[2] * m[3] - m[0] * m[5]) * invDet
        let c20 = (m[3] * m[7] - m[4] * m[6]) * invDet
        let c21 = (m[1] * m[6] - m[0] * m[7]) * invDet
        let c22 = (m[0] * m[4] - m[1] * m[3]) * invDet
        return SIMD3<Double>(
            c00 * b.x + c01 * b.y + c02 * b.z,
            c10 * b.x + c11 * b.y + c12 * b.z,
            c20 * b.x + c21 * b.y + c22 * b.z
        )
    }

    private static func solveActiveSet3x3(_ m: [Double], _ b: SIMD3<Double>, free: (Bool, Bool, Bool)) -> SIMD3<Double> {
        let flags = [free.0, free.1, free.2]
        var mod = m
        var rhs = b
        for k in 0..<3 where !flags[k] {
            for j in 0..<3 {
                mod[k * 3 + j] = (j == k) ? 1.0 : 0.0
                mod[j * 3 + k] = (j == k) ? 1.0 : 0.0
            }
            rhs[k] = 0.0
        }
        return solve3x3(mod, rhs)
    }

    /// Applies push/pull processing (`pushPullStops` in `-2...3`) on CPU (0 ms GPU).
    /// Interpolates multi-development-time datasheet curves when available on `stock`, otherwise applies
    /// an empirical fit (contrast linear in stops, speed shift, saturating D_max shoulder,
    /// and chemical fog rise for push > 0) while preserving `dMin` as clear-base reference, so fog is part of the net density.
    /// Returns `normalAnalyticalHD` unchanged when `abs(pushPullStops) <= 1e-4`.
    public static func applyPushPullKinetics(
        normalAnalyticalHD: BakedHDTable,
        stock: FilmStockProfile,
        pushPullStops: Float
    ) -> BakedHDTable {
        let s = min(max(pushPullStops.isFinite ? pushPullStops : 0.0, -2.0), 3.0)
        guard abs(s) > 1e-4 else { return normalAnalyticalHD }

        let res = normalAnalyticalHD.resolution

        // Path 1: Multi-development-time datasheet interpolation when supplied by the stock profile.
        if let curves = stock.pushPullCurves, !curves.isEmpty {
            var entries: [(stops: Float, table: BakedHDTable)] = [(0.0, normalAnalyticalHD)]
            // Every curve is measured from the normal curve's D-min; its own would hide the fog.
            let normalDMin = stock.hdDensity.map { $0.min() ?? 0.0 }
            for c in curves where abs(c.stops) > 1e-4 {
                let baked = bakeHD(logE: c.hdLogE, density: c.hdDensity, resolution: res)
                let raw = BakedHDTable(resolution: res, minLogE: baked.minLogE, maxLogE: baked.maxLogE, values: baked.values, dMin: normalDMin, dMax: baked.dMax)
                let ana: BakedHDTable
                switch stock.kind {
                case .bwNegative:
                    ana = raw
                case .colorNegative:
                    ana = bakeAnalyticalHD(rawTable: raw, baseDensity: stock.baseDensity, dyeDensity: stock.dyeDensity, statusFilters: Spectral.statusMFilters())
                case .colorReversal:
                    ana = bakeAnalyticalHD(rawTable: raw, baseDensity: stock.baseDensity, dyeDensity: stock.dyeDensity, statusFilters: Spectral.statusAFilters())
                }
                entries.append((c.stops, ana))
            }
            entries.sort { $0.stops < $1.stops }
            if entries.count >= 2, s >= entries.first!.stops, s <= entries.last!.stops {
                var loIdx = 0
                for idx in 0..<(entries.count - 1) where s >= entries[idx].stops {
                    loIdx = idx
                }
                let lo = entries[loIdx]
                let hi = entries[min(loIdx + 1, entries.count - 1)]
                let span = max(hi.stops - lo.stops, 1e-6)
                let t = min(max((s - lo.stops) / span, 0.0), 1.0)
                let minX = min(lo.table.minLogE, hi.table.minLogE)
                let maxX = max(lo.table.maxLogE, hi.table.maxLogE)
                var values = [Float](repeating: 0.0, count: 3 * res)
                var dMax = normalAnalyticalHD.dMin
                for ch in 0..<3 {
                    for i in 0..<res {
                        let x = minX + (maxX - minX) * Float(i) / Float(res - 1)
                        let v = lo.table.sample(channel: ch, logE: x) * (1.0 - t) + hi.table.sample(channel: ch, logE: x) * t
                        values[ch * res + i] = v
                        dMax[ch] = max(dMax[ch], v)
                    }
                }
                return BakedHDTable(resolution: res, minLogE: minX, maxLogE: maxX, values: values, dMin: normalAnalyticalHD.dMin, dMax: dMax)
            }
        }

        // Path 2: Empirical fit. Contrast is a straight line in stops; tau only drives the fog here.
        let isBW = (stock.kind == .bwNegative)
        let isReversal = (stock.kind == .colorReversal)
        let tau = powf(1.35, s)
        let kGamma: Float = isBW ? 0.18 : (isReversal ? 0.12 : 0.14)
        let gammaScale = min(max(1.0 + kGamma * s, 0.55), 1.75)
        let speedShiftLogE: Float = (isReversal ? 0.28 : 0.22) * s
        let baseFog: Float = (!isReversal && s > 0) ? ((isBW ? 0.025 : 0.018) * (tau - 1.0)) : 0.0
        let fogPerCh: [Float] = isBW
            ? [baseFog, 0.0, 0.0]
            : [baseFog * 1.0, baseFog * 0.85, baseFog * 1.15]
        // The table's range moves with the curve, so both ends stay on it.
        let minX = normalAnalyticalHD.minLogE - speedShiftLogE
        let maxX = normalAnalyticalHD.maxLogE - speedShiftLogE
        let reversalDMaxScale: Float = (isReversal && s > 0) ? max(0.84, 1.0 - 0.035 * s) : 1.0

        var values = [Float](repeating: 0.0, count: 3 * res)
        var dMax = normalAnalyticalHD.dMin

        for ch in 0..<3 {
            let dMinCh = normalAnalyticalHD.dMin[ch]
            let dSpan0 = max(normalAnalyticalHD.dMax[ch] - dMinCh, 0.1)
            let fogCh = fogPerCh[ch]
            let dMid = max(normalAnalyticalHD.sample(channel: ch, logE: stock.midGrayLogE) - dMinCh, 0.1)
            for i in 0..<res {
                let dNet0 = max(0.0, normalAnalyticalHD.values[ch * res + i] - dMinCh)
                let dNet: Float
                if isReversal {
                    // E-6 first-developer push shifts speed left, steepens midtone contrast around clear base, and trims D_max slightly.
                    let u = min(max(dNet0 / dSpan0, 0.0), 1.0)
                    let uPush = powf(u, gammaScale) * reversalDMaxScale
                    dNet = uPush * dSpan0
                } else if gammaScale > 1.0 {
                    // Monotone C1 saturating growth: steeper contrast with realistic D_max roll-off.
                    dNet = (dNet0 * gammaScale) / (1.0 + (gammaScale - 1.0) * (dNet0 / dSpan0) * 0.45)
                } else {
                    dNet = dNet0 * gammaScale
                }
                // Fog is full on unexposed film and gone at the density of a normal grey card, so it lifts the blacks, not the grey.
                let clear = max(0.0, 1.0 - dNet / dMid)
                let gross = dMinCh + dNet + fogCh * clear * clear
                values[ch * res + i] = gross
                dMax[ch] = max(dMax[ch], gross)
            }
        }
        return BakedHDTable(
            resolution: res,
            minLogE: minX,
            maxLogE: maxX,
            values: values,
            dMin: normalAnalyticalHD.dMin,
            dMax: dMax
        )
    }

    static func computeDIRShiftedKnots(
        rawTable: BakedHDTable,
        dirMatrix: [[Float]]
    ) -> (xs: [[Float]], ys: [[Float]]) {
        let sampleCount = 256
        let isDecreasing = (rawTable.resolution >= 2) && (rawTable.values[0] > rawTable.values[rawTable.resolution - 1])
        var shiftedXs: [[Float]] = Array(repeating: [], count: 3)
        var targetYs: [[Float]] = Array(repeating: [], count: 3)

        for i in 0..<sampleCount {
            let x = rawTable.minLogE + (rawTable.maxLogE - rawTable.minLogE) * Float(i) / Float(sampleCount - 1)
            // For negative film, inhibition scales with developed dye d_net; for E-6 reversal film,
            // first-developer interimage inhibition scales with first-dev silver (d_max - d_dye), which increases with logE.
            let dInhibSrc: [Float] = (0..<3).map { ch in
                let dSample = rawTable.sample(channel: ch, logE: x)
                return isDecreasing
                    ? max(0.0, rawTable.dMax[ch] - dSample)
                    : max(0.0, dSample - rawTable.dMin[ch])
            }
            for ch in 0..<3 {
                let inhib =
                    dirMatrix[ch][0] * dInhibSrc[0] +
                    dirMatrix[ch][1] * dInhibSrc[1] +
                    dirMatrix[ch][2] * dInhibSrc[2]
                let u = x - inhib
                guard u.isFinite else { continue }
                // Enforce strictly increasing u for safe inversion
                if let prev = shiftedXs[ch].last, u <= prev + 1e-5 {
                    continue
                }
                shiftedXs[ch].append(u)
                targetYs[ch].append(rawTable.sample(channel: ch, logE: x))
            }
        }
        return (shiftedXs, targetYs)
    }

    /// Computes a DIR-precompensated H&D table so that evaluating `HD_precomp(logE - M_DIR * d_neutral)`
    /// recovers the exact datasheet neutral H&D curve on uniform gray patches while preserving
    /// DIR interlayer color purity and edge acutance.
    public static func bakeDIRPrecompensatedHD(
        rawTable: BakedHDTable,
        dirMatrix: [[Float]]
    ) -> BakedHDTable {
        let shifted = computeDIRShiftedKnots(rawTable: rawTable, dirMatrix: dirMatrix)
        guard shifted.xs.allSatisfy({ $0.count >= 2 }) else {
            return rawTable
        }
        let baked = bakeHD(logE: shifted.xs, density: shifted.ys, resolution: rawTable.resolution)
        // Keep the clear base as D-min: the lowest value of a pushed curve includes its fog.
        return BakedHDTable(
            resolution: baked.resolution, minLogE: baked.minLogE, maxLogE: baked.maxLogE, values: baked.values,
            dMin: rawTable.dMin, dMax: baked.dMax
        )
    }

    /// Bakes a 256-entry lookup table mapping normalized net density `q in [0, 1]` to
    /// 4-photon Poisson latent-image development probabilities `(p_fast, p_mid, p_slow)`
    /// such that `w0*p0 + w1*p1 + w2*p2 == q`.
    public static func bakeSublayerProbLUT(grain: GrainProfile, resolution: Int = 256) -> [SIMD4<Float>] {
        let w0 = Double(grain.sublayerWeights[0])
        let w1 = Double(grain.sublayerWeights[1])
        let w2 = Double(grain.sublayerWeights[2])
        let wSum = max(w0 + w1 + w2, 1e-9)
        let wn0 = w0 / wSum, wn1 = w1 / wSum, wn2 = w2 / wSum

        let a0 = Double(grain.sublayerSpeeds[0])
        let a1 = Double(grain.sublayerSpeeds[1])
        let a2 = Double(grain.sublayerSpeeds[2])

        // Exact probability of >= 4 absorbed photons: P(Poisson(mu) >= 4).
        @inline(__always)
        func poissonGE4(_ mu: Double) -> Double {
            if mu <= 0.0 { return 0.0 }
            if mu > 60.0 { return 1.0 }
            let e = exp(-mu)
            let poly = 1.0 + mu + 0.5 * mu * mu + (1.0 / 6.0) * mu * mu * mu
            return max(0.0, min(1.0, 1.0 - e * poly))
        }

        var lut = [SIMD4<Float>](repeating: .zero, count: resolution)
        for i in 0..<resolution {
            let q = Double(i) / Double(resolution - 1)
            if q <= 0.0 {
                lut[i] = SIMD4<Float>(0, 0, 0, 0)
                continue
            }
            if q >= 1.0 {
                lut[i] = SIMD4<Float>(1, 1, 1, 0)
                continue
            }

            // Monotone bisection for latent exposure parameter mu ensuring all sublayers reach saturation.
            let minSpeed = min(a0, min(a1, a2))
            var lo = 0.0
            var hi = max(200.0, 65.0 / max(minSpeed, 1e-6))
            for _ in 0..<64 {
                let mid = 0.5 * (lo + hi)
                let f = wn0 * poissonGE4(mid * a0) + wn1 * poissonGE4(mid * a1) + wn2 * poissonGE4(mid * a2)
                if f < q {
                    lo = mid
                } else {
                    hi = mid
                }
            }
            let mu = 0.5 * (lo + hi)
            lut[i] = SIMD4<Float>(
                Float(poissonGE4(mu * a0)),
                Float(poissonGE4(mu * a1)),
                Float(poissonGE4(mu * a2)),
                0.0
            )
        }
        return lut
    }
}

/// Monotone piecewise cubic Hermite interpolator (PCHIP) with Fritsch-Butland (1984) slopes.
struct PCHIP1D {
    let xs: [Float]
    let ys: [Float]
    let slopes: [Float]

    init(xs: [Float], ys: [Float]) {
        precondition(xs.count == ys.count && xs.count >= 2)
        self.xs = xs
        self.ys = ys
        let n = xs.count
        var h = [Float](repeating: 0.0, count: n - 1)
        var delta = [Float](repeating: 0.0, count: n - 1)
        for i in 0..<(n - 1) {
            h[i] = max(xs[i + 1] - xs[i], 1e-6)
            delta[i] = (ys[i + 1] - ys[i]) / h[i]
        }

        var m = [Float](repeating: 0.0, count: n)
        if n == 2 {
            m[0] = delta[0]
            m[1] = delta[0]
        } else {
            for i in 1..<(n - 1) {
                if delta[i - 1] * delta[i] <= 0.0 {
                    m[i] = 0.0
                } else {
                    let w1 = 2.0 * h[i] + h[i - 1]
                    let w2 = h[i] + 2.0 * h[i - 1]
                    m[i] = (w1 + w2) / (w1 / delta[i - 1] + w2 / delta[i])
                }
            }
            m[0] = PCHIP1D.endpointSlope(h0: h[0], h1: h[1], d0: delta[0], d1: delta[1])
            m[n - 1] = PCHIP1D.endpointSlope(h0: h[n - 2], h1: h[n - 3], d0: delta[n - 2], d1: delta[n - 3])
        }
        self.slopes = m
    }

    private static func endpointSlope(h0: Float, h1: Float, d0: Float, d1: Float) -> Float {
        var d = ((2.0 * h0 + h1) * d0 - h0 * d1) / (h0 + h1)
        if d * d0 <= 0.0 {
            d = 0.0
        } else if d0 * d1 <= 0.0 && abs(d) > abs(3.0 * d0) {
            d = 3.0 * d0
        }
        return d
    }

    func evaluate(_ x: Float) -> Float {
        if x <= xs[0] { return ys[0] }
        if x >= xs[xs.count - 1] { return ys[ys.count - 1] }

        // Binary search interval
        var lo = 0
        var hi = xs.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) >> 1
            if xs[mid] <= x { lo = mid } else { hi = mid }
        }

        let h = xs[hi] - xs[lo]
        let t = (x - xs[lo]) / h
        let t2 = t * t
        let t3 = t2 * t
        let h00 = 2.0 * t3 - 3.0 * t2 + 1.0
        let h10 = t3 - 2.0 * t2 + t
        let h01 = -2.0 * t3 + 3.0 * t2
        let h11 = t3 - t2
        return h00 * ys[lo] + h10 * h * slopes[lo] + h01 * ys[hi] + h11 * h * slopes[hi]
    }
}

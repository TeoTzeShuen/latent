import Foundation

public enum FilmKind: String, Codable, Sendable {
    case colorNegative
    case bwNegative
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
    /// Multi-bounce halation intensity per [R, G, B] layer.
    public var halationStrength: [Float]
    public var halationRadiusMm: Float
    public var halationBounceDecay: Float
}

public struct DIRCouplers: Codable, Sendable {
    /// 3x3 inhibition matrix (row = affected layer, col = donor layer).
    public var matrix: [[Float]]
    public var diffusionSigmaMm: Float
}

public struct GrainProfile: Codable, Sendable {
    /// Target manufacturer 48-micron circular aperture RMS granularity (1000 * sigma_D).
    public var targetRMS48: Float
    /// Maximum density fraction contributed by [Fast, Mid, Slow] emulsion sublayers (sums to 1.0).
    public var sublayerWeights: [Float]
    /// Relative photographic speed multipliers for [Fast, Mid, Slow] sublayers.
    public var sublayerSpeeds: [Float]
    /// Physical silver-halide crystal densities (crystals / um^2) per channel for [Fast, Mid, Slow].
    public var crystalsPerSqUm: [Float]
    /// Mean grain / dye-cloud characteristic radius (um) for [Fast, Mid, Slow].
    /// For color negatives this is the Jarvis exponential constant k; for B&W, the silver disk radius.
    public var cloudRadiusUm: [Float]
    /// Coupler-pool saturation ratio relative to sublayer D_max (color negatives; 0 = metallic silver / no coupler pool).
    public var couplerPoolRatio: Float
    /// Log-normal size spread sigma for natural grain polymorphism.
    public var sizeSpread: Float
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
        guard dirCouplers.matrix.count == 3,
              dirCouplers.matrix.allSatisfy({ $0.count == 3 && $0.allSatisfy({ $0.isFinite }) }),
              dirCouplers.diffusionSigmaMm.isFinite && dirCouplers.diffusionSigmaMm >= 0 else {
            throw AddonError.invalidProfile("Stock '\(id)' has invalid dirCouplers parameters.")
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
    public var enlargerKelvin: Float
    public var viewingKelvin: Float
    /// Target log10(E) on the print medium for neutral mid-gray [R, G, B].
    public var midGrayLogE: [Float]
    public var sensitivity: [[Float]]
    public var hdLogE: [[Float]]
    public var hdDensity: [[Float]]
    public var baseDensity: [Float]
    public var dyeDensity: [[Float]]

    public func validate() throws {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AddonError.invalidProfile("Print paper 'id' must not be empty.")
        }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AddonError.invalidProfile("Print paper 'name' must not be empty.")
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

    /// Bakes a 3-channel H&D table using monotone cubic (Fritsch-Carlson PCHIP) interpolation.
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
            dMin[ch] = ys.first ?? 0.0
            dMax[ch] = ys.last ?? 2.5
            let interp = PCHIP1D(xs: xs, ys: ys)
            for i in 0..<resolution {
                let x = minX + (maxX - minX) * Float(i) / Float(resolution - 1)
                values[ch * resolution + i] = interp.evaluate(x)
            }
        }
        return BakedHDTable(resolution: resolution, minLogE: minX, maxLogE: maxX, values: values, dMin: dMin, dMax: dMax)
    }

    /// Converts an integral Status M / Status A H&D table into analytical dye concentrations `(c_C, c_M, c_Y)`
    /// above base (`dMin = [0, 0, 0]`) so re-measuring `D_base(λ) + c_C D_C(λ) + c_M D_M(λ) + c_Y D_Y(λ)` through
    /// `statusFilters` reproduces the datasheet net integral H&D curves without double-counting secondary dye absorptions.
    /// Returns `rawTable` unchanged for degenerate or zero-dye profiles.
    public static func bakeAnalyticalHD(
        rawTable: BakedHDTable,
        baseDensity: [Float],
        dyeDensity: [[Float]],
        statusFilters: [[Float]]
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

        // Baseline integral status density at c = (0, 0, 0) and Jacobian validity check.
        var tBase = [Double](repeating: 0.0, count: bands)
        var sBase = SIMD3<Double>(repeating: 0.0)
        for i in 0..<bands {
            let t = pow(10.0, -max(baseD[i], 0.0))
            tBase[i] = t
            sBase.x += filtD[0][i] * t
            sBase.y += filtD[1][i] * t
            sBase.z += filtD[2][i] * t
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
                    sum += filtD[k][i] * tBase[i] * dyeD[j][i]
                }
                j0[k * 3 + j] = sum * invS
            }
        }
        let det0 = det3x3(j0)
        guard det0.isFinite && abs(det0) > 1e-6 && j0[0] > 0.05 && j0[4] > 0.05 && j0[8] > 0.05 else {
            return rawTable
        }

        let res = rawTable.resolution
        var values = [Float](repeating: 0.0, count: 3 * res)
        var prevC = SIMD3<Double>(repeating: 0.0)
        var dMax = [Float](repeating: 0.0, count: 3)

        for idx in 0..<res {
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

            for _ in 0..<18 {
                var s = SIMD3<Double>(repeating: 0.0)
                for k in 0..<9 { jac[k] = 0.0 }
                for i in 0..<bands {
                    let d = baseD[i] + c.x * dyeD[0][i] + c.y * dyeD[1][i] + c.z * dyeD[2][i]
                    let active = d > 0.0 ? 1.0 : 0.0
                    let t = pow(10.0, -max(d, 0.0))
                    let ta = t * active
                    let w0 = filtD[0][i], w1 = filtD[1][i], w2 = filtD[2][i]
                    s.x += w0 * t
                    s.y += w1 * t
                    s.z += w2 * t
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

    static func computeDIRShiftedKnots(
        rawTable: BakedHDTable,
        dirMatrix: [[Float]]
    ) -> (xs: [[Float]], ys: [[Float]]) {
        let sampleCount = 256
        var shiftedXs: [[Float]] = Array(repeating: [], count: 3)
        var targetYs: [[Float]] = Array(repeating: [], count: 3)

        for i in 0..<sampleCount {
            let x = rawTable.minLogE + (rawTable.maxLogE - rawTable.minLogE) * Float(i) / Float(sampleCount - 1)
            let dNet: [Float] = (0..<3).map { ch in
                max(0.0, rawTable.sample(channel: ch, logE: x) - rawTable.dMin[ch])
            }
            for ch in 0..<3 {
                let inhib =
                    dirMatrix[ch][0] * dNet[0] +
                    dirMatrix[ch][1] * dNet[1] +
                    dirMatrix[ch][2] * dNet[2]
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
        return bakeHD(logE: shifted.xs, density: shifted.ys, resolution: rawTable.resolution)
    }

    /// Bakes a 256-entry lookup table mapping normalized net density `q in [0, 1]` to exact
    /// 4-photon Poisson latent-image development probabilities `(p_fast, p_mid, p_slow)`
    /// such that `w0*p0 + w1*p1 + w2*p2 == q` identically across all tones.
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

/// Monotone Fritsch-Carlson piecewise cubic Hermite interpolator (PCHIP).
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

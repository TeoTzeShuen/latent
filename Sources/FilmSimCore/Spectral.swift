import Foundation
import simd

public enum SpectralError: Error, LocalizedError {
    case missingResource(String)
    case invalidTableSize(expected: Int, actual: Int)

    public var errorDescription: String? {
        switch self {
        case let .missingResource(name):
            return "Missing bundled spectral asset '\(name)'"
        case let .invalidTableSize(expected, actual):
            return "Invalid spectral LUT size (expected \(expected) bytes, got \(actual))"
        }
    }
}

public enum Spectral {
    public static let bandCount = SpectralTables.bandCount

    /// Computes a Planckian blackbody spectrum on 380..780 nm (5 nm steps), normalized so sum(L * cieY) == 1.0.
    public static func planckianSpectrum(kelvin: Float) -> [Float] {
        let t = max(1500.0, min(25000.0, Double(kelvin)))
        // First & second radiation constants in SI; c2 = h*c/k_B = 1.438776877e-2 m*K
        let c2 = 1.438776877e-2
        var spd = [Double](repeating: 0.0, count: bandCount)
        for i in 0..<bandCount {
            let lambdaNm = Double(SpectralTables.minWavelengthNm) + Double(i) * Double(SpectralTables.stepWavelengthNm)
            let lambdaM = lambdaNm * 1e-9
            let exponent = c2 / (lambdaM * t)
            let denom = exp(min(exponent, 700.0)) - 1.0
            spd[i] = 1.0 / (pow(lambdaM, 5.0) * max(denom, 1e-30))
        }
        var ySum = 0.0
        for i in 0..<bandCount {
            ySum += spd[i] * Double(SpectralTables.cieY[i])
        }
        let invY = ySum > 0 ? (1.0 / ySum) : 1.0
        return spd.map { Float($0 * invY) }
    }

    /// Computes a CIE D-series daylight spectrum on 380..780 nm (5 nm steps) using the
    /// Judd, MacAdam & Wyszecki (1964) / CIE 15 characteristic vectors (S0, S1, S2),
    /// normalized so sum(L * cieY) == 1.0. Valid for 4000..25000 K.
    public static func daylightSpectrum(kelvin: Float) -> [Float] {
        // Apply the CIE 15 c2=1.4388/1.4380 scale factor so nominal 6500 K matches standard D65 to <1e-5.
        let tNom = max(4000.0, min(25000.0, Double(kelvin)))
        let t = tNom * (1.4388 / 1.4380)
        let xD: Double
        if t <= 7000.0 {
            xD = -4.6070e9 / (t * t * t) + 2.9678e6 / (t * t) + 0.09911e3 / t + 0.244063
        } else {
            xD = -2.0064e9 / (t * t * t) + 1.9018e6 / (t * t) + 0.24748e3 / t + 0.237040
        }
        let yD = -3.000 * xD * xD + 2.870 * xD - 0.275
        let denom = 0.0241 + 0.2562 * xD - 0.7341 * yD
        let m1 = (-1.3515 - 1.7703 * xD + 5.9114 * yD) / denom
        let m2 = (0.0300 - 31.4424 * xD + 30.0717 * yD) / denom

        var spd = [Double](repeating: 0.0, count: bandCount)
        var ySum = 0.0
        for i in 0..<bandCount {
            let v = max(
                0.0,
                Double(SpectralTables.cieDaylightS0[i])
                    + m1 * Double(SpectralTables.cieDaylightS1[i])
                    + m2 * Double(SpectralTables.cieDaylightS2[i])
            )
            spd[i] = v
            ySum += v * Double(SpectralTables.cieY[i])
        }
        let invY = ySum > 0 ? (1.0 / ySum) : 1.0
        return spd.map { Float($0 * invY) }
    }

    /// Returns a normalized scene/viewing illuminant spectrum on 380..780 nm:
    /// - `<= 4000 K`: Planckian blackbody (tungsten / halogen / candle)
    /// - `4000...4500 K`: smooth Hermite blend between Planckian and CIE D-series
    /// - `>= 4500 K`: exact CIE D-series daylight (with canonical CIE D65 table at 6500 K)
    public static func illuminantSpectrum(kelvin: Float) -> [Float] {
        if abs(kelvin - 6500.0) < 1.0 {
            return SpectralTables.cieD65
        }
        if kelvin <= 4000.0 {
            return planckianSpectrum(kelvin: kelvin)
        }
        if kelvin >= 4500.0 {
            return daylightSpectrum(kelvin: kelvin)
        }
        let u = Double((kelvin - 4000.0) / 500.0)
        let alpha = u * u * (3.0 - 2.0 * u)
        let p = planckianSpectrum(kelvin: kelvin)
        let d = daylightSpectrum(kelvin: kelvin)
        var blended = [Double](repeating: 0.0, count: bandCount)
        var ySum = 0.0
        for i in 0..<bandCount {
            let v = (1.0 - alpha) * Double(p[i]) + alpha * Double(d[i])
            blended[i] = v
            ySum += v * Double(SpectralTables.cieY[i])
        }
        let invY = ySum > 0 ? (1.0 / ySum) : 1.0
        return blended.map { Float($0 * invY) }
    }

    /// Computes the CIE 1960 UCS `(u, v)` chromaticity of a Planckian blackbody radiator at `kelvin`.
    public static func planckianChromaticityUV(kelvin: Double) -> (u: Double, v: Double) {
        let t = max(1000.0, min(25000.0, kelvin))
        let c2 = 1.4388e-2
        var x = 0.0, y = 0.0, z = 0.0
        for i in 0..<bandCount {
            let lambdaM = (Double(SpectralTables.minWavelengthNm) + Double(i) * Double(SpectralTables.stepWavelengthNm)) * 1e-9
            let exponent = c2 / (lambdaM * t)
            let denom = exp(min(exponent, 700.0)) - 1.0
            let l = 1.0 / (pow(lambdaM, 5.0) * max(denom, 1e-30))
            x += l * Double(SpectralTables.cieX[i])
            y += l * Double(SpectralTables.cieY[i])
            z += l * Double(SpectralTables.cieZ[i])
        }
        let d = max(x + 15.0 * y + 3.0 * z, 1e-30)
        return (4.0 * x / d, 6.0 * y / d)
    }

    /// Exact Ohno / Planckian-projection solver computing correlated color temperature (K) and
    /// signed CIE 1960 Δuv (+ greenish above Planckian locus, - magenta below) from CIE XYZ.
    public static func xyzToCCTDuv(_ xyz: SIMD3<Double>) -> (kelvin: Float, duv: Float)? {
        let d = xyz.x + 15.0 * xyz.y + 3.0 * xyz.z
        guard d.isFinite && d > 1e-12 && xyz.y > 0 else { return nil }
        let u = 4.0 * xyz.x / d
        let v = 6.0 * xyz.y / d
        guard u.isFinite && v.isFinite else { return nil }

        // Coarse log-spaced search over 1000..25000 K (120 steps), then exact ternary refinement.
        let steps = 120
        let logLo = log(1000.0)
        let logHi = log(25000.0)
        var bestIdx = 0
        var bestD2 = Double.infinity
        for i in 0...steps {
            let t = exp(logLo + (logHi - logLo) * Double(i) / Double(steps))
            let (pu, pv) = planckianChromaticityUV(kelvin: t)
            let d2 = (pu - u) * (pu - u) + (pv - v) * (pv - v)
            if d2 < bestD2 {
                bestD2 = d2
                bestIdx = i
            }
        }
        var a = exp(logLo + (logHi - logLo) * Double(max(0, bestIdx - 1)) / Double(steps))
        var b = exp(logLo + (logHi - logLo) * Double(min(steps, bestIdx + 1)) / Double(steps))
        for _ in 0..<36 {
            let m1 = a + (b - a) / 3.0
            let m2 = b - (b - a) / 3.0
            let (u1, v1) = planckianChromaticityUV(kelvin: m1)
            let (u2, v2) = planckianChromaticityUV(kelvin: m2)
            let d1 = (u1 - u) * (u1 - u) + (v1 - v) * (v1 - v)
            let d2 = (u2 - u) * (u2 - u) + (v2 - v) * (v2 - v)
            if d1 < d2 { b = m2 } else { a = m1 }
        }
        let tBest = 0.5 * (a + b)
        let (u0, v0) = planckianChromaticityUV(kelvin: tBest)
        let (uP, vP) = planckianChromaticityUV(kelvin: tBest * 1.001)
        let tu = uP - u0
        let tv = vP - v0
        // As T increases, u decreases (tu < 0), so +v (greenish above locus) corresponds to (tv, -tu).
        let dist = hypot(u - u0, v - v0)
        let signed = ((u - u0) * tv + (v - v0) * (-tu)) >= 0.0 ? dist : -dist
        return (Float(tBest), Float(signed))
    }

    /// Returns a normalized scene illuminant spectrum matching `(kelvin, duv)` where `duv` is the
    /// CIE 1960 distance from the Planckian locus (+ greenish, - magenta).
    /// When `duv` is `nil`, returns the canonical Planckian / CIE D-series spectrum from `illuminantSpectrum(kelvin:)`.
    public static func illuminantSpectrum(kelvin: Float, duv: Float?) -> [Float] {
        let base = illuminantSpectrum(kelvin: kelvin)
        guard let rawDuv = duv, rawDuv.isFinite else {
            return base
        }
        let targetDuv = max(-0.03, min(0.03, Double(rawDuv)))
        let (origin, normal) = planckianNormal(kelvin: kelvin)
        return spectrum(base, movedTo: origin + targetDuv * normal)
    }

    /// The illuminant at `kelvin` with the Tint setting applied: moved by `tint` (CIE 1960 Δuv, + greenish, - magenta) from its own
    /// chromaticity. Daylight lies about 0.003 above the Planckian locus, so measuring a tint from the locus would make the
    /// smallest green tint a step towards magenta.
    public static func illuminantSpectrum(kelvin: Float, tint: Float?) -> [Float] {
        let base = illuminantSpectrum(kelvin: kelvin)
        guard let tint, tint.isFinite, tint != 0 else { return base }
        // A little past 0.03, so that every measured Δuv up to 0.03 still has its tint.
        let offset = max(-0.035, min(0.035, Double(tint)))
        return spectrum(base, movedTo: chromaticityUV(base) + offset * planckianNormal(kelvin: kelvin).normal)
    }

    /// The Tint setting that gives a light measured at `duv` from the Planckian locus (a RAW file's as-shot Δuv).
    public static func tint(forDuv duv: Float, kelvin: Float) -> Float {
        let (origin, normal) = planckianNormal(kelvin: kelvin)
        let baseDuv = simd_dot(chromaticityUV(illuminantSpectrum(kelvin: kelvin)) - origin, normal)
        return Float(max(-0.03, min(0.03, Double(duv))) - baseDuv)
    }

    /// CIE 1960 `(u, v)` of a spectrum.
    private static func chromaticityUV(_ spectrum: [Float]) -> SIMD2<Double> {
        var x = 0.0, y = 0.0, z = 0.0
        for i in 0..<bandCount {
            let l = Double(spectrum[i])
            x += l * Double(SpectralTables.cieX[i])
            y += l * Double(SpectralTables.cieY[i])
            z += l * Double(SpectralTables.cieZ[i])
        }
        let d = max(x + 15.0 * y + 3.0 * z, 1e-30)
        return SIMD2(4.0 * x / d, 6.0 * y / d)
    }

    /// The Planckian locus at `kelvin` in CIE 1960 `(u, v)`, and the unit normal pointing to its green side.
    private static func planckianNormal(kelvin: Float) -> (origin: SIMD2<Double>, normal: SIMD2<Double>) {
        let t = max(1500.0, min(25000.0, Double(kelvin)))
        let (uP, vP) = planckianChromaticityUV(kelvin: t)
        let (uP2, vP2) = planckianChromaticityUV(kelvin: t * 1.001)
        let tu = uP2 - uP
        let tv = vP2 - vP
        let tLen = max(hypot(tu, tv), 1e-12)
        return (SIMD2(uP, vP), SIMD2(tv / tLen, -tu / tLen))
    }

    /// `base` changed smoothly so that its chromaticity becomes `target` (CIE 1960 `(u, v)`); `base` itself if that is impossible.
    private static func spectrum(_ base: [Float], movedTo target: SIMD2<Double>) -> [Float] {
        let uTgt = target.x
        let vTgt = target.y
        let denomXY = 2.0 * uTgt - 8.0 * vTgt + 4.0
        guard denomXY > 1e-6 && vTgt > 1e-6 else { return base }
        let xTgt = (3.0 * uTgt) / denomXY
        let yTgt = (2.0 * vTgt) / denomXY
        guard xTgt > 0.01 && yTgt > 0.01 && (xTgt + yTgt) < 0.99 else { return base }
        let bigXTgt = xTgt / yTgt
        let bigZTgt = (1.0 - xTgt - yTgt) / yTgt

        // Smooth, strictly-positive maximum-entropy exponential tilt L(λ) = L0(λ) * exp(a*x̄(λ) + b*z̄(λ)).
        let baseD = base.map { Double($0) }
        var a = 0.0, b = 0.0
        for _ in 0..<14 {
            var X = 0.0, Y = 0.0, Z = 0.0
            var sumXX = 0.0, sumXZ = 0.0, sumZZ = 0.0, sumYX = 0.0, sumYZ = 0.0
            for i in 0..<bandCount {
                let cx = Double(SpectralTables.cieX[i])
                let cy = Double(SpectralTables.cieY[i])
                let cz = Double(SpectralTables.cieZ[i])
                let l = baseD[i] * exp(max(-20.0, min(20.0, a * cx + b * cz)))
                X += l * cx; Y += l * cy; Z += l * cz
                sumXX += l * cx * cx; sumXZ += l * cx * cz; sumZZ += l * cz * cz
                sumYX += l * cy * cx; sumYZ += l * cy * cz
            }
            guard Y > 1e-12 else { break }
            let rX = X / Y - bigXTgt
            let rZ = Z / Y - bigZTgt
            if max(abs(rX), abs(rZ)) < 1e-9 { break }
            let invY2 = 1.0 / (Y * Y)
            let dXa = (sumXX * Y - X * sumYX) * invY2
            let dXb = (sumXZ * Y - X * sumYZ) * invY2
            let dZa = (sumXZ * Y - Z * sumYX) * invY2
            let dZb = (sumZZ * Y - Z * sumYZ) * invY2
            let det = dXa * dZb - dXb * dZa
            guard abs(det) > 1e-12 else { break }
            a -= (dZb * rX - dXb * rZ) / det
            b -= (-dZa * rX + dXa * rZ) / det
        }

        var tilted = [Double](repeating: 0.0, count: bandCount)
        var ySum = 0.0
        for i in 0..<bandCount {
            let cx = Double(SpectralTables.cieX[i])
            let cz = Double(SpectralTables.cieZ[i])
            let l = baseD[i] * exp(max(-20.0, min(20.0, a * cx + b * cz)))
            tilted[i] = l
            ySum += l * Double(SpectralTables.cieY[i])
        }
        let invY = ySum > 1e-12 ? (1.0 / ySum) : 1.0
        return tilted.map { Float($0 * invY) }
    }

    /// Returns a normalized 81-band scene illuminant SPD for either a measured CIE 15 lamp preset
    /// or the continuous Planckian/CIE D-series `(kelvin, tint)` model.
    public static func illuminantSpectrum(
        preset: SceneIlluminantPreset,
        kelvin: Float,
        tint: Float? = nil
    ) -> [Float] {
        switch preset {
        case .blackbodyDaylight:
            return illuminantSpectrum(kelvin: kelvin, tint: tint)
        case .cieF2: return SpectralTables.cieF2
        case .cieF7: return SpectralTables.cieF7
        case .cieF11: return SpectralTables.cieF11
        case .ledWarm: return SpectralTables.cieLedWarm
        case .ledCool: return SpectralTables.cieLedCool
        case .ledRGB: return SpectralTables.cieLedRGB
        case .highPressureSodium: return SpectralTables.cieHighPressureSodium
        case .metalHalide: return SpectralTables.cieMetalHalide
        }
    }

    /// Computes physical 81-band spectral transmittance for an on-lens optical conversion filter.
    /// Uses the Wien/Planck mired-shift transmission law plus amber gelatin UV cutoff (<405 nm) for Wratten 85/85B.
    public static func opticalFilterTransmittance(_ filter: OpticalFilter) -> [Float] {
        guard filter != .none else {
            return [Float](repeating: 1.0, count: bandCount)
        }
        let c2 = 1.4388e-2
        let dM = filter.miredShift
        let hasAmberUVCut = (filter == .wratten85B || filter == .wratten85)
        var trans = [Double](repeating: 1.0, count: bandCount)
        var peak = 0.0
        for i in 0..<bandCount {
            let wlNm = Double(SpectralTables.minWavelengthNm) + Double(i) * Double(SpectralTables.stepWavelengthNm)
            let wlM = wlNm * 1e-9
            var t = exp(-c2 * 1e-6 * dM / wlM)
            if hasAmberUVCut {
                // Real Wratten 85/85B amber gelatin dye cuts UV/violet below ~405 nm.
                let uvGate = 1.0 / (1.0 + exp(-(wlNm - 405.0) / 7.5))
                t *= uvGate
            }
            trans[i] = t
            if t > peak { peak = t }
        }
        let norm = peak > 1e-12 ? (0.92 / peak) : 1.0
        return trans.map { Float($0 * norm) }
    }

    /// Physical spectral transmittance from scene entry through the emulsion stack to the film base
    /// (driving optical halation reflection back into the emulsion).
    /// - Color negative: models the Carey Lea colloidal silver yellow filter below the top blue layer
    ///   (density 2.5 at short wavelengths and half that at 492 nm, a model choice, so blue LEDs cannot produce spurious red halation)
    ///   plus depth-dependent green/red emulsion transmission.
    /// - Monochrome negative: single panchromatic AgBr layer with no Carey Lea yellow filter and
    ///   natural Rayleigh-weighted transmission across visible wavelengths.
    public static func baseTransmittanceSpectrum(kind: FilmKind) -> [Float] {
        var trans = [Float](repeating: 0.0, count: bandCount)
        for i in 0..<bandCount {
            let wl = Double(SpectralTables.minWavelengthNm) + Double(i) * Double(SpectralTables.stepWavelengthNm)
            switch kind {
            case .colorNegative, .colorReversal:
                // Carey Lea yellow filter optical density (~2.5 below 450 nm, 1.25 at 492 nm).
                let dCareyLea = 2.5 / (1.0 + exp((wl - 492.0) / 11.0))
                let tCareyLea = pow(10.0, -dCareyLea)
                // Longer red wavelengths penetrate deepest through the multi-layer stack to the base.
                let tDepth = 0.35 + 0.65 / (1.0 + exp(-(wl - 575.0) / 35.0))
                trans[i] = Float(tCareyLea * tDepth)
            case .bwNegative:
                let tRayleigh = 0.55 + 0.45 / (1.0 + exp(-(wl - 480.0) / 60.0))
                trans[i] = Float(tRayleigh)
            }
        }
        return trans
    }

    /// Computes CIE 1931 2-degree XYZ tristimulus whitepoint of an 81-band illuminant spectrum.
    public static func whitePointXYZ(spectrum: [Float]) -> SIMD3<Float> {
        var x = 0.0, y = 0.0, z = 0.0
        for i in 0..<min(bandCount, spectrum.count) {
            let l = Double(spectrum[i])
            x += l * Double(SpectralTables.cieX[i])
            y += l * Double(SpectralTables.cieY[i])
            z += l * Double(SpectralTables.cieZ[i])
        }
        return SIMD3<Float>(Float(x), Float(y), Float(z))
    }

    /// Linearised 3x3 Bradford (ICC.1 Annex E) chromatic adaptation matrix mapping CIE XYZ
    /// from `sourceWhite` to `destinationWhite` (row-major 9-element array).
    public static func bradfordAdaptationMatrix(
        from sourceWhite: SIMD3<Float>,
        to destinationWhite: SIMD3<Float>
    ) -> [Float] {
        let sx = Double(sourceWhite.x), sy = Double(sourceWhite.y), sz = Double(sourceWhite.z)
        let dx = Double(destinationWhite.x), dy = Double(destinationWhite.y), dz = Double(destinationWhite.z)
        if abs(sx - dx) < 1e-6 && abs(sy - dy) < 1e-6 && abs(sz - dz) < 1e-6 {
            return [1, 0, 0, 0, 1, 0, 0, 0, 1]
        }

        // Standard Bradford cone response matrix M_B and its exact analytical inverse M_B^-1.
        let mB: [Double] = [
             0.8951,  0.2664, -0.1614,
            -0.7502,  1.7135,  0.0367,
             0.0389, -0.0685,  1.0296
        ]
        let invMB: [Double] = invert3x3Double(mB)

        let srcL = mB[0] * sx + mB[1] * sy + mB[2] * sz
        let srcM = mB[3] * sx + mB[4] * sy + mB[5] * sz
        let srcS = mB[6] * sx + mB[7] * sy + mB[8] * sz

        let dstL = mB[0] * dx + mB[1] * dy + mB[2] * dz
        let dstM = mB[3] * dx + mB[4] * dy + mB[5] * dz
        let dstS = mB[6] * dx + mB[7] * dy + mB[8] * dz

        guard abs(srcL) > 1e-9 && abs(srcM) > 1e-9 && abs(srcS) > 1e-9 else {
            return [1, 0, 0, 0, 1, 0, 0, 0, 1]
        }
        let scale: [Double] = [dstL / srcL, dstM / srcM, dstS / srcS]

        // M_CAT = invMB * diag(scale) * mB
        var scaledMB = [Double](repeating: 0.0, count: 9)
        for r in 0..<3 {
            for c in 0..<3 {
                scaledMB[r * 3 + c] = scale[r] * mB[r * 3 + c]
            }
        }
        var out = [Float](repeating: 0.0, count: 9)
        for r in 0..<3 {
            for c in 0..<3 {
                let v = invMB[r * 3 + 0] * scaledMB[0 * 3 + c]
                      + invMB[r * 3 + 1] * scaledMB[1 * 3 + c]
                      + invMB[r * 3 + 2] * scaledMB[2 * 3 + c]
                out[r * 3 + c] = Float(v)
            }
        }
        return out
    }

    private static func invert3x3Double(_ m: [Double]) -> [Double] {
        let a = m[0], b = m[1], c = m[2]
        let d = m[3], e = m[4], f = m[5]
        let g = m[6], h = m[7], i = m[8]
        let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        guard abs(det) > 1e-12 else { return [1, 0, 0, 0, 1, 0, 0, 0, 1] }
        let inv = 1.0 / det
        return [
            (e * i - f * h) * inv, (c * h - b * i) * inv, (b * f - c * e) * inv,
            (f * g - d * i) * inv, (a * i - c * g) * inv, (c * d - a * f) * inv,
            (d * h - e * g) * inv, (b * g - a * h) * inv, (a * e - b * d) * inv
        ]
    }

    /// ISO 5-3 Status M spectral response products [R, G, B] for color negatives (normalized to sum == 1).
    public static func statusMFilters() -> [[Float]] {
        [SpectralTables.statusMRed, SpectralTables.statusMGreen, SpectralTables.statusMBlue]
    }

    /// ISO 5-3 Status A spectral response products [R, G, B] for color prints and transparencies (normalized to sum == 1).
    public static func statusAFilters() -> [[Float]] {
        [SpectralTables.statusARed, SpectralTables.statusAGreen, SpectralTables.statusABlue]
    }

    /// SMPTE ST 2065-2 Academy Printing Density (APD) spectral sensitivities [R, G, B] (normalized to sum == 1).
    public static func smpteAPDFilters() -> [[Float]] {
        [SpectralTables.smpteAPDRed, SpectralTables.smpteAPDGreen, SpectralTables.smpteAPDBlue]
    }

    /// Density of B&W silver above the base in a condenser's directed light (Callier effect):
    /// `D_eff = D * [1 + s * 1.1 / (1 + 0.75 * D)]`. The factor is highest at low density, where the large, sensitive grains are.
    /// The numbers fit Streiffert's curve for a fast camera negative (J. SMPE 49(6), 1947, fig. 3: Eastman Super-XX Type 1232,
    /// gamma 0.65, S4 cell with Aklo filter), read off the graph, with the base (diffuse 0.31, Q 1.17) subtracted as in his
    /// figs. 8 and 9: Q 1.97 at density 0.19, 1.77 at 0.59 and 1.59 at 1.28. He measured no higher densities.
    /// At `specularity = 0` (diffused), returns `d` unchanged.
    @inline(__always)
    public static func callierEffectiveDensity(_ d: Float, specularity s: Float) -> Float {
        guard s > 1e-4 && d > 0 else { return d }
        return d * (1.0 + s * 1.1 / (1.0 + 0.75 * d))
    }

    /// Channel-Dependent Density (CDD) to Channel-Independent Density (CID) matrix of the Academy's ADX-to-ACES transform.
    public static let adxCDDToCIDMatrix: [Float] = [
        0.75573, 0.22197,  0.02230,
        0.05901, 0.96928, -0.02829,
        0.16134, 0.07406,  0.76460,
    ]

    /// Evaluates integral densitometer densities `-log10(sum(W_k * 10^-max(D_base + sum c_j D_j, 0)))`.
    public static func measureIntegralDensity(
        baseDensity: [Float],
        dyeDensity: [[Float]],
        concentrations c: SIMD3<Double>,
        filters: [[Float]]
    ) -> SIMD3<Double> {
        var s = SIMD3<Double>(repeating: 0.0)
        for i in 0..<bandCount {
            let d = Double(baseDensity[i])
                + c.x * Double(dyeDensity[0][i])
                + c.y * Double(dyeDensity[1][i])
                + c.z * Double(dyeDensity[2][i])
            let t = pow(10.0, -max(d, 0.0))
            s.x += Double(filters[0][i]) * t
            s.y += Double(filters[1][i]) * t
            s.z += Double(filters[2][i]) * t
        }
        return SIMD3<Double>(
            -log10(max(s.x, 1e-15)),
            -log10(max(s.y, 1e-15)),
            -log10(max(s.z, 1e-15))
        )
    }

    /// Evaluates integral densitometer densities of a reflective paper, with the internal reflection formula of `WilliamsClapperParams`.
    public static func measureWilliamsClapperDensity(
        baseDensity: [Float],
        dyeDensity: [[Float]],
        concentrations c: SIMD3<Double>,
        filters: [[Float]],
        params: WilliamsClapperParams
    ) -> SIMD3<Double> {
        let rg = params.bareBaseReflectance(fromBaseDensity: baseDensity)
        let a = Double(params.transmissionScale)
        let r2 = Double(params.r2)
        let rSpec = Double(params.rSpec)
        var s = SIMD3<Double>(repeating: 0.0)
        for i in 0..<bandCount {
            let dSingle = max(
                c.x * Double(dyeDensity[0][i])
                    + c.y * Double(dyeDensity[1][i])
                    + c.z * Double(dyeDensity[2][i]),
                0.0
            )
            let u = Double(rg[i]) * pow(10.0, -2.0 * dSingle)
            let refl = rSpec + (a * u) / max(1.0 - r2 * u, 1e-6)
            s.x += Double(filters[0][i]) * refl
            s.y += Double(filters[1][i]) * refl
            s.z += Double(filters[2][i]) * refl
        }
        return SIMD3<Double>(
            -log10(max(s.x, 1e-15)),
            -log10(max(s.y, 1e-15)),
            -log10(max(s.z, 1e-15))
        )
    }

    /// Legacy synthetic Gaussian RGB scanner filters peaked at 640 / 540 / 450 nm (pre-5.10 baseline).
    public static func legacyGaussianScannerFilters() -> [[Float]] {
        let peaks: [Float] = [640.0, 540.0, 450.0]
        let sigmas: [Float] = [20.0, 18.0, 18.0]
        return zip(peaks, sigmas).map { peak, sigma in
            var f = [Float](repeating: 0.0, count: bandCount)
            var sum: Float = 0.0
            for i in 0..<bandCount {
                let wl = SpectralTables.minWavelengthNm + Float(i) * SpectralTables.stepWavelengthNm
                let d = (wl - peak) / sigma
                let v = expf(-0.5 * d * d)
                f[i] = v
                sum += v
            }
            let inv = sum > 0 ? 1.0 / sum : 1.0
            return f.map { $0 * inv }
        }
    }

    /// Spectral scanner filter responsivities [R, G, B] for the selected `ScannerProfile`.
    public static func scannerFilterSpectra(profile: ScannerProfile = .statusM) -> [[Float]] {
        switch profile {
        case .statusM:
            return statusMFilters()
        case .smpteAPD, .adx16:
            return smpteAPDFilters()
        case .legacyGaussian:
            return legacyGaussianScannerFilters()
        }
    }

    /// Loads the bundled 32x32x3 Display P3 Jakob-Hanika polynomial-sigmoid lookup table (`3 * 32 * 32 * 4` floats).
    public static func loadRGB2SpecP3Table() throws -> [Float] {
        try loadRGB2SpecTable(named: "rgb2spec_p3_\(SpectralTables.rgb2SpecResolution)")
    }

    /// Loads the bundled 32x32x3 ITU-R BT.2020 Jakob-Hanika polynomial-sigmoid lookup table (`3 * 32 * 32 * 4` floats),
    /// eliminating out-of-P3 negative clipping across Display P3 and Rec.2020 gamuts.
    public static func loadRGB2SpecRec2020Table() throws -> [Float] {
        try loadRGB2SpecTable(named: "rgb2spec_rec2020_\(SpectralTables.rgb2SpecResolution)")
    }

    private static func loadRGB2SpecTable(named fileName: String) throws -> [Float] {
        let res = SpectralTables.rgb2SpecResolution
        guard let url = Bundle.module.url(forResource: fileName, withExtension: "bin", subdirectory: "Profiles") else {
            throw SpectralError.missingResource("\(fileName).bin")
        }
        let data = try Data(contentsOf: url)
        let expectedFloats = 3 * res * res * 4
        let expectedBytes = expectedFloats * MemoryLayout<Float>.size
        guard data.count == expectedBytes else {
            throw SpectralError.invalidTableSize(expected: expectedBytes, actual: data.count)
        }
        var floats = [Float](repeating: 0.0, count: expectedFloats)
        _ = floats.withUnsafeMutableBytes { dst in
            data.copyBytes(to: dst)
        }
        return floats
    }

    /// Row-major 3x3 matrix multiplication: A * B.
    public static func matMul3(_ a: [Float], _ b: [Float]) -> [Float] {
        var out = [Float](repeating: 0.0, count: 9)
        for r in 0..<3 {
            for c in 0..<3 {
                out[r * 3 + c] =
                    a[r * 3 + 0] * b[0 * 3 + c] +
                    a[r * 3 + 1] * b[1 * 3 + c] +
                    a[r * 3 + 2] * b[2 * 3 + c]
            }
        }
        return out
    }

    /// Row-major 3x3 matrix converting from `space` linear RGB to linear Display P3 RGB (for `rgb2spec_p3`).
    public static func workingToDisplayP3Matrix(_ space: WorkingColorSpace) -> [Float] {
        switch space {
        case .linearDisplayP3:
            return [1, 0, 0, 0, 1, 0, 0, 0, 1]
        case .linearSRGB:
            return matMul3(SpectralTables.xyzToP3, SpectralTables.srgbToXYZ)
        case .linearRec2020:
            return matMul3(SpectralTables.xyzToP3, SpectralTables.rec2020ToXYZ)
        }
    }

    /// Row-major 3x3 matrix converting from `space` linear RGB to linear Rec.2020 RGB (for `rgb2spec_rec2020`).
    public static func workingToRec2020Matrix(_ space: WorkingColorSpace) -> [Float] {
        switch space {
        case .linearRec2020:
            return [1, 0, 0, 0, 1, 0, 0, 0, 1]
        case .linearSRGB:
            return matMul3(SpectralTables.xyzToRec2020, SpectralTables.srgbToXYZ)
        case .linearDisplayP3:
            return matMul3(SpectralTables.xyzToRec2020, SpectralTables.p3ToXYZ)
        }
    }

    /// Row-major 3x3 matrix converting CIE XYZ (D65) to `space` linear RGB.
    public static func xyzToWorkingMatrix(_ space: WorkingColorSpace) -> [Float] {
        switch space {
        case .linearSRGB: return SpectralTables.xyzToSRGB
        case .linearDisplayP3: return SpectralTables.xyzToP3
        case .linearRec2020: return SpectralTables.xyzToRec2020
        }
    }
}

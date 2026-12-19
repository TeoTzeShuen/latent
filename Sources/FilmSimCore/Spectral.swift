import Foundation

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

    /// Returns a normalized scene illuminant spectrum (uses exact CIE D65 near 6500 K, Planckian otherwise).
    public static func illuminantSpectrum(kelvin: Float) -> [Float] {
        if abs(kelvin - 6500.0) < 1.0 {
            return SpectralTables.cieD65
        }
        return planckianSpectrum(kelvin: kelvin)
    }

    /// Narrowband RGB scanner sensitivity filters (Status M-like Gaussian channels peaked at 640 / 540 / 450 nm).
    public static func scannerFilterSpectra() -> [[Float]] {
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

    /// Loads the bundled 32x32x3 Display P3 Jakob-Hanika polynomial-sigmoid lookup table (`3 * 32 * 32 * 4` floats).
    public static func loadRGB2SpecP3Table() throws -> [Float] {
        let res = SpectralTables.rgb2SpecResolution
        let fileName = "rgb2spec_p3_\(res)"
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

    /// Row-major 3x3 matrix converting CIE XYZ (D65) to `space` linear RGB.
    public static func xyzToWorkingMatrix(_ space: WorkingColorSpace) -> [Float] {
        switch space {
        case .linearSRGB: return SpectralTables.xyzToSRGB
        case .linearDisplayP3: return SpectralTables.xyzToP3
        case .linearRec2020: return SpectralTables.xyzToRec2020
        }
    }
}

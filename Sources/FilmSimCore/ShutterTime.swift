import Foundation

/// Shutter times the way cameras count and write them.
public enum ShutterTime {
    /// Third stops from 1/32000 s to 2 min, for the manual shutter. Colour film loses exposure below 1/10000 s, Tri-X below
    /// 1/1000 s and beyond 1/10 s.
    public static let steps: [Float] = [
        32000, 25000, 20000, 16000, 12800, 10000, 8000, 6400, 5000, 4000, 3200, 2500, 2000, 1600, 1250, 1000, 800, 640, 500, 400,
        320, 250, 200, 160, 125, 100, 80, 60, 50, 40, 30, 25, 20, 15, 13, 10, 8, 6, 5, 4,
    ].map { 1 / $0 } + [0.3, 0.4, 0.5, 0.6, 0.8, 1, 1.3, 1.6, 2, 2.5, 3.2, 4, 5, 6, 8, 10, 13, 15, 20, 25, 30, 40, 50, 60, 80, 100, 120]

    /// Index of the step nearest to `seconds`, in stops.
    public static func nearestStep(to seconds: Float) -> Int {
        guard seconds > 0 else { return 0 }
        return steps.indices.min { abs(log2(steps[$0] / seconds)) < abs(log2(steps[$1] / seconds)) }!
    }

    /// "1/125 s", "2.5 s", "1 min 20 s".
    public static func text(_ seconds: Float) -> String {
        guard seconds >= 0.295 else { return "1/\(Int((1 / max(seconds, 1e-6)).rounded())) s" }
        let tenths = (seconds * 10).rounded() / 10
        guard tenths >= 60 else { return String(format: "%g s", tenths) }
        let whole = Int(tenths.rounded())
        return "\(whole / 60) min" + (whole % 60 == 0 ? "" : " \(whole % 60) s")
    }
}

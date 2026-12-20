import Foundation
import Testing
@testable import FilmSimCore

@Test func histogramBinsEachChannelAndScalesByInteriorPeak() {
    // 3 pixels: pure red at 255, mid grey 128 twice.
    let pixels: [UInt8] = [255, 0, 0, 255, 128, 128, 128, 255, 128, 128, 128, 255]
    let h = PreviewHistogram.bin(rgba8: pixels, bins: 4)
    // 4 bins of 64 codes: 128 → bin 2, 255 → bin 3, 0 → bin 0.
    #expect(h.red == [0, 0, 1, 0.5])
    #expect(h.green == [0.5, 0, 1, 0])
    #expect(h.blue == [0.5, 0, 1, 0])
    // Luma: grey 128 → bin 2 (twice); pure red ≈ 54 → bin 0 (once). Interior peak is 2.
    #expect(h.luma == [0.5, 0, 1, 0])
}

@Test func histogramClampsClippedEndBins() {
    // Mostly clipped white plus one mid-grey pixel: the end bin is clamped to 1, not used as the scale.
    var pixels: [UInt8] = []
    for _ in 0..<10 { pixels += [255, 255, 255, 255] }
    pixels += [128, 128, 128, 255]
    let h = PreviewHistogram.bin(rgba8: pixels, bins: 4)
    #expect(h.red[2] == 1)
    #expect(h.red[3] == 1)
}

import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import simd
import Testing
@testable import FilmSimCore

@Test func metalShaderCompilesAndCachesBinaryArchive() throws {
    let tempCache = FileManager.default.temporaryDirectory
        .appendingPathComponent("FilmSimTestCache-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempCache) }

    let ctx1 = try MetalContext(cacheDirectory: tempCache)
    #expect(!ctx1.shaderCacheHit)
    _ = try ctx1.makeComputePipeline(functionName: "exposure_passthrough")
    #expect(FileManager.default.fileExists(atPath: ctx1.cacheURL.path))

    let ctx2 = try MetalContext(cacheDirectory: tempCache)
    #expect(ctx2.shaderCacheHit)
}

@Test func gpuExposureKernelMatchesCPU() throws {
    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: coreAddons)

    let pixels: [Float] = [
        0.18, 0.50, 2.00, 1.0,
        0.00, 0.25, 16.0, 1.0,
        -0.1, 0.10, 0.01, 1.0,
        1.00, 1.00, 1.00, 1.0
    ]
    let input = LinearImage(width: 2, height: 2, colorSpace: .linearDisplayP3, pixels: pixels)
    let (output, metrics) = try pipeline.render(input, exposureEV: 1.0)

    #expect(metrics.width == 2 && metrics.height == 2)
    let expected: [Float] = [
        0.36, 1.00, 4.00, 1.0,
        0.00, 0.50, 32.0, 1.0,
        0.00, 0.20, 0.02, 1.0,
        2.00, 2.00, 2.00, 1.0
    ]
    for i in 0..<expected.count {
        #expect(abs(output.pixels[i] - expected[i]) < 1e-4)
    }
}

@Test func exportAllFormatsRoundtrip() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("FilmSimExportTest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let chart = RawLoader.makeSyntheticChart(width: 128, height: 96, colorSpace: .linearDisplayP3)

    for (format, ext) in [(ExportFormat.tiff16, "tif"), (.tiff32, "tiff"), (.png16, "png")] {
        let outURL = tempDir.appendingPathComponent("chart.\(ext)")
        try ImageExporter.export(chart, to: outURL, format: format)

        let source = try #require(CGImageSourceCreateWithURL(outURL as CFURL, nil))
        let cgImage = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(cgImage.width == 128)
        #expect(cgImage.height == 96)
        if format == .tiff32 {
            #expect(cgImage.bitsPerComponent == 32)
        } else {
            #expect(cgImage.bitsPerComponent == 16)
        }
    }
}

@Test func neutralGrayAndOrangeMaskPhysics() throws {
    let ctx = try makeTestContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)

    // 1. Unexposed black frame in physical negative readout must show authentic orange mask (R > G > B).
    let black = LinearImage(width: 16, height: 16, colorSpace: .linearDisplayP3, pixels: Array(repeating: 0.0, count: 16 * 16 * 4))
    let (negImg, _) = try pipeline.render(
        black,
        options: RenderOptions(stockID: "vision3_500t", readout: .negative, halationScale: 0.0, grainMode: .none)
    )
    let midIdx = (8 * 16 + 8) * 4
    let nr = negImg.pixels[midIdx]
    let ng = negImg.pixels[midIdx + 1]
    let nb = negImg.pixels[midIdx + 2]
    #expect(nr > ng && ng > nb && nb > 0.05)

    // 2. Neutral 18% gray card must stay neutral (~0.18, R ≈ G ≈ B) with DIR couplers enabled across all color stocks.
    let gray = makeUniformImage(width: 32, height: 32, value: 0.18)

    for stockID in ["vision3_500t", "liminal_640t", "portra_400"] {
        let (out, _) = try pipeline.render(
            gray,
            options: RenderOptions(stockID: stockID, readout: .scanner, halationScale: 0.0, enableDIR: true, grainMode: .none)
        )
        let c = (16 * 32 + 16) * 4
        let r = out.pixels[c], g = out.pixels[c + 1], b = out.pixels[c + 2]
        #expect(abs(r - 0.18) < 0.02, "Expected mid-gray R ~0.18 for \(stockID), got \(r)")
        #expect(abs(g - 0.18) < 0.02, "Expected mid-gray G ~0.18 for \(stockID), got \(g)")
        #expect(abs(b - 0.18) < 0.02, "Expected mid-gray B ~0.18 for \(stockID), got \(b)")
        #expect(abs(r - g) < 0.01 && abs(g - b) < 0.01, "Neutral drift in \(stockID): \(r), \(g), \(b)")
    }
}

@Test func hdRampMonotonicityAndShoulderCompression() throws {
    let ctx = try makeTestContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)

    let chart = RawLoader.makeSyntheticChart(width: 256, height: 128, colorSpace: .linearDisplayP3)
    let (out, _) = try pipeline.render(
        chart,
        options: RenderOptions(stockID: "vision3_500t", readout: .scanner, halationScale: 0.0, grainMode: .none)
    )

    let y = 16
    var prevLum: Float = -1.0
    for step in 0..<16 {
        let x = 8 + step * 15
        let idx = (y * 256 + x) * 4
        let r = out.pixels[idx], g = out.pixels[idx + 1], b = out.pixels[idx + 2]
        #expect(r.isFinite && g.isFinite && b.isFinite)
        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
        #expect(lum >= prevLum - 1e-4, "Ramp not monotonic at step \(step): \(lum) < \(prevLum)")
        prevLum = lum
    }
    let lampIdx = (Int(128.0 * 0.75) * 256 + 128) * 4
    let lampR = out.pixels[lampIdx]
    #expect(lampR > 0.6 && lampR < 5.0 && lampR.isFinite)
}

@Test func physicalHalationIsRedDominantAndResolutionIndependent() throws {
    let ctx = try makeTestContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)

    func makePointLight(width: Int, height: Int) -> LinearImage {
        var px = [Float](repeating: 0.002, count: width * height * 4)
        let cx = Float(width) * 0.5
        let cy = Float(height) * 0.5
        let rPx = (0.35 / 36.0) * Float(width)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let dx = Float(x) - cx
                let dy = Float(y) - cy
                if dx * dx + dy * dy <= rPx * rPx {
                    px[idx] = 25.0
                    px[idx + 1] = 25.0
                    px[idx + 2] = 25.0
                }
                px[idx + 3] = 1.0
            }
        }
        return LinearImage(width: width, height: height, colorSpace: .linearDisplayP3, pixels: px)
    }

    let imgSmall = makePointLight(width: 600, height: 400)
    let imgLarge = makePointLight(width: 1200, height: 800)

    let (limSmall, _) = try pipeline.render(imgSmall, options: RenderOptions(stockID: "liminal_640t", readout: .scanner, grainMode: .none))
    let (limLarge, _) = try pipeline.render(imgLarge, options: RenderOptions(stockID: "liminal_640t", readout: .scanner, grainMode: .none))
    let (v3Small, _) = try pipeline.render(imgSmall, options: RenderOptions(stockID: "vision3_500t", readout: .scanner, grainMode: .none))

    let probeSmallX = 300 + Int((0.85 / 36.0) * 600.0)
    let probeLargeX = 600 + Int((0.85 / 36.0) * 1200.0)

    let sIdx = (200 * 600 + probeSmallX) * 4
    let lIdx = (400 * 1200 + probeLargeX) * 4

    let limR = limSmall.pixels[sIdx]
    let limG = limSmall.pixels[sIdx + 1]
    let limB = limSmall.pixels[sIdx + 2]
    let v3R = v3Small.pixels[sIdx]
    let limLargeR = limLarge.pixels[lIdx]

    #expect(limR > limG * 1.4 && limG > limB, "Expected red-dominant halo on liminal_640t, got R=\(limR) G=\(limG) B=\(limB)")
    #expect(limR > v3R * 2.5, "Expected liminal_640t halo (\(limR)) >> vision3_500t remjet-intact halo (\(v3R))")
    let relDiff = abs(limR - limLargeR) / max(limR, 1e-4)
    #expect(relDiff < 0.15, "Expected resolution-independent physical halo at 0.85 mm: 600px=\(limR), 1200px=\(limLargeR)")
}

@Test func triXBlackAndWhiteIsMonochromeAndPanchromatic() throws {
    let ctx = try makeTestContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)

    let chart = RawLoader.makeSyntheticChart(width: 256, height: 128, colorSpace: .linearDisplayP3)
    let (out, _) = try pipeline.render(chart, options: RenderOptions(stockID: "trix_400", readout: .scanner, grainMode: .crystal))

    for i in stride(from: 0, to: out.pixels.count, by: 4) {
        let r = out.pixels[i], g = out.pixels[i + 1], b = out.pixels[i + 2]
        #expect(abs(r - g) < 1e-5 && abs(g - b) < 1e-5)
    }
}

@Test func tungstenDaylightWhiteBalanceShiftAndOpticalPrintReadout() throws {
    let ctx = try makeTestContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)

    let gray = makeUniformImage(width: 32, height: 32, value: 0.18)

    let (daylightOnTungsten, _) = try pipeline.render(
        gray,
        options: RenderOptions(stockID: "liminal_640t", readout: .scanner, whiteBalanceKelvin: 5500, halationScale: 0.0, grainMode: .none)
    )
    let c = (16 * 32 + 16) * 4
    #expect(daylightOnTungsten.pixels[c + 2] > daylightOnTungsten.pixels[c + 1])
    #expect(daylightOnTungsten.pixels[c + 1] > daylightOnTungsten.pixels[c])

    for readout in [ReadoutMode.print2383, ReadoutMode.printRA4] {
        let (printed, _) = try pipeline.render(
            gray,
            options: RenderOptions(stockID: "vision3_500t", readout: readout, halationScale: 0.0, grainMode: .none)
        )
        let r = printed.pixels[c], g = printed.pixels[c + 1], b = printed.pixels[c + 2]
        #expect(r > 0.05 && r < 0.6 && g > 0.05 && g < 0.6 && b > 0.05 && b < 0.6)
        #expect(abs(r - g) < 0.05 && abs(g - b) < 0.05, "Optical print \(readout.rawValue) neutral drift: \(r), \(g), \(b)")
    }
}

// MARK: - Milestone 2 Silver Halide Crystal & Dye-Cloud Physics Tests

@Test func crystalGrainConservesNeutralMean() throws {
    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: coreAddons)
    let gray = makeUniformImage(width: 256, height: 256, value: 0.18)

    let (macro, _) = try pipeline.render(
        gray,
        options: RenderOptions(stockID: "liminal_640t", readout: .scanner, halationScale: 0.0, grainMode: .none)
    )
    let macroStats = interiorStats(macro)

    for mode in [GrainMode.fast, .crystal] {
        let (out, metrics) = try pipeline.render(
            gray,
            options: RenderOptions(stockID: "liminal_640t", readout: .scanner, halationScale: 0.0, grainMode: mode)
        )
        #expect(metrics.simulatedCrystals > 1_000_000_000)
        let stats = interiorStats(out)
        // Mean must match macro baseline within 6% (accounting for small physical transmittance-averaging Callier shift).
        let relErrG = abs(stats.mean.y - macroStats.mean.y) / max(macroStats.mean.y, 1e-4)
        #expect(relErrG < 0.06, "Mode \(mode.rawValue) mean drift: got \(stats.mean.y), macro \(macroStats.mean.y)")
        #expect(abs(stats.mean.x - stats.mean.y) < 0.015 && abs(stats.mean.y - stats.mean.z) < 0.015)
        // On 256x256 (140.6 um pixel pitch on 35mm), Siedentopf law predicts stdLum ~0.0020 for Liminal 640T.
        #expect(stats.stdLum > 0.0012 && stats.stdLum < 0.005, "Expected physical Siedentopf stdLum ~0.0020 in \(mode.rawValue), got \(stats.stdLum)")
    }
}

@Test func granularityOrderingMatchesStockPhysics() throws {
    let ctx = try makeTestContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)
    let gray = makeUniformImage(width: 1536, height: 64, value: 0.18) // a strip: the cost follows the film area

    func measureStd(_ stockID: String) throws -> Float {
        let (out, _) = try pipeline.render(
            gray,
            options: RenderOptions(stockID: stockID, readout: .scanner, halationScale: 0.0, grainMode: .crystal)
        )
        return interiorStats(out).stdLum
    }

    let sPortra = try measureStd("portra_400")
    let sV3 = try measureStd("vision3_500t")
    let sLiminal = try measureStd("liminal_640t")
    let sTriX = try measureStd("trix_400")

    #expect(sPortra < sV3, "Expected Portra 400 (\(sPortra)) finer than Vision3 500T (\(sV3))")
    #expect(sV3 < sLiminal, "Expected Vision3 500T (\(sV3)) finer than Liminal 640T (\(sLiminal))")
    #expect(sLiminal < sTriX, "Expected Liminal 640T (\(sLiminal)) finer than Tri-X 400 (\(sTriX))")
}

@Test func grainScalesPhysicallyWithFilmGauge() throws {
    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: coreAddons)
    let gray = makeUniformImage(width: 1536, height: 64, value: 0.18) // a strip: the cost follows the film area

    func measureGauge(_ gauge: FilmGauge) throws -> Float {
        let (out, _) = try pipeline.render(
            gray,
            options: RenderOptions(stockID: "liminal_640t", readout: .scanner, halationScale: 0.0, gauge: gauge, grainMode: .crystal)
        )
        return interiorStats(out).stdLum
    }

    let stdHalf = try measureGauge(.halfFrame)
    let std35 = try measureGauge(.fullFrame35mm)
    let std120 = try measureGauge(.mediumFormat120)

    #expect(std120 < std35, "Expected 120 medium format (\(std120)) finer than 35mm (\(std35))")
    #expect(std35 < stdHalf, "Expected 35mm (\(std35)) finer than half-frame (\(stdHalf))")
}

@Test func crystalSeedIsBitExactDeterministic() throws {
    let ctx = try makeTestContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)
    let gray = makeUniformImage(width: 1024, height: 16, value: 0.18) // a wide strip: the cost follows the film area

    let optsA = RenderOptions(stockID: "vision3_500t", readout: .scanner, halationScale: 0.0, grainMode: .crystal, seed: 1337)
    let optsB = RenderOptions(stockID: "vision3_500t", readout: .scanner, halationScale: 0.0, grainMode: .crystal, seed: 1338)

    let (run1, _) = try pipeline.render(gray, options: optsA)
    let (run2, _) = try pipeline.render(gray, options: optsA)
    let (run3, _) = try pipeline.render(gray, options: optsB)

    #expect(run1.pixels == run2.pixels)
    #expect(run1.pixels != run3.pixels)
}

@Test func microscopeResolvesIndividualCrystalsAndMonochromeTriX() throws {
    let ctx = try makeTestContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)
    let gray = makeUniformImage(width: 128, height: 128, value: 0.18)

    let (colorMicro, metrics) = try pipeline.renderMicroscope(
        gray,
        options: RenderOptions(stockID: "liminal_640t", readout: .scanner, halationScale: 0.0),
        centerNormX: 0.5,
        centerNormY: 0.5,
        fovMm: 0.25,
        outputSize: 256
    )
    #expect(colorMicro.width == 256 && colorMicro.height == 256)
    #expect(metrics.simulatedCrystals > 100_000)
    let stats = interiorStats(colorMicro)
    #expect(stats.stdLum > 0.02, "Expected distinct microscopic dye cloud contrast, got \(stats.stdLum)")

    let (bwMicro, _) = try pipeline.renderMicroscope(
        gray,
        options: RenderOptions(stockID: "trix_400", readout: .scanner, halationScale: 0.0),
        centerNormX: 0.5,
        centerNormY: 0.5,
        fovMm: 0.25,
        outputSize: 256
    )
    for i in stride(from: 0, to: bwMicro.pixels.count, by: 4) {
        #expect(abs(bwMicro.pixels[i] - bwMicro.pixels[i + 1]) < 1e-5)
        #expect(abs(bwMicro.pixels[i + 1] - bwMicro.pixels[i + 2]) < 1e-5)
    }
}

@Test func linearImageDownsamplerPreservesAspectAndEnergy() {
    let chart = RawLoader.makeSyntheticChart(width: 1200, height: 800, colorSpace: .linearDisplayP3)
    let small = chart.downsampled(maxLongEdge: 300)
    #expect(small.width == 300)
    #expect(small.height == 200)
    #expect(small.colorSpace == chart.colorSpace)

    // Already smaller than target returns unchanged dimensions.
    let same = small.downsampled(maxLongEdge: 600)
    #expect(same.width == 300 && same.height == 200)

    // Linear area-box downsampling preserves exact mean radiance on uniform fields.
    let uniform = makeUniformImage(width: 333, height: 222, value: 0.42)
    let down = uniform.downsampled(maxLongEdge: 100)
    #expect(down.width == 100)
    let stats = interiorStats(down)
    #expect(abs(stats.mean.x - 0.42) < 1e-4)
    #expect(abs(stats.mean.y - 0.42) < 1e-4)
    #expect(abs(stats.mean.z - 0.42) < 1e-4)
}

@Test func renderSessionMatchesPipelineAndCachesMacroForMicroscope() throws {
    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: coreAddons)
    let chart = RawLoader.makeSyntheticChart(width: 600, height: 400, colorSpace: .linearDisplayP3)
    let opts = RenderOptions(
        stockID: "liminal_640t",
        readout: .scanner,
        exposureEV: 0.25,
        grainMode: .fast,
        seed: 77
    )

    let (refImg, _) = try pipeline.render(chart, options: opts)
    let session = try FilmRenderSession(pipeline: pipeline, image: chart)
    let (sessImg, dispTex, metrics1) = try session.renderImageAndDisplayTexture(options: opts)

    #expect(dispTex.width == 600 && dispTex.height == 400)
    #expect(dispTex.pixelFormat == .rgba16Float)
    #expect(metrics1.width == 600 && metrics1.height == 400)

    var maxDiff: Float = 0.0
    for i in 0..<refImg.pixels.count {
        maxDiff = max(maxDiff, abs(refImg.pixels[i] - sessImg.pixels[i]))
    }
    #expect(maxDiff < 1e-5, "Session render diverged from FilmPipeline.render by \(maxDiff)")

    // Live Grain Microscope with same macro options must reuse cached macroDensityTex (commandBufferCount == 2).
    let (microTex, microMetrics) = try session.renderMicroscopeTexture(
        options: opts,
        centerNormX: 0.5,
        centerNormY: 0.5,
        fovMm: 0.35,
        outputSize: 256
    )
    #expect(microTex.width == 256 && microTex.height == 256)
    #expect(microMetrics.commandBufferCount == 2)
    #expect(microMetrics.simulatedCrystals > 100_000)

    // Changing only scan contrast or readout reuses the cached stock, macro and grain density: one readout
    // command buffer, and the result still matches a from-scratch render.
    for changed in [
        RenderOptions(stockID: "liminal_640t", readout: .scanner, exposureEV: 0.25, scanContrast: 1.3, grainMode: .fast, seed: 77),
        RenderOptions(stockID: "liminal_640t", readout: .negative, exposureEV: 0.25, scanContrast: 1.3, grainMode: .fast, seed: 77)
    ] {
        let (ref2, _) = try pipeline.render(chart, options: changed)
        let (sess2, _, metrics2) = try session.renderImageAndDisplayTexture(options: changed)
        #expect(metrics2.commandBufferCount == 1)
        #expect(metrics2.simulatedCrystals == metrics1.simulatedCrystals)
        var diff2: Float = 0.0
        for i in 0..<ref2.pixels.count {
            diff2 = max(diff2, abs(ref2.pixels[i] - sess2.pixels[i]))
        }
        #expect(diff2 < 1e-5, "Cached-grain session render diverged by \(diff2) for \(changed.readout.rawValue)")
    }
}

@Test func gaussianBlurKernelIsNormalizedAndBypassesZeroSigma() {
    #expect(FilmPipeline.gaussianHalfKernel(sigmaPx: 0.0) == nil)
    #expect(FilmPipeline.gaussianHalfKernel(sigmaPx: 1e-5) == nil)
    #expect(FilmPipeline.gaussianHalfKernel(sigmaPx: .nan) == nil)
    for sigma: Float in [0.3, 1.7, 12.0, 40.0, 500.0] {
        guard let w = FilmPipeline.gaussianHalfKernel(sigmaPx: sigma) else {
            Issue.record("Expected a kernel for sigma \(sigma)")
            continue
        }
        #expect(w.count - 1 == min(Int(ceilf(3.0 * sigma)), FilmPipeline.maxBlurRadius))
        let total = w[0] + 2.0 * w[1...].reduce(0, +)
        #expect(abs(total - 1.0) < 1e-5)
        #expect(zip(w, w.dropFirst()).allSatisfy { $0 >= $1 })
    }
    // Radii above 96 px (42 MP halation) are no longer truncated.
    #expect(FilmPipeline.gaussianHalfKernel(sigmaPx: 40.0)!.count == 121)
}

@Test func chunkedCrystalRenderSupportsCancellation() throws {
    let ctx = try makeTestContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)
    let gray = makeUniformImage(width: 512, height: 512, value: 0.18)
    let opts = RenderOptions(stockID: "portra_400", grainMode: .crystal, seed: 1)

    var bandCallbacks = 0
    #expect(throws: FilmPipelineError.self) {
        _ = try pipeline.render(
            gray,
            options: opts,
            progress: { _ in bandCallbacks += 1 },
            isCancelled: { bandCallbacks >= 1 }
        )
    }
    #expect(bandCallbacks <= 1)
}

@Test func microscope3DExtractionAndRenderPipelinesWorkPhysically() throws {
    let ctx = try makeTestContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)

    // Verify all 3D render pipelines compile cleanly with 4x MSAA + depth32Float.
    _ = try ctx.makeRenderPipeline(
        vertexFunction: "m3d_crystal_vert",
        fragmentFunction: "m3d_crystal_frag",
        colorPixelFormat: .bgra8Unorm,
        depthPixelFormat: .depth32Float,
        blendMode: .alpha,
        sampleCount: 4
    )
    _ = try ctx.makeRenderPipeline(
        vertexFunction: "m3d_cloud_vert",
        fragmentFunction: "m3d_cloud_frag",
        colorPixelFormat: .bgra8Unorm,
        depthPixelFormat: .depth32Float,
        blendMode: .premultipliedAlpha,
        sampleCount: 4
    )
    _ = try ctx.makeRenderPipeline(
        vertexFunction: "m3d_slab_vert",
        fragmentFunction: "m3d_slab_frag",
        colorPixelFormat: .bgra8Unorm,
        depthPixelFormat: .depth32Float,
        blendMode: .alpha,
        sampleCount: 4
    )
    _ = try ctx.makeRenderPipeline(
        vertexFunction: "m3d_line_vert",
        fragmentFunction: "m3d_line_frag",
        colorPixelFormat: .bgra8Unorm,
        depthPixelFormat: .depth32Float,
        blendMode: .additive,
        sampleCount: 4
    )

    let gray = makeUniformImage(width: 256, height: 256, value: 0.18)
    let session = try FilmRenderSession(pipeline: pipeline, image: gray)

    let trix = try session.extractMicroscope3D(
        options: RenderOptions(stockID: "trix_400", seed: 42),
        centerNormX: 0.5, centerNormY: 0.5, fovUm: 35.0
    )
    let v3 = try session.extractMicroscope3D(
        options: RenderOptions(stockID: "vision3_500t", seed: 42),
        centerNormX: 0.5, centerNormY: 0.5, fovUm: 35.0
    )
    let liminal = try session.extractMicroscope3D(
        options: RenderOptions(stockID: "liminal_640t", seed: 42),
        centerNormX: 0.5, centerNormY: 0.5, fovUm: 35.0
    )
    let portra = try session.extractMicroscope3D(
        options: RenderOptions(stockID: "portra_400", seed: 42),
        centerNormX: 0.5, centerNormY: 0.5, fovUm: 35.0
    )

    // Physical crystal density ordering: Tri-X < Liminal 640T < Vision3 500T < Portra 400
    #expect(trix.totalCrystalsInPatch > 500)
    #expect(trix.totalCrystalsInPatch < liminal.totalCrystalsInPatch)
    #expect(liminal.totalCrystalsInPatch < v3.totalCrystalsInPatch)
    #expect(v3.totalCrystalsInPatch < portra.totalCrystalsInPatch)

    // Developed + undeveloped subsets both present at mid-gray
    #expect(v3.developedCrystalsInPatch > 0 && v3.developedCrystalsInPatch < v3.totalCrystalsInPatch)
    #expect(v3.hasRemjet == true)
    #expect(liminal.hasRemjet == false)
    #expect(liminal.halationStrength.x > v3.halationStrength.x * 5.0)
    #expect(trix.isBW == true && trix.rayGridSamples.count == 25)
    // Crystal habit defaults: tabular for color stocks, cubic for conventional B&W.
    #expect(v3.grainHabit == .tabular && liminal.grainHabit == .tabular && portra.grainHabit == .tabular)
    #expect(trix.grainHabit == .cubic)

    // Developed instances fill the front of the buffer, undeveloped ones the back, with no overlap.
    let instances = v3.instanceBuffer.contents().bindMemory(
        to: Crystal3DInstance.self, capacity: v3.instanceBuffer.length / MemoryLayout<Crystal3DInstance>.stride
    )
    #expect(v3.developedInstanceCount > 0 && v3.undevelopedInstanceCount > 0)
    #expect(v3.developedInstanceCount <= v3.undevelopedInstanceStart)
    #expect((0..<v3.developedInstanceCount).allSatisfy { instances[$0].developed == 1 })
    #expect((v3.undevelopedInstanceStart..<(v3.undevelopedInstanceStart + v3.undevelopedInstanceCount)).allSatisfy {
        instances[$0].developed == 0
    })

    // Safety cap enforcement
    let capped = try session.extractMicroscope3D(
        options: RenderOptions(stockID: "portra_400", seed: 42),
        centerNormX: 0.5, centerNormY: 0.5, fovUm: 60.0,
        maxInstances: 2048
    )
    #expect(capped.instanceCount <= 2048 && capped.instanceCount > 1700)
    #expect(capped.wasCapped == true)
    #expect(capped.totalCrystalsInPatch > 100_000)
}

@Test func crystalMeshAtlasShapesAreOutwardFacingAndHabitIsDecodable() throws {
    let atlas = Microscope3DGeometry.buildCrystalMeshAtlas()
    let slot = Microscope3DGeometry.crystalVertsPerShape
    #expect(atlas.count == Microscope3DGeometry.CrystalShape.allCases.count * slot)

    let expectedTriangles: [Microscope3DGeometry.CrystalShape: Int] = [
        .hexagon: 36, .truncatedTriangle: 36, .triangle: 18, .cube: 12, .octahedron: 8,
    ]
    for shape in Microscope3DGeometry.CrystalShape.allCases {
        let mesh = Microscope3DGeometry.buildCrystalMesh(shape)
        #expect(mesh.count == expectedTriangles[shape]! * 3, "\(shape) triangle count")
        // Atlas slot holds the mesh followed by zero-area padding.
        let base = shape.rawValue * slot
        #expect(atlas[base..<(base + mesh.count)].map(\.pos) == mesh.map(\.pos))
        #expect(atlas[(base + mesh.count)..<(base + slot)].allSatisfy { simd_length(SIMD3($0.pos.x, $0.pos.y, $0.pos.z)) == 0 })

        for t in stride(from: 0, to: mesh.count, by: 3) {
            let a = SIMD3(mesh[t].pos.x, mesh[t].pos.y, mesh[t].pos.z)
            let b = SIMD3(mesh[t + 1].pos.x, mesh[t + 1].pos.y, mesh[t + 1].pos.z)
            let c = SIMD3(mesh[t + 2].pos.x, mesh[t + 2].pos.y, mesh[t + 2].pos.z)
            let n = SIMD3(mesh[t].normal.x, mesh[t].normal.y, mesh[t].normal.z)
            #expect(simd_length(simd_cross(b - a, c - a)) > 1e-4, "\(shape) has a degenerate triangle")
            #expect(simd_dot(n, simd_normalize(simd_cross(b - a, c - a))) > 0.999, "\(shape) winding disagrees with normal")
            #expect(simd_dot(n, a + b + c) > 0, "\(shape) normal points inward")
        }
    }

    // Explicit habit in a stock profile overrides the kind-based default.
    let addons = AddonLibrary(userAddonsRoot: FileManager.default.temporaryDirectory.appendingPathComponent("latent-habit-\(UUID().uuidString)"))
    var stock = try addons.stock(id: "liminal_640t")
    #expect(stock.grainHabit == nil && stock.resolvedGrainHabit == .tabular)
    stock.grainHabit = .octahedral
    let decoded = try JSONDecoder().decode(FilmStockProfile.self, from: JSONEncoder().encode(stock))
    #expect(decoded.resolvedGrainHabit == .octahedral)
}

@Test func microscope3DCutawayGeometryBuffersAndOffscreenRenderPass() throws {
    let ctx = try makeTestContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)
    let device = ctx.device

    let crystalPSO = try ctx.makeRenderPipeline(
        vertexFunction: "m3d_crystal_vert",
        fragmentFunction: "m3d_crystal_frag",
        colorPixelFormat: .bgra8Unorm,
        depthPixelFormat: .depth32Float,
        blendMode: .alpha,
        sampleCount: 4,
        serialize: false
    )
    let cloudPSO = try ctx.makeRenderPipeline(
        vertexFunction: "m3d_cloud_vert",
        fragmentFunction: "m3d_cloud_frag",
        colorPixelFormat: .bgra8Unorm,
        depthPixelFormat: .depth32Float,
        blendMode: .premultipliedAlpha,
        sampleCount: 4,
        serialize: false
    )
    let slabPSO = try ctx.makeRenderPipeline(
        vertexFunction: "m3d_slab_vert",
        fragmentFunction: "m3d_slab_frag",
        colorPixelFormat: .bgra8Unorm,
        depthPixelFormat: .depth32Float,
        blendMode: .alpha,
        sampleCount: 4,
        serialize: false
    )
    let linePSO = try ctx.makeRenderPipeline(
        vertexFunction: "m3d_line_vert",
        fragmentFunction: "m3d_line_frag",
        colorPixelFormat: .bgra8Unorm,
        depthPixelFormat: .depth32Float,
        blendMode: .alpha,
        sampleCount: 4,
        serialize: false
    )
    _ = try ctx.makeRenderPipeline(
        vertexFunction: "m3d_line_vert",
        fragmentFunction: "m3d_line_frag",
        colorPixelFormat: .bgra8Unorm,
        depthPixelFormat: .depth32Float,
        blendMode: .additive,
        sampleCount: 4,
        serialize: false
    )
    ctx.flushBinaryArchive()

    let dwDesc = MTLDepthStencilDescriptor()
    dwDesc.depthCompareFunction = .less
    dwDesc.isDepthWriteEnabled = true
    let depthWriteState = try #require(device.makeDepthStencilState(descriptor: dwDesc))

    let drDesc = MTLDepthStencilDescriptor()
    drDesc.depthCompareFunction = .less
    drDesc.isDepthWriteEnabled = false
    let depthReadOnlyState = try #require(device.makeDepthStencilState(descriptor: drDesc))

    let atlasVerts = Microscope3DGeometry.buildCrystalMeshAtlas()
    #expect(atlasVerts.count == Microscope3DGeometry.CrystalShape.allCases.count * Microscope3DGeometry.crystalVertsPerShape)
    let atlasBuf = try #require(atlasVerts.withUnsafeBytes { ptr in
        device.makeBuffer(
            bytes: ptr.baseAddress!,
            length: atlasVerts.count * MemoryLayout<Microscope3DCrystalVertex>.stride,
            options: .storageModeShared
        )
    })

    let gray = makeUniformImage(width: 128, height: 128, value: 0.18)
    let session = try FilmRenderSession(pipeline: pipeline, image: gray)

    func makeVertexBuffer<T>(_ verts: [T]) throws -> MTLBuffer? {
        guard !verts.isEmpty else { return nil }
        let buf: MTLBuffer? = verts.withUnsafeBytes { ptr in
            device.makeBuffer(
                bytes: ptr.baseAddress!,
                length: verts.count * MemoryLayout<T>.stride,
                options: .storageModeShared
            )
        }
        let required: MTLBuffer = try #require(buf)
        return required
    }

    func renderCutawayOffscreen(data: Microscope3DData, width: Int, height: Int, explode: Float) throws -> (nonClearPixels: Int, msaaW: Int, msaaH: Int) {
        let layout = Microscope3DLayerLayout.compute(isBW: data.isBW, explode: explode, fovUm: data.fovUm)
        let slabs = Microscope3DGeometry.buildSlabGeometry(
            halfFov: 0.5 * data.fovUm,
            layout: layout,
            isBW: data.isBW,
            backing: data.backing
        )

        let transBytes = slabs.translucent.count * MemoryLayout<Microscope3DSlabVertex>.stride
        let edgeBytes = slabs.edges.count * MemoryLayout<Microscope3DLineVertex>.stride
        if !data.isBW {
            // Color-stock slab/edge vertex arrays exceed Metal's 4,096 B setVertexBytes limit and must use MTLBuffer.
            #expect(transBytes > 4096, "Expected color translucent slabs > 4096 B for \(data.stockID), got \(transBytes)")
            #expect(edgeBytes > 4096, "Expected color wireframe edges > 4096 B for \(data.stockID), got \(edgeBytes)")
        }

        let opaqueBuf = try makeVertexBuffer(slabs.opaqueBack)
        let transBuf = try makeVertexBuffer(slabs.translucent)
        let edgesBuf = try makeVertexBuffer(slabs.edges)

        let attachments = try #require(Microscope3DGeometry.makeAttachments(device: device, width: width, height: height, sampleCount: 4))
        #expect(attachments.msaaColor.width == width && attachments.msaaColor.height == height)
        #expect(attachments.depth.width == width && attachments.depth.height == height)

        let resolveDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        resolveDesc.storageMode = .shared
        resolveDesc.usage = [.renderTarget, .shaderRead]
        let resolveTex = try #require(device.makeTexture(descriptor: resolveDesc))

        let stackH = layout.totalTopY - layout.totalBottomY
        let boundingRadius = max(data.fovUm * 0.88, stackH * 0.85)
        let camDist = boundingRadius * 1.92
        let yaw: Float = 0.62
        let pitch: Float = 0.34
        let eye = SIMD3<Float>(
            camDist * cos(pitch) * sin(yaw),
            camDist * sin(pitch),
            camDist * cos(pitch) * cos(yaw)
        )
        let target = SIMD3<Float>(0, 0, 0)
        let worldUp = SIMD3<Float>(0, 1, 0)
        let forward = simd_normalize(target - eye)
        let right = simd_normalize(simd_cross(forward, worldUp))
        let up = simd_normalize(simd_cross(right, forward))
        let view = Microscope3DGeometry.makeLookAtMatrix(eye: eye, target: target, up: worldUp)
        let proj = Microscope3DGeometry.makePerspectiveMatrix(
            fovYRadians: 38.0 * .pi / 180.0,
            aspect: Float(width) / Float(height),
            nearZ: 0.5,
            farZ: camDist * 8.0
        )

        var uniforms = Microscope3DSceneUniforms(
            viewProj: proj * view,
            cameraPos: SIMD4<Float>(eye, 1.0),
            cameraRight: SIMD4<Float>(right, 0.0),
            cameraUp: SIMD4<Float>(up, 0.0),
            layerMinY: SIMD4<Float>(layout.redMinY, layout.greenMinY, layout.blueMinY, layout.baseMinY),
            layerMaxY: SIMD4<Float>(layout.redMaxY, layout.greenMaxY, layout.blueMaxY, layout.baseMaxY),
            backingY: SIMD4<Float>(layout.backMinY, layout.backMaxY, layout.yFilterMinY, layout.yFilterMaxY),
            halation: SIMD4<Float>(data.halationStrength, 0.25),
            fovUm: data.fovUm,
            crystalScale: 1.0,
            cloudOpacity: 0.45,
            isBW: data.isBW ? 1 : 0,
            stage: 1,
            showUndeveloped: 1,
            hasRemjet: data.hasRemjet ? 1 : 0,
            rayGridRes: UInt32(data.rayGridRes),
            grainHabit: data.grainHabit.gpuCode
        )

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = attachments.msaaColor
        rp.colorAttachments[0].resolveTexture = resolveTex
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].storeAction = .multisampleResolve
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        rp.depthAttachment.texture = attachments.depth
        rp.depthAttachment.loadAction = .clear
        rp.depthAttachment.storeAction = .dontCare
        rp.depthAttachment.clearDepth = 1.0

        let cmdBuf = try #require(ctx.commandQueue.makeCommandBuffer())
        let enc = try #require(cmdBuf.makeRenderCommandEncoder(descriptor: rp))

        if let opaqueBuf, !slabs.opaqueBack.isEmpty {
            enc.setRenderPipelineState(slabPSO)
            enc.setDepthStencilState(depthWriteState)
            enc.setVertexBuffer(opaqueBuf, offset: 0, index: 0)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<Microscope3DSceneUniforms>.stride, index: 1)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<Microscope3DSceneUniforms>.stride, index: 1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: slabs.opaqueBack.count)
        }

        if data.instanceCount > 0 {
            enc.setRenderPipelineState(crystalPSO)
            enc.setDepthStencilState(depthWriteState)
            enc.setVertexBuffer(atlasBuf, offset: 0, index: 0)
            enc.setVertexBuffer(data.instanceBuffer, offset: 0, index: 1)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<Microscope3DSceneUniforms>.stride, index: 2)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<Microscope3DSceneUniforms>.stride, index: 2)
            if data.developedInstanceCount > 0 {
                enc.drawPrimitives(
                    type: .triangle,
                    vertexStart: 0,
                    vertexCount: Microscope3DGeometry.crystalVertsPerShape,
                    instanceCount: data.developedInstanceCount,
                    baseInstance: 0
                )
            }
            if data.undevelopedInstanceCount > 0 {
                enc.drawPrimitives(
                    type: .triangle,
                    vertexStart: 0,
                    vertexCount: Microscope3DGeometry.crystalVertsPerShape,
                    instanceCount: data.undevelopedInstanceCount,
                    baseInstance: data.undevelopedInstanceStart
                )
            }
        }

        if data.developedInstanceCount > 0 && !data.isBW {
            enc.setRenderPipelineState(cloudPSO)
            enc.setDepthStencilState(depthReadOnlyState)
            enc.setVertexBuffer(data.instanceBuffer, offset: 0, index: 0)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<Microscope3DSceneUniforms>.stride, index: 1)
            enc.drawPrimitives(
                type: .triangle,
                vertexStart: 0,
                vertexCount: 6,
                instanceCount: data.developedInstanceCount,
                baseInstance: 0
            )
        }

        if let transBuf, !slabs.translucent.isEmpty {
            enc.setRenderPipelineState(slabPSO)
            enc.setDepthStencilState(depthReadOnlyState)
            enc.setVertexBuffer(transBuf, offset: 0, index: 0)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<Microscope3DSceneUniforms>.stride, index: 1)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<Microscope3DSceneUniforms>.stride, index: 1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: slabs.translucent.count)
        }

        if let edgesBuf, !slabs.edges.isEmpty {
            enc.setRenderPipelineState(linePSO)
            enc.setDepthStencilState(depthReadOnlyState)
            enc.setVertexBuffer(edgesBuf, offset: 0, index: 0)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<Microscope3DSceneUniforms>.stride, index: 1)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<Microscope3DSceneUniforms>.stride, index: 1)
            enc.drawPrimitives(type: .line, vertexStart: 0, vertexCount: slabs.edges.count)
        }

        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        #expect(cmdBuf.error == nil, "Offscreen 3D cutaway render error for \(data.stockID): \(String(describing: cmdBuf.error))")

        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        resolveTex.getBytes(
            &bgra,
            bytesPerRow: width * 4,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )
        var nonClear = 0
        for i in stride(from: 0, to: bgra.count, by: 4) {
            if bgra[i] > 0 || bgra[i + 1] > 0 || bgra[i + 2] > 0 {
                nonClear += 1
            }
        }
        return (nonClear, attachments.msaaColor.width, attachments.msaaColor.height)
    }

    // Execute full 3D cutaway pass across color (remjet-free, remjet-backed, C-41) and B&W stocks.
    for stockID in ["liminal_640t", "vision3_500t", "portra_400", "trix_400"] {
        let data = try session.extractMicroscope3D(
            options: RenderOptions(stockID: stockID, seed: 42),
            centerNormX: 0.5,
            centerNormY: 0.5,
            fovUm: 30.0
        )
        let first = try renderCutawayOffscreen(data: data, width: 160, height: 120, explode: 0.25)
        #expect(first.nonClearPixels > 1000, "Expected visible 3D cutaway pixels for \(stockID)")
        #expect(first.msaaW == 160 && first.msaaH == 120)

        // Resize MSAA/depth attachments and resolve texture to a second dimension and re-render cleanly.
        if stockID == "liminal_640t" {
            let resized = try renderCutawayOffscreen(data: data, width: 240, height: 180, explode: 0.75)
            #expect(resized.nonClearPixels > first.nonClearPixels)
            #expect(resized.msaaW == 240 && resized.msaaH == 180)
        }
    }
}

@Test func metalShadersCompileIndependentlyOfFeatureOrder() throws {
    let tempCache = FileManager.default.temporaryDirectory
        .appendingPathComponent("FilmSimShaderOrder-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempCache) }

    // Microscope3D.metal must compile standalone without SilverHalide.metal (shared RNG lives in CrystalCommon.metal).
    let m3dOnly = try MetalContext(shaderNames: ["Microscope3D"], cacheDirectory: tempCache)
    _ = try m3dOnly.makeComputePipeline(functionName: "m3d_extract_crystals", serialize: false)
    _ = try m3dOnly.makeComputePipeline(functionName: "m3d_sample_ray_grid", serialize: false)

    // Reversed feature shader order must also compile cleanly.
    let reversed = try MetalContext(shaderNames: ["Microscope3D", "SilverHalide"], cacheDirectory: tempCache)
    _ = try reversed.makeComputePipeline(functionName: "m3d_extract_crystals", serialize: false)
    _ = try reversed.makeComputePipeline(functionName: "crystal_tiled_develop", serialize: false)
}

// MARK: - Tier 1 & Tier 2 Add-on System Tests

@Test func coreBundleShipsOnlyLiminalAndRendersStandalone() throws {
    let fm = FileManager.default
    let emptyAddons = fm.temporaryDirectory.appendingPathComponent("latent-empty-addons-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: emptyAddons, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: emptyAddons) }

    let coreOnly = AddonLibrary(userAddonsRoot: emptyAddons)
    #expect(coreOnly.availableStockIDs == ["liminal_640t"])
    #expect(coreOnly.availablePrintPaperIDs.isEmpty)

    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: coreOnly)
    let gray = makeUniformImage(width: 64, height: 64, value: 0.18)

    let (scan, _) = try pipeline.render(gray, options: RenderOptions(stockID: "liminal_640t", readout: .scanner, grainMode: .fast))
    let (neg, _) = try pipeline.render(gray, options: RenderOptions(stockID: "liminal_640t", readout: .negative, grainMode: .none))
    let session = try FilmRenderSession(pipeline: pipeline, image: gray)
    let m3d = try session.extractMicroscope3D(options: RenderOptions(stockID: "liminal_640t"), fovUm: 35.0)

    #expect(interiorStats(scan).mean.y > 0.10)
    #expect(interiorStats(neg).mean.x > interiorStats(neg).mean.z)
    #expect(m3d.totalCrystalsInPatch > 1000 && m3d.hasRemjet == false)

    // Verify folder-level pack import installs the entire KodakStarterPack cleanly.
    let expanded = AddonLibrary.expandAddonFiles(from: [starterPackURL()])
    #expect(expanded.count == 6)
    for url in expanded {
        _ = try coreOnly.importAddon(from: url)
    }
    #expect(coreOnly.availableStockIDs.contains("vision3_500t"))
    #expect(coreOnly.availableStockIDs.contains("portra_400"))
    #expect(coreOnly.availableStockIDs.contains("ektachrome_e100"))
    #expect(coreOnly.availableStockIDs.contains("trix_400"))
    #expect(coreOnly.availablePrintPaperIDs.contains("kodak_2383"))
    #expect(coreOnly.availablePrintPaperIDs.contains("ra4_endura"))
    #expect(coreOnly.loadWarnings.isEmpty)
}

/// Liminal 640T and the starter pack are derived from spectral_film_lut, whose MIT licence asks for its notice in every copy (H13, M51).
@Test func upstreamLicenceTravelsWithTheData() throws {
    let name = "LICENSE-spectral_film_lut"
    let inApp = try #require(Bundle.module.url(forResource: name, withExtension: "txt", subdirectory: "Profiles"))
    let inPack = starterPackURL().appendingPathComponent("\(name).txt")
    for url in [inApp, inPack] {
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("Copyright (c) 2026 Jan Lohse"))
        #expect(text.contains("The above copyright notice and this permission notice shall be included"))
    }
    #expect(Bundle.module.url(forResource: "LICENSE-colour-science", withExtension: "txt", subdirectory: "Profiles") != nil)
    #expect(try makeStarterPackAddons().stock(id: "liminal_640t").description?.contains("spectral_film_lut") == true)
}

@Test func profileValidationRejectsMalformedStocksAndPapers() throws {
    let starter = makeStarterPackAddons()
    var badStock = try starter.stock(id: "liminal_640t")
    try badStock.validate()

    badStock.sensitivity[0] = [Float](repeating: 0.5, count: 40) // wrong spectral band count
    #expect(throws: AddonError.self) {
        try badStock.validate()
    }

    var badHD = try starter.stock(id: "liminal_640t")
    badHD.hdLogE[1] = [0.0, 0.5, 0.4] // non-monotonic
    #expect(throws: AddonError.self) {
        try badHD.validate()
    }

    var badPaper = try starter.printPaper(id: "kodak_2383")
    try badPaper.validate()
    badPaper.baseDensity = [0.1, 0.2] // wrong band count
    #expect(throws: AddonError.self) {
        try badPaper.validate()
    }
}

@Test func cubeLUTParserValidatesAndRejectsMalformedInputs() throws {
    let identityCube = makeCubeText(title: "Test Identity", size: 4) { r, g, b in (r, g, b) }
    let parsed = try CubeLUT.parse(identityCube, id: "test_id")
    #expect(parsed.id == "test_id")
    #expect(parsed.title == "Test Identity")
    #expect(parsed.size == 4)
    #expect(parsed.entries.count == 64)

    let bad1D = """
    LUT_1D_SIZE 2
    0 0 0
    1 1 1
    """
    #expect(throws: CubeLUTError.self) {
        _ = try CubeLUT.parse(bad1D, id: "bad1d")
    }

    let truncated = """
    LUT_3D_SIZE 2
    0 0 0
    1 1 1
    """
    #expect(throws: CubeLUTError.self) {
        _ = try CubeLUT.parse(truncated, id: "trunc")
    }
}

/// REVIEW.md M31: data lines are read in a faster way, which must give the same numbers and line numbers.
@Test func cubeLUTParserReadsEveryWayOfWritingANumber() throws {
    let rows = ["0 0 0", "\t1.5e-3  +.25\t-7 ", "0.1 0.2 0.3 # note", "  0.30000001 1E2 5.", "\u{A0}0.5 0.5 0.5", "1 1 1", "0.123456789 0 1", "9 8 7"]
    for newline in ["\n", "\r\n", "\r"] {
        let lut = try CubeLUT.parse((["# comment", "LUT_3D_SIZE 2", ""] + rows).joined(separator: newline), id: "x")
        #expect(lut.entries[1] == SIMD4<Float>(1.5e-3, 0.25, -7, 1))
        #expect(lut.entries[2] == SIMD4<Float>(0.1, 0.2, 0.3, 1))
        #expect(lut.entries[3] == SIMD4<Float>(0.30000001, 100, 5, 1))
        #expect(lut.entries[4] == SIMD4<Float>(0.5, 0.5, 0.5, 1))
        #expect(lut.entries[6].x == Float("0.123456789"))
    }
    for (bad, text) in [("0 nan 0", "0 nan 0"), ("0 0", "0 0"), ("0 1,5 0", "0 1,5 0"), ("0 1e99 0", "0 1e99 0")] {
        #expect { _ = try CubeLUT.parse("LUT_3D_SIZE 2\r\n0 0 0\r\n\(bad)\r\n1 1 1", id: "x") } throws: { error in
            guard case let CubeLUTError.invalidEntry(line, shown) = error else { return false }
            return line == 3 && shown == text
        }
    }
}

@Test func reloadingAddonsReadsOnlyNewAndChangedLUTs() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("latent-lut-cache-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = AddonLibrary(userAddonsRoot: root)
    try library.ensureDirectoriesExist()
    let a = library.lutsDirectory.appendingPathComponent("a.cube")
    let b = library.lutsDirectory.appendingPathComponent("b.cube")
    try makeCubeText(title: "A", size: 2) { r, g, b in (r, g, b) }.write(to: a, atomically: true, encoding: .utf8)
    library.reload()
    #expect(library.lutFilesRead == 1)
    library.reload()
    #expect(library.lutFilesRead == 1)
    try makeCubeText(title: "B", size: 2) { r, g, b in (b, g, r) }.write(to: b, atomically: true, encoding: .utf8)
    library.reload()
    #expect(library.lutFilesRead == 2)
    try makeCubeText(title: "A2", size: 2) { r, g, b in (g, g, g) }.write(to: a, atomically: true, encoding: .utf8)
    library.reload()
    #expect(library.lutFilesRead == 3)
    #expect(library.loadedLUTs.map(\.lut.title) == ["A2", "B"])
    try library.removeUserAddon(at: b)
    #expect(library.lutFilesRead == 3)
    #expect(library.availableLUTIDs == ["a"])
}

@Test func addonLibraryImportsValidatesAndRendersCustomStockPaperLUTAndRecipe() throws {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("latent-addon-test-\(UUID().uuidString)", isDirectory: true)
    let stagingDir = tempRoot.appendingPathComponent("staging", isDirectory: true)
    let addonsDir = tempRoot.appendingPathComponent("addons", isDirectory: true)
    try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

    defer {
        try? fm.removeItem(at: tempRoot)
    }
    let addons = AddonLibrary(userAddonsRoot: addonsDir)

    // 1. Custom Film Stock (.latentstock)
    var customStock = try addons.stock(id: "liminal_640t")
    customStock.id = "test_user_stock"
    customStock.name = "Test User Stock 400"
    customStock.iso = 400
    customStock.hasRemjet = true
    customStock.remjetRemoved = nil
    let stockFile = stagingDir.appendingPathComponent("custom.latentstock")
    try JSONEncoder().encode(customStock).write(to: stockFile)
    let importedStock = try addons.importAddon(from: stockFile)
    if case let .stock(s, _) = importedStock {
        #expect(s.id == "test_user_stock")
    } else {
        Issue.record("Expected imported stock")
    }

    // 2. Custom Print Paper (.latentpaper)
    var customPaper = try makeStarterPackAddons().printPaper(id: "kodak_2383")
    customPaper.id = "test_user_paper"
    customPaper.name = "Test Warm Paper"
    let paperFile = stagingDir.appendingPathComponent("paper.latentpaper")
    try JSONEncoder().encode(customPaper).write(to: paperFile)
    _ = try addons.importAddon(from: paperFile)

    // 3. Identity & Warm-tinted 3D .cube LUTs
    let idCubeFile = stagingDir.appendingPathComponent("identity_test.cube")
    try makeCubeText(title: "Identity Test", size: 8) { r, g, b in (r, g, b) }
        .write(to: idCubeFile, atomically: true, encoding: .utf8)
    _ = try addons.importAddon(from: idCubeFile)

    let warmCubeFile = stagingDir.appendingPathComponent("warm_test.cube")
    try makeCubeText(title: "Warm Test", size: 8) { r, g, b in (min(1.0, r * 1.15), g, b * 0.65) }
        .write(to: warmCubeFile, atomically: true, encoding: .utf8)
    _ = try addons.importAddon(from: warmCubeFile)

    // 4. Malformed file placed directly in Stocks/ produces a warning without hiding valid add-ons
    let brokenFile = addons.stocksDirectory.appendingPathComponent("broken.latentstock")
    try Data("{ not valid json".utf8).write(to: brokenFile)
    addons.reload()
    #expect(!addons.loadWarnings.isEmpty)
    #expect(addons.availableStockIDs.contains("test_user_stock"))
    #expect(addons.availablePrintPaperIDs.contains("test_user_paper"))
    #expect(addons.availableLUTIDs.contains("identity_test"))
    #expect(addons.availableLUTIDs.contains("warm_test"))

    // 5. DarkroomRecipe round-trip with custom readout
    let recipe = DarkroomRecipe(
        id: "warm_night_recipe",
        name: "Warm Night",
        stockID: "test_user_stock",
        readout: .lut(id: "warm_test"),
        gauge: .mediumFormat120,
        exposureEV: 0.5,
        whiteBalanceKelvin: 4200,
        scanContrast: 1.1,
        halationScale: 1.25,
        enableDIR: true,
        grainScale: 0.9,
        seed: 77
    )
    let savedRecipeURL = try addons.saveRecipe(recipe)
    #expect(fm.fileExists(atPath: savedRecipeURL.path))
    let loadedRecipe = try addons.recipe(id: "warm_night_recipe")
    #expect(loadedRecipe == recipe)

    // 6. GPU render verification: identity LUT matches scanner closely, warm LUT shifts R > B, custom paper works
    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: addons)
    let gray = makeUniformImage(width: 64, height: 64, value: 0.18)

    let scanRes = try pipeline.render(gray, options: RenderOptions(stockID: "test_user_stock", readout: .scanner, grainMode: .none))
    let idLUTRes = try pipeline.render(gray, options: RenderOptions(stockID: "test_user_stock", readout: .lut(id: "identity_test"), grainMode: .none))
    let warmLUTRes = try pipeline.render(gray, options: RenderOptions(stockID: "test_user_stock", readout: .lut(id: "warm_test"), grainMode: .none))
    let paperRes = try pipeline.render(gray, options: RenderOptions(stockID: "test_user_stock", readout: .print(paperID: "test_user_paper"), grainMode: .none))

    let scanMean = interiorStats(scanRes.image).mean
    let idMean = interiorStats(idLUTRes.image).mean
    let warmMean = interiorStats(warmLUTRes.image).mean
    let paperMean = interiorStats(paperRes.image).mean

    #expect(abs(scanMean.x - idMean.x) < 0.01)
    #expect(abs(scanMean.y - idMean.y) < 0.01)
    #expect(abs(scanMean.z - idMean.z) < 0.01)
    #expect(warmMean.x > warmMean.z * 1.35)
    #expect(paperMean.x > 0.05 && paperMean.y > 0.05 && paperMean.z > 0.05)

    // 7. Removing a user add-on cleans it from the registry
    try addons.removeUserAddon(at: savedRecipeURL)
    #expect(!addons.loadedRecipes.contains(where: { $0.recipe.id == "warm_night_recipe" }))
}

// MARK: - Phase 1 Regression Tests

@Test func grainScaleFloorAndZeroCrystalStockSafety() throws {
    let fm = FileManager.default
    let tempAddons = fm.temporaryDirectory.appendingPathComponent("latent-zero-crystal-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tempAddons, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempAddons) }

    let addons = AddonLibrary(userAddonsRoot: tempAddons)
    var zeroStock = try addons.stock(id: "liminal_640t")
    zeroStock.id = "zero_crystal_test"
    zeroStock.name = "Zero Crystal Test"
    zeroStock.grain.crystalsPerSqUm = [0, 0, 0]
    try zeroStock.validate()
    let stockFile = tempAddons.appendingPathComponent("zero.latentstock")
    try JSONEncoder().encode(zeroStock).write(to: stockFile)
    _ = try addons.importAddon(from: stockFile)

    var lightCrystalStock = try addons.stock(id: "liminal_640t")
    lightCrystalStock.id = "light_crystal_test"
    lightCrystalStock.name = "Light Crystal Test"
    lightCrystalStock.grain.crystalsPerSqUm = [0.0004, 0.0008, 0.0012]
    try lightCrystalStock.validate()
    let lightFile = tempAddons.appendingPathComponent("light.latentstock")
    try JSONEncoder().encode(lightCrystalStock).write(to: lightFile)
    _ = try addons.importAddon(from: lightFile)

    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: addons)
    let gray = makeUniformImage(width: 1024, height: 16, value: 0.18) // a strip: the cost follows the film area

    // Zero-crystal stock must bypass grain instead of blacking out in both .crystal and .fast modes.
    let (macroRef, _) = try pipeline.render(
        gray,
        options: RenderOptions(stockID: "zero_crystal_test", halationScale: 0.0, grainMode: .none)
    )
    for mode in [GrainMode.crystal, .fast] {
        let (zeroOut, zeroMetrics) = try pipeline.render(
            gray,
            options: RenderOptions(stockID: "zero_crystal_test", halationScale: 0.0, grainMode: mode, grainScale: 1.0)
        )
        #expect(zeroMetrics.simulatedCrystals == 0)
        #expect(zeroOut.pixels == macroRef.pixels)
    }

    // grainScale == 0.0 must bypass grain cleanly without NaN, blackout, or divide-by-zero.
    let (liminalMacro, _) = try pipeline.render(
        gray,
        options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, grainMode: .none)
    )
    for mode in [GrainMode.fast, .crystal] {
        let (scaleZeroOut, scaleZeroMetrics) = try pipeline.render(
            gray,
            options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, grainMode: mode, grainScale: 0.0)
        )
        #expect(scaleZeroMetrics.simulatedCrystals == 0)
        #expect(scaleZeroOut.pixels == liminalMacro.pixels)
        let scaleZeroFinite = scaleZeroOut.pixels.allSatisfy(\.isFinite)
        #expect(scaleZeroFinite)
    }

    // Extreme tiny grainScale (0.001) must floor to 0.05 without UInt64 overflow or watchdog failure in fast mode.
    let (tinyFast, tinyMetrics) = try pipeline.render(
        gray,
        options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, grainMode: .fast, grainScale: 0.001)
    )
    let (floorFast, floorMetrics) = try pipeline.render(
        gray,
        options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, grainMode: .fast, grainScale: 0.05)
    )
    #expect(tinyMetrics.simulatedCrystals == floorMetrics.simulatedCrystals)
    #expect(tinyFast.pixels == floorFast.pixels)
    let allTinyFastFinite = tinyFast.pixels.allSatisfy(\.isFinite)
    #expect(allTinyFastFinite)

    // Also verify the 0.001 -> 0.05 floor in explicit .crystal mode, 2D microscope, and 3D cutaway extraction.
    let (tinyCrystal, tinyCrystalMetrics) = try pipeline.render(
        gray,
        options: RenderOptions(stockID: "light_crystal_test", halationScale: 0.0, gauge: .halfFrame, grainMode: .crystal, grainScale: 0.001, seed: 11)
    )
    let (floorCrystal, floorCrystalMetrics) = try pipeline.render(
        gray,
        options: RenderOptions(stockID: "light_crystal_test", halationScale: 0.0, gauge: .halfFrame, grainMode: .crystal, grainScale: 0.05, seed: 11)
    )
    #expect(tinyCrystalMetrics.simulatedCrystals > 0)
    #expect(tinyCrystalMetrics.simulatedCrystals == floorCrystalMetrics.simulatedCrystals)
    #expect(tinyCrystal.pixels == floorCrystal.pixels)
    let allTinyCrystalFinite = tinyCrystal.pixels.allSatisfy(\.isFinite)
    #expect(allTinyCrystalFinite)

    let (microTiny, microTinyM) = try pipeline.renderMicroscope(
        gray,
        options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, grainScale: 0.001, seed: 7),
        fovMm: 0.08,
        outputSize: 64
    )
    let (microFloor, microFloorM) = try pipeline.renderMicroscope(
        gray,
        options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, grainScale: 0.05, seed: 7),
        fovMm: 0.08,
        outputSize: 64
    )
    #expect(microTinyM.simulatedCrystals == microFloorM.simulatedCrystals)
    #expect(microTiny.pixels == microFloor.pixels)

    let session = try FilmRenderSession(pipeline: pipeline, image: gray)
    let m3dTiny = try session.extractMicroscope3D(
        options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, grainScale: 0.001, seed: 7),
        fovUm: 12.0,
        maxInstances: 4096
    )
    let m3dFloor = try session.extractMicroscope3D(
        options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, grainScale: 0.05, seed: 7),
        fovUm: 12.0,
        maxInstances: 4096
    )
    #expect(m3dTiny.totalCrystalsInPatch == m3dFloor.totalCrystalsInPatch)
    #expect(m3dTiny.developedCrystalsInPatch == m3dFloor.developedCrystalsInPatch)

    // Guard UInt64 clamping on overflow / non-finite crystal counts and shared resolveGrainParams invariants.
    #expect(FilmPipeline.clampToUInt64(.nan) == 0)
    #expect(FilmPipeline.clampToUInt64(.infinity) == 0)
    #expect(FilmPipeline.clampToUInt64(-5.0) == 0)
    #expect(FilmPipeline.clampToUInt64(1e30) == UInt64.max)
    let prepared = try pipeline.prepareStock(options: RenderOptions(stockID: "liminal_640t"), colorSpace: .linearDisplayP3)
    let gpTiny = FilmPipeline.resolveGrainParams(
        prepared: prepared,
        options: RenderOptions(stockID: "liminal_640t", grainScale: 0.001),
        filmWidth: 600,
        filmHeight: 400,
        isFast: false
    )
    #expect(gpTiny.effectiveScale == 0.05)
    #expect(abs(gpTiny.pxPerMm - (600.0 / 36.0)) < 1e-5)
    #expect(abs(gpTiny.umPerPx - 60.0) < 1e-4)
    #expect(gpTiny.rCutMax.x > gpTiny.cloudRadiusUm.x * 2.6)
}

@Test func rec2020OETFAndNonFiniteExportSafety() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("FilmSimRec2020Test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    // 1. sRGB curve in the toe (0.002) and above it, with the matching profile: macOS decodes `itur_2020` with another curve
    // than BT.2020's own.
    let shadowLinear: Float = 0.002
    let midLinear: Float = 0.18
    let highLinear: Float = 0.50
    let expectedShadow = 12.92 * shadowLinear
    let expectedMid = 1.055 * powf(midLinear, 1 / 2.4) - 0.055
    let expectedHigh = 1.055 * powf(highLinear, 1 / 2.4) - 0.055

    let pixels: [Float] = [
        shadowLinear, midLinear, highLinear, 1.0,
        Float.nan, Float.infinity, -Float.infinity, 1.0
    ]
    let img = LinearImage(width: 2, height: 1, colorSpace: .linearRec2020, pixels: pixels)

    for (format, ext) in [(ExportFormat.png16, "png"), (.tiff16, "tiff")] {
        let outURL = tempDir.appendingPathComponent("rec2020.\(ext)")
        try ImageExporter.export(img, to: outURL, format: format)

        let source = try #require(CGImageSourceCreateWithURL(outURL as CFURL, nil))
        let cg = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(cg.width == 2 && cg.height == 1 && cg.bitsPerComponent == 16)
        #expect(cg.colorSpace?.name == CGColorSpace.itur_2020_sRGBGamma)

        let data = try #require(cg.dataProvider?.data as Data?)
        let u16 = data.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
        let stridePerPixel = cg.bytesPerRow / (2 * MemoryLayout<UInt16>.stride)
        let gotShadow = Float(u16[0]) / 65535.0
        let gotMid = Float(u16[1]) / 65535.0
        let gotHigh = Float(u16[2]) / 65535.0
        #expect(abs(gotShadow - expectedShadow) < 1e-4, "sRGB toe mismatch in \(ext): got \(gotShadow), expected \(expectedShadow)")
        #expect(abs(gotMid - expectedMid) < 1e-4, "sRGB mid-gray mismatch in \(ext): got \(gotMid), expected \(expectedMid)")
        #expect(abs(gotHigh - expectedHigh) < 1e-4, "sRGB upper curve mismatch in \(ext): got \(gotHigh), expected \(expectedHigh)")
        // Pixel 1: NaN -> 0, +Inf -> 65535, -Inf -> 0
        #expect(u16[stridePerPixel] == 0)
        #expect(u16[stridePerPixel + 1] == 65535)
        #expect(u16[stridePerPixel + 2] == 0)
    }
}

@Test func extremeHDRAndNonFiniteInputsProduceCleanFiniteOutput() throws {
    let ctx = try makeTestContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("FilmSimHDRNonFinite-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var px = [Float](repeating: 0.18, count: 64 * 64 * 4)
    for i in 0..<(64 * 64) { px[i * 4 + 3] = 1.0 }
    // Inject extreme HDR (>65,504 FP16 max), +Inf, -Inf, and NaN pixels in the center.
    let c0 = (32 * 64 + 30) * 4
    px[c0] = 1e6; px[c0 + 1] = 1e6; px[c0 + 2] = 1e6
    let c1 = (32 * 64 + 32) * 4
    px[c1] = .infinity; px[c1 + 1] = -.infinity; px[c1 + 2] = .nan

    let img = LinearImage(width: 64, height: 64, colorSpace: .linearDisplayP3, pixels: px)
    let configs: [(String, GrainMode)] = [
        ("liminal_640t", .none),
        ("liminal_640t", .fast),
        ("trix_400", .crystal)
    ]
    for (stockID, mode) in configs {
        let (out, _) = try pipeline.render(
            img,
            options: RenderOptions(stockID: stockID, readout: .scanner, exposureEV: 6.0, halationScale: 1.0, gauge: .halfFrame, grainMode: mode)
        )
        #expect(out.pixels.allSatisfy { $0.isFinite && $0 >= 0.0 }, "Expected finite non-negative pixels for \(stockID)/\(mode.rawValue)")
        // Distant corner pixel must stay clean (no NaN/+Inf blur blotch contamination).
        let cornerIdx = (4 * 64 + 4) * 4
        #expect(out.pixels[cornerIdx].isFinite && out.pixels[cornerIdx] > 0.05 && out.pixels[cornerIdx] < 10.0)

        // Export rendered pipeline output through all ImageExporter formats cleanly.
        for (fmt, ext) in [(ExportFormat.tiff16, "tif"), (.png16, "png"), (.tiff32, "tiff")] {
            let outURL = tempDir.appendingPathComponent("\(stockID)_\(mode.rawValue).\(ext)")
            try ImageExporter.export(out, to: outURL, format: fmt)
            let src = try #require(CGImageSourceCreateWithURL(outURL as CFURL, nil))
            let cg = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
            #expect(cg.width == 64 && cg.height == 64)
        }
    }

    // Also export the raw image containing NaN/+Inf/-Inf/1e6 directly through ImageExporter without trapping.
    for (fmt, ext) in [(ExportFormat.tiff16, "tif"), (.png16, "png"), (.tiff32, "tiff")] {
        let rawURL = tempDir.appendingPathComponent("raw_nonfinite.\(ext)")
        try ImageExporter.export(img, to: rawURL, format: fmt)
        let src = try #require(CGImageSourceCreateWithURL(rawURL as CFURL, nil))
        let cg = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(cg.width == 64 && cg.height == 64)
    }
}

@Test func binaryArchiveCachesRenderPSOsAndRecoversFromCorruption() throws {
    let tempCache = FileManager.default.temporaryDirectory
        .appendingPathComponent("FilmSimArchiveRecovery-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempCache) }

    // 1. Cold compute-only context creates archive (simulating filmsim-cli).
    let ctx1 = try MetalContext(cacheDirectory: tempCache)
    #expect(!ctx1.shaderCacheHit)
    _ = try ctx1.makeComputePipeline(functionName: "exposure_passthrough")
    let sizeAfterCompute = try FileManager.default.attributesOfItem(atPath: ctx1.cacheURL.path)[.size] as? NSNumber ?? 0
    #expect(sizeAfterCompute.intValue > 0)

    // 2. Warm context hits archive AND still incrementally caches new render PSOs.
    let ctx2 = try MetalContext(cacheDirectory: tempCache)
    #expect(ctx2.shaderCacheHit)
    _ = try ctx2.makeRenderPipeline(
        vertexFunction: "display_blit_vertex",
        fragmentFunction: "display_blit_fragment",
        colorPixelFormat: .rgba16Float
    )
    let sizeAfterRender = try FileManager.default.attributesOfItem(atPath: ctx2.cacheURL.path)[.size] as? NSNumber ?? 0
    #expect(sizeAfterRender.intValue >= sizeAfterCompute.intValue)

    // 3. Corrupting the archive file recovers cleanly on next MetalContext init.
    try Data("corrupted-metal-binary-archive-bytes".utf8).write(to: ctx2.cacheURL)
    let ctx3 = try MetalContext(cacheDirectory: tempCache)
    #expect(!ctx3.shaderCacheHit)
    #expect(ctx3.binaryArchive != nil)
    _ = try ctx3.makeComputePipeline(functionName: "exposure_passthrough")
    let ctx4 = try MetalContext(cacheDirectory: tempCache)
    #expect(ctx4.shaderCacheHit)
}

@Test func halationUpsampleAlignedOnNonMultipleOf4Dimensions() throws {
    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: coreAddons)

    let w = 253
    let h = 171
    // Test bright 4x4 dots near the right/bottom edge (where 4*qW - w == 3 px and 4*qH - h == 1 px).
    // Probe on the steep Gaussian flank (offset 5-6 px ~ 2*sigma) so any 1-3 px UV shift produces huge asymmetry.
    for (bx, by, offset) in [(200, 120, 6), (224, 144, 5)] {
        var px = [Float](repeating: 0.002, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                if x >= bx && x < bx + 4 && y >= by && y < by + 4 {
                    px[idx] = 30.0; px[idx + 1] = 30.0; px[idx + 2] = 30.0
                }
                px[idx + 3] = 1.0
            }
        }
        let img = LinearImage(width: w, height: h, colorSpace: .linearDisplayP3, pixels: px)
        let (out, _) = try pipeline.render(
            img,
            options: RenderOptions(stockID: "liminal_640t", readout: .scanner, halationScale: 1.5, grainMode: .none)
        )

        let bgR = out.pixels[(4 * w + 4) * 4]
        let rLeft = out.pixels[((by + 1) * w + (bx - offset)) * 4]
        let rRight = out.pixels[((by + 1) * w + (bx + 3 + offset)) * 4]
        let rTop = out.pixels[((by - offset) * w + (bx + 1)) * 4]
        let rBot = out.pixels[((by + 3 + offset) * w + (bx + 1)) * 4]

        #expect(rLeft > bgR * 2.0 && rTop > bgR * 2.0, "Expected strong halation glow above background (\(bgR)) at (\(bx),\(by)): left=\(rLeft) top=\(rTop)")
        let horizAsym = abs(rLeft - rRight) / max(rLeft, rRight, 1e-4)
        let vertAsym = abs(rTop - rBot) / max(rTop, rBot, 1e-4)
        #expect(horizAsym < 0.03, "Horizontal halation misalignment at (\(bx),\(by)) on 253x171: left=\(rLeft) right=\(rRight)")
        #expect(vertAsym < 0.03, "Vertical halation misalignment at (\(bx),\(by)) on 253x171: top=\(rTop) bot=\(rBot)")
    }
}

@Test func extremeDIRValidationAndSlowSublayerProbLUT() throws {
    let starter = makeStarterPackAddons()
    var badDIR = try starter.stock(id: "liminal_640t")
    // Strictly rising H&D curve with no flat toe + huge positive DIR inhibition collapses u = x - M*dNet to 1 knot.
    badDIR.hdLogE = [[-2.0, 2.0], [-2.0, 2.0], [-2.0, 2.0]]
    badDIR.hdDensity = [[0.2, 3.0], [0.2, 3.0], [0.2, 3.0]]
    badDIR.dirCouplers.matrix = [
        [25.0, 0.0, 0.0],
        [0.0, 25.0, 0.0],
        [0.0, 0.0, 25.0]
    ]
    #expect(throws: AddonError.self) {
        try badDIR.validate()
    }

    // Extreme off-diagonal DIR inhibition must also be rejected cleanly and fall back without trapping.
    var badOffDiag = badDIR
    badOffDiag.dirCouplers.matrix = [
        [0.0, 20.0, 20.0],
        [20.0, 0.0, 20.0],
        [20.0, 20.0, 0.0]
    ]
    #expect(throws: AddonError.self) {
        try badOffDiag.validate()
    }

    // Direct bakeDIRPrecompensatedHD calls must fall back safely without PCHIP1D precondition trap.
    let rawHD = FilmStockLibrary.bakeHD(logE: badDIR.hdLogE, density: badDIR.hdDensity, resolution: 128)
    let fallback = FilmStockLibrary.bakeDIRPrecompensatedHD(rawTable: rawHD, dirMatrix: badDIR.dirCouplers.matrix)
    #expect(fallback.values == rawHD.values)
    let fallbackOff = FilmStockLibrary.bakeDIRPrecompensatedHD(rawTable: rawHD, dirMatrix: badOffDiag.dirCouplers.matrix)
    #expect(fallbackOff.values == rawHD.values)

    // Slow sublayer speed (0.05) must satisfy sum(w_s * p_s) == q across the ramp up to q = 0.995.
    let slowGrain = GrainProfile(
        targetRMS48: 10,
        sublayerWeights: [0.3, 0.4, 0.3],
        sublayerSpeeds: [2.0, 0.5, 0.05],
        crystalsPerSqUm: [0.5, 1.0, 2.0],
        cloudRadiusUm: [1.5, 1.0, 0.7],
        couplerPoolRatio: 1.5,
        sizeSpread: 0.35
    )
    let lut = FilmStockLibrary.bakeSublayerProbLUT(grain: slowGrain, resolution: 256)
    for i in 0..<lut.count {
        let p = lut[i]
        #expect(p.x.isFinite && p.y.isFinite && p.z.isFinite)
        #expect(p.x >= 0.0 && p.x <= 1.0 && p.y >= 0.0 && p.y <= 1.0 && p.z >= 0.0 && p.z <= 1.0)
        if i > 0 {
            #expect(p.x >= lut[i - 1].x - 1e-5 && p.y >= lut[i - 1].y - 1e-5 && p.z >= lut[i - 1].z - 1e-5)
        }
    }
    for q in [Float(0.05), 0.25, 0.50, 0.75, 0.90, 0.99, 0.995] {
        let idx = Int((q * 255.0).rounded())
        let p = lut[idx]
        let targetQ = Float(idx) / 255.0
        let weighted = 0.3 * p.x + 0.4 * p.y + 0.3 * p.z
        #expect(abs(weighted - targetQ) < 1e-3, "Expected weighted prob \(targetQ) for slow sublayer, got \(weighted)")
    }
}

@Test func microscopePortraSharpEdgeHasNoSlicingOrNonFinitePixels() throws {
    let ctx = try makeTestContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)

    // Sharp vertical black/white step edge down the center of the frame.
    let w = 128, h = 128
    var px = [Float](repeating: 0.0, count: w * h * 4)
    for y in 0..<h {
        for x in 0..<w {
            let idx = (y * w + x) * 4
            let v: Float = (x >= w / 2) ? 0.5 : 0.0
            px[idx] = v; px[idx + 1] = v; px[idx + 2] = v; px[idx + 3] = 1.0
        }
    }
    let edgeImg = LinearImage(width: w, height: h, colorSpace: .linearDisplayP3, pixels: px)
    let (micro, metrics) = try pipeline.renderMicroscope(
        edgeImg,
        options: RenderOptions(stockID: "portra_400", readout: .scanner, halationScale: 0.0, grainScale: 0.5, seed: 7),
        centerNormX: 0.5,
        centerNormY: 0.5,
        fovMm: 0.15,
        outputSize: 128
    )
    #expect(metrics.simulatedCrystals > 100_000)
    let allFinite = micro.pixels.allSatisfy(\.isFinite)
    #expect(allFinite)
}

@Test func rawLoaderUnpackBoundsChecksAndMonochromeSupport() throws {
    // 1. Monochrome 1-channel 16-bit RAW unpack replicates into RGB.
    let monoSamples: [UInt16] = [0, 32768, 65535, 16384]
    let monoImg = try monoSamples.withUnsafeBytes { raw in
        try RawLoader.unpackBitmap16(
            width: 2,
            height: 2,
            colors: 1,
            dataSize: raw.count,
            rawBytes: raw.baseAddress!,
            colorSpace: .linearDisplayP3
        )
    }
    #expect(monoImg.width == 2 && monoImg.height == 2)
    #expect(abs(monoImg.pixels[4] - Float(32768) / 65535.0) < 1e-5)
    #expect(monoImg.pixels[4] == monoImg.pixels[5] && monoImg.pixels[5] == monoImg.pixels[6])
    #expect(monoImg.pixels[7] == 1.0)

    // 2. Truncated dataSize throws unsupportedFormat instead of reading OOB.
    #expect(throws: RawLoaderError.self) {
        try monoSamples.withUnsafeBytes { raw in
            _ = try RawLoader.unpackBitmap16(
                width: 2,
                height: 2,
                colors: 3,
                dataSize: raw.count,
                rawBytes: raw.baseAddress!,
                colorSpace: .linearDisplayP3
            )
        }
    }

    // 3. Zero dimensions rejected.
    #expect(throws: RawLoaderError.self) {
        try monoSamples.withUnsafeBytes { raw in
            _ = try RawLoader.unpackBitmap16(
                width: 0,
                height: 2,
                colors: 1,
                dataSize: raw.count,
                rawBytes: raw.baseAddress!,
                colorSpace: .linearDisplayP3
            )
        }
    }

    // 4. Minimal positive synthetic chart dimensions succeed.
    let tiny = RawLoader.makeSyntheticChart(width: 1, height: 1)
    #expect(tiny.width == 1 && tiny.height == 1 && tiny.pixels.count == 4)
}

private func makeCubeText(
    title: String,
    size: Int,
    transform: (Float, Float, Float) -> (Float, Float, Float)
) -> String {
    var lines = [
        "TITLE \"\(title)\"",
        "LUT_3D_SIZE \(size)",
        "DOMAIN_MIN 0.0 0.0 0.0",
        "DOMAIN_MAX 1.0 1.0 1.0"
    ]
    let denom = Float(size - 1)
    for b in 0..<size {
        for g in 0..<size {
            for r in 0..<size {
                let (or, og, ob) = transform(Float(r) / denom, Float(g) / denom, Float(b) / denom)
                lines.append(String(format: "%.6f %.6f %.6f", or, og, ob))
            }
        }
    }
    return lines.joined(separator: "\n") + "\n"
}

// MARK: - Helpers

private func starterPackURL() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Packs/KodakStarterPack", isDirectory: true)
}

private func makeStarterPackAddons() -> AddonLibrary {
    AddonLibrary(userAddonsRoot: starterPackURL())
}

private func makeStarterPackPipeline(context: MetalContext) throws -> FilmPipeline {
    try FilmPipeline(context: context, addons: makeStarterPackAddons())
}

private func makeUniformImage(width: Int, height: Int, value: Float) -> LinearImage {
    var px = [Float](repeating: value, count: width * height * 4)
    for i in 0..<(width * height) {
        px[i * 4 + 3] = 1.0
    }
    return LinearImage(width: width, height: height, colorSpace: .linearDisplayP3, pixels: px)
}

private func interiorStats(_ image: LinearImage) -> (mean: SIMD3<Float>, stdLum: Float) {
    let marginX = max(4, image.width / 10)
    let marginY = max(4, image.height / 10)
    var sum = SIMD3<Double>(repeating: 0.0)
    var lumSum = 0.0
    var lumSqSum = 0.0
    var count = 0.0

    for y in marginY..<(image.height - marginY) {
        for x in marginX..<(image.width - marginX) {
            let idx = (y * image.width + x) * 4
            let r = Double(image.pixels[idx])
            let g = Double(image.pixels[idx + 1])
            let b = Double(image.pixels[idx + 2])
            sum += SIMD3<Double>(r, g, b)
            let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
            lumSum += lum
            lumSqSum += lum * lum
            count += 1.0
        }
    }
    let mean = sum / max(count, 1.0)
    let meanLum = lumSum / max(count, 1.0)
    let variance = max(0.0, lumSqSum / max(count, 1.0) - meanLum * meanLum)
    return (SIMD3<Float>(Float(mean.x), Float(mean.y), Float(mean.z)), Float(sqrt(variance)))
}

@Test func cubeLUTParserHandlesBOMInputRangeLatin1AndHalfOverflow() throws {
    // UTF-8 BOM before the first directive.
    let bomCube = "\u{FEFF}" + makeCubeText(title: "BOM", size: 2) { r, g, b in (r, g, b) }
    let bom = try CubeLUT.parse(bomCube, id: "bom")
    #expect(bom.size == 2 && bom.title == "BOM")

    // Resolve-style uniform input range.
    let ranged = makeCubeText(title: "Ranged", size: 2) { r, g, b in (r, g, b) }
        .replacingOccurrences(of: "DOMAIN_MIN 0.0 0.0 0.0\nDOMAIN_MAX 1.0 1.0 1.0", with: "LUT_3D_INPUT_RANGE -0.5 4.0")
    #expect(ranged.contains("LUT_3D_INPUT_RANGE"))
    let r = try CubeLUT.parse(ranged, id: "ranged")
    #expect(r.domainMin == SIMD3<Float>(repeating: -0.5))
    #expect(r.domainMax == SIMD3<Float>(repeating: 4.0))
    #expect(throws: CubeLUTError.self) {
        _ = try CubeLUT.parse("LUT_3D_INPUT_RANGE 0\n" + makeCubeText(title: "x", size: 2) { r, g, b in (r, g, b) }, id: "bad")
    }

    // Latin-1 encoded file with accented comments and title (0xE9 = "é" is invalid as UTF-8).
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("latent-lut-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let latin = "# Cr\u{E9}ated by DaVinci - R\u{E9}f\u{E9}rence\n" + makeCubeText(title: "Caf\u{E9}", size: 2) { r, g, b in (r, g, b) }
    let url = dir.appendingPathComponent("latin.cube")
    try #require(latin.data(using: .isoLatin1)).write(to: url)
    let loaded = try CubeLUT.load(from: url)
    #expect(loaded.title == "Caf\u{E9}")
    #expect(loaded.size == 2 && loaded.entries.count == 8)

    // Values beyond Float16 range clamp to the largest finite half instead of +Inf.
    let huge = makeCubeText(title: "Huge", size: 2) { _, _, _ in (1e6, -1e6, 0.5) }
    let lut = try CubeLUT.parse(huge, id: "huge")
    let ctx = try makeTestContext()
    let tex = try lut.makeMetalTexture(device: ctx.device)
    var half = [Float16](repeating: 0, count: 8 * 4)
    half.withUnsafeMutableBytes { raw in
        tex.getBytes(raw.baseAddress!, bytesPerRow: 2 * 4 * 2, bytesPerImage: 2 * 2 * 4 * 2,
                     from: MTLRegionMake3D(0, 0, 0, 2, 2, 2), mipmapLevel: 0, slice: 0)
    }
    #expect(half.allSatisfy { $0.isFinite })
    #expect(half[0] == Float16.greatestFiniteMagnitude && half[1] == -Float16.greatestFiniteMagnitude)
}

@Test func addonRemovalResolvesSymlinksAndRecipeValidationBounds() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("latent-symlink-\(UUID().uuidString)")
    let realRoot = base.appendingPathComponent("real", isDirectory: true)
    let outside = base.appendingPathComponent("outside", isDirectory: true)
    try fm.createDirectory(at: realRoot.appendingPathComponent("Recipes"), withIntermediateDirectories: true)
    try fm.createDirectory(at: outside, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }

    // Add-ons root reached through a symlink: deleting a file inside it must succeed.
    let linkedRoot = base.appendingPathComponent("linked")
    try fm.createSymbolicLink(at: linkedRoot, withDestinationURL: realRoot)
    let addons = AddonLibrary(userAddonsRoot: linkedRoot)
    let inside = realRoot.appendingPathComponent("Recipes/a.latentrecipe")
    try Data("{}".utf8).write(to: inside)
    try addons.removeUserAddon(at: inside)
    #expect(!fm.fileExists(atPath: inside.path))

    // A symlink file sitting inside add-ons: deleting it removes only the link and leaves the outside target intact.
    let outsideTarget = outside.appendingPathComponent("keep_me.latentrecipe")
    try Data("{}".utf8).write(to: outsideTarget)
    let innerSymlink = realRoot.appendingPathComponent("Recipes/link.latentrecipe")
    try fm.createSymbolicLink(at: innerSymlink, withDestinationURL: outsideTarget)
    try addons.removeUserAddon(at: innerSymlink)
    #expect(!fm.fileExists(atPath: innerSymlink.path))
    #expect(fm.fileExists(atPath: outsideTarget.path))

    // A symlinked subfolder pointing outside the root must not allow deleting files outside it.
    let victim = outside.appendingPathComponent("victim.latentrecipe")
    try Data("{}".utf8).write(to: victim)
    try fm.createSymbolicLink(at: realRoot.appendingPathComponent("Escape"), withDestinationURL: outside)
    #expect(throws: AddonError.self) {
        try addons.removeUserAddon(at: realRoot.appendingPathComponent("Escape/victim.latentrecipe"))
    }
    #expect(fm.fileExists(atPath: victim.path))

    // Recipe numeric bounds.
    let ok = DarkroomRecipe(id: "r", name: "R", stockID: "liminal_640t", grainScale: 0)
    try ok.validate()
    let bad: [DarkroomRecipe] = [
        DarkroomRecipe(id: "r", name: "R", stockID: "s", exposureEV: 20.5),
        DarkroomRecipe(id: "r", name: "R", stockID: "s", scanContrast: 0),
        DarkroomRecipe(id: "r", name: "R", stockID: "s", halationScale: -0.1),
        DarkroomRecipe(id: "r", name: "R", stockID: "s", grainScale: -1),
    ]
    for recipe in bad {
        #expect(throws: AddonError.self) { try recipe.validate() }
    }
}

@Test func addonReloadInvalidatesSessionAndExportCache() throws {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("latent-reload-cache-\(UUID().uuidString)", isDirectory: true)
    let addonsDir = tempRoot.appendingPathComponent("addons", isDirectory: true)
    let stagingDir = tempRoot.appendingPathComponent("staging", isDirectory: true)
    try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempRoot) }

    let addons = AddonLibrary(userAddonsRoot: addonsDir)

    // Install a custom stock and an identity 3D .cube LUT.
    var customStock = try addons.stock(id: "liminal_640t")
    customStock.id = "reload_stock"
    customStock.name = "Reload Test Stock"
    let stagedStock = stagingDir.appendingPathComponent("reload_stock.latentstock")
    try JSONEncoder().encode(customStock).write(to: stagedStock)
    guard case let .stock(_, installedStockURL) = try addons.importAddon(from: stagedStock) else {
        Issue.record("Expected imported stock")
        return
    }

    let stagedLUT = stagingDir.appendingPathComponent("reload_lut.cube")
    try makeCubeText(title: "Identity", size: 4) { r, g, b in (r, g, b) }
        .write(to: stagedLUT, atomically: true, encoding: .utf8)
    guard case let .lut(_, installedLUTURL) = try addons.importAddon(from: stagedLUT) else {
        Issue.record("Expected imported LUT")
        return
    }

    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: addons)
    let gray = makeUniformImage(width: 64, height: 64, value: 0.18)
    let session = try FilmRenderSession(pipeline: pipeline, image: gray)
    let opts = RenderOptions(stockID: "reload_stock", readout: .lut(id: "reload_lut"), halationScale: 0.0, grainMode: .none)

    let frameID = UUID()
    var exportCache = DevelopedExportCache()

    // Initial render & export-cache population at rev1.
    let rev1 = addons.revision
    let (img1, _, m1) = try session.renderImageAndDisplayTexture(options: opts)
    exportCache.store(image: img1, frameID: frameID, options: opts, addonsRevision: rev1)
    #expect(m1.commandBufferCount == 2)
    #expect(exportCache.cachedImage(frameID: frameID, options: opts, addonsRevision: addons.revision) != nil)
    let mean1 = interiorStats(img1).mean
    #expect(abs(mean1.x - mean1.z) < 0.03)

    // Repeat render with unchanged revision hits the session macro cache (1 readout command buffer).
    let (_, _, m1Cached) = try session.renderImageAndDisplayTexture(options: opts)
    #expect(m1Cached.commandBufferCount == 1)

    // 1. Modify the installed .cube LUT on disk and reload -> invalidates both exportCache and FilmRenderSession.
    try makeCubeText(title: "Warm Updated", size: 4) { r, g, b in (min(1.0, r * 1.25), g, b * 0.45) }
        .write(to: installedLUTURL, atomically: true, encoding: .utf8)
    addons.reload()
    let rev2 = addons.revision
    #expect(rev2 > rev1)
    #expect(exportCache.cachedImage(frameID: frameID, options: opts, addonsRevision: rev2) == nil)

    let (img2, _, m2) = try session.renderImageAndDisplayTexture(options: opts)
    #expect(m2.commandBufferCount == 2, "Expected session macro/stock cache miss after AddonLibrary.reload()")
    let mean2 = interiorStats(img2).mean
    #expect(mean2.x > mean2.z * 1.5, "Expected updated warm LUT pixels after reload, got \(mean2)")

    // Store rev2 into exportCache, then modify the installed stock on disk and reload -> must invalidate again.
    exportCache.store(image: img2, frameID: frameID, options: opts, addonsRevision: rev2)
    #expect(exportCache.cachedImage(frameID: frameID, options: opts, addonsRevision: rev2) != nil)

    customStock.balancedKelvin = 6500
    try JSONEncoder().encode(customStock).write(to: installedStockURL)
    addons.reload()
    let rev3 = addons.revision
    #expect(rev3 > rev2)
    #expect(exportCache.cachedImage(frameID: frameID, options: opts, addonsRevision: rev3) == nil)

    let (img3, _, m3) = try session.renderImageAndDisplayTexture(options: RenderOptions(
        stockID: "reload_stock",
        readout: .scanner,
        whiteBalanceKelvin: 3200,
        halationScale: 0.0,
        grainMode: .none
    ))
    #expect(m3.commandBufferCount == 2)
    let mean3 = interiorStats(img3).mean
    // Tungsten 3200K scene on daylight 6500K-balanced stock must render strongly warm (R > B).
    #expect(mean3.x > mean3.z * 1.35, "Expected updated daylight-balanced stock to render warm under 3200K, got \(mean3)")

    // Also verify invalidateIfOptionsDiffer clears stale developed cache when options diverge.
    exportCache.store(image: img3, frameID: frameID, options: opts, addonsRevision: rev3)
    var changedOpts = opts
    changedOpts.exposureEV = 1.0
    exportCache.invalidateIfOptionsDiffer(from: changedOpts)
    #expect(exportCache.image == nil)
}

// MARK: - Phase 5 P0 Physics Tests (Items 5.1 – 5.5)

@Test func statusMAndStatusAAnalyticalDyeSolverRoundTrip() throws {
    let addons = makeStarterPackAddons()
    let statusM = Spectral.statusMFilters()
    let statusA = Spectral.statusAFilters()

    // ISO 5-3 filters must sum to 1.0 and peak at their canonical wavelengths.
    for ch in 0..<3 {
        #expect(abs(statusM[ch].reduce(0, +) - 1.0) < 1e-4)
        #expect(abs(statusA[ch].reduce(0, +) - 1.0) < 1e-4)
    }
    let peakWl: ([Float]) -> Float = { arr in
        let idx = arr.enumerated().max(by: { $0.element < $1.element })?.offset ?? 0
        return SpectralTables.minWavelengthNm + Float(idx) * SpectralTables.stepWavelengthNm
    }
    #expect(peakWl(statusM[0]) == 640.0)
    #expect(peakWl(statusM[1]) == 540.0)
    #expect(peakWl(statusM[2]) == 450.0)
    #expect(peakWl(statusA[0]) == 620.0)
    #expect(peakWl(statusA[1]) == 530.0)
    #expect(peakWl(statusA[2]) == 440.0)

    // Verify Status M round-trip on color negative stocks (liminal_640t, portra_400, vision3_500t).
    for stockID in ["liminal_640t", "portra_400", "vision3_500t"] {
        let stock = try addons.stock(id: stockID)
        let integral = FilmStockLibrary.bakeHD(logE: stock.hdLogE, density: stock.hdDensity, resolution: 256)
        let analytical = FilmStockLibrary.bakeAnalyticalHD(
            rawTable: integral,
            baseDensity: stock.baseDensity,
            dyeDensity: stock.dyeDensity,
            statusFilters: statusM
        )
        #expect(analytical.dMin == [0, 0, 0])

        let dBase = Spectral.measureIntegralDensity(
            baseDensity: stock.baseDensity,
            dyeDensity: stock.dyeDensity,
            concentrations: .zero,
            filters: statusM
        )
        var maxMidHighErr = 0.0
        for i in 32..<256 {
            let c = SIMD3<Double>(
                Double(analytical.values[0 * 256 + i]),
                Double(analytical.values[1 * 256 + i]),
                Double(analytical.values[2 * 256 + i])
            )
            // Non-negative and non-decreasing along exposure
            #expect(c.x >= 0 && c.y >= 0 && c.z >= 0)
            #expect(c.x >= Double(analytical.values[0 * 256 + i - 1]) - 1e-6)
            #expect(c.y >= Double(analytical.values[1 * 256 + i - 1]) - 1e-6)
            #expect(c.z >= Double(analytical.values[2 * 256 + i - 1]) - 1e-6)

            let targetNet = SIMD3<Double>(
                max(0.0, Double(integral.values[0 * 256 + i] - integral.dMin[0])),
                max(0.0, Double(integral.values[1 * 256 + i] - integral.dMin[1])),
                max(0.0, Double(integral.values[2 * 256 + i] - integral.dMin[2]))
            )
            let measuredNet = Spectral.measureIntegralDensity(
                baseDensity: stock.baseDensity,
                dyeDensity: stock.dyeDensity,
                concentrations: c,
                filters: statusM
            ) - dBase
            let err = max(abs(measuredNet.x - targetNet.x), max(abs(measuredNet.y - targetNet.y), abs(measuredNet.z - targetNet.z)))
            maxMidHighErr = max(maxMidHighErr, err)
        }
        #expect(maxMidHighErr < 2e-3, "Status M round-trip error too high on \(stockID): \(maxMidHighErr)")
    }

    // Verify Status A round-trip on print papers and neutral RA-4 gray balance.
    for paperID in ["kodak_2383", "ra4_endura"] {
        let paper = try addons.printPaper(id: paperID)
        let integral = FilmStockLibrary.bakeHD(logE: paper.hdLogE, density: paper.hdDensity, resolution: 256)
        let analytical = FilmStockLibrary.bakeAnalyticalHD(
            rawTable: integral,
            baseDensity: paper.baseDensity,
            dyeDensity: paper.dyeDensity,
            statusFilters: statusA
        )
        let dBase = Spectral.measureIntegralDensity(
            baseDensity: paper.baseDensity,
            dyeDensity: paper.dyeDensity,
            concentrations: .zero,
            filters: statusA
        )
        var maxErr = 0.0
        for i in 16..<250 {
            let c = SIMD3<Double>(
                Double(analytical.values[0 * 256 + i]),
                Double(analytical.values[1 * 256 + i]),
                Double(analytical.values[2 * 256 + i])
            )
            let targetNet = SIMD3<Double>(
                max(0.0, Double(integral.values[0 * 256 + i] - integral.dMin[0])),
                max(0.0, Double(integral.values[1 * 256 + i] - integral.dMin[1])),
                max(0.0, Double(integral.values[2 * 256 + i] - integral.dMin[2]))
            )
            let measuredNet = Spectral.measureIntegralDensity(
                baseDensity: paper.baseDensity,
                dyeDensity: paper.dyeDensity,
                concentrations: c,
                filters: statusA
            ) - dBase
            let err = max(abs(measuredNet.x - targetNet.x), max(abs(measuredNet.y - targetNet.y), abs(measuredNet.z - targetNet.z)))
            maxErr = max(maxErr, err)
        }
        #expect(maxErr < 1e-3, "Status A round-trip error too high on \(paperID): \(maxErr)")
    }

    // Degenerate zero-dye profile (placeholder) must fall back cleanly to rawTable without NaN.
    let ph = PrintPaperProfile.neutralPlaceholder
    let phRaw = FilmStockLibrary.bakeHD(logE: ph.hdLogE, density: ph.hdDensity, resolution: 64)
    let phAnal = FilmStockLibrary.bakeAnalyticalHD(
        rawTable: phRaw,
        baseDensity: ph.baseDensity,
        dyeDensity: ph.dyeDensity,
        statusFilters: statusA
    )
    #expect(phAnal.values == phRaw.values)

    // Verify neutral RA-4 print mid-gray on Portra 400 has no pink/magenta double-counting cast.
    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: addons)
    let gray = makeUniformImage(width: 32, height: 32, value: 0.18)
    let (ra4Out, _) = try pipeline.render(gray, options: RenderOptions(
        stockID: "portra_400",
        readout: .printRA4,
        halationScale: 0.0,
        grainMode: .none
    ))
    let m = interiorStats(ra4Out).mean
    #expect(abs(m.x / max(m.y, 1e-5) - 1.0) < 0.05, "Expected neutral RA-4 R/G near 1.0, got \(m)")
    #expect(abs(m.z / max(m.y, 1e-5) - 1.0) < 0.05, "Expected neutral RA-4 B/G near 1.0, got \(m)")
}

@Test func bradfordChromaticAdaptationAndCIEDSeriesDaylight() throws {
    // CIE D65 computed from Judd-MacAdam-Wyszecki (S0, S1, S2) must match canonical cieD65 table closely.
    let d65Calc = Spectral.daylightSpectrum(kelvin: 6500.0)
    var maxD65Diff: Float = 0.0
    for i in 0..<Spectral.bandCount {
        maxD65Diff = max(maxD65Diff, abs(d65Calc[i] - SpectralTables.cieD65[i]))
    }
    #expect(maxD65Diff < 1e-4, "CIE D65 basis reconstruction mismatch: \(maxD65Diff)")

    // Verify D50 and D55 chromaticities match CIE 15 standards.
    let d50White = Spectral.whitePointXYZ(spectrum: Spectral.daylightSpectrum(kelvin: 5000.0))
    let d50Sum = d50White.x + d50White.y + d50White.z
    #expect(abs(d50White.x / d50Sum - 0.34567) < 0.001)
    #expect(abs(d50White.y / d50Sum - 0.35850) < 0.001)

    let d55White = Spectral.whitePointXYZ(spectrum: Spectral.daylightSpectrum(kelvin: 5500.0))
    let d55Sum = d55White.x + d55White.y + d55White.z
    #expect(abs(d55White.x / d55Sum - 0.33242) < 0.001)
    #expect(abs(d55White.y / d55Sum - 0.34743) < 0.001)

    // Smoothness across 4000-4500 K Planckian -> CIE D-series blend, and exact Planckian <= 4000 K.
    #expect(Spectral.illuminantSpectrum(kelvin: 3200.0) == Spectral.planckianSpectrum(kelvin: 3200.0))
    let s4000 = Spectral.illuminantSpectrum(kelvin: 4000.0)
    let s4250 = Spectral.illuminantSpectrum(kelvin: 4250.0)
    let s4500 = Spectral.illuminantSpectrum(kelvin: 4500.0)
    #expect(s4000 == Spectral.planckianSpectrum(kelvin: 4000.0))
    #expect(s4500 == Spectral.daylightSpectrum(kelvin: 4500.0))
    #expect(s4250.allSatisfy { $0.isFinite && $0 >= 0 })

    // Bradford CAT must be identity for D65->D65 and map arbitrary viewing whitepoints cleanly to D65.
    let d65W = Spectral.whitePointXYZ(spectrum: SpectralTables.cieD65)
    let idMat = Spectral.bradfordAdaptationMatrix(from: d65W, to: d65W)
    let expectedId: [Float] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
    for i in 0..<9 {
        #expect(abs(idMat[i] - expectedId[i]) < 1e-5)
    }

    let w3200 = Spectral.whitePointXYZ(spectrum: Spectral.illuminantSpectrum(kelvin: 3200.0))
    let cat3200 = Spectral.bradfordAdaptationMatrix(from: w3200, to: d65W)
    let mappedX = cat3200[0] * w3200.x + cat3200[1] * w3200.y + cat3200[2] * w3200.z
    let mappedY = cat3200[3] * w3200.x + cat3200[4] * w3200.y + cat3200[5] * w3200.z
    let mappedZ = cat3200[6] * w3200.x + cat3200[7] * w3200.y + cat3200[8] * w3200.z
    #expect(abs(mappedX - d65W.x) < 1e-4 && abs(mappedY - d65W.y) < 1e-4 && abs(mappedZ - d65W.z) < 1e-4)

    // End-to-end GPU optical print viewing at 3200 K and 5000 K must keep paper highlights chromatically adapted (neutral white).
    let ctx = try makeTestContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)
    let brightWhite = makeUniformImage(width: 32, height: 32, value: 16.0)
    for vk: Float in [3200.0, 5000.0, 6500.0] {
        let (out, _) = try pipeline.render(brightWhite, options: RenderOptions(
            stockID: "portra_400",
            readout: .printRA4,
            viewingKelvin: vk,
            halationScale: 0.0,
            grainMode: .none
        ))
        let mean = interiorStats(out).mean
        #expect(mean.x > 0.7 && mean.y > 0.7 && mean.z > 0.7)
        #expect(abs(mean.x - mean.y) < 0.03 && abs(mean.z - mean.y) < 0.03, "Unadapted paper white cast at \(vk)K: \(mean)")
    }
}

@Test func rawAmbientCCTDuvAndOpticalConversionFilters() throws {
    // Reference CIE illuminants -> Ohno (CCT, Duv) check.
    let refs: [(String, [Float], Float, Float)] = [
        ("2856K Planck", Spectral.planckianSpectrum(kelvin: 2856.0), 2856.0, 0.0),
        ("D50", Spectral.daylightSpectrum(kelvin: 5000.0), 5003.0, 0.0032),
        ("D55", Spectral.daylightSpectrum(kelvin: 5500.0), 5503.0, 0.0032),
        ("D65", SpectralTables.cieD65, 6504.0, 0.0032),
    ]
    for (name, spd, expK, expDuv) in refs {
        let w = Spectral.whitePointXYZ(spectrum: spd)
        let est = try #require(Spectral.xyzToCCTDuv(SIMD3<Double>(Double(w.x), Double(w.y), Double(w.z))))
        #expect(abs(est.kelvin - expK) < 15.0, "\(name) CCT mismatch: got \(est.kelvin), expected \(expK)")
        #expect(abs(est.duv - expDuv) < 0.0005, "\(name) Duv mismatch: got \(est.duv), expected \(expDuv)")
    }

    // (CCT, Duv) illuminant round-trip accuracy and positivity.
    for (targetK, targetDuv): (Float, Float) in [(3200, 0.008), (4414, -0.002), (6500, -0.010)] {
        let spd = Spectral.illuminantSpectrum(kelvin: targetK, duv: targetDuv)
        #expect(spd.allSatisfy { $0.isFinite && $0 > 0 })
        let w = Spectral.whitePointXYZ(spectrum: spd)
        let est = try #require(Spectral.xyzToCCTDuv(SIMD3<Double>(Double(w.x), Double(w.y), Double(w.z))))
        #expect(abs(est.kelvin - targetK) < 5.0, "CCT roundtrip failed for (\(targetK), \(targetDuv)): got \(est.kelvin)")
        #expect(abs(est.duv - targetDuv) < 0.0002, "Duv roundtrip failed for (\(targetK), \(targetDuv)): got \(est.duv)")
    }

    // Physical Wratten 85B filter must correct 5500 K daylight shot on 3200 K tungsten film back toward neutral.
    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: coreAddons)
    let gray = makeUniformImage(width: 32, height: 32, value: 0.18)
    let (unfiltered, _) = try pipeline.render(gray, options: RenderOptions(
        stockID: "liminal_640t",
        whiteBalanceKelvin: 5500.0,
        opticalFilter: .none,
        halationScale: 0.0,
        grainMode: .none
    ))
    let (with85B, _) = try pipeline.render(gray, options: RenderOptions(
        stockID: "liminal_640t",
        whiteBalanceKelvin: 5500.0,
        opticalFilter: .wratten85B,
        halationScale: 0.0,
        grainMode: .none
    ))
    let mUnf = interiorStats(unfiltered).mean
    let m85B = interiorStats(with85B).mean
    #expect(mUnf.z > mUnf.x * 1.4, "Expected unfiltered daylight on 3200K film to be cool blue, got \(mUnf)")
    let rbRatioUnf = abs(mUnf.z / max(mUnf.x, 1e-5) - 1.0)
    let rbRatio85B = abs(m85B.z / max(m85B.x, 1e-5) - 1.0)
    #expect(rbRatio85B < rbRatioUnf * 0.25, "Expected Wratten 85B to largely neutralize daylight->3200K shift: unf=\(mUnf) 85B=\(m85B)")
}

@Test(.enabled(if: sampleExists("sampleiPhone.dng"))) func iPhoneRawMetadataAndAmbientDecode() throws {
    let sampleDNG = sampleURL("sampleiPhone.dng")
    let camImg = try RawLoader.load(url: sampleDNG, colorSpace: .linearDisplayP3, decodeMode: .cameraWB)
    let ambImg = try RawLoader.load(url: sampleDNG, colorSpace: .linearDisplayP3, decodeMode: .physicalAmbient)
    #expect(camImg.metadata.decodeMode == .cameraWB)
    #expect(ambImg.metadata.decodeMode == .physicalAmbient)
    let cct = try #require(camImg.metadata.asShotKelvin)
    #expect(cct > 2000 && cct < 15000, "Unexpected iPhone as-shot CCT: \(cct)")
    #expect(camImg.metadata.asShotDuv != nil)
    #expect(camImg.metadata.iso != nil && camImg.metadata.shutterSeconds != nil && camImg.metadata.focalLengthMm != nil)

    // Verify ambient decode actually differs chromatically from camera-neutralized decode.
    let camStats = interiorStats(camImg).mean
    let ambStats = interiorStats(ambImg).mean
    #expect(abs((ambStats.z / max(ambStats.x, 1e-5)) - (camStats.z / max(camStats.x, 1e-5))) > 0.05)
}

@Test func careyLeaSpectralBaseTransmittanceSuppressesBlueLEDHalationAndUncappedBlur() throws {
    // Verify Carey Lea yellow filter strongly absorbs <470 nm for color negatives while panchromatic B&W transmits blue.
    let colorBase = Spectral.baseTransmittanceSpectrum(kind: .colorNegative)
    let bwBase = Spectral.baseTransmittanceSpectrum(kind: .bwNegative)
    // Index 14 = 450 nm (blue LED), index 52 = 640 nm (red LED)
    #expect(colorBase[14] < 0.01, "Expected Carey Lea filter to block 450 nm blue light (<1%), got \(colorBase[14])")
    #expect(colorBase[52] > 0.80, "Expected high 640 nm red base transmittance, got \(colorBase[52])")
    #expect(bwBase[14] > 0.50, "Expected panchromatic B&W to transmit 450 nm blue light to base, got \(bwBase[14])")

    // Build a dark scene with a bright Red LED on the left and equally bright pure Blue LED on the right.
    let w = 256, h = 128
    var pixels = [Float](repeating: 0.002, count: w * h * 4)
    for y in 0..<h {
        for x in 0..<w {
            let idx = (y * w + x) * 4
            let dR = hypot(Float(x - 64), Float(y - 64))
            let dB = hypot(Float(x - 192), Float(y - 64))
            if dR <= 8.0 {
                pixels[idx] = 36.0; pixels[idx + 1] = 0.0; pixels[idx + 2] = 0.0
            } else if dB <= 8.0 {
                pixels[idx] = 0.0; pixels[idx + 1] = 0.0; pixels[idx + 2] = 36.0
            }
            pixels[idx + 3] = 1.0
        }
    }
    let ledImg = LinearImage(width: w, height: h, colorSpace: .linearDisplayP3, pixels: pixels)

    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: coreAddons)
    let (colorOut, _) = try pipeline.render(ledImg, options: RenderOptions(
        stockID: "liminal_640t",
        readout: .scanner,
        halationScale: 1.5,
        gauge: .fullFrame35mm,
        enableDIR: false,
        grainMode: .none
    ))

    // Sample halation halo ring 14 px outside each LED center (outside the 8 px disk, inside halation radius).
    func ringRedMean(_ img: LinearImage, cx: Int, cy: Int, rIn: Float, rOut: Float) -> Float {
        var sum = 0.0, cnt = 0.0
        for y in max(0, cy - Int(rOut) - 1)...min(img.height - 1, cy + Int(rOut) + 1) {
            for x in max(0, cx - Int(rOut) - 1)...min(img.width - 1, cx + Int(rOut) + 1) {
                let d = hypot(Float(x - cx), Float(y - cy))
                if d >= rIn && d <= rOut {
                    sum += Double(img.pixels[(y * img.width + x) * 4])
                    cnt += 1.0
                }
            }
        }
        return Float(sum / max(cnt, 1.0))
    }
    let bgRed = colorOut.pixels[(4 * w + 128) * 4]
    let redLedHalo = ringRedMean(colorOut, cx: 64, cy: 64, rIn: 12, rOut: 18) - bgRed
    let blueLedHalo = ringRedMean(colorOut, cx: 192, cy: 64, rIn: 12, rOut: 18) - bgRed
    #expect(redLedHalo > 0.08, "Expected strong crimson halation around Red LED, got \(redLedHalo)")
    #expect(redLedHalo > blueLedHalo * 8.0, "Carey Lea filter must suppress Blue-LED halation leak: redHalo=\(redLedHalo) blueHalo=\(blueLedHalo)")

    // Also test extreme large-radius halation forcing multi-octave pyramid (sigma > 32 at quarter-res).
    let fm = FileManager.default
    let tempAddons = fm.temporaryDirectory.appendingPathComponent("latent-halo-octave-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: tempAddons) }
    var bigHaloStock = try coreAddons.stock(id: "liminal_640t")
    bigHaloStock.id = "big_halo_test"
    bigHaloStock.optics.halationRadiusMm = 12.0 // forces multi-octave 16x downsample pyramid
    let staging = tempAddons.appendingPathComponent("big_halo_test.latentstock")
    try fm.createDirectory(at: tempAddons, withIntermediateDirectories: true)
    try JSONEncoder().encode(bigHaloStock).write(to: staging)
    let addons = AddonLibrary(userAddonsRoot: tempAddons)
    _ = try addons.importAddon(from: staging)
    let bigPipeline = try FilmPipeline(context: ctx, addons: addons)
    let (bigOut, _) = try bigPipeline.render(ledImg, options: RenderOptions(
        stockID: "big_halo_test",
        halationScale: 1.5,
        halationModel: .gaussianMultiBounce,
        gauge: .halfFrame,
        enableDIR: false,
        grainMode: .none
    ))
    #expect(bigOut.pixels.allSatisfy { $0.isFinite })
    let farHalo = ringRedMean(bigOut, cx: 64, cy: 64, rIn: 30, rOut: 40) - bigOut.pixels[(4 * w + 250) * 4]
    #expect(farHalo > 0.01, "Expected uncapped wide halation bloom at 30-40 px radius, got \(farHalo)")
}

@Test func floatHDRIngestionEXRTIFF32AndLibRawHighlightHeadroom() throws {
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appendingPathComponent("latent-hdr-test-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    // 1. Construct an unbounded HDR image with peak linear radiance 24.0 (>1.0) and verify Float32 TIFF & OpenEXR round-trip.
    let w = 256, h = 256
    var hdrPixels = [Float](repeating: 0.005, count: w * h * 4)
    for y in 0..<h {
        for x in 0..<w {
            let idx = (y * w + x) * 4
            let d = hypot(Float(x - 128), Float(y - 128))
            if d <= 12.0 {
                hdrPixels[idx] = 24.0
                hdrPixels[idx + 1] = 12.0
                hdrPixels[idx + 2] = 4.0
            } else {
                hdrPixels[idx] = 0.005
                hdrPixels[idx + 1] = 0.005
                hdrPixels[idx + 2] = 0.005
            }
            hdrPixels[idx + 3] = 1.0
        }
    }
    let hdrImage = LinearImage(width: w, height: h, colorSpace: .linearDisplayP3, pixels: hdrPixels)

    // 32-bit float TIFF round-trip via RawLoader.load
    let tiffURL = tempDir.appendingPathComponent("unbounded.tiff")
    try ImageExporter.export(hdrImage, to: tiffURL, format: .tiff32)
    let loadedTiff = try RawLoader.load(url: tiffURL, colorSpace: .linearDisplayP3)
    #expect(loadedTiff.width == w && loadedTiff.height == h)
    #expect(loadedTiff.metadata.isFloatHDRSource)
    let tiffCenter = (128 * w + 128) * 4
    #expect(abs(loadedTiff.pixels[tiffCenter] - 24.0) < 0.01, "Float32 TIFF clamped HDR peak: \(loadedTiff.pixels[tiffCenter])")
    #expect(abs(loadedTiff.pixels[tiffCenter + 1] - 12.0) < 0.01)
    #expect(abs(loadedTiff.pixels[tiffCenter + 2] - 4.0) < 0.01)

    // OpenEXR round-trip via CoreImage writer + RawLoader.load
    let exrURL = tempDir.appendingPathComponent("unbounded.exr")
    let cs = WorkingColorSpace.linearDisplayP3.linearCGColorSpace
    let ciCtx = CIContext(options: [.workingColorSpace: cs, .workingFormat: CIFormat.RGBAf])
    let rawData = hdrPixels.withUnsafeBufferPointer { Data(buffer: $0) }
    let ciIn = CIImage(bitmapData: rawData, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: cs)
    try ciCtx.writeOpenEXRRepresentation(of: ciIn, to: exrURL, options: [:])

    let loadedEXR = try RawLoader.load(url: exrURL, colorSpace: .linearDisplayP3)
    #expect(loadedEXR.width == w && loadedEXR.height == h)
    #expect(loadedEXR.metadata.isFloatHDRSource)
    #expect((loadedEXR.metadata.peakLinearValue ?? 0) > 20.0)
    #expect(abs(loadedEXR.pixels[tiffCenter] - 24.0) < 0.1, "OpenEXR clamped HDR peak: \(loadedEXR.pixels[tiffCenter])")
    #expect(abs(loadedEXR.pixels[tiffCenter + 1] - 12.0) < 0.1)

    // Verify unbounded EXR drives stronger halation bloom in FilmPipeline than a [0, 1] clipped copy.
    var sdrPixels = hdrPixels
    for i in stride(from: 0, to: sdrPixels.count, by: 4) {
        sdrPixels[i] = min(sdrPixels[i], 1.0)
        sdrPixels[i + 1] = min(sdrPixels[i + 1], 1.0)
        sdrPixels[i + 2] = min(sdrPixels[i + 2], 1.0)
    }
    let sdrImage = LinearImage(width: w, height: h, colorSpace: .linearDisplayP3, pixels: sdrPixels)
    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: coreAddons)
    let opts = RenderOptions(stockID: "liminal_640t", halationScale: 1.5, enableDIR: false, grainMode: .none)
    let (hdrOut, _) = try pipeline.render(loadedEXR, options: opts)
    let (sdrOut, _) = try pipeline.render(sdrImage, options: opts)
    // Sample 18 px from specular center (6 px outside the 12 px disk): HDR halation must dramatically exceed SDR.
    let probeIdx = (128 * w + 146) * 4
    #expect(hdrOut.pixels[probeIdx] > sdrOut.pixels[probeIdx] * 1.5, "Expected HDR EXR halation bloom > SDR: hdr=\(hdrOut.pixels[probeIdx]) sdr=\(sdrOut.pixels[probeIdx])")

    // 2. Verify unpackBitmap16 headroom scaling preserves >1.0 values accurately.
    let sampleU16: [UInt16] = [65535, 32768, 16384]
    let scaledImg = try sampleU16.withUnsafeBytes { raw in
        try RawLoader.unpackBitmap16(
            width: 1,
            height: 1,
            colors: 3,
            dataSize: raw.count,
            rawBytes: raw.baseAddress!,
            colorSpace: .linearDisplayP3,
            scale: 2.5
        )
    }
    #expect(abs(scaledImg.pixels[0] - 2.5) < 1e-4)
    #expect(abs(scaledImg.pixels[1] - 1.25) < 1e-3)
}

@Test(.enabled(if: sampleExists("sampleiPhone.dng"))) func iPhoneRawBlendRecoversHighlightHeadroom() throws {
    let sampleDNG = sampleURL("sampleiPhone.dng")
    let clipImg = try RawLoader.load(url: sampleDNG, colorSpace: .linearDisplayP3, highlightMode: .clip)
    let blendImg = try RawLoader.load(url: sampleDNG, colorSpace: .linearDisplayP3, highlightMode: .blend)
    #expect(clipImg.metadata.highlightMode == .clip)
    #expect(blendImg.metadata.highlightMode == .blend)
    var maxClip: Float = 0, maxBlend: Float = 0
    for i in stride(from: 0, to: clipImg.pixels.count, by: 4) {
        maxClip = max(maxClip, max(clipImg.pixels[i], max(clipImg.pixels[i + 1], clipImg.pixels[i + 2])))
        maxBlend = max(maxBlend, max(blendImg.pixels[i], max(blendImg.pixels[i + 1], blendImg.pixels[i + 2])))
    }
    #expect(maxClip <= 1.0001)
    #expect(maxBlend > 1.01, "Expected LibRaw .blend headroom > 1.0 on clipped highlights, got \(maxBlend)")
}

// MARK: - Phase 5 Tier P1 Physics Tests (5.6–5.10)

@Test func williamsClapperReflectivePaperPhysics() throws {
    let starter = makeStarterPackAddons()
    let ra4 = try starter.printPaper(id: "ra4_endura")
    let p2383 = try starter.printPaper(id: "kodak_2383")

    #expect(ra4.resolvedMediaType == .reflectivePaper)
    #expect(p2383.resolvedMediaType == .transmissivePrint)
    let wc = try #require(ra4.williamsClapperParams)

    // 1. Bare paper reflectance R_g(lambda) must be physical RC paper (~0.85..0.99).
    let rg = wc.bareBaseReflectance(fromBaseDensity: ra4.baseDensity)
    #expect(rg.count == Spectral.bandCount)
    #expect(rg.allSatisfy { $0 > 0.70 && $0 <= 1.0 })

    // 2. Analytical dye concentration inversion through Williams-Clapper reproduces Status A reflection H&D curves.
    let integralHD = FilmStockLibrary.bakeHD(logE: ra4.hdLogE, density: ra4.hdDensity, resolution: 128)
    let anaHD = FilmStockLibrary.bakeAnalyticalHD(
        rawTable: integralHD,
        baseDensity: ra4.baseDensity,
        dyeDensity: ra4.dyeDensity,
        statusFilters: Spectral.statusAFilters(),
        williamsClapper: wc
    )
    let statusA = Spectral.statusAFilters()
    let baseStatusA = Spectral.measureWilliamsClapperDensity(
        baseDensity: ra4.baseDensity,
        dyeDensity: ra4.dyeDensity,
        concentrations: .zero,
        filters: statusA,
        params: wc
    )
    for idx in stride(from: 20, to: 110, by: 15) {
        let logE = integralHD.minLogE + (integralHD.maxLogE - integralHD.minLogE) * Float(idx) / 127.0
        let c = SIMD3<Double>(
            Double(anaHD.sample(channel: 0, logE: logE)),
            Double(anaHD.sample(channel: 1, logE: logE)),
            Double(anaHD.sample(channel: 2, logE: logE))
        )
        let meas = Spectral.measureWilliamsClapperDensity(
            baseDensity: ra4.baseDensity,
            dyeDensity: ra4.dyeDensity,
            concentrations: c,
            filters: statusA,
            params: wc
        )
        let targetNet = SIMD3<Double>(
            Double(max(0.0, integralHD.sample(channel: 0, logE: logE) - integralHD.dMin[0])),
            Double(max(0.0, integralHD.sample(channel: 1, logE: logE) - integralHD.dMin[1])),
            Double(max(0.0, integralHD.sample(channel: 2, logE: logE) - integralHD.dMin[2]))
        )
        let measNet = meas - baseStatusA
        #expect(abs(measNet.x - targetNet.x) < 0.015)
        #expect(abs(measNet.y - targetNet.y) < 0.015)
        #expect(abs(measNet.z - targetNet.z) < 0.015)
    }

    // 3. GPU render: neutral mid-gray stays balanced and deep blacks are not washed out to 0.04 Fresnel glare.
    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: starter)
    let gray = makeUniformImage(width: 64, height: 64, value: 0.18)
    let (grayOut, _) = try pipeline.render(gray, options: RenderOptions(
        stockID: "portra_400",
        readout: .print(paperID: "ra4_endura"),
        halationScale: 0.0,
        grainMode: .none
    ))
    let mGray = interiorStats(grayOut).mean
    #expect(abs(mGray.x / max(mGray.y, 1e-4) - 1.0) < 0.06, "RA-4 neutral R/G imbalance: \(mGray)")
    #expect(abs(mGray.z / max(mGray.y, 1e-4) - 1.0) < 0.06, "RA-4 neutral B/G imbalance: \(mGray)")

    let black = makeUniformImage(width: 64, height: 64, value: 0.0005)
    let (blackOut, _) = try pipeline.render(black, options: RenderOptions(
        stockID: "portra_400",
        readout: .print(paperID: "ra4_endura"),
        halationScale: 0.0,
        grainMode: .none
    ))
    let mBlack = interiorStats(blackOut).mean
    #expect(mBlack.y < 0.025, "Expected deep 45/0 specular-excluded RA-4 blacks < 0.025, got \(mBlack.y)")
}

@Test func rec2020RGB2SpecAndMeasuredIlluminantSPDs() throws {
    // 1. Rec.2020 rgb2spec table loads cleanly and reconstructs interior & out-of-P3 Rec.2020 colors accurately.
    let table = try Spectral.loadRGB2SpecRec2020Table()
    let res = SpectralTables.rgb2SpecResolution
    #expect(table.count == 3 * res * res * 4)

    let xyzToRec = Spectral.xyzToWorkingMatrix(.linearRec2020)
    let d65Y = zip(SpectralTables.cieD65, SpectralTables.cieY).reduce(0.0) { $0 + Double($1.0) * Double($1.1) }
    func evalRec2020(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        let maxC = max(rgb.x, max(rgb.y, rgb.z))
        let inv = 1.0 / maxC
        let face: Int
        let u: Float
        let v: Float
        if rgb.x >= rgb.y && rgb.x >= rgb.z { face = 0; u = rgb.y * inv; v = rgb.z * inv }
        else if rgb.y >= rgb.x && rgb.y >= rgb.z { face = 1; u = rgb.x * inv; v = rgb.z * inv }
        else { face = 2; u = rgb.x * inv; v = rgb.y * inv }

        let fx = u * Float(res - 1), fy = v * Float(res - 1)
        let ix = min(Int(fx), res - 2), iy = min(Int(fy), res - 2)
        let tx = fx - Float(ix), ty = fy - Float(iy)
        func fetch(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let base = ((face * res + y) * res + x) * 4
            return SIMD3<Float>(table[base], table[base + 1], table[base + 2])
        }
        let c0 = fetch(ix, iy) * (1 - tx) + fetch(ix + 1, iy) * tx
        let c1 = fetch(ix, iy + 1) * (1 - tx) + fetch(ix + 1, iy + 1) * tx
        let c = c0 * (1 - ty) + c1 * ty

        var xyz = SIMD3<Double>(0, 0, 0)
        for i in 0..<Spectral.bandCount {
            let t = Double(i) / 80.0
            let p = (Double(c.x) * t + Double(c.y)) * t + Double(c.z)
            let refl = (0.5 + 0.5 * p / sqrt(1.0 + p * p)) * Double(2.0 * maxC)
            #expect(refl >= 0.0)
            let l = Double(SpectralTables.cieD65[i])
            xyz.x += refl * l * Double(SpectralTables.cieX[i]) / d65Y
            xyz.y += refl * l * Double(SpectralTables.cieY[i]) / d65Y
            xyz.z += refl * l * Double(SpectralTables.cieZ[i]) / d65Y
        }
        return SIMD3<Float>(
            Float(Double(xyzToRec[0]) * xyz.x + Double(xyzToRec[1]) * xyz.y + Double(xyzToRec[2]) * xyz.z),
            Float(Double(xyzToRec[3]) * xyz.x + Double(xyzToRec[4]) * xyz.y + Double(xyzToRec[5]) * xyz.z),
            Float(Double(xyzToRec[6]) * xyz.x + Double(xyzToRec[7]) * xyz.y + Double(xyzToRec[8]) * xyz.z)
        )
    }

    for sample in [SIMD3<Float>(0.5, 0.5, 0.5), SIMD3<Float>(0.45, 0.15, 0.08), SIMD3<Float>(0.05, 0.48, 0.08), SIMD3<Float>(0.08, 0.35, 0.45)] {
        let rec = evalRec2020(sample)
        let err = max(abs(rec.x - sample.x), max(abs(rec.y - sample.y), abs(rec.z - sample.z)))
        #expect(err < 0.005, "Rec.2020 rgb2spec round-trip error \(err) for \(sample) -> \(rec)")
    }

    // 2. All 8 measured CIE 15 lamp presets normalize to unit Y and produce distinct physical color casts.
    for preset in SceneIlluminantPreset.allCases {
        let spd = Spectral.illuminantSpectrum(preset: preset, kelvin: 5500, tint: nil)
        #expect(spd.count == Spectral.bandCount)
        #expect(spd.allSatisfy { $0.isFinite && $0 >= 0 })
        let ySum = zip(spd, SpectralTables.cieY).reduce(0.0) { $0 + Double($1.0) * Double($1.1) }
        #expect(abs(ySum - 1.0) < 1e-3, "Preset \(preset) Y sum = \(ySum)")
    }

    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: coreAddons)
    let gray = makeUniformImage(width: 64, height: 64, value: 0.18)
    let (hpsOut, _) = try pipeline.render(gray, options: RenderOptions(
        stockID: "liminal_640t",
        illuminantPreset: .highPressureSodium,
        halationScale: 0.0,
        grainMode: .none
    ))
    let (f11Out, _) = try pipeline.render(gray, options: RenderOptions(
        stockID: "liminal_640t",
        illuminantPreset: .cieF11,
        halationScale: 0.0,
        grainMode: .none
    ))
    let hpsMean = interiorStats(hpsOut).mean
    let f11Mean = interiorStats(f11Out).mean
    #expect(hpsMean.x > hpsMean.z * 2.0, "High-Pressure Sodium must cast warm amber R >> B, got \(hpsMean)")
    #expect(f11Mean.y > f11Mean.x * 0.9 && f11Mean.z > hpsMean.z * 1.5, "CIE F11 fluorescent must differ strongly from HPS: f11=\(f11Mean) hps=\(hpsMean)")
}

@Test func perChannelFrieserMTFEberhardCSFAndExhaustion() throws {
    let starter = makeStarterPackAddons()
    for id in ["liminal_640t", "vision3_500t", "portra_400"] {
        let stock = try starter.stock(id: id)
        let core = stock.optics.resolvedCoreSigmaMm
        #expect(core.x > core.y && core.y > core.z, "Stock \(id) must have bottom-R > mid-G > top-B Frieser scatter: \(core)")
        #expect(stock.dirCouplers.hasSeparateIntraDiffusion, "Stock \(id) must define wider intra-layer Eberhard diffusion")
        #expect(stock.dirCouplers.resolvedIntraDiffusionSigmaMm > stock.dirCouplers.diffusionSigmaMm)
    }

    // Build a sharp 2400x64 vertical step edge on half-frame (24 mm -> 100 px/mm realistic photographic scale,
    // so 10 um emulsion scatter ~ 1 px and 38 um Eberhard CSF ~ 3.8 px).
    let w = 2400, h = 64
    var pixels = [Float](repeating: 0.0, count: w * h * 4)
    for y in 0..<h {
        for x in 0..<w {
            let v: Float = (x >= w / 2) ? 0.72 : 0.04
            let idx = (y * w + x) * 4
            pixels[idx] = v; pixels[idx + 1] = v; pixels[idx + 2] = v; pixels[idx + 3] = 1.0
        }
    }
    let edgeImg = LinearImage(width: w, height: h, colorSpace: .linearDisplayP3, pixels: pixels)
    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: starter)

    // 1. With DIR off, bottom Red layer blurs wider across the step edge than top Blue layer.
    let (noDIROut, _) = try pipeline.render(edgeImg, options: RenderOptions(
        stockID: "liminal_640t",
        halationScale: 0.0,
        gauge: .halfFrame,
        enableDIR: false,
        grainMode: .none
    ))
    // Just inside the bright side (x = w/2 + 1), wider Red PSF bleeds more darkness than sharper Blue PSF -> B > R at edge.
    let edgeIdx = ((h / 2) * w + (w / 2 + 1)) * 4
    let farBrightIdx = ((h / 2) * w + (w - 64)) * 4
    let rFrac = noDIROut.pixels[edgeIdx] / max(noDIROut.pixels[farBrightIdx], 1e-4)
    let bFrac = noDIROut.pixels[edgeIdx + 2] / max(noDIROut.pixels[farBrightIdx + 2], 1e-4)
    #expect(bFrac > rFrac + 0.005, "Top Blue layer must transition sharper than bottom Red layer: bFrac=\(bFrac) rFrac=\(rFrac)")

    // 2. With 2-step Eberhard + DIR on: flat far regions match DIR-off closely (neutral conservation)
    //    AND bright side near the edge exhibits >100% Eberhard acutance overshoot!
    let (dirOut, _) = try pipeline.render(edgeImg, options: RenderOptions(
        stockID: "liminal_640t",
        halationScale: 0.0,
        gauge: .halfFrame,
        enableDIR: true,
        grainMode: .none
    ))
    let flatDIR = dirOut.pixels[farBrightIdx + 1]
    let flatNoDIR = noDIROut.pixels[farBrightIdx + 1]
    #expect(abs(flatDIR - flatNoDIR) < 0.015, "2-step DIR precompensation must conserve flat neutral patches: dir=\(flatDIR) noDir=\(flatNoDIR)")

    var peakNearEdge: Float = 0.0
    for dx in 2...24 {
        let idx = ((h / 2) * w + (w / 2 + dx)) * 4 + 1
        peakNearEdge = max(peakNearEdge, dirOut.pixels[idx])
    }
    #expect(peakNearEdge > flatDIR * 1.015, "Expected >100% Eberhard edge overshoot near bright side of step edge: peak=\(peakNearEdge) flat=\(flatDIR)")

    // 3. Macro developer exhaustion: 0.0 is identical; 0.85 pulls back broad highlights while preserving mid-gray.
    let (exhZero, _) = try pipeline.render(edgeImg, options: RenderOptions(
        stockID: "trix_400",
        halationScale: 0.0,
        gauge: .halfFrame,
        developerExhaustion: 0.0,
        grainMode: .none
    ))
    let (exhHigh, _) = try pipeline.render(edgeImg, options: RenderOptions(
        stockID: "trix_400",
        halationScale: 0.0,
        gauge: .halfFrame,
        developerExhaustion: 0.85,
        grainMode: .none
    ))
    let (exhDefault, _) = try pipeline.render(edgeImg, options: RenderOptions(
        stockID: "trix_400",
        halationScale: 0.0,
        gauge: .halfFrame,
        grainMode: .none
    ))
    #expect(exhZero.pixels == exhDefault.pixels)
    #expect(exhHigh.pixels[farBrightIdx + 1] < exhZero.pixels[farBrightIdx + 1] * 0.92,
            "Developer exhaustion must compress broad highlights: exh=\(exhHigh.pixels[farBrightIdx + 1]) normal=\(exhZero.pixels[farBrightIdx + 1])")
}

@Test func kronHalmReciprocityAndKineticPushPull() throws {
    let ctx = try makeTestContext()
    let starter = makeStarterPackAddons()
    let pipeline = try FilmPipeline(context: ctx, addons: starter)

    // Build a 2-zone image: left = shadow (0.03), right = highlight (0.72)
    let w = 128, h = 64
    var pixels = [Float](repeating: 0.0, count: w * h * 4)
    for y in 0..<h {
        for x in 0..<w {
            let v: Float = (x < w / 2) ? 0.03 : 0.72
            let idx = (y * w + x) * 4
            pixels[idx] = v; pixels[idx + 1] = v; pixels[idx + 2] = v; pixels[idx + 3] = 1.0
        }
    }
    let twoZone = LinearImage(width: w, height: h, colorSpace: .linearDisplayP3, pixels: pixels)

    // 1. Daytime shutter (1/100 s) must bypass reciprocity identically.
    let (refOut, _) = try pipeline.render(twoZone, options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, grainMode: .none))
    let (fastOut, _) = try pipeline.render(twoZone, options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, shutterSeconds: 0.01, grainMode: .none))
    #expect(fastOut.pixels == refOut.pixels)

    // 2. Long exposure (30 s): darkens exposure, hits shadows harder than highlights, and creates color crossover.
    let (longOut, _) = try pipeline.render(twoZone, options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, shutterSeconds: 30.0, grainMode: .none))
    let shIdx = (32 * w + 24) * 4
    let hiIdx = (32 * w + 104) * 4
    let shRatio = longOut.pixels[shIdx + 1] / max(refOut.pixels[shIdx + 1], 1e-5)
    let hiRatio = longOut.pixels[hiIdx + 1] / max(refOut.pixels[hiIdx + 1], 1e-5)
    #expect(hiRatio < 0.85, "30s exposure must suffer reciprocity exposure loss: hiRatio=\(hiRatio)")
    #expect(shRatio < hiRatio * 0.92, "Pixel-wise Kron-Halm must hit shadows harder than highlights: shRatio=\(shRatio) hiRatio=\(hiRatio)")
    // The red layer loses most (Kodak advises CC10R for 500T) -> G/R rises on long exposure.
    let refGR = refOut.pixels[hiIdx + 1] / max(refOut.pixels[hiIdx], 1e-5)
    let longGR = longOut.pixels[hiIdx + 1] / max(longOut.pixels[hiIdx], 1e-5)
    #expect(longGR > refGR * 1.05, "Expected per-channel reciprocity crossover G/R increase: ref=\(refGR) long=\(longGR)")

    // 3. Kinetic Push (+2) / Pull (-1.5) + coupled grain radius growth.
    let (pushOut, _) = try pipeline.render(twoZone, options: RenderOptions(stockID: "trix_400", halationScale: 0.0, pushPullStops: 2.0, grainMode: .none))
    let (pullOut, _) = try pipeline.render(twoZone, options: RenderOptions(stockID: "trix_400", halationScale: 0.0, pushPullStops: -1.5, grainMode: .none))
    let (normBW, _) = try pipeline.render(twoZone, options: RenderOptions(stockID: "trix_400", halationScale: 0.0, pushPullStops: 0.0, grainMode: .none))
    #expect(pushOut.pixels[hiIdx] > normBW.pixels[hiIdx] * 1.25, "Push +2 must raise highlight density/output")
    #expect(pullOut.pixels[hiIdx] < normBW.pixels[hiIdx] * 0.85, "Pull -1.5 must lower highlight contrast/output")

    let prepNorm = try pipeline.prepareStock(options: RenderOptions(stockID: "trix_400", pushPullStops: 0.0), colorSpace: .linearDisplayP3)
    let prepPush = try pipeline.prepareStock(options: RenderOptions(stockID: "trix_400", pushPullStops: 2.0), colorSpace: .linearDisplayP3)
    let gpNorm = FilmPipeline.resolveGrainParams(prepared: prepNorm, options: RenderOptions(stockID: "trix_400", pushPullStops: 0.0), filmWidth: 1000, filmHeight: 667, isFast: false)
    let gpPush = FilmPipeline.resolveGrainParams(prepared: prepPush, options: RenderOptions(stockID: "trix_400", pushPullStops: 2.0), filmWidth: 1000, filmHeight: 667, isFast: false)
    #expect(gpPush.cloudRadiusUm.x > gpNorm.cloudRadiusUm.x * 1.15, "Push +2 must grow grain cloud radius: norm=\(gpNorm.cloudRadiusUm.x) push=\(gpPush.cloudRadiusUm.x)")
    #expect(gpPush.effectiveScale > gpNorm.effectiveScale * 1.10)
}

@Test func scannerProfilesCineonLogLUTAndCallierQFactor() throws {
    // 1. SMPTE ST 2065-3 APD spectral sensitivities normalize to 1.0 and peak at 690 / 550 / 465 nm.
    let apd = Spectral.smpteAPDFilters()
    #expect(apd.count == 3)
    let expectedPeaks = [690, 550, 465]
    for ch in 0..<3 {
        #expect(apd[ch].count == Spectral.bandCount)
        let sum = apd[ch].reduce(0, +)
        #expect(abs(sum - 1.0) < 1e-4)
        let pkIdx = apd[ch].enumerated().max(by: { $0.element < $1.element })!.offset
        let pkWl = Int(SpectralTables.minWavelengthNm) + pkIdx * Int(SpectralTables.stepWavelengthNm)
        #expect(abs(pkWl - expectedPeaks[ch]) <= 5, "APD ch \(ch) peak \(pkWl) nm != \(expectedPeaks[ch]) nm")
    }

    let ctx = try makeTestContext()
    let starter = makeStarterPackAddons()
    let pipeline = try FilmPipeline(context: ctx, addons: starter)
    let gray = makeUniformImage(width: 64, height: 64, value: 0.18)

    // 2. All 4 scanner profiles preserve neutral 18% gray cleanly while differing on saturated hues.
    for profile in ScannerProfile.allCases {
        let (out, _) = try pipeline.render(gray, options: RenderOptions(
            stockID: "liminal_640t",
            halationScale: 0.0,
            scannerProfile: profile,
            grainMode: .none
        ))
        let m = interiorStats(out).mean
        #expect(abs(m.x - 0.18) < 0.015 && abs(m.y - 0.18) < 0.015 && abs(m.z - 0.18) < 0.015,
                "Scanner \(profile) failed neutral 18% gray: \(m)")
    }
    var redPixels = [Float](repeating: 0.0, count: 64 * 64 * 4)
    for i in stride(from: 0, to: redPixels.count, by: 4) {
        redPixels[i] = 0.55; redPixels[i + 1] = 0.08; redPixels[i + 2] = 0.06; redPixels[i + 3] = 1.0
    }
    let redImg = LinearImage(width: 64, height: 64, colorSpace: .linearDisplayP3, pixels: redPixels)
    let (statusMRed, _) = try pipeline.render(redImg, options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, scannerProfile: .statusM, grainMode: .none))
    let (adxRed, _) = try pipeline.render(redImg, options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, scannerProfile: .adx16, grainMode: .none))
    let diffSMvsADX = simd_length(interiorStats(statusMRed).mean - interiorStats(adxRed).mean)
    #expect(diffSMvsADX > 0.01, "Status M vs ADX16 must produce distinct chromatic separation on saturated red: diff=\(diffSMvsADX)")

    // 3. 3D .cube LUT input spaces: .linear identity matches scanner; .cineonLog differs from .srgb on Cineon-encoded LUT.
    let fm = FileManager.default
    let tempAddons = fm.temporaryDirectory.appendingPathComponent("latent-lutspace-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tempAddons, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempAddons) }
    let addons = AddonLibrary(userAddonsRoot: tempAddons)
    let idURL = tempAddons.appendingPathComponent("id_test.cube")
    try makeCubeText(title: "Identity", size: 8) { r, g, b in (r, g, b) }.write(to: idURL, atomically: true, encoding: .utf8)
    _ = try addons.importAddon(from: idURL)

    let lutPipe = try FilmPipeline(context: ctx, addons: addons)
    let (scanGray, _) = try lutPipe.render(gray, options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, grainMode: .none))
    let (linLUTGray, _) = try lutPipe.render(gray, options: RenderOptions(stockID: "liminal_640t", readout: .lut(id: "id_test"), halationScale: 0.0, lutInputSpace: .linear, grainMode: .none))
    let (cinLUTGray, _) = try lutPipe.render(gray, options: RenderOptions(stockID: "liminal_640t", readout: .lut(id: "id_test"), halationScale: 0.0, lutInputSpace: .cineonLog, grainMode: .none))
    let (adxLUTGray, _) = try lutPipe.render(gray, options: RenderOptions(stockID: "liminal_640t", readout: .lut(id: "id_test"), halationScale: 0.0, lutInputSpace: .adx10, grainMode: .none))
    #expect(abs(interiorStats(linLUTGray).mean.y - interiorStats(scanGray).mean.y) < 0.005)
    // CineonLog mid-gray is ~470/1023 = 0.4594 -> sRGB EOTF(~0.4594) ≈ 0.178, while ADX10 differs slightly.
    #expect(abs(interiorStats(cinLUTGray).mean.y - 0.178) < 0.025, "CineonLog neutral midpoint expected ~0.178, got \(interiorStats(cinLUTGray).mean.y)")
    #expect(interiorStats(adxLUTGray).mean.y > 0.05 && interiorStats(adxLUTGray).mean.y < 0.5)

    // 4. B&W Callier Q-factor specularity: s=0 is byte-identical; s=1 anchors mid-gray and increases highlight/shadow contrast!
    let w = 128, h = 64
    var bwPixels = [Float](repeating: 0.0, count: w * h * 4)
    for y in 0..<h {
        for x in 0..<w {
            let v: Float = (x < 42) ? 0.04 : ((x < 86) ? 0.18 : 0.72)
            let idx = (y * w + x) * 4
            bwPixels[idx] = v; bwPixels[idx + 1] = v; bwPixels[idx + 2] = v; bwPixels[idx + 3] = 1.0
        }
    }
    let bwStrip = LinearImage(width: w, height: h, colorSpace: .linearDisplayP3, pixels: bwPixels)
    let (diffused, _) = try pipeline.render(bwStrip, options: RenderOptions(stockID: "trix_400", halationScale: 0.0, callierSpecularity: 0.0, grainMode: .none))
    let (condenser, _) = try pipeline.render(bwStrip, options: RenderOptions(stockID: "trix_400", halationScale: 0.0, callierSpecularity: 1.0, grainMode: .none))
    let shI = (32 * w + 20) * 4
    let midI = (32 * w + 64) * 4
    let hiI = (32 * w + 108) * 4
    // Mid-gray remains tightly anchored while condenser deepens shadows and brightens highlights!
    #expect(abs(condenser.pixels[midI] - diffused.pixels[midI]) < 0.015, "Callier mid-gray anchor drifted: diff=\(diffused.pixels[midI]) cond=\(condenser.pixels[midI])")
    let diffRatio = diffused.pixels[hiI] / max(diffused.pixels[shI], 1e-5)
    let condRatio = condenser.pixels[hiI] / max(condenser.pixels[shI], 1e-5)
    #expect(condRatio > diffRatio * 1.4, "Condenser Callier Q-factor must increase B&W contrast ratio: diff=\(diffRatio) cond=\(condRatio)")

    // Callier must have zero effect on dye-cloud color negatives.
    let (colDiff, _) = try pipeline.render(bwStrip, options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, callierSpecularity: 0.0, grainMode: .none))
    let (colCond, _) = try pipeline.render(bwStrip, options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, callierSpecularity: 1.0, grainMode: .none))
    #expect(colDiff.pixels == colCond.pixels)
}

@Test func fresnelTIRHalationFFT() throws {
    // 1. Fresnel-TIR PSF has an annular peak around r_c ≈ 0.54 * radiusPx exceeding r = 0, compact support, and unit 2D energy.
    let radiusPx: Float = 16.0
    let maxR: Float = 68.0
    let (lut, norm) = FilmPipeline.buildFresnelHalationPSF(radiusPx: radiusPx, decay: 0.35, maxRadiusPx: maxR, lutLength: 512)
    #expect(lut.count == 512)
    #expect(lut.last == 0.0, "PSF LUT must taper strictly to 0 at maxRadiusPx")
    let rCritIdx = Int((0.54 * radiusPx / maxR) * 511.0)
    let peakAroundCrit = lut[max(0, rCritIdx - 12)...min(511, rCritIdx + 12)].max() ?? 0.0
    #expect(peakAroundCrit > lut[0] * 1.4, "Fresnel-TIR PSF must exhibit annular TIR peak > center: crit=\(peakAroundCrit) center=\(lut[0])")

    // Exact 2D sum check
    var sum2D = 0.0
    let rInt = Int(ceil(maxR))
    for dy in -rInt...rInt {
        for dx in -rInt...rInt {
            let r = hypot(Float(dx), Float(dy))
            if r < maxR {
                let t = (r / maxR) * 511.0
                let i0 = min(Int(t), 511)
                let i1 = min(i0 + 1, 511)
                let f = t - Float(i0)
                sum2D += Double(lut[i0] * (1.0 - f) + lut[i1] * f) * Double(norm)
            }
        }
    }
    #expect(abs(sum2D - 1.0) < 1e-4, "2D Fresnel-TIR PSF must conserve unit energy, got \(sum2D)")

    // 2. Uniform 18% gray image: Fresnel FFT conserves uniform energy (matches Gaussian within 0.003, zero border darkening).
    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: coreAddons)
    let gray = makeUniformImage(width: 192, height: 128, value: 0.18)
    let (fftGray, _) = try pipeline.render(gray, options: RenderOptions(stockID: "liminal_640t", halationScale: 1.5, halationModel: .fresnelFFT, enableDIR: false, grainMode: .none))
    let (gauGray, _) = try pipeline.render(gray, options: RenderOptions(stockID: "liminal_640t", halationScale: 1.5, halationModel: .gaussianMultiBounce, enableDIR: false, grainMode: .none))
    #expect(abs(interiorStats(fftGray).mean.y - interiorStats(gauGray).mean.y) < 0.003)
    // Border pixels must not darken due to FFT zero-padding!
    let edgePx = fftGray.pixels[(4 * 192 + 4) * 4 + 1]
    let midPx = fftGray.pixels[(64 * 192 + 96) * 4 + 1]
    #expect(abs(edgePx - midPx) < 0.005, "Clamp-to-edge FFT guard band must avoid border darkening: edge=\(edgePx) mid=\(midPx)")
}

/// A light `lightRadiusMm` wide on black half-frame film, on a strip of `ppm` pixels per millimetre.
private func makeHalationStrip(ppm: Int, lightX: Int, lightRadiusMm: Float, metadata: RawImageMetadata = RawImageMetadata()) -> LinearImage {
    let w = 24 * ppm, h = 304
    var pixels = [Float](repeating: 0.001, count: w * h * 4)
    let r = lightRadiusMm * Float(ppm), reach = Int(r) + 1
    for y in (h / 2 - reach)...(h / 2 + reach) { for x in (lightX - reach)...(lightX + reach) {
        guard hypotf(Float(x - lightX), Float(y - h / 2)) <= r else { continue }
        for c in 0..<3 { pixels[(y * w + x) * 4 + c] = 400 }
    } }
    return LinearImage(width: w, height: h, colorSpace: .linearDisplayP3, pixels: pixels, metadata: metadata)
}

/// Base thickness of 35 mm film: Portra 400 0.10 mm (E-4050, 2025), Ektachrome E100 4.92 mil (Kodak's E100 FAQ, 2024) and
/// Tri-X 400 5 mil (F-4017, 2002). Kodak gives none for Vision3 500T, so it has Liminal's 0.125 mm.
@Test(arguments: [("liminal_640t", 0.125, 1), ("vision3_500t", 0.125, 18), ("portra_400", 0.10, 6), ("ektachrome_e100", 0.125, 6), ("trix_400", 0.127, 6)] as [(String, Float, Float)])
func halationRingFollowsBaseThickness(stockID: String, baseMm: Float, halation: Float) throws {
    let addons = makeStarterPackAddons()
    let optics = try addons.stock(id: stockID).optics
    let ring = 2 * baseMm * tan(asin(Float(1) / 1.49))
    #expect(abs(0.54 * optics.halationRadiusMm - ring) < 0.001)

    // Emulsion scatter rounds the ring's sharp inner edge, which puts its brightest point 1.19 times further out.
    let ppm = 100, mid = 12 * ppm
    let strip = makeHalationStrip(ppm: ppm, lightX: mid, lightRadiusMm: 0.03)
    let out = try FilmPipeline(context: makeTestContext(), addons: addons).render(strip, options: RenderOptions(
        stockID: stockID, halationScale: halation, gauge: .halfFrame, enableDIR: false, grainMode: .none
    )).image
    let row = strip.height / 2
    func red(_ r: Int) -> Float { out.pixels[(row * strip.width + mid + r) * 4] + out.pixels[(row * strip.width + mid - r) * 4] }
    let brightest = Float((10..<100).max { red($0) < red($1) }!) / Float(ppm)
    #expect(abs(brightest - 1.19 * ring) <= 0.03, "\(stockID): ring at \(brightest) mm, expected \(1.19 * ring) mm")
}

/// The tilt moves only the mirror reflection of the direct beam. The ring stays centred on the light, and even areas keep their value.
@Test func chiefRayTiltKeepsTheRingCentred() throws {
    let pipeline = try FilmPipeline(context: makeTestContext(), addons: coreAddons)
    // A 24 mm lens, as its equivalent: a phone's real focal length would put the reflection elsewhere.
    let metadata = RawImageMetadata(focalLengthMm: 6.9, focalLengthIn35mm: 24)
    let ppm = 100, lightX = 2300
    let strip = makeHalationStrip(ppm: ppm, lightX: lightX, lightRadiusMm: 0.03, metadata: metadata)
    func red(tilt: Bool) throws -> (Int) -> Float {
        let out = try pipeline.render(strip, options: RenderOptions(
            stockID: "liminal_640t", chiefRayTilt: tilt, gauge: .halfFrame, enableDIR: false, grainMode: .none
        )).image
        return { out.pixels[(strip.height / 2 * strip.width + lightX + $0) * 4] }
    }
    let flat = try red(tilt: false), tilted = try red(tilt: true)
    // The light is 11 mm from the centre, where a 13.4 mm lens on this strip sees it at 39 degrees: 2 * d * tan(phi) = 0.118 mm.
    #expect(tilted(12) > 1.5 * tilted(-12), "outer side \(tilted(12)), inner side \(tilted(-12))")
    for r in 24...34 {
        #expect(abs(tilted(r) / tilted(-r) - 1) < 0.05, "ring off centre at \(r) px: \(tilted(r)) and \(tilted(-r))")
        #expect(tilted(r) < flat(r) && tilted(r) > 0.7 * flat(r))
    }

    let grey = LinearImage(width: 600, height: 400, colorSpace: .linearDisplayP3, pixels: [Float](repeating: 0.18, count: 600 * 400 * 4), metadata: metadata)
    for model in HalationModel.allCases {
        let pictures = try [false, true].map { try pipeline.render(grey, options: RenderOptions(halationModel: model, chiefRayTilt: $0, grainMode: .none)).image.pixels }
        #expect(zip(pictures[0], pictures[1]).allSatisfy { abs($0 - $1) < 0.0005 })
    }
}

@Test(.enabled(if: sampleExists("sampleiPhone.dng"), "needs samples/sampleiPhone.dng"))
func phoneRawHasItsEquivalentFocalLength() throws {
    let metadata = try RawLoader.load(url: sampleURL("sampleiPhone.dng"), halfSize: true).metadata
    #expect(metadata.focalLengthIn35mm == 24)
    #expect(abs((metadata.focalLengthMm ?? 0) - 6.9) < 0.2)
}

/// Streiffert 1947, fig. 3 (Super-XX Type 1232, gamma 0.65, Aklo filter), with the base subtracted: density of the silver and Q.
@Test func callierFactorMatchesStreiffert() {
    for (density, q) in [(0.09, 2.06), (0.19, 1.96), (0.29, 1.89), (0.49, 1.81), (0.69, 1.74), (0.89, 1.67), (1.09, 1.63), (1.28, 1.59)] as [(Float, Float)] {
        #expect(abs(Spectral.callierEffectiveDensity(density, specularity: 1) / density - q) < 0.05, "Q at density \(density)")
        #expect(Spectral.callierEffectiveDensity(density, specularity: 0) == density)
    }
    for s in [Float(0.3), 1] {
        let curve = (0...400).map { Spectral.callierEffectiveDensity(Float($0) / 100, specularity: s) }
        #expect(zip(curve, curve.dropFirst()).allSatisfy { $0 < $1 })
    }
}

/// Slides and prints stay within 0...1 at any contrast, so files hold what the screen shows. Greys at contrast 1 keep their value.
@Test(arguments: [Float(0.5), 1, 2])
func slidesAndPrintsEndAtWhite(contrast: Float) throws {
    let pipeline = try makeStarterPackPipeline(context: makeTestContext())
    // Row 0: greys from -6 to +8 EV. The others: 12 hues at three saturations and rising exposure.
    let patch = 12, columns = 29, rows = 37
    let w = columns * patch, h = rows * patch
    var pixels = [Float](repeating: 1, count: w * h * 4)
    for y in 0..<h { for x in 0..<w {
        let row = y / patch, light = 0.18 * powf(2, Float(x / patch) / 2 - 6)
        for c in 0..<3 {
            let k = fmodf([5, 3, 1][c] + Float((row - 1) / 3) / 2, 6)
            let saturation: Float = row == 0 ? 0 : [0.5, 0.85, 1][(row - 1) % 3]
            pixels[(y * w + x) * 4 + c] = light * (1 - saturation * max(0, min(min(k, 4 - k), 1)))
        }
    } }
    let chart = LinearImage(width: w, height: h, colorSpace: .linearDisplayP3, pixels: pixels)
    let cases: [(String, ReadoutMode)] = [
        ("ektachrome_e100", .scanner), ("ektachrome_e100", .printRA4), ("portra_400", .printRA4), ("portra_400", .print2383), ("trix_400", .printRA4)
    ]
    for (stock, readout) in cases {
        for flare in readout == .scanner ? [0] : [0, Float(0.02)] {
            let out = try pipeline.render(chart, options: RenderOptions(
                stockID: stock, readout: readout, halationScale: 0, enlargerFlare: flare, scanContrast: contrast, grainMode: .none
            )).image.pixels
            #expect(out.allSatisfy { $0 >= 0 && $0 <= 1 }, "\(stock) \(readout): \(out.max()!)")
            guard readout == .scanner else { continue }
            let grey = (0..<columns).map { out[(patch / 2 * w + $0 * patch + patch / 2) * 4 + 1] }
            // +3, +3.5 and +4 EV stay apart in a 16-bit file, and clear film is white from normal contrast up.
            #expect(grey[19] - grey[18] > 0.001 && grey[20] - grey[19] > 0.001, "\(grey[18...20])")
            #expect(zip(grey, grey.dropFirst()).allSatisfy { $0 <= $1 })
            #expect(contrast < 1 || grey[28] > 0.9999)
            // Clear film at contrast 0.5, and the measured +3 EV grey at contrast 1 before the roll-off existed.
            if contrast == 0.5 { #expect(abs(grey[28] - 0.4243) < 0.001) }
            if contrast == 1 { #expect(abs(grey[18] - 0.8913) < 0.002) }
        }
    }
}

/// A lamp that clips all three channels takes the "dome fill" path. The fill once skipped dividing by its blur weights and
/// made lamps about 80x too bright, which overstated halation.
@Test(arguments: [3, 40]) func gpuBayerKeepsFullyClippedLampsInRange(radius: Int) throws {
    let w = 256, h = 256
    let maxVal: Float = 16383.0
    var cfa = [UInt16](repeating: 0, count: w * h)
    for y in 0..<h {
        for x in 0..<w {
            let isLamp = hypot(Float(x - 128), Float(y - 128)) < Float(radius)
            // Neutral scene through a camera with twice the sensitivity in green (wb = [2, 1, 2]).
            let isGreen = (x + y) & 1 == 1
            cfa[y * w + x] = UInt16(isLamp ? maxVal : 0.2 * (isGreen ? 1.0 : 0.5) * maxVal)
        }
    }
    let hdr = try BayerHDRReconstructor(context: makeTestContext()).reconstruct(
        cfa: cfa, width: w, height: h, bayerPattern: SIMD4<UInt32>(0, 1, 1, 2), maximum: maxVal,
        wbGain: SIMD3<Float>(2.0, 1.0, 2.0), camToWork: [1, 0, 0, 0, 1, 0, 0, 0, 1], flip: 0,
        colorSpace: .linearDisplayP3, metadata: RawImageMetadata()
    )
    let i = (128 * w + 128) * 4
    let lamp = Array(hdr.pixels[i..<(i + 3)])
    #expect(lamp.min()! >= 1.9, "A clipped lamp keeps the headroom white balance gives it: \(lamp)")
    #expect(lamp.max()! <= 5.7, "Reconstruction adds at most about 2.5 EV over sensor white: \(lamp)")
    #expect(lamp.max()! / lamp.min()! < 1.12, "A neutral lamp stays neutral: \(lamp)")
}

@Test func gpuBayerHighlightReconstructionAndMultiBracketHDRMerge() throws {
    // 1. Synthetic RGGB Bayer CFA with clipped Green (true neutral 1.5x -> R=0.75, G=clipped@1.0, B=0.75 -> wbGain R=2,G=1,B=2).
    let w = 128, h = 128
    var cfa = [UInt16](repeating: 0, count: w * h)
    let maxVal: Float = 16383.0
    for y in 0..<h {
        for x in 0..<w {
            let isBright = hypot(Float(x - 64), Float(y - 64)) < 16.0
            // Neutral scene radiance: background = 0.25, highlight disk = 1.60.
            // Camera sensitivity has 2x stronger Green (wb = [2.0, 1.0, 2.0]), so in the bright disk
            // R_raw = 0.80 (unclipped!), B_raw = 0.80 (unclipped!), G_raw = 1.60 -> clips to 1.0!
            let lum: Float = isBright ? 1.60 : 0.25
            let isEvenY = (y & 1) == 0
            let isEvenX = (x & 1) == 0
            let rawLin: Float
            if isEvenY && isEvenX {
                rawLin = lum * 0.5 // R
            } else if !isEvenY && !isEvenX {
                rawLin = lum * 0.5 // B
            } else {
                rawLin = lum * 1.0 // G (clips in bright disk!)
            }
            cfa[y * w + x] = UInt16(min(max(rawLin, 0.0), 1.0) * maxVal)
        }
    }
    let recon = try BayerHDRReconstructor(context: makeTestContext())
    let identity3: [Float] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
    let hdr = try recon.reconstruct(
        cfa: cfa,
        width: w,
        height: h,
        bayerPattern: SIMD4<UInt32>(0, 1, 1, 2), // RGGB
        maximum: maxVal,
        wbGain: SIMD3<Float>(2.0, 1.0, 2.0),
        camToWork: identity3,
        flip: 0,
        colorSpace: .linearDisplayP3,
        metadata: RawImageMetadata()
    )
    let centerIdx = (64 * w + 64) * 4
    let rC = hdr.pixels[centerIdx]
    let gC = hdr.pixels[centerIdx + 1]
    let bC = hdr.pixels[centerIdx + 2]
    // Clipped Green (1.0 before recovery) must be reconstructed close to R & B (~1.60), eliminating magenta clip cast!
    #expect(gC > 1.35, "GPU Bayer opposed-color reconstruction must recover clipped Green > 1.35, got R=\(rC) G=\(gC) B=\(bC)")
    #expect(abs(gC - rC) / max(rC, 1e-4) < 0.12, "Recovered highlight must preserve neutral hue: R=\(rC) G=\(gC) B=\(bC)")

    // 2. Multi-bracket HDR merge: 3 synthetic exposure brackets (-3 EV, 0 EV, +3 EV) clipped to [0, 1] reconstruct 0.002..8.0!
    let bw = 64, bh = 32
    var trueRad = [Float](repeating: 0.0, count: bw * bh * 4)
    for y in 0..<bh {
        for x in 0..<bw {
            let t = Float(x) / Float(bw - 1)
            let v = 0.005 * powf(1600.0, t) // spans 0.005 .. 8.0
            let idx = (y * bw + x) * 4
            trueRad[idx] = v; trueRad[idx + 1] = v * 0.9; trueRad[idx + 2] = v * 0.8; trueRad[idx + 3] = 1.0
        }
    }
    func makeBracket(shutter: Float, evScale: Float) -> LinearImage {
        var px = [Float](repeating: 0.0, count: bw * bh * 4)
        for i in stride(from: 0, to: px.count, by: 4) {
            px[i] = min(1.0, trueRad[i] * evScale)
            px[i + 1] = min(1.0, trueRad[i + 1] * evScale)
            px[i + 2] = min(1.0, trueRad[i + 2] * evScale)
            px[i + 3] = 1.0
        }
        var m = RawImageMetadata()
        m.shutterSeconds = shutter
        m.aperture = 4.0
        m.iso = 100.0
        return LinearImage(width: bw, height: bh, colorSpace: .linearDisplayP3, pixels: px, metadata: m)
    }
    let brackets = [
        makeBracket(shutter: 1.0 / 800.0, evScale: 0.125), // -3 EV (keeps 8.0 unclipped!)
        makeBracket(shutter: 1.0 / 100.0, evScale: 1.0),   //  0 EV (reference!)
        makeBracket(shutter: 1.0 / 12.5,  evScale: 8.0),   // +3 EV (clean shadows!)
    ]
    let merged = try RawLoader.mergeExposureBrackets(images: brackets)
    #expect(merged.metadata.isFloatHDRSource)
    var maxRelErr: Float = 0.0
    for x in 0..<bw {
        let idx = (16 * bw + x) * 4
        let rel = abs(merged.pixels[idx] - trueRad[idx]) / max(trueRad[idx], 1e-4)
        maxRelErr = max(maxRelErr, rel)
    }
    #expect(maxRelErr < 0.03, "3-bracket HDR merge must accurately reconstruct [0.005..8.0] linear radiance, maxRelErr=\(maxRelErr)")
}

@Test func microscopicPerChannelGrainJensenCumulantJarvisFastDepthAndMicroDIR() throws {
    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: coreAddons)

    // 1. Per-channel [R, G, B] grain profile differentiation on liminal_640t.
    let stock = try coreAddons.stock(id: "liminal_640t")
    #expect(stock.grain.resolvedChannelCrystalScale.z < stock.grain.resolvedChannelCrystalScale.x,
            "Blue top layer should have lower crystal density (coarser grain) than red layer")
    #expect(stock.grain.resolvedChannelRadiusScale.z > stock.grain.resolvedChannelRadiusScale.x)

    // 2. Jensen 2nd-order coupler cumulant conserves macro mean even at coarse grainScale = 2.0.
    let gray = makeUniformImage(width: 256, height: 256, value: 0.18)
    let (macroOut, _) = try pipeline.render(gray, options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, enableDIR: false, grainMode: .none))
    let (coarseCrystal, _) = try pipeline.render(gray, options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, enableDIR: false, grainMode: .crystal, grainScale: 2.0, seed: 7))
    let macroMean = interiorStats(macroOut).mean
    let coarseMean = interiorStats(coarseCrystal).mean
    #expect(abs(coarseMean.x - macroMean.x) < 0.015 && abs(coarseMean.y - macroMean.y) < 0.015 && abs(coarseMean.z - macroMean.z) < 0.02,
            "Jensen coupler cumulant must prevent coarse color grain density sag: macro=\(macroMean) coarse=\(coarseMean)")

    // 3. Fast-mode in-SRAM Jarvis filter introduces organic positive lag-1 spatial autocorrelation while preserving mean.
    // Match 12 MP 35mm pixel pitch (~4.7 um subpixel via 2560 px on half-frame) so the in-SRAM Jarvis filter activates!
    let grayHiRes = makeUniformImage(width: 2560, height: 96, value: 0.18)
    let (fastOut, _) = try pipeline.render(grayHiRes, options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, gauge: .halfFrame, enableDIR: false, grainMode: .fast, grainScale: 1.5, seed: 7))
    let fastStats = interiorStats(fastOut)
    #expect(abs(fastStats.mean.y - macroMean.y) < 0.01, "Fast Jarvis mode must preserve macro mean")
    var num = 0.0, den0 = 0.0, den1 = 0.0
    for y in 16..<(96 - 16) {
        for x in 16..<(2560 - 17) {
            let v0 = Double(fastOut.pixels[(y * 2560 + x) * 4 + 1] - fastStats.mean.y)
            let v1 = Double(fastOut.pixels[(y * 2560 + x + 1) * 4 + 1] - fastStats.mean.y)
            num += v0 * v1; den0 += v0 * v0; den1 += v1 * v1
        }
    }
    let lag1AC = num / max(sqrt(den0 * den1), 1e-12)
    #expect(lag1AC > 0.09, "Fast-mode Jarvis filter must correlate neighboring grain pixels (Wiener NPS), got lag1AC=\(lag1AC)")

    // 4. Optional post-grain micro-DIR suppresses grain RMS cleanly while keeping macro mean intact.
    let (crys0, _) = try pipeline.render(gray, options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, enableDIR: false, grainMode: .crystal, grainScale: 1.5, microDirStrength: 0.0, seed: 7))
    let (crysMD, _) = try pipeline.render(gray, options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, enableDIR: false, grainMode: .crystal, grainScale: 1.5, microDirStrength: 0.85, seed: 7))
    let s0 = interiorStats(crys0)
    let sMD = interiorStats(crysMD)
    #expect(sMD.stdLum < s0.stdLum * 0.88, "Micro-DIR must suppress grain RMS cleanly: std0=\(s0.stdLum) stdMD=\(sMD.stdLum)")
    #expect(abs(sMD.mean.y - s0.mean.y) < 0.008, "Micro-DIR must preserve mean density")
}

@Test func enlargerOpticsFlareMTFAndE6ColorReversalSlideMode() throws {
    let ctx = try makeTestContext()
    let starter = makeStarterPackAddons()
    let pipeline = try FilmPipeline(context: ctx, addons: starter)

    // 1. Enlarger optical veiling flare & lens MTF on RA-4 Endura print (photographic strip ~85 px/mm on half-frame).
    let w = 2048, h = 64
    var stepPx = [Float](repeating: 0.0, count: w * h * 4)
    for y in 0..<h {
        for x in 0..<w {
            let v: Float = (x < w / 2) ? 0.015 : 0.72
            let idx = (y * w + x) * 4
            stepPx[idx] = v; stepPx[idx + 1] = v; stepPx[idx + 2] = v; stepPx[idx + 3] = 1.0
        }
    }
    let stepImg = LinearImage(width: w, height: h, colorSpace: .linearDisplayP3, pixels: stepPx)
    let (cleanPrint, _) = try pipeline.render(stepImg, options: RenderOptions(
        stockID: "portra_400", readout: .print(paperID: "ra4_endura"), halationScale: 0.0, gauge: .halfFrame,
        enlargerMtfSigmaMm: 0.0, enlargerFlare: 0.0, grainMode: .none
    ))
    let (defaultPrint, _) = try pipeline.render(stepImg, options: RenderOptions(
        stockID: "portra_400", readout: .print(paperID: "ra4_endura"), halationScale: 0.0, gauge: .halfFrame, grainMode: .none
    ))
    #expect(cleanPrint.pixels == defaultPrint.pixels, "Enlarger flare=0 & MTF=0 must be strictly byte-identical")

    let (flarePrint, _) = try pipeline.render(stepImg, options: RenderOptions(
        stockID: "portra_400", readout: .print(paperID: "ra4_endura"), halationScale: 0.0, gauge: .halfFrame,
        enlargerMtfSigmaMm: 0.0, enlargerFlare: 0.04, grainMode: .none
    ))
    let (mtfPrint, _) = try pipeline.render(stepImg, options: RenderOptions(
        stockID: "portra_400", readout: .print(paperID: "ra4_endura"), halationScale: 0.0, gauge: .halfFrame,
        enlargerMtfSigmaMm: 0.03, enlargerFlare: 0.0, grainMode: .none
    ))
    // In a negative enlarger, stray light from bright clear-negative shadows veils dense-negative print highlights!
    let hiClean = cleanPrint.pixels[(32 * w + (w / 2 + 24)) * 4 + 1]
    let hiFlare = flarePrint.pixels[(32 * w + (w / 2 + 24)) * 4 + 1]
    #expect(hiFlare < hiClean - 0.02, "Enlarger veiling flare must softly veil highlights adjacent to clear negative shadows: clean=\(hiClean) flare=\(hiFlare)")
    // Enlarger lens MTF widens the optical print edge transition (0.03 mm * 85 px/mm = 2.55 px blur)!
    let gradClean = abs(cleanPrint.pixels[(32 * w + (w / 2 + 1)) * 4 + 1] - cleanPrint.pixels[(32 * w + (w / 2 - 2)) * 4 + 1])
    let gradMtf = abs(mtfPrint.pixels[(32 * w + (w / 2 + 1)) * 4 + 1] - mtfPrint.pixels[(32 * w + (w / 2 - 2)) * 4 + 1])
    #expect(gradMtf < gradClean * 0.75, "Enlarger lens MTF must soften optical print edge: cleanGrad=\(gradClean) mtfGrad=\(gradMtf)")

    // 2. E-6 Color Reversal (Slide Film) — Kodak Ektachrome E100.
    let e100 = try starter.stock(id: "ektachrome_e100")
    #expect(e100.kind == .colorReversal)
    #expect(e100.hdDensity[1].first! > e100.hdDensity[1].last!, "E-6 reversal H&D curve must decrease from shadow D_max to clear highlight D_min")

    // Verify analytical Status A dye round-trip accuracy on decreasing reversal H&D table.
    let rawHD = FilmStockLibrary.bakeHD(logE: e100.hdLogE, density: e100.hdDensity, resolution: 128)
    let anaHD = FilmStockLibrary.bakeAnalyticalHD(
        rawTable: rawHD, baseDensity: e100.baseDensity, dyeDensity: e100.dyeDensity, statusFilters: Spectral.statusAFilters()
    )
    let statusA = Spectral.statusAFilters()
    let midIdx = 64
    let cMid = SIMD3<Float>(anaHD.values[0 * 128 + midIdx], anaHD.values[1 * 128 + midIdx], anaHD.values[2 * 128 + midIdx])
    for ch in 0..<3 {
        var sBase: Float = 0, sMeas: Float = 0
        for i in 0..<Spectral.bandCount {
            let t0 = powf(10.0, -max(e100.baseDensity[i], 0))
            let dTot = e100.baseDensity[i] + cMid.x * e100.dyeDensity[0][i] + cMid.y * e100.dyeDensity[1][i] + cMid.z * e100.dyeDensity[2][i]
            sBase += statusA[ch][i] * t0
            sMeas += statusA[ch][i] * powf(10.0, -max(dTot, 0))
        }
        let measNet = -log10f(max(sMeas / max(sBase, 1e-9), 1e-9))
        let targetNet = max(0, rawHD.values[ch * 128 + midIdx] - rawHD.dMin[ch])
        #expect(abs(measNet - targetNet) < 0.01, "E-6 Status A analytical round-trip ch \(ch): meas=\(measNet) target=\(targetNet)")
    }

    // Neutral 18% gray card on D50 light table and 3200K projector (Bradford CAT stays neutral!).
    let gray = makeUniformImage(width: 64, height: 64, value: 0.18)
    let (slideD50, _) = try pipeline.render(gray, options: RenderOptions(stockID: "ektachrome_e100", halationScale: 0.0, grainMode: .none))
    let (slide3200, _) = try pipeline.render(gray, options: RenderOptions(stockID: "ektachrome_e100", viewingKelvin: 3200, halationScale: 0.0, grainMode: .none))
    let m50 = interiorStats(slideD50).mean
    let m32 = interiorStats(slide3200).mean
    #expect(m50.y > 0.14 && m50.y < 0.24, "E-6 slide 18% gray must transmit ~0.18 on D50 light table, got \(m50)")
    #expect(abs(m50.x - m50.y) < 0.015 && abs(m50.z - m50.y) < 0.015, "E-6 slide neutral gray must be color-neutral under D50: \(m50)")
    #expect(abs(m32.x - m32.y) < 0.025 && abs(m32.z - m32.y) < 0.025, "E-6 slide neutral gray must remain Bradford-adapted under 3200K projector: \(m32)")

    // Positive polarity + inverted crystal grain probability (q_dye = 1 - q_firstDev -> clear low-grain highlights!).
    let (slideStep, _) = try pipeline.render(stepImg, options: RenderOptions(stockID: "ektachrome_e100", halationScale: 0.0, grainMode: .none))
    #expect(slideStep.pixels[(32 * w + (w * 3 / 4)) * 4 + 1] > slideStep.pixels[(32 * w + (w / 4)) * 4 + 1] * 10.0,
            "E-6 reversal must render positive polarity (bright input -> clear bright slide, dark input -> dense shadow)")

    // Bright highlight (1.8) vs midtone (0.18) crystal grain: highlights on slide film have minimal dye clouds!
    let hiPatch = makeUniformImage(width: 1024, height: 32, value: 1.8) // strips: the cost follows the film area
    let midPatch = makeUniformImage(width: 1024, height: 32, value: 0.18)
    let (hiGrain, _) = try pipeline.render(hiPatch, options: RenderOptions(stockID: "ektachrome_e100", halationScale: 0.0, enableDIR: false, grainMode: .crystal, grainScale: 1.5, seed: 42))
    let (midGrain, _) = try pipeline.render(midPatch, options: RenderOptions(stockID: "ektachrome_e100", halationScale: 0.0, enableDIR: false, grainMode: .crystal, grainScale: 1.5, seed: 42))
    let hiRelStd = interiorStats(hiGrain).stdLum / max(interiorStats(hiGrain).mean.y, 1e-4)
    let midRelStd = interiorStats(midGrain).stdLum / max(interiorStats(midGrain).mean.y, 1e-4)
    #expect(hiRelStd < midRelStd * 0.75, "E-6 inverted crystal probability must keep clear highlights quieter than midtones: hiRelStd=\(hiRelStd) midRelStd=\(midRelStd)")
}

@Test func remjetRemovedMarkingValidationAndTemplateExport() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("latent-remjet-test-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    let addons = AddonLibrary(userAddonsRoot: dir.appendingPathComponent("addons", isDirectory: true))
    let liminal = try addons.stock(id: "liminal_640t")
    #expect(liminal.name == "Liminal 640T (Vision3 500T)")
    #expect(liminal.remjetRemoved == true)
    #expect(liminal.hasRemjet == false)
    #expect(liminal.resolvedHasRemjet == false)

    // Exported template from a marked stock preserves remjetRemoved: true.
    let templateURL = dir.appendingPathComponent("liminal_copy.latentstock")
    try addons.exportStockTemplate(from: "liminal_640t", to: templateURL)
    let templateJSON = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: templateURL)) as? [String: Any])
    #expect(templateJSON["remjetRemoved"] as? Bool == true)
    let decodedTemplate = try JSONDecoder().decode(FilmStockProfile.self, from: Data(contentsOf: templateURL))
    #expect(decodedTemplate.remjetRemoved == true)
    #expect(decodedTemplate.hasRemjet == false)

    // Marked file with hasRemjet omitted and low halation still resolves hasRemjet to false.
    var markedNoHasRemjet = liminal
    markedNoHasRemjet.id = "marked_no_hasremjet"
    markedNoHasRemjet.hasRemjet = nil
    markedNoHasRemjet.remjetRemoved = true
    markedNoHasRemjet.optics.halationStrength = [0.01, 0.002, 0.0]
    try markedNoHasRemjet.validate()
    #expect(markedNoHasRemjet.resolvedHasRemjet == false)
    #expect(Microscope3DBacking(markedNoHasRemjet) == .remjetRemoved)

    // Unmarked file omits remjetRemoved and still loads through AddonLibrary.
    var unmarked = liminal
    unmarked.id = "unmarked_film"
    unmarked.remjetRemoved = nil
    unmarked.hasRemjet = false
    try unmarked.validate()
    let unmarkedData = try JSONEncoder().encode(unmarked)
    let unmarkedJSON = try #require(try JSONSerialization.jsonObject(with: unmarkedData) as? [String: Any])
    #expect(unmarkedJSON["remjetRemoved"] == nil)
    let unmarkedURL = dir.appendingPathComponent("unmarked_film.latentstock")
    try unmarkedData.write(to: unmarkedURL)
    let importedUnmarked = try addons.importAddon(from: unmarkedURL)
    if case let .stock(loaded, _) = importedUnmarked {
        #expect(loaded.id == "unmarked_film" && loaded.remjetRemoved == nil)
    } else {
        Issue.record("Expected imported unmarked stock")
    }

    // Contradictory file with both hasRemjet and remjetRemoved true is refused on validate() and importAddon().
    var contradictory = liminal
    contradictory.id = "bad_remjet_combo"
    contradictory.hasRemjet = true
    contradictory.remjetRemoved = true
    let error = #expect(throws: AddonError.self) { try contradictory.validate() }
    let message = error?.localizedDescription ?? ""
    #expect(message.contains("bad_remjet_combo"))
    #expect(message.contains("hasRemjet"))
    #expect(message.contains("remjetRemoved"))
    let badURL = dir.appendingPathComponent("bad_remjet_combo.latentstock")
    try JSONEncoder().encode(contradictory).write(to: badURL)
    let importError = #expect(throws: AddonError.self) { _ = try addons.importAddon(from: badURL) }
    let importMsg = importError?.localizedDescription ?? ""
    #expect(importMsg.contains("bad_remjet_combo") && importMsg.contains("hasRemjet") && importMsg.contains("remjetRemoved"))
}

@Test func microscope3DBackingIgnoresHalationSliderAndMatchesStockRule() throws {
    let addons = makeStarterPackAddons()
    let ctx = try makeTestContext()
    let pipeline = try FilmPipeline(context: ctx, addons: addons)
    let gray = makeUniformImage(width: 128, height: 128, value: 0.18)
    let session = try FilmRenderSession(pipeline: pipeline, image: gray)
    let layout = Microscope3DLayerLayout.compute(isBW: false, explode: 0, fovUm: 35)
    let bwLayout = Microscope3DLayerLayout.compute(isBW: true, explode: 0, fovUm: 35)

    // Liminal 640T at halationScale = 0.0 stays .remjetRemoved with translucent slab.
    let liminalZero = try session.extractMicroscope3D(
        options: RenderOptions(stockID: "liminal_640t", halationScale: 0.0, seed: 7),
        centerNormX: 0.5, centerNormY: 0.5, fovUm: 35.0
    )
    #expect(liminalZero.halationStrength.x == 0.0)
    #expect(liminalZero.backing == .remjetRemoved)
    #expect(liminalZero.backing.calloutTitle == " Remjet Removed (Halation) ")
    #expect(liminalZero.backing.rowText == "Remjet removed")
    #expect(liminalZero.backing.isTranslucent == true)
    let limSlabs = Microscope3DGeometry.buildSlabGeometry(halfFov: 17.5, layout: layout, isBW: false, backing: liminalZero.backing)
    #expect(limSlabs.opaqueBack.isEmpty)
    #expect(limSlabs.translucent.count > 0)

    // Portra 400 at halationScale = 2.5 stays .antiHalationDye with opaque slab even when scaled red halation > 0.12.
    var portra = try addons.stock(id: "portra_400")
    portra.optics.halationStrength[0] = 0.06
    let customAddons = AddonLibrary(userAddonsRoot: FileManager.default.temporaryDirectory.appendingPathComponent("latent-backing-\(UUID().uuidString)", isDirectory: true))
    defer { try? FileManager.default.removeItem(at: customAddons.userAddonsRoot) }
    try customAddons.ensureDirectoriesExist()
    try JSONEncoder().encode(portra).write(to: customAddons.stocksDirectory.appendingPathComponent("portra_400.latentstock"))

    // Aerocolor IV-style unmarked stock: red halation 0.14, hasRemjet false.
    var aerocolor = try addons.stock(id: "liminal_640t")
    aerocolor.id = "aerocolor_like"
    aerocolor.name = "Aerocolor Like"
    aerocolor.hasRemjet = false
    aerocolor.remjetRemoved = nil
    aerocolor.optics.halationStrength = [0.14, 0.03, 0.005]
    try aerocolor.validate()
    try JSONEncoder().encode(aerocolor).write(to: customAddons.stocksDirectory.appendingPathComponent("aerocolor_like.latentstock"))
    customAddons.reload()

    let customPipeline = try FilmPipeline(context: ctx, addons: customAddons)
    let customSession = try FilmRenderSession(pipeline: customPipeline, image: gray)

    let portraHigh = try customSession.extractMicroscope3D(
        options: RenderOptions(stockID: "portra_400", halationScale: 2.5, seed: 7),
        centerNormX: 0.5, centerNormY: 0.5, fovUm: 35.0
    )
    #expect(portraHigh.halationStrength.x > 0.12)
    #expect(portraHigh.backing == .antiHalationDye)
    #expect(portraHigh.backing.calloutTitle == " Anti-Halation Backing ")
    #expect(portraHigh.backing.rowText == "Anti-halation dye")
    #expect(portraHigh.backing.isTranslucent == false)
    let portraSlabs = Microscope3DGeometry.buildSlabGeometry(halfFov: 17.5, layout: layout, isBW: false, backing: portraHigh.backing)
    #expect(!portraSlabs.opaqueBack.isEmpty)

    let aeroZero = try customSession.extractMicroscope3D(
        options: RenderOptions(stockID: "aerocolor_like", halationScale: 0.0, seed: 7),
        centerNormX: 0.5, centerNormY: 0.5, fovUm: 35.0
    )
    #expect(aeroZero.backing == .noAntiHalationLayer)
    #expect(aeroZero.backing.calloutTitle == " No Anti-Halation Layer ")
    #expect(aeroZero.backing.rowText == "No anti-halation layer")
    #expect(aeroZero.backing.isTranslucent == true)
    let aeroSlabs = Microscope3DGeometry.buildSlabGeometry(halfFov: 17.5, layout: layout, isBW: false, backing: aeroZero.backing)
    #expect(aeroSlabs.opaqueBack.isEmpty)

    // B&W stays .blackAndWhite with opaque slab.
    let trix = try session.extractMicroscope3D(
        options: RenderOptions(stockID: "trix_400", halationScale: 2.5, seed: 7),
        centerNormX: 0.5, centerNormY: 0.5, fovUm: 35.0
    )
    #expect(trix.backing == .blackAndWhite)
    #expect(trix.backing.calloutTitle == " Anti-Halation Coat ")
    #expect(trix.backing.rowText == "Anti-halation dye")
    #expect(trix.backing.isTranslucent == false)
    let bwSlabs = Microscope3DGeometry.buildSlabGeometry(halfFov: 17.5, layout: bwLayout, isBW: true, backing: trix.backing)
    #expect(!bwSlabs.opaqueBack.isEmpty)

    // Vision3 500T stays .carbonRemjet with opaque slab.
    let v3 = try session.extractMicroscope3D(
        options: RenderOptions(stockID: "vision3_500t", halationScale: 2.5, seed: 7),
        centerNormX: 0.5, centerNormY: 0.5, fovUm: 35.0
    )
    #expect(v3.backing == .carbonRemjet)
    #expect(v3.backing.calloutTitle == " Carbon Remjet Coat ")
    #expect(v3.backing.rowText == "Carbon remjet")
    #expect(v3.backing.isTranslucent == false)
    let v3Slabs = Microscope3DGeometry.buildSlabGeometry(halfFov: 17.5, layout: layout, isBW: false, backing: v3.backing)
    #expect(!v3Slabs.opaqueBack.isEmpty)
}

import Foundation
import ImageIO
import Metal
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
    let ctx = try MetalContext()
    let pipeline = try FilmPipeline(context: ctx)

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
    let ctx = try MetalContext()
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
    let ctx = try MetalContext()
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
    let ctx = try MetalContext()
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
    let ctx = try MetalContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)

    let chart = RawLoader.makeSyntheticChart(width: 256, height: 128, colorSpace: .linearDisplayP3)
    let (out, _) = try pipeline.render(chart, options: RenderOptions(stockID: "trix_400", readout: .scanner, grainMode: .crystal))

    for i in stride(from: 0, to: out.pixels.count, by: 4) {
        let r = out.pixels[i], g = out.pixels[i + 1], b = out.pixels[i + 2]
        #expect(abs(r - g) < 1e-5 && abs(g - b) < 1e-5)
    }
}

@Test func tungstenDaylightWhiteBalanceShiftAndOpticalPrintReadout() throws {
    let ctx = try MetalContext()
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
    let ctx = try MetalContext()
    let pipeline = try FilmPipeline(context: ctx)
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
    let ctx = try MetalContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)
    let gray = makeUniformImage(width: 384, height: 256, value: 0.18)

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
    let ctx = try MetalContext()
    let pipeline = try FilmPipeline(context: ctx)
    let gray = makeUniformImage(width: 384, height: 256, value: 0.18)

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
    let ctx = try MetalContext()
    let pipeline = try makeStarterPackPipeline(context: ctx)
    let gray = makeUniformImage(width: 128, height: 128, value: 0.18)

    let optsA = RenderOptions(stockID: "vision3_500t", readout: .scanner, halationScale: 0.0, grainMode: .crystal, seed: 1337)
    let optsB = RenderOptions(stockID: "vision3_500t", readout: .scanner, halationScale: 0.0, grainMode: .crystal, seed: 1338)

    let (run1, _) = try pipeline.render(gray, options: optsA)
    let (run2, _) = try pipeline.render(gray, options: optsA)
    let (run3, _) = try pipeline.render(gray, options: optsB)

    #expect(run1.pixels == run2.pixels)
    #expect(run1.pixels != run3.pixels)
}

@Test func microscopeResolvesIndividualCrystalsAndMonochromeTriX() throws {
    let ctx = try MetalContext()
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
    let ctx = try MetalContext()
    let pipeline = try FilmPipeline(context: ctx)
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
    let ctx = try MetalContext()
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
    let ctx = try MetalContext()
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
    #expect(capped.instanceCount == 2048)
    #expect(capped.wasCapped == true)
    #expect(capped.totalCrystalsInPatch > 100_000)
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

    let ctx = try MetalContext()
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
    #expect(expanded.count == 5)
    for url in expanded {
        _ = try coreOnly.importAddon(from: url)
    }
    #expect(coreOnly.availableStockIDs.contains("vision3_500t"))
    #expect(coreOnly.availableStockIDs.contains("portra_400"))
    #expect(coreOnly.availableStockIDs.contains("trix_400"))
    #expect(coreOnly.availablePrintPaperIDs.contains("kodak_2383"))
    #expect(coreOnly.availablePrintPaperIDs.contains("ra4_endura"))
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
    let ctx = try MetalContext()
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

    let ctx = try MetalContext()
    let pipeline = try FilmPipeline(context: ctx, addons: addons)
    let gray = makeUniformImage(width: 64, height: 64, value: 0.18)

    // Zero-crystal stock must bypass grain instead of blacking out.
    let (macroRef, _) = try pipeline.render(
        gray,
        options: RenderOptions(stockID: "zero_crystal_test", halationScale: 0.0, grainMode: .none)
    )
    let (zeroCrystalOut, zeroMetrics) = try pipeline.render(
        gray,
        options: RenderOptions(stockID: "zero_crystal_test", halationScale: 0.0, grainMode: .crystal, grainScale: 1.0)
    )
    #expect(zeroMetrics.simulatedCrystals == 0)
    #expect(zeroCrystalOut.pixels == macroRef.pixels)

    // Extreme tiny grainScale (0.001) must floor to 0.05 without UInt64 overflow or watchdog failure.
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
    let allTinyFinite = tinyFast.pixels.allSatisfy(\.isFinite)
    #expect(allTinyFinite)
}

@Test func rec2020OETFAndNonFiniteExportSafety() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("FilmSimRec2020Test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    // 1. Exact BT.2020 OETF check on shadow (0.01) and mid-gray (0.18) vs sRGB.
    let shadowLinear: Float = 0.01
    let midLinear: Float = 0.18
    let expectedShadow = 4.5 * shadowLinear
    let alpha: Float = 1.09929682680944
    let expectedMid = alpha * powf(midLinear, 0.45) - (alpha - 1.0)

    let pixels: [Float] = [
        shadowLinear, midLinear, 0.5, 1.0,
        Float.nan, Float.infinity, -Float.infinity, 1.0
    ]
    let img = LinearImage(width: 2, height: 1, colorSpace: .linearRec2020, pixels: pixels)

    for (format, ext) in [(ExportFormat.png16, "png"), (.tiff16, "tiff")] {
        let outURL = tempDir.appendingPathComponent("rec2020.\(ext)")
        try ImageExporter.export(img, to: outURL, format: format)

        let source = try #require(CGImageSourceCreateWithURL(outURL as CFURL, nil))
        let cg = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(cg.width == 2 && cg.height == 1 && cg.bitsPerComponent == 16)

        let data = try #require(cg.dataProvider?.data as Data?)
        let u16 = data.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
        let stridePerPixel = cg.bytesPerRow / (2 * MemoryLayout<UInt16>.stride)
        let gotShadow = Float(u16[0]) / 65535.0
        let gotMid = Float(u16[1]) / 65535.0
        #expect(abs(gotShadow - expectedShadow) < 1e-4, "BT.2020 shadow mismatch in \(ext): got \(gotShadow), expected \(expectedShadow)")
        #expect(abs(gotMid - expectedMid) < 1e-4, "BT.2020 mid-gray mismatch in \(ext): got \(gotMid), expected \(expectedMid)")
        // Pixel 1: NaN -> 0, +Inf -> 65535, -Inf -> 0
        #expect(u16[stridePerPixel] == 0)
        #expect(u16[stridePerPixel + 1] == 65535)
        #expect(u16[stridePerPixel + 2] == 0)
    }
}

@Test func extremeHDRAndNonFiniteInputsProduceCleanFiniteOutput() throws {
    let ctx = try MetalContext()
    let pipeline = try FilmPipeline(context: ctx)

    var px = [Float](repeating: 0.18, count: 64 * 64 * 4)
    for i in 0..<(64 * 64) { px[i * 4 + 3] = 1.0 }
    // Inject extreme HDR (1e6), +Inf, -Inf, and NaN pixels in the center.
    let c0 = (32 * 64 + 30) * 4
    px[c0] = 1e6; px[c0 + 1] = 1e6; px[c0 + 2] = 1e6
    let c1 = (32 * 64 + 32) * 4
    px[c1] = .infinity; px[c1 + 1] = -.infinity; px[c1 + 2] = .nan

    let img = LinearImage(width: 64, height: 64, colorSpace: .linearDisplayP3, pixels: px)
    let (out, _) = try pipeline.render(
        img,
        options: RenderOptions(stockID: "liminal_640t", readout: .scanner, exposureEV: 6.0, halationScale: 1.0, grainMode: .none)
    )
    let allHDRFinite = out.pixels.allSatisfy(\.isFinite)
    #expect(allHDRFinite, "Expected all pixels to remain finite under 1e6/+Inf/NaN at +6 EV")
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
    let ctx = try MetalContext()
    let pipeline = try FilmPipeline(context: ctx)

    let w = 253
    let h = 171
    // 4x4 bright source occupying quarter-res texel (50, 30) -> exact centroid (202.0, 122.0).
    let bx = 200
    let by = 120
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

    // Probe symmetric offsets around centroid (202.0, 122.0): x = 188 vs 215 (both 13.5 px away), y = 108 vs 135.
    let offset = 12
    let rLeft = out.pixels[((by + 1) * w + (bx - offset)) * 4]
    let rRight = out.pixels[((by + 1) * w + (bx + 3 + offset)) * 4]
    let rTop = out.pixels[((by - offset) * w + (bx + 1)) * 4]
    let rBot = out.pixels[((by + 3 + offset) * w + (bx + 1)) * 4]

    let horizAsym = abs(rLeft - rRight) / max(rLeft, rRight, 1e-4)
    let vertAsym = abs(rTop - rBot) / max(rTop, rBot, 1e-4)
    #expect(horizAsym < 0.03, "Horizontal halation misalignment on 253x171: left=\(rLeft) right=\(rRight)")
    #expect(vertAsym < 0.03, "Vertical halation misalignment on 253x171: top=\(rTop) bot=\(rBot)")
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

    // Direct bakeDIRPrecompensatedHD call must fall back safely without PCHIP1D precondition trap.
    let rawHD = FilmStockLibrary.bakeHD(logE: badDIR.hdLogE, density: badDIR.hdDensity, resolution: 128)
    let fallback = FilmStockLibrary.bakeDIRPrecompensatedHD(rawTable: rawHD, dirMatrix: badDIR.dirCouplers.matrix)
    #expect(fallback.values == rawHD.values)

    // Slow sublayer speed (0.05) must still satisfy sum(w_s * p_s) == q up to q = 0.995.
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
    let idx995 = Int((0.995 * 255.0).rounded())
    let p = lut[idx995]
    let targetQ = Float(idx995) / 255.0
    let weighted = 0.3 * p.x + 0.4 * p.y + 0.3 * p.z
    #expect(abs(weighted - targetQ) < 1e-3, "Expected weighted prob \(targetQ) for slow sublayer, got \(weighted)")
}

@Test func microscopePortraSharpEdgeHasNoSlicingOrNonFinitePixels() throws {
    let ctx = try MetalContext()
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

    // Latin-1 encoded file (0xE9 = "é" is invalid as UTF-8).
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("latent-lut-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let latin = makeCubeText(title: "Caf\u{E9}", size: 2) { r, g, b in (r, g, b) }
    let url = dir.appendingPathComponent("latin.cube")
    try #require(latin.data(using: .isoLatin1)).write(to: url)
    let loaded = try CubeLUT.load(from: url)
    #expect(loaded.title == "Caf\u{E9}")

    // Values beyond Float16 range clamp to the largest finite half instead of +Inf.
    let huge = makeCubeText(title: "Huge", size: 2) { _, _, _ in (1e6, -1e6, 0.5) }
    let lut = try CubeLUT.parse(huge, id: "huge")
    let ctx = try MetalContext()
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

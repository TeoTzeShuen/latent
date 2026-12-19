import FilmSimCore
import Foundation

func printUsage() {
    print("""
    Usage:
      filmsim-cli info
      filmsim-cli stocks
      filmsim-cli render <input.raw | --synthetic> -o <output> [options]
      filmsim-cli microscope <input.raw | --synthetic> -o <output> [options]

    Common Options:
      -o, --output <path>              Output file path (required)
      --stock <id>                     Film stock (default: liminal_640t; use `filmsim-cli stocks` or `passthrough`)
      --readout <mode>                 scanner | print2383 | print_ra4 | print:<id> | lut:<id> | negative (default: scanner)
      --recipe <id|path>               Apply a saved .latentrecipe before CLI flag overrides
      --addons-dir <path>              Override user add-ons directory (default: ~/Library/Application Support/Latent/Addons)
      --ev <float>                     Camera exposure adjustment in stops (default: 0.0)
      --wb <auto|kelvin>               Scene illuminant Kelvin, e.g. 3200, 5500, auto (default: auto)
      --halation <float>               Halation strength multiplier (default: 1.0)
      --gauge <half|35mm|120|4x5>      Physical film format for optics/grain scaling (default: 35mm)
      --contrast <float>               Scanner contrast multiplier (default: 1.0)
      --no-dir                         Disable DIR interlayer couplers
      --grain-mode <none|fast|crystal> Silver halide grain simulation mode (default: fast)
      --grain-scale <float>            Grain RMS multiplier (default: 1.0)
      --seed <uint32>                  Deterministic crystal hash seed (default: 42)
      --format <tiff16|tiff32|png16>   Output file format (default: tiff16)
      --space <srgb|p3|rec2020>        Linear working color space (default: p3)
      --width <int>                    Synthetic chart width (default: 1200)
      --height <int>                   Synthetic chart height (default: 800)

    Microscope Options (`filmsim-cli microscope`):
      --x <float>                      Normalized horizontal center in [0..1] (default: 0.5)
      --y <float>                      Normalized vertical center in [0..1] (default: 0.5)
      --fov-mm <float>                 Physical film patch size in mm (default: 0.4)
      --size <int>                     Output square image dimension in px (default: 1024)
    """)
}

func formatCrystalCount(_ count: UInt64) -> String {
    if count == 0 { return "0" }
    if count >= 1_000_000_000 {
        return String(format: "%.2fB", Double(count) / 1e9)
    }
    if count >= 1_000_000 {
        return String(format: "%.2fM", Double(count) / 1e6)
    }
    return "\(count)"
}

do {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let command = args.first else {
        printUsage()
        exit(0)
    }

    switch command {
    case "info":
        let ctx = try MetalContext()
        let info = ctx.info
        print("GPU: \(info.name)")
        print("Unified Memory: \(info.hasUnifiedMemory)")
        print("Recommended Max Working Set: \(info.recommendedMaxWorkingSetMB) MB")
        print("Max Threadgroup Memory: \(info.maxThreadgroupMemoryBytes) bytes")
        print("Binary Archive Cache Hit: \(info.shaderCacheHit)")
        print("Cache Path: \(ctx.cacheURL.path)")

    case "stocks":
        if let idx = args.firstIndex(of: "--addons-dir"), idx + 1 < args.count {
            AddonLibrary.shared.setUserAddonsRoot(URL(fileURLWithPath: args[idx + 1], isDirectory: true))
        }
        print("Film Stocks (\(AddonLibrary.shared.loadedStocks.count)):")
        for item in AddonLibrary.shared.loadedStocks {
            let s = item.profile
            let totalN = s.grain.crystalsPerSqUm.reduce(0, +) * (s.kind == .bwNegative ? 1.0 : 3.0)
            let billions35 = Double(totalN) * 8.64e8 / 1e9
            let tag = item.source.isUser ? "[user]" : "[built-in]"
            print(String(
                format: "  %-16s %-34s ISO %-4d %4dK  RMS48=%-4.1f  %.1fB/35mm  %@",
                (s.id as NSString).utf8String!,
                (s.name as NSString).utf8String!,
                s.iso,
                Int(s.balancedKelvin),
                s.grain.targetRMS48,
                billions35,
                tag
            ))
        }
        if !AddonLibrary.shared.loadedPrintPapers.isEmpty {
            print("\nPrint Papers (\(AddonLibrary.shared.loadedPrintPapers.count)):")
            for item in AddonLibrary.shared.loadedPrintPapers {
                let tag = item.source.isUser ? "[user]" : "[built-in]"
                print("  print:\(item.profile.id)\t\(item.profile.name)\t\(tag)")
            }
        }
        if !AddonLibrary.shared.loadedLUTs.isEmpty {
            print("\n3D .cube LUTs (\(AddonLibrary.shared.loadedLUTs.count)):")
            for item in AddonLibrary.shared.loadedLUTs {
                print("  lut:\(item.lut.id)\t\(item.lut.title) (\(item.lut.size)^3)")
            }
        }
        if !AddonLibrary.shared.loadedRecipes.isEmpty {
            print("\nRecipes (\(AddonLibrary.shared.loadedRecipes.count)):")
            for item in AddonLibrary.shared.loadedRecipes {
                print("  \(item.recipe.id)\t\(item.recipe.name) [stock=\(item.recipe.stockID), readout=\(item.recipe.readout.rawValue)]")
            }
        }
        if !AddonLibrary.shared.loadWarnings.isEmpty {
            print("\nAdd-on Warnings:")
            for w in AddonLibrary.shared.loadWarnings {
                print("  [\(w.kind.rawValue)] \(w.fileName): \(w.message)")
            }
        }

    case "render", "microscope":
        let isMicroscope = (command == "microscope")
        if let idx = args.firstIndex(of: "--addons-dir"), idx + 1 < args.count {
            AddonLibrary.shared.setUserAddonsRoot(URL(fileURLWithPath: args[idx + 1], isDirectory: true))
        }

        var inputPath: String?
        var synthetic = false
        var outputPath: String?
        var stockID = FilmStockLibrary.availableStockIDs.contains("liminal_640t")
            ? "liminal_640t"
            : (FilmStockLibrary.availableStockIDs.first ?? "liminal_640t")
        var readout: ReadoutMode = .scanner
        var ev: Float = 0.0
        var wbKelvin: Float? = nil
        var halation: Float = 1.0
        var gauge: FilmGauge = .fullFrame35mm
        var contrast: Float = 1.0
        var enableDIR = true
        var grainMode: GrainMode = .fast
        var grainScale: Float = 1.0
        var seed: UInt32 = 42

        if let rIdx = args.firstIndex(of: "--recipe"), rIdx + 1 < args.count {
            let spec = args[rIdx + 1]
            let recipe: DarkroomRecipe
            if FileManager.default.fileExists(atPath: spec) {
                let data = try Data(contentsOf: URL(fileURLWithPath: spec))
                recipe = try JSONDecoder().decode(DarkroomRecipe.self, from: data)
                try recipe.validate()
            } else {
                recipe = try AddonLibrary.shared.recipe(id: spec)
            }
            stockID = recipe.stockID
            readout = recipe.readout
            gauge = recipe.gauge
            ev = recipe.exposureEV
            wbKelvin = recipe.whiteBalanceKelvin
            contrast = recipe.scanContrast
            halation = recipe.halationScale
            enableDIR = recipe.enableDIR
            grainScale = recipe.grainScale
            if let s = recipe.seed { seed = s }
        }
        var format: ExportFormat = .tiff16
        var colorSpace: WorkingColorSpace = .linearDisplayP3
        var synWidth = 1200
        var synHeight = 800
        var microX: Float = 0.5
        var microY: Float = 0.5
        var fovMm: Float = 0.4
        var microSize: Int = 1024

        var i = 1
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--synthetic":
                synthetic = true
            case "--no-dir":
                enableDIR = false
            case "-o", "--output":
                i += 1
                guard i < args.count else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing value for \(arg)"]) }
                outputPath = args[i]
            case "--stock":
                i += 1
                guard i < args.count else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing value for --stock"]) }
                stockID = args[i]
            case "--addons-dir", "--recipe":
                i += 1
                guard i < args.count else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing value for \(arg)"]) }
            case "--readout":
                i += 1
                guard i < args.count, let r = ReadoutMode(rawValue: args[i]) else {
                    throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --readout (use scanner, print2383, print_ra4, print:<id>, lut:<id>, negative)"])
                }
                readout = r
            case "--ev":
                i += 1
                guard i < args.count, let v = Float(args[i]) else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --ev value"]) }
                ev = v
            case "--wb":
                i += 1
                guard i < args.count else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing value for --wb"]) }
                if args[i].lowercased() == "auto" {
                    wbKelvin = nil
                } else if let k = Float(args[i]) {
                    wbKelvin = k
                } else {
                    throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --wb value"])
                }
            case "--halation":
                i += 1
                guard i < args.count, let v = Float(args[i]) else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --halation value"]) }
                halation = v
            case "--gauge":
                i += 1
                guard i < args.count, let g = FilmGauge(rawValue: args[i]) else {
                    throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --gauge (use half, 35mm, 120, 4x5)"])
                }
                gauge = g
            case "--contrast":
                i += 1
                guard i < args.count, let v = Float(args[i]) else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --contrast value"]) }
                contrast = v
            case "--grain-mode":
                i += 1
                guard i < args.count, let gm = GrainMode(rawValue: args[i]) else {
                    throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --grain-mode (use none, fast, crystal)"])
                }
                grainMode = gm
            case "--grain-scale":
                i += 1
                guard i < args.count, let v = Float(args[i]) else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --grain-scale value"]) }
                grainScale = v
            case "--seed":
                i += 1
                guard i < args.count, let v = UInt32(args[i]) else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --seed value"]) }
                seed = v
            case "--format":
                i += 1
                guard i < args.count, let f = ExportFormat(rawValue: args[i]) else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --format (use tiff16, tiff32, png16)"]) }
                format = f
            case "--space":
                i += 1
                guard i < args.count, let cs = WorkingColorSpace(rawValue: args[i]) else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --space (use srgb, p3, rec2020)"]) }
                colorSpace = cs
            case "--width":
                i += 1
                guard i < args.count, let w = Int(args[i]) else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --width"]) }
                synWidth = w
            case "--height":
                i += 1
                guard i < args.count, let h = Int(args[i]) else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --height"]) }
                synHeight = h
            case "--x":
                i += 1
                guard i < args.count, let v = Float(args[i]) else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --x"]) }
                microX = v
            case "--y":
                i += 1
                guard i < args.count, let v = Float(args[i]) else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --y"]) }
                microY = v
            case "--fov-mm":
                i += 1
                guard i < args.count, let v = Float(args[i]) else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --fov-mm"]) }
                fovMm = v
            case "--size":
                i += 1
                guard i < args.count, let v = Int(args[i]) else { throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --size"]) }
                microSize = v
            default:
                if arg.hasPrefix("-") {
                    throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unknown flag: \(arg)"])
                }
                inputPath = arg
            }
            i += 1
        }

        guard let outPath = outputPath else {
            printUsage()
            exit(1)
        }

        let inputImage: LinearImage
        if synthetic {
            inputImage = RawLoader.makeSyntheticChart(width: synWidth, height: synHeight, colorSpace: colorSpace)
        } else if let path = inputPath {
            inputImage = try RawLoader.load(url: URL(fileURLWithPath: path), colorSpace: colorSpace)
        } else {
            printUsage()
            exit(1)
        }

        let ctx = try MetalContext()
        let pipeline = try FilmPipeline(context: ctx)

        let outputImage: LinearImage
        let metrics: RenderMetrics
        if isMicroscope {
            let opts = RenderOptions(
                stockID: stockID,
                readout: readout,
                exposureEV: ev,
                whiteBalanceKelvin: wbKelvin,
                halationScale: halation,
                gauge: gauge,
                enableDIR: enableDIR,
                scanContrast: contrast,
                grainMode: .crystal,
                grainScale: grainScale,
                seed: seed
            )
            (outputImage, metrics) = try pipeline.renderMicroscope(
                inputImage,
                options: opts,
                centerNormX: microX,
                centerNormY: microY,
                fovMm: fovMm,
                outputSize: microSize
            )
            try ImageExporter.export(outputImage, to: URL(fileURLWithPath: outPath), format: format)
            print(String(
                format: "Microscope %dx%d (%.2f mm FOV @ %.2f um/px, %@ crystals) [stock=%@, readout=%@] in %.2f ms GPU (grain %.2f ms) -> %@",
                metrics.width,
                metrics.height,
                fovMm,
                (fovMm * 1000.0) / Float(microSize),
                formatCrystalCount(metrics.simulatedCrystals),
                stockID,
                readout.rawValue,
                metrics.gpuMilliseconds,
                metrics.grainMilliseconds,
                outPath
            ))
        } else {
            if stockID == "passthrough" {
                (outputImage, metrics) = try pipeline.render(inputImage, exposureEV: ev)
            } else {
                let opts = RenderOptions(
                    stockID: stockID,
                    readout: readout,
                    exposureEV: ev,
                    whiteBalanceKelvin: wbKelvin,
                    halationScale: halation,
                    gauge: gauge,
                    enableDIR: enableDIR,
                    scanContrast: contrast,
                    grainMode: grainMode,
                    grainScale: grainScale,
                    seed: seed
                )
                (outputImage, metrics) = try pipeline.render(inputImage, options: opts)
            }
            try ImageExporter.export(outputImage, to: URL(fileURLWithPath: outPath), format: format)
            print(String(
                format: "Rendered %dx%d [stock=%@, readout=%@, grain=%@ (%@ crystals, %d bufs)] in %.2f ms GPU (grain %.2f ms) / %.2f ms total -> %@",
                metrics.width,
                metrics.height,
                stockID,
                readout.rawValue,
                grainMode.rawValue,
                formatCrystalCount(metrics.simulatedCrystals),
                metrics.commandBufferCount,
                metrics.gpuMilliseconds,
                metrics.grainMilliseconds,
                metrics.totalMilliseconds,
                outPath
            ))
        }

    default:
        printUsage()
        exit(1)
    }
} catch {
    fputs("Error: \(error.localizedDescription)\n", stderr)
    exit(1)
}

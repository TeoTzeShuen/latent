import FilmSimCore
import Foundation

func printUsage() {
    print("""
    Usage:
      filmsim-cli info
      filmsim-cli stocks
      filmsim-cli render <input.(raw|exr|tif) | --synthetic> -o <output> [options]
      filmsim-cli microscope <input.(raw|exr|tif) | --synthetic> -o <output> [options]
      filmsim-cli merge <bracket1> <bracket2> [bracket3 ...] -o <output.tiff> [--decode-wb ...] [--highlights ...] [--space ...]

    Common Options:
      -o, --output <path>              Output file path (required)
      --stock <id>                     Film stock (default: liminal_640t; use `filmsim-cli stocks` or `passthrough`)
      --readout <mode>                 scanner | print2383 | print_ra4 | print:<id> | lut:<id> | negative (default: scanner;
                                       print2383 and print_ra4 need the Kodak Starter Pack)
      --scanner <status_m|apd|adx16|gaussian> Virtual scanner spectral profile (default: status_m)
      --lut-space <srgb|cineon_log|adx10|linear> Input encoding for 3D .cube LUTs (default: srgb)
      --callier <float>                B&W condenser Callier Q-factor specularity in 0...1 (default: 0.0)
      --enlarger-mtf <float>           Optical print enlarger lens MTF blur sigma in mm, 0...0.05 (default: 0.0)
      --enlarger-flare <float>         Optical print enlarger veiling flare fraction in 0...0.05 (default: 0.0)
      --recipe <id|path>               Apply a saved .latentrecipe before CLI flag overrides
      --addons-dir <path>              Override user add-ons directory (default: ~/Library/Application Support/Latent/Addons)
      --ev <float>                     Camera exposure adjustment in stops (default: 0.0)
      --decode-wb <camera|auto|ambient> RAW decode WB mode (default: camera; ambient preserves real light color)
      --highlights <clip|unclip|blend|reconstruct|gpu-bayer> RAW highlight headroom mode (default: reconstruct)
      --wb <auto|raw|kelvin>           Scene illuminant Kelvin, e.g. 3200, 5500, raw, auto (default: auto)
      --duv <float>                    Tint of the --wb light as a CIE 1960 Δuv offset in -0.03...0.03 (+ green, - magenta)
      --illuminant <auto|f2|f7|f11|led_warm|led_cool|led_rgb|hps|metal_halide>
                                       Measured CIE 15 scene illuminant SPD preset (default: auto)
      --filter <none|85b|85|80a|81ef|82c> Physical on-lens color-conversion filter (default: none)
      --view-wb <auto|kelvin>          Optical print viewing illuminant Kelvin, e.g. 5000, 6500, auto (default: auto)
      --halation <float>               Halation strength multiplier (default: 1.0)
      --halation-model <fresnel_fft|gaussian> Physical halation PSF model (default: fresnel_fft)
      --chief-ray-tilt                 Apply EXIF field-angle chief-ray corner halation tilt
      --gauge <half|35mm|120|4x5>      Physical film format for optics/grain scaling (default: 35mm)
      --contrast <float>               Scanner contrast multiplier (default: 1.0)
      --no-dir                         Disable DIR interlayer couplers
      --exhaustion <float>             Macro developer exhaustion / stand-dev compensation in 0...1 (default: 0.0)
      --shutter <auto|sec|1/N>         Exposure time for reciprocity failure (default: auto from RAW EXIF)
      --push-pull <stops>              Push/pull development in stops, -2.0...3.0 (default: 0.0)
      --grain-mode <none|fast|crystal> Silver halide grain simulation mode (default: fast; the app develops and exports with crystal)
      --grain-scale <float>            Grain RMS multiplier (default: 1.0)
      --micro-dir <float>              Post-grain micro-DIR grain suppression in 0...1 (default: 0.0)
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

struct CLIError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Result of a single structured pass over a subcommand's arguments.
struct ParsedArgs {
    var positionals: [String] = []
    /// Flags in command-line order; `value` is nil for boolean flags.
    var flags: [(name: String, value: String?)] = []
    var wantsHelp = false

    func lastValue(of name: String) -> String? {
        flags.last(where: { $0.name == name })?.value
    }
}

let renderValueFlags: Set<String> = [
    "-o", "--output", "--stock", "--readout", "--scanner", "--lut-space", "--callier", "--enlarger-mtf", "--enlarger-flare", "--recipe", "--addons-dir", "--ev", "--decode-wb", "--highlights",
    "--wb", "--duv", "--illuminant", "--filter", "--view-wb", "--halation", "--halation-model",
    "--gauge", "--contrast", "--exhaustion", "--shutter", "--push-pull", "--grain-mode", "--grain-scale", "--micro-dir", "--seed", "--format", "--space",
    "--width", "--height", "--x", "--y", "--fov-mm", "--size"
]
let renderBoolFlags: Set<String> = ["--synthetic", "--no-dir", "--chief-ray-tilt"]

/// Splits arguments into known flags (value flags consume the next argument, which may start with `-`,
/// e.g. `--ev -1.5`) and positionals. Rejects unknown flags, missing values, and extra positionals.
func parseArgs(
    _ args: ArraySlice<String>,
    valueFlags: Set<String>,
    boolFlags: Set<String> = [],
    maxPositionals: Int = 0
) throws -> ParsedArgs {
    var parsed = ParsedArgs()
    var i = args.startIndex
    while i < args.endIndex {
        let arg = args[i]
        if arg == "-h" || arg == "--help" {
            parsed.wantsHelp = true
        } else if valueFlags.contains(arg) {
            i += 1
            guard i < args.endIndex else { throw CLIError("Missing value for \(arg)") }
            parsed.flags.append((arg, args[i]))
        } else if boolFlags.contains(arg) {
            parsed.flags.append((arg, nil))
        } else if arg.hasPrefix("-") {
            throw CLIError("Unknown flag: \(arg)")
        } else {
            guard parsed.positionals.count < maxPositionals else {
                throw CLIError("Unexpected argument: \(arg)")
            }
            parsed.positionals.append(arg)
        }
        i += 1
    }
    return parsed
}

/// Parses a finite `Float` and checks it against `requirement` (described in `rule` for the error message).
func parseFloat(_ flag: String, _ text: String, rule: String? = nil, _ requirement: (Float) -> Bool = { _ in true }) throws -> Float {
    guard let v = Float(text), v.isFinite, requirement(v) else {
        throw CLIError("Invalid \(flag) value '\(text)'" + (rule.map { " (must be \($0))" } ?? " (must be a finite number)"))
    }
    return v
}

func parsePositiveInt(_ flag: String, _ text: String) throws -> Int {
    guard let v = Int(text), v > 0 else { throw CLIError("Invalid \(flag) value '\(text)' (must be a positive integer)") }
    return v
}

func applyAddonsDir(_ parsed: ParsedArgs) {
    if let dir = parsed.lastValue(of: "--addons-dir") {
        AddonLibrary.shared.setUserAddonsRoot(URL(fileURLWithPath: dir, isDirectory: true))
    }
}

do {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let command = args.first else {
        printUsage()
        exit(0)
    }
    if command == "-h" || command == "--help" {
        printUsage()
        exit(0)
    }

    switch command {
    case "info":
        let parsed = try parseArgs(args.dropFirst(), valueFlags: [])
        if parsed.wantsHelp { printUsage(); exit(0) }
        let ctx = try MetalContext()
        let info = ctx.info
        print("GPU: \(info.name)")
        print("Unified Memory: \(info.hasUnifiedMemory)")
        print("Recommended Max Working Set: \(info.recommendedMaxWorkingSetMB) MB")
        print("Max Threadgroup Memory: \(info.maxThreadgroupMemoryBytes) bytes")
        print("Binary Archive Cache Hit: \(info.shaderCacheHit)")
        print("Cache Path: \(ctx.cacheURL.path)")

    case "stocks":
        let parsed = try parseArgs(args.dropFirst(), valueFlags: ["--addons-dir"])
        if parsed.wantsHelp { printUsage(); exit(0) }
        applyAddonsDir(parsed)
        print("Film Stocks (\(AddonLibrary.shared.loadedStocks.count)):")
        for item in AddonLibrary.shared.loadedStocks {
            let s = item.profile
            let totalN = s.grain.crystalsPerSqUm.reduce(0, +) * (s.kind == .bwNegative ? 1.0 : s.grain.resolvedChannelCrystalScale.sum())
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
        let parsed = try parseArgs(args.dropFirst(), valueFlags: renderValueFlags, boolFlags: renderBoolFlags, maxPositionals: 1)
        if parsed.wantsHelp { printUsage(); exit(0) }
        applyAddonsDir(parsed)

        let inputPath = parsed.positionals.first
        var synthetic = false
        var outputPath: String?
        var stockID = FilmStockLibrary.availableStockIDs.contains("liminal_640t")
            ? "liminal_640t"
            : (FilmStockLibrary.availableStockIDs.first ?? "liminal_640t")
        var readout: ReadoutMode = .scanner
        var ev: Float = 0.0
        var decodeMode: RawDecodeMode = .cameraWB
        var highlightMode: RawHighlightMode = .reconstruct
        var wbKelvin: Float? = nil
        var useRawAmbientWB = false
        var wbDuv: Float? = nil
        var illuminantPreset: SceneIlluminantPreset = .blackbodyDaylight
        var opticalFilter: OpticalFilter = .none
        var viewKelvin: Float? = nil
        var halation: Float = 1.0
        var halationModel: HalationModel = .fresnelFFT
        var chiefRayTilt = false
        var gauge: FilmGauge = .fullFrame35mm
        var contrast: Float = 1.0
        var enableDIR = true
        var developerExhaustion: Float = 0.0
        var shutterSeconds: Float? = nil
        var pushPullStops: Float = 0.0
        var scannerProfile: ScannerProfile = .statusM
        var lutInputSpace: CubeLUTInputSpace = .srgb
        var callierSpecularity: Float = 0.0
        var enlargerMtfSigmaMm: Float = 0.0
        var enlargerFlare: Float = 0.0
        var grainMode: GrainMode = .fast
        var grainScale: Float = 1.0
        var microDirStrength: Float = 0.0
        var seed: UInt32 = 42

        // The recipe is applied first so explicit CLI flags override it, regardless of argument order.
        if let spec = parsed.lastValue(of: "--recipe") {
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
            wbDuv = recipe.whiteBalanceDuv
            if let ip = recipe.illuminantPreset { illuminantPreset = ip }
            if let f = recipe.opticalFilter { opticalFilter = f }
            viewKelvin = recipe.viewingKelvin
            contrast = recipe.scanContrast
            halation = recipe.halationScale
            if let hm = recipe.halationModel { halationModel = hm }
            if let crt = recipe.chiefRayTilt { chiefRayTilt = crt }
            enableDIR = recipe.enableDIR
            if let exh = recipe.developerExhaustion { developerExhaustion = exh }
            shutterSeconds = recipe.shutterSeconds
            if let pp = recipe.pushPullStops { pushPullStops = pp }
            if let sp = recipe.scannerProfile { scannerProfile = sp }
            if let ls = recipe.lutInputSpace { lutInputSpace = ls }
            if let cal = recipe.callierSpecularity { callierSpecularity = cal }
            if let emtf = recipe.enlargerMtfSigmaMm { enlargerMtfSigmaMm = emtf }
            if let efl = recipe.enlargerFlare { enlargerFlare = efl }
            grainScale = recipe.grainScale
            if let mdir = recipe.microDirStrength { microDirStrength = mdir }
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

        for (flag, value) in parsed.flags {
            let v = value ?? ""
            switch flag {
            case "--synthetic":
                synthetic = true
            case "--no-dir":
                enableDIR = false
            case "--chief-ray-tilt":
                chiefRayTilt = true
            case "-o", "--output":
                outputPath = v
            case "--stock":
                stockID = v
            case "--addons-dir", "--recipe":
                break // applied above
            case "--readout":
                guard let r = ReadoutMode(rawValue: v) else {
                    throw CLIError("Invalid --readout (use scanner, print2383, print_ra4, print:<id>, lut:<id>, negative)")
                }
                readout = r
            case "--scanner":
                guard let sp = ScannerProfile(rawValue: v.lowercased()) else {
                    throw CLIError("Invalid --scanner (use status_m, apd, adx16, gaussian)")
                }
                scannerProfile = sp
            case "--lut-space":
                guard let ls = CubeLUTInputSpace(rawValue: v.lowercased()) else {
                    throw CLIError("Invalid --lut-space (use srgb, cineon_log, adx10, linear)")
                }
                lutInputSpace = ls
            case "--callier":
                callierSpecularity = try parseFloat(flag, v, rule: "0...1") { (0...1).contains($0) }
            case "--enlarger-mtf":
                enlargerMtfSigmaMm = try parseFloat(flag, v, rule: "0...0.05") { (0...0.05).contains($0) }
            case "--enlarger-flare":
                enlargerFlare = try parseFloat(flag, v, rule: "0...0.05") { (0...0.05).contains($0) }
            case "--ev":
                ev = try parseFloat(flag, v)
            case "--decode-wb":
                guard let m = RawDecodeMode(rawValue: v.lowercased()) else {
                    throw CLIError("Invalid --decode-wb (use camera, auto, ambient)")
                }
                decodeMode = m
            case "--highlights":
                guard let h = RawHighlightMode(rawValue: v.lowercased()) else {
                    throw CLIError("Invalid --highlights (use clip, unclip, blend, reconstruct, gpu-bayer)")
                }
                highlightMode = h
            case "--wb":
                if v.lowercased() == "auto" {
                    wbKelvin = nil
                    useRawAmbientWB = false
                } else if v.lowercased() == "raw" {
                    wbKelvin = nil
                    useRawAmbientWB = true
                } else {
                    useRawAmbientWB = false
                    wbKelvin = try parseFloat(flag, v, rule: "auto, raw, or 1000...25000 K") { (1000...25000).contains($0) }
                }
            case "--duv":
                wbDuv = try parseFloat(flag, v, rule: "-0.03...0.03") { abs($0) <= 0.03 }
            case "--illuminant":
                guard let ip = SceneIlluminantPreset(rawValue: v.lowercased()) else {
                    throw CLIError("Invalid --illuminant (use auto, f2, f7, f11, led_warm, led_cool, led_rgb, hps, metal_halide)")
                }
                illuminantPreset = ip
            case "--filter":
                guard let f = OpticalFilter(rawValue: v.lowercased()) else {
                    throw CLIError("Invalid --filter (use none, 85b, 85, 80a, 81ef, 82c)")
                }
                opticalFilter = f
            case "--view-wb":
                if v.lowercased() == "auto" {
                    viewKelvin = nil
                } else {
                    viewKelvin = try parseFloat(flag, v, rule: "auto or 1000...25000 K") { (1000...25000).contains($0) }
                }
            case "--halation":
                halation = try parseFloat(flag, v, rule: ">= 0") { $0 >= 0 }
            case "--halation-model":
                guard let hm = HalationModel(rawValue: v.lowercased()) else {
                    throw CLIError("Invalid --halation-model (use fresnel_fft, gaussian)")
                }
                halationModel = hm
            case "--gauge":
                guard let g = FilmGauge(rawValue: v) else { throw CLIError("Invalid --gauge (use half, 35mm, 120, 4x5)") }
                gauge = g
            case "--contrast":
                contrast = try parseFloat(flag, v, rule: "> 0") { $0 > 0 }
            case "--exhaustion":
                developerExhaustion = try parseFloat(flag, v, rule: "0...1") { (0...1).contains($0) }
            case "--shutter":
                if v.lowercased() == "auto" {
                    shutterSeconds = nil
                } else if v.contains("/") {
                    let parts = v.split(separator: "/", maxSplits: 1).map(String.init)
                    guard parts.count == 2,
                          let num = Float(parts[0]), let den = Float(parts[1]),
                          num.isFinite, den.isFinite, num > 0, den > 0 else {
                        throw CLIError("Invalid --shutter fraction '\(v)' (use auto, seconds, or 1/N)")
                    }
                    shutterSeconds = num / den
                } else {
                    shutterSeconds = try parseFloat(flag, v, rule: "> 0 and <= 86400") { $0 > 0 && $0 <= 86400 }
                }
            case "--push-pull":
                pushPullStops = try parseFloat(flag, v, rule: "-2...3") { (-2.0...3.0).contains($0) }
            case "--grain-mode":
                guard let gm = GrainMode(rawValue: v) else { throw CLIError("Invalid --grain-mode (use none, fast, crystal)") }
                grainMode = gm
            case "--grain-scale":
                grainScale = try parseFloat(flag, v, rule: ">= 0") { $0 >= 0 }
            case "--micro-dir":
                microDirStrength = try parseFloat(flag, v, rule: "0...1") { (0...1).contains($0) }
            case "--seed":
                guard let sv = UInt32(v) else { throw CLIError("Invalid --seed value '\(v)' (must be 0...\(UInt32.max))") }
                seed = sv
            case "--format":
                guard let f = ExportFormat(rawValue: v) else { throw CLIError("Invalid --format (use tiff16, tiff32, png16)") }
                format = f
            case "--space":
                guard let cs = WorkingColorSpace(rawValue: v) else { throw CLIError("Invalid --space (use srgb, p3, rec2020)") }
                colorSpace = cs
            case "--width":
                synWidth = try parsePositiveInt(flag, v)
            case "--height":
                synHeight = try parsePositiveInt(flag, v)
            case "--x":
                microX = try parseFloat(flag, v)
            case "--y":
                microY = try parseFloat(flag, v)
            case "--fov-mm":
                fovMm = try parseFloat(flag, v, rule: "> 0") { $0 > 0 }
            case "--size":
                microSize = try parsePositiveInt(flag, v)
            default:
                throw CLIError("Unknown flag: \(flag)") // unreachable: parseArgs only accepts known flags
            }
        }

        guard let outPath = outputPath else {
            printUsage()
            exit(1)
        }

        let inputImage: LinearImage
        if synthetic {
            inputImage = RawLoader.makeSyntheticChart(width: synWidth, height: synHeight, colorSpace: colorSpace)
        } else if let path = inputPath {
            inputImage = try RawLoader.load(
                url: URL(fileURLWithPath: path),
                colorSpace: colorSpace,
                decodeMode: decodeMode,
                highlightMode: highlightMode
            )
        } else {
            printUsage()
            exit(1)
        }

        if useRawAmbientWB {
            if let rawK = inputImage.metadata.asShotKelvin {
                wbKelvin = rawK
                if wbDuv == nil {
                    wbDuv = inputImage.metadata.asShotDuv.map { Spectral.tint(forDuv: $0, kelvin: rawK) }
                }
            }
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
                whiteBalanceDuv: wbDuv,
                illuminantPreset: illuminantPreset,
                opticalFilter: opticalFilter,
                viewingKelvin: viewKelvin,
                halationScale: halation,
                halationModel: halationModel,
                chiefRayTilt: chiefRayTilt,
                gauge: gauge,
                enableDIR: enableDIR,
                developerExhaustion: developerExhaustion,
                shutterSeconds: shutterSeconds,
                pushPullStops: pushPullStops,
                scannerProfile: scannerProfile,
                lutInputSpace: lutInputSpace,
                callierSpecularity: callierSpecularity,
                enlargerMtfSigmaMm: enlargerMtfSigmaMm,
                enlargerFlare: enlargerFlare,
                scanContrast: contrast,
                grainMode: .crystal,
                grainScale: grainScale,
                microDirStrength: microDirStrength,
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
                    whiteBalanceDuv: wbDuv,
                    illuminantPreset: illuminantPreset,
                    opticalFilter: opticalFilter,
                    viewingKelvin: viewKelvin,
                    halationScale: halation,
                    halationModel: halationModel,
                    chiefRayTilt: chiefRayTilt,
                    gauge: gauge,
                    enableDIR: enableDIR,
                    developerExhaustion: developerExhaustion,
                    shutterSeconds: shutterSeconds,
                    pushPullStops: pushPullStops,
                    scannerProfile: scannerProfile,
                    lutInputSpace: lutInputSpace,
                    callierSpecularity: callierSpecularity,
                    enlargerMtfSigmaMm: enlargerMtfSigmaMm,
                    enlargerFlare: enlargerFlare,
                    scanContrast: contrast,
                    grainMode: grainMode,
                    grainScale: grainScale,
                    microDirStrength: microDirStrength,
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

    case "merge":
        let parsed = try parseArgs(
            args.dropFirst(),
            valueFlags: ["-o", "--output", "--decode-wb", "--highlights", "--space"],
            boolFlags: [],
            maxPositionals: 16
        )
        if parsed.wantsHelp { printUsage(); exit(0) }
        guard parsed.positionals.count >= 2, let outPath = parsed.lastValue(of: "-o") ?? parsed.lastValue(of: "--output") else {
            throw CLIError("Usage: filmsim-cli merge <bracket1> <bracket2> [bracket3 ...] -o <output.tiff>")
        }
        var decodeMode: RawDecodeMode = .cameraWB
        var highlightMode: RawHighlightMode = .reconstruct
        var colorSpace: WorkingColorSpace = .linearDisplayP3
        for (flag, value) in parsed.flags {
            let v = value ?? ""
            switch flag {
            case "-o", "--output":
                break
            case "--decode-wb":
                guard let m = RawDecodeMode(rawValue: v.lowercased()) else {
                    throw CLIError("Invalid --decode-wb (use camera, auto, ambient)")
                }
                decodeMode = m
            case "--highlights":
                guard let h = RawHighlightMode(rawValue: v.lowercased()) else {
                    throw CLIError("Invalid --highlights (use clip, unclip, blend, reconstruct, gpu-bayer)")
                }
                highlightMode = h
            case "--space":
                guard let cs = WorkingColorSpace(rawValue: v) else {
                    throw CLIError("Invalid --space (use srgb, p3, rec2020)")
                }
                colorSpace = cs
            default:
                break
            }
        }
        let urls = parsed.positionals.map { URL(fileURLWithPath: $0) }
        let t0 = CFAbsoluteTimeGetCurrent()
        let merged = try RawLoader.mergeExposureBrackets(
            urls: urls,
            colorSpace: colorSpace,
            decodeMode: decodeMode,
            highlightMode: highlightMode
        )
        try ImageExporter.export(merged, to: URL(fileURLWithPath: outPath), format: .tiff32)
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        print(String(
            format: "Merged %d exposure brackets -> %dx%d Float32 HDR (peak %.2f) in %.1f ms -> %@",
            urls.count,
            merged.width,
            merged.height,
            merged.metadata.peakLinearValue ?? 1.0,
            ms,
            outPath
        ))

    default:
        printUsage()
        exit(1)
    }
} catch {
    fputs("Error: \(error.localizedDescription)\n", stderr)
    exit(1)
}

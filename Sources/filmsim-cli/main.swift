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
                                       (writes a 32-bit float TIFF)

    Common Options:
      -o, --output <path>              Output file path, ending in .png, .tif or .tiff (required)
      --stock <id>                     Film stock (default: liminal_640t; use `filmsim-cli stocks` or `passthrough`)
      --readout <mode>                 scanner | print2383 | print_ra4 | print:<id> | lut:<id> | negative (default: scanner;
                                       print2383 and print_ra4 need the Kodak Starter Pack)
      --scanner <status_m|apd|adx16|gaussian> Virtual scanner spectral profile (default: status_m)
      --lut-space <srgb|cineon_log|adx10|linear> Input encoding for 3D .cube LUTs (default: srgb)
      --callier <float>                B&W condenser Callier Q-factor specularity in 0...1 (default: 0.0)
      --enlarger-mtf <float>           Optical print enlarger lens MTF blur sigma in mm, 0...0.05 (default: 0.0)
      --enlarger-flare <float>         Optical print enlarger veiling flare fraction in 0...0.05 (default: 0.0)
      --recipe <id|path>               Apply a saved .latentrecipe; any option given as well overrides it
      --addons-dir <path>              Existing folder to use as user add-ons directory (default: ~/Library/Application Support/Latent/Addons)
      --ev <float>                     Camera exposure adjustment in stops, -20...20 (default: 0.0)
      --decode-wb <camera|auto|ambient> RAW decode WB mode (default: camera; ambient preserves real light color)
      --highlights <clip|unclip|blend|reconstruct|gpu-bayer> RAW highlight headroom mode (default: reconstruct)
      --wb <auto|raw|kelvin>           Scene illuminant Kelvin, e.g. 3200, 5500, raw, auto (default: auto;
                                       raw takes the photo's as-shot light and can't be used with --decode-wb ambient)
      --duv <float>                    Tint of the --wb light as a CIE 1960 Δuv offset in -0.03...0.03 (+ green, - magenta)
      --illuminant <auto|f2|f7|f11|led_warm|led_cool|led_rgb|hps|metal_halide>
                                       Measured CIE 15 scene illuminant SPD preset, instead of --wb and --duv (default: auto)
      --filter <none|85b|85|80a|81ef|82c> Physical on-lens color-conversion filter (default: none)
      --view-wb <auto|kelvin>          Optical print viewing illuminant Kelvin, e.g. 5000, 6500, auto (default: auto)
      --halation <float>               Halation strength multiplier (default: 1.0)
      --halation-model <fresnel_fft|gaussian> Physical halation PSF model (default: fresnel_fft)
      --chief-ray-tilt, --no-chief-ray-tilt
                                       Move the weak mirror reflection of lights outward by the EXIF field angle (default: off)
      --gauge <half|35mm|120|4x5>      Physical film format for optics/grain scaling (default: 35mm)
      --contrast <float>               Scanner contrast multiplier (default: 1.0)
      --dir, --no-dir                  Turn DIR interlayer couplers on or off (default: on)
      --exhaustion <float>             Macro developer exhaustion / stand-dev compensation in 0...1 (default: 0.0)
      --shutter <auto|sec|1/N>         Exposure time for reciprocity failure, up to 86400 s (default: auto from RAW EXIF)
      --push-pull <stops>              Push/pull development in stops, -2.0...3.0 (default: 0.0)
      --grain-mode <none|fast|crystal> Silver halide grain simulation mode (default: fast; the app develops and exports with crystal;
                                       not for microscope, which always uses crystal)
      --grain-scale <float>            Grain RMS multiplier (default: 1.0)
      --micro-dir <float>              Post-grain micro-DIR grain suppression in 0...1 (default: 0.0)
      --seed <uint32>                  Deterministic crystal hash seed (default: 42)
      --format <tiff16|tiff32|png16>   Output file format (default: from the ending of the output file, tiff16 or png16)
      --space <srgb|p3|rec2020>        Linear working color space (default: p3)
      --width <int>                    Width of the --synthetic chart, up to 16384 (default: 1200)
      --height <int>                   Height of the --synthetic chart, up to 16384 (default: 800)

    Microscope Options (`filmsim-cli microscope`):
      --x <float>                      Normalized horizontal center in [0..1] (default: 0.5)
      --y <float>                      Normalized vertical center in [0..1] (default: 0.5)
      --fov-mm <float>                 Film patch size in mm, from 0.05 to the short side of the picture on film (default: 0.4)
      --size <int>                     Output square image dimension in px, up to 16384 (default: 1024)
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
let renderBoolFlags: Set<String> = ["--synthetic", "--dir", "--no-dir", "--chief-ray-tilt", "--no-chief-ray-tilt"]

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

/// Parses a picture side in pixels. 16384 is the largest texture Metal can make.
func parsePixels(_ flag: String, _ text: String) throws -> Int {
    guard let v = Int(text), (1...16384).contains(v) else { throw CLIError("Invalid \(flag) value '\(text)' (must be 1...16384)") }
    return v
}

let seeHelp = "See `filmsim-cli --help`."

func warn(_ message: String) {
    fputs("Warning: \(message)\n", stderr)
}

/// Whether `path` is a folder; nil if nothing is there.
func isFolder(_ path: String) -> Bool? {
    var folder: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &folder) ? folder.boolValue : nil
}

func applyAddonsDir(_ parsed: ParsedArgs) throws {
    if let dir = parsed.lastValue(of: "--addons-dir") {
        switch isFolder(dir) {
        case nil: throw CLIError("No such --addons-dir folder: \(dir)")
        case false?: throw CLIError("--addons-dir is a file, not a folder: \(dir)")
        case true?: AddonLibrary.shared.setUserAddonsRoot(URL(fileURLWithPath: dir, isDirectory: true))
        }
    }
}

/// Checks the output path before any work is done, and returns its ending in lower case.
func checkOutput(_ path: String, endings: [String], rule: String) throws -> String {
    let ending = (path as NSString).pathExtension.lowercased()
    guard endings.contains(ending) else { throw CLIError("Output file must end in \(rule): \(path)") }
    if isFolder(path) == true { throw CLIError("Output is a folder: \(path)") }
    return ending
}

/// An original must never be replaced by its own render, however the two paths are written.
func checkOutput(_ output: String, isNotInput input: String) throws {
    func file(_ path: String) -> NSObjectProtocol? {
        try? URL(fileURLWithPath: path).resolvingSymlinksInPath().resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
    }
    if let a = file(output), let b = file(input), a.isEqual(b) { throw CLIError("The output would replace the input file: \(output)") }
}

func checkInput(_ path: String) throws {
    guard let folder = isFolder(path) else { throw CLIError("No such input file: \(path)") }
    if folder { throw CLIError("Input is a folder, not a picture: \(path)") }
    guard FileManager.default.isReadableFile(atPath: path) else { throw CLIError("No permission to read input file: \(path)") }
}

func loadPicture(
    _ path: String,
    colorSpace: WorkingColorSpace,
    decodeMode: RawDecodeMode,
    highlightMode: RawHighlightMode
) throws -> LinearImage {
    do {
        return try RawLoader.load(
            url: URL(fileURLWithPath: path),
            colorSpace: colorSpace,
            decodeMode: decodeMode,
            highlightMode: highlightMode
        )
    } catch {
        throw CLIError("Not a picture filmsim-cli can read: \(path) (\(error.localizedDescription))")
    }
}

/// Pads to `width` characters. `%-16s` counts bytes and garbles anything but ASCII.
func padded(_ text: String, _ width: Int) -> String {
    text + String(repeating: " ", count: max(0, width - text.count))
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
        try applyAddonsDir(parsed)
        print("Film Stocks (\(AddonLibrary.shared.loadedStocks.count)):")
        let profiles = AddonLibrary.shared.loadedStocks.map(\.profile)
        let idWidth = profiles.map(\.id.count).max() ?? 0
        let nameWidth = profiles.map(\.name.count).max() ?? 0
        for item in AddonLibrary.shared.loadedStocks {
            let s = item.profile
            let totalN = s.grain.crystalsPerSqUm.reduce(0, +) * (s.kind == .bwNegative ? 1.0 : s.grain.resolvedChannelCrystalScale.sum())
            let billions35 = Double(totalN) * 8.64e8 / 1e9
            let tag = item.source.isUser ? "[user]" : "[built-in]"
            print(String(
                format: "  %@ %@ ISO %-4d %4dK  RMS48=%-4.1f  %.1fB/35mm  %@",
                padded(s.id, max(16, idWidth)),
                padded(s.name, max(34, nameWidth)),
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
        try applyAddonsDir(parsed)

        let inputPath = parsed.positionals.first
        let given = Set(parsed.flags.map(\.name))
        let synthetic = given.contains("--synthetic")
        if let inputPath, synthetic {
            throw CLIError("Give either an input file or --synthetic, not both: \(inputPath)")
        }
        for flag in ["--width", "--height"] where given.contains(flag) && !synthetic {
            throw CLIError("\(flag) only works with --synthetic")
        }
        for flag in ["--x", "--y", "--fov-mm", "--size"] where given.contains(flag) && !isMicroscope {
            throw CLIError("\(flag) only works with the microscope command, not with render")
        }
        if isMicroscope && given.contains("--grain-mode") {
            throw CLIError("--grain-mode does not work with the microscope command, which always uses crystal")
        }

        var outputPath: String?
        var decodeMode: RawDecodeMode = .cameraWB
        var highlightMode: RawHighlightMode = .reconstruct
        var options = RenderOptions(
            stockID: FilmStockLibrary.availableStockIDs.contains("liminal_640t")
                ? "liminal_640t"
                : (FilmStockLibrary.availableStockIDs.first ?? "liminal_640t"),
            grainMode: .fast
        )

        // The recipe is applied first so explicit CLI flags override it, regardless of argument order.
        if let spec = parsed.lastValue(of: "--recipe") {
            let recipe: DarkroomRecipe
            if FileManager.default.fileExists(atPath: spec) {
                do {
                    let data = try Data(contentsOf: URL(fileURLWithPath: spec))
                    recipe = try JSONDecoder().decode(DarkroomRecipe.self, from: data)
                    try recipe.validate()
                } catch {
                    throw CLIError("Not a recipe filmsim-cli can use: \(spec) (\(error.localizedDescription))")
                }
            } else {
                recipe = try AddonLibrary.shared.recipe(id: spec)
            }
            options = recipe.renderOptions(grainMode: .fast)
        }
        // A recipe's tint belongs to a temperature in kelvin, so it doesn't count with `--wb auto` or `raw`.
        let recipeDuv = options.whiteBalanceDuv
        var explicitDuv: Float? = nil
        var useRawAmbientWB = false
        var requestedFormat: ExportFormat?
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
            case "--dir", "--no-dir":
                options.enableDIR = flag == "--dir"
            case "--chief-ray-tilt", "--no-chief-ray-tilt":
                options.chiefRayTilt = flag == "--chief-ray-tilt"
            case "-o", "--output":
                outputPath = v
            case "--stock":
                options.stockID = v
            case "--synthetic", "--addons-dir", "--recipe":
                break // applied above
            case "--readout":
                guard let r = ReadoutMode(rawValue: v) else {
                    throw CLIError("Invalid --readout (use scanner, print2383, print_ra4, print:<id>, lut:<id>, negative)")
                }
                options.readout = r
            case "--scanner":
                guard let sp = ScannerProfile(rawValue: v.lowercased()) else {
                    throw CLIError("Invalid --scanner (use status_m, apd, adx16, gaussian)")
                }
                options.scannerProfile = sp
            case "--lut-space":
                guard let ls = CubeLUTInputSpace(rawValue: v.lowercased()) else {
                    throw CLIError("Invalid --lut-space (use srgb, cineon_log, adx10, linear)")
                }
                options.lutInputSpace = ls
            case "--callier":
                options.callierSpecularity = try parseFloat(flag, v, rule: "0...1") { (0...1).contains($0) }
            case "--enlarger-mtf":
                options.enlargerMtfSigmaMm = try parseFloat(flag, v, rule: "0...0.05") { (0...0.05).contains($0) }
            case "--enlarger-flare":
                options.enlargerFlare = try parseFloat(flag, v, rule: "0...0.05") { (0...0.05).contains($0) }
            case "--ev":
                options.exposureEV = try parseFloat(flag, v, rule: "-20...20") { abs($0) <= 20 }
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
                useRawAmbientWB = v.lowercased() == "raw"
                if v.lowercased() == "auto" || useRawAmbientWB {
                    options.whiteBalanceKelvin = nil
                    options.whiteBalanceDuv = nil
                } else {
                    options.whiteBalanceDuv = recipeDuv
                    options.whiteBalanceKelvin = try parseFloat(flag, v, rule: "auto, raw, or 1000...25000 K") { (1000...25000).contains($0) }
                }
            case "--duv":
                explicitDuv = try parseFloat(flag, v, rule: "-0.03...0.03") { abs($0) <= 0.03 }
            case "--illuminant":
                guard let ip = SceneIlluminantPreset(rawValue: v.lowercased()) else {
                    throw CLIError("Invalid --illuminant (use auto, f2, f7, f11, led_warm, led_cool, led_rgb, hps, metal_halide)")
                }
                options.illuminantPreset = ip
            case "--filter":
                guard let f = OpticalFilter(rawValue: v.lowercased()) else {
                    throw CLIError("Invalid --filter (use none, 85b, 85, 80a, 81ef, 82c)")
                }
                options.opticalFilter = f
            case "--view-wb":
                if v.lowercased() == "auto" {
                    options.viewingKelvin = nil
                } else {
                    options.viewingKelvin = try parseFloat(flag, v, rule: "auto or 1000...25000 K") { (1000...25000).contains($0) }
                }
            case "--halation":
                options.halationScale = try parseFloat(flag, v, rule: ">= 0") { $0 >= 0 }
            case "--halation-model":
                guard let hm = HalationModel(rawValue: v.lowercased()) else {
                    throw CLIError("Invalid --halation-model (use fresnel_fft, gaussian)")
                }
                options.halationModel = hm
            case "--gauge":
                guard let g = FilmGauge(rawValue: v) else { throw CLIError("Invalid --gauge (use half, 35mm, 120, 4x5)") }
                options.gauge = g
            case "--contrast":
                options.scanContrast = try parseFloat(flag, v, rule: "> 0") { $0 > 0 }
            case "--exhaustion":
                options.developerExhaustion = try parseFloat(flag, v, rule: "0...1") { (0...1).contains($0) }
            case "--shutter":
                if v.lowercased() == "auto" {
                    options.shutterSeconds = nil
                } else if v.contains("/") {
                    let parts = v.split(separator: "/", maxSplits: 1).map(String.init)
                    guard parts.count == 2,
                          let num = Float(parts[0]), let den = Float(parts[1]),
                          num.isFinite, den.isFinite, num > 0, den > 0,
                          num / den > 0, num / den <= 86400 else {
                        throw CLIError("Invalid --shutter fraction '\(v)' (use auto, seconds, or 1/N; must be > 0 and <= 86400 s)")
                    }
                    options.shutterSeconds = num / den
                } else {
                    options.shutterSeconds = try parseFloat(flag, v, rule: "> 0 and <= 86400") { $0 > 0 && $0 <= 86400 }
                }
            case "--push-pull":
                options.pushPullStops = try parseFloat(flag, v, rule: "-2...3") { (-2.0...3.0).contains($0) }
            case "--grain-mode":
                guard let gm = GrainMode(rawValue: v) else { throw CLIError("Invalid --grain-mode (use none, fast, crystal)") }
                options.grainMode = gm
            case "--grain-scale":
                options.grainScale = try parseFloat(flag, v, rule: ">= 0") { $0 >= 0 }
            case "--micro-dir":
                options.microDirStrength = try parseFloat(flag, v, rule: "0...1") { (0...1).contains($0) }
            case "--seed":
                guard let sv = UInt32(v) else { throw CLIError("Invalid --seed value '\(v)' (must be 0...\(UInt32.max))") }
                options.seed = sv
            case "--format":
                guard let f = ExportFormat(rawValue: v), f != .jpeg else { throw CLIError("Invalid --format (use tiff16, tiff32, png16)") }
                requestedFormat = f
            case "--space":
                guard let cs = WorkingColorSpace(rawValue: v) else { throw CLIError("Invalid --space (use srgb, p3, rec2020)") }
                colorSpace = cs
            case "--width":
                synWidth = try parsePixels(flag, v)
            case "--height":
                synHeight = try parsePixels(flag, v)
            case "--x":
                microX = try parseFloat(flag, v, rule: "0...1") { (0...1).contains($0) }
            case "--y":
                microY = try parseFloat(flag, v, rule: "0...1") { (0...1).contains($0) }
            case "--fov-mm":
                fovMm = try parseFloat(flag, v, rule: "0.05 mm or more") { $0 >= 0.05 }
            case "--size":
                microSize = try parsePixels(flag, v)
            default:
                throw CLIError("Unknown flag: \(flag)") // unreachable: parseArgs only accepts known flags
            }
        }

        // A lamp preset replaces the temperature and tint, so the two can't be combined. A preset from the recipe gives way.
        if given.contains("--illuminant"), options.illuminantPreset != .blackbodyDaylight {
            let lamp = "--illuminant \(options.illuminantPreset.rawValue)"
            if let wb = parsed.lastValue(of: "--wb"), wb.lowercased() != "auto" { throw CLIError("--wb \(wb) cannot be used with \(lamp)") }
            if given.contains("--duv") { throw CLIError("--duv cannot be used with \(lamp)") }
        } else if given.contains("--wb") || given.contains("--duv") {
            options.illuminantPreset = .blackbodyDaylight
        }
        if useRawAmbientWB && decodeMode == .physicalAmbient {
            throw CLIError("--wb raw cannot be used with --decode-wb ambient, which already keeps the light of the scene")
        }

        guard let outPath = outputPath else { throw CLIError("Missing output file (-o <path>). \(seeHelp)") }
        let isPNG = try checkOutput(outPath, endings: ["png", "tif", "tiff"], rule: ".png, .tif or .tiff") == "png"
        let format = requestedFormat ?? (isPNG ? .png16 : .tiff16)
        guard (format == .png16) == isPNG else {
            throw CLIError("--format \(format.rawValue) does not match the ending of the output file: \(outPath)")
        }

        let inputImage: LinearImage
        if synthetic {
            inputImage = RawLoader.makeSyntheticChart(width: synWidth, height: synHeight, colorSpace: colorSpace)
        } else if let path = inputPath {
            try checkInput(path)
            try checkOutput(outPath, isNotInput: path)
            inputImage = try loadPicture(path, colorSpace: colorSpace, decodeMode: decodeMode, highlightMode: highlightMode)
        } else {
            throw CLIError("Missing input file (or --synthetic). \(seeHelp)")
        }

        if useRawAmbientWB {
            if let rawK = inputImage.metadata.asShotKelvin {
                options.whiteBalanceKelvin = rawK
                options.whiteBalanceDuv = inputImage.metadata.asShotDuv.map { Spectral.tint(forDuv: $0, kelvin: rawK) }
            } else {
                warn("--wb raw does the same as --wb auto here: the picture has no as-shot white balance")
            }
        }
        if let explicitDuv { options.whiteBalanceDuv = explicitDuv }

        if isMicroscope {
            let (w, h) = (Float(inputImage.width), Float(inputImage.height))
            let shortSideMm = options.gauge.longEdgeMm * min(w, h) / max(w, h)
            guard fovMm <= shortSideMm else {
                throw CLIError(String(
                    format: "Invalid --fov-mm value '%g' (the short side of the picture on %@ film is %.4g mm)", fovMm, options.gauge.rawValue, shortSideMm
                ))
            }
        }

        let ctx = try MetalContext()
        let pipeline = try FilmPipeline(context: ctx)

        let outputImage: LinearImage
        let metrics: RenderMetrics
        if isMicroscope {
            options.grainMode = .crystal
            (outputImage, metrics) = try pipeline.renderMicroscope(
                inputImage,
                options: options,
                centerNormX: microX,
                centerNormY: microY,
                fovMm: fovMm,
                outputSize: microSize
            )
            try ImageExporter.export(outputImage, to: URL(fileURLWithPath: outPath), format: format)
            print(String(
                format: "Microscope %dx%d (%.4g mm FOV @ %.4g um/px, %@ crystals) [stock=%@, readout=%@] in %.2f ms GPU (grain %.2f ms) -> %@",
                metrics.width,
                metrics.height,
                fovMm,
                (fovMm * 1000.0) / Float(microSize),
                formatCrystalCount(metrics.simulatedCrystals),
                options.stockID,
                options.readout.rawValue,
                metrics.gpuMilliseconds,
                metrics.grainMilliseconds,
                outPath
            ))
        } else {
            if options.stockID == "passthrough" {
                (outputImage, metrics) = try pipeline.render(inputImage, exposureEV: options.exposureEV)
            } else {
                (outputImage, metrics) = try pipeline.render(inputImage, options: options)
            }
            try ImageExporter.export(outputImage, to: URL(fileURLWithPath: outPath), format: format)
            let steps = options.stockID == "passthrough"
                ? "exposure only: no film, readout or grain"
                : "readout=\(options.readout.rawValue), grain=\(options.grainMode.rawValue) (\(formatCrystalCount(metrics.simulatedCrystals)) crystals, \(metrics.commandBufferCount) bufs)"
            print(String(
                format: "Rendered %dx%d [stock=%@, %@] in %.2f ms GPU (grain %.2f ms) / %.2f ms total -> %@",
                metrics.width,
                metrics.height,
                options.stockID,
                steps,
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
        guard let outPath = parsed.lastValue(of: "-o") ?? parsed.lastValue(of: "--output") else {
            throw CLIError("Missing output file (-o <path>). \(seeHelp)")
        }
        guard parsed.positionals.count >= 2 else { throw CLIError("merge needs at least 2 input files. \(seeHelp)") }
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
        _ = try checkOutput(outPath, endings: ["tif", "tiff"], rule: ".tif or .tiff, because merge writes a 32-bit float TIFF")
        for path in parsed.positionals {
            try checkInput(path)
            try checkOutput(outPath, isNotInput: path)
        }
        let urls = parsed.positionals.map { URL(fileURLWithPath: $0) }
        let t0 = CFAbsoluteTimeGetCurrent()
        let merged: LinearImage
        do {
            merged = try RawLoader.mergeExposureBrackets(
                urls: urls,
                colorSpace: colorSpace,
                decodeMode: decodeMode,
                highlightMode: highlightMode
            )
        } catch {
            // The error doesn't say which file it is about. If one can't be read on its own, name it.
            for path in parsed.positionals {
                _ = try loadPicture(path, colorSpace: colorSpace, decodeMode: decodeMode, highlightMode: highlightMode)
            }
            throw error
        }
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
        throw CLIError("Unknown command '\(command)'. \(seeHelp)")
    }
} catch {
    fputs("Error: \(error.localizedDescription)\n", stderr)
    exit(1)
}

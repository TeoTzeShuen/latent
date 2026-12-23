import Foundation
import ImageIO
import Testing
@testable import FilmSimCore

// Runs the built `filmsim-cli` as a process, the way a user or a script does.

// MARK: - Helpers

private final class BundleToken {}

private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let kodakPack = repo.appendingPathComponent("Packs/KodakStarterPack")
/// Not in git. Tests that need it are skipped without it.
private let rawSample = repo.appendingPathComponent("samples/sampleiPhone.dng")

/// Home folder of the tool while it is tested, so that it sees neither the user's add-ons nor their shader cache. Kept between
/// runs for its compiled shaders.
private let home = FileManager.default.temporaryDirectory.appendingPathComponent("latent-cli-test-home", isDirectory: true)

private struct Run {
    let status: Int32
    let out: String
    let err: String
}

/// A folder of its own for each test. The tool runs in it, so tests can use plain file names.
private struct Scratch: ~Copyable {
    let dir: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("latent-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("no-addons"), withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    func url(_ name: String) -> URL { dir.appendingPathComponent(name) }

    /// Names in the folder, to see whether a run left anything behind.
    func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() }

    /// `addons` is a path for `--addons-dir`; nil leaves the option out.
    func run(_ args: [String], addons: String? = "no-addons") throws -> Run {
        let logs = FileManager.default.temporaryDirectory.appendingPathComponent("latent-cli-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: logs) }
        // Files instead of pipes: a full pipe would block the tool.
        let (out, err) = (logs.appendingPathComponent("out"), logs.appendingPathComponent("err"))
        for log in [out, err] { try Data().write(to: log) }

        let process = Process()
        // Next to the test bundle, so a copy of the package tests its own build.
        process.executableURL = Bundle(for: BundleToken.self).bundleURL.deletingLastPathComponent().appendingPathComponent("filmsim-cli")
        process.arguments = args + (addons.map { ["--addons-dir", $0] } ?? [])
        process.currentDirectoryURL = dir
        process.environment = ProcessInfo.processInfo.environment.merging([
            "CFFIXED_USER_HOME": home.path, "LATENT_ADDONS_DIR": home.appendingPathComponent("no-addons").path
        ]) { $1 }
        process.standardOutput = try FileHandle(forWritingTo: out)
        process.standardError = try FileHandle(forWritingTo: err)
        try process.run()
        process.waitUntilExit()
        return Run(status: process.terminationStatus, out: try String(contentsOf: out, encoding: .utf8), err: try String(contentsOf: err, encoding: .utf8))
    }

    /// Runs the tool and expects it to succeed without a word on stderr.
    @discardableResult
    func succeed(_ args: [String], addons: String? = "no-addons", sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
        let run = try run(args, addons: addons)
        #expect(run.status == 0, sourceLocation: sourceLocation)
        #expect(run.err == "", sourceLocation: sourceLocation)
        return run.out
    }

    /// The bytes the library writes for `image`.
    func exported(_ image: LinearImage, _ format: ExportFormat = .tiff16) throws -> Data {
        let url = url("library-\(UUID().uuidString)")
        try ImageExporter.export(image, to: url, format: format)
        return try Data(contentsOf: url)
    }

    func data(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }

    func write(_ recipe: DarkroomRecipe, to name: String) throws {
        let url = url(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(recipe).write(to: url)
    }
}

private func makePipeline(addons: URL = home.appendingPathComponent("no-addons")) throws -> FilmPipeline {
    let shaders = FileManager.default.temporaryDirectory.appendingPathComponent("latent-test-shaders", isDirectory: true)
    return try FilmPipeline(context: MetalContext(cacheDirectory: shaders), addons: AddonLibrary(userAddonsRoot: addons))
}

private let chart = ["--synthetic", "--width", "300", "--height", "200"]
private let chartImage = RawLoader.makeSyntheticChart(width: 300, height: 200)
private let noGrain = ["--grain-mode", "none"]

private func meanLevel(of url: URL) throws -> Float {
    let image = try RawLoader.load(url: url)
    let colours = image.pixels.indices.filter { $0 % 4 != 3 }
    return colours.reduce(0) { $0 + image.pixels[$1] } / Float(colours.count)
}

// MARK: - Commands

@Test func helpIsPrintedOnlyWhenAskedFor() throws {
    let scratch = try Scratch()
    for args in [[], ["--help"], ["-h"], ["render", "--help"], ["merge", "-h"]] {
        #expect(try scratch.succeed(args, addons: nil).hasPrefix("Usage:"))
    }
}

@Test func infoDescribesTheGPU() throws {
    let scratch = try Scratch()
    let out = try scratch.succeed(["info"], addons: nil)
    #expect(out.hasPrefix("GPU: "))
    #expect(out.contains("Cache Path: \(home.path)"), "The tests must not touch the user's own cache")
}

@Test func stocksListsTheAddons() throws {
    let scratch = try Scratch()
    #expect(try scratch.succeed(["stocks"]).hasPrefix("Film Stocks (1):\n  liminal_640t "))
    let out = try scratch.succeed(["stocks"], addons: kodakPack.path)
    for name in ["Film Stocks (5):", "vision3_500t", "Print Papers (2):", "print:kodak_2383", "[user]"] { #expect(out.contains(name)) }
}

@Test func stocksPrintsNamesInAnyLanguageAligned() throws {
    let scratch = try Scratch()
    var stock = try makePipeline().addons.loadedStocks[0].profile
    (stock.id, stock.name) = ("été", "Señal Größe Ångström")
    try FileManager.default.createDirectory(at: scratch.url("addons/Stocks"), withIntermediateDirectories: true)
    try JSONEncoder().encode(stock).write(to: scratch.url("addons/Stocks/a.latentstock"))

    let lines = try scratch.succeed(["stocks"], addons: "addons").split(separator: "\n")
    #expect(lines.count == 3)
    #expect(lines[2].hasPrefix("  été              Señal Größe Ångström "))
    let columns = lines[1...].map { line in line.range(of: " ISO ").map { line.distance(from: line.startIndex, to: $0.lowerBound) } }
    #expect(columns[0] != nil && columns[0] == columns[1])
}

@Test func mergeWritesTheSameAsTheLibrary() throws {
    let scratch = try Scratch()
    let names = ["dark.tiff", "normal.tiff", "bright.tif"]
    for (name, gain) in zip(names, [Float(0.25), 1, 4]) {
        var image = chartImage
        for i in image.pixels.indices where i % 4 != 3 { image.pixels[i] *= gain }
        try ImageExporter.export(image, to: scratch.url(name), format: .tiff32)
    }
    #expect(try scratch.succeed(["merge"] + names + ["-o", "merged.tif"], addons: nil).hasPrefix("Merged 3 exposure brackets -> 300x200 Float32"))
    let merged = try RawLoader.mergeExposureBrackets(urls: names.map { scratch.url($0) }, highlightMode: .reconstruct)
    #expect(try scratch.data("merged.tif") == scratch.exported(merged, .tiff32))
}

// MARK: - Output files

@Test(arguments: [
    ("a.png", nil, "public.png", 16), ("a.tif", nil, "public.tiff", 16), ("a.TIFF", nil, "public.tiff", 16),
    ("a.PNG", "png16", "public.png", 16), ("a.tiff", "tiff16", "public.tiff", 16), ("a.tif", "tiff32", "public.tiff", 32)
] as [(String, String?, String, Int)])
func theEndingDecidesTheFileType(name: String, format: String?, type: String, depth: Int) throws {
    let scratch = try Scratch()
    try scratch.succeed(["render"] + chart + noGrain + ["-o", name] + (format.map { ["--format", $0] } ?? []))
    let source = try #require(CGImageSourceCreateWithURL(scratch.url(name) as CFURL, nil))
    #expect(CGImageSourceGetType(source) as String? == type)
    let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    #expect(properties[kCGImagePropertyPixelWidth] as? Int == 300)
    #expect(properties[kCGImagePropertyPixelHeight] as? Int == 200)
    #expect(properties[kCGImagePropertyDepth] as? Int == depth)
}

// MARK: - The same picture as the library

private struct OptionCase: CustomTestStringConvertible, Sendable {
    let args: [String]
    let change: @Sendable (inout RenderOptions) -> Void
    init(_ args: String, _ change: @escaping @Sendable (inout RenderOptions) -> Void) {
        self.args = args.split(separator: " ").map(String.init)
        self.change = change
    }
    var testDescription: String { args.joined(separator: " ") }
}

/// Each case has to change the picture, so an option that does nothing is found as well as one that does the wrong thing.
@Test(arguments: [
    OptionCase("--ev 0.7 --contrast 1.2 --filter 85b") { ($0.exposureEV, $0.scanContrast, $0.opticalFilter) = (0.7, 1.2, .wratten85B) },
    OptionCase("--wb 5000 --duv 0.01") { ($0.whiteBalanceKelvin, $0.whiteBalanceDuv) = (5000, 0.01) },
    OptionCase("--wb auto --duv -0.02") { $0.whiteBalanceDuv = -0.02 },
    OptionCase("--illuminant f11 --wb auto") { $0.illuminantPreset = .cieF11 },
    OptionCase("--dir --no-dir") { $0.enableDIR = false },
    OptionCase("--shutter 60/2") { $0.shutterSeconds = 30 },
    OptionCase("--shutter 45 --push-pull 1 --exhaustion 0.5") { ($0.shutterSeconds, $0.pushPullStops, $0.developerExhaustion) = (45, 1, 0.5) },
    OptionCase("--halation 3 --halation-model gaussian --gauge half --scanner apd") {
        ($0.halationScale, $0.halationModel, $0.gauge, $0.scannerProfile) = (3, .gaussianMultiBounce, .halfFrame, .smpteAPD)
    },
    OptionCase("--stock vision3_500t --readout print2383 --view-wb 4000 --enlarger-mtf 0.04 --enlarger-flare 0.03") {
        ($0.stockID, $0.readout, $0.viewingKelvin, $0.enlargerMtfSigmaMm, $0.enlargerFlare) = ("vision3_500t", .print2383, 4000, 0.04, 0.03)
    },
    OptionCase("--stock trix_400 --callier 0.8 --readout negative") { ($0.stockID, $0.callierSpecularity, $0.readout) = ("trix_400", 0.8, .negative) },
    OptionCase("--grain-mode fast --grain-scale 1.5 --seed 7") { ($0.grainMode, $0.grainScale, $0.seed) = (.fast, 1.5, 7) },
    OptionCase("--grain-mode crystal --micro-dir 0.6 --gauge half") { ($0.grainMode, $0.microDirStrength, $0.gauge) = (.crystal, 0.6, .halfFrame) }
])
private func renderMatchesTheLibrary(_ option: OptionCase) throws {
    let scratch = try Scratch()
    let pipeline = try makePipeline(addons: kodakPack)
    let plain = RenderOptions(grainMode: .none)
    var options = plain
    option.change(&options)
    try scratch.succeed(["render"] + chart + noGrain + option.args + ["-o", "tool.tiff"], addons: kodakPack.path)
    let tool = try scratch.data("tool.tiff")
    #expect(try tool == scratch.exported(pipeline.render(chartImage, options: options).image))
    #expect(try tool != scratch.exported(pipeline.render(chartImage, options: plain).image), "The option changes nothing")
}

@Test func theDefaultsAndTheOtherSpacesMatchTheLibrary() throws {
    let scratch = try Scratch()
    let pipeline = try makePipeline()
    try scratch.succeed(["render"] + chart + ["-o", "default.tiff"])
    #expect(try scratch.data("default.tiff") == scratch.exported(pipeline.render(chartImage, options: RenderOptions(grainMode: .fast)).image))
    for space in [WorkingColorSpace.linearSRGB, .linearRec2020] {
        try scratch.succeed(["render"] + chart + noGrain + ["--space", space.rawValue, "-o", "\(space).png"])
        let image = RawLoader.makeSyntheticChart(width: 300, height: 200, colorSpace: space)
        #expect(try scratch.data("\(space).png") == scratch.exported(pipeline.render(image, options: RenderOptions(grainMode: .none)).image, .png16))
    }
}

@Test func evBrightensThePicture() throws {
    let scratch = try Scratch()
    let levels = try ["-1", "0", "1"].map { ev in
        try scratch.succeed(["render"] + chart + noGrain + ["--ev", ev, "-o", "ev\(ev).tiff"])
        return try meanLevel(of: scratch.url("ev\(ev).tiff"))
    }
    #expect(levels[1] > levels[0] * 1.2)
    #expect(levels[2] > levels[1] * 1.2)
}

@Test func passthroughSaysThatOnlyTheExposureRan() throws {
    let scratch = try Scratch()
    let out = try scratch.succeed(["render"] + chart + ["--stock", "passthrough", "--readout", "negative", "--ev", "0.5", "-o", "raw.tiff"])
    #expect(out.contains("[stock=passthrough, exposure only: no film, readout or grain]"))
    #expect(!out.contains("negative") && !out.contains("fast"))
    #expect(try scratch.data("raw.tiff") == scratch.exported(makePipeline().render(chartImage, exposureEV: 0.5).image))
}

@Test func theMicroscopeMatchesTheLibraryAndPrintsTheRealSize() throws {
    let scratch = try Scratch()
    let args = ["microscope"] + chart + ["--x", "0.3", "--y", "0.6", "--size", "64", "-o", "micro.png"]
    let out = try scratch.succeed(args + ["--fov-mm", "0.05"])
    #expect(out.hasPrefix("Microscope 64x64 (0.05 mm FOV @ 0.7812 um/px, "))
    let patch = try makePipeline().renderMicroscope(
        chartImage, options: RenderOptions(grainMode: .crystal), centerNormX: 0.3, centerNormY: 0.6, fovMm: 0.05, outputSize: 64
    ).image
    #expect(try scratch.data("micro.png") == scratch.exported(patch, .png16))
    // The short side of a 3:2 picture is 24 mm on 35mm film and 80 mm on 4x5.
    #expect(try scratch.succeed(args + ["--fov-mm", "24"]).contains("(24 mm FOV @ 375 um/px"))
    #expect(try scratch.succeed(args + ["--fov-mm", "80", "--gauge", "4x5"]).contains("(80 mm FOV @ 1250 um/px"))
}

// MARK: - Recipes

@Test func optionsOverrideTheRecipe() throws {
    let scratch = try Scratch()
    let recipe = DarkroomRecipe(
        id: "lamp", name: "Lamp", stockID: "liminal_640t", exposureEV: 1, whiteBalanceKelvin: 4500, whiteBalanceDuv: 0.01,
        illuminantPreset: .cieF11, scanContrast: 1.3, enableDIR: false
    )
    try scratch.write(recipe, to: "lamp.latentrecipe")
    try scratch.write(recipe, to: "addons/Recipes/lamp.latentrecipe")
    let pipeline = try makePipeline()

    func check(_ args: [String], addons: String = "no-addons", _ change: (inout RenderOptions) -> Void = { _ in }) throws {
        var options = recipe.renderOptions(grainMode: .none)
        change(&options)
        try scratch.succeed(["render"] + chart + noGrain + args + ["-o", "recipe.tiff"], addons: addons)
        let expected = try scratch.exported(pipeline.render(chartImage, options: options).image)
        #expect(try scratch.data("recipe.tiff") == expected, "\(args)")
    }
    let file = ["--recipe", "lamp.latentrecipe"]
    try check(file)
    try check(["--recipe", "lamp"], addons: "addons")
    try check(["--ev", "-0.5", "--dir"] + file) { ($0.exposureEV, $0.enableDIR) = (-0.5, true) }
    // The recipe's lamp gives way to a light set by hand. Its tint stays with a temperature, as without a lamp.
    try check(file + ["--wb", "3000"]) { ($0.illuminantPreset, $0.whiteBalanceKelvin) = (.blackbodyDaylight, 3000) }
    try check(file + ["--duv", "-0.01"]) { ($0.illuminantPreset, $0.whiteBalanceDuv) = (.blackbodyDaylight, -0.01) }
    try check(file + ["--wb", "auto"]) { ($0.illuminantPreset, $0.whiteBalanceKelvin, $0.whiteBalanceDuv) = (.blackbodyDaylight, nil, nil) }
    try check(file + ["--illuminant", "hps"]) { $0.illuminantPreset = .highPressureSodium }
}

// MARK: - RAW

@Test(.enabled(if: FileManager.default.fileExists(atPath: rawSample.path)))
func aRawRendersLikeTheLibrary() throws {
    let scratch = try Scratch()
    let recipe = DarkroomRecipe(id: "tilt", name: "Tilt", stockID: "liminal_640t", halationScale: 4, chiefRayTilt: true)
    try scratch.write(recipe, to: "tilt.latentrecipe")
    try scratch.succeed(["render", rawSample.path, "--recipe", "tilt.latentrecipe", "--no-chief-ray-tilt", "--wb", "raw"] + noGrain + ["-o", "raw.tiff"])
    let tool = try scratch.data("raw.tiff")

    let image = try RawLoader.load(url: rawSample, highlightMode: .reconstruct)
    let kelvin = try #require(image.metadata.asShotKelvin)
    var options = recipe.renderOptions(grainMode: .none)
    options.whiteBalanceKelvin = kelvin
    options.whiteBalanceDuv = image.metadata.asShotDuv.map { Spectral.tint(forDuv: $0, kelvin: kelvin) }
    let pipeline = try makePipeline()
    #expect(try tool != scratch.exported(pipeline.render(image, options: options).image), "The tilt changes nothing")
    options.chiefRayTilt = false
    #expect(try tool == scratch.exported(pipeline.render(image, options: options).image))
}

@Test func rawWhiteBalanceWithoutAsShotDataWarns() throws {
    let scratch = try Scratch()
    try ImageExporter.export(chartImage, to: scratch.url("photo.tiff"), format: .tiff32)
    try scratch.succeed(["render", "photo.tiff"] + noGrain + ["-o", "auto.tiff"])
    let run = try scratch.run(["render", "photo.tiff", "--wb", "raw"] + noGrain + ["-o", "raw.tiff"])
    #expect(run.status == 0)
    #expect(run.err == "Warning: --wb raw does the same as --wb auto here: the picture has no as-shot white balance\n")
    #expect(try scratch.data("raw.tiff") == scratch.data("auto.tiff"))
}

// MARK: - Errors

private let synth = "render --synthetic -o x.tiff"

/// Arguments, and what the error has to mention. The folder holds `photo.tiff`, `small.tiff`, `text.dng`, `text.tif`, `locked.dng`,
/// `folder`, `folder.png`, `bad.latentrecipe` and `link.tiff`, a link to `photo.tiff`.
@Test(arguments: [
    // Options that contradict each other
    ("render photo.tiff --synthetic -o x.tiff", ["photo.tiff", "--synthetic"]),
    ("render missing.dng --synthetic -o x.tiff", ["missing.dng", "--synthetic"]),
    ("\(synth) --wb 3200 --illuminant f2", ["--wb 3200", "--illuminant f2"]),
    ("\(synth) --illuminant hps --wb raw", ["--wb raw", "--illuminant hps"]),
    ("\(synth) --duv 0.01 --illuminant f2", ["--duv", "--illuminant f2"]),
    ("render photo.tiff -o x.tiff --decode-wb ambient --wb raw", ["--decode-wb ambient", "--wb raw"]),
    ("render photo.tiff -o x.tiff --width 100", ["--width", "--synthetic"]),
    ("microscope photo.tiff -o x.tiff --height 100", ["--height", "--synthetic"]),
    ("\(synth) --x 0.2", ["--x", "microscope"]),
    ("\(synth) --y 0.2", ["--y", "microscope"]),
    ("\(synth) --fov-mm 1", ["--fov-mm", "microscope"]),
    ("\(synth) --size 64", ["--size", "microscope"]),
    ("microscope --synthetic -o x.tiff --grain-mode none", ["--grain-mode", "microscope"]),
    // Numbers out of range
    ("\(synth) --ev 1e30", ["--ev", "1e30", "-20...20"]),
    ("\(synth) --ev -20.5", ["--ev", "-20.5"]),
    ("\(synth) --shutter 1e30/1", ["--shutter", "1e30/1", "86400"]),
    ("\(synth) --shutter 1e38/1e-38", ["--shutter", "86400"]),
    ("\(synth) --shutter 1e-38/1e38", ["--shutter", "> 0"]),
    ("\(synth) --shutter 1/0", ["--shutter", "1/0"]),
    ("\(synth) --width 4000000000 --height 4000000000", ["--width", "16384"]),
    ("microscope --synthetic -o x.tiff --size 0", ["--size", "'0'"]),
    ("microscope --synthetic -o x.tiff --x 1.5", ["--x", "0...1"]),
    ("microscope --synthetic -o x.tiff --fov-mm 0.001", ["--fov-mm", "0.05 mm"]),
    ("microscope --synthetic -o x.tiff --fov-mm 24.1", ["--fov-mm", "24.1", "35mm", "24 mm"]),
    ("microscope --synthetic -o x.tiff --fov-mm 24 --gauge half", ["--fov-mm", "half", "16 mm"]),
    // Output file
    ("render --synthetic", ["Missing output file", "-o", "--help"]),
    ("render --synthetic -o x.jpg", ["x.jpg", ".png, .tif or .tiff"]),
    ("render --synthetic -o x", ["x", ".png, .tif or .tiff"]),
    ("render --synthetic -o x.png --format tiff16", ["x.png", "--format tiff16"]),
    ("render --synthetic -o x.tif --format png16", ["x.tif", "--format png16"]),
    ("\(synth) --format jpeg", ["Invalid --format (use tiff16, tiff32, png16)"]),
    ("render --synthetic -o folder.png", ["folder.png", "folder"]),
    ("render missing.dng -o x.jpg", ["x.jpg"]),
    ("render photo.tiff -o folder/../photo.tiff", ["replace the input", "photo.tiff"]),
    ("microscope photo.tiff -o link.tiff", ["replace the input", "link.tiff"]),
    ("merge photo.tiff small.tiff -o small.tiff", ["replace the input", "small.tiff"]),
    // Input file
    ("render -o x.tiff", ["Missing input file", "--synthetic", "--help"]),
    ("render missing.dng -o x.tiff", ["No such input file", "missing.dng"]),
    ("render folder -o x.tiff", ["folder, not a picture", "folder"]),
    ("render locked.dng -o x.tiff", ["No permission", "locked.dng"]),
    ("render text.dng -o x.tiff", ["Not a picture", "text.dng", "LibRaw"]),
    ("microscope text.tif -o x.tiff", ["Not a picture", "text.tif"]),
    // Add-ons
    ("\(synth) --recipe bad.latentrecipe", ["Not a recipe", "bad.latentrecipe"]),
    ("\(synth) --recipe nothing", ["nothing"]),
    ("\(synth) --stock nothing", ["nothing"]),
    ("\(synth) --addons-dir nowhere", ["--addons-dir", "nowhere"]),
    ("stocks --addons-dir nowhere", ["--addons-dir", "nowhere"]),
    ("stocks --addons-dir photo.tiff", ["--addons-dir", "photo.tiff", "not a folder"]),
    // Merge
    ("merge photo.tiff photo.tiff", ["Missing output file", "--help"]),
    ("merge photo.tiff -o x.tiff", ["at least 2", "--help"]),
    ("merge photo.tiff photo.tiff -o x.png", ["x.png", ".tif or .tiff"]),
    ("merge photo.tiff missing.dng -o x.tiff", ["No such input file", "missing.dng"]),
    ("merge photo.tiff text.dng -o x.tiff", ["Not a picture", "text.dng"]),
    ("merge photo.tiff small.tiff -o x.tiff", ["300x200", "60x40"]),
    // Commands
    ("frobnicate", ["Unknown command 'frobnicate'", "--help"]),
    ("render --frobnicate", ["Unknown flag", "--frobnicate"])
] as [(String, [String])])
func aMistakeIsNamedInOneLineAndLeavesNoFile(command: String, mentions: [String]) throws {
    let scratch = try Scratch()
    try ImageExporter.export(chartImage, to: scratch.url("photo.tiff"), format: .tiff32)
    try ImageExporter.export(RawLoader.makeSyntheticChart(width: 60, height: 40), to: scratch.url("small.tiff"), format: .tiff32)
    for name in ["text.dng", "text.tif", "locked.dng", "bad.latentrecipe"] { try Data("Not a picture.".utf8).write(to: scratch.url(name)) }
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: scratch.url("locked.dng").path)
    for name in ["folder", "folder.png"] { try FileManager.default.createDirectory(at: scratch.url(name), withIntermediateDirectories: true) }
    try FileManager.default.createSymbolicLink(atPath: scratch.url("link.tiff").path, withDestinationPath: "photo.tiff")
    let before = try scratch.files()
    let photo = try scratch.data("photo.tiff")

    let args = command.split(separator: " ").map(String.init)
    let takesAddons = ["render", "microscope", "stocks"].contains(args[0]) && !args.contains("--addons-dir")
    let run = try scratch.run(args, addons: takesAddons ? "no-addons" : nil)
    #expect(run.status == 1)
    #expect(run.out == "")
    #expect(run.err.hasPrefix("Error: ") && run.err.hasSuffix("\n") && run.err.split(separator: "\n").count == 1, "\(run.err)")
    for text in mentions { #expect(run.err.contains(text), "\(run.err)") }
    #expect(try scratch.files() == before)
    #expect(try scratch.data("photo.tiff") == photo)
}

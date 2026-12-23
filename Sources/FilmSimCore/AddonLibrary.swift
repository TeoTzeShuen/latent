import Foundation

public enum AddonSource: Equatable, Sendable {
    case builtIn
    case user(URL)

    public var isUser: Bool {
        if case .user = self { return true }
        return false
    }

    public var fileURL: URL? {
        if case let .user(url) = self { return url }
        return nil
    }
}

public enum AddonKind: String, Codable, Sendable {
    case stock
    case paper
    case lut
    case recipe
}

public struct AddonLoadWarning: Identifiable, Equatable, Sendable {
    public let id: String
    public let fileName: String
    public let kind: AddonKind
    public let message: String

    public init(fileName: String, kind: AddonKind, message: String) {
        self.id = "\(kind.rawValue):\(fileName)"
        self.fileName = fileName
        self.kind = kind
        self.message = message
    }
}

public struct LoadedStock: Sendable {
    public let profile: FilmStockProfile
    public let source: AddonSource
}

public struct LoadedPrintPaper: Sendable {
    public let profile: PrintPaperProfile
    public let source: AddonSource
}

public struct LoadedLUT: Sendable {
    public let lut: CubeLUT
    public let source: AddonSource
}

public struct LoadedRecipe: Sendable {
    public let recipe: DarkroomRecipe
    public let source: AddonSource
}

public enum ImportedAddon: Sendable {
    case stock(FilmStockProfile, URL)
    case paper(PrintPaperProfile, URL)
    case lut(CubeLUT, URL)
    case recipe(DarkroomRecipe, URL)
}

/// What importing an add-on did to the Add-ons folder.
public enum AddonImportOutcome: Sendable {
    case added
    /// Took the place of an add-on with the same id.
    case replaced
    /// The same file was already installed.
    case unchanged
    /// Kept under another id, because a different LUT has its file name.
    case renamed
}

public enum AddonError: Error, LocalizedError {
    case unrecognizedFormat(String)
    case invalidProfile(String)
    case cannotDeleteBuiltIn
    case unknownLUT(String)
    case unknownRecipe(String)

    public var errorDescription: String? {
        switch self {
        case let .unrecognizedFormat(msg):
            return "Unrecognized add-on file: \(msg)"
        case let .invalidProfile(msg):
            return "Invalid add-on profile: \(msg)"
        case .cannotDeleteBuiltIn:
            return "Built-in profiles cannot be deleted."
        case let .unknownLUT(id):
            return "Unknown 3D LUT '\(id)'."
        case let .unknownRecipe(id):
            return "Unknown darkroom recipe '\(id)'."
        }
    }
}

/// Shareable darkroom preset referencing a film stock ID and darkroom control parameters.
public struct DarkroomRecipe: Codable, Sendable, Equatable, Identifiable {
    public var schemaVersion: Int
    public var id: String
    public var name: String
    public var author: String?
    public var description: String?
    public var stockID: String
    public var readout: ReadoutMode
    public var gauge: FilmGauge
    public var exposureEV: Float
    public var whiteBalanceKelvin: Float?
    /// Tint, measured from the untinted light at `whiteBalanceKelvin` (see `RenderOptions.whiteBalanceDuv`).
    public var whiteBalanceDuv: Float?
    public var illuminantPreset: SceneIlluminantPreset?
    public var opticalFilter: OpticalFilter?
    public var viewingKelvin: Float?
    public var scanContrast: Float
    public var halationScale: Float
    public var halationModel: HalationModel?
    public var chiefRayTilt: Bool?
    public var enableDIR: Bool
    public var developerExhaustion: Float?
    public var shutterSeconds: Float?
    public var pushPullStops: Float?
    public var scannerProfile: ScannerProfile?
    public var lutInputSpace: CubeLUTInputSpace?
    public var callierSpecularity: Float?
    public var enlargerMtfSigmaMm: Float?
    public var enlargerFlare: Float?
    public var grainScale: Float
    public var microDirStrength: Float?
    public var seed: UInt32?

    public init(
        schemaVersion: Int = 1,
        id: String,
        name: String,
        author: String? = nil,
        description: String? = nil,
        stockID: String,
        readout: ReadoutMode = .scanner,
        gauge: FilmGauge = .fullFrame35mm,
        exposureEV: Float = 0.0,
        whiteBalanceKelvin: Float? = nil,
        whiteBalanceDuv: Float? = nil,
        illuminantPreset: SceneIlluminantPreset? = nil,
        opticalFilter: OpticalFilter? = nil,
        viewingKelvin: Float? = nil,
        scanContrast: Float = 1.0,
        halationScale: Float = 1.0,
        halationModel: HalationModel? = nil,
        chiefRayTilt: Bool? = nil,
        enableDIR: Bool = true,
        developerExhaustion: Float? = nil,
        shutterSeconds: Float? = nil,
        pushPullStops: Float? = nil,
        scannerProfile: ScannerProfile? = nil,
        lutInputSpace: CubeLUTInputSpace? = nil,
        callierSpecularity: Float? = nil,
        enlargerMtfSigmaMm: Float? = nil,
        enlargerFlare: Float? = nil,
        grainScale: Float = 1.0,
        microDirStrength: Float? = nil,
        seed: UInt32? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.author = author
        self.description = description
        self.stockID = stockID
        self.readout = readout
        self.gauge = gauge
        self.exposureEV = exposureEV
        self.whiteBalanceKelvin = whiteBalanceKelvin
        self.whiteBalanceDuv = whiteBalanceDuv
        self.illuminantPreset = illuminantPreset
        self.opticalFilter = opticalFilter
        self.viewingKelvin = viewingKelvin
        self.scanContrast = scanContrast
        self.halationScale = halationScale
        self.halationModel = halationModel
        self.chiefRayTilt = chiefRayTilt
        self.enableDIR = enableDIR
        self.developerExhaustion = developerExhaustion
        self.shutterSeconds = shutterSeconds
        self.pushPullStops = pushPullStops
        self.scannerProfile = scannerProfile
        self.lutInputSpace = lutInputSpace
        self.callierSpecularity = callierSpecularity
        self.enlargerMtfSigmaMm = enlargerMtfSigmaMm
        self.enlargerFlare = enlargerFlare
        self.grainScale = grainScale
        self.microDirStrength = microDirStrength
        self.seed = seed
    }

    public func validate() throws {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AddonError.invalidProfile("Recipe 'id' must not be empty.")
        }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AddonError.invalidProfile("Recipe 'name' must not be empty.")
        }
        guard !stockID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AddonError.invalidProfile("Recipe 'stockID' must not be empty.")
        }
        guard exposureEV.isFinite, scanContrast.isFinite, halationScale.isFinite, grainScale.isFinite else {
            throw AddonError.invalidProfile("Recipe numeric parameters must be finite.")
        }
        guard abs(exposureEV) <= 20 else {
            throw AddonError.invalidProfile("Recipe 'exposureEV' must be within ±20 EV.")
        }
        guard scanContrast > 0 else {
            throw AddonError.invalidProfile("Recipe 'scanContrast' must be > 0.")
        }
        guard halationScale >= 0 else {
            throw AddonError.invalidProfile("Recipe 'halationScale' must be >= 0.")
        }
        if let exh = developerExhaustion, !(exh.isFinite && exh >= 0 && exh <= 1) {
            throw AddonError.invalidProfile("Recipe 'developerExhaustion' must be in 0...1.")
        }
        if let sh = shutterSeconds, !(sh.isFinite && sh > 0 && sh <= 86400) {
            throw AddonError.invalidProfile("Recipe 'shutterSeconds' must be in (0, 86400].")
        }
        if let pp = pushPullStops, !(pp.isFinite && pp >= -2.0 && pp <= 3.0) {
            throw AddonError.invalidProfile("Recipe 'pushPullStops' must be in -2...3.")
        }
        if let cal = callierSpecularity, !(cal.isFinite && cal >= 0.0 && cal <= 1.0) {
            throw AddonError.invalidProfile("Recipe 'callierSpecularity' must be in 0...1.")
        }
        if let emtf = enlargerMtfSigmaMm, !(emtf.isFinite && emtf >= 0.0 && emtf <= 0.05) {
            throw AddonError.invalidProfile("Recipe 'enlargerMtfSigmaMm' must be in 0...0.05.")
        }
        if let efl = enlargerFlare, !(efl.isFinite && efl >= 0.0 && efl <= 0.05) {
            throw AddonError.invalidProfile("Recipe 'enlargerFlare' must be in 0...0.05.")
        }
        if let mdir = microDirStrength, !(mdir.isFinite && mdir >= 0.0 && mdir <= 1.0) {
            throw AddonError.invalidProfile("Recipe 'microDirStrength' must be in 0...1.")
        }
        guard grainScale >= 0 else {
            throw AddonError.invalidProfile("Recipe 'grainScale' must be >= 0.")
        }
        if let wb = whiteBalanceKelvin, !(wb.isFinite && wb >= 1000 && wb <= 25000) {
            throw AddonError.invalidProfile("Recipe 'whiteBalanceKelvin' must be in 1000...25000 K.")
        }
        if let duv = whiteBalanceDuv, !(duv.isFinite && abs(duv) <= 0.05) {
            throw AddonError.invalidProfile("Recipe 'whiteBalanceDuv' must be in -0.05...0.05.")
        }
        if let vk = viewingKelvin, !(vk.isFinite && vk >= 1000 && vk <= 25000) {
            throw AddonError.invalidProfile("Recipe 'viewingKelvin' must be in 1000...25000 K.")
        }
    }
}

/// Thread-safe registry combining built-in bundled profiles with user-installed add-ons
/// (`Stocks/`, `Papers/`, `LUTs/`, `Recipes/`) under Application Support or `LATENT_ADDONS_DIR`.
public final class AddonLibrary: @unchecked Sendable {
    public static let shared = AddonLibrary()

    public static let supportedAddonExtensions: Set<String> = [
        "latentstock", "latentpaper", "latentrecipe", "cube", "json"
    ]

    private let lock = NSLock()
    private var rootURL: URL
    private var revisionCounter: UInt64 = 1

    private var stocksByID: [String: LoadedStock] = [:]
    private var orderedStockIDs: [String] = []
    private var papersByID: [String: LoadedPrintPaper] = [:]
    private var orderedPaperIDs: [String] = []
    private var lutsByID: [String: LoadedLUT] = [:]
    private var orderedLUTIDs: [String] = []
    private var recipesByID: [String: LoadedRecipe] = [:]
    private var orderedRecipeIDs: [String] = []
    private var warnings: [AddonLoadWarning] = []
    /// Parsed LUT files by path, so that a reload only reads the ones that are new or have changed.
    private var parsedLUTs: [String: (stamp: FileStamp, lut: CubeLUT)] = [:]
    /// How many LUT files reloads have read.
    private(set) var lutFilesRead = 0

    public init(userAddonsRoot: URL? = nil) {
        self.rootURL = userAddonsRoot ?? Self.defaultUserAddonsRoot()
        reload()
    }

    /// What is loaded now, with the same `revision`. It stays like that when this library reloads.
    public func copy() -> AddonLibrary { AddonLibrary(copying: self) }

    private init(copying other: AddonLibrary) {
        other.lock.lock()
        defer { other.lock.unlock() }
        rootURL = other.rootURL
        revisionCounter = other.revisionCounter
        stocksByID = other.stocksByID
        orderedStockIDs = other.orderedStockIDs
        papersByID = other.papersByID
        orderedPaperIDs = other.orderedPaperIDs
        lutsByID = other.lutsByID
        orderedLUTIDs = other.orderedLUTIDs
        recipesByID = other.recipesByID
        orderedRecipeIDs = other.orderedRecipeIDs
        warnings = other.warnings
        parsedLUTs = other.parsedLUTs
    }

    public static func defaultUserAddonsRoot() -> URL {
        if let env = ProcessInfo.processInfo.environment["LATENT_ADDONS_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Latent", isDirectory: true)
            .appendingPathComponent("Addons", isDirectory: true)
    }

    public var userAddonsRoot: URL {
        lock.withLock { rootURL }
    }

    public var stocksDirectory: URL {
        userAddonsRoot.appendingPathComponent("Stocks", isDirectory: true)
    }

    public var papersDirectory: URL {
        userAddonsRoot.appendingPathComponent("Papers", isDirectory: true)
    }

    public var lutsDirectory: URL {
        userAddonsRoot.appendingPathComponent("LUTs", isDirectory: true)
    }

    public var recipesDirectory: URL {
        userAddonsRoot.appendingPathComponent("Recipes", isDirectory: true)
    }

    public var revision: UInt64 {
        lock.withLock { revisionCounter }
    }

    public func setUserAddonsRoot(_ url: URL) {
        lock.withLock {
            rootURL = url
        }
        reload()
    }

    public func ensureDirectoriesExist() throws {
        let fm = FileManager.default
        for dir in [userAddonsRoot, stocksDirectory, papersDirectory, lutsDirectory, recipesDirectory] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    // MARK: - Queries

    public var availableStockIDs: [String] {
        lock.withLock { orderedStockIDs }
    }

    public var loadedStocks: [LoadedStock] {
        lock.withLock { orderedStockIDs.compactMap { stocksByID[$0] } }
    }

    public var availablePrintPaperIDs: [String] {
        lock.withLock { orderedPaperIDs }
    }

    public var loadedPrintPapers: [LoadedPrintPaper] {
        lock.withLock { orderedPaperIDs.compactMap { papersByID[$0] } }
    }

    public var availableLUTIDs: [String] {
        lock.withLock { orderedLUTIDs }
    }

    public var loadedLUTs: [LoadedLUT] {
        lock.withLock { orderedLUTIDs.compactMap { lutsByID[$0] } }
    }

    public var loadedRecipes: [LoadedRecipe] {
        lock.withLock { orderedRecipeIDs.compactMap { recipesByID[$0] } }
    }

    public var loadWarnings: [AddonLoadWarning] {
        lock.withLock { warnings }
    }

    public func stock(id: String) throws -> FilmStockProfile {
        if let entry = lock.withLock({ stocksByID[id] }) {
            return entry.profile
        }
        throw FilmStockError.unknownStock(id)
    }

    public func loadedStock(id: String) -> LoadedStock? {
        lock.withLock { stocksByID[id] }
    }

    public func printPaper(id: String) throws -> PrintPaperProfile {
        if let entry = lock.withLock({ papersByID[id] }) {
            return entry.profile
        }
        throw FilmStockError.unknownPrintPaper(id)
    }

    public func lut(id: String) throws -> CubeLUT {
        if let entry = lock.withLock({ lutsByID[id] }) {
            return entry.lut
        }
        throw AddonError.unknownLUT(id)
    }

    public func recipe(id: String) throws -> DarkroomRecipe {
        if let entry = lock.withLock({ recipesByID[id] }) {
            return entry.recipe
        }
        throw AddonError.unknownRecipe(id)
    }

    // MARK: - Discovery & Reload

    public func reload() {
        let (root, knownLUTs) = lock.withLock { (rootURL, parsedLUTs) }
        let fm = FileManager.default
        let decoder = JSONDecoder()

        var newStocks: [String: LoadedStock] = [:]
        var stockOrder: [String] = []
        var newPapers: [String: LoadedPrintPaper] = [:]
        var paperOrder: [String] = []
        var newLUTs: [String: LoadedLUT] = [:]
        var lutOrder: [String] = []
        var newParsedLUTs: [String: (stamp: FileStamp, lut: CubeLUT)] = [:]
        var read = 0
        var newRecipes: [String: LoadedRecipe] = [:]
        var recipeOrder: [String] = []
        var newWarnings: [AddonLoadWarning] = []

        // 1. Discover built-in stocks & print papers from Bundle.module/Profiles
        let preferredStockOrder = ["vision3_500t", "liminal_640t", "portra_400", "trix_400"]
        let preferredPaperOrder = ["kodak_2383", "ra4_endura"]

        if let bundledURLs = Bundle.module.urls(forResourcesWithExtension: "json", subdirectory: "Profiles") {
            let sortedURLs = bundledURLs.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for url in sortedURLs {
                guard let data = try? Data(contentsOf: url) else { continue }
                if let stock = try? decoder.decode(FilmStockProfile.self, from: data),
                   (try? stock.validate()) != nil {
                    newStocks[stock.id] = LoadedStock(profile: stock, source: .builtIn)
                } else if let paper = try? decoder.decode(PrintPaperProfile.self, from: data),
                          (try? paper.validate()) != nil {
                    newPapers[paper.id] = LoadedPrintPaper(profile: paper, source: .builtIn)
                }
            }
        }

        // Apply deterministic ordering for built-ins (preferred first, then alphabetical)
        let builtInStockIDs = newStocks.keys.sorted { a, b in
            let ia = preferredStockOrder.firstIndex(of: a)
            let ib = preferredStockOrder.firstIndex(of: b)
            switch (ia, ib) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a < b
            }
        }
        stockOrder.append(contentsOf: builtInStockIDs)

        let builtInPaperIDs = newPapers.keys.sorted { a, b in
            let ia = preferredPaperOrder.firstIndex(of: a)
            let ib = preferredPaperOrder.firstIndex(of: b)
            switch (ia, ib) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a < b
            }
        }
        paperOrder.append(contentsOf: builtInPaperIDs)

        // 2. Scan user Stocks/
        let userStocksDir = root.appendingPathComponent("Stocks", isDirectory: true)
        for url in listFiles(in: userStocksDir, extensions: ["json", "latentstock"], fm: fm) {
            do {
                let data = try Data(contentsOf: url)
                let stock = try decoder.decode(FilmStockProfile.self, from: data)
                try stock.validate()
                if let other = newStocks[stock.id]?.source.fileURL {
                    newWarnings.append(Self.sameIDWarning(stock.id, url, other, .stock))
                }
                if newStocks[stock.id] == nil {
                    stockOrder.append(stock.id)
                }
                newStocks[stock.id] = LoadedStock(profile: stock, source: .user(url))
            } catch {
                newWarnings.append(AddonLoadWarning(fileName: url.lastPathComponent, kind: .stock, message: error.localizedDescription))
            }
        }

        // 3. Scan user Papers/
        let userPapersDir = root.appendingPathComponent("Papers", isDirectory: true)
        for url in listFiles(in: userPapersDir, extensions: ["json", "latentpaper"], fm: fm) {
            do {
                let data = try Data(contentsOf: url)
                let paper = try decoder.decode(PrintPaperProfile.self, from: data)
                try paper.validate()
                if let other = newPapers[paper.id]?.source.fileURL {
                    newWarnings.append(Self.sameIDWarning(paper.id, url, other, .paper))
                }
                if newPapers[paper.id] == nil {
                    paperOrder.append(paper.id)
                }
                newPapers[paper.id] = LoadedPrintPaper(profile: paper, source: .user(url))
            } catch {
                newWarnings.append(AddonLoadWarning(fileName: url.lastPathComponent, kind: .paper, message: error.localizedDescription))
            }
        }

        // 4. Scan user LUTs/
        let userLUTsDir = root.appendingPathComponent("LUTs", isDirectory: true)
        for url in listFiles(in: userLUTsDir, extensions: ["cube"], fm: fm) {
            do {
                let stamp = FileStamp([url])
                let known = knownLUTs[url.path]
                let lut: CubeLUT
                if let known, known.stamp == stamp {
                    lut = known.lut
                } else {
                    read += 1
                    lut = try CubeLUT.load(from: url)
                }
                if let stamp { newParsedLUTs[url.path] = (stamp, lut) }
                if let other = newLUTs[lut.id]?.source.fileURL {
                    newWarnings.append(Self.sameIDWarning(lut.id, url, other, .lut))
                }
                if newLUTs[lut.id] == nil {
                    lutOrder.append(lut.id)
                }
                newLUTs[lut.id] = LoadedLUT(lut: lut, source: .user(url))
            } catch {
                newWarnings.append(AddonLoadWarning(fileName: url.lastPathComponent, kind: .lut, message: error.localizedDescription))
            }
        }

        // 5. Scan user Recipes/
        let userRecipesDir = root.appendingPathComponent("Recipes", isDirectory: true)
        for url in listFiles(in: userRecipesDir, extensions: ["json", "latentrecipe"], fm: fm) {
            do {
                let data = try Data(contentsOf: url)
                let recipe = try decoder.decode(DarkroomRecipe.self, from: data)
                try recipe.validate()
                if let other = newRecipes[recipe.id]?.source.fileURL {
                    newWarnings.append(Self.sameIDWarning(recipe.id, url, other, .recipe))
                }
                if newRecipes[recipe.id] == nil {
                    recipeOrder.append(recipe.id)
                }
                newRecipes[recipe.id] = LoadedRecipe(recipe: recipe, source: .user(url))
            } catch {
                newWarnings.append(AddonLoadWarning(fileName: url.lastPathComponent, kind: .recipe, message: error.localizedDescription))
            }
        }

        lock.withLock {
            stocksByID = newStocks
            orderedStockIDs = stockOrder
            papersByID = newPapers
            orderedPaperIDs = paperOrder
            lutsByID = newLUTs
            orderedLUTIDs = lutOrder
            parsedLUTs = newParsedLUTs
            lutFilesRead += read
            recipesByID = newRecipes
            orderedRecipeIDs = recipeOrder
            warnings = newWarnings
            revisionCounter &+= 1
        }
    }

    /// The file that comes last by name is the one that is used.
    private static func sameIDWarning(_ id: String, _ used: URL, _ ignored: URL, _ kind: AddonKind) -> AddonLoadWarning {
        AddonLoadWarning(
            fileName: used.lastPathComponent, kind: kind,
            message: "Has the same id ('\(id)') as \(ignored.lastPathComponent), which is ignored."
        )
    }

    // MARK: - Import / Save / Delete / Export Template

    /// Expands a mixed list of add-on files and pack directories into all supported add-on file URLs.
    public static func expandAddonFiles(from urls: [URL]) -> [URL] {
        let fm = FileManager.default
        var results: [URL] = []
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) {
                    var found: [URL] = []
                    for case let fileURL as URL in enumerator {
                        if supportedAddonExtensions.contains(fileURL.pathExtension.lowercased()) {
                            found.append(fileURL)
                        }
                    }
                    found.sort { $0.path.localizedCaseInsensitiveCompare($1.path) == .orderedAscending }
                    results.append(contentsOf: found)
                }
            } else if supportedAddonExtensions.contains(url.pathExtension.lowercased()) {
                results.append(url)
            }
        }
        return results
    }

    /// Validates an add-on file (`.latentstock`, `.latentpaper`, `.latentrecipe`, `.cube`, or `.json`),
    /// copies it into the user Add-ons folder, and reloads the registry. Batch importers can pass
    /// `reloadAfter: false` and call `reload()` once at the end instead of once per file.
    @discardableResult
    public func importAddon(from sourceURL: URL, reloadAfter: Bool = true) throws -> ImportedAddon {
        try importAddonWithOutcome(from: sourceURL, reloadAfter: reloadAfter).addon
    }

    /// A stock, paper or recipe replaces the installed one with the same id: it is a new version of it. A LUT has no id but its file
    /// name, so a different LUT with a name that is taken gets a new id instead, and photos that use the first keep their look.
    public func importAddonWithOutcome(
        from sourceURL: URL, reloadAfter: Bool = true
    ) throws -> (addon: ImportedAddon, outcome: AddonImportOutcome) {
        try ensureDirectoriesExist()
        let ext = sourceURL.pathExtension.lowercased()
        let fm = FileManager.default

        if ext == "cube" {
            let name = CubeLUT.sanitizeID(sourceURL.deletingPathExtension().lastPathComponent)
            var id = name
            var n = 1
            while let installed = installedLUT(id: id) {
                if fm.contentsEqual(atPath: installed.path, andPath: sourceURL.resolvingSymlinksInPath().path) {
                    if reloadAfter { reload() }
                    return (.lut(try CubeLUT.load(from: sourceURL, id: id), installed), .unchanged)
                }
                n += 1
                id = "\(name)_\(n)"
            }
            let lut = try CubeLUT.load(from: sourceURL, id: id)
            let dest = lutsDirectory.appendingPathComponent("\(id).cube")
            try copyReplacing(from: sourceURL, to: dest, fm: fm)
            if reloadAfter { reload() }
            return (.lut(lut, dest), n == 1 ? .added : .renamed)
        }

        let data = try Data(contentsOf: sourceURL)
        let decoder = JSONDecoder()

        func install(id: String, in directory: URL, ext: String, over loaded: AddonSource?) throws -> (URL, AddonImportOutcome) {
            let dest = file(forID: id, in: directory, ext: ext, loadedFrom: loaded?.fileURL)
            let exists = fm.fileExists(atPath: dest.path)
            let same = exists ? try Data(contentsOf: dest) == data : false
            if !same { try copyReplacing(from: sourceURL, to: dest, fm: fm) }
            if reloadAfter { reload() }
            return (dest, same ? .unchanged : exists || loaded != nil ? .replaced : .added)
        }
        func installStock() throws -> (addon: ImportedAddon, outcome: AddonImportOutcome) {
            let stock = try decoder.decode(FilmStockProfile.self, from: data)
            try stock.validate()
            let (dest, outcome) = try install(id: stock.id, in: stocksDirectory, ext: "latentstock", over: loadedStock(id: stock.id)?.source)
            return (.stock(stock, dest), outcome)
        }
        func installPaper() throws -> (addon: ImportedAddon, outcome: AddonImportOutcome) {
            let paper = try decoder.decode(PrintPaperProfile.self, from: data)
            try paper.validate()
            let loaded = lock.withLock { papersByID[paper.id] }?.source
            let (dest, outcome) = try install(id: paper.id, in: papersDirectory, ext: "latentpaper", over: loaded)
            return (.paper(paper, dest), outcome)
        }
        func installRecipe() throws -> (addon: ImportedAddon, outcome: AddonImportOutcome) {
            let recipe = try decoder.decode(DarkroomRecipe.self, from: data)
            try recipe.validate()
            let loaded = lock.withLock { recipesByID[recipe.id] }?.source
            let (dest, outcome) = try install(id: recipe.id, in: recipesDirectory, ext: "latentrecipe", over: loaded)
            return (.recipe(recipe, dest), outcome)
        }

        switch ext {
        case "latentstock":
            return try installStock()

        case "latentpaper":
            return try installPaper()

        case "latentrecipe":
            return try installRecipe()

        case "json":
            // Sniff top-level JSON keys so users can import raw .json profiles directly.
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw AddonError.unrecognizedFormat("'\(sourceURL.lastPathComponent)' is not a valid JSON object.")
            }
            if obj["grain"] != nil && obj["hdLogE"] != nil {
                return try installStock()
            } else if obj["enlargerKelvin"] != nil && obj["hdLogE"] != nil {
                return try installPaper()
            } else if obj["stockID"] != nil && obj["readout"] != nil {
                return try installRecipe()
            } else {
                throw AddonError.unrecognizedFormat(
                    "JSON '\(sourceURL.lastPathComponent)' did not match a Film Stock, Print Paper, or Darkroom Recipe schema."
                )
            }

        default:
            throw AddonError.unrecognizedFormat("Unsupported extension '.\(ext)'.")
        }
    }

    private func installedLUT(id: String) -> URL? {
        let candidates = [lock.withLock { lutsByID[id] }?.source.fileURL, lutsDirectory.appendingPathComponent("\(id).cube")]
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// The file for the add-on `id`: the one it is already in, else a free name. Different ids can clean up to the same name.
    private func file(forID id: String, in directory: URL, ext: String, loadedFrom loaded: URL?) -> URL {
        struct Identified: Decodable { let id: String }
        func holds(_ url: URL) -> Bool {
            (try? JSONDecoder().decode(Identified.self, from: Data(contentsOf: url)))?.id == id
        }
        if let loaded, holds(loaded) { return loaded }
        let name = CubeLUT.sanitizeID(id)
        var url = directory.appendingPathComponent("\(name).\(ext)")
        var n = 1
        while FileManager.default.fileExists(atPath: url.path), !holds(url) {
            n += 1
            url = directory.appendingPathComponent("\(name)_\(n).\(ext)")
        }
        return url
    }

    @discardableResult
    public func saveRecipe(_ recipe: DarkroomRecipe) throws -> URL {
        try recipe.validate()
        try ensureDirectoriesExist()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(recipe)
        let loaded = lock.withLock { recipesByID[recipe.id] }?.source.fileURL
        let dest = file(forID: recipe.id, in: recipesDirectory, ext: "latentrecipe", loadedFrom: loaded)
        try data.write(to: dest, options: .atomic)
        reload()
        return dest
    }

    public func exportStockTemplate(from stockID: String, to destinationURL: URL) throws {
        var profile = try stock(id: stockID)
        profile.schemaVersion = 1
        profile.id = "\(profile.id)_custom"
        profile.name = "\(profile.name) (Custom)"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(profile)
        try data.write(to: destinationURL, options: .atomic)
    }

    public func removeUserAddon(at fileURL: URL) throws {
        // Resolve symlinks on the root and on the target's parent directory so a symlinked add-ons root
        // (or /var -> /private/var) compares correctly and a symlinked subfolder can't escape the root.
        // The last path component is left unresolved: removing a symlink deletes only the link itself.
        let resolvedRoot = userAddonsRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let standardized = fileURL.standardizedFileURL
        let resolvedTarget = standardized.deletingLastPathComponent()
            .resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent(standardized.lastPathComponent).path
        guard resolvedTarget.hasPrefix(resolvedRoot + "/") else {
            throw AddonError.cannotDeleteBuiltIn
        }
        try FileManager.default.removeItem(at: fileURL)
        reload()
    }

    // MARK: - Helpers

    private func listFiles(in dir: URL, extensions: Set<String>, fm: FileManager) -> [URL] {
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls
            .filter { extensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
    }

    private func copyReplacing(from src: URL, to dst: URL, fm: FileManager) throws {
        // Links resolved: the add-ons folder may have been reached through one, and then the two paths differ for one file.
        let src = src.resolvingSymlinksInPath().standardizedFileURL
        if src == dst.resolvingSymlinksInPath().standardizedFileURL {
            return
        }
        // Copied next to the destination first, so a copy that fails leaves the installed file alone.
        let temp = dst.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: temp) }
        try fm.copyItem(at: src, to: temp)
        if fm.fileExists(atPath: dst.path) {
            _ = try fm.replaceItemAt(dst, withItemAt: temp)
        } else {
            try fm.moveItem(at: temp, to: dst)
        }
    }
}

import AgentLink
import AppKit
@testable import FilmSimCore
import Foundation
import SwiftUI
import Testing
@testable import Latent

/// Stock inspector panel presentation, window geometry, persistence, and screenshot capture (docs/specs/stock-inspector.md §3, §5 A2).
extension WorkSafetyTests {
@MainActor @Suite struct StockInspectorPanelTests {
    private let liminal = "liminal_640t"

    private func makeStock(
        id: String = "test_film",
        name: String = "Test Film 400",
        kind: FilmKind = .colorNegative,
        iso: Int = 400,
        balancedKelvin: Float = 5500,
        hasRemjet: Bool? = false,
        halationRed: Float = 0.08,
        description: String? = "A balanced test film.",
        author: String? = "Test Author",
        license: String? = "MIT",
        in app: TestApp
    ) throws -> FilmStockProfile {
        var profile = try #require(app.model.stocks.first { $0.id == liminal })
        profile.id = id
        profile.name = name
        profile.kind = kind
        profile.iso = iso
        profile.balancedKelvin = balancedKelvin
        profile.hasRemjet = hasRemjet
        profile.optics.halationStrength[0] = halationRed
        profile.description = description
        profile.author = author
        profile.license = license
        return profile
    }

    private func makeStockFile(
        id: String,
        name: String,
        kind: String? = nil,
        iso: Int? = nil,
        balancedKelvin: Double? = nil,
        hasRemjet: Bool? = nil,
        clearDescription: Bool = false,
        description: String? = nil,
        author: String? = nil,
        license: String? = nil,
        crystalsPerSqUm: [Double]? = [8.0, 6.0, 4.0],
        in app: TestApp
    ) throws -> URL {
        let url = app.dir.appendingPathComponent("\(id).latentstock")
        try AddonLibrary.shared.exportStockTemplate(from: liminal, to: url)
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["id"] = id
        json["name"] = name
        if let kind { json["kind"] = kind }
        if let iso { json["iso"] = iso }
        if let balancedKelvin { json["balancedKelvin"] = balancedKelvin }
        if let hasRemjet { json["hasRemjet"] = hasRemjet }
        if clearDescription {
            json.removeValue(forKey: "description")
        } else if let description {
            json["description"] = description
        }
        if let author { json["author"] = author }
        if let license { json["license"] = license }
        if let crystalsPerSqUm, var grain = json["grain"] as? [String: Any] {
            grain["crystalsPerSqUm"] = crystalsPerSqUm
            json["grain"] = grain
        }
        try JSONSerialization.data(withJSONObject: json, options: .sortedKeys).write(to: url)
        return url
    }

    private func makeWindow(model: DarkroomViewModel, state: StockWindowState, width: CGFloat, height: CGFloat = 690) -> NSWindow {
        let view = StockWindowView(model: model, state: state).preferredColorScheme(.dark)
        let host = NSHostingView(rootView: view)
        host.sceneBridgingOptions = .all
        let window = NSWindow(
            contentRect: NSRect(x: -9000, y: -9000, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier(StockWindowView.windowID)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(srgbRed: 0.14, green: 0.15, blue: 0.18, alpha: 1)
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setContentSize(NSSize(width: width, height: height))
        window.orderFrontRegardless()
        return window
    }

    // MARK: - Presentation & facts

    @Test func presentationFactsMatchFilmKindRemjetAndCounts() async throws {
        let app = try await TestApp()

        // Color negative with explicit hasRemjet = false.
        let portra = try makeStock(
            name: "Kodak Portra 400",
            kind: .colorNegative,
            iso: 400,
            balancedKelvin: 5500,
            hasRemjet: false,
            halationRed: 0.01,
            in: app
        )
        let pPortra = StockInspectorPresentation.make(
            film: portra,
            defaultFilmName: "Liminal 640T (Remjet-Free Tungsten)",
            isDefault: false,
            photoCount: 3
        )
        #expect(pPortra.compareHint == "Hold to compare with Liminal 640T")
        #expect(pPortra.descriptionText == "A balanced test film.")
        #expect(pPortra.curveSeriesCount == 3)
        #expect(pPortra.facts == [
            StockInspectorFact(label: "Type", value: "Color negative"),
            StockInspectorFact(label: "Speed", value: "ISO 400"),
            StockInspectorFact(label: "Balance", value: "Daylight, 5500 K"),
            StockInspectorFact(label: "Remjet", value: "No"),
            StockInspectorFact(label: "Used by", value: "3 photos")
        ])

        // Color negative without explicit hasRemjet uses the 3D microscope fallback rule.
        let inferredYes = try makeStock(kind: .colorNegative, hasRemjet: nil, halationRed: 0.03, in: app)
        #expect(StockInspectorPresentation.hasRemjet(inferredYes) == true)
        let pInferredYes = StockInspectorPresentation.make(
            film: inferredYes, defaultFilmName: "Liminal 640T", isDefault: false, photoCount: 1
        )
        #expect(pInferredYes.facts.first { $0.label == "Remjet" }?.value == "Yes")
        #expect(pInferredYes.facts.first { $0.label == "Used by" }?.value == "1 photo")

        let inferredNo = try makeStock(kind: .colorNegative, hasRemjet: nil, halationRed: 0.031, in: app)
        #expect(StockInspectorPresentation.hasRemjet(inferredNo) == false)
        let pInferredNo = StockInspectorPresentation.make(
            film: inferredNo, defaultFilmName: "Liminal 640T", isDefault: false, photoCount: 0
        )
        #expect(pInferredNo.facts.first { $0.label == "Remjet" }?.value == "No")
        #expect(pInferredNo.facts.first { $0.label == "Used by" }?.value == "No photos")

        // Cinema film (tungsten + explicit remjet).
        let cine = try makeStock(
            name: "Kodak Vision3 500T",
            kind: .colorNegative,
            iso: 500,
            balancedKelvin: 3200,
            hasRemjet: true,
            in: app
        )
        let pCine = StockInspectorPresentation.make(
            film: cine, defaultFilmName: "Liminal 640T", isDefault: false, photoCount: 0
        )
        #expect(pCine.facts.first { $0.label == "Balance" }?.value == "Tungsten, 3200 K")
        #expect(pCine.facts.first { $0.label == "Remjet" }?.value == "Yes")

        // Reversal (E-6).
        let slide = try makeStock(
            name: "Kodak Ektachrome E100",
            kind: .colorReversal,
            iso: 100,
            balancedKelvin: 5500,
            hasRemjet: false,
            in: app
        )
        let pSlide = StockInspectorPresentation.make(
            film: slide, defaultFilmName: "Liminal 640T", isDefault: false, photoCount: 2
        )
        #expect(pSlide.facts.first { $0.label == "Type" }?.value == "Reversal (E-6)")
        #expect(pSlide.curveSeriesCount == 3)

        // Black & white omits Balance and Remjet, uses 1 curve series.
        let bw = try makeStock(
            name: "Kodak Tri-X 400",
            kind: .bwNegative,
            iso: 400,
            hasRemjet: nil,
            halationRed: 0.0,
            in: app
        )
        let pBW = StockInspectorPresentation.make(
            film: bw, defaultFilmName: "Liminal 640T", isDefault: false, photoCount: 1
        )
        #expect(pBW.curveSeriesCount == 1)
        #expect(pBW.facts == [
            StockInspectorFact(label: "Type", value: "Black & white"),
            StockInspectorFact(label: "Speed", value: "ISO 400"),
            StockInspectorFact(label: "Used by", value: "1 photo")
        ])

        // No description or whitespace-only description omits Description card.
        let noDesc = try makeStock(description: nil, author: nil, license: "   ", in: app)
        let pNoDesc = StockInspectorPresentation.make(
            film: noDesc, defaultFilmName: "Liminal 640T", isDefault: true, photoCount: 0
        )
        #expect(pNoDesc.descriptionText == nil)
        #expect(pNoDesc.hasSourceInfo == false)
        // Default film has no compare hint.
        #expect(pNoDesc.isDefault == true)
        #expect(pNoDesc.compareHint == nil)

        let blankDesc = try makeStock(description: "  \n\t  ", in: app)
        let pBlankDesc = StockInspectorPresentation.make(
            film: blankDesc, defaultFilmName: "Liminal 640T", isDefault: false, photoCount: 0
        )
        #expect(pBlankDesc.descriptionText == nil)
        #expect(pBlankDesc.hasSourceInfo == true)
    }

    // MARK: - First paragraph description split and search (A3)

    @Test func descriptionSplitAndSearchUseFirstParagraphOnly() async throws {
        let app = try await TestApp()

        // With an empty line: first paragraph is the look, the rest goes under Source.
        let splitFilm = try makeStock(
            id: "test_a3_split",
            name: "Split Stock 200",
            description: "Soft contrast, muted greens.\n\nDigitised from datasheet X.\n\nSecond source note.",
            in: app
        )
        let pSplit = StockInspectorPresentation.make(
            film: splitFilm, defaultFilmName: "Liminal 640T", isDefault: false, photoCount: 0
        )
        #expect(pSplit.descriptionText == "Soft contrast, muted greens.")
        #expect(pSplit.sourceNotes == "Digitised from datasheet X.\n\nSecond source note.")

        // CRLF and whitespace-only blank lines also split cleanly.
        let crlfFilm = try makeStock(
            id: "test_a3_crlf",
            name: "CRLF Stock 400",
            description: "Warm highlights.\r\n   \r\nFrom vendor curves.",
            in: app
        )
        let pCRLF = StockInspectorPresentation.make(
            film: crlfFilm, defaultFilmName: "Liminal 640T", isDefault: false, photoCount: 0
        )
        #expect(pCRLF.descriptionText == "Warm highlights.")
        #expect(pCRLF.sourceNotes == "From vendor curves.")

        // Without an empty line (even with single newlines): shown whole, no source notes.
        let wholeFilm = try makeStock(
            id: "test_a3_whole",
            name: "Whole Stock 100",
            description: "Line one of look.\nLine two without blank line.",
            in: app
        )
        let pWhole = StockInspectorPresentation.make(
            film: wholeFilm, defaultFilmName: "Liminal 640T", isDefault: false, photoCount: 0
        )
        #expect(pWhole.descriptionText == "Line one of look.\nLine two without blank line.")
        #expect(pWhole.sourceNotes == nil)

        // Stock window search matches name and first paragraph, never source notes.
        let splitURL = try makeStockFile(
            id: "test_a3_search_split",
            name: "Alpha Chrome 200",
            description: "Velvety shadows, warm skin tones.\n\nMeasured from spectral_source_secret.",
            in: app
        )
        let wholeURL = try makeStockFile(
            id: "test_a3_search_whole",
            name: "Beta Mono 400",
            description: "Crisp monochrome grain for street scenes. Coarser than Alpha Chrome.",
            in: app
        )
        app.model.importAddons(urls: [splitURL, wholeURL], mayApply: false)

        func foundIDs(_ query: String) -> Set<String> {
            Set(app.model.stockWindowGroups(search: query).flatMap(\.stocks).map(\.profile.id))
        }

        #expect(foundIDs("velvety").contains("test_a3_search_split"))
        #expect(foundIDs("Alpha warm").contains("test_a3_search_split"))
        #expect(foundIDs("street").contains("test_a3_search_whole"))
        #expect(!foundIDs("spectral_source_secret").contains("test_a3_search_split"))
        // A film that only mentions another one isn't found by that name.
        #expect(foundIDs("alpha chrome") == ["test_a3_search_split"])
    }

    // MARK: - Persisted panel visibility

    @Test func showInspectorDefaultsToTruePersistsAndWorksWhileLocked() async throws {
        let app = try await TestApp()
        let model = app.model
        #expect(model.stockSettings.showInspector == true)

        model.stockSettings.showInspector = false
        let relaunched = try await TestApp(reusing: app).model
        #expect(relaunched.stockSettings.showInspector == false)

        // Toggling the panel view is still allowed while an agent holds the lock.
        relaunched.agent.isAllowed = true
        relaunched.agent.hasOpenDialog = { false }
        let client = UUID()
        let start = await relaunched.agent.call("start_session", [:], from: client)
        try #require(!start.isError, "\(start.text)")
        try #require(relaunched.isLocked)
        relaunched.stockSettings.showInspector.toggle()
        #expect(relaunched.stockSettings.showInspector == true)
        let finish = await relaunched.agent.call("finish_session", [:], from: client)
        #expect(!finish.isError, "\(finish.text)")
        #expect(!relaunched.isLocked)

        #expect(UserDefaults.standard.object(forKey: StockSettings.Key.showInspector) == nil)
    }

    // MARK: - Window geometry

    @Test func windowGeometryResizesAndStaysOnScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)

        // 440 <-> 820 when room is available.
        let hidden = NSRect(x: 100, y: 120, width: 440, height: 690)
        let shown = StockWindowGeometry.resizedFrame(current: hidden, showingInspector: true, screenVisibleFrame: screen)
        #expect(shown == NSRect(x: 100, y: 120, width: 820, height: 690))
        let back = StockWindowGeometry.resizedFrame(current: shown, showingInspector: false, screenVisibleFrame: screen)
        #expect(back == hidden)

        // Preserves a wider list width (500 -> 880 -> 500).
        let wider = NSRect(x: 100, y: 120, width: 500, height: 690)
        let widerShown = StockWindowGeometry.resizedFrame(current: wider, showingInspector: true, screenVisibleFrame: screen)
        #expect(widerShown.width == 880)
        let widerHidden = StockWindowGeometry.resizedFrame(current: widerShown, showingInspector: false, screenVisibleFrame: screen)
        #expect(widerHidden.width == 500)

        // Clamps to minimum hidden width.
        let narrowShown = NSRect(x: 100, y: 120, width: 760, height: 690)
        let narrowHidden = StockWindowGeometry.resizedFrame(current: narrowShown, showingInspector: false, screenVisibleFrame: screen)
        #expect(narrowHidden.width == 420)

        // Near right edge of screen: shifts left so maxX stays inside visibleFrame.
        let nearRight = NSRect(x: 980, y: 120, width: 440, height: 690)
        let clampedRight = StockWindowGeometry.resizedFrame(current: nearRight, showingInspector: true, screenVisibleFrame: screen)
        #expect(clampedRight.width == 820)
        #expect(clampedRight.maxX == screen.maxX)
        #expect(clampedRight.origin.x == 620)

        // Screen narrower than 800: clamps width to visibleFrame.width and origin to minX.
        let tinyScreen = NSRect(x: 20, y: 0, width: 700, height: 600)
        let onTiny = StockWindowGeometry.resizedFrame(
            current: NSRect(x: 100, y: 50, width: 440, height: 500),
            showingInspector: true,
            screenVisibleFrame: tinyScreen
        )
        #expect(onTiny.width == 700)
        #expect(onTiny.minX == 20)
        #expect(onTiny.maxX == 720)

        // initialFrame leaves matching width untouched and grows/shrinks mismatched width.
        let matched = StockWindowGeometry.initialFrame(current: shown, showingInspector: true, screenVisibleFrame: screen)
        #expect(matched == shown)
        let grown = StockWindowGeometry.initialFrame(current: hidden, showingInspector: true, screenVisibleFrame: screen)
        #expect(grown.width == 820)
        let shrunk = StockWindowGeometry.initialFrame(current: shown, showingInspector: false, screenVisibleFrame: screen)
        #expect(shrunk.width == 440)
    }

    // MARK: - Selection, lifecycle & off-screen window

    @Test func stockWindowSelectsDefaultOnOpenHandlesHiddenSelectionAndFitsToolbar() async throws {
        let app = try await TestApp()
        let model = app.model
        let state = StockWindowState()
        let window = makeWindow(model: model, state: state, width: StockWindowGeometry.shownWidth)
        defer { window.close() }

        try await app.wait("Stock window opens and selects default film") {
            state.isOpen && state.selectedID == model.defaultStockID
        }
        #expect(model.stockInspector.selectedStockID == model.defaultStockID)
        #expect(model.stockInspector.isActive == true)

        // Toolbar items fit cleanly while shown (820pt and min 800pt).
        for width in [StockWindowGeometry.shownWidth, StockWindowGeometry.shownMinWidth] {
            window.setContentSize(NSSize(width: width, height: 690))
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            let shownItems = window.toolbar?.items ?? []
            #expect(shownItems.count >= 2)
            #expect(shownItems.filter { !$0.isVisible }.map(\.label) == [], "width \(width)")
        }

        // Search hiding the selected film yields nil in stockInspector.
        state.search = "no-such-film-xyz"
        try await app.wait("inspector selection cleared") {
            model.stockInspector.selectedStockID == nil
        }

        // Hiding the inspector stops rendering and keeps toolbar items visible at 440pt and min width 420pt.
        state.search = ""
        model.stockSettings.showInspector = false
        try await app.wait("inspector deactivated") { !model.stockInspector.isActive }
        for width in [StockWindowGeometry.hiddenWidth, StockWindowGeometry.hiddenMinWidth] {
            window.setContentSize(NSSize(width: width, height: 690))
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
            let hiddenItems = window.toolbar?.items ?? []
            #expect(hiddenItems.count >= 2)
            #expect(hiddenItems.filter { !$0.isVisible }.map(\.label) == [], "width \(width)")
        }
    }

    // MARK: - Screenshot capture (opt-in via LATENT_CAPTURE_INSPECTOR_SHOTS)

    @Test func captureInspectorScreenshots() async throws {
        guard let outputPath = ProcessInfo.processInfo.environment["LATENT_CAPTURE_INSPECTOR_SHOTS"], !outputPath.isEmpty else {
            return
        }
        let outDir = URL(fileURLWithPath: outputPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let app = try await TestApp()
        let model = app.model
        let inspector = model.stockInspector
        inspector.debounceSeconds = 0.02

        // Install the starter pack stocks plus long-name and no-description test films in TestApp's throwaway add-ons dir.
        let starterDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Packs/KodakStarterPack/Stocks", isDirectory: true)
        let starterFiles = (try? FileManager.default.contentsOfDirectory(at: starterDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "latentstock" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }) ?? []

        let longNameID = "test_shot_long_name"
        let noDescID = "test_shot_no_desc"
        let longNameURL = try makeStockFile(
            id: longNameID,
            name: "Ilford Delta 3200 Professional High-Speed Panchromatic Negative (Extended Push Development)",
            kind: "bwNegative",
            iso: 3200,
            description: "High-speed panchromatic negative with pronounced grain and lifted shadows for dim scenes.",
            author: "Test fixture",
            license: "MIT",
            crystalsPerSqUm: [8.0, 6.0, 4.0],
            in: app
        )
        let noDescURL = try makeStockFile(
            id: noDescID,
            name: "Kodak Gold 200 (No Description)",
            kind: "colorNegative",
            iso: 200,
            balancedKelvin: 5500,
            hasRemjet: false,
            clearDescription: true,
            author: "Test fixture",
            license: "MIT",
            crystalsPerSqUm: [8.0, 6.0, 4.0],
            in: app
        )
        let splitDescID = "test_shot_split_desc"
        let splitDescURL = try makeStockFile(
            id: splitDescID,
            name: "Kodak Portra 400 (Split Fixture)",
            kind: "colorNegative",
            iso: 400,
            balancedKelvin: 5500,
            hasRemjet: false,
            description: "Soft contrast, muted greens, slightly warm. For portraits and overcast light.\n\nDigitised from Kodak E-4050; dye curves estimated from neutral and D-min.",
            author: "Jan Lohse (spectral_film_lut) / Latent",
            license: "MIT",
            crystalsPerSqUm: [8.0, 6.0, 4.0],
            in: app
        )
        model.importAddons(urls: starterFiles + [longNameURL, noDescURL, splitDescURL], mayApply: false)

        // Open a real landscape photo if available (fallback to synthetic chart).
        let flowersURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("samples/sampleFlowers.ARW")
        if FileManager.default.fileExists(atPath: flowersURL.path) {
            try await app.open(flowersURL)
        } else {
            try await app.open(try app.photo("landscape.tif", width: 800, height: 533))
        }
        model.library.setTab(.darkroom)
        try await app.wait("initial frame settled") { !model.isLoadingFrame }

        let state = StockWindowState()
        model.stockSettings.showInspector = true
        let window = makeWindow(model: model, state: state, width: StockWindowGeometry.shownWidth, height: 760)
        defer { window.close() }
        try await app.wait("stock window appeared") { state.isOpen }

        func capture(_ filename: String) async throws {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
            guard let targetView = window.contentView?.superview ?? window.contentView else {
                Issue.record("Missing view to capture \(filename)")
                return
            }
            targetView.layoutSubtreeIfNeeded()
            let bounds = targetView.bounds
            let rep = try #require(targetView.bitmapImageRepForCachingDisplay(in: bounds))
            targetView.cacheDisplay(in: bounds, to: rep)
            let data = try #require(rep.representation(using: .png, properties: [:]))
            try data.write(to: outDir.appendingPathComponent(filename))
        }

        func selectAndWait(_ stockID: String) async throws {
            let needsRender = (inspector.renderedPhotoStockID != stockID)
            let beforePhoto = inspector.photoRenderCount
            state.selectedID = stockID
            try await app.wait("stock \(stockID) rendered", seconds: 60) {
                inspector.renderedPhotoStockID == stockID
                    && (!needsRender || inspector.photoRenderCount > beforePhoto)
                    && inspector.grainCache[stockID] != nil
                    && inspector.grainImage != nil
                    && inspector.structureImage != nil
            }
            try await Task.sleep(for: .milliseconds(150))
        }

        let portraID = model.loadedStocks.contains { $0.profile.id == "portra_400" } ? "portra_400" : noDescID
        let trixID = model.loadedStocks.contains { $0.profile.id == "trix_400" } ? "trix_400" : longNameID

        // 01: Panel shown, color negative with loaded photo.
        try await selectAndWait(portraID)
        try await capture("01-shown.png")

        // 02: Panel hidden (let StockWindowFrameSynchronizer resize 820 -> 440).
        model.stockSettings.showInspector = false
        try await app.wait("inspector deactivated and window shrunk") {
            !inspector.isActive && window.frame.width <= StockWindowGeometry.hiddenWidth + 1
        }
        try await capture("02-hidden.png")

        // Restore shown (let StockWindowFrameSynchronizer resize 440 -> 820, never double-adding to 1180).
        model.stockSettings.showInspector = true
        try await app.wait("inspector reactivated and window grown") {
            inspector.isActive && window.frame.width >= StockWindowGeometry.shownMinWidth
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(abs(window.frame.width - StockWindowGeometry.shownWidth) <= 1, "expected 820, got \(window.frame.width)")

        // 03: Long film name.
        try await selectAndWait(longNameID)
        try await capture("03-long-name.png")

        // 04: Black & white film (Tri-X 400).
        try await selectAndWait(trixID)
        try await capture("04-bw.png")

        // 05: Portrait photo (400x600).
        let portraitURL = app.dir.appendingPathComponent("portrait.tif")
        try ImageExporter.export(
            RawLoader.makeSyntheticChart(width: 400, height: 600, colorSpace: .linearDisplayP3),
            to: portraitURL
        )
        let beforePortrait = inspector.photoRenderCount
        try await app.open(portraitURL)
        state.selectedID = portraID
        try await app.wait("portrait rendered", seconds: 60) {
            inspector.renderedPhotoStockID == portraID && inspector.photoRenderCount > beforePortrait
        }
        try await capture("05-portrait.png")

        // 06: No photo open (synthetic chart).
        let beforeNoPhoto = inspector.photoRenderCount
        model.library.setTab(.lightTable)
        model.library.select([], focus: nil)
        try await app.wait("synthetic chart rendered", seconds: 60) {
            inspector.renderedPhotoStockID == portraID && inspector.photoRenderCount > beforeNoPhoto
        }
        try await capture("06-no-photo.png")

        // 07: Film without a description (Description card omitted).
        try await selectAndWait(noDescID)
        try await capture("07-no-description.png")

        // 08: Default film selected (no compare hint, disabled switch).
        try await selectAndWait(model.defaultStockID)
        try await capture("08-default-film.png")

        // 09: Locked (agent session active -> amber banner, panel readable, switch disabled).
        try await selectAndWait(portraID)
        model.agent.isAllowed = true
        model.agent.hasOpenDialog = { false }
        let client = UUID()
        let start = await model.agent.call("start_session", [:], from: client)
        try #require(!start.isError, "\(start.text)")
        try await capture("09-locked.png")
        let finish = await model.agent.call("finish_session", [:], from: client)
        try #require(!finish.isError, "\(finish.text)")

        // Scroll the inspector's right-hand ScrollView to the bottom so expanded Curves & Source cards are fully visible.
        func scrollRightPaneToBottom() {
            guard let root = window.contentView else { return }
            func findScrollViews(in view: NSView) -> [NSScrollView] {
                var result: [NSScrollView] = []
                if let sv = view as? NSScrollView { result.append(sv) }
                for sub in view.subviews { result.append(contentsOf: findScrollViews(in: sub)) }
                return result
            }
            let rightMost = findScrollViews(in: root).max { a, b in
                a.convert(a.bounds, to: root).minX < b.convert(b.bounds, to: root).minX
            }
            if let sv = rightMost, let doc = sv.documentView {
                let maxY = max(0, doc.bounds.height - sv.contentView.bounds.height)
                sv.contentView.scroll(to: NSPoint(x: 0, y: doc.isFlipped ? maxY : 0))
                sv.reflectScrolledClipView(sv.contentView)
            }
        }

        // 10: Curves & Source expanded on color negative (with split description -> look + source notes).
        state.showCurves = true
        state.showSource = true
        try await selectAndWait(splitDescID)
        try await Task.sleep(for: .milliseconds(150))
        scrollRightPaneToBottom()
        try await capture("10-curves-source-expanded.png")

        // 11: Curves expanded on B&W (single curve line).
        state.showSource = false
        try await selectAndWait(trixID)
        try await Task.sleep(for: .milliseconds(150))
        scrollRightPaneToBottom()
        try await capture("11-bw-curves-expanded.png")
    }
}
}

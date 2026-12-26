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
        remjetRemoved: Bool? = nil,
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
        profile.remjetRemoved = remjetRemoved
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
        remjetRemoved: Bool? = nil,
        clearDescription: Bool = false,
        description: String? = nil,
        author: String? = nil,
        license: String? = nil,
        crystalsPerSqUm: [Double]? = [8.0, 6.0, 4.0],
        cloudRadiusUm: [Double]? = nil,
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
        if let remjetRemoved {
            json["remjetRemoved"] = remjetRemoved
        } else {
            json.removeValue(forKey: "remjetRemoved")
        }
        if clearDescription {
            json.removeValue(forKey: "description")
        } else if let description {
            json["description"] = description
        }
        if let author { json["author"] = author }
        if let license { json["license"] = license }
        if let crystalsPerSqUm, var grain = json["grain"] as? [String: Any] {
            grain["crystalsPerSqUm"] = crystalsPerSqUm
            if let cloudRadiusUm { grain["cloudRadiusUm"] = cloudRadiusUm }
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
            defaultFilmName: "Liminal 640T (Vision3 500T)",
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

        // Marked stock with omitted hasRemjet and low halation still resolves to false.
        let markedLowHalation = try makeStock(kind: .colorNegative, hasRemjet: nil, remjetRemoved: true, halationRed: 0.01, in: app)
        #expect(StockInspectorPresentation.hasRemjet(markedLowHalation) == false)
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
        let relaunchedApp = try await TestApp(reusing: app)
        let relaunched = relaunchedApp.model
        #expect(relaunched.stockSettings.showInspector == false)

        // Toggling the panel view is still allowed while an agent holds the lock.
        let lockPhoto = try relaunchedApp.photo("agent_lock.tif", width: 600, height: 40)
        let lockID = try await relaunchedApp.open(lockPhoto)
        if let i = relaunched.frames.firstIndex(where: { $0.id == lockID }) {
            relaunched.frames[i].agentMayEdit = true
        }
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
        if let i = model.frames.firstIndex(where: { $0.fileRef != nil }) {
            model.frames[i].agentMayEdit = true
        }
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

    @Test func stockGroupPlacesRemjetRemovedInCinemaAndAerocolorInColorNegative() async throws {
        let app = try await TestApp()
        let liminalStock = try #require(app.model.stocks.first { $0.id == liminal })
        #expect(StockGroup(liminalStock) == .cinema)
        #expect(StockGroup(liminalStock).tag == "CINE")

        let markedNoHasRemjet = try makeStock(kind: .colorNegative, hasRemjet: nil, remjetRemoved: true, halationRed: 0.01, in: app)
        #expect(StockGroup(markedNoHasRemjet) == .cinema)

        let aerocolorLike = try makeStock(kind: .colorNegative, hasRemjet: false, remjetRemoved: nil, halationRed: 0.14, in: app)
        #expect(StockGroup(aerocolorLike) == .colorNegative)
    }

    // MARK: - Remjet-removed B2 unit tests

    @Test func remjetRemovedFactsMatchSpec() async throws {
        let app = try await TestApp()

        // Marked film with explicit hasRemjet = false.
        let marked = try makeStock(
            name: "Liminal 640T (Vision3 500T)",
            kind: .colorNegative,
            hasRemjet: false,
            remjetRemoved: true,
            halationRed: 0.36,
            in: app
        )
        let pMarked = StockInspectorPresentation.make(
            film: marked, defaultFilmName: "Kodak Portra 400", isDefault: false, photoCount: 0
        )
        #expect(pMarked.remjetRemoved == true)
        #expect(pMarked.facts.first { $0.label == "Remjet" }?.value == "Removed")

        // Marked film with omitted hasRemjet and low halation.
        let markedOmitted = try makeStock(
            name: "Liminal Low Halation",
            kind: .colorNegative,
            hasRemjet: nil,
            remjetRemoved: true,
            halationRed: 0.01,
            in: app
        )
        let pMarkedOmitted = StockInspectorPresentation.make(
            film: markedOmitted, defaultFilmName: "Kodak Portra 400", isDefault: false, photoCount: 0
        )
        #expect(pMarkedOmitted.remjetRemoved == true)
        #expect(pMarkedOmitted.facts.first { $0.label == "Remjet" }?.value == "Removed")

        // Unmarked cinema film with hasRemjet = true.
        let cine = try makeStock(
            name: "Kodak Vision3 500T",
            kind: .colorNegative,
            hasRemjet: true,
            remjetRemoved: nil,
            halationRed: 0.02,
            in: app
        )
        let pCine = StockInspectorPresentation.make(
            film: cine, defaultFilmName: "Kodak Portra 400", isDefault: false, photoCount: 0
        )
        #expect(pCine.remjetRemoved == false)
        #expect(pCine.facts.first { $0.label == "Remjet" }?.value == "Yes")

        // Unmarked high-halation color negative (Aerocolor IV style).
        let aero = try makeStock(
            name: "Kodak Aerocolor IV",
            kind: .colorNegative,
            hasRemjet: false,
            remjetRemoved: nil,
            halationRed: 0.14,
            in: app
        )
        let pAero = StockInspectorPresentation.make(
            film: aero, defaultFilmName: "Kodak Portra 400", isDefault: false, photoCount: 0
        )
        #expect(pAero.remjetRemoved == false)
        #expect(pAero.facts.first { $0.label == "Remjet" }?.value == "No")

        // B&W film omits Remjet row whether marked or unmarked.
        let bwMarked = try makeStock(
            name: "Mono Marked",
            kind: .bwNegative,
            hasRemjet: false,
            remjetRemoved: true,
            in: app
        )
        let pBWMarked = StockInspectorPresentation.make(
            film: bwMarked, defaultFilmName: "Kodak Portra 400", isDefault: false, photoCount: 0
        )
        #expect(pBWMarked.facts.first { $0.label == "Remjet" } == nil)
        #expect(pBWMarked.facts.first { $0.label == "Balance" } == nil)

        let bwUnmarked = try makeStock(
            name: "Mono Unmarked",
            kind: .bwNegative,
            hasRemjet: false,
            remjetRemoved: nil,
            in: app
        )
        let pBWUnmarked = StockInspectorPresentation.make(
            film: bwUnmarked, defaultFilmName: "Kodak Portra 400", isDefault: false, photoCount: 0
        )
        #expect(pBWUnmarked.facts.first { $0.label == "Remjet" } == nil)
        #expect(pBWUnmarked.facts.first { $0.label == "Balance" } == nil)
    }

    @Test func searchMatchesRemjetRemovedWithoutMatchingDescriptions() async throws {
        let app = try await TestApp()
        let model = app.model

        let markedURL = try makeStockFile(
            id: "test_b2_marked",
            name: "Liminal Test 320D",
            hasRemjet: false,
            remjetRemoved: true,
            description: "Cinema negative with warm glow.",
            in: app
        )
        let portraURL = try makeStockFile(
            id: "test_b2_portra",
            name: "Kodak Portra 400",
            hasRemjet: false,
            remjetRemoved: nil,
            description: "Neutral portraits with fine grain.",
            in: app
        )
        let mentioningURL = try makeStockFile(
            id: "test_b2_mentions",
            name: "Gold Test 200",
            hasRemjet: false,
            remjetRemoved: nil,
            description: "Velvety shadows, warmer than Portra, unlike remjet films.",
            in: app
        )
        model.importAddons(urls: [markedURL, portraURL, mentioningURL], mayApply: false)
        // Isolate from stocks earlier tests imported into AddonLibrary.shared.
        let keepIDs: Set<String> = [liminal, "test_b2_marked", "test_b2_portra", "test_b2_mentions"]
        model.loadedStocks.removeAll { !keepIDs.contains($0.profile.id) }

        let markedIDs = Set(model.loadedStocks.filter { $0.profile.remjetRemoved == true }.map(\.profile.id))
        #expect(markedIDs.contains(liminal))
        #expect(markedIDs.contains("test_b2_marked"))
        #expect(!markedIDs.contains("test_b2_mentions"))

        func foundIDs(_ query: String) -> Set<String> {
            Set(model.stockWindowGroups(search: query).flatMap(\.stocks).map(\.profile.id))
        }

        #expect(foundIDs("remjet") == markedIDs)
        #expect(foundIDs("RJ") == markedIDs)
        #expect(foundIDs("rj") == markedIDs)
        #expect(foundIDs("remjet removed") == markedIDs)
        #expect(foundIDs("portra") == ["test_b2_portra"])
        #expect(foundIDs("velvety") == ["test_b2_mentions"])
    }

    @Test func rowAccessibilityLabelOrdersBadgeSlowAndNotes() async throws {
        let app = try await TestApp()

        var markedSlow = try makeStock(
            name: "Liminal 640T (Vision3 500T)",
            kind: .colorNegative,
            hasRemjet: false,
            remjetRemoved: true,
            in: app
        )
        markedSlow.grain.crystalsPerSqUm = [45.0, 40.0, 30.0]
        #expect(markedSlow.isSlowToDevelop)
        #expect(
            StockWindowView.rowAccessibilityLabel(film: markedSlow, notes: ["Default", "3 photos"])
                == "Liminal 640T (Vision3 500T), remjet removed, slow to develop, Default, 3 photos"
        )

        var markedFast = markedSlow
        markedFast.grain.crystalsPerSqUm = [8.0, 6.0, 4.0]
        #expect(!markedFast.isSlowToDevelop)
        #expect(
            StockWindowView.rowAccessibilityLabel(film: markedFast, notes: [])
                == "Liminal 640T (Vision3 500T), remjet removed"
        )

        var unmarkedSlow = markedSlow
        unmarkedSlow.name = "Kodak Vision3 500T"
        unmarkedSlow.hasRemjet = true
        unmarkedSlow.remjetRemoved = nil
        #expect(unmarkedSlow.isSlowToDevelop)
        #expect(
            StockWindowView.rowAccessibilityLabel(film: unmarkedSlow, notes: [])
                == "Kodak Vision3 500T, slow to develop"
        )
    }

    // MARK: - B2 screenshot capture (opt-in via LATENT_CAPTURE_REMJET_B2_SHOTS)

    private static func captureWindow2x(_ window: NSWindow, to url: URL) throws {
        window.displayIfNeeded()
        if let targetView = window.contentView?.superview ?? window.contentView {
            targetView.layoutSubtreeIfNeeded()
            targetView.displayIfNeeded()
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))

        // macOS 26 Liquid Glass returns transparent images from cacheDisplay, so capture live windows with screencapture.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), url.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "screencapture failed with exit \(process.terminationStatus) for \(url.lastPathComponent)")
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        #expect(size > 1024, "Captured empty or tiny image (\(size) bytes) for \(url.lastPathComponent)")
    }

    @Test func captureRemjetB2Screenshots() async throws {
        guard let outputPath = ProcessInfo.processInfo.environment["LATENT_CAPTURE_REMJET_B2_SHOTS"], !outputPath.isEmpty else {
            return
        }
        let outDir = URL(fileURLWithPath: outputPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        _ = NSApplication.shared
        let app = try await TestApp()
        let model = app.model
        let inspector = model.stockInspector
        inspector.debounceSeconds = 0.02

        let starterDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Packs/KodakStarterPack/Stocks", isDirectory: true)
        let starterFiles = (try? FileManager.default.contentsOfDirectory(at: starterDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "latentstock" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }) ?? []

        let longID = "test_b2_shot_long_slow"
        let markedOnID = "test_b2_shot_marked_on"
        let markedOffID = "test_b2_shot_marked_off"

        let longURL = try makeStockFile(
            id: longID,
            name: "Liminal 640T Very Long Cinema Film Name (Vision3 500T Special)",
            kind: "colorNegative",
            iso: 640,
            balancedKelvin: 3200,
            hasRemjet: false,
            remjetRemoved: true,
            description: "Warm shadows and red-orange halation around bright lights. Made from Vision3 500T without remjet.",
            author: "Latent test fixture",
            license: "MIT",
            crystalsPerSqUm: [16.0, 12.0, 10.0],
            cloudRadiusUm: [0.4, 0.35, 0.3],
            in: app
        )
        let markedOnURL = try makeStockFile(
            id: markedOnID,
            name: "Liminal 320D",
            kind: "colorNegative",
            iso: 320,
            balancedKelvin: 5500,
            hasRemjet: false,
            remjetRemoved: true,
            description: "Balanced daylight cinema stock with a red-orange glow around specular highlights.",
            author: "Latent test fixture",
            license: "MIT",
            crystalsPerSqUm: [8.0, 6.0, 4.0],
            in: app
        )
        let markedOffURL = try makeStockFile(
            id: markedOffID,
            name: "Liminal 400T",
            kind: "colorNegative",
            iso: 400,
            balancedKelvin: 3200,
            hasRemjet: false,
            remjetRemoved: true,
            description: "Muted tungsten cinema stock with removed remjet backing.",
            author: "Latent test fixture",
            license: "MIT",
            crystalsPerSqUm: [8.0, 6.0, 4.0],
            in: app
        )

        model.importAddons(urls: starterFiles + [longURL, markedOnURL, markedOffURL], mayApply: false)
        // Isolate screenshot list from any stocks other tests imported into AddonLibrary.shared.
        let starterIDs = Set(starterFiles.map { $0.deletingPathExtension().lastPathComponent })
        let keepIDs = starterIDs.union(["liminal_640t", longID, markedOnID, markedOffID])
        model.loadedStocks.removeAll { !keepIDs.contains($0.profile.id) }
        // Turn one marked film off so the dimmed badge and name are visible, and make the long film default.
        model.setStock(markedOffID, enabled: false)
        model.makeDefaultStock(longID)
        let longStock = try #require(model.loadedStocks.first { $0.profile.id == longID })
        #expect(longStock.profile.isSlowToDevelop)

        // Open a real photo if available plus a second photo, and assign both to the long-name film so "2 photos" shows.
        let flowersURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("samples/sampleFlowers.ARW")
        let photo1URL: URL
        if FileManager.default.fileExists(atPath: flowersURL.path) {
            photo1URL = flowersURL
        } else {
            photo1URL = try app.photo("b2_shot_1.tif", width: 800, height: 533)
        }
        let photo2URL = try app.photo("b2_shot_2.tif", width: 600, height: 400)
        let frame1 = try await app.open(photo1URL)
        let frame2 = try await app.open(photo2URL)
        let longItem = try #require(model.filmStripItems.first { $0.id == "stock:\(longID)" })
        model.library.setTab(.lightTable)
        model.library.select([frame1, frame2], focus: frame1)
        model.library.applyFilm(longItem)
        model.library.openInDarkroom(frame1)
        model.library.setTab(.darkroom)
        try await app.wait("frames assigned to long stock", seconds: 15) {
            !model.isLoadingFrame && (model.library.photosByStockID[longID] ?? 0) >= 2
        }

        let maxScreenHeight = NSScreen.main?.visibleFrame.height ?? 900
        let windowHeight = min(880, maxScreenHeight - 40)
        let state = StockWindowState()
        model.stockSettings.showInspector = false
        let window = makeWindow(model: model, state: state, width: StockWindowGeometry.hiddenMinWidth, height: windowHeight)
        window.setFrameOrigin(NSPoint(x: 80, y: 40))
        defer { window.close() }
        try await app.wait("stock window appeared", seconds: 15) { state.isOpen }

        func scrollLeftPaneToBottom() {
            guard let root = window.contentView else { return }
            func findScrollViews(in view: NSView) -> [NSScrollView] {
                var result: [NSScrollView] = []
                if let sv = view as? NSScrollView { result.append(sv) }
                for sub in view.subviews { result.append(contentsOf: findScrollViews(in: sub)) }
                return result
            }
            let leftMost = findScrollViews(in: root).min { a, b in
                a.convert(a.bounds, to: root).minX < b.convert(b.bounds, to: root).minX
            }
            if let sv = leftMost, let doc = sv.documentView {
                let maxY = max(0, doc.bounds.height - sv.contentView.bounds.height)
                sv.contentView.scroll(to: NSPoint(x: 0, y: doc.isFlipped ? maxY : 0))
                sv.reflectScrolledClipView(sv.contentView)
            }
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
            try await Task.sleep(for: .milliseconds(200))
        }

        // 1. 420pt wide, inspector hidden, Cinema group visible with long+Slow+Default+photos, marked ON, marked OFF, unmarked.
        window.setContentSize(NSSize(width: StockWindowGeometry.hiddenMinWidth, height: windowHeight))
        state.selectedID = markedOnID
        try await Task.sleep(for: .milliseconds(250))
        scrollLeftPaneToBottom()
        try Self.captureWindow2x(window, to: outDir.appendingPathComponent("stock-window-420.png"))

        // Show inspector and size cleanly to 820pt.
        model.stockSettings.showInspector = true
        try await app.wait("inspector activated") { inspector.isActive }
        window.setContentSize(NSSize(width: StockWindowGeometry.shownWidth, height: windowHeight))
        try await Task.sleep(for: .milliseconds(250))

        // 2. 820pt wide, marked film selected (red 22% card + 30pt badge + Remjet: Removed).
        try await selectAndWait(markedOnID)
        scrollLeftPaneToBottom()
        try Self.captureWindow2x(window, to: outDir.appendingPathComponent("stock-window-820-marked.png"))

        // 3. 820pt wide, unmarked film selected (portra_400, no red card, Remjet: No).
        let portraID = model.loadedStocks.contains { $0.profile.id == "portra_400" } ? "portra_400" : "ektachrome_e100"
        try await selectAndWait(portraID)
        scrollLeftPaneToBottom()
        try Self.captureWindow2x(window, to: outDir.appendingPathComponent("stock-window-820-unmarked.png"))

        // 4. 820pt wide, long-name marked+Slow+Default+photos film selected.
        try await selectAndWait(longID)
        scrollLeftPaneToBottom()
        try Self.captureWindow2x(window, to: outDir.appendingPathComponent("stock-window-820-long-row.png"))

        // 5. 820pt wide, agent session active (locked amber banner, switches disabled, marked film selected).
        try await selectAndWait(markedOnID)
        scrollLeftPaneToBottom()
        if let i = model.frames.firstIndex(where: { $0.fileRef != nil }) {
            model.frames[i].agentMayEdit = true
        }
        model.agent.isAllowed = true
        model.agent.hasOpenDialog = { false }
        let client = UUID()
        let start = await model.agent.call("start_session", [:], from: client)
        try #require(!start.isError, "\(start.text)")
        try await Task.sleep(for: .milliseconds(250))
        try Self.captureWindow2x(window, to: outDir.appendingPathComponent("stock-window-820-locked.png"))
        let finish = await model.agent.call("finish_session", [:], from: client)
        try #require(!finish.isError, "\(finish.text)")
    }
}
}

import AgentLink
import AppKit
@testable import FilmSimCore
import Foundation
import SwiftUI
import Testing
@testable import Latent

/// Stock inspector panel presentation, window geometry, and persistence (docs/specs/stock-inspector.md §3, §5 A2).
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
        hasRemjet: Bool? = nil,
        remjetRemoved: Bool? = nil,
        description: String? = nil,
        in app: TestApp
    ) throws -> URL {
        let url = app.dir.appendingPathComponent("\(id).latentstock")
        try AddonLibrary.shared.exportStockTemplate(from: liminal, to: url)
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["id"] = id
        json["name"] = name
        if let hasRemjet { json["hasRemjet"] = hasRemjet }
        if let remjetRemoved {
            json["remjetRemoved"] = remjetRemoved
        } else {
            json.removeValue(forKey: "remjetRemoved")
        }
        if let description { json["description"] = description }
        if var grain = json["grain"] as? [String: Any] {
            grain["crystalsPerSqUm"] = [8.0, 6.0, 4.0]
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
}
}

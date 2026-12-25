import AppKit
import CoreGraphics
import FilmSimCore
import Foundation
import SwiftUI
import Testing
@testable import Latent

extension WorkSafetyTests {
    @MainActor @Suite struct RemjetBadgeTests {
        private func makeStockFile(
            id: String,
            name: String,
            hasRemjet: Bool,
            remjetRemoved: Bool?,
            halationR: Double,
            in app: TestApp
        ) throws -> URL {
            let url = app.dir.appendingPathComponent("\(id).latentstock")
            try AddonLibrary.shared.exportStockTemplate(from: "liminal_640t", to: url)
            var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            json["id"] = id
            json["name"] = name
            json["hasRemjet"] = hasRemjet
            if let remjetRemoved {
                json["remjetRemoved"] = remjetRemoved
            } else {
                json.removeValue(forKey: "remjetRemoved")
            }
            if var optics = json["optics"] as? [String: Any] {
                optics["halationStrength"] = [halationR, 0.02, 0.0]
                json["optics"] = optics
            }
            try JSONSerialization.data(withJSONObject: json, options: .sortedKeys).write(to: url)
            return url
        }

        private func makeRecipeFile(id: String, name: String, stockID: String, in app: TestApp) throws -> URL {
            let url = app.dir.appendingPathComponent("\(id).latentrecipe")
            try JSONEncoder().encode(DarkroomRecipe(id: id, name: name, stockID: stockID, seed: 1)).write(to: url)
            return url
        }

        // MARK: - Unit tests

        @Test func stripItemsMarkRemjetRemovedStocksAndRecipes() async throws {
            let app = try await TestApp()
            let model = app.model

            let markedID = "test_badge_marked"
            let aeroID = "test_badge_aero_like"
            let cineID = "test_badge_cine_remjet"
            let markedURL = try makeStockFile(
                id: markedID, name: "Liminal Test 320D", hasRemjet: false, remjetRemoved: true, halationR: 0.36, in: app
            )
            // High halation without remjetRemoved must never be guessed as remjet-removed.
            let aeroURL = try makeStockFile(
                id: aeroID, name: "Aerocolor Like", hasRemjet: false, remjetRemoved: nil, halationR: 0.14, in: app
            )
            let cineURL = try makeStockFile(
                id: cineID, name: "Cine With Remjet", hasRemjet: true, remjetRemoved: nil, halationR: 0.02, in: app
            )
            let markedRecipeURL = try makeRecipeFile(id: "test_badge_r_marked", name: "Marked Recipe", stockID: markedID, in: app)
            let unmarkedRecipeURL = try makeRecipeFile(id: "test_badge_r_unmarked", name: "Unmarked Recipe", stockID: aeroID, in: app)
            let missingRecipeURL = try makeRecipeFile(id: "test_badge_r_missing", name: "Missing Recipe", stockID: "no_such_stock_id", in: app)

            model.importAddons(
                urls: [markedURL, aeroURL, cineURL, markedRecipeURL, unmarkedRecipeURL, missingRecipeURL],
                mayApply: false
            )

            func byID(_ items: [FilmStripItem]) -> [String: FilmStripItem] {
                Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            }

            let allItems = byID(model.stripItems(for: model.loadedStocks))
            #expect(allItems["stock:liminal_640t"]?.remjetRemoved == true)
            #expect(allItems["stock:\(markedID)"]?.remjetRemoved == true)
            #expect(allItems["stock:\(aeroID)"]?.remjetRemoved == false)
            #expect(allItems["stock:\(cineID)"]?.remjetRemoved == false)
            #expect(allItems["recipe:test_badge_r_marked"]?.remjetRemoved == true)
            #expect(allItems["recipe:test_badge_r_unmarked"]?.remjetRemoved == false)
            #expect(allItems["recipe:test_badge_r_missing"]?.remjetRemoved == false)

            let enabledItems = byID(model.filmStripItems)
            #expect(enabledItems["stock:liminal_640t"]?.remjetRemoved == true)
            #expect(enabledItems["stock:\(markedID)"]?.remjetRemoved == true)
            #expect(enabledItems["stock:\(aeroID)"]?.remjetRemoved == false)
            #expect(enabledItems["recipe:test_badge_r_marked"]?.remjetRemoved == true)
            #expect(enabledItems["recipe:test_badge_r_unmarked"]?.remjetRemoved == false)
            #expect(enabledItems["recipe:test_badge_r_missing"]?.remjetRemoved == false)

            // Disabling the marked film removes its stock cell, but a recipe referencing it stays marked.
            model.setStock(markedID, enabled: false)
            let afterDisable = byID(model.filmStripItems)
            #expect(afterDisable["stock:\(markedID)"] == nil)
            #expect(afterDisable["recipe:test_badge_r_marked"]?.remjetRemoved == true)
            #expect(byID(model.stripItems(for: []))["recipe:test_badge_r_marked"]?.remjetRemoved == true)
        }

        @Test func lettersAreCentredByTheirOutline() {
            let box = RemjetBadge.letters.boundingRect
            #expect(abs(box.midX) < 0.001 && abs(box.midY) < 0.001)
            #expect(abs(box.height - 1) < 0.001 && box.width > 1.2)
        }

        @Test func tooltipAndAccessibilityLabelIncludeRemjetNoteOnlyWhenMarked() {
            #expect(RemjetBadge.tooltip == "Remjet removed")
            #expect(RemjetBadge.accessibilityText == "remjet removed")
            #expect(RemjetBadge.red == Color(red: 0.86, green: 0.15, blue: 0.13))

            let markedStock = FilmStripItem(
                id: "stock:m", title: "Liminal 640T (Vision3 500T)", group: .stock(.cinema),
                kind: .stock(id: "m", fileURL: nil), remjetRemoved: true
            )
            let unmarkedStock = FilmStripItem(
                id: "stock:u", title: "Kodak Vision3 250D 5207", group: .stock(.cinema),
                kind: .stock(id: "u", fileURL: nil), remjetRemoved: false
            )
            let markedRecipe = FilmStripItem(
                id: "recipe:rm", title: "Neon Night", group: .recipes,
                kind: .recipe(DarkroomRecipe(id: "rm", name: "Neon Night", stockID: "m"), fileURL: nil), remjetRemoved: true
            )
            let unmarkedRecipe = FilmStripItem(
                id: "recipe:ru", title: "Daylight Print", group: .recipes,
                kind: .recipe(DarkroomRecipe(id: "ru", name: "Daylight Print", stockID: "u"), fileURL: nil)
            )

            #expect(FilmStripView.tooltip(for: markedStock) == "Liminal 640T (Vision3 500T)\nRemjet removed")
            #expect(FilmStripView.tooltip(for: unmarkedStock) == "Kodak Vision3 250D 5207")
            #expect(FilmStripView.tooltip(for: markedRecipe) == "Neon Night\nRemjet removed")
            #expect(FilmStripView.tooltip(for: unmarkedRecipe) == "Daylight Print")

            #expect(FilmStripView.accessibilityLabel(for: markedStock) == "Liminal 640T (Vision3 500T), remjet removed")
            #expect(FilmStripView.accessibilityLabel(for: unmarkedStock) == "Kodak Vision3 250D 5207")
            #expect(FilmStripView.accessibilityLabel(for: markedRecipe) == "Neon Night, remjet removed")
            #expect(FilmStripView.accessibilityLabel(for: unmarkedRecipe) == "Daylight Print")
        }

        // MARK: - Screenshot capture (opt-in via LATENT_CAPTURE_REMJET_B1_SHOTS)

        private static func srgbToLinear(_ value: UInt8) -> Float {
            let c = Double(value) / 255.0
            let lin = c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            return Float(lin)
        }

        private static func makeSolidPhoto(hex: (UInt8, UInt8, UInt8), name: String, in app: TestApp) throws -> URL {
            let width = 600
            let height = 400
            let r = srgbToLinear(hex.0)
            let g = srgbToLinear(hex.1)
            let b = srgbToLinear(hex.2)
            var pixels = [Float](repeating: 0, count: width * height * 4)
            for i in stride(from: 0, to: pixels.count, by: 4) {
                pixels[i] = r
                pixels[i + 1] = g
                pixels[i + 2] = b
                pixels[i + 3] = 1
            }
            let image = LinearImage(width: width, height: height, colorSpace: .linearSRGB, pixels: pixels)
            let url = app.dir.appendingPathComponent(name)
            try ImageExporter.export(image, to: url)
            return url
        }

        private static func writePNG(_ image: CGImage, to url: URL) throws {
            let rep = NSBitmapImageRep(cgImage: image)
            let data = try #require(rep.representation(using: .png, properties: [:]))
            try data.write(to: url)
        }

        private static func renderView2x<V: View>(_ view: V) throws -> CGImage {
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2.0
            return try #require(renderer.cgImage)
        }

        private static func hasVisibleContent(_ rep: NSBitmapImageRep) -> Bool {
            for y in stride(from: 0, to: rep.pixelsHigh, by: max(1, rep.pixelsHigh / 20)) {
                for x in stride(from: 0, to: rep.pixelsWide, by: max(1, rep.pixelsWide / 40)) {
                    if let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.05 {
                        return true
                    }
                }
            }
            return false
        }

        private static func captureWindow2x(_ window: NSWindow, to url: URL) throws {
            window.displayIfNeeded()
            if let targetView = window.contentView?.superview ?? window.contentView {
                targetView.layoutSubtreeIfNeeded()
                targetView.displayIfNeeded()
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))

            // macOS 26 Liquid Glass (`.glassEffect`) causes `cacheDisplay` and `layer.render(in:)`
            // to return transparent images, so capture the live window directly with `screencapture`.
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l", String(window.windowNumber), url.path]
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "screencapture failed with exit \(process.terminationStatus) for \(url.lastPathComponent)")
            if let img = NSImage(contentsOf: url), let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                #expect(hasVisibleContent(rep), "Captured empty image for \(url.lastPathComponent)")
            } else {
                Issue.record("Failed to read captured image for \(url.lastPathComponent)")
            }
        }

        @Test func captureB1Screenshots() async throws {
            guard let outputPath = ProcessInfo.processInfo.environment["LATENT_CAPTURE_REMJET_B1_SHOTS"], !outputPath.isEmpty else {
                return
            }
            let outDir = URL(fileURLWithPath: outputPath, isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

            // 1. Individual 2x badge rasters.
            for h in [15, 16, 30] {
                let img = try Self.renderView2x(RemjetBadge(height: CGFloat(h)).padding(6))
                try Self.writePNG(img, to: outDir.appendingPathComponent("badge-\(h)pt-2x.png"))
            }

            // 2. Badge sheet at true 2x over dark, bright, and red swatches.
            let swatches: [(String, Color)] = [
                ("Dark #222428", Color(red: 0x22 / 255.0, green: 0x24 / 255.0, blue: 0x28 / 255.0)),
                ("Bright #EAEAEA", Color(red: 0xEA / 255.0, green: 0xEA / 255.0, blue: 0xEA / 255.0)),
                ("Red #D82520", Color(red: 0xD8 / 255.0, green: 0x25 / 255.0, blue: 0x20 / 255.0))
            ]
            let heights: [CGFloat] = [15, 16, 30]

            let sheet = VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 16) {
                    Text("")
                        .frame(width: 110, alignment: .leading)
                    ForEach(heights, id: \.self) { h in
                        Text("\(Int(h))pt @ 2x")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 96)
                    }
                }
                ForEach(swatches, id: \.0) { label, bg in
                    HStack(spacing: 16) {
                        Text(label)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(width: 110, alignment: .leading)
                        ForEach(heights, id: \.self) { h in
                            ZStack {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(bg)
                                    .frame(width: 96, height: 52)
                                RemjetBadge(height: h)
                            }
                        }
                    }
                }
            }
            .padding(20)
            .background(Color(red: 0.11, green: 0.11, blue: 0.13))
            try Self.writePNG(try Self.renderView2x(sheet), to: outDir.appendingPathComponent("badge-sheet-2x.png"))

            // 3. 8x nearest-neighbor magnification of the exact 2x rasters.
            let cellZoom = 8
            let gap = 24
            let headerH = 28
            let labelW = 140
            var rowImages: [[CGImage]] = []
            var colMaxW: [Int] = Array(repeating: 0, count: heights.count)
            var rowMaxH: [Int] = Array(repeating: 0, count: swatches.count)
            for (rIdx, (_, bg)) in swatches.enumerated() {
                var row: [CGImage] = []
                for (cIdx, h) in heights.enumerated() {
                    let pad: CGFloat = 3
                    let tile = RemjetBadge(height: h)
                        .padding(pad)
                        .background(bg)
                    let cg = try Self.renderView2x(tile)
                    row.append(cg)
                    colMaxW[cIdx] = max(colMaxW[cIdx], cg.width * cellZoom)
                    rowMaxH[rIdx] = max(rowMaxH[rIdx], cg.height * cellZoom)
                }
                rowImages.append(row)
            }
            let totalW = labelW + gap + colMaxW.reduce(0, +) + gap * (heights.count - 1) + gap
            let totalH = gap + headerH + rowMaxH.reduce(0, +) + gap * (swatches.count - 1) + gap
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = try #require(CGContext(
                data: nil,
                width: totalW,
                height: totalH,
                bitsPerComponent: 8,
                bytesPerRow: totalW * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(CGColor(srgbRed: 0.11, green: 0.11, blue: 0.13, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))
            ctx.interpolationQuality = .none

            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 16, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            var curX = labelW + gap
            for (cIdx, h) in heights.enumerated() {
                let s = "\(Int(h))pt (8x of 2x)"
                s.draw(at: NSPoint(x: curX, y: totalH - gap - 22), withAttributes: titleAttrs)
                curX += colMaxW[cIdx] + gap
            }
            var curTop = gap + headerH
            for (rIdx, (label, _)) in swatches.enumerated() {
                let rowH = rowMaxH[rIdx]
                let drawY = totalH - curTop - rowH / 2 - 10
                label.draw(at: NSPoint(x: 18, y: drawY), withAttributes: titleAttrs)
                var x = labelW + gap
                for (cIdx, cg) in rowImages[rIdx].enumerated() {
                    let w = cg.width * cellZoom
                    let h = cg.height * cellZoom
                    let rect = CGRect(
                        x: x + (colMaxW[cIdx] - w) / 2,
                        y: totalH - curTop - rowH + (rowH - h) / 2,
                        width: w,
                        height: h
                    )
                    ctx.draw(cg, in: rect)
                    x += colMaxW[cIdx] + gap
                }
                curTop += rowH + gap
            }
            NSGraphicsContext.restoreGraphicsState()
            let magImage = try #require(ctx.makeImage())
            try Self.writePNG(magImage, to: outDir.appendingPathComponent("badge-magnified.png"))

            // 4. Film strip screenshots (Darkroom & Light Table).
            _ = NSApplication.shared
            let app = try await TestApp()
            let model = app.model
            model.previewGrainEnabled = false
            // Keep only the built-in Liminal 640T so the strip stays compact and predictable.
            let cnURL = try makeStockFile(
                id: "test_shot_cn_std", name: "Kodak Portra 400", hasRemjet: false, remjetRemoved: nil, halationR: 0.02, in: app
            )
            let cineStdURL = try makeStockFile(
                id: "test_shot_cine_a_std", name: "Kodak Vision3 250D 5207", hasRemjet: true, remjetRemoved: nil, halationR: 0.02, in: app
            )
            let cineMidURL = try makeStockFile(
                id: "test_shot_cine_m_marked", name: "Liminal 320D", hasRemjet: false, remjetRemoved: true, halationR: 0.36, in: app
            )
            let cineLastURL = try makeStockFile(
                id: "test_shot_cine_z_last", name: "Liminal 400T", hasRemjet: false, remjetRemoved: true, halationR: 0.36, in: app
            )
            let markedRecipeURL = try makeRecipeFile(
                id: "test_shot_recipe_marked", name: "Neon Night", stockID: "liminal_640t", in: app
            )
            let unmarkedRecipeURL = try makeRecipeFile(
                id: "test_shot_recipe_unmarked", name: "Daylight Print", stockID: "test_shot_cn_std", in: app
            )
            model.importAddons(
                urls: [cnURL, cineStdURL, cineMidURL, cineLastURL, markedRecipeURL, unmarkedRecipeURL],
                mayApply: false
            )
            // Keep only our curated set in this app instance so Cinema's last item is marked and everything fits without scrolling.
            let keepStockIDs: Set<String> = ["liminal_640t", "test_shot_cn_std", "test_shot_cine_a_std", "test_shot_cine_m_marked", "test_shot_cine_z_last"]
            model.loadedStocks.removeAll { !keepStockIDs.contains($0.profile.id) }
            let keepRecipeIDs: Set<String> = ["test_shot_recipe_marked", "test_shot_recipe_unmarked"]
            model.loadedRecipes.removeAll { !keepRecipeIDs.contains($0.recipe.id) }
            let cineItems = model.filmStripItems.filter { $0.group == .stock(.cinema) }
            #expect(cineItems.contains { !$0.remjetRemoved } && cineItems.last?.remjetRemoved == true)

            let brightURL = try Self.makeSolidPhoto(hex: (0xF2, 0xF2, 0xF2), name: "bright.tif", in: app)
            let darkURL = try Self.makeSolidPhoto(hex: (0x14, 0x16, 0x1A), name: "dark.tif", in: app)
            let redURL = try Self.makeSolidPhoto(hex: (0xDC, 0x24, 0x1F), name: "red.tif", in: app)

            let brightID = try await app.open(brightURL)
            let darkID = try await app.open(darkURL)
            let redID = try await app.open(redURL)

            let windowWidth: CGFloat = 920
            let window = NSWindow(
                contentRect: NSRect(x: 120, y: 120, width: windowWidth, height: 150),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.standardWindowButton(.closeButton)?.isHidden = true
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.13, alpha: 1)
            window.isReleasedWhenClosed = false
            window.orderFrontRegardless()
            defer { window.close() }

            var activeTab: LatentTab = .darkroom
            var prevThumbs: [String: NSImage] = [:]

            func showAndCapture(_ filename: String, tab: LatentTab, frameID: UUID, stockID: String) async throws {
                let items = model.filmStripItems
                let itemIDs = items.map(\.id)
                let height: CGFloat = tab == .lightTable ? 156 : 120
                window.setContentSize(NSSize(width: windowWidth, height: height))

                let wrapped = FilmStripView(model: model, tab: tab)
                    .frame(width: windowWidth, height: height, alignment: .bottom)
                    .background(Color(red: 0.11, green: 0.11, blue: 0.13))
                    .preferredColorScheme(.dark)
                let host = NSHostingView(rootView: wrapped)
                host.sceneBridgingOptions = .all
                window.contentView = host

                model.library.setTab(tab)
                if tab == .darkroom {
                    model.library.openInDarkroom(frameID)
                    try await app.wait("darkroom frame loaded") { model.activeFrameID == frameID && !model.isLoadingFrame }
                    model.stockID = stockID
                } else {
                    model.library.select([frameID], focus: frameID)
                    let item = try #require(items.first { $0.id == "stock:\(stockID)" })
                    model.library.applyFilm(item)
                }

                if activeTab != tab {
                    for id in itemIDs {
                        model.stripItemDisappeared(id, in: activeTab)
                    }
                    activeTab = tab
                }
                for id in itemIDs {
                    model.stripItemAppeared(id, in: tab)
                }
                model.scheduleStripRender(delay: 0.02)

                let snapshot = prevThumbs
                try await app.wait("strip thumbnails for \(filename)", seconds: 60) {
                    itemIDs.allSatisfy { id in
                        guard let current = model.stripThumbnails[id] else { return false }
                        if let old = snapshot[id] { return current !== old }
                        return true
                    }
                }
                prevThumbs = model.stripThumbnails
                try await Task.sleep(for: .milliseconds(150))
                try Self.captureWindow2x(window, to: outDir.appendingPathComponent(filename))
            }

            try await showAndCapture("strip-darkroom-bright.png", tab: .darkroom, frameID: brightID, stockID: "liminal_640t")
            try await showAndCapture("strip-darkroom-dark.png", tab: .darkroom, frameID: darkID, stockID: "test_shot_cine_a_std")
            try await showAndCapture("strip-darkroom-red.png", tab: .darkroom, frameID: redID, stockID: "liminal_640t")
            try await showAndCapture("strip-lighttable-bright.png", tab: .lightTable, frameID: brightID, stockID: "liminal_640t")
            try await showAndCapture("strip-lighttable-red.png", tab: .lightTable, frameID: redID, stockID: "test_shot_cine_a_std")
        }
    }
}

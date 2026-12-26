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
    }
}

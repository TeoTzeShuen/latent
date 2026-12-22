import Foundation
import Testing
@testable import Latent

@MainActor @Test func openedPhotoIsShownAndSurvivesARestart() async throws {
    let app = try await TestApp()
    let id = try await app.open(try app.photo("a.tif"))
    #expect(app.model.displayedAfterTexture != nil)
    app.model.saveCatalogNow()

    let again = try await TestApp(reusing: app)
    #expect(again.model.frames.map(\.id) == [id])
}

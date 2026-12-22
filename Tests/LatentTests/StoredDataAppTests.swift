import FilmSimCore
import Foundation
import Testing
@testable import Latent

/// Holds the catalog folder like another running copy of Latent, until it is released.
private final class OtherCopy {
    private let fd: Int32
    init(_ dir: URL) throws {
        fd = open(dir.path, O_RDONLY)
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
    }
    deinit { close(fd) }
}

private func files(in dir: URL) throws -> [String: Data] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    return try Dictionary(uniqueKeysWithValues: names.map { ($0, try Data(contentsOf: dir.appendingPathComponent($0))) })
}

/// A catalog folder with one photo and its thumbnail, made by the app but not reserved by this process under its new name.
@MainActor private func catalogWithThumbnail() async throws -> (app: TestApp, id: UUID, photo: URL) {
    let app = try await TestApp()
    let photo = try app.photo("a.tif")
    let id = try await app.open(photo)
    app.model.generateMissingPreviews()
    try await app.wait("the thumbnail") { app.model.previewTask == nil && app.model.thumbnails.exists(id) }
    app.model.saveCatalogNow()
    return (app, id, photo)
}

@MainActor private func copyCatalog(_ app: TestApp, to dir: URL) throws {
    for name in ["catalog-v2.json", "Previews"] {
        try FileManager.default.copyItem(at: app.catalogDir.appendingPathComponent(name), to: dir.appendingPathComponent(name))
    }
}

@MainActor @Test func aSecondCopyIsReadOnlyAndKeepsSayingSo() async throws {
    let (first, id, photo) = try await catalogWithThumbnail()
    #expect(first.model.unsavedReason == nil)
    var other: OtherCopy?
    let app = try await TestApp { dir in
        try copyCatalog(first, to: dir)
        other = try OtherCopy(dir)
    }
    let catalog = try Data(contentsOf: app.catalogDir.appendingPathComponent("catalog-v2.json"))
    let previews = try files(in: app.catalogDir.appendingPathComponent("Previews"))
    #expect(previews.count == 1)

    // Opening a photo clears the other messages.
    try await app.open(photo)
    app.model.exposureEV = 2
    app.model.generateMissingPreviews()
    try await app.wait("the thumbnail") { app.model.previewTask == nil && app.model.library.frame(id).map { !app.model.needsPreview($0) } == true }
    #expect(app.model.previewFailures.isEmpty)
    app.model.saveCatalogNow()

    #expect(app.model.unsavedReason?.contains("Another copy of Latent") == true)
    #expect(try Data(contentsOf: app.catalogDir.appendingPathComponent("catalog-v2.json")) == catalog)
    #expect(try files(in: app.catalogDir.appendingPathComponent("Previews")) == previews)
    withExtendedLifetime(other) {}
}

@MainActor @Test func aCatalogFromANewerLatentKeepsItsThumbnailsAndTheNoticeStays() async throws {
    let (first, _, photo) = try await catalogWithThumbnail()
    let app = try await TestApp { dir in
        try copyCatalog(first, to: dir)
        try Data(#"{"schemaVersion": 99, "frames": "changed"}"#.utf8).write(to: dir.appendingPathComponent("catalog-v2.json"))
    }
    #expect(app.model.frames.isEmpty)
    try await app.open(photo)
    app.model.saveCatalogNow()
    #expect(app.model.unsavedReason?.contains("newer version") == true)
    #expect(try files(in: app.catalogDir.appendingPathComponent("Previews")) == files(in: first.catalogDir.appendingPathComponent("Previews")))
}

@MainActor @Test func aDamagedCatalogKeepsItsThumbnailsOnLaterLaunchesToo() async throws {
    let (first, _, _) = try await catalogWithThumbnail()
    let app = try await TestApp { dir in
        try copyCatalog(first, to: dir)
        try Data("broken".utf8).write(to: dir.appendingPathComponent("catalog-v2.json"))
    }
    app.model.saveCatalogNow()
    #expect(app.model.unsavedReason == nil)
    _ = try await TestApp(reusing: app)
    #expect(try files(in: app.catalogDir.appendingPathComponent("Previews")).count == 1)
}

@MainActor @Test func aFailedSaveIsShownUntilOneSucceeds() async throws {
    let app = try await TestApp()
    try await app.open(try app.photo("a.tif"))
    let catalog = app.catalogDir.appendingPathComponent("catalog-v2.json")
    let manager = FileManager.default
    try? manager.removeItem(at: catalog)
    // A folder with something in it can't be replaced by the file.
    try manager.createDirectory(at: catalog.appendingPathComponent("x"), withIntermediateDirectories: true)
    app.model.saveCatalogNow()
    try await app.wait("the notice", seconds: 5) { app.model.unsavedReason != nil }
    #expect(app.model.unsavedReason?.hasPrefix("Changes are not being saved:") == true)
    try manager.removeItem(at: catalog)
    app.model.saveCatalogNow()
    try await app.wait("the notice to go", seconds: 5) { app.model.unsavedReason == nil }
}

@MainActor @Test func readingMarksKeepsTheDetailsOfPhotosThatAreUnavailable() async throws {
    let app = try await TestApp()
    let photo = try app.photo("a.tif")
    let id = try await app.open(photo)
    try await app.wait("the capture details") { app.model.library.frame(id)?.capture != nil }
    let i = try #require(app.model.library.index(of: id))
    let details = CaptureInfo(date: Date(timeIntervalSince1970: 1_700_000_000), camera: "Sony", lens: "35", iso: 100)
    app.model.frames[i].capture = details
    let ref = app.model.frames[i].fileRef
    try FileManager.default.removeItem(at: photo)

    // The first step of `importLightroomMarks`, whose next one looks for this Mac's real Lightroom catalogs.
    _ = await app.model.readFiles([id])
    #expect(app.model.frames[i].capture == details)
    #expect(app.model.frames[i].fileRef == ref)
}

@MainActor @Test func savedRecipesHaveNoAuthor() async throws {
    let app = try await TestApp()
    try await app.open(try app.photo("a.tif"))
    let url = app.dir.appendingPathComponent("My Look.latentrecipe")
    app.model.saveRecipe(to: url)
    let recipe = try JSONDecoder().decode(DarkroomRecipe.self, from: Data(contentsOf: url))
    #expect(recipe.author == nil && recipe.name == "My Look")
}

@MainActor @Test func importingAnAddonAgainSaysWhatHappened() async throws {
    let app = try await TestApp()
    app.model.library.setTab(.darkroom)
    var stock = try AddonLibrary.shared.stock(id: "liminal_640t")
    stock.id = "import_message_test"
    stock.name = "Pack Film"
    let file = app.dir.appendingPathComponent("pack.latentstock")
    var notices: [String?] = []
    for iso in [100, 100, 200] {
        stock.iso = iso
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try encoder.encode(stock).write(to: file)
        app.model.importAddons(urls: [file])
        notices.append(app.model.statusNotice)
    }
    #expect(notices == ["Imported Stock 'Pack Film'.", "Stock 'Pack Film' is already installed.", "Replaced Stock 'Pack Film'."])
    let installed = try #require(AddonLibrary.shared.loadedStock(id: stock.id)?.source.fileURL)
    app.model.removeUserAddon(at: installed)
}

import FilmSimCore
import Foundation
import Testing
@testable import Latent

/// One folder for all app tests of a run, deleted when the run ends. What a crash or a late background save leaves behind goes at the
/// start of the next run.
private let testRoot: URL = {
    let dir = try! ScratchFolder.make("latent-app-tests")
    // `AddonLibrary.shared` reads this once, so all tests share one add-ons folder.
    setenv("LATENT_ADDONS_DIR", dir.appendingPathComponent("Addons").path, 1)
    atexit { try? FileManager.default.removeItem(at: testRoot) }
    return dir
}()

/// Never written to disk: even a removed suite leaves a file in the user's preferences.
final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func object(forKey key: String) -> Any? { values[key] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
}

/// Runs the app's view model on throwaway folders, never on the user's catalog or add-ons.
@MainActor final class TestApp {
    let dir: URL
    let model: DarkroomViewModel
    /// What the Export tab remembers.
    let exportTabDefaults: MemoryDefaults
    var catalogDir: URL { dir.appendingPathComponent("Catalog", isDirectory: true) }

    /// `reusing` starts the app again on another instance's folder. `prepare` runs before the app starts, for example to put a catalog there.
    init(reusing other: TestApp? = nil, prepare: (_ catalogDir: URL) throws -> Void = { _ in }) async throws {
        exportTabDefaults = other?.exportTabDefaults ?? MemoryDefaults()
        dir = other?.dir ?? testRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let catalog = dir.appendingPathComponent("Catalog", isDirectory: true)
        try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: true)
        try prepare(catalog)
        // The view model reads this while it is created, with no suspension in between, so tests can't get each other's folder.
        setenv("LATENT_CATALOG_DIR", catalog.path, 1)
        model = DarkroomViewModel(exportTabDefaults: exportTabDefaults)
        model.library.lightroomImport = .never
        try await wait("the engine") { self.model.worker != nil }
    }

    /// A small synthetic photo in the test's folder. Not smaller than 600 px: every pixel is then so much film that its grain takes
    /// seconds. For less, make it a strip.
    func photo(_ name: String, width: Int = 600, height: Int = 400) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try ImageExporter.export(RawLoader.makeSyntheticChart(width: width, height: height, colorSpace: .linearDisplayP3), to: url)
        return url
    }

    /// Opens a photo as if from Finder and waits until it is loaded, or has failed to.
    @discardableResult func open(_ url: URL) async throws -> UUID {
        model.importFiles(urls: [url], fromFinder: true)
        try await wait("\(url.lastPathComponent) in the catalog") { self.model.activeFrame?.sourceURL?.lastPathComponent == url.lastPathComponent }
        try await wait("\(url.lastPathComponent) to load") { !self.model.isLoadingFrame }
        return try #require(model.activeFrameID)
    }

    /// Every app a test starts reloads the add-ons they all share, and that rightly drops developed pictures. Repeats `body` until
    /// no other test did that meanwhile.
    func undisturbed(_ body: () async throws -> Void) async throws {
        for _ in 0..<50 {
            let revision = AddonLibrary.shared.revision
            try await body()
            if AddonLibrary.shared.revision == revision { return }
        }
    }

    /// The limit only ends a hang: next to the grain tests the engine can take minutes to start.
    func wait(_ what: String, seconds: Double = 600, until condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            try #require(Date() < end, "Timed out waiting for \(what)")
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

extension DarkroomViewModel {
    /// Full size, in the format's usual colour space.
    func startExport(to url: URL, format: ExportFormat) { startExport(to: url, settings: ExportSettings(format: format)) }
}

import Foundation
@testable import FilmSimCore

/// GPU context whose compiled shaders are cached in the temporary folder, not in the app's own cache.
func makeTestContext() throws -> MetalContext {
    try MetalContext(cacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("latent-test-shaders", isDirectory: true))
}

/// Only the stock built into the app. `AddonLibrary.shared` would add whatever is installed on this Mac.
let coreAddons = AddonLibrary(userAddonsRoot: FileManager.default.temporaryDirectory
    .appendingPathComponent("latent-no-addons-\(UUID().uuidString)", isDirectory: true))

func withTempDir(_ body: (URL) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("latent-raw-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try body(dir)
}

/// A photo in `samples/`, which is not in git. Tests that need one use `.enabled(if: sampleExists(...))`, so a fresh clone shows them as skipped.
func sampleURL(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("samples/\(name)")
}

func sampleExists(_ name: String) -> Bool {
    FileManager.default.fileExists(atPath: sampleURL(name).path)
}

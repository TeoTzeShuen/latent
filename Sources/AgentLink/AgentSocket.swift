import Foundation

/// Where the app listens for `latent-mcp`: a Unix socket in the catalog's folder, there only while agents are allowed.
public enum AgentSocket {
    /// The same folder as `CatalogStore.defaultDirectory()`, which this target can't see. A test compares them.
    public static func catalogDirectory() -> URL {
        if let env = ProcessInfo.processInfo.environment["LATENT_CATALOG_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return support.appendingPathComponent("Latent/Catalog", isDirectory: true)
    }

    public static func url(in directory: URL = catalogDirectory()) -> URL { directory.appendingPathComponent("agent.sock") }
}

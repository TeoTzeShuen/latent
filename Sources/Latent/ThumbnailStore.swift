import CoreGraphics
import FilmSimCore
import Foundation
import ImageIO
import Observation

/// Light Table thumbnails: read from disk when first shown, kept in a size-limited memory cache.
@MainActor
final class ThumbnailStore {
    private final class Box {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    /// One per photo a SwiftUI view has asked for, so an arriving thumbnail only updates the views showing that photo.
    @Observable
    final class Slot { var revision = 0 }

    private var slots: [UUID: Slot] = [:]
    private let store: CatalogStore
    private let cache = NSCache<NSUUID, Box>()
    private var onDisk: Set<UUID> = []
    /// Thumbnails made while the catalog is read-only. They show edits that aren't saved, so they stay out of its folder.
    private var unsavedStore: CatalogStore?
    private var unsaved: Set<UUID> = []
    private var loading: Set<UUID> = []
    /// For the grid, which redraws single cells itself.
    var onChange: ((UUID) -> Void)?

    init(store: CatalogStore) {
        self.store = store
        cache.totalCostLimit = 400 << 20
    }

    /// Finds the saved thumbnails and deletes those of photos that are no longer in the catalog (nil: deletes none).
    func scan(keeping frameIDs: Set<UUID>?, readOnly: Bool) {
        if readOnly { unsavedStore = (try? ScratchFolder.make("LatentThumbnails")).map(CatalogStore.init) }
        if let frameIDs { store.prunePreviews(keeping: frameIDs) }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: store.previewsDirectory.path)) ?? []
        onDisk = Set(files.compactMap { UUID(uuidString: ($0 as NSString).deletingPathExtension) })
    }

    func exists(_ id: UUID) -> Bool { onDisk.contains(id) }

    /// For SwiftUI views: `load`, and the view updates when the thumbnail arrives or changes.
    func image(_ id: UUID) -> CGImage? {
        let slot = slots[id] ?? Slot()
        slots[id] = slot
        _ = slot.revision
        return load(id)
    }

    /// The thumbnail if it is in memory; otherwise starts reading it and returns nil.
    func load(_ id: UUID) -> CGImage? {
        if let box = cache.object(forKey: id as NSUUID) { return box.image }
        guard onDisk.contains(id), loading.insert(id).inserted else { return nil }
        let url = (unsaved.contains(id) ? unsavedStore ?? store : store).previewURL(for: id)
        Task {
            let image = await Task.detached(priority: .userInitiated) { Self.decode(try? Data(contentsOf: url)) }.value
            loading.remove(id)
            // A newer thumbnail may have been saved meanwhile.
            guard cache.object(forKey: id as NSUUID) == nil else { return }
            if let image { insert(image, id) } else { onDisk.remove(id) }
        }
        return nil
    }

    func save(_ data: Data, for id: UUID) throws {
        try (unsavedStore ?? store).savePreview(data, for: id)
        if unsavedStore != nil { unsaved.insert(id) }
        onDisk.insert(id)
        if let image = Self.decode(data) { insert(image, id) }
    }

    private func insert(_ image: CGImage, _ id: UUID) {
        cache.setObject(Box(image), forKey: id as NSUUID, cost: image.bytesPerRow * image.height)
        slots[id]?.revision += 1
        onChange?(id)
    }

    nonisolated static func decode(_ data: Data?) -> CGImage? {
        guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}

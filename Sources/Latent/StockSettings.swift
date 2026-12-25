import FilmSimCore
import Foundation
import Observation

/// Which films the app offers, and the one photos without a film get. The rules are in `DarkroomViewModel` below.
@MainActor @Observable final class StockSettings {
    /// Films that are off. Saved by ID, also of films that aren't installed now; films it doesn't know are on.
    fileprivate(set) var disabledIDs: Set<String> { didSet { defaults.set(disabledIDs.sorted(), forKey: Key.disabled) } }
    /// The chosen default film, even while it isn't installed.
    fileprivate(set) var chosenDefaultID: String { didSet { defaults.set(chosenDefaultID, forKey: Key.chosenDefault) } }
    /// Whether the Stock window's right-hand inspector panel is shown. Saved per Mac; shown at first.
    var showInspector: Bool { didSet { defaults.set(showInspector, forKey: Key.showInspector) } }

    static let builtInDefaultID = "liminal_640t"

    enum Key {
        static let disabled = "disabledFilmStocks"
        static let chosenDefault = "defaultFilmStock"
        static let showInspector = "showStockInspector"
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        disabledIDs = Set(defaults.object(forKey: Key.disabled) as? [String] ?? [])
        chosenDefaultID = defaults.object(forKey: Key.chosenDefault) as? String ?? Self.builtInDefaultID
        showInspector = defaults.object(forKey: Key.showInspector) as? Bool ?? true
    }
}

extension DarkroomViewModel {
    /// The film of photos without one: the chosen default, or Liminal 640T while that isn't installed.
    var defaultStockID: String {
        func isInstalled(_ id: String) -> Bool { loadedStocks.contains { $0.profile.id == id } }
        if isInstalled(stockSettings.chosenDefaultID) { return stockSettings.chosenDefaultID }
        if isInstalled(StockSettings.builtInDefaultID) { return StockSettings.builtInDefaultID }
        return loadedStocks.first?.profile.id ?? StockSettings.builtInDefaultID
    }

    /// The default film is always on, also when it only stands in for the chosen one.
    func isStockEnabled(_ id: String) -> Bool {
        !stockSettings.disabledIDs.contains(id) || id == defaultStockID
    }

    func setStock(_ id: String, enabled: Bool) {
        if isLocked { return }
        if enabled {
            stockSettings.disabledIDs.remove(id)
        } else if id != defaultStockID {
            stockSettings.disabledIDs.insert(id)
        }
    }

    /// Photos without a film get this one from now on: their previews are made again, and the open photo follows. Not an undo step.
    func makeDefaultStock(_ id: String) {
        if isLocked { return }
        guard loadedStocks.contains(where: { $0.profile.id == id }) else { return }
        setStock(id, enabled: true)
        stockSettings.chosenDefaultID = id
        followDefaultStock()
        requestPreviews(frames.filter { $0.edit == nil }.map(\.id))
    }

    /// The films that can be picked.
    var enabledStocks: [LoadedStock] { loadedStocks.filter { isStockEnabled($0.profile.id) } }

    /// The film the open or selected photos had when they were opened or selected, and the one they have now. The strip shows them
    /// even when they are off.
    var stockIDsInUse: Set<String> {
        switch library.tab {
        case .darkroom: activeFrameID == nil ? [] : Set([openedStockID, stockID].compactMap { $0 })
        case .lightTable: Set([library.selectedStockID, library.commonStockID].compactMap { $0 })
        case .export: []
        }
    }
}

extension FilmStockProfile {
    /// Slow to develop. The time grows with a film's crystals per µm² over all layers, added up as in `checkLimits`.
    var isSlowToDevelop: Bool {
        grain.crystalsPerSqUm.reduce(0, +) * (kind == .bwNegative ? 1 : grain.resolvedChannelCrystalScale.sum()) > 100
    }
}

import Foundation

public struct HistoryStep: Codable, Sendable, Equatable {
    public var label: String
    public var date: Date
    public var edit: CatalogFrameEdit

    public init(label: String, date: Date = Date(), edit: CatalogFrameEdit) {
        self.label = label
        self.date = date
        self.edit = edit
    }
}

/// Linear per-frame edit history. `steps[0]` is the baseline; `cursor` is the step matching the frame's current edit.
public struct EditHistory: Codable, Sendable, Equatable {
    public static let maxSteps = 100

    public private(set) var steps: [HistoryStep]
    public private(set) var cursor: Int

    public init(baseline: CatalogFrameEdit, label: String, date: Date = Date()) {
        self.steps = [HistoryStep(label: label, date: date, edit: baseline)]
        self.cursor = 0
    }

    public var current: CatalogFrameEdit { steps[cursor].edit }
    public var canUndo: Bool { cursor > 0 }
    public var canRedo: Bool { cursor < steps.count - 1 }
    /// Label of the step that undo would revert.
    public var undoLabel: String? { canUndo ? steps[cursor].label : nil }
    public var redoLabel: String? { canRedo ? steps[cursor + 1].label : nil }

    /// Appends a step after the cursor, discarding any redo tail. Returns false (no change) if `edit == current`.
    /// When over `maxSteps`, the oldest non-baseline step is dropped.
    @discardableResult
    public mutating func record(_ edit: CatalogFrameEdit, label: String, date: Date = Date()) -> Bool {
        guard edit != current else { return false }
        steps.removeSubrange((cursor + 1)...)
        steps.append(HistoryStep(label: label, date: date, edit: edit))
        if steps.count > Self.maxSteps {
            steps.remove(at: 1)
        }
        cursor = steps.count - 1
        return true
    }

    @discardableResult
    public mutating func undo() -> CatalogFrameEdit? {
        guard canUndo else { return nil }
        cursor -= 1
        return current
    }

    @discardableResult
    public mutating func redo() -> CatalogFrameEdit? {
        guard canRedo else { return nil }
        cursor += 1
        return current
    }

    @discardableResult
    public mutating func jump(to index: Int) -> CatalogFrameEdit? {
        guard steps.indices.contains(index), index != cursor else { return nil }
        cursor = index
        return current
    }

    /// Removes invalid crops from every step, keeping the steps. Returns true if any was removed.
    @discardableResult
    public mutating func dropInvalidCrops() -> Bool {
        var dropped = false
        for i in steps.indices {
            if let crop = steps[i].edit.crop, !crop.isValid {
                steps[i].edit.crop = nil
                dropped = true
            }
        }
        return dropped
    }

    public var isValid: Bool {
        !steps.isEmpty
            && steps.indices.contains(cursor)
            && steps.allSatisfy { (try? $0.edit.settings.validate()) != nil }
    }
}

public enum HistoryLabel {
    /// (JSON key, display name), in display order.
    private static let names: [(key: String, name: String)] = [
        ("crop", "Crop"),
        ("stockID", "Film Stock"),
        ("readout", "Readout"),
        ("gauge", "Gauge"),
        ("exposureEV", "Exposure"),
        ("whiteBalanceKelvin", "White Balance"),
        ("whiteBalanceDuv", "Tint"),
        ("illuminantPreset", "Illuminant"),
        ("opticalFilter", "Lens Filter"),
        ("viewingKelvin", "Viewing Light"),
        ("scanContrast", "Scan Contrast"),
        ("halationScale", "Halation"),
        ("halationModel", "Halation PSF"),
        ("chiefRayTilt", "Chief-Ray Tilt"),
        ("enableDIR", "DIR Couplers"),
        ("developerExhaustion", "Developer Exhaustion"),
        ("shutterSeconds", "Reciprocity Shutter"),
        ("pushPullStops", "Push/Pull"),
        ("scannerProfile", "Scanner"),
        ("lutInputSpace", "LUT Input"),
        ("callierSpecularity", "Callier"),
        ("enlargerMtfSigmaMm", "Enlarger MTF"),
        ("enlargerFlare", "Enlarger Flare"),
        ("grainScale", "Grain Scale"),
        ("microDirStrength", "Micro-DIR"),
        ("seed", "Grain Seed"),
        ("decodeMode", "RAW WB"),
        ("highlightMode", "Highlights"),
    ]

    private static let ignoredKeys: Set<String> = ["schemaVersion", "id", "name", "author", "description"]

    /// Human-readable label for the change from `old` to `new`.
    public static func describe(from old: CatalogFrameEdit, to new: CatalogFrameEdit) -> String {
        let oldValues = flatten(old)
        let newValues = flatten(new)
        let allKeys = Set(oldValues.keys).union(newValues.keys).subtracting(ignoredKeys)
        let changed = allKeys.filter { key in
            switch (oldValues[key], newValues[key]) {
            case (nil, nil): return false
            case let (a?, b?): return !(a as AnyObject).isEqual(b)
            default: return true
            }
        }
        guard !changed.isEmpty else { return "Edit" }

        let known = names.filter { changed.contains($0.key) }
        let unknown = changed.filter { key in !names.contains(where: { $0.key == key }) }.sorted()
        let ordered: [(key: String, name: String)] = known + unknown.map { ($0, $0) }
        let first = ordered[0]
        if ordered.count == 1 {
            if first.key == "crop" { return new.crop?.historyLabel ?? "Crop Off" }
            if first.key == "shutterSeconds", let seconds = new.settings.shutterSeconds { return "\(first.name) \(ShutterTime.text(seconds))" }
            return "\(first.name) \(format(newValues[first.key]))"
        }
        return "\(first.name) + \(ordered.count - 1) more"
    }

    private static func flatten(_ edit: CatalogFrameEdit) -> [String: Any] {
        var out: [String: Any] = [:]
        if let data = try? JSONEncoder().encode(edit.settings),
           let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            out = dict
        }
        if let crop = edit.crop {
            // Any change counts, including a box that only moved; the words come from `FrameCrop.historyLabel`.
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            out["crop"] = (try? encoder.encode(crop)).flatMap { String(data: $0, encoding: .utf8) }
        }
        out["decodeMode"] = edit.decodeMode.rawValue
        out["highlightMode"] = edit.highlightMode.rawValue
        return out
    }

    private static func format(_ value: Any?) -> String {
        guard let value else { return "Default" }
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return n.boolValue ? "On" : "Off"
            }
            let d = n.doubleValue
            return d == d.rounded() ? String(format: "%.0f", d) : String(format: "%.2f", d)
        }
        if let s = value as? String { return s }
        return "\(value)"
    }
}

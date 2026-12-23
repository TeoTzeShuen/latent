import Foundation

/// What a finished file looks like: format, size, colour space, and whether it says where the photo was taken.
public struct ExportSettings: Codable, Sendable, Equatable {
    public var format: ExportFormat
    /// 0...100, only used for JPEG. The exporter clamps numbers outside.
    public var quality = 90
    /// Scales the picture down to `longEdge`. Off = full size; `longEdge` keeps its number for the next time.
    public var limitsSize = false
    /// Pixels on the longer side. A smaller picture is never enlarged.
    public var longEdge = 2048
    public var includeLocation = false
    /// Only the formats whose colour space isn't their default, by `ExportFormat.rawValue`.
    private var colorSpaces: [String: WorkingColorSpace] = [:]

    public init(format: ExportFormat = .tiff16) {
        self.format = format
    }

    /// The colour space of the current format. Each format remembers its own.
    public var colorSpace: WorkingColorSpace {
        get { colorSpaces[format.rawValue] ?? format.defaultColorSpace }
        set { colorSpaces[format.rawValue] = newValue == format.defaultColorSpace ? nil : newValue }
    }
}

private extension ExportFormat {
    var defaultColorSpace: WorkingColorSpace { self == .jpeg ? .linearSRGB : .linearDisplayP3 }
}

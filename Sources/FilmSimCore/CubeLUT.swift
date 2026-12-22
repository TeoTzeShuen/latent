import Foundation
import Metal
import simd

public enum CubeLUTError: Error, LocalizedError {
    case unreadableFile(String)
    case unsupported1DLUT
    case invalidHeader(String)
    case invalidEntryCount(expected: Int, actual: Int)
    case invalidEntry(line: Int, text: String)
    case textureCreationFailed

    public var errorDescription: String? {
        switch self {
        case let .unreadableFile(msg):
            return "Could not read .cube LUT: \(msg)"
        case .unsupported1DLUT:
            return "1D .cube LUTs are not supported; please provide a 3D .cube LUT (LUT_3D_SIZE)."
        case let .invalidHeader(msg):
            return "Invalid .cube LUT header: \(msg)"
        case let .invalidEntryCount(expected, actual):
            return "Invalid .cube LUT data: expected \(expected) RGB triplets, found \(actual)."
        case let .invalidEntry(line, text):
            return "Invalid RGB entry at line \(line): '\(text)'"
        case .textureCreationFailed:
            return "Failed to create Metal 3D texture for .cube LUT."
        }
    }
}

/// Parsed Adobe/DaVinci 3D `.cube` lookup table ready for Metal `texture3d` sampling.
public struct CubeLUT: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let size: Int
    public let domainMin: SIMD3<Float>
    public let domainMax: SIMD3<Float>
    /// Flattened R-fastest entries (`index = r + g * size + b * size * size`), length `size^3`.
    public let entries: [SIMD4<Float>]

    public init(
        id: String,
        title: String,
        size: Int,
        domainMin: SIMD3<Float> = SIMD3<Float>(repeating: 0.0),
        domainMax: SIMD3<Float> = SIMD3<Float>(repeating: 1.0),
        entries: [SIMD4<Float>]
    ) throws {
        guard (2...65).contains(size) else {
            throw CubeLUTError.invalidHeader("LUT_3D_SIZE must be between 2 and 65 (got \(size)).")
        }
        guard domainMax.x > domainMin.x, domainMax.y > domainMin.y, domainMax.z > domainMin.z else {
            throw CubeLUTError.invalidHeader("DOMAIN_MAX must be strictly greater than DOMAIN_MIN.")
        }
        let expected = size * size * size
        guard entries.count == expected else {
            throw CubeLUTError.invalidEntryCount(expected: expected, actual: entries.count)
        }
        self.id = id
        self.title = title.isEmpty ? id : title
        self.size = size
        self.domainMin = domainMin
        self.domainMax = domainMax
        self.entries = entries
    }

    public static func load(from url: URL, id overrideID: String? = nil) throws -> CubeLUT {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw CubeLUTError.unreadableFile(error.localizedDescription)
        }
        // Most .cube files are ASCII/UTF-8; some older tools write Latin-1 titles/comments.
        guard let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw CubeLUTError.unreadableFile("File is neither UTF-8 nor Latin-1 text.")
        }
        let defaultID = sanitizeID(url.deletingPathExtension().lastPathComponent)
        return try parse(content, id: overrideID ?? defaultID, fallbackTitle: url.deletingPathExtension().lastPathComponent)
    }

    public static func parse(_ text: String, id: String, fallbackTitle: String? = nil) throws -> CubeLUT {
        var title = fallbackTitle ?? id
        var size: Int?
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var entries: [SIMD4<Float>] = []

        // Working on the bytes is what makes a 65³ LUT (275,000 lines) load quickly.
        let bytes = Array(text.utf8)
        // Strip a leading UTF-8 byte-order mark (written by some Windows tools).
        var next = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        var lineNum = 0
        while next < bytes.count {
            let line = bytes[next...].prefix { $0 != 0x0A && $0 != 0x0D }
            next = line.endIndex + (bytes[line.endIndex...].starts(with: [0x0D, 0x0A]) ? 2 : 1)
            lineNum += 1
            if let entry = plainEntry(in: line) {
                entries.append(entry)
                continue
            }

            let trimmed = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }

            if trimmed.hasPrefix("TITLE") {
                let rest = trimmed.dropFirst("TITLE".count).trimmingCharacters(in: .whitespaces)
                let unquoted = rest.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if !unquoted.isEmpty {
                    title = unquoted
                }
                continue
            }

            if trimmed.hasPrefix("LUT_1D_SIZE") {
                throw CubeLUTError.unsupported1DLUT
            }

            if trimmed.hasPrefix("LUT_3D_SIZE") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 2, let n = Int(parts[1]), (2...65).contains(n) else {
                    throw CubeLUTError.invalidHeader("Unsupported LUT_3D_SIZE on line \(lineNum).")
                }
                size = n
                entries.reserveCapacity(n * n * n)
                continue
            }

            if trimmed.hasPrefix("DOMAIN_MIN") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 4,
                      let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]),
                      r.isFinite, g.isFinite, b.isFinite else {
                    throw CubeLUTError.invalidHeader("Invalid DOMAIN_MIN on line \(lineNum).")
                }
                domainMin = SIMD3<Float>(r, g, b)
                continue
            }

            if trimmed.hasPrefix("DOMAIN_MAX") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 4,
                      let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]),
                      r.isFinite, g.isFinite, b.isFinite else {
                    throw CubeLUTError.invalidHeader("Invalid DOMAIN_MAX on line \(lineNum).")
                }
                domainMax = SIMD3<Float>(r, g, b)
                continue
            }

            if trimmed.hasPrefix("LUT_3D_INPUT_RANGE") {
                // Resolve-style uniform input domain: `LUT_3D_INPUT_RANGE <min> <max>`.
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 3,
                      let lo = Float(parts[1]), let hi = Float(parts[2]),
                      lo.isFinite, hi.isFinite else {
                    throw CubeLUTError.invalidHeader("Invalid LUT_3D_INPUT_RANGE on line \(lineNum).")
                }
                domainMin = SIMD3<Float>(repeating: lo)
                domainMax = SIMD3<Float>(repeating: hi)
                continue
            }

            // Skip other optional vendor metadata keywords if non-numeric
            let parts = trimmed.split(whereSeparator: \.isWhitespace)
            if parts.count >= 3,
               let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) {
                guard r.isFinite, g.isFinite, b.isFinite else {
                    throw CubeLUTError.invalidEntry(line: lineNum, text: trimmed)
                }
                entries.append(SIMD4<Float>(r, g, b, 1.0))
            } else if let first = parts.first, first.first?.isLetter == true {
                continue
            } else {
                throw CubeLUTError.invalidEntry(line: lineNum, text: trimmed)
            }
        }

        guard let lutSize = size else {
            throw CubeLUTError.invalidHeader("Missing LUT_3D_SIZE directive.")
        }

        return try CubeLUT(
            id: sanitizeID(id),
            title: title,
            size: lutSize,
            domainMin: domainMin,
            domainMax: domainMax,
            entries: entries
        )
    }

    /// The line's first three numbers; nil if it is anything but a plain data line, which `parse` then looks at more closely.
    private static func plainEntry(in line: ArraySlice<UInt8>) -> SIMD4<Float>? {
        var entry = SIMD4<Float>(repeating: 1)
        var rest = line
        for channel in 0..<3 {
            rest = rest.drop { $0 == 0x20 || $0 == 0x09 }
            let number = rest.prefix { $0 != 0x20 && $0 != 0x09 }
            // Digits, or a sign or point before them.
            guard let first = number.first, (0x2B...0x39).contains(first),
                  let value = Float(String(decoding: number, as: UTF8.self)), value.isFinite else { return nil }
            entry[channel] = value
            rest = rest[number.endIndex...]
        }
        return entry
    }

    /// Uploads the 3D LUT to a linearly filterable `.rgba16Float` Metal `texture3d`.
    public func makeMetalTexture(device: MTLDevice) throws -> MTLTexture {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = size
        desc.height = size
        desc.depth = size
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        guard let tex = device.makeTexture(descriptor: desc) else {
            throw CubeLUTError.textureCreationFailed
        }

        // Entries are finite (enforced by the parser); clamp to the Float16 range so large values don't become ±Inf.
        let halfMax = Float(Float16.greatestFiniteMagnitude)
        var halfData = [Float16](repeating: 0, count: entries.count * 4)
        for i in 0..<entries.count {
            let e = simd_clamp(entries[i], SIMD4<Float>(repeating: -halfMax), SIMD4<Float>(repeating: halfMax))
            let base = i * 4
            halfData[base] = Float16(e.x)
            halfData[base + 1] = Float16(e.y)
            halfData[base + 2] = Float16(e.z)
            halfData[base + 3] = Float16(1.0)
        }

        let bytesPerRow = size * 4 * MemoryLayout<Float16>.stride
        let bytesPerImage = bytesPerRow * size
        halfData.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake3D(0, 0, 0, size, size, size),
                mipmapLevel: 0,
                slice: 0,
                withBytes: ptr,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerImage
            )
        }
        return tex
    }

    public static func sanitizeID(_ raw: String) -> String {
        let lowered = raw.lowercased()
        var out = ""
        var prevUnderscore = false
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                prevUnderscore = false
            } else if !prevUnderscore && !out.isEmpty {
                out.append("_")
                prevUnderscore = true
            }
        }
        while out.last == "_" { out.removeLast() }
        return out.isEmpty ? "custom_lut" : out
    }
}

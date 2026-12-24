import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Several pictures in one, each with a large number, and the JPEGs an agent gets. sRGB, whatever the sources are in.
enum ContactSheet {
    enum Cell: Sendable {
        case picture(CGImage)
        /// Why there is none, in a few words.
        case note(String)
    }

    struct Layout: Equatable {
        var columns: Int
        var rows: Int
        var cell: CGSize
        var size: CGSize { CGSize(width: CGFloat(columns) * (cell.width + gap) + gap, height: CGFloat(rows) * (cell.height + gap) + gap) }
    }

    /// What a vision model takes without shrinking the picture much.
    static let maxLongEdge: CGFloat = 1568
    static let gap: CGFloat = 8
    /// Room for the number and a note.
    static let minCell = CGSize(width: 164, height: 96)
    static let maxBytes = 700_000

    /// The size a picture is drawn at in a box: as large as fits, never enlarged.
    static func fitted(_ picture: CGSize, in box: CGSize) -> CGSize {
        guard picture.width > 0, picture.height > 0 else { return .zero }
        let scale = min(box.width / picture.width, box.height / picture.height, 1)
        return CGSize(width: (picture.width * scale).rounded(.down), height: (picture.height * scale).rounded(.down))
    }

    /// The columns and rows that show the pictures largest for their shapes. `sizes` has zero for a cell without picture.
    static func layout(_ sizes: [CGSize]) -> Layout {
        let count = max(sizes.count, 1)
        var best: (layout: Layout, area: CGFloat)?
        for columns in 1...count {
            let rows = (count + columns - 1) / columns
            let room = CGSize(
                width: ((maxLongEdge - gap * CGFloat(columns + 1)) / CGFloat(columns)).rounded(.down),
                height: ((maxLongEdge - gap * CGFloat(rows + 1)) / CGFloat(rows)).rounded(.down)
            )
            guard room.width >= minCell.width, room.height >= minCell.height else { continue }
            let drawn = sizes.map { fitted($0, in: room) }
            // Notes alone get cells of the usual 3:2.
            let empty = drawn.allSatisfy { $0 == .zero }
            let cell = CGSize(
                width: max(minCell.width, drawn.map(\.width).max() ?? 0, empty ? min(room.width, 320) : 0),
                height: max(minCell.height, drawn.map(\.height).max() ?? 0, empty ? min(room.height, 213) : 0)
            )
            let layout = Layout(columns: columns, rows: rows, cell: cell)
            let area = drawn.reduce(0) { $0 + $1.width * $1.height }
            let longEdge = max(layout.size.width, layout.size.height)
            if best.map({ area > $0.area || (area == $0.area && longEdge < max($0.layout.size.width, $0.layout.size.height)) }) ?? true {
                best = (layout, area)
            }
        }
        return best!.layout
    }

    /// The sheet as a JPEG; the cells are numbered from 1, left to right and top to bottom.
    static func jpeg(_ cells: [Cell]) -> Data? {
        let sizes = cells.map { cell -> CGSize in
            if case let .picture(image) = cell { CGSize(width: image.width, height: image.height) } else { .zero }
        }
        let layout = layout(sizes)
        guard let context = context(layout.size) else { return nil }
        context.setFillColor(gray: 0.16, alpha: 1)
        context.fill(CGRect(origin: .zero, size: layout.size))
        let fontSize = max(22, (max(layout.size.width, layout.size.height) / 36).rounded())
        for (i, cell) in cells.enumerated() {
            // Core Graphics counts from the bottom.
            let box = CGRect(
                x: gap + CGFloat(i % layout.columns) * (layout.cell.width + gap),
                y: layout.size.height - CGFloat(i / layout.columns + 1) * (layout.cell.height + gap),
                width: layout.cell.width, height: layout.cell.height
            )
            var shown = box
            switch cell {
            case let .picture(image):
                let size = fitted(sizes[i], in: box.size)
                shown = CGRect(x: (box.midX - size.width / 2).rounded(), y: (box.midY - size.height / 2).rounded(), width: size.width, height: size.height)
                context.draw(image, in: shown)
            case let .note(text):
                context.setFillColor(gray: 0.24, alpha: 1)
                context.fill(box)
                let line = line(text, size: 19, gray: 0.85)
                let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                context.textPosition = CGPoint(x: box.midX - width / 2, y: box.minY + box.height * 0.28)
                CTLineDraw(line, context)
            }
            let number = line("\(i + 1)", size: fontSize, gray: 1)
            let width = CGFloat(CTLineGetTypographicBounds(number, nil, nil, nil))
            let height = (fontSize * 1.25).rounded()
            // In the picture's corner; a very flat one is covered rather than the number cut off.
            let label = CGRect(x: shown.minX, y: max(box.minY, shown.maxY - height), width: max(height, width + fontSize * 0.6), height: height)
            context.setFillColor(gray: 0, alpha: 0.8)
            context.fill(label)
            context.textPosition = CGPoint(x: label.midX - width / 2, y: label.minY + (height - fontSize * 0.72) / 2)
            CTLineDraw(number, context)
        }
        return context.makeImage().flatMap(encode)
    }

    /// One picture, drawn at `size`.
    static func jpeg(_ image: CGImage, size: CGSize) -> Data? {
        guard let context = context(size) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: size))
        return context.makeImage().flatMap(encode)
    }

    private static func context(_ size: CGSize) -> CGContext? {
        CGColorSpace(name: CGColorSpace.sRGB).flatMap {
            CGContext(
                data: nil, width: max(1, Int(size.width)), height: max(1, Int(size.height)), bitsPerComponent: 8, bytesPerRow: 0,
                space: $0, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
        }
    }

    private static func line(_ text: String, size: CGFloat, gray: CGFloat) -> CTLine {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateUIFontForLanguage(.emphasizedSystem, size, nil)!,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: gray, alpha: 1),
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    /// Quality 0.8, lower only for a picture that would be too large a message.
    private static func encode(_ image: CGImage) -> Data? {
        var result: Data?
        for quality in [0.8, 0.65, 0.5] {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            result = data as Data
            if data.length <= maxBytes { break }
        }
        return result
    }
}

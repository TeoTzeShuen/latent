import AppKit
import SwiftUI

/// Red "RJ" badge marking films whose remjet backing was removed.
struct RemjetBadge: View {
    let height: CGFloat

    static let red = Color(red: 0.86, green: 0.15, blue: 0.13)
    static let tooltip = "Remjet removed"
    static let accessibilityText = "remjet removed"

    /// "RJ" as a shape, 1 high and centred on zero. As text, the font's margins and line height push it off centre.
    static let letters: Path = {
        // The strip's size: the system font has sturdier letters for small sizes.
        let font = NSFont.systemFont(ofSize: 9, weight: .bold)
        let path = CGMutablePath()
        var x: CGFloat = 0
        for var character in "RJ".utf16 {
            var glyph = CGGlyph()
            CTFontGetGlyphsForCharacters(font, &character, &glyph, 1)
            if let outline = CTFontCreatePathForGlyph(font, glyph, nil) {
                path.addPath(outline, transform: CGAffineTransform(translationX: x, y: 0))
            }
            x += font.advancement(forCGGlyph: glyph).width + 0.8
        }
        let box = path.boundingBoxOfPath
        return Path(path)
            .applying(CGAffineTransform(translationX: -box.midX, y: -box.midY))
            .applying(CGAffineTransform(scaleX: 1 / box.height, y: -1 / box.height))
    }()

    var body: some View {
        let width = height * 1.25
        let shape = RoundedRectangle(cornerRadius: height * 0.3, style: .continuous)
        let slashWidth = height * 0.065
        let redEdgeWidth = height * 0.030
        let borderWidth = height * 0.040
        let slash = Path { path in
            path.move(to: CGPoint(x: -width * 0.08, y: height * 1.08))
            path.addLine(to: CGPoint(x: width * 1.08, y: -height * 0.08))
        }

        ZStack {
            shape.fill(Self.red)
            ZStack {
                Self.letters
                    .applying(CGAffineTransform(scaleX: height * 0.42, y: height * 0.42))
                    .applying(CGAffineTransform(translationX: width / 2, y: height / 2))
                    .fill(.white)
                slash.stroke(Self.red, lineWidth: slashWidth + 2 * redEdgeWidth)
                slash.stroke(.white, lineWidth: slashWidth)
            }
            .clipShape(shape.inset(by: borderWidth))
        }
        .frame(width: width, height: height)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.black.opacity(0.50), lineWidth: borderWidth))
        .accessibilityHidden(true)
    }
}

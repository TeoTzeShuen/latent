import AppKit
import FilmSimCore
import SwiftUI

/// Shown in the main window before opening a catalog from an older schema version.
struct CatalogUpdateView: View {
    let model: DarkroomViewModel
    let pending: CatalogUpdate
    var onClose: () -> Void = { NSApp.terminate(nil) }

    static func firstParagraph(photoCount: Int) -> String {
        if photoCount > 0 {
            return "This version of Latent needs to update your catalog (\(photoCount.formatted()) photo\(photoCount == 1 ? "" : "s")). Your photo files are not touched."
        }
        return "This version of Latent needs to update your catalog. Your photo files are not touched."
    }

    static let secondParagraph = "Afterwards, older versions of Latent can open the catalog but can't save changes to it. A copy of the current catalog is kept in the catalog folder."

    private static var appIcon: NSImage? {
        if let url = Bundle.module.url(forResource: "AppIcon", withExtension: "png", subdirectory: "Resources"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return NSApp?.applicationIconImage
    }

    var body: some View {
        VStack(spacing: 18) {
            if let icon = Self.appIcon {
                Image(nsImage: icon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 96, height: 96)
                    .accessibilityHidden(true)
            }

            Text("Update your catalog")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 12) {
                Text(Self.firstParagraph(photoCount: pending.photoCount))
                Text(Self.secondParagraph)
            }
            .font(.system(size: 13.5))
            .foregroundStyle(Color.white.opacity(0.84))
            .lineSpacing(3)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 460)

            if let error = model.catalogUpdateError {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DarkroomTheme.amber)
                        .font(.system(size: 14))
                        .padding(.top, 1)
                        .accessibilityHidden(true)
                    Text(error)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.92))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: 460, alignment: .leading)
                .background(DarkroomTheme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(DarkroomTheme.amber.opacity(0.45), lineWidth: 1)
                }
                .accessibilityElement(children: .combine)
            }

            HStack(spacing: 12) {
                Button("Close Latent", action: onClose)
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.large)
                Button("Update Catalog") {
                    model.confirmCatalogUpdate()
                }
                .buttonStyle(.borderedProminent)
                .tint(DarkroomTheme.amberFill)
                .keyboardShortcut(.defaultAction)
                .controlSize(.large)
            }
            .padding(.top, 8)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.086).ignoresSafeArea())
    }
}

import AppKit
import FilmSimCore
import ImageIO
import SwiftUI
import Testing
@testable import Latent

private final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

/// The save dialog's settings in a window that is never shown.
@MainActor private final class SettingsWindow {
    let form: ExportSettingsModel
    let window: NSWindow
    let accessory: NSView

    init(_ settings: ExportSettings) {
        _ = NSApplication.shared
        form = ExportSettingsModel(settings)
        accessory = ExportSettingsView.panelAccessory(form)
        window = KeyWindow(
            contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: accessory.frame.size), styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = accessory
        update()
    }

    func update() { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }

    func field() throws -> NSTextField {
        func fields(in view: NSView) -> [NSTextField] { ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(fields) }
        return try #require(fields(in: accessory).first { $0.accessibilityLabel() == "Long edge in pixels" })
    }

    /// Without Return.
    func type(_ text: String) throws {
        let field = try field()
        window.makeFirstResponder(field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
    }
}

/// Phase E1 of docs/specs/batch-export.md: what the app adds to `ImageExporter`, whose own tests cover colours and all capture details.
/// Inside `WorkSafetyTests` so that no other test types into a field meanwhile.
extension WorkSafetyTests {
@MainActor @Suite struct ExportFilesTests {
    // MARK: - Helpers

    private func launch() async throws -> TestApp {
        let app = try await TestApp()
        app.model.previewGrainEnabled = false
        return app
    }

    private func jpeg(longEdge: Int? = nil) -> ExportSettings {
        var settings = ExportSettings(format: .jpeg)
        settings.limitsSize = longEdge != nil
        settings.longEdge = longEdge ?? settings.longEdge
        return settings
    }

    private func export(_ app: TestApp, to url: URL, _ settings: ExportSettings) async throws {
        app.model.startExport(to: url, settings: settings)
        try #require(app.model.exportJob != nil)
        try await app.wait("the export", seconds: 120) { app.model.exportJob == nil }
    }

    private func properties(_ url: URL) throws -> [CFString: Any] {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    private func cameraModel(_ url: URL) throws -> String? {
        (try properties(url)[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel] as? String
    }

    /// A test photo with capture details.
    private func photo(_ name: String, model: String, width: Int = 600, height: Int = 400, in app: TestApp) throws -> URL {
        let plain = try app.photo("plain-\(name)", width: width, height: height)
        let url = app.dir.appendingPathComponent(name)
        let source = try #require(CGImageSourceCreateWithURL(plain as CFURL, nil))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.tiff" as CFString, 1, nil))
        CGImageDestinationAddImageFromSource(destination, source, 0, [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Testmake", kCGImagePropertyTIFFModel: model],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:03:14 20:12:52"],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 1.0, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 2.0, kCGImagePropertyGPSLongitudeRef: "E"
            ] as [CFString: Any]
        ] as [CFString: Any] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return url
    }

    /// Whether a file of this name was left in one of the folders exports are first written to.
    private func isLeftInTemporaryFolder(_ url: URL) throws -> Bool {
        let fm = FileManager.default
        let own = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        try fm.removeItem(at: own)
        let parent = own.deletingLastPathComponent()
        return try fm.contentsOfDirectory(atPath: parent.path).contains {
            fm.fileExists(atPath: parent.appendingPathComponent($0).appendingPathComponent(url.lastPathComponent).path)
        }
    }

    // MARK: - Files

    @Test func aJPEGHasTheRightSizeAfterACrop() async throws {
        let app = try await launch()
        try await app.open(try app.photo("a.tif"))
        let landscape = FrameCrop(rect: .init(centerX: 0.5, centerY: 0.5, width: 0.8, height: 0.4), ratio: .free)
        let portrait = FrameCrop(rect: .init(centerX: 0.5, centerY: 0.5, width: 0.3, height: 0.6), ratio: .free)
        let folder = app.dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let cases: [(FrameCrop?, Int?, Int, Int)] = [
            (nil, 300, 300, 200), (landscape, 200, 200, 100), (portrait, 200, 100, 200), (FrameCrop(quarterTurns: 1), 300, 200, 300),
            (landscape, 5000, 480, 240), (landscape, nil, 480, 240) // never enlarged
        ]
        for (i, (crop, longEdge, width, height)) in cases.enumerated() {
            app.model.applyCrop(crop, label: "Crop")
            let url = folder.appendingPathComponent("\(app.dir.lastPathComponent)-\(i).jpg")
            try await export(app, to: url, jpeg(longEdge: longEdge))
            #expect(CGImageSourceCreateWithURL(url as CFURL, nil).flatMap(CGImageSourceGetType) as String? == "public.jpeg")
            let properties = try properties(url)
            #expect(properties[kCGImagePropertyPixelWidth] as? Int == width, "case \(i)")
            #expect(properties[kCGImagePropertyPixelHeight] as? Int == height, "case \(i)")
            #expect((properties[kCGImagePropertyProfileName] as? String)?.contains("sRGB") == true)
            #expect(try !isLeftInTemporaryFolder(url))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == cases.count)
    }

    @Test func aCancelledOrFailedJPEGLeavesNothingBehind() async throws {
        let app = try await launch()
        try await app.open(try app.photo("a.tif", width: 1500, height: 1000))
        let old = app.dir.appendingPathComponent("\(app.dir.lastPathComponent)-old.jpg")
        let new = app.dir.appendingPathComponent("\(app.dir.lastPathComponent)-new.jpg")
        try Data("old".utf8).write(to: old)
        for url in [old, new] {
            app.model.startExport(to: url, settings: jpeg(longEdge: 300))
            app.model.cancelExport()
            try await app.wait("the export", seconds: 120) { app.model.exportJob == nil }
            #expect(app.model.exportNotice == "Export cancelled")
            #expect(try !isLeftInTemporaryFolder(url))
        }
        #expect(try Data(contentsOf: old) == Data("old".utf8))
        #expect(!FileManager.default.fileExists(atPath: new.path))

        let folder = app.dir.appendingPathComponent("missing folder")
        try await export(app, to: folder.appendingPathComponent("a.jpg"), jpeg(longEdge: 300))
        #expect(app.model.exportNotice?.hasPrefix("Export of a.jpg failed: ") == true)
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        // A folder that can't be written to keeps its old file.
        let locked = app.dir.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let kept = locked.appendingPathComponent("a.jpg")
        try Data("old".utf8).write(to: kept)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        try await export(app, to: kept, jpeg(longEdge: 300))
        #expect(app.model.exportNotice?.hasPrefix("Export of a.jpg failed: ") == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: locked.path) == ["a.jpg"])
        #expect(try Data(contentsOf: kept) == Data("old".utf8))
    }

    // MARK: - Capture details

    @Test func captureDetailsArriveEvenIfTheOriginalGoesAwayMeanwhile() async throws {
        let app = try await launch()
        let original = try photo("a.tif", model: "Testmodel", width: 1500, height: 1000, in: app)
        try await app.open(original)
        var settings = jpeg(longEdge: 300)
        let (without, with) = (app.dir.appendingPathComponent("without.jpg"), app.dir.appendingPathComponent("with.jpg"))
        try await export(app, to: without, settings)
        let details = try properties(without)
        #expect(try cameraModel(without) == "Testmodel")
        let exif = details[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifDateTimeOriginal] as? String == "2026:03:14 20:12:52")
        #expect(details[kCGImagePropertyGPSDictionary] == nil)

        // Another exposure, so that it has to develop again. The first progress comes after the decode.
        settings.includeLocation = true
        app.model.exposureEV = 0.5
        app.model.startExport(to: with, settings: settings)
        try await app.wait("the develop to start") { app.model.exportJob.map { $0.progress > 0 } ?? true }
        try FileManager.default.removeItem(at: original)
        try await app.wait("the export", seconds: 120) { app.model.exportJob == nil }
        #expect(try cameraModel(with) == "Testmodel")
        #expect((try properties(with)[kCGImagePropertyGPSDictionary] as? [CFString: Any])?[kCGImagePropertyGPSLatitude] as? Double == 1)
    }

    @Test func aMergeTakesTheDetailsOfItsFirstPhoto() async throws {
        let app = try await launch()
        let urls = [try photo("a.tif", model: "First", in: app), try photo("b.tif", model: "Second", in: app)]
        app.model.mergeBracketFiles(urls: urls)
        try await app.wait("the merge") { !app.model.isLoadingFrame && app.model.displayedAfterTexture != nil }
        #expect(app.model.activeFrame?.bracketURLs?.count == 2)
        let url = app.dir.appendingPathComponent("merged.jpg")
        try await export(app, to: url, jpeg(longEdge: 300))
        #expect(try cameraModel(url) == "First")
    }

    // MARK: - The save dialog

    @Test func theLastUsedSettingsAreRemembered() {
        let defaults = MemoryDefaults()
        #expect(ExportSettings.stored(in: defaults) == ExportSettings())
        var settings = jpeg(longEdge: 1234)
        settings.colorSpace = .linearDisplayP3
        settings.includeLocation = true
        settings.store(in: defaults)
        #expect(ExportSettings.stored(in: defaults) == settings)

        // Damaged, or with values the dialog doesn't offer.
        defaults.set(Data("{".utf8), forKey: ExportSettings.storageKey)
        #expect(ExportSettings.stored(in: defaults) == ExportSettings())
        defaults.set("text", forKey: ExportSettings.storageKey)
        #expect(ExportSettings.stored(in: defaults) == ExportSettings())
        let damages: [(inout ExportSettings) -> Void] = [
            { $0.longEdge = 0 }, { $0.quality = 101 }, { $0.colorSpace = .linearRec2020; $0.format = .png16 }
        ]
        for damage in damages {
            var damaged = settings
            damage(&damaged)
            damaged.store(in: defaults)
            #expect(ExportSettings.stored(in: defaults) == ExportSettings())
        }
    }

    @Test func aTypedLongEdgeCountsOnSave() async throws {
        let dialog = SettingsWindow(jpeg(longEdge: 2048))
        defer { dialog.window.close() }
        let cases = [
            ("800", 800), ("", 800), ("abc", 800), ("0", 800), ("-5", 800), ("12.5", 800), ("2,048", 2048), ("99999", 16384), ("1", 1)
        ]
        for (text, expected) in cases {
            try dialog.type(text)
            #expect(dialog.form.finished().longEdge == expected, "\(text)")
            // A refused number is replaced from the main queue, which a nested run loop doesn't empty.
            try await Task.sleep(for: .milliseconds(100))
            #expect(try dialog.field().stringValue == String(expected), "\(text)")
        }
        // Return ends the typing, Escape takes it back.
        for (key, expected) in [(#selector(NSResponder.insertNewline(_:)), 900), (#selector(NSResponder.cancelOperation(_:)), 1)] {
            dialog.form.settings.longEdge = 1
            dialog.update()
            try dialog.type("900")
            try #require(dialog.window.firstResponder as? NSTextView).doCommand(by: key)
            #expect(dialog.window.firstResponder === dialog.window)
            #expect(dialog.form.settings.longEdge == expected)
        }
        // The dialog may take its accessory view apart before the settings are read.
        dialog.update()
        try dialog.type("700")
        dialog.window.contentView = nil
        #expect(dialog.form.finished().longEdge == 700)
    }

    @Test func theDialogKeepsItsSizeAndReportsTheFormat() throws {
        let dialog = SettingsWindow(ExportSettings())
        defer { dialog.window.close() }
        #expect(try !dialog.field().isEnabled)
        var reported: [ExportFormat] = []
        dialog.form.onFormatChange = { reported.append($0) }
        let size = dialog.accessory.fittingSize
        for format in [ExportFormat.jpeg, .tiff32, .png16, .tiff16] {
            dialog.form.settings.format = format
            dialog.update()
            #expect(dialog.accessory.fittingSize == size)
        }
        dialog.form.settings.limitsSize = true
        dialog.update()
        #expect(reported == [.jpeg, .tiff32, .png16, .tiff16])
        #expect(try dialog.field().isEnabled)
        #expect(dialog.accessory.fittingSize == size)
    }
}
}

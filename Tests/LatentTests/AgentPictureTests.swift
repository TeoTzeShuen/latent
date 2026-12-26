import AgentLink
import CoreGraphics
import FilmSimCore
import Foundation
import ImageIO
import Testing
@testable import Latent

private func decode(_ jpeg: Data?) throws -> CGImage {
    try #require(ThumbnailStore.decode(jpeg))
}

/// The mean colour of a part of a picture (0…1, top left).
private func mean(_ image: CGImage, _ part: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) throws -> [Double] {
    let rect = CGRect(x: part.minX * Double(image.width), y: part.minY * Double(image.height), width: part.width * Double(image.width), height: part.height * Double(image.height))
    let piece = try #require(image.cropping(to: rect))
    var pixel = [UInt8](repeating: 0, count: 4)
    let context = try #require(CGContext(
        data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    context.interpolationQuality = .high
    context.draw(piece, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    return pixel.prefix(3).map(Double.init)
}

private func difference(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).map { abs($0 - $1) }.max()! }

private func solid(_ width: Int, _ height: Int, _ components: [CGFloat] = [0.5, 0.5, 0.5], space: CFString = CGColorSpace.sRGB) throws -> CGImage {
    let space = CGColorSpace(name: space)!
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    context.setFillColor(CGColor(colorSpace: space, components: components + [1])!)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(context.makeImage())
}

struct ContactSheetTests {
    @Test func layoutHoldsEveryPictureWithinTheLimit() {
        let shapes = [CGSize(width: 640, height: 427), CGSize(width: 427, height: 640), CGSize(width: 640, height: 40), .zero]
        for count in 1...12 {
            for mix in [[0], [1], [2], [3], [0, 1], [0, 1, 2, 3]] {
                let sizes = (0..<count).map { shapes[mix[$0 % mix.count]] }
                let layout = ContactSheet.layout(sizes)
                #expect(layout.columns * layout.rows >= count && layout.columns * (layout.rows - 1) < count)
                #expect(max(layout.size.width, layout.size.height) <= ContactSheet.maxLongEdge, "\(count) \(mix) \(layout.size)")
                #expect(layout.cell.width >= ContactSheet.minCell.width && layout.cell.height >= ContactSheet.minCell.height)
                for size in sizes where size != .zero {
                    let drawn = ContactSheet.fitted(size, in: layout.cell)
                    #expect(drawn.width <= size.width && drawn.height <= layout.cell.height && drawn.width > 0)
                }
            }
        }
        // Landscapes in fewer columns than portraits, so that both are large.
        let wide = ContactSheet.layout(Array(repeating: CGSize(width: 2000, height: 1333), count: 12))
        let tall = ContactSheet.layout(Array(repeating: CGSize(width: 1333, height: 2000), count: 12))
        #expect(wide.columns == 3 && tall.columns > wide.columns)
    }

    @Test func sheetsAreSRGBJPEGsOfTheLayoutsSize() throws {
        let p3 = try solid(640, 427, [0.2, 0.7, 0.2], space: CGColorSpace.displayP3)
        let data = try #require(ContactSheet.jpeg([.picture(p3), .note("missing"), .picture(try solid(427, 640))]))
        let sheet = try decode(data)
        #expect(sheet.colorSpace?.name as String? == CGColorSpace.sRGB as String)
        let layout = ContactSheet.layout([CGSize(width: 640, height: 427), .zero, CGSize(width: 427, height: 640)])
        #expect(CGSize(width: sheet.width, height: sheet.height) == layout.size)
        #expect(data.count < ContactSheet.maxBytes)
        // The first cell, converted from Display P3.
        let expected = try mean(p3)
        let cell = CGRect(x: (ContactSheet.gap + layout.cell.width * 0.6) / layout.size.width, y: (ContactSheet.gap + layout.cell.height * 0.5) / layout.size.height, width: 0.02, height: 0.02)
        #expect(difference(try mean(sheet, cell), expected) < 4)
        #expect(expected[0] < 40)
    }
}

@MainActor @Suite(.serialized) struct AgentPictureTests {
    @Test func previewsInBothLooksWithNumbersAndNames() async throws {
        let rig = try await AgentRig(["a.tif", "b.tif"], width: 600, height: 400)
        let ids: JSONValue = .array([.string(try rig.id("b.tif")), .string(try rig.id("a.tif")), "ffffffff"])
        rig.model.frames[try rig.index("a.tif")].flag = .pick
        let film = await rig.call("get_previews", ["ids": ids])
        #expect(!film.isError)
        let lines = film.text.split(separator: "\n")
        #expect(lines[0] == "1. \(try rig.id("b.tif")) \"b.tif\"")
        #expect(lines[1] == "2. \(try rig.id("a.tif")) \"a.tif\" pick")
        #expect(lines[2].hasPrefix("3. \"ffffffff\": no photo has this id"))
        #expect(film.text.contains("default film"))
        let filmSheet = try decode(film.jpeg)
        #expect(max(filmSheet.width, filmSheet.height) <= 1568)

        let plain = await rig.call("get_previews", ["ids": ids, "look": "plain"])
        let plainSheet = try decode(plain.jpeg)
        #expect(plainSheet.width == filmSheet.width && plainSheet.height == filmSheet.height)
        #expect(difference(try mean(plainSheet), try mean(filmSheet)) > 3)
        #expect(await rig.call("get_previews", ["ids": ids, "look": "nice"]).isError)
        #expect(await rig.call("get_previews", ["ids": []]).isError)
    }

    /// The files named in an answer of get_previews, by line.
    private func files(_ answer: AgentAnswer) throws -> [URL] {
        let lines = answer.text.split(separator: "\n")
        let place = try #require(lines.last { $0.hasPrefix("Files are in ") })
        let folder = URL(fileURLWithPath: String(place.dropFirst("Files are in ".count).dropLast(" until the session ends.".count)))
        return lines.filter { $0.hasSuffix(".jpg") }.map { folder.appendingPathComponent(String($0.split(separator: " ").last!)) }
    }

    @Test func previewsAsFiles() async throws {
        let rig = try await AgentRig(["a.tif", "b.tif"], width: 600, height: 400)
        let a = try rig.id("a.tif"), b = try rig.id("b.tif")
        rig.model.frames[try rig.index("a.tif")].flag = .pick
        let ids: JSONValue = .array([.string(b), .string(a), "ffffffff"])
        let film = await rig.call("get_previews", ["ids": ids, "output": "files"])
        #expect(!film.isError && film.jpeg == nil, "\(film.text)")
        let filmFiles = try files(film)
        #expect(filmFiles.map(\.lastPathComponent) == ["\(b)-film-1.jpg", "\(a)-film-2.jpg"])
        #expect(film.text.contains("2. \(a) \"a.tif\" pick – \(a)-film-2.jpg\n3. \"ffffffff\": no photo has this id"))

        let plainFiles = try files(await rig.call("get_previews", ["ids": ids, "output": "files", "look": "plain"]))
        #expect(plainFiles.map(\.lastPathComponent) == ["\(b)-plain-3.jpg", "\(a)-plain-4.jpg"])
        for (film, plain) in zip(filmFiles, plainFiles) {
            let filmImage = try decode(Data(contentsOf: film)), plainImage = try decode(Data(contentsOf: plain))
            for image in [filmImage, plainImage] {
                #expect(image.width == 600 && image.height == 400)
                #expect(image.colorSpace?.name as String? == CGColorSpace.sRGB as String)
            }
            #expect(difference(try mean(filmImage), try mean(plainImage)) > 3)
        }

        // More than fit on a sheet, only as files.
        let many: JSONValue = .array(Array(repeating: .string(a), count: 13))
        #expect(await rig.call("get_previews", ["ids": many]).isError)
        #expect(try files(await rig.call("get_previews", ["ids": many, "output": "files"])).count == 13)
        #expect(await rig.call("get_previews", ["ids": .array(Array(repeating: .string(a), count: 51)), "output": "files"]).isError)
        #expect(await rig.call("get_previews", ["ids": ids, "output": "file"]).isError)
    }

    @Test func inspectedPhotoAsAFile() async throws {
        let rig = try await AgentRig(["a.tif"], width: 600, height: 400)
        let id = try rig.id("a.tif")
        let input: [String: JSONValue] = ["id": .string(id), "look": "plain", "region": ["x": 0.5, "y": 0, "width": 0.5, "height": 0.5]]
        let shown = await rig.call("inspect_photo", input)
        let saved = await rig.call("inspect_photo", input.merging(["output": "file"]) { $1 })
        #expect(!saved.isError && saved.jpeg == nil, "\(saved.text)")
        #expect(saved.text.hasPrefix(shown.text))
        let path = try #require(saved.text.components(separatedBy: "Saved until the session ends: ").last)
        #expect(path.hasSuffix("/\(id)-plain-1.jpg"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == shown.jpeg)
        #expect(await rig.call("inspect_photo", input.merging(["output": "files"]) { $1 }).isError)
    }

    @Test func filesGoWithTheSession() async throws {
        let rig = try await AgentRig(["a.tif"], session: false)
        let input: [String: JSONValue] = ["ids": .array([.string(try rig.id("a.tif"))]), "output": "files"]
        var folders: Set<URL> = []
        for end in [AgentAccess.End.finished, .stoppedByUser, .disconnected, .idle, .notAllowed, .quitting] {
            try await rig.start()
            let file = try #require(try files(await rig.call("get_previews", input)).first)
            let folder = file.deletingLastPathComponent()
            #expect(FileManager.default.fileExists(atPath: file.path))
            #expect(folders.insert(folder).inserted)
            rig.agent.end(end)
            #expect(!FileManager.default.fileExists(atPath: folder.path), "\(end)")
        }
    }

    @Test func previewsNotReadyAreNamedAndReadyLater() async throws {
        let rig = try await AgentRig(["a.tif", "b.tif"], session: false)
        rig.model.cancelBatchPreviews()
        for frame in rig.model.frames { rig.model.frames[rig.model.library.index(of: frame.id)!].previewKey = nil }
        try await rig.start()
        let ids: JSONValue = .array([.string(try rig.id("a.tif")), .string(try rig.id("b.tif"))])
        let limit = rig.agent.callLimit
        rig.agent.callLimit = .zero
        // Not through `call`, whose own limit is the same here.
        let early = try await rig.agent.getPreviews(AgentArguments(["ids": ids]))
        #expect(!early.isError && early.jpeg == nil)
        #expect(early.text.contains("being prepared") && early.text.contains("2 still being prepared"))
        let earlyFiles = try await rig.agent.getPreviews(AgentArguments(["ids": ids, "output": "files"]))
        #expect(!earlyFiles.isError && earlyFiles.text.contains("2 still being prepared") && !earlyFiles.text.contains("Files are in"))
        // Previews stay stopped for everything else.
        #expect(rig.model.previewsPaused)
        try await rig.previewsBuilt()
        rig.agent.callLimit = limit
        let later = await rig.call("get_previews", ["ids": ids])
        #expect(later.jpeg != nil && !later.text.contains("being prepared"))
    }

    @Test func whatTheAgentWaitsForComesFirst() async throws {
        let rig = try await AgentRig(["a.tif", "b.tif", "c.tif"], session: false)
        try await rig.previewsBuilt()
        let ids = ["a.tif", "b.tif", "c.tif"].map { rig.model.frames[try! rig.index($0)].id }
        for id in ids { rig.model.frames[rig.model.library.index(of: id)!].previewKey = nil }
        rig.model.requestPreviews(ids)
        rig.model.requestPreviewsFirst([ids[2], ids[1]])
        #expect(rig.model.previewQueue == [ids[2], ids[1], ids[0]])
        try await rig.previewsBuilt()
    }

    @Test func missingAndUnreadablePhotosDoNotHoldUpTheOthers() async throws {
        let rig = try await AgentRig(["a.tif", "b.tif"], session: false)
        let bad = rig.app.dir.appendingPathComponent("bad.ARW")
        try Data("not a raw file".utf8).write(to: bad)
        rig.model.importFiles(urls: [bad])
        try await rig.app.wait("bad.ARW") { rig.model.frames.contains { $0.name == "bad.ARW" } && rig.model.filesBeingAdded == 0 }
        try await rig.previewsBuilt()
        rig.model.frames[try rig.index("b.tif")].isOffline = true
        try await rig.start()
        let ids: JSONValue = .array([.string(try rig.id("bad.ARW")), .string(try rig.id("b.tif")), .string(try rig.id("a.tif"))])
        for look in ["film", "plain"] {
            let answer = await rig.call("get_previews", ["ids": ids, "look": .string(look)])
            #expect(!answer.isError && answer.jpeg != nil)
            #expect(answer.text.contains("\"bad.ARW\" – the file can’t be read"), "\(answer.text)")
            #expect(answer.text.contains("\"b.tif\" – its file is missing"))
        }
        let none = await rig.call("get_previews", ["ids": .array([.string(try rig.id("b.tif"))])])
        #expect(none.isError && none.jpeg == nil)
        for name in ["bad.ARW", "b.tif"] {
            #expect(await rig.call("inspect_photo", ["id": .string(try rig.id(name))]).isError)
        }
    }

    /// The region is of the photo as shown: compared with the same part of the whole picture.
    private func checkRegion(_ crop: FrameCrop?, shown: CGSize) async throws {
        let rig = try await AgentRig(["a.tif"], width: 600, height: 400, session: false)
        try await rig.previewsBuilt()
        var edit = rig.model.defaultFrameEdit()
        edit.crop = crop
        rig.model.frames[try rig.index("a.tif")].edit = edit
        try await rig.start()
        let id = JSONValue.string(try rig.id("a.tif"))

        let whole = await rig.call("inspect_photo", ["id": id, "look": "plain"])
        let wholeImage = try decode(whole.jpeg)
        #expect(CGSize(width: wholeImage.width, height: wholeImage.height) == shown)
        #expect(whole.text.contains("the whole photo, plain look") && whole.text.contains("per picture pixel: 1."), "\(whole.text)")

        // So that a region taken from the wrong place would be noticed.
        #expect(difference(try mean(wholeImage, CGRect(x: 0, y: 0, width: 0.5, height: 0.5)), try mean(wholeImage, CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5))) > 12)
        for (x, y) in [(0.0, 0.0), (0.5, 0.5), (0.5, 0.0)] {
            let part = await rig.call("inspect_photo", ["id": id, "look": "plain", "region": ["x": .number(x), "y": .number(y), "width": 0.5, "height": 0.5]])
            let image = try decode(part.jpeg)
            // Half each way, enlarged twice.
            #expect(CGSize(width: image.width, height: image.height) == shown, "\(part.text)")
            #expect(part.text.contains("per picture pixel: 0.5."), "\(part.text)")
            #expect(difference(try mean(image), try mean(wholeImage, CGRect(x: x, y: y, width: 0.5, height: 0.5))) < 6, "\(x) \(y)")
        }
        let film = await rig.call("inspect_photo", ["id": id, "region": ["x": 0, "y": 0, "width": 0.5, "height": 0.5]])
        #expect(film.jpeg != nil && film.text.contains("film look") && !film.text.contains("never edited"))
        #expect(rig.model.loupeKey(rig.model.frames[try rig.index("a.tif")].id, .filmDetail).flatMap(rig.model.loupeStore.image) != nil)
    }

    @Test func regionOfAPhoto() async throws {
        try await checkRegion(nil, shown: CGSize(width: 600, height: 400))
    }

    @Test func regionOfATurnedPhoto() async throws {
        try await checkRegion(FrameCrop(quarterTurns: 1), shown: CGSize(width: 400, height: 600))
    }

    @Test func regionOfACroppedPhoto() async throws {
        try await checkRegion(
            FrameCrop(rect: FrameCrop.Rect(centerX: 0.4, centerY: 0.4, width: 0.5, height: 1.0 / 3), ratio: .free),
            shown: CGSize(width: 300, height: 200)
        )
    }

    @Test func regionsAreClampedAndTooSmallOnesRefused() async throws {
        func region(_ x: Double, _ y: Double, _ width: Double, _ height: Double) throws -> CGRect {
            try AgentAccess.region(AgentArguments(["x": .number(x), "y": .number(y), "width": .number(width), "height": .number(height)]))
        }
        #expect(try region(0.75, 0.5, 1, 1) == CGRect(x: 0.75, y: 0.5, width: 0.25, height: 0.5))
        #expect(try region(0.98, 0, 0.5, 0.02).height == 0.02)
        #expect(throws: AgentProblem.self) { try region(0.99, 0, 0.5, 0.5) }
        #expect(throws: AgentProblem.self) { try region(0, 0, 0.5, 0.01) }
        #expect(throws: AgentProblem.self) { try region(-0.1, 0, 0.5, 0.5) }
        #expect(throws: AgentProblem.self) { try AgentAccess.region(AgentArguments(["x": 0, "y": 0, "width": 1])) }

        let rig = try await AgentRig(["a.tif"], width: 600, height: 400)
        let id = JSONValue.string(try rig.id("a.tif"))
        let never = await rig.call("inspect_photo", ["id": id])
        #expect(never.jpeg != nil && never.text.contains("never edited"), "\(never.text)")
        #expect(await rig.call("inspect_photo", ["id": id, "region": "left"]).isError)
        #expect(await rig.call("inspect_photo", [:]).isError)
    }

    @Test func compareShowsThePlainPhotoFirstAndChangesNothing() async throws {
        let rig = try await AgentRig(["a.tif"], width: 600, height: 400, session: false)
        let pack = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Packs/KodakStarterPack")
        rig.model.importAddons(urls: [pack.appendingPathComponent("Stocks/trix_400.latentstock").standardizedFileURL])
        try await rig.previewsBuilt()
        try await rig.start()
        let i = try rig.index("a.tif")
        let id = JSONValue.string(try rig.id("a.tif"))
        let preview = rig.model.catalogStore.previewURL(for: rig.model.frames[i].id)
        let before = rig.model.frames[i]
        let data = try Data(contentsOf: preview)

        let answer = await rig.call("compare_films", ["id": id, "films": ["stock:trix_400", "stock:nope", "stock:liminal_640t"], "exposure": 1])
        #expect(!answer.isError, "\(answer.text)")
        #expect(answer.text.contains("\"a.tif\", films at +1.00 EV:\n1. "))
        #expect(answer.text.contains("1. plain photo\n2. ") && answer.text.contains("(stock:trix_400)\n3. ") && answer.text.contains("(stock:liminal_640t)"))
        #expect(answer.text.contains("Not compared: \"stock:nope\""))
        let sheet = try decode(answer.jpeg)
        #expect(max(sheet.width, sheet.height) <= 1568)

        let after = rig.model.frames[i]
        #expect(after.edit == before.edit && after.history == before.history && after.previewKey == before.previewKey)
        #expect(after.flag == before.flag && after.rating == before.rating && after.comment == before.comment)
        #expect(try Data(contentsOf: preview) == data)

        #expect(await rig.call("compare_films", ["id": id, "films": ["stock:nope"]]).isError)
        #expect(await rig.call("compare_films", ["id": id, "films": ["stock:trix_400"], "exposure": 9]).isError)
    }

    @Test func comparedFilmsAsFiles() async throws {
        let rig = try await AgentRig(["a.tif"], width: 600, height: 400)
        let id = try rig.id("a.tif")
        let before = rig.model.frames[try rig.index("a.tif")]
        let input: [String: JSONValue] = ["id": .string(id), "films": ["stock:nope", "stock:liminal_640t"], "exposure": 1]
        let answer = await rig.call("compare_films", input.merging(["output": "files"]) { $1 })
        #expect(!answer.isError && answer.jpeg == nil, "\(answer.text)")
        #expect(answer.text.contains("1. plain photo – \(id)-plain-1.jpg\n2. "))
        #expect(answer.text.contains("(stock:liminal_640t) – \(id)-film-2.jpg\nFiles are in "))
        #expect(answer.text.contains("Not compared: \"stock:nope\""))
        let saved = try files(answer)
        #expect(saved.count == 2)
        let pictures = try saved.map { try decode(Data(contentsOf: $0)) }
        #expect(pictures.allSatisfy { $0.width == 600 && $0.height == 400 })

        // The same pictures as on the sheet, in the same order.
        let sheet = await rig.call("compare_films", input)
        let expected = try decode(ContactSheet.jpeg(pictures.map { .picture($0) }))
        let shown = try decode(sheet.jpeg)
        #expect(shown.width == expected.width && shown.height == expected.height)
        for x in [0.0, 0.5] {
            for y in [0.0, 0.5] {
                let part = CGRect(x: x, y: y, width: 0.5, height: 0.5)
                #expect(difference(try mean(shown, part), try mean(expected, part)) < 3)
            }
        }
        #expect(difference(try mean(pictures[0]), try mean(pictures[1])) > 3)

        let after = rig.model.frames[try rig.index("a.tif")]
        #expect(after.edit == before.edit && after.history == before.history)
        #expect(await rig.call("compare_films", input.merging(["output": "file"]) { $1 }).isError)
    }

    @Test func compareFilmsMatchesApplyFilmBaseAfterEarlierEdit() async throws {
        let rig = try await AgentRig(["a.tif"], width: 600, height: 400, session: false)
        let pack = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Packs/KodakStarterPack")
        rig.model.importAddons(urls: [pack.appendingPathComponent("Stocks/trix_400.latentstock").standardizedFileURL])
        let i = try rig.index("a.tif")
        var start = rig.model.defaultFrameEdit()
        start.crop = FrameCrop(quarterTurns: 1, rect: .init(centerX: 0.4, centerY: 0.5, width: 0.6, height: 0.8))
        start.settings.whiteBalanceKelvin = 4200
        start.settings.exposureEV = 1.0
        rig.model.frames[i].edit = start
        try await rig.previewsBuilt()
        try await rig.start()
        let id = JSONValue.string(try rig.id("a.tif"))

        // First change in this session shifts stock and exposure drastically.
        let applied = await rig.call("apply_film", ["photos": [["id": id, "film": "stock:trix_400", "exposure": -2.5]]])
        #expect(!applied.isError, "\(applied.text)")

        // compare_films must still render on the session-start base (crop, WB, +1.0 EV), not on the intermediate edit.
        let compared = await rig.call("compare_films", ["id": id, "films": ["stock:liminal_640t"]])
        #expect(compared.text.contains("\"a.tif\":\n1. "))
        #expect(!compared.isError, "\(compared.text)")
        let comparedSheet = try decode(compared.jpeg)

        let small = try #require(await rig.model.smallCopy(of: rig.model.frames[i].id))
        let worker = try #require(rig.model.worker)
        let film = try rig.agent.film("stock:liminal_640t")
        let expectedPlain = try #require(ThumbnailStore.decode(await worker.makeUnprocessedImage(small.image, exposureEV: start.settings.exposureEV, crop: start.crop)))
        let expectedOptions = try #require(rig.model.batchRenderOptions(for: AgentAccess.look(film, exposure: nil, on: start)))
        let expectedFilm = try #require(ThumbnailStore.decode(await worker.makeBatchThumbnail(
            proxy: small.image, options: expectedOptions, maxLongEdge: PreviewThumbnail.defaultMaxLongEdge, crop: start.crop
        )))
        let expectedSheet = try decode(ContactSheet.jpeg([.picture(expectedPlain), .picture(expectedFilm)]))
        #expect(comparedSheet.width == expectedSheet.width && comparedSheet.height == expectedSheet.height)
        #expect(difference(try mean(comparedSheet), try mean(expectedSheet)) < 1)

        // Applying that same film via apply_film yields the exact edit used to render compare_films.
        let appliedLiminal = await rig.call("apply_film", ["photos": [["id": id, "film": "stock:liminal_640t"]]])
        #expect(!appliedLiminal.isError, "\(appliedLiminal.text)")
        #expect(rig.model.frames[i].edit == AgentAccess.look(film, exposure: nil, on: start))

        // Contrast against the intermediate -2.5 EV edit: must differ clearly.
        let wrongEdit = start.applyingStock("trix_400")
        var wrongWithExposure = wrongEdit
        wrongWithExposure.settings.exposureEV = -2.5
        let wrongPlain = try #require(ThumbnailStore.decode(await worker.makeUnprocessedImage(small.image, exposureEV: wrongWithExposure.settings.exposureEV, crop: wrongWithExposure.crop)))
        let wrongOptions = try #require(rig.model.batchRenderOptions(for: AgentAccess.look(film, exposure: nil, on: wrongWithExposure)))
        let wrongFilm = try #require(ThumbnailStore.decode(await worker.makeBatchThumbnail(
            proxy: small.image, options: wrongOptions, maxLongEdge: PreviewThumbnail.defaultMaxLongEdge, crop: wrongWithExposure.crop
        )))
        let wrongSheet = try decode(ContactSheet.jpeg([.picture(wrongPlain), .picture(wrongFilm)]))
        #expect(difference(try mean(comparedSheet), try mean(wrongSheet)) > 15)

        // Also check an unedited photo after apply_film: compare_films must still use session start (defaultFrameEdit), not frame.edit.
        let rig2 = try await AgentRig(["b.tif"], width: 600, height: 400, session: false)
        try await rig2.previewsBuilt()
        try await rig2.start()
        let id2 = JSONValue.string(try rig2.id("b.tif"))
        let i2 = try rig2.index("b.tif")
        #expect(await rig2.call("apply_film", ["photos": [["id": id2, "exposure": -2.5]]]).isError == false)
        let compared2 = await rig2.call("compare_films", ["id": id2, "films": ["stock:liminal_640t"]])
        let comparedSheet2 = try decode(compared2.jpeg)
        let small2 = try #require(await rig2.model.smallCopy(of: rig2.model.frames[i2].id))
        let worker2 = try #require(rig2.model.worker)
        let defEdit = rig2.model.defaultFrameEdit()
        let defPlain = try #require(ThumbnailStore.decode(await worker2.makeUnprocessedImage(small2.image, exposureEV: defEdit.settings.exposureEV, crop: defEdit.crop)))
        let defFilmItem = try rig2.agent.film("stock:liminal_640t")
        let defOptions = try #require(rig2.model.batchRenderOptions(for: AgentAccess.look(defFilmItem, exposure: nil, on: defEdit)))
        let defFilm = try #require(ThumbnailStore.decode(await worker2.makeBatchThumbnail(
            proxy: small2.image, options: defOptions, maxLongEdge: PreviewThumbnail.defaultMaxLongEdge, crop: defEdit.crop
        )))
        let defSheet = try decode(ContactSheet.jpeg([.picture(defPlain), .picture(defFilm)]))
        #expect(difference(try mean(comparedSheet2), try mean(defSheet)) < 1)
    }

    @Test func stopEndsAWaitingCall() async throws {
        let rig = try await AgentRig(["a.tif", "b.tif"], session: false)
        rig.model.cancelBatchPreviews()
        for frame in rig.model.frames { rig.model.frames[rig.model.library.index(of: frame.id)!].previewKey = nil }
        try await rig.start()
        let ids: JSONValue = .array([.string(try rig.id("a.tif")), .string(try rig.id("b.tif"))])
        let call = Task { await rig.call("get_previews", ["ids": ids]) }
        try await rig.app.wait("the call") { rig.agent.activity == "Looking at 2 photos" }
        rig.agent.stop()
        let answer = await call.value
        #expect(answer.isError && answer.text.contains("The user stopped this session"))
        try await rig.previewsBuilt()
        #expect(rig.model.library.rolls.isEmpty)
    }
}

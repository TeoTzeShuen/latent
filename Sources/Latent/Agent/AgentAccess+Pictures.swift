import AgentLink
import CoreGraphics
import FilmSimCore
import Foundation

// What the agent can look at. Nothing here changes a photo.
extension AgentAccess {
    /// A call for pictures answers after this with what is ready; the rest goes on in the background.
    var previewLimit: Duration { callLimit * 4 / 5 }

    static let previewCount = 1...12
    /// As files, which need not fit on a sheet.
    static let previewFileCount = 1...50
    static let filmCount = 1...8
    /// Smallest side of a region, as a part of the photo.
    static let minRegion = 0.02

    private func isPlain(_ input: AgentArguments) throws -> Bool {
        let look = try input.string("look") ?? "film"
        guard look == "film" || look == "plain" else { throw AgentProblem("“look” must be film or plain.") }
        return look == "plain"
    }

    // MARK: - Files

    /// Whether the agent wants `file` instead of `picture`, the picture in the answer.
    private func wantsFile(_ input: AgentArguments, _ picture: String, _ file: String) throws -> Bool {
        let output = try input.string("output") ?? picture
        guard output == picture || output == file else { throw AgentProblem("“output” must be \(picture) or \(file).") }
        return output == file
    }

    /// Each picture as a JPEG of its own, at its size; nil for a note.
    private func jpegs(_ cells: [ContactSheet.Cell?]) async throws -> [Data?] {
        let result = await Task.detached(priority: .userInitiated) {
            cells.map { cell -> Data? in
                guard case let .picture(image) = cell else { return nil }
                return ContactSheet.jpeg(image, size: CGSize(width: image.width, height: image.height))
            }
        }.value
        try Task.checkCancellation()
        return result
    }

    private static func place(of file: URL) -> String { "Files are in \(file.deletingLastPathComponent().path) until the session ends." }

    /// Saves a picture in the session's folder. The number keeps an earlier picture of the same photo. On the main actor, so that
    /// nothing is written while the session ends and its folder goes.
    private func save(_ jpeg: Data?, _ id: String, plain: Bool) throws -> URL {
        guard let jpeg, let session else { throw AgentProblem("The picture couldn’t be saved.") }
        do {
            let folder = try session.pictureFolder ?? ScratchFolder.make("LatentAgent")
            let number = session.pictureCount + 1
            note { $0.pictureFolder = folder; $0.pictureCount = number }
            let url = folder.appendingPathComponent("\(id)-\(plain ? "plain" : "film")-\(number).jpg")
            try jpeg.write(to: url)
            return url
        } catch {
            throw AgentProblem("The picture couldn’t be saved: \(error.localizedDescription)")
        }
    }

    // MARK: - Contact sheet

    func getPreviews(_ input: AgentArguments) async throws -> AgentAnswer {
        try input.allow("ids", "look", "output")
        let asFiles = try wantsFile(input, "sheet", "files")
        let ids = try input.strings("ids", count: asFiles ? Self.previewFileCount : Self.previewCount)
        let plain = try isPlain(input)
        activity = "Looking at \(ids.count) photo\(ids.count == 1 ? "" : "s")"
        let deadline = ContinuousClock.now + previewLimit
        let found = ids.map { photo($0) }
        var cells: [ContactSheet.Cell?] = []
        var problems: [Int: String] = [:]
        var wanted: [UUID] = []
        for (i, result) in found.enumerated() {
            switch result {
            case let .failure(problem):
                cells.append(.note("unknown id"))
                problems[i] = problem.text
            case let .success(frame):
                cells.append(nil)
                if let frame = await model.checkedFrame(frame.id), model.needsPreview(frame) { wanted.append(frame.id) }
                try Task.checkCancellation()
            }
        }
        model.requestPreviewsFirst(wanted)

        var made = 0
        while true {
            var isReading = false
            for (i, result) in found.enumerated() where cells[i] == nil {
                guard let id = try? result.get().id else { continue }
                let frame = model.library.frame(id)
                func fail(_ short: String, _ long: String) {
                    cells[i] = .note(short)
                    problems[i] = long
                }
                if frame == nil || frame?.isOffline == true {
                    fail("missing", "its file is missing")
                } else if model.previewFailures.contains(id) {
                    fail("can’t be read", "the file can’t be read")
                } else if model.queuedPreviews.contains(id) {
                    continue
                } else if let frame, model.needsPreview(frame) {
                    model.requestPreviewsFirst([id])
                } else if !plain {
                    // Read from disk in the background.
                    if let image = model.thumbnails.load(id) { cells[i] = .picture(image) } else { isReading = true }
                } else if let frame, made == 0 || ContinuousClock.now < deadline {
                    // Only a photo whose small copy was cleared away takes a RAW decode here.
                    let image = await plainPicture(of: frame)
                    try Task.checkCancellation()
                    if let image {
                        cells[i] = .picture(image)
                        made += 1
                    } else if !model.queuedPreviews.contains(id) {
                        fail("can’t be read", "the file can’t be read")
                    }
                }
            }
            let now = ContinuousClock.now
            // A thumbnail being read is a moment away.
            if !cells.contains(where: { $0 == nil }) || (now >= deadline && (!isReading || now >= deadline + .seconds(1))) { break }
            try await Task.sleep(for: .milliseconds(30))
        }

        let short = shortIDs()
        var files: [Int: URL] = [:]
        if asFiles {
            let jpegs = try await jpegs(cells)
            for (i, cell) in cells.enumerated() {
                guard case .picture = cell, let frame = try? found[i].get() else { continue }
                files[i] = try save(jpegs[i], short[frame.id] ?? frame.id.uuidString, plain: plain)
            }
        }
        var lines: [String] = []
        var pending: [String] = []
        for (i, result) in found.enumerated() {
            guard let frame = try? result.get() else {
                lines.append("\(i + 1). \(Self.quoted(ids[i])): \(problems[i] ?? "")")
                continue
            }
            var parts = ["\(i + 1). \(short[frame.id] ?? ids[i]) \(Self.quoted(frame.name))"]
            if let flag = frame.flag { parts.append(flag.rawValue) }
            if frame.rating > 0 { parts.append("\(frame.rating) star\(frame.rating == 1 ? "" : "s")") }
            if let problem = problems[i] { parts.append("– \(problem)") }
            if let file = files[i] { parts.append("– \(file.lastPathComponent)") }
            if cells[i] == nil {
                parts.append("– being prepared")
                pending.append(short[frame.id] ?? ids[i])
                cells[i] = .note("being prepared")
            }
            lines.append(parts.joined(separator: " "))
        }
        if !pending.isEmpty {
            lines.append("\(pending.count) still being prepared; ask for them again in a moment: \(pending.joined(separator: ", ")).")
        }
        if !plain, found.contains(where: { (try? $0.get()).map { $0.edit == nil } == true }) {
            lines.append("Never edited photos are shown in the default film.")
        }

        if let file = files.values.first { lines.append(Self.place(of: file)) }

        let sheet = cells.compactMap { $0 }
        let hasPicture = sheet.contains { if case .picture = $0 { true } else { false } }
        guard hasPicture else { return AgentAnswer(lines.joined(separator: "\n"), isError: pending.isEmpty) }
        if asFiles { return AgentAnswer(lines.joined(separator: "\n")) }
        let jpeg = await Task.detached(priority: .userInitiated) { ContactSheet.jpeg(sheet) }.value
        try Task.checkCancellation()
        return AgentAnswer(lines.joined(separator: "\n"), jpeg: jpeg)
    }

    /// Without the film look, from the small copy.
    private func plainPicture(of frame: RollFrame) async -> CGImage? {
        guard let worker = model.worker, let small = await model.smallCopy(of: frame.id) else { return nil }
        let exposure = frame.edit?.settings.exposureEV ?? 0
        guard let data = try? await worker.makeUnprocessedImage(small.image, exposureEV: exposure, crop: frame.edit?.crop) else { return nil }
        return await Task.detached(priority: .userInitiated) { ThumbnailStore.decode(data) }.value
    }

    /// The photo, checked to be there and readable.
    private func readablePhoto(_ id: String) async throws -> RollFrame {
        let found = try photo(id).get()
        let frame = await model.checkedFrame(found.id)
        try Task.checkCancellation()
        guard let frame, !frame.isOffline else { throw AgentProblem("The file of \(Self.quoted(found.name)) is missing.") }
        guard !model.previewFailures.contains(frame.id) else { throw AgentProblem("\(Self.quoted(frame.name)) can’t be read.") }
        return frame
    }

    // MARK: - One photo

    func inspectPhoto(_ input: AgentArguments) async throws -> AgentAnswer {
        try input.allow("id", "look", "region", "output")
        let asFile = try wantsFile(input, "image", "file")
        let id = try input.required("id", input.string("id"))
        let plain = try isPlain(input)
        let region = try input.object("region").map(Self.region)
        var frame = try await readablePhoto(id)
        activity = "Checking \(frame.name)"

        let kind: DarkroomViewModel.LoupeKind = region == nil ? (plain ? .before : .film) : (plain ? .detail : .filmDetail)
        guard let key = model.loupeKey(frame.id, kind) else { throw AgentProblem("That photo is gone.") }
        var image = model.loupeStore.image(key)
        if image == nil {
            image = await model.loupeImage(frame.id, kind)
            try Task.checkCancellation()
            if let image { model.loupeStore.insert(image, for: key) }
        }
        frame = model.library.frame(frame.id) ?? frame
        guard var image else {
            throw AgentProblem("\(Self.quoted(frame.name)) \(frame.isOffline ? "is missing its file" : "can’t be read").")
        }

        // How many of the photo's pixels, after its crop, the shown part is wide and the rendered picture stands for.
        let photoWidth = Double(frame.croppedSize?.width ?? image.width)
        var photoPixels = photoWidth
        var longEdge = Double(ContactSheet.maxLongEdge)
        if let region {
            let rect = CGRect(
                x: region.minX * Double(image.width), y: region.minY * Double(image.height),
                width: region.width * Double(image.width), height: region.height * Double(image.height)
            ).integral
            guard let part = image.cropping(to: rect) else { throw AgentProblem("That region has no pixels.") }
            photoPixels = photoWidth * Double(part.width) / Double(image.width)
            image = part
            // A small part is enlarged, but not to more than twice the decoded pixels.
            longEdge = min(longEdge, 2 * Double(max(part.width, part.height)))
        } else {
            longEdge = min(longEdge, Double(max(image.width, image.height)))
        }
        let scale = longEdge / Double(max(image.width, image.height))
        let size = CGSize(width: (Double(image.width) * scale).rounded(), height: (Double(image.height) * scale).rounded())
        let picture = image
        let jpeg = await Task.detached(priority: .userInitiated) { ContactSheet.jpeg(picture, size: size) }.value
        try Task.checkCancellation()

        var lines = ["\(shortIDs()[frame.id] ?? id) \(Self.quoted(frame.name)): \(region == nil ? "the whole photo" : "a region"), "
            + "\(plain ? "plain" : "film") look, \(Int(size.width))×\(Int(size.height)). "
            + "photo pixels per picture pixel: \((photoPixels / size.width).formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US_POSIX")))). No grain."]
        if !plain, frame.edit == nil {
            let stockID = model.defaultFrameEdit().settings.stockID
            let name = model.stocks.first { $0.id == stockID }?.name ?? stockID
            lines.append("This photo was never edited, so this is the default film (\(Self.quoted(name))).")
        }
        if asFile {
            let file = try save(jpeg, shortIDs()[frame.id] ?? frame.id.uuidString, plain: plain)
            lines.append("Saved until the session ends: \(file.path)")
            return AgentAnswer(lines.joined(separator: "\n"))
        }
        return AgentAnswer(lines.joined(separator: "\n"), jpeg: jpeg)
    }

    /// The part asked for, kept inside the photo.
    static func region(_ input: AgentArguments) throws -> CGRect {
        try input.allow("x", "y", "width", "height")
        let x = try input.required("x", input.number("x", in: 0...1))
        let y = try input.required("y", input.number("y", in: 0...1))
        let width = min(try input.required("width", input.number("width", in: 0...1)), 1 - x)
        let height = min(try input.required("height", input.number("height", in: 0...1)), 1 - y)
        // With room for rounding: 1 - 0.98 is a little less than 0.02.
        guard min(width, height) >= minRegion - 1e-9 else {
            throw AgentProblem("The region is too small: each side must be at least 2 % of the photo, inside it.")
        }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    // MARK: - Films side by side

    func compareFilms(_ input: AgentArguments) async throws -> AgentAnswer {
        try input.allow("id", "films", "exposure", "output")
        let asFiles = try wantsFile(input, "sheet", "files")
        let id = try input.required("id", input.string("id"))
        let filmIDs = try input.strings("films", count: Self.filmCount)
        let exposure = try input.number("exposure", in: Self.exposureRange)
        var films: [FilmStripItem] = []
        var unusable: [String] = []
        for filmID in filmIDs {
            do { films.append(try film(filmID)) }
            catch let problem as AgentProblem { unusable.append("\(Self.quoted(filmID)): \(problem.text)") }
        }
        guard !films.isEmpty else { throw AgentProblem("None of these can be used. " + unusable.joined(separator: "; ")) }
        var frame = try await readablePhoto(id)
        activity = "Comparing films on \(frame.name)"

        let deadline = ContinuousClock.now + previewLimit
        // A preview being built makes the small copy too; only wait for it, and let it go first.
        if model.queuedPreviews.contains(frame.id) { model.requestPreviewsFirst([frame.id]) }
        var small = await model.smallCopy(of: frame.id)
        while small == nil, model.queuedPreviews.contains(frame.id), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
            small = await model.smallCopy(of: frame.id)
        }
        try Task.checkCancellation()
        frame = model.library.frame(frame.id) ?? frame
        guard let small, let worker = model.worker else {
            throw AgentProblem(model.queuedPreviews.contains(frame.id)
                ? "\(Self.quoted(frame.name)) is still being prepared. Ask again in a few seconds."
                : "\(Self.quoted(frame.name)) can’t be read.")
        }

        // Same base as apply_film: the photo's look when the session started.
        let startFrame = session?.original[frame.id] ?? frame
        let base = startFrame.edit ?? model.defaultFrameEdit()
        var cells: [ContactSheet.Cell] = []
        // Only the films get this exposure; the plain photo keeps its own.
        let ev = exposure.map { String(format: ", films at %+.2f EV", $0) } ?? ""
        var lines = ["\(shortIDs()[frame.id] ?? id) \(Self.quoted(frame.name))\(ev):"]

        let plain = try? await worker.makeUnprocessedImage(small.image, exposureEV: base.settings.exposureEV, crop: base.crop)
        try Task.checkCancellation()
        guard let image = ThumbnailStore.decode(plain) else { throw AgentProblem("\(Self.quoted(frame.name)) can’t be shown.") }
        cells.append(.picture(image))
        lines.append("1. plain photo")

        for item in films {
            var data: Data?
            if let options = model.batchRenderOptions(for: Self.look(item, exposure: exposure, on: base)) {
                data = try? await worker.makeBatchThumbnail(
                    proxy: small.image, options: options, maxLongEdge: PreviewThumbnail.defaultMaxLongEdge, crop: base.crop
                )
            }
            try Task.checkCancellation()
            guard let image = ThumbnailStore.decode(data) else {
                unusable.append("\(Self.quoted(item.id)): it couldn’t be rendered")
                continue
            }
            cells.append(.picture(image))
            lines.append("\(cells.count). \(Self.quoted(item.title)) (\(item.id))")
        }
        guard cells.count > 1 else { throw AgentProblem("None of these could be rendered. " + unusable.joined(separator: "; ")) }
        if asFiles {
            // The first line is the photo's name, then one per picture.
            var file: URL?
            for (i, jpeg) in try await jpegs(cells).enumerated() {
                let saved = try save(jpeg, shortIDs()[frame.id] ?? frame.id.uuidString, plain: i == 0)
                lines[i + 1] += " – \(saved.lastPathComponent)"
                file = saved
            }
            if let file { lines.append(Self.place(of: file)) }
        }
        if !unusable.isEmpty { lines.append("Not compared: " + unusable.joined(separator: "; ")) }
        lines.append("Nothing was changed. No grain.")
        if asFiles { return AgentAnswer(lines.joined(separator: "\n")) }

        let sheet = cells
        let jpeg = await Task.detached(priority: .userInitiated) { ContactSheet.jpeg(sheet) }.value
        try Task.checkCancellation()
        return AgentAnswer(lines.joined(separator: "\n"), jpeg: jpeg)
    }
}

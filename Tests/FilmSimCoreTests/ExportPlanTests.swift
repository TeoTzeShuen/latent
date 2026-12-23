import Foundation
import ImageIO
import Testing
@testable import FilmSimCore

// Names, clashes and sizes of a batch, and how its files get into place.

private let folder = URL(fileURLWithPath: "/export", isDirectory: true)
private let subfolder = folder.appendingPathComponent("JPEG", isDirectory: true)
private let tiff = ExportPlan.Version(settings: ExportSettings(format: .tiff16), folder: folder)
private let jpeg = ExportPlan.Version(settings: ExportSettings(format: .jpeg), folder: subfolder)
private let stamp = FileStamp([URL(fileURLWithPath: #filePath)])!

private func plan(
    _ names: [String], _ versions: [ExportPlan.Version] = [tiff], existing: [Set<String>] = [[], []],
    _ choice: ExportPlan.ExistingFiles = .keepBoth, protected: Set<String> = []
) -> ExportPlan {
    ExportPlan(
        photos: names.map { ExportPlan.Photo(id: UUID(), baseName: $0, width: 60, height: 40) }, versions: versions,
        existing: Array(existing.prefix(versions.count)), choice: choice,
        mayReplace: { protected.contains($0.lastPathComponent) ? nil : stamp }
    )
}

/// The names each photo gets, with "!" in front of those that replace a file.
private func names(_ plan: ExportPlan) -> [[String]] {
    plan.entries.map { entry in zip(entry.files, entry.urls).map { ($0.replaces == nil ? "" : "!") + $1.lastPathComponent } }
}

@Suite struct ExportPlanTests {
    @Test func namesWithinTheBatch() {
        #expect(names(plan(["a", "b"])) == [["a.tiff"], ["b.tiff"]])
        // The same name from two or more folders.
        #expect(names(plan(["a", "a", "a"], [tiff, jpeg])) == [["a.tiff", "a.jpeg"], ["a-2.tiff", "a-2.jpeg"], ["a-3.tiff", "a-3.jpeg"]])
        // Only upper and lower case differ, or how the accent is stored.
        #expect(names(plan(["Dsc1", "DSC1"])) == [["Dsc1.tiff"], ["DSC1-2.tiff"]])
        #expect(names(plan(["caf\u{e9}", "cafe\u{301}"])).map(\.first) == ["caf\u{e9}.tiff", "cafe\u{301}-2.tiff"])
        // A photo that is really called "a-2".
        #expect(names(plan(["a", "a", "a-2"])) == [["a.tiff"], ["a-2.tiff"], ["a-2-2.tiff"]])
        #expect(names(plan(["a-2", "a", "a"])) == [["a-2.tiff"], ["a.tiff"], ["a-3.tiff"]])
        #expect(plan(["a", "a"]).clashes == 0)
        #expect(plan([]).entries.isEmpty)
    }

    @Test func versionsAndFolders() throws {
        let entry = try #require(plan(["a"], [tiff, jpeg]).entries.first)
        #expect(entry.urls.map(\.path) == ["/export/a.tiff", "/export/JPEG/a.jpeg"])
        #expect(entry.files.map(\.version) == [0, 1])
    }

    @Test func keepBothTakesOneNumberForBothVersions() {
        // Only the JPEG is there, and "-2" only as a TIFF.
        let result = plan(["a", "b"], [tiff, jpeg], existing: [["A-2.TIFF"], ["a.jpeg"]])
        #expect(names(result) == [["a-3.tiff", "a-3.jpeg"], ["b.tiff", "b.jpeg"]])
        #expect(result.clashes == 1)
        // Duplicates in the batch go on after the ones on disk.
        #expect(names(plan(["a", "a"], existing: [["a.tiff"]])) == [["a-2.tiff"], ["a-3.tiff"]])
        // The other version's ending in the folder is no clash.
        #expect(names(plan(["a"], existing: [["a.jpeg"]])) == [["a.tiff"]])
    }

    @Test func skipLeavesOutSingleFiles() {
        let result = plan(["a", "b", "a"], [tiff, jpeg], existing: [["a.tiff", "b.tiff"], ["b.jpeg"]], .skip)
        #expect(names(result) == [["a.jpeg"], [], ["a-2.tiff", "a-2.jpeg"]])
        #expect(result.entries[0].files.map(\.version) == [1])
        #expect(result.clashes == 3)
        #expect(result.entries[1].estimatedBytes == 0)
        // A skipped name still counts for the photos after it.
        #expect(names(plan(["a", "a"], existing: [["a.tiff"]], .skip)) == [[], ["a-2.tiff"]])
        #expect(names(plan(["a", "a"], existing: [["a.tiff", "a-2.tiff"]], .skip)) == [[], []])
    }

    @Test func replaceKeepsTheNames() {
        let result = plan(["a", "b"], [tiff, jpeg], existing: [["a.tiff"], []], .replace)
        #expect(names(result) == [["!a.tiff", "a.jpeg"], ["b.tiff", "b.jpeg"]])
        #expect(result.clashes == 1)
        // The same batch once more gives the same names.
        let batch = ["a", "A", "a-2", "b"]
        let first = plan(batch)
        let again = plan(batch, existing: [Set(first.entries.flatMap(\.urls).map(\.lastPathComponent))], .replace)
        #expect(names(again) == names(first).map { $0.map { "!\($0)" } })
        #expect(again.clashes == 4)
    }

    @Test func replaceNeverTouchesProtectedOrUncountedFiles() {
        // Neither version is replaced if one must not be.
        #expect(names(plan(["a"], [tiff, jpeg], existing: [["a.tiff"], ["a.jpeg", "a-2.jpeg"]], .replace, protected: ["a.jpeg"]))
            == [["a-3.tiff", "a-3.jpeg"]])
        // The first moves on to "-2", so the second can't have it, and "-3" was not in the question.
        let moved = plan(["a", "a"], existing: [["a.tiff", "a-3.tiff"]], .replace, protected: ["a.tiff"])
        #expect(names(moved) == [["a-2.tiff"], ["a-4.tiff"]])
        #expect(moved.clashes == 1)
        // The first jumps over the file the second will replace.
        let jumped = plan(["a", "a"], existing: [["a.tiff", "a-2.tiff"]], .replace, protected: ["a.tiff"])
        #expect(names(jumped) == [["a-3.tiff"], ["!a-2.tiff"]])
    }

    @Test func clashesDontDependOnTheChoice() {
        let existing: [Set<String>] = [["a.tiff", "a-2.tiff", "b.tiff"], ["A.JPEG", "c.jpeg"]]
        for choice in ExportPlan.ExistingFiles.allCases {
            #expect(plan(["a", "a", "b", "c", "d"], [tiff, jpeg], existing: existing, choice, protected: ["a.tiff"]).clashes == 5)
        }
    }

    @Test func versionsCollide() throws {
        func version(_ format: ExportFormat, _ path: String) -> ExportPlan.Version {
            ExportPlan.Version(settings: ExportSettings(format: format), folder: URL(fileURLWithPath: path, isDirectory: true))
        }
        #expect(ExportPlan.versionsCollide([version(.tiff16, "/export"), version(.tiff32, "/Export/")]))
        #expect(!ExportPlan.versionsCollide([version(.tiff16, "/export"), version(.png16, "/export")]))
        #expect(!ExportPlan.versionsCollide([version(.tiff16, "/export"), version(.tiff32, "/export/sub")]))
        #expect(!ExportPlan.versionsCollide([version(.tiff16, "/export")]))
        try withTempDir { dir in
            let link = dir.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)
            #expect(ExportPlan.versionsCollide([version(.tiff16, dir.path), version(.tiff16, link.path)]))
        }
    }

    @Test func estimates() throws {
        func bytes(_ width: Int, _ height: Int, _ format: ExportFormat, longEdge: Int? = nil) -> Double {
            var settings = ExportSettings(format: format)
            settings.limitsSize = longEdge != nil
            settings.longEdge = longEdge ?? 2048
            return Double(ExportPlan.estimatedBytes(width: width, height: height, settings: settings))
        }
        // The figures of the spec for 42 megapixels.
        #expect(abs(bytes(7968, 5320, .tiff16) / 254e6 - 1) < 0.01)
        #expect(abs(bytes(7968, 5320, .tiff32) / 509e6 - 1) < 0.01)
        #expect(abs(bytes(8000, 4000, .tiff16, longEdge: 2000) / 12e6 - 1) < 0.01)
        // Never enlarged.
        #expect(bytes(800, 400, .jpeg, longEdge: 2000) == bytes(800, 400, .jpeg))

        // Real files, and the sum only counts what is written.
        try withTempDir { dir in
            for format in [ExportFormat.tiff16, .tiff32] {
                let url = dir.appendingPathComponent("a.tiff")
                var settings = ExportSettings(format: format)
                settings.limitsSize = true
                settings.longEdge = 200
                try ImageExporter.export(noise(400, 200), to: url, settings: settings, details: nil)
                let excess = try ExportPlan.estimatedBytes(width: 400, height: 200, settings: settings) - Int64(Data(contentsOf: url).count)
                #expect((0...20_000).contains(excess))
            }
        }
        let all = plan(["a", "b"], [tiff, jpeg]).estimatedBytes
        let some = plan(["a", "b"], [tiff, jpeg], existing: [["a.tiff"], []], .skip).estimatedBytes
        #expect(Double(all - some) == bytes(60, 40, .tiff16))
    }

    @Test func unknownSizesCountLikeTheOthers() {
        func total(_ sizes: [(Int, Int)]) -> Int64 {
            ExportPlan(
                photos: sizes.map { ExportPlan.Photo(id: UUID(), baseName: "a", width: $0.0, height: $0.1) }, versions: [tiff],
                existing: [[]], choice: .keepBoth, mayReplace: { _ in nil }
            ).estimatedBytes
        }
        #expect(total([(1000, 1000), (3000, 1000), (0, 0)]) == total([(1000, 1000), (3000, 1000), (2000, 1000)]))
        #expect(abs(Double(total([(0, 0)])) / 240e6 - 1) < 0.01)
    }

    @Test func safeNames() {
        let names = [
            "Portugal": "Portugal", "  2024 May \n": "2024 May", "a/b": "a:b", "a:b": "a-b", "..": "", ".": "", "": "",
            " . .hidden": "hidden", "../../etc": ":..:etc", "v1.2": "v1.2",
        ]
        for (text, name) in names { #expect(ExportFiles.folderName(text) == name, "\(text)") }
        #expect(ExportFiles.baseName(photo: "DSC1", film: "portra_400") == "DSC1_portra_400")
        #expect(ExportFiles.baseName(photo: "DSC1", film: "a/b") == "DSC1_a:b")
    }
}

// MARK: - Files

private func write(_ text: String, _ url: URL) throws {
    try Data(text.utf8).write(to: url)
}

private func text(_ url: URL) -> String? {
    (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
}

private func noise(_ width: Int, _ height: Int) -> LinearImage {
    LinearImage(width: width, height: height, pixels: (0..<width * height * 4).map { _ in Float.random(in: 0...1) })
}

/// A folder of the temporary files and one to export to, on the same disk.
private struct Bench {
    let temporary: URL, out: URL

    init(in dir: URL) throws {
        temporary = dir.appendingPathComponent("temporary-\(UUID().uuidString)", isDirectory: true)
        out = dir.appendingPathComponent("out-\(UUID().uuidString)", isDirectory: true)
        for url in [temporary, out] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    }

    /// Existing files "old a.tiff", …, and the plan for a photo "a" as TIFF and JPEG in the same folder.
    func entry(existing: [String], _ choice: ExportPlan.ExistingFiles) throws -> ExportPlan.Entry {
        for name in existing { try write("old \(name)", out.appendingPathComponent(name)) }
        return ExportPlan(
            photos: [ExportPlan.Photo(id: UUID(), baseName: "a", width: 1, height: 1)],
            versions: [ExportFormat.tiff16, .jpeg].map { ExportPlan.Version(settings: ExportSettings(format: $0), folder: out) },
            existing: [try ExportFiles.names(in: out), try ExportFiles.names(in: out)], choice: choice, mayReplace: { FileStamp([$0]) }
        ).entries[0]
    }

    func finished(_ entry: ExportPlan.Entry) throws -> [URL] {
        try entry.files.map {
            let url = temporary.appendingPathComponent("finished.\($0.fileExtension)")
            try write("new \($0.fileExtension)", url)
            return url
        }
    }

    func place(_ entry: ExportPlan.Entry) throws -> [String] {
        try ExportFiles.place(finished(entry), for: entry).map(\.lastPathComponent)
    }

    /// Everything in the folder, by name.
    var files: [String: String] {
        get throws {
            Dictionary(uniqueKeysWithValues: try ExportFiles.names(in: out).filter { !$0.hasPrefix("._") }.map {
                ($0, text(out.appendingPathComponent($0)) ?? "?")
            })
        }
    }
}

/// Runs `body` with a small disk of its own, always detached again.
private func withDisk(_ fileSystem: String, megabytes: Int, _ body: (URL) throws -> Void) throws {
    func hdiutil(_ arguments: String...) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
    try withTempDir { dir in
        let image = dir.appendingPathComponent("latent-e2a-\(fileSystem).dmg").path
        let mount = dir.appendingPathComponent("disk", isDirectory: true)
        try #require(try hdiutil("create", "-size", "\(megabytes)m", "-fs", fileSystem, "-volname", "LATENT-E2A", image))
        try #require(try hdiutil("attach", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image))
        defer { #expect((try? hdiutil("detach", "-force", mount.path)) == true) }
        try body(mount)
    }
}

private func checkPlacing(in dir: URL) throws {
    func bench(_ existing: [String], _ choice: ExportPlan.ExistingFiles) throws -> (Bench, ExportPlan.Entry) {
        let bench = try Bench(in: dir)
        return (bench, try bench.entry(existing: existing, choice))
    }
    let new = ["a.tiff": "new tiff", "a.jpeg": "new jpeg"]
    let new2 = ["a-2.tiff": "new tiff", "a-2.jpeg": "new jpeg"]

    // Free names.
    var (at, entry) = try bench([], .keepBoth)
    #expect(try at.place(entry) == ["a.tiff", "a.jpeg"])
    #expect(try at.files == new)
    #expect(try ExportFiles.names(in: at.temporary).isEmpty)

    // Replace one, and both.
    (at, entry) = try bench(["a.jpeg"], .replace)
    #expect(try at.place(entry) == ["a.tiff", "a.jpeg"])
    #expect(try at.files == new)
    (at, entry) = try bench(["a.tiff", "a.jpeg"], .replace)
    #expect(try at.place(entry) == ["a.tiff", "a.jpeg"])
    #expect(try at.files == new)

    // The second name turns up after the check, also written in capitals (on a disk that doesn't tell them apart).
    (at, entry) = try bench([], .keepBoth)
    try write("other", at.out.appendingPathComponent("A.JPEG"))
    #expect(try at.place(entry) == ["a-2.tiff", "a-2.jpeg"])
    #expect(try at.files == new2.merging(["A.JPEG": "other"]) { $1 })

    // So does the next number.
    (at, entry) = try bench([], .keepBoth)
    try write("other", at.out.appendingPathComponent("a.tiff"))
    try write("other", at.out.appendingPathComponent("a-2.jpeg"))
    #expect(try at.place(entry) == ["a-3.tiff", "a-3.jpeg"])
    #expect(try at.files.count == 4)

    // The file to replace has changed: neither it nor the other one is replaced.
    (at, entry) = try bench(["a.tiff", "a.jpeg"], .replace)
    try write("edited meanwhile", at.out.appendingPathComponent("a.jpeg"))
    #expect(try at.place(entry) == ["a-2.tiff", "a-2.jpeg"])
    #expect(try at.files == new2.merging(["a.tiff": "old a.tiff", "a.jpeg": "edited meanwhile"]) { $1 })

    // It has gone: the name is free.
    (at, entry) = try bench(["a.tiff", "a.jpeg"], .replace)
    try FileManager.default.removeItem(at: at.out.appendingPathComponent("a.jpeg"))
    #expect(try at.place(entry) == ["a.tiff", "a.jpeg"])
    #expect(try at.files == new)

    // The second file can't be moved: the first is taken back, whether it was new or had replaced one.
    for existing in [[], ["a.tiff"], ["a.jpeg"], ["a.tiff", "a.jpeg"]] {
        (at, entry) = try bench(existing, .replace)
        let before = try at.files
        let finished = try at.finished(entry)
        try FileManager.default.removeItem(at: finished[1])
        #expect(throws: POSIXError(.ENOENT)) { try ExportFiles.place(finished, for: entry) }
        #expect(try at.files == before, "\(existing)")
    }
}

@Suite struct ExportFilesOnDiskTests {
    @Test func placing() throws {
        try withTempDir { try checkPlacing(in: $0) }
    }

    /// ExFAT, as on most external disks, can neither exchange two files nor rename without replacing.
    @Test func placingOnExFAT() throws {
        try withDisk("ExFAT", megabytes: 10) { try checkPlacing(in: $0) }
    }

    @Test func aLockedFileIsLeftAlone() throws {
        try withTempDir { dir in
            let bench = try Bench(in: dir)
            let entry = try bench.entry(existing: ["a.tiff", "a.jpeg"], .replace)
            let locked = bench.out.appendingPathComponent("a.jpeg")
            #expect(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
            defer { chflags(locked.path, 0) }
            #expect(throws: POSIXError(.EPERM)) { try bench.place(entry) }
            #expect(try bench.files == ["a.tiff": "old a.tiff", "a.jpeg": "old a.jpeg"])
        }
    }

    @Test func aMissingFolderIsReported() throws {
        try withTempDir { dir in
            let bench = try Bench(in: dir)
            let entry = try bench.entry(existing: [], .keepBoth)
            let finished = try bench.finished(entry)
            try FileManager.default.removeItem(at: bench.out)
            #expect(throws: POSIXError(.ENOENT)) { try ExportFiles.place(finished, for: entry) }
            #expect(ExportFiles.obstacle(in: bench.out, needing: 0) == .gone(bench.out))
            #expect(try ExportFiles.names(in: bench.out).isEmpty)
            #expect(ExportFiles.freeSpace(at: bench.out) == nil)
        }
    }

    @Test func obstacles() throws {
        try withTempDir { dir in
            #expect(ExportFiles.obstacle(in: dir, needing: 1000) == nil)
            #expect(try #require(ExportFiles.freeSpace(at: dir)) > 0)
            #expect(ExportFiles.obstacle(in: dir, needing: .max) == .full(dir))

            // The disk is full, however deep the reason is; any other error is only that file's.
            let deep = NSError(domain: "a", code: 1, userInfo: [NSUnderlyingErrorKey: NSError(domain: "b", code: 2, userInfo: [
                NSUnderlyingErrorKey: POSIXError(.ENOSPC) as NSError,
            ])])
            for error in [deep, POSIXError(.EDQUOT), CocoaError(.fileWriteOutOfSpace)] as [Error] {
                #expect(ExportFiles.obstacle(in: dir, needing: 0, after: error) == .full(dir))
            }
            #expect(ExportFiles.obstacle(in: dir, needing: 0, after: POSIXError(.EIO)) == nil)

            let file = dir.appendingPathComponent("file")
            try write("a", file)
            #expect(ExportFiles.obstacle(in: file, needing: 0) == .gone(file))
            #expect(throws: (any Error).self) { try ExportFiles.names(in: file) }
            #expect(chmod(dir.path, 0o500) == 0)
            defer { chmod(dir.path, 0o700) }
            #expect(ExportFiles.obstacle(in: dir, needing: 0) == .notWritable(dir))
        }
    }

    /// ImageIO says it succeeded when up to a megabyte is missing at the end of a PNG or JPEG.
    @Test(arguments: ["ExFAT", "APFS"]) func aFullDiskIsNoticed(fileSystem: String) throws {
        let image = noise(1000, 800)
        try withDisk(fileSystem, megabytes: 40) { disk in
            func free() -> Int64 {
                var info = statfs()
                statfs(disk.path, &info)
                return Int64(info.f_bavail) * Int64(info.f_bsize)
            }
            for format in ExportFormat.allCases {
                var settings = ExportSettings(format: format)
                settings.quality = 100
                let url = disk.appendingPathComponent("a.\(format.fileExtension)")
                try ImageExporter.export(image, to: url, settings: settings, details: nil)
                let whole = try Data(contentsOf: url)
                try FileManager.default.removeItem(at: url)

                // Takes away space until the file no longer fits by a little.
                let filler = disk.appendingPathComponent("filler-\(format)")
                let descriptor = open(filler.path, O_CREAT | O_WRONLY, 0o644)
                let chunk = Data(repeating: 1, count: 65_536)
                while free() > whole.count - 20_000, chunk.withUnsafeBytes({ Darwin.write(descriptor, $0.baseAddress!, $0.count) }) > 0 {
                    fsync(descriptor)
                }
                close(descriptor)

                let error = #expect(throws: (any Error).self, "\(format)") {
                    try ImageExporter.export(image, to: url, settings: settings, details: nil)
                }
                #expect(!FileManager.default.fileExists(atPath: url.path), "\(format)")
                #expect(ExportFiles.obstacle(in: disk, needing: 0, after: error) == .full(disk), "\(format)")
                for name in try ExportFiles.names(in: disk) where name.contains("filler") || name.contains(".tiff") {
                    try FileManager.default.removeItem(at: disk.appendingPathComponent(name))
                }
            }
        }
    }
}

@Suite struct AddonCopyTests {
    @Test func aCopyDoesNotFollowReloads() throws {
        try withTempDir { root in
            let library = AddonLibrary(userAddonsRoot: root)
            var stock = try library.stock(id: library.availableStockIDs[0])
            stock.id = "mine"
            let file = root.appendingPathComponent("Stocks/mine.latentstock")
            try library.ensureDirectoriesExist()
            try JSONEncoder().encode(stock).write(to: file)
            library.reload()

            let copy = library.copy()
            let revision = library.revision
            #expect(copy.revision == revision)
            #expect(copy.availableStockIDs == library.availableStockIDs)
            #expect(copy.availablePrintPaperIDs == library.availablePrintPaperIDs)

            try library.removeUserAddon(at: file)
            #expect(library.revision != revision)
            #expect(library.loadedStock(id: "mine") == nil)
            #expect(copy.revision == revision)
            #expect(try copy.stock(id: "mine").id == "mine")
        }
    }
}

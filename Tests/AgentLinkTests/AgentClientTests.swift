@testable import AgentLink
import Foundation
import Testing

@Suite struct AgentClientTests {
    @Test func anAnswerWithABigPictureAndOneConnection() throws {
        let folder = try ShortFolder()
        let url = AgentSocket.url(in: folder.url)
        let jpeg = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0) })
        let app = try FakeApp(at: url) { request, socket in
            FakeApp.answer(AgentAnswer("answer \(request.id)", jpeg: jpeg), to: request, on: socket)
            return true
        }
        let client = AgentClient(url: url)
        #expect(client.call(.getPreviews, ["ids": ["ABCD1234"]]) == AgentAnswer("answer 1", jpeg: jpeg))
        #expect(client.call(.listFilms, [:]).text == "answer 2")
        #expect(app.requests.all.map(\.tool) == ["get_previews", "list_films"])
        #expect(app.requests.all[0].arguments == ["ids": ["ABCD1234"]])
        #expect(app.connections.all.count == 1)
    }

    @Test func latentNotRunning() throws {
        let folder = try ShortFolder()
        let url = AgentSocket.url(in: folder.url)
        let client = AgentClient(url: url)
        #expect(client.call(.startSession, [:]) == AgentAnswer(AgentClient.notRunning, isError: true))
        // A socket file left behind, which refuses.
        do {
            let socket = socket(AF_UNIX, SOCK_STREAM, 0)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(url.path.utf8)) }
            _ = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            close(socket)
        }
        #expect(client.call(.startSession, [:]) == AgentAnswer(AgentClient.notRunning, isError: true))
    }

    @Test func aConnectionClosedWhileIdleIsOpenedAgain() throws {
        let folder = try ShortFolder()
        let url = AgentSocket.url(in: folder.url)
        let closed = DispatchSemaphore(value: 0)
        let app = try FakeApp(at: url) { request, socket in
            FakeApp.answer(AgentAnswer("ok"), to: request, on: socket)
            shutdown(socket, SHUT_RDWR)
            closed.signal()
            return false
        }
        let client = AgentClient(url: url)
        #expect(client.call(.startSession, [:]).text == "ok")
        closed.wait()
        #expect(client.call(.listPhotos, [:]) == AgentAnswer("ok"))
        #expect(app.connections.all.count == 2)
        #expect(app.requests.all.map(\.tool) == ["start_session", "list_photos"])
    }

    @Test func closedBeforeTheAnswerIsNotSentAgain() throws {
        let folder = try ShortFolder()
        let url = AgentSocket.url(in: folder.url)
        let app = try FakeApp(at: url) { _, _ in false }
        #expect(AgentClient(url: url).call(.setMarks, [:]) == AgentAnswer(AgentClient.closed, isError: true))
        #expect(app.requests.all.count == 1)
        #expect(app.connections.all.count == 1)
    }

    @Test func noAnswerInTime() throws {
        let folder = try ShortFolder()
        let url = AgentSocket.url(in: folder.url)
        let app = try FakeApp(at: url) { _, _ in true }
        let answer = AgentClient(url: url, timeout: 0.2).call(.listFilms, [:])
        #expect(answer.isError && answer.text.hasPrefix("Latent didn’t answer within"))
        #expect(app.requests.all.count == 1)
    }

    @Test func aPathTooLongForASocket() {
        let url = URL(fileURLWithPath: "/tmp/" + String(repeating: "a", count: 100) + "/agent.sock")
        let answer = AgentClient(url: url).call(.startSession, [:])
        #expect(answer.isError)
        #expect(answer.text.contains("too long") && answer.text.contains("at most 103") && answer.text.contains("LATENT_CATALOG_DIR"))
    }
}

private final class BundleToken {}

/// Next to the test bundle, so a copy of the package tests its own build.
private let tool = Bundle(for: BundleToken.self).bundleURL.deletingLastPathComponent().appendingPathComponent("latent-mcp")

@Suite struct LatentMCPProcessTests {
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: tool.path)))
    func onlyMessagesOnStdoutAndItEndsWithStdin() throws {
        let folder = try ShortFolder()
        let app = try FakeApp(at: AgentSocket.url(in: folder.url)) { request, socket in
            FakeApp.answer(AgentAnswer("from the app", jpeg: Data(count: 200_000)), to: request, on: socket)
            return true
        }
        let process = Process(), input = Pipe(), output = folder.url.appendingPathComponent("out")
        try Data().write(to: output)
        process.executableURL = tool
        process.environment = ProcessInfo.processInfo.environment.merging(["LATENT_CATALOG_DIR": folder.url.path]) { $1 }
        process.standardInput = input
        process.standardOutput = try FileHandle(forWritingTo: output)
        process.standardError = FileHandle.nullDevice
        try process.run()
        let lines = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            "not JSON",
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_previews","arguments":{}}}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#
        ]
        // The last line without its newline.
        try input.fileHandleForWriting.write(contentsOf: Data((lines.joined(separator: "\n")).utf8))
        try input.fileHandleForWriting.close()
        let deadline = Date(timeIntervalSinceNow: 30)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        #expect(!process.isRunning)
        process.terminate()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)

        let written = try String(contentsOf: output, encoding: .utf8)
        #expect(written.hasSuffix("\n"))
        let messages = try written.split(separator: "\n").map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        #expect(messages.count == 4)
        #expect(messages.allSatisfy { $0["jsonrpc"] == "2.0" })
        let call = messages.first { $0["id"] == 2 }
        #expect(call?["result"]?["content"]?.items.count == 2)
        #expect(app.requests.all.map(\.tool) == ["get_previews"])
    }
}

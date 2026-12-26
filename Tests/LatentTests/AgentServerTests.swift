import AgentLink
import Foundation
import os
import Testing
@testable import Latent

/// One connection to the socket, as `latent-mcp` makes it. Reads off the main actor.
private final class Client: Sendable {
    private let fd: Int32
    private let buffer = OSAllocatedUnfairLock(initialState: Data())

    /// Fails if nobody is listening.
    init(_ url: URL) throws {
        fd = try Client.socket(at: url) { connect($0, $1, $2) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // Only to end a hang.
        var limit = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit { close(fd) }

    static func socket(at url: URL, _ use: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: url.path.utf8) }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { use(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return fd
    }

    /// Ends the connection, as a client that dies does.
    func leave() { shutdown(fd, SHUT_RDWR) }

    @discardableResult func send(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = write(fd, bytes.baseAddress! + sent, bytes.count - sent)
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
    }

    func send(_ id: Int, _ tool: String, _ arguments: [String: JSONValue] = [:]) throws {
        send(try JSONEncoder().encode(AgentRequest(id: id, tool: tool, arguments: arguments)) + [0x0A])
    }

    /// The next answer; nil once the connection has ended. Blocks.
    func next() -> AgentReply? {
        var chunk = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let line: Data? = buffer.withLock {
                guard let end = $0.firstIndex(of: 0x0A) else { return nil }
                let line = Data($0[..<end])
                $0 = Data($0[(end + 1)...])
                return line
            }
            if let line { return try? JSONDecoder().decode(AgentReply.self, from: line) }
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { return nil }
            let part = Data(chunk[..<count])
            buffer.withLock { $0.append(part) }
        }
    }

    func reply() async -> AgentReply? {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: self.next()) }
        }
    }

    func ask(_ id: Int, _ tool: String, _ arguments: [String: JSONValue] = [:]) async throws -> AgentAnswer {
        try send(id, tool, arguments)
        let reply = try #require(await reply())
        #expect(reply.id == id)
        return reply.answer
    }
}

/// A test app that serves from a folder with a short path: the tests' own is too long for a socket.
@MainActor private final class Served {
    let fixture: AgentFixture
    let folder = URL(fileURLWithPath: "/tmp/lat-\(UUID().uuidString.prefix(8))", isDirectory: true)
    var url: URL { AgentSocket.url(in: folder) }
    var agent: AgentAccess { fixture.agent }

    init(photos: Int = 1) async throws {
        fixture = try await AgentFixture(photos: photos)
    }

    func serve() { agent.serve(in: folder) }

    func end() {
        agent.server?.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    func oneStar() -> [String: JSONValue] { ["photos": [["id": .string(fixture.id(0)), "stars": 1]]] }
}

@Suite @MainActor struct AgentServerTests {
    @Test func aSessionOverTheSocket() async throws {
        let s = try await Served()
        defer { s.end() }
        s.serve()
        #expect(s.agent.serverProblem == nil)
        var info = stat()
        #expect(lstat(s.url.path, &info) == 0 && info.st_mode & 0o777 == 0o600 && info.st_mode & S_IFMT == S_IFSOCK)
        let client = try Client(s.url)
        #expect(try await client.ask(1, "start_session").isError == false)
        #expect(s.fixture.model.isLocked)
        // Sent in one go, answered in order.
        try client.send(2, "set_marks", s.oneStar())
        try client.send(3, "no_such_tool")
        try client.send(4, "finish_session")
        for id in 2...4 {
            let reply = try #require(await client.reply())
            #expect(reply.id == id && reply.answer.isError == (id == 3), "\(reply.answer.text)")
        }
        #expect(s.fixture.frame(0).rating == 1 && !s.fixture.model.isLocked)
    }

    @Test func theSocketIsThereOnlyWhileAgentsAreAllowed() async throws {
        let s = try await Served()
        defer { s.end() }
        s.agent.isAllowed = false
        s.serve()
        #expect(!s.exists)
        s.agent.isAllowed = true
        #expect(s.exists)
        let client = try Client(s.url)
        #expect(try await client.ask(1, "start_session").isError == false)
        let gate = s.fixture.holdCalls()
        try client.send(2, "set_marks", s.oneStar())
        try await s.fixture.app.wait("the call") { gate.isWaiting }
        s.agent.isAllowed = false
        #expect(!s.exists && !s.fixture.model.isLocked)
        // The call that was running is still answered, then the connection ends.
        let reply = await client.reply()
        #expect(reply?.id == 2 && reply?.answer.isError == true)
        #expect(await client.reply() == nil)
        gate.open()
        s.agent.isAllowed = true
        #expect(s.exists)
        _ = try Client(s.url)
    }

    @Test func oneAgentAtATime() async throws {
        let s = try await Served()
        defer { s.end() }
        s.serve()
        let first = try Client(s.url), second = try Client(s.url)
        #expect(try await first.ask(1, "start_session").isError == false)
        let refused = try await second.ask(1, "start_session")
        #expect(refused.isError && refused.text.contains("Another agent"))
        #expect(try await second.ask(2, "set_marks", s.oneStar()).isError)
        #expect(try await first.ask(2, "set_marks", s.oneStar()).isError == false)
        first.leave()
        try await s.fixture.app.wait("the session to end") { !s.fixture.model.isLocked }
        s.fixture.library.setAgentMayEdit(true, for: [s.fixture.ids[0]])
        #expect(try await second.ask(3, "start_session").isError == false)
    }

    @Test func aClientThatDiesDuringACallUnlocksAtOnce() async throws {
        let s = try await Served()
        defer { s.end() }
        s.serve()
        let client = try Client(s.url)
        #expect(try await client.ask(1, "start_session").isError == false)
        let gate = s.fixture.holdCalls()
        try client.send(2, "set_marks", s.oneStar())
        try client.send(3, "set_marks", s.oneStar())
        try await s.fixture.app.wait("the call") { gate.isWaiting }
        client.leave()
        // The gate is still shut.
        try await s.fixture.app.wait("the session to end", seconds: 20) { !s.fixture.model.isLocked }
        gate.open()
        try await Task.sleep(for: .milliseconds(100))
        #expect(s.fixture.frame(0).rating == 0)
    }

    @Test func aStaleSocketFileIsReplaced() async throws {
        let s = try await Served()
        defer { s.end() }
        try FileManager.default.createDirectory(at: s.folder, withIntermediateDirectories: true)
        // Bound and closed: the file stays and nobody answers.
        close(try Client.socket(at: s.url) { bind($0, $1, $2) })
        try #require(s.exists)
        s.serve()
        #expect(s.agent.serverProblem == nil)
        _ = try Client(s.url)
    }

    @Test func anotherCopysSocketIsLeftAlone() async throws {
        let s = try await Served()
        defer { s.end() }
        try FileManager.default.createDirectory(at: s.folder, withIntermediateDirectories: true)
        let other = try Client.socket(at: s.url) { bind($0, $1, $2) }
        defer { close(other) }
        try #require(listen(other, 4) == 0)
        s.serve()
        #expect(s.agent.serverProblem?.contains("Another copy") == true)
        s.agent.isAllowed = false
        #expect(s.agent.serverProblem == nil)
        _ = try Client(s.url)
    }

    @Test func aFileInTheWayIsKeptAndReported() async throws {
        let s = try await Served()
        defer { s.end() }
        try FileManager.default.createDirectory(at: s.folder, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: s.url)
        s.serve()
        #expect(s.agent.serverProblem?.contains("agent.sock") == true, "\(s.agent.serverProblem ?? "nil")")
        s.agent.isAllowed = false
        #expect(try Data(contentsOf: s.url) == Data("mine".utf8))
    }

    @Test func aPathTooLongForASocketIsReported() async throws {
        let s = try await Served()
        defer { s.end() }
        s.agent.serve(in: s.folder.appendingPathComponent(String(repeating: "a", count: 100), isDirectory: true))
        #expect(s.agent.serverProblem?.contains("too long") == true)
    }

    @Test func linesThatAreNoRequestsEndTheConnection() async throws {
        let s = try await Served()
        defer { s.end() }
        s.serve()
        let garbled = try Client(s.url)
        #expect(try await garbled.ask(1, "start_session").isError == false)
        garbled.send(Data("hello\n".utf8))
        let reply = await garbled.reply()
        #expect(reply?.id == 0 && reply?.answer.isError == true)
        #expect(await garbled.reply() == nil)
        try await s.fixture.app.wait("the session to end") { !s.fixture.model.isLocked }

        let endless = try Client(s.url)
        let line = Data(repeating: UInt8(ascii: "a"), count: 5 << 20)
        Thread.detachNewThread { endless.send(line) }
        #expect(await endless.reply() == nil)
    }

    @Test func connectionsAreCounted() async throws {
        let s = try await Served()
        defer { s.end() }
        s.serve()
        var clients: [Client] = []
        for i in 1...8 {
            let client = try Client(s.url)
            _ = try await client.ask(i, "list_films")
            clients.append(client)
        }
        let ninth = try Client(s.url)
        let reply = await ninth.reply()
        #expect(reply?.id == 0 && reply?.answer.isError == true)
        #expect(await ninth.reply() == nil)
    }

    @Test func aClientThatDoesNotReadStopsNobodyElse() async throws {
        let s = try await Served()
        defer { s.end() }
        s.serve()
        let deaf = try Client(s.url)
        // The answer names the tool, so it is as large.
        let name = String(repeating: "x", count: 3 << 20)
        Thread.detachNewThread {
            for i in 1...3 { try? deaf.send(i, name) }
        }
        try await Task.sleep(for: .milliseconds(300))
        let other = try Client(s.url)
        #expect(try await other.ask(1, "start_session").isError == false)
        // It goes away with answers on their way to it: no SIGPIPE.
        deaf.leave()
        #expect(try await other.ask(2, "finish_session").isError == false)
    }

    @Test func aCallThatCannotStartIsAnsweredAndNeverMade() async throws {
        let s = try await Served()
        defer { s.end() }
        s.agent.server = AgentServer(agent: s.agent, directory: s.folder, startLimit: .milliseconds(200))
        let client = try Client(s.url)
        let answered = DispatchSemaphore(value: 0)
        let answer = OSAllocatedUnfairLock<AgentReply?>(initialState: nil)
        try client.send(1, "start_session")
        Thread.detachNewThread {
            let reply = client.next()
            answer.withLock { $0 = reply }
            answered.signal()
        }
        // The main actor is held here, as by a dialog.
        #expect(Self.block(until: answered) == .success)
        #expect(answer.withLock { $0?.answer.text.contains("dialog") } == true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!s.fixture.model.isLocked)
    }

    private nonisolated static func block(until semaphore: DispatchSemaphore) -> DispatchTimeoutResult {
        semaphore.wait(timeout: .now() + 30)
    }
}

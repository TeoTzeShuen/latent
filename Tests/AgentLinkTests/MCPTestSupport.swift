@testable import AgentLink
import Foundation
import Synchronization

/// Lines or values from any thread.
final class Box<Value: Sendable>: Sendable {
    private let values = Mutex<[Value]>([])
    var all: [Value] { values.withLock { $0 } }
    func add(_ value: Value) { values.withLock { $0.append(value) } }
}

/// A server whose tools answer what `call` says, with what it sent.
struct TestServer {
    let server: MCPServer
    let sent: Box<String>
    let called: Box<String>

    init(_ call: @escaping @Sendable (AgentTool, [String: JSONValue]) -> AgentAnswer = { tool, _ in AgentAnswer("did \(tool.rawValue)") }) {
        let sent = Box<String>(), called = Box<String>()
        self.sent = sent
        self.called = called
        server = MCPServer(call: { called.add($0.rawValue); return call($0, $1) }, send: { sent.add($0) })
    }

    /// The answers to these lines, after all calls have finished.
    @discardableResult func send(_ lines: String...) throws -> [JSONValue] {
        let before = sent.all.count
        for line in lines { server.receive(line) }
        server.drain(timeout: 10)
        return try sent.all.dropFirst(before).map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    }

    func one(_ line: String) throws -> JSONValue {
        let answers = try send(line)
        guard answers.count == 1 else { throw TestFailure("\(answers.count) answers to \(line)") }
        return answers[0]
    }
}

struct TestFailure: Error {
    let text: String
    init(_ text: String) { self.text = text }
}

extension JSONValue {
    subscript(_ key: String) -> JSONValue? {
        if case let .object(fields) = self { fields[key] } else { nil }
    }
    var items: [JSONValue] { if case let .array(items) = self { items } else { [] } }
    var text: String? { if case let .string(text) = self { text } else { nil } }
}

/// A folder with a short path: a socket's path has little room.
struct ShortFolder: ~Copyable {
    let url = URL(fileURLWithPath: "/tmp/lm-\(UUID().uuidString.prefix(8))", isDirectory: true)
    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
}

/// Stands in for the app: a socket that takes one connection after another and does with each what `serve` says.
final class FakeApp: Sendable {
    private let listener: Int32
    let requests = Box<AgentRequest>()
    let connections = Box<Int32>()

    /// `serve` gets each request and the connection to answer on; it returns false to close the connection.
    init(at url: URL, serve: @escaping @Sendable (AgentRequest, Int32) -> Bool) throws {
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        self.listener = listener
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(url.path.utf8)) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(listener, 4) == 0 else { throw TestFailure("can’t listen at \(url.path)") }
        let requests = requests, connections = connections
        Thread.detachNewThread {
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 { return }
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                connections.add(client)
                var line = Data()
                var byte: UInt8 = 0
                while recv(client, &byte, 1, 0) == 1 {
                    if byte != 0x0A { line.append(byte); continue }
                    guard let request = try? JSONDecoder().decode(AgentRequest.self, from: line) else { break }
                    line = Data()
                    requests.add(request)
                    if !serve(request, client) { break }
                }
                close(client)
            }
        }
    }

    deinit { close(listener) }

    static func answer(_ answer: AgentAnswer, to request: AgentRequest, on socket: Int32) {
        var line = (try? JSONEncoder().encode(AgentReply(id: request.id, answer: answer))) ?? Data()
        line.append(0x0A)
        line.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = send(socket, bytes.baseAddress! + sent, bytes.count - sent, 0)
                if count <= 0 { return }
                sent += count
            }
        }
    }
}

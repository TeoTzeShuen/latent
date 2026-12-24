import Foundation
import Synchronization

/// `latent-mcp`'s end of the socket to the app. Connects at the first call and keeps the connection, which is the agent's session to
/// the app. A request that was sent is never sent again: it may already have changed photos.
public final class AgentClient: Sendable {
    static let notRunning = "Latent isn’t running, or it doesn’t allow agents. Ask the user to open Latent and turn on “Allow agents to use Latent” in its Settings."
    static let closed = "Latent closed the connection before it answered. It may have quit. Check with list_photos what was done."
    /// What `sockaddr_un.sun_path` holds, without its closing zero.
    static let longestPath = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1

    private struct Connection {
        var socket: Int32 = -1
        var requests = 0

        mutating func close() {
            if socket >= 0 { Darwin.close(socket) }
            socket = -1
        }
    }

    private struct Failure: Error { let text: String }

    private let url: URL
    private let timeout: TimeInterval
    private let connection = Mutex(Connection())

    public init(url: URL, timeout: TimeInterval = 60) {
        self.url = url
        self.timeout = timeout
    }

    deinit { connection.withLock { $0.close() } }

    /// One tool call, answered by the app. Blocks; what goes wrong is an answer too.
    public func call(_ tool: AgentTool, _ arguments: [String: JSONValue]) -> AgentAnswer {
        connection.withLock { connection in
            do {
                if connection.socket >= 0, Self.wasClosed(connection.socket) { connection.close() }
                if connection.socket < 0 { connection.socket = try connect() }
                connection.requests += 1
                return try exchange(AgentRequest(id: connection.requests, tool: tool.rawValue, arguments: arguments), over: connection.socket)
            } catch {
                connection.close()
                return AgentAnswer((error as? Failure)?.text ?? error.localizedDescription, isError: true)
            }
        }
    }

    /// Between calls the app sends nothing, so anything to read means it has gone.
    private static func wasClosed(_ socket: Int32) -> Bool {
        var poll = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
        return Darwin.poll(&poll, 1, 0) != 0
    }

    private func connect() throws -> Int32 {
        let path = Array(url.path.utf8)
        guard path.count <= Self.longestPath else {
            throw Failure(text: "The path of Latent’s socket is too long for macOS (\(path.count) bytes, at most \(Self.longestPath)): \(url.path). Use a shorter LATENT_CATALOG_DIR.")
        }
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { throw Failure(text: "No socket: \(String(cString: strerror(errno))).") }
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // For an app that doesn't read what it is sent.
        var limit = timeval(tv_sec: Int(max(timeout, 1)), tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if status != 0 {
            let code = errno
            Darwin.close(socket)
            throw Failure(text: code == ENOENT || code == ECONNREFUSED ? Self.notRunning : "Can’t connect to Latent: \(String(cString: strerror(code))).")
        }
        return socket
    }

    private func exchange(_ request: AgentRequest, over socket: Int32) throws -> AgentAnswer {
        var line = try JSONEncoder().encode(request)
        line.append(0x0A)
        try line.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.send(socket, bytes.baseAddress! + sent, bytes.count - sent, 0)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Failure(text: Self.closed) }
                sent += count
            }
        }

        let deadline = Date(timeIntervalSinceNow: timeout)
        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            var poll = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
            let left = deadline.timeIntervalSinceNow
            let ready = left > 0 ? Darwin.poll(&poll, 1, Int32((left * 1000).rounded(.up))) : 0
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else {
                throw Failure(text: "Latent didn’t answer within \(Int(timeout.rounded(.up))) seconds. Check with list_photos what was done.")
            }
            let count = recv(socket, &chunk, chunk.count, 0)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw Failure(text: Self.closed) }
            // Only the new part can hold the end of the line: an image is megabytes.
            let end = chunk[..<count].firstIndex(of: 0x0A)
            received.append(contentsOf: chunk[..<(end ?? count)])
            guard end != nil else { continue }
            guard let reply = try? JSONDecoder().decode(AgentReply.self, from: received), reply.id == request.id else {
                throw Failure(text: "Latent’s answer couldn’t be read. Latent and latent-mcp may be of different versions.")
            }
            return reply.answer
        }
    }
}

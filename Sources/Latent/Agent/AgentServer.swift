import AgentLink
import AppKit
import Foundation
import os

// The socket `latent-mcp` comes in through: lines of JSON, an `AgentRequest` in and an `AgentReply` out, in order per connection. A
// connection is one agent. Nothing here waits on the main thread, so a call gets an answer even while the app can't take it.

extension AgentAccess {
    /// Serves agents from a socket in `directory` while they are allowed. Calling it again does nothing.
    func serve(in directory: URL) {
        guard server == nil else { return }
        server = AgentServer(agent: self, directory: directory)
    }
}

/// Opens and closes the socket as the setting says.
@MainActor final class AgentServer {
    private unowned let agent: AgentAccess
    private let url: URL
    private let startLimit: Duration
    private var listener: AgentListener?
    private var quitObserver: (any NSObjectProtocol)?

    /// A call that hasn't started within `startLimit` isn't carried out: the main actor is busy, most likely with a dialog.
    init(agent: AgentAccess, directory: URL, startLimit: Duration = .seconds(10)) {
        self.agent = agent
        url = AgentSocket.url(in: directory)
        self.startLimit = startLimit
        agent.onAllowedChange = { [weak self] _ in self?.update() }
        quitObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        update()
    }

    private func update() {
        guard agent.isAllowed else { return stop() }
        guard listener == nil else { return }
        do {
            listener = try AgentListener(url: url, agent: agent, startLimit: startLimit)
            agent.serverProblem = nil
        } catch {
            agent.serverProblem = (error as? AgentProblem)?.text ?? error.localizedDescription
        }
    }

    /// Removes the socket and lets the connections finish what they are answering.
    func stop() {
        listener?.stop()
        listener = nil
        agent.serverProblem = nil
    }
}

/// One open socket. Owns its descriptor through the dispatch source, whose cancel handler closes it.
private final class AgentListener: Sendable {
    /// Connections at once. One has the session; the others are told to wait.
    private static let connectionLimit = 8

    private let path: String
    /// The file this one made, so that it never removes another's.
    private let file: (device: dev_t, inode: ino_t)
    private let source: any DispatchSourceRead
    private let connections = OSAllocatedUnfairLock(initialState: [UUID: AgentConnection]())

    init(url: URL, agent: AgentAccess, startLimit: Duration) throws {
        path = url.path
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = try Self.listen(at: path)
        var info = stat()
        lstat(path, &info)
        file = (info.st_dev, info.st_ino)

        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "Latent.agent.listen"))
        // Weak all the way down: a connection mustn't keep the agent access alive after the model it belongs to.
        source.setEventHandler { [weak self, weak agent] in
            if let agent { self?.accept(on: fd, agent: agent, startLimit: startLimit) }
        }
        source.setCancelHandler { close(fd) }
        source.activate()
    }

    func stop() {
        var info = stat()
        if lstat(path, &info) == 0, info.st_dev == file.device, info.st_ino == file.inode { unlink(path) }
        source.cancel()
        // No more requests; an answer that is on its way still goes out.
        for connection in connections.withLock({ Array($0.values) }) { connection.stopReading() }
    }

    private static func listen(at path: String) throws -> Int32 {
        // Writing to a client that has gone is an error to handle, not the end of the app. (SO_NOSIGPIPE can't be set once it has gone.)
        signal(SIGPIPE, SIG_IGN)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let room = MemoryLayout.size(ofValue: address.sun_path) - 1
        guard path.utf8.count <= room else {
            throw AgentProblem("Agents can’t connect: the path of the catalog folder is too long for a socket (\(path.utf8.count) bytes, at most \(room)).")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        func call(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
        }
        func failure() -> AgentProblem { AgentProblem("Agents can’t connect: \(String(cString: strerror(errno))).") }
        func newSocket() throws -> Int32 {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw failure() }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            return fd
        }

        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK else {
                throw AgentProblem("Agents can’t connect: there is a file named “\((path as NSString).lastPathComponent)” in the catalog folder that isn’t Latent’s. Move it away.")
            }
            let probe = try newSocket()
            defer { close(probe) }
            if call({ connect(probe, $0, $1) }) == 0 {
                throw AgentProblem("Another copy of Latent is serving agents from this catalog folder.")
            }
            // Refused: left behind by a copy that is gone.
            guard errno == ECONNREFUSED || errno == ENOENT else { throw failure() }
            unlink(path)
        }

        let fd = try newSocket()
        do {
            guard call({ Darwin.bind(fd, $0, $1) }) == 0 else { throw failure() }
            // Nobody can connect before `listen`, so it is never open to others.
            guard chmod(path, 0o600) == 0, Darwin.listen(fd, 16) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
                let problem = failure()
                unlink(path)
                throw problem
            }
        } catch {
            close(fd)
            throw error
        }
        return fd
    }

    private func accept(on listening: Int32, agent: AgentAccess, startLimit: Duration) {
        let fd = Darwin.accept(listening, nil, nil)
        guard fd >= 0 else { return }
        let connection = AgentConnection(fd: fd)
        let added = connections.withLock {
            guard $0.count < Self.connectionLimit else { return false }
            $0[connection.id] = connection
            return true
        }
        guard added else {
            connection.send(AgentReply(id: 0, answer: AgentAnswer("Too many programs are connected to Latent.", isError: true)))
            return connection.close()
        }
        connection.run(agent: agent, startLimit: startLimit) { [connections] id in connections.withLock { $0[id] = nil } }
    }
}

/// One client. The descriptor is closed in `deinit`, when nothing can use it any more; before that it is only shut down.
private final class AgentConnection: Sendable {
    /// A line longer than this ends the connection.
    private static let lineLimit = 4 << 20
    /// A client that takes nothing for this long is dropped.
    private static let writeLimit = 10

    let id = UUID()
    private let fd: Int32
    private let writing = DispatchQueue(label: "Latent.agent.write")
    /// Nothing more is wanted: requests that haven't started are dropped.
    private let ended = OSAllocatedUnfairLock(initialState: false)

    init(fd: Int32) {
        self.fd = fd
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        // The listening socket's "don't block" is inherited; reading and writing here are meant to wait.
        _ = fcntl(fd, F_SETFL, 0)
        var limit = timeval(tv_sec: Self.writeLimit, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit { Darwin.close(fd) }

    func stopReading() { shutdown(fd, SHUT_RD) }

    /// Ends the connection once what was sent before has gone out.
    func close() {
        writing.async { [self] in _ = shutdown(fd, SHUT_RDWR) }
    }

    func send(_ reply: AgentReply) {
        guard var line = try? JSONEncoder().encode(reply) else { return close() }
        line.append(0x0A)
        writing.async { [self, line] in
            line.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let count = write(fd, bytes.baseAddress! + sent, bytes.count - sent)
                    if count > 0 { sent += count; continue }
                    if count < 0, errno == EINTR { continue }
                    // Gone, or not reading: this also ends the reading, and with it the session.
                    shutdown(fd, SHUT_RDWR)
                    return
                }
            }
        }
    }

    /// Reads on a thread of its own, also while a call runs, so that a client that goes away is noticed at once.
    func run(agent: AgentAccess, startLimit: Duration, done: @escaping @Sendable (UUID) -> Void) {
        let (requests, queue) = AsyncStream.makeStream(of: AgentRequest.self)
        Thread.detachNewThread { [self, weak agent] in
            read(into: queue)
            ended.withLock { $0 = true }
            queue.finish()
            Task { @MainActor [weak agent] in agent?.clientLeft(id) }
        }
        Task.detached { [self, weak agent] in
            for await request in requests {
                send(AgentReply(id: request.id, answer: await answer(request, agent: agent, startLimit: startLimit)))
            }
            close()
            done(id)
        }
    }

    private func read(into queue: AsyncStream<AgentRequest>.Continuation) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            var rest = chunk[..<count]
            while let end = rest.firstIndex(of: 0x0A) {
                buffer.append(contentsOf: rest[..<end])
                rest = rest[(end + 1)...]
                guard buffer.count <= Self.lineLimit else { return close() }
                guard let request = try? JSONDecoder().decode(AgentRequest.self, from: buffer) else {
                    send(AgentReply(id: 0, answer: AgentAnswer("That line isn’t a request.", isError: true)))
                    return close()
                }
                queue.yield(request)
                buffer.removeAll()
            }
            buffer.append(contentsOf: rest)
            guard buffer.count <= Self.lineLimit else { return close() }
        }
    }

    private static let unresponsive = AgentAnswer(
        "Latent isn’t answering, probably because a dialog is open. Ask the user to look at Latent, then try again.", isError: true
    )
    private static let gone = AgentAnswer("The connection has ended.", isError: true)

    private func answer(_ request: AgentRequest, agent: AgentAccess?, startLimit: Duration) async -> AgentAnswer {
        // Whoever takes it first answers: the call once it starts, or the limit, and then the call is never made.
        let taken = OSAllocatedUnfairLock(initialState: false)
        let take: @Sendable () -> Bool = { taken.withLock { let was = $0; $0 = true; return !was } }
        return await withCheckedContinuation { continuation in
            Task { @MainActor [self, weak agent] in
                guard take() else { return }
                guard let agent, !ended.withLock({ $0 }) else { return continuation.resume(returning: Self.gone) }
                continuation.resume(returning: await agent.call(request.tool, request.arguments, from: id))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + startLimit / .seconds(1)) {
                if take() { continuation.resume(returning: Self.unresponsive) }
            }
        }
    }
}

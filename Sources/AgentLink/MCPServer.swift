import Foundation
import Synchronization

/// The server's side of the Model Context Protocol, tools only: it takes the lines a client writes and sends the lines to answer with.
/// Serves the stateless revision (2026-07-28: `server/discover`, the version in each request's `_meta`) and the ones with an
/// `initialize` handshake before it. Tool calls run one after another; everything else is answered at once, also during a call.
public final class MCPServer: Sendable {
    public static let version = "1.0.0-rc.1"
    public static let statelessVersion = "2026-07-28"
    public static let handshakeVersions = ["2025-11-25", "2025-06-18", "2025-03-26"]
    public static let supportedVersions = [statelessVersion] + handshakeVersions

    private struct State {
        /// The version agreed in `initialize`. Only 2025-03-26 has batches.
        var handshake: String?
        /// The tool calls not yet answered, by the order they came in.
        var calls: [Int: (id: RequestID, cancelled: Bool)] = [:]
        var count = 0
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "latent-mcp.calls")
    private let running = DispatchGroup()
    private let call: @Sendable (AgentTool, [String: JSONValue]) -> AgentAnswer
    private let send: @Sendable (String) -> Void

    /// `call` may block until the tool has answered. `send` gets one line without its newline, from any thread.
    public init(call: @escaping @Sendable (AgentTool, [String: JSONValue]) -> AgentAnswer, send: @escaping @Sendable (String) -> Void) {
        self.call = call
        self.send = send
    }

    /// Takes one line from the client. Never waits for a tool.
    public func receive(_ line: String) {
        if line.allSatisfy(\.isWhitespace) { return }
        let data = Data(line.utf8)
        let decoder = JSONDecoder()
        guard let value = try? decoder.decode(JSONValue.self, from: data) else {
            return write(MCPResponse.error(nil, -32700, "Parse error: the line is not JSON."))
        }
        guard case let .array(items) = value else {
            return handle(try? decoder.decode(MCPIncoming.self, from: data)) { response in
                if let response { self.write(response) }
            }
        }
        guard state.withLock({ $0.handshake }) == "2025-03-26", !items.isEmpty, let elements = try? decoder.decode([MCPElement].self, from: data) else {
            return write(MCPResponse.error(nil, -32600, "Invalid request: batches are only part of protocol version 2025-03-26."))
        }
        let batch = Batch(count: elements.count)
        for element in elements {
            handle(element.message, inBatch: true) { response in
                if let all = batch.add(response), !all.isEmpty { self.write(all) }
            }
        }
    }

    /// Waits for the calls not yet answered. False if some still are after `timeout` seconds.
    @discardableResult public func drain(timeout: TimeInterval) -> Bool { running.wait(timeout: .now() + timeout) == .success }

    /// The answers of one batch, collected until each message has had its turn.
    private final class Batch: Sendable {
        private let state: Mutex<(left: Int, responses: [MCPResponse])>
        init(count: Int) { state = Mutex((count, [])) }

        /// All answers, once the last is in.
        func add(_ response: MCPResponse?) -> [MCPResponse]? {
            state.withLock {
                if let response { $0.responses.append(response) }
                $0.left -= 1
                return $0.left == 0 ? $0.responses : nil
            }
        }
    }

    private func write(_ message: some Encodable) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Can't fail: there is nothing in a response that JSON can't say.
        send(String(decoding: (try? encoder.encode(message)) ?? Data(), as: UTF8.self))
    }

    /// Calls `reply` exactly once for each message, with nil where nothing is to be answered.
    private func handle(_ message: MCPIncoming?, inBatch: Bool = false, reply: @escaping @Sendable (MCPResponse?) -> Void) {
        let invalid = "Invalid request."
        guard let message, !message.hasBadID else { return reply(.error(nil, -32600, invalid)) }
        let id = message.id
        guard case let .string(method) = message.method else {
            return reply(message.isResponse && message.method == nil ? nil : .error(id, -32600, invalid))
        }
        guard message.jsonrpc == "2.0" else { return reply(.error(id, -32600, invalid)) }
        guard let id else {
            // A notification: never answered, whether it is known or not.
            if method == "notifications/cancelled", let cancelled = message.cancelledID { cancel(cancelled) }
            return reply(nil)
        }

        var params: [String: JSONValue] = [:]
        if case let .object(fields) = message.params { params = fields }
        else if message.params != nil { return reply(.error(id, -32602, "Invalid params: they must be an object.")) }

        // A request of the stateless revision says so itself; one without that belongs to a handshake.
        var meta: [String: JSONValue] = [:]
        if case let .object(fields) = params["_meta"] { meta = fields }
        let declared = meta["io.modelcontextprotocol/protocolVersion"]
        let stateless = method != "initialize" && (declared != nil || method == "server/discover")
        if stateless {
            guard case let .string(version) = declared, case .object = meta["io.modelcontextprotocol/clientCapabilities"] else {
                return reply(.error(id, -32602, "Invalid params: _meta needs io.modelcontextprotocol/protocolVersion and io.modelcontextprotocol/clientCapabilities."))
            }
            guard Self.supportedVersions.contains(version) else {
                return reply(.error(id, -32022, "Unsupported protocol version", data: [
                    "supported": .array(Self.supportedVersions.map(JSONValue.string)), "requested": .string(version)
                ]))
            }
        }

        let serverInfo: JSONValue = ["name": "latent", "title": "Latent", "version": .string(Self.version)]
        @Sendable func result(_ fields: [String: JSONValue], cached: Bool = false) -> MCPResponse {
            var fields = fields
            if stateless {
                fields["resultType"] = "complete"
                fields["_meta"] = ["io.modelcontextprotocol/serverInfo": serverInfo]
                if cached {
                    // The same for everyone, and only another version of this program changes it.
                    fields["ttlMs"] = 3_600_000
                    fields["cacheScope"] = "public"
                }
            }
            return MCPResponse(id: id, body: .result(fields))
        }

        switch method {
        case "initialize" where !inBatch:
            guard case let .string(requested) = params["protocolVersion"] else {
                return reply(.error(id, -32602, "Invalid params: protocolVersion is missing."))
            }
            let version = Self.handshakeVersions.contains(requested) ? requested : Self.handshakeVersions[0]
            state.withLock { $0.handshake = version }
            reply(result(["protocolVersion": .string(version), "capabilities": ["tools": [:]], "serverInfo": serverInfo,
                          "instructions": .string(AgentToolList.instructions)]))
        case "initialize":
            reply(.error(id, -32600, "Invalid request: initialize can’t be part of a batch."))
        case "ping" where !stateless:
            reply(result([:]))
        case "server/discover":
            reply(result(["supportedVersions": .array(Self.supportedVersions.map(JSONValue.string)), "capabilities": ["tools": [:]],
                          "instructions": .string(AgentToolList.instructions)], cached: true))
        case "tools/list":
            // Everything is on the first page, so no cursor was ever given out.
            guard params["cursor"] == nil else { return reply(.error(id, -32602, "Invalid params: unknown cursor.")) }
            reply(result(["tools": .array(AgentToolList.all.map(\.json))], cached: true))
        case "tools/call":
            guard case let .string(name) = params["name"] else { return reply(.error(id, -32602, "Invalid params: name is missing.")) }
            guard let tool = AgentTool(rawValue: name) else { return reply(.error(id, -32602, "Unknown tool: \(name)")) }
            let arguments: [String: JSONValue]
            if case let .object(fields) = params["arguments"] { arguments = fields }
            else if params["arguments"] != nil, params["arguments"] != .null {
                return reply(.error(id, -32602, "Invalid params: arguments must be an object."))
            } else { arguments = [:] }
            enqueue(id) { [call] cancelled in
                if cancelled() { return reply(nil) }
                let answer = call(tool, arguments)
                if cancelled() { return reply(nil) }
                var content: [JSONValue] = [["type": "text", "text": .string(answer.text)]]
                if let jpeg = answer.jpeg { content.append(["type": "image", "data": .string(jpeg.base64EncodedString()), "mimeType": "image/jpeg"]) }
                reply(result(["content": .array(content), "isError": .bool(answer.isError)]))
            }
        default:
            reply(.error(id, -32601, "Method not found: \(method)"))
        }
    }

    private func enqueue(_ id: RequestID, _ work: @escaping @Sendable (_ cancelled: () -> Bool) -> Void) {
        let number = state.withLock {
            $0.count += 1
            $0.calls[$0.count] = (id, false)
            return $0.count
        }
        queue.async(group: running) { [self] in
            work { state.withLock { $0.calls[number]?.cancelled == true } }
            state.withLock { $0.calls[number] = nil }
        }
    }

    /// A call that hasn't started won't; one that is running can't be stopped, but its answer isn't sent.
    private func cancel(_ id: RequestID) {
        state.withLock { state in
            for (number, call) in state.calls where call.id == id { state.calls[number]?.cancelled = true }
        }
    }
}

import Foundation

/// A JSON-RPC request's ID. It goes back as it came: a text stays a text, and a large number keeps all its digits.
enum RequestID: Codable, Hashable, Sendable {
    case string(String)
    case number(Decimal)

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let text = try? c.decode(String.self) { self = .string(text) }
        else { self = .number(try c.decode(Decimal.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case let .string(v): try c.encode(v)
        case let .number(v): try c.encode(v)
        }
    }
}

/// What a client sent, as far as it could be read. Nil where the line has nothing of the kind.
struct MCPIncoming: Decodable, Sendable {
    var jsonrpc: JSONValue?
    var method: JSONValue?
    var params: JSONValue?
    var id: RequestID?
    /// There is an "id", but not a text or a number.
    var hasBadID = false
    /// An answer to a request. This server makes none.
    var isResponse = false
    /// `params.requestId`, read apart from `params` so that a large number keeps its digits.
    var cancelledID: RequestID?

    private enum Keys: String, CodingKey { case jsonrpc, method, params, id, result, error }
    private enum ParamKeys: String, CodingKey { case requestId }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        jsonrpc = try c.decodeIfPresent(JSONValue.self, forKey: .jsonrpc)
        method = try c.decodeIfPresent(JSONValue.self, forKey: .method)
        params = try c.decodeIfPresent(JSONValue.self, forKey: .params)
        if c.contains(.id) {
            id = try? c.decode(RequestID.self, forKey: .id)
            hasBadID = id == nil
        }
        isResponse = c.contains(.result) || c.contains(.error)
        cancelledID = try? c.nestedContainer(keyedBy: ParamKeys.self, forKey: .params).decode(RequestID.self, forKey: .requestId)
    }
}

/// One element of a batch, which may be no object at all.
struct MCPElement: Decodable {
    let message: MCPIncoming?
    init(from decoder: Decoder) throws { message = try? MCPIncoming(from: decoder) }
}

struct MCPResponse: Encodable, Sendable {
    enum Body: Sendable {
        case result([String: JSONValue])
        case error(code: Int, message: String, data: JSONValue?)
    }

    /// Nil where the request's ID couldn't be read; sent as null.
    let id: RequestID?
    let body: Body

    static func error(_ id: RequestID?, _ code: Int, _ message: String, data: JSONValue? = nil) -> MCPResponse {
        MCPResponse(id: id, body: .error(code: code, message: message, data: data))
    }

    private enum Keys: String, CodingKey { case jsonrpc, id, result, error }
    private struct Failure: Encodable {
        let code: Int
        let message: String
        let data: JSONValue?
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode("2.0", forKey: .jsonrpc)
        try c.encode(id, forKey: .id)
        switch body {
        case let .result(result): try c.encode(result, forKey: .result)
        case let .error(code, message, data): try c.encode(Failure(code: code, message: message, data: data), forKey: .error)
        }
    }
}

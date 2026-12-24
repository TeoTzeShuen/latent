import Foundation

/// One tool call, from `latent-mcp` to the app. On the socket each message is one line of JSON.
public struct AgentRequest: Codable, Sendable, Equatable {
    public var id: Int
    public var tool: String
    public var arguments: [String: JSONValue]

    public init(id: Int, tool: String, arguments: [String: JSONValue]) {
        self.id = id
        self.tool = tool
        self.arguments = arguments
    }
}

/// The app's answer to the request with the same `id`.
public struct AgentReply: Codable, Sendable, Equatable {
    public var id: Int
    public var answer: AgentAnswer

    public init(id: Int, answer: AgentAnswer) {
        self.id = id
        self.answer = answer
    }
}

/// What a tool says to the agent: a text, and for the tools that show photos a JPEG.
public struct AgentAnswer: Codable, Sendable, Equatable {
    public var text: String
    public var jpeg: Data?
    /// The call did nothing; the text says why and what to do.
    public var isError: Bool

    public init(_ text: String, jpeg: Data? = nil, isError: Bool = false) {
        self.text = text
        self.jpeg = jpeg
        self.isError = isError
    }
}

/// The tools, by the names agents call them.
public enum AgentTool: String, CaseIterable, Sendable {
    case startSession = "start_session"
    case finishSession = "finish_session"
    case listPhotos = "list_photos"
    case getPreviews = "get_previews"
    case inspectPhoto = "inspect_photo"
    case listFilms = "list_films"
    case compareFilms = "compare_films"
    case setMarks = "set_marks"
    case applyFilm = "apply_film"
}

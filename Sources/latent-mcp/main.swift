import AgentLink
import Foundation

// The MCP server an agent starts: it speaks the protocol on stdin and stdout and hands each tool call to the running app over its
// socket. Only protocol messages go to stdout.

let arguments = CommandLine.arguments.dropFirst()
if arguments == ["--version"] {
    print(MCPServer.version)
    exit(0)
}
if arguments == ["--help"] || arguments == ["-h"] {
    print("latent-mcp lets an AI agent work in the running Latent app (Model Context Protocol over stdio).")
    print("Turn on “Allow agents to use Latent” in Latent’s Settings, then: claude mcp add --scope user latent -- /Applications/Latent.app/Contents/MacOS/latent-mcp")
    exit(0)
}
guard arguments.isEmpty else {
    FileHandle.standardError.write(Data("latent-mcp: unknown argument. See --help.\n".utf8))
    exit(1)
}

// A client that has gone shows as a failed write, not as a signal.
signal(SIGPIPE, SIG_IGN)

let output = NSLock()

/// A whole line at a time, whichever thread has it. No stdout, no point in going on.
@Sendable func writeLine(_ line: String) {
    output.lock()
    defer { output.unlock() }
    do { try FileHandle.standardOutput.write(contentsOf: Data((line + "\n").utf8)) }
    catch { exit(0) }
}

let client = AgentClient(url: AgentSocket.url())
let server = MCPServer(call: { client.call($0, $1) }, send: writeLine)
while let line = readLine() { server.receive(line) }

// stdin closed: the client is done. Leaving closes the socket, which ends the agent's session in the app.
server.drain(timeout: 2)
// Not in the middle of a line.
_ = output.lock(before: Date(timeIntervalSinceNow: 1))
exit(0)

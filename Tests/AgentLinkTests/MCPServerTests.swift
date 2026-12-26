@testable import AgentLink
import Foundation
import Testing

private let meta = #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#

private func initialize(_ version: String, id: Int = 1) -> String {
    #"{"jsonrpc":"2.0","id":\#(id),"method":"initialize","params":{"protocolVersion":"\#(version)","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#
}

private func request(_ method: String, _ params: String? = nil, id: String = "1") -> String {
    #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)""# + (params.map { #","params":\#($0)"# } ?? "") + "}"
}

private func code(_ answer: JSONValue) -> JSONValue? { answer["error"]?["code"] }

@Suite struct MCPServerTests {
    @Test func theHandshake() throws {
        let t = TestServer()
        for version in MCPServer.handshakeVersions {
            let result = try #require(t.one(initialize(version))["result"])
            #expect(result["protocolVersion"] == .string(version))
            #expect(result["capabilities"] == ["tools": [:]])
            #expect(result["serverInfo"]?["name"] == "latent")
            #expect(result["instructions"]?.text == AgentToolList.instructions)
            #expect(result["resultType"] == nil)
        }
        #expect(try t.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == [])
        #expect(try t.one(request("ping"))["result"] == [:])
    }

    @Test func anUnknownHandshakeVersionGetsTheLatestOne() throws {
        for asked in ["1999-01-01", "2026-07-28"] {
            #expect(try TestServer().one(initialize(asked))["result"]?["protocolVersion"] == "2025-11-25")
        }
        #expect(try code(TestServer().one(request("initialize", "{}"))) == -32602)
    }

    @Test func theStatelessRevision() throws {
        let t = TestServer()
        let discover = try #require(t.one(request("server/discover", "{\(meta)}"))["result"])
        #expect(discover["resultType"] == "complete")
        #expect(discover["supportedVersions"]?.items.first == "2026-07-28")
        #expect(discover["capabilities"] == ["tools": [:]])
        #expect(discover["cacheScope"] == "public")
        #expect(discover["ttlMs"] == 3_600_000)
        #expect(discover["_meta"]?["io.modelcontextprotocol/serverInfo"]?["name"] == "latent")

        let list = try #require(t.one(request("tools/list", "{\(meta)}"))["result"])
        #expect(list["resultType"] == "complete")
        #expect(list["ttlMs"] != nil && list["cacheScope"] != nil)
        #expect(list["tools"]?.items.count == AgentTool.allCases.count)

        // No handshake needed, and no ping any more.
        let call = try #require(t.one(request("tools/call", #"{"name":"list_films",\#(meta)}"#))["result"])
        #expect(call["resultType"] == "complete")
        #expect(call["isError"] == false)
        #expect(call["content"]?.items == [["type": "text", "text": "did list_films"]])
        #expect(call["ttlMs"] == nil)
        #expect(try code(t.one(request("ping", "{\(meta)}"))) == -32601)
    }

    @Test func aVersionThatIsNotSupportedOrMissingFields() throws {
        let t = TestServer()
        let old = #"{"_meta":{"io.modelcontextprotocol/protocolVersion":"1900-01-01","io.modelcontextprotocol/clientCapabilities":{}}}"#
        for method in ["server/discover", "tools/list"] {
            let error = try #require(t.one(request(method, old))["error"])
            #expect(error["code"] == -32022)
            #expect(error["data"]?["requested"] == "1900-01-01")
            #expect(error["data"]?["supported"]?.items == MCPServer.supportedVersions.map(JSONValue.string))
        }
        #expect(try code(t.one(request("server/discover"))) == -32602)
        #expect(try code(t.one(request("tools/list", #"{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}"#))) == -32602)
    }

    @Test func toolsListIsTheSameEachTimeWithoutAHandshakeVersionsFields() throws {
        let t = TestServer()
        try t.send(initialize("2025-06-18"))
        let result = try #require(t.one(request("tools/list"))["result"])
        #expect(result["ttlMs"] == nil && result["resultType"] == nil)
        #expect(result["tools"]?.items.compactMap { $0["name"]?.text } == AgentTool.allCases.map(\.rawValue))
        #expect(try code(t.one(request("tools/list", #"{"cursor":"2"}"#))) == -32602)
    }

    @Test func messagesThatCantBeRead() throws {
        let t = TestServer()
        for line in ["{", #"{"jsonrpc":"2.0","id":1,"method":"ping""#, "nonsense", #"{"a":1}{"b":2}"#] {
            let answer = try t.one(line)
            #expect(code(answer) == -32700, "\(line)")
            #expect(answer["id"] == .null)
        }
        for line in ["1", #""text""#, "{}", #"{"id":1,"method":"ping"}"#, #"{"jsonrpc":"2.0","id":1,"method":5}"#,
                     #"{"jsonrpc":"2.0","id":null,"method":"ping"}"#, #"{"jsonrpc":"2.0","id":true,"method":"ping"}"#] {
            #expect(try code(t.one(line)) == -32600, "\(line)")
        }
        #expect(try code(t.one(request("ping", "[1]"))) == -32602)
        #expect(try t.send("", "  ", #"{"jsonrpc":"2.0","id":4,"result":{}}"#) == [])
    }

    @Test func unknownMethodsAndNotifications() throws {
        let t = TestServer()
        #expect(try code(t.one(request("resources/list"))) == -32601)
        #expect(try code(t.one(request("subscriptions/listen", "{\(meta)}"))) == -32601)
        #expect(try t.send(#"{"jsonrpc":"2.0","method":"notifications/unheard_of"}"#, #"{"jsonrpc":"2.0","method":"tools/call","params":{"name":"start_session"}}"#,
                           #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":99}}"#) == [])
        #expect(t.called.all == [])
    }

    @Test(arguments: [#""abc""#, #""1""#, "1", "0", "-7", "9007199254740993", "18446744073709551615", "123456789012345678901234567890"])
    func idsComeBackAsTheyWere(id: String) throws {
        let t = TestServer()
        for line in [request("ping", id: id), request("tools/call", #"{"name":"start_session"}"#, id: id), request("nothing", id: id)] {
            try t.send(line)
            #expect(t.sent.all.last?.contains(#""id":\#(id),"#) == true, "\(t.sent.all.last ?? "")")
        }
    }

    @Test func toolCalls() throws {
        let t = TestServer { _, arguments in AgentAnswer("got \(arguments.count)", isError: arguments.isEmpty) }
        #expect(try t.one(request("tools/call", #"{"name":"list_photos","arguments":{"limit":3}}"#))["result"]?["content"]?.items.first?["text"] == "got 1")
        for params in [#"{"name":"list_photos"}"#, #"{"name":"list_photos","arguments":null}"#] {
            #expect(try t.one(request("tools/call", params))["result"]?["isError"] == true)
        }
        let unknown = try t.one(request("tools/call", #"{"name":"delete_photos"}"#))
        #expect(unknown["error"]?["code"] == -32602)
        #expect(unknown["error"]?["message"] == "Unknown tool: delete_photos")
        #expect(try code(t.one(request("tools/call", #"{"name":"list_photos","arguments":[1]}"#))) == -32602)
        #expect(try code(t.one(request("tools/call", "{}"))) == -32602)
        #expect(t.called.all.count == 3)
    }

    @Test func aPictureIsAnImageBlock() throws {
        let t = TestServer { _, _ in AgentAnswer("one photo", jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9])) }
        let content = try #require(t.one(request("tools/call", #"{"name":"get_previews"}"#))["result"]?["content"]).items
        #expect(content == [["type": "text", "text": "one photo"], ["type": "image", "data": "/9j/2Q==", "mimeType": "image/jpeg"]])
    }

    @Test func aNewlineInATextStaysOnOneLine() throws {
        let t = TestServer { _, _ in AgentAnswer("a\nb\r\nc") }
        try t.send(request("tools/call", #"{"name":"list_films"}"#))
        #expect(t.sent.all.count == 1)
        #expect(t.sent.all[0].contains("\n") == false && t.sent.all[0].contains("\r") == false)
    }

    /// The first call waits for `gate`; a ping is answered meanwhile, and calls keep their order.
    @Test func callsRunOneAfterAnotherAndNothingElseWaits() throws {
        let gate = DispatchSemaphore(value: 0)
        let t = TestServer { tool, _ in
            if tool == .getPreviews { gate.wait() }
            return AgentAnswer(tool.rawValue)
        }
        t.server.receive(request("tools/call", #"{"name":"get_previews"}"#, id: "1"))
        t.server.receive(request("tools/call", #"{"name":"list_films"}"#, id: "2"))
        t.server.receive(request("ping", id: "3"))
        #expect(t.sent.all.count == 1 && t.sent.all[0].contains(#""id":3"#))
        #expect(t.server.drain(timeout: 0.05) == false)
        gate.signal()
        #expect(t.server.drain(timeout: 10))
        #expect(t.sent.all.count == 3 && t.sent.all[1].contains(#""id":1,"#) && t.sent.all[2].contains(#""id":2,"#))
    }

    @Test func aCancelledCall() throws {
        let gate = DispatchSemaphore(value: 0), started = DispatchSemaphore(value: 0)
        let t = TestServer { tool, _ in
            if tool == .getPreviews { started.signal(); gate.wait() }
            return AgentAnswer(tool.rawValue)
        }
        t.server.receive(request("tools/call", #"{"name":"get_previews"}"#, id: "1"))
        t.server.receive(request("tools/call", #"{"name":"set_marks"}"#, id: "9007199254740993"))
        t.server.receive(request("tools/call", #"{"name":"list_films"}"#, id: #""3""#))
        started.wait()
        for id in ["1", "9007199254740993", "3"] {
            t.server.receive(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":\#(id),"reason":"no"}}"#)
        }
        gate.signal()
        #expect(t.server.drain(timeout: 10))
        // The running one isn't answered, the waiting one isn't started, and the text "3" isn't the number 3.
        #expect(t.called.all == ["get_previews", "list_films"])
        #expect(t.sent.all.count == 1 && t.sent.all[0].contains(#""id":"3""#))
    }

    @Test func batchesOnlyIn2025March() throws {
        let batch = "[\(request("ping", id: "1")),\(request("tools/call", #"{"name":"list_films"}"#, id: "2")),"
            + #"{"jsonrpc":"2.0","method":"notifications/initialized"},5,\#(initialize("2025-03-26", id: 3))]"#
        for version in [nil, "2025-11-25", "2025-06-18"] {
            let t = TestServer()
            if let version { try t.send(initialize(version)) }
            let answer = try t.one(batch)
            #expect(code(answer) == -32600 && answer["id"] == .null)
            #expect(t.called.all == [])
        }

        let t = TestServer()
        try t.send(initialize("2025-03-26"))
        let answers = try t.one(batch).items
        #expect(answers.count == 4)
        // In any order: JSON-RPC gives it no meaning, and the call is answered on another queue.
        for id in [1, .null, 3, 2] as [JSONValue] { #expect(answers.contains { $0["id"] == id }, "\(id)") }
        #expect(answers.filter { code($0) == -32600 }.count == 2)
        #expect(try t.send(#"[{"jsonrpc":"2.0","method":"notifications/initialized"}]"#) == [])
        #expect(try code(t.one("[]")) == -32600)
    }

    @Test func theVersionIsTheBundles() throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../scripts/bundle-app.sh").standardized
        #expect(try String(contentsOf: script, encoding: .utf8).contains("\nVERSION=\"\(MCPServer.version)\"\n"))
    }
}

@Suite struct AgentToolListTests {
    @Test func everyToolHasOneDefinition() {
        #expect(AgentToolList.all.map(\.tool) == AgentTool.allCases)
    }

    @Test func theSchemasAreSound() throws {
        /// What a validator would check of the keywords used here.
        func check(_ schema: JSONValue, _ path: String) {
            guard case let .object(fields) = schema else { Issue.record("\(path) is no object"); return }
            let known = ["type", "properties", "required", "additionalProperties", "items", "enum", "default", "description",
                         "minimum", "maximum", "exclusiveMinimum", "minItems", "maxItems", "minLength", "maxLength"]
            #expect(Set(fields.keys).isSubset(of: known), "\(path)")
            let types = fields["type"]?.text.map { [$0] } ?? fields["type"]?.items.compactMap(\.text) ?? []
            #expect(!types.isEmpty && Set(types).isSubset(of: ["object", "array", "string", "number", "integer", "boolean", "null"]), "\(path)")
            if types == ["object"] {
                #expect(fields["additionalProperties"] == false, "\(path)")
                guard case let .object(properties) = fields["properties"] else { Issue.record("\(path) has no properties"); return }
                for name in fields["required"]?.items.compactMap(\.text) ?? [] { #expect(properties[name] != nil, "\(path).\(name)") }
                for (name, property) in properties { check(property, "\(path).\(name)") }
            }
            if types == ["array"] {
                guard let items = fields["items"] else { Issue.record("\(path) has no items"); return }
                check(items, "\(path)[]")
            }
        }
        for definition in AgentToolList.all {
            let json = definition.json
            #expect(definition.inputSchema["type"] == "object")
            check(definition.inputSchema, definition.tool.rawValue)
            #expect(json["title"]?.text?.isEmpty == false && json["description"]?.text?.isEmpty == false)
            #expect(json["annotations"]?["openWorldHint"] == false)
            #expect((json["annotations"]?["destructiveHint"] == nil) == definition.readOnly)
        }
        let changing: [AgentTool] = [.startSession, .finishSession, .setMarks, .applyFilm]
        #expect(AgentToolList.all.filter { !$0.readOnly }.map(\.tool) == changing)
    }

    @Test func toolDescriptionsMatchCurrentRules() throws {
        let byTool = Dictionary(uniqueKeysWithValues: AgentToolList.all.map { ($0.tool, $0) })
        let listPhotos = try #require(byTool[.listPhotos])
        #expect(listPhotos.inputSchema["properties"]?["editable_only"]?["type"] == "boolean")
        #expect(listPhotos.inputSchema["properties"]?["flag"]?["enum"]?.items.compactMap(\.text) == ["pick", "reject", "none"])
        let previews = try #require(byTool[.getPreviews]).inputSchema["properties"]
        #expect(previews?["output"]?["enum"]?.items.compactMap(\.text) == ["sheet", "files"] && previews?["ids"]?["maxItems"] == 50)
        #expect(byTool[.compareFilms]?.inputSchema["properties"]?["output"]?["enum"]?.items.compactMap(\.text) == ["sheet", "files"])
        #expect(byTool[.inspectPhoto]?.inputSchema["properties"]?["output"]?["enum"]?.items.compactMap(\.text) == ["image", "file"])

        let applyFilm = try #require(byTool[.applyFilm])
        let required = applyFilm.inputSchema["properties"]?["photos"]?["items"]?["required"]?.items.compactMap(\.text) ?? []
        #expect(required == ["id"])

        func descriptions(in value: JSONValue) -> [String] {
            switch value {
            case let .object(fields):
                var found: [String] = []
                if let text = fields["description"]?.text { found.append(text) }
                for child in fields.values { found.append(contentsOf: descriptions(in: child)) }
                return found
            case let .array(items):
                return items.flatMap(descriptions(in:))
            default:
                return []
            }
        }
        let forbidden = ["never edited", "isn’t yours", "isn't yours", "Only where the photo has none"]
        let texts = [AgentToolList.instructions] + AgentToolList.all.flatMap { [$0.title, $0.description] + descriptions(in: $0.inputSchema) }
        for text in texts {
            for phrase in forbidden {
                #expect(!text.localizedCaseInsensitiveContains(phrase), "\(phrase) in: \(text)")
            }
        }
    }
}

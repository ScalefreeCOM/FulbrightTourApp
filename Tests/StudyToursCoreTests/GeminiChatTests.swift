import XCTest
@testable import StudyToursCore

final class GeminiChatTests: XCTestCase {
    private let schema: JSONValue = ["type": "object", "properties": ["soql": ["type": "string"]],
                                     "required": ["soql"], "additionalProperties": false]

    private func json(_ any: Any?) -> JSONValue { JSONValue(any: any) }

    func testBodyUsesJSONSchemaAndSystemInstruction() {
        let b = GeminiChatRequest.body(system: "You are Bill.", messages: [.user("Hello")],
                                       tools: [ToolSpec(name: "salesforce_query", description: "Runs SOQL", inputSchema: schema, kind: .read)])
        let v = json(b)
        XCTAssertEqual(v["systemInstruction"]?["parts"]?.array?.first?["text"]?.string, "You are Bill.")
        let decl = v["tools"]?.array?.first?["functionDeclarations"]?.array?.first
        XCTAssertEqual(decl?["name"]?.string, "salesforce_query")
        XCTAssertEqual(decl?["parametersJsonSchema"]?["additionalProperties"]?.bool, false)
        XCTAssertNil(decl?["parameters"])
        XCTAssertEqual(v["contents"]?.array?.first?["role"]?.string, "user")
    }

    func testRawPartsAreReplayedUnchangedAndResultsGrouped() {
        let raw: [JSONValue] = [
            ["functionCall": ["id": "c1", "name": "salesforce_query", "args": ["soql": "SELECT Id FROM Campaign"]],
             "thoughtSignature": "sig-A"],
            ["functionCall": ["id": "c2", "name": "google_list_folder", "args": [:]]],
        ]
        let model = AssistantMessage(role: .assistant, parts: [
            .toolCall(id: "c1", name: "salesforce_query", arguments: ["soql": "SELECT Id FROM Campaign"]),
            .toolCall(id: "c2", name: "google_list_folder", arguments: [:]),
            .opaque(["type": .string(GeminiChatRequest.rawKey), "parts": .array(raw)]),
        ])
        let results = AssistantMessage(role: .user, parts: [
            .toolResult(id: "c1", content: #"{"records":[]}"#, isError: false),
            .toolResult(id: "c2", content: #""not connected""#, isError: true),
        ])
        let c = json(GeminiChatRequest.contents([.user("List programs"), .context("Today is Monday."), model, results])).array ?? []
        XCTAssertEqual(c.map { $0["role"]?.string ?? "" }, ["user", "model", "user"])
        // The question and the context note are one user content.
        XCTAssertEqual(c[0]["parts"]?.array?.count, 2)
        XCTAssertTrue(c[0]["parts"]?.array?[1]["text"]?.string?.contains("<app_context>") == true)
        // Signature stays on the first call; the second gets none.
        XCTAssertEqual(c[1]["parts"]?.array?[0]["thoughtSignature"]?.string, "sig-A")
        XCTAssertNil(c[1]["parts"]?.array?[1]["thoughtSignature"])
        // Both results in one content, with id and name.
        let fr = c[2]["parts"]?.array?.map { $0["functionResponse"] } ?? []
        XCTAssertEqual(fr.map { $0?["id"]?.string }, ["c1", "c2"])
        XCTAssertEqual(fr.map { $0?["name"]?.string }, ["salesforce_query", "google_list_folder"])
        XCTAssertEqual(fr[0]?["response"]?["records"]?.array?.count, 0)
        XCTAssertEqual(fr[1]?["response"]?["error"]?.string, "not connected")
    }

    func testForeignHistoryGetsTheDocumentedSkipSignature() {
        let claude = AssistantMessage(role: .assistant, parts: [
            .opaque(["type": "thinking", "thinking": "…", "signature": "claude-sig"]),
            .text("Let me look."),
            .toolCall(id: "toolu_1", name: "salesforce_query", arguments: ["soql": "SELECT Id FROM Campaign"]),
            .toolCall(id: "toolu_2", name: "salesforce_query", arguments: ["soql": "SELECT Id FROM Lead"]),
        ])
        let c = json(GeminiChatRequest.contents([.user("Hi"), claude])).array ?? []
        let parts = c[1]["parts"]?.array ?? []
        XCTAssertEqual(parts.count, 3)   // Claude's thinking is not sent
        XCTAssertEqual(parts[1]["thoughtSignature"]?.string, GeminiChatRequest.foreignSignature)
        XCTAssertNil(parts[2]["thoughtSignature"])
    }

    func testClaudeNeverReplaysGeminiParts() {
        let m = AssistantMessage(role: .assistant, parts: [.text("Done."), .opaque(["type": .string(GeminiChatRequest.rawKey), "parts": []])])
        let wire = ClaudeChatRequest.wireMessages([.user("Hi"), m], model: "claude-opus-5-5", stripThinking: false)
        XCTAssertEqual((wire.last?["content"] as? [[String: Any]])?.count, 1)
    }

    func testAssemblesStreamedTextAndParallelCalls() throws {
        var n = 0
        var a = GeminiTurnAssembler(makeId: { n += 1; return "gen\(n)" })
        XCTAssertEqual(try a.handle(#"{"candidates":[{"content":{"role":"model","parts":[{"text":"Certainly. "}]}}]}"#), "Certainly. ")
        XCTAssertEqual(try a.handle(#"{"candidates":[{"content":{"role":"model","parts":[{"text":"One moment."}]}}]}"#), "One moment.")
        XCTAssertNil(try a.handle(#"{"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"salesforce_query","args":{"soql":"SELECT Id FROM Campaign"}},"thoughtSignature":"sig-B"},{"functionCall":{"id":"x2","name":"google_list_folder"}}]},"finishReason":"STOP"}],"usageMetadata":{"totalTokenCount":1234}}"#))
        XCTAssertTrue(a.finished)
        let t = try a.turn()
        XCTAssertEqual(t.stop, .toolCalls)
        XCTAssertEqual(t.tokens, 1234)
        let m = AssistantMessage(role: .assistant, parts: t.parts)
        XCTAssertEqual(m.text, "Certainly. One moment.")
        XCTAssertEqual(m.toolCalls.map(\.id), ["gen1", "x2"])
        XCTAssertEqual(m.toolCalls[1].arguments, .object([:]))
        let raw = GeminiChatRequest.rawParts(m) ?? []
        XCTAssertEqual(raw.count, 3)   // merged text + two calls
        XCTAssertEqual(raw[1]["thoughtSignature"]?.string, "sig-B")
        XCTAssertEqual(raw[1]["functionCall"]?["id"]?.string, "gen1")   // generated id is replayed too
    }

    func testSignatureOnEmptyTextPartIsKeptSeparately() throws {
        var a = GeminiTurnAssembler()
        _ = try a.handle(#"{"candidates":[{"content":{"parts":[{"text":"The program has 12 visits."}]}}]}"#)
        _ = try a.handle(#"{"candidates":[{"content":{"parts":[{"text":"","thoughtSignature":"sig-C"}]},"finishReason":"STOP"}]}"#)
        let t = try a.turn()
        XCTAssertEqual(t.stop, .done)
        let raw = GeminiChatRequest.rawParts(AssistantMessage(role: .assistant, parts: t.parts)) ?? []
        XCTAssertEqual(raw.count, 2)
        XCTAssertEqual(raw[1]["thoughtSignature"]?.string, "sig-C")
    }

    func testStopReasonsAndErrors() throws {
        var blocked = GeminiTurnAssembler()
        _ = try blocked.handle(#"{"promptFeedback":{"blockReason":"SAFETY"}}"#)
        XCTAssertEqual(try blocked.turn().stop, .refused)

        var long = GeminiTurnAssembler()
        _ = try long.handle(#"{"candidates":[{"content":{"parts":[{"text":"…"}]},"finishReason":"MAX_TOKENS"}]}"#)
        XCTAssertEqual(try long.turn().stop, .truncated)

        var cut = GeminiTurnAssembler()
        _ = try cut.handle(#"{"candidates":[{"content":{"parts":[{"text":"Half"}]}}]}"#)
        XCTAssertThrowsError(try cut.turn())

        var bad = GeminiTurnAssembler()
        _ = try bad.handle(#"{"candidates":[{"finishReason":"MALFORMED_FUNCTION_CALL"}]}"#)
        XCTAssertThrowsError(try bad.turn())

        var failing = GeminiTurnAssembler()
        XCTAssertThrowsError(try failing.handle(#"{"error":{"code":503,"status":"UNAVAILABLE","message":"overloaded"}}"#))

        var thinking = GeminiTurnAssembler()
        XCTAssertNil(try thinking.handle(#"{"candidates":[{"content":{"parts":[{"text":"pondering","thought":true}]}}]}"#))
        _ = try thinking.handle(#"{"candidates":[{"content":{"parts":[{"text":"Answer."}]},"finishReason":"STOP"}]}"#)
        XCTAssertEqual(AssistantMessage(role: .assistant, parts: try thinking.turn().parts).text, "Answer.")
    }

    func testGeminiHistoryThenClaudeThenGemini() {
        // The provider is global: switching it in Settings mid-chat sends the same history to the other model.
        let gem = AssistantMessage(role: .assistant, parts: [.text("Gemini answer."),
                                                             .opaque(["type": .string(GeminiChatRequest.rawKey), "parts": [["text": "Gemini answer.", "thoughtSignature": "sig-D"]]])])
        let claude = AssistantMessage(role: .assistant, parts: [.opaque(["type": "thinking", "thinking": "…", "signature": "s"]), .text("Claude answer.")])
        let history: [AssistantMessage] = [.user("A"), gem, .user("B"), claude, .user("C")]
        let toClaude = ClaudeChatRequest.wireMessages(history, model: "claude-opus-5-5", stripThinking: false)
        XCTAssertEqual((toClaude[1]["content"] as? [[String: Any]])?.count, 1)   // Gemini's raw parts not sent
        let toGemini = json(GeminiChatRequest.contents(history)).array ?? []
        XCTAssertEqual(toGemini.map { $0["role"]?.string ?? "" }, ["user", "model", "user", "model", "user"])
        XCTAssertEqual(toGemini[1]["parts"]?.array?.first?["thoughtSignature"]?.string, "sig-D")
        XCTAssertEqual(toGemini[3]["parts"]?.array?.count, 1)   // Claude's thinking not sent
    }
}

final class GoogleErrorTests: XCTestCase {
    func testReasonAndHintAreShown() {
        let body = #"{"error":{"code":403,"message":"Permission denied on the service.","status":"PERMISSION_DENIED","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"API_KEY_SERVICE_BLOCKED","domain":"googleapis.com"}]}}"#
        let text = APIError(service: "Gemini", status: 403, body: body).errorDescription ?? ""
        XCTAssertTrue(text.contains("[API_KEY_SERVICE_BLOCKED]"))
        XCTAssertTrue(text.contains("API restrictions"))
        // Streaming errors arrive as a one-element array.
        let streamed = APIError(service: "Gemini", status: 403, body: "[" + body + "]").errorDescription ?? ""
        XCTAssertTrue(streamed.contains("[API_KEY_SERVICE_BLOCKED]"))
        // Without details: just the message, as before.
        XCTAssertEqual(APIError.readable(#"{"error":{"message":"Quota exceeded"}}"#), "Quota exceeded")
    }
}

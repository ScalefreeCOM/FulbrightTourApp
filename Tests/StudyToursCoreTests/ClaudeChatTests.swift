import XCTest
import Security
@testable import StudyToursCore

// Recorded-style SSE streams (fake ids, fake data) for the Claude adapter.

private func sse(_ events: [(String, JSONValue)]) -> String {
    events.map { "event: \($0.0)\ndata: \($0.1.jsonString)\n\n" }.joined()
}

private func feed(_ stream: String) throws -> (ClaudeTurnAssembler, [String]) {
    var parser = SSEParser()
    var a = ClaudeTurnAssembler()
    var deltas: [String] = []
    for line in stream.components(separatedBy: "\n") {
        guard let ev = parser.feed(line) else { continue }
        if let t = try a.handle(event: ev.event, data: ev.data) { deltas.append(t) }
    }
    return (a, deltas)
}

private let start: (String, JSONValue) = ("message_start", ["type": "message_start", "message": [
    "id": "msg_test", "type": "message", "role": "assistant", "model": "claude-opus-5-5", "content": [],
    "usage": ["input_tokens": 1200, "cache_read_input_tokens": 800, "output_tokens": 1]]])

private func blockStart(_ i: Int, _ block: JSONValue) -> (String, JSONValue) {
    ("content_block_start", ["type": "content_block_start", "index": .number(Double(i)), "content_block": block])
}
private func delta(_ i: Int, _ d: JSONValue) -> (String, JSONValue) {
    ("content_block_delta", ["type": "content_block_delta", "index": .number(Double(i)), "delta": d])
}
private func blockStop(_ i: Int) -> (String, JSONValue) {
    ("content_block_stop", ["type": "content_block_stop", "index": .number(Double(i))])
}
private func end(_ reason: String, output: Int = 40) -> [(String, JSONValue)] {
    [("message_delta", ["type": "message_delta", "delta": ["stop_reason": .string(reason)], "usage": ["output_tokens": .number(Double(output))]]),
     ("message_stop", ["type": "message_stop"])]
}

final class ClaudeStreamTests: XCTestCase {

    func testSSEParserHandlesNamesCommentsAndCRLF() {
        var p = SSEParser()
        XCTAssertNil(p.feed(": keep-alive"))
        XCTAssertNil(p.feed("event: ping\r"))
        let e = p.feed("data: {\"type\":\"ping\"}\r")
        XCTAssertEqual(e?.event, "ping")
        XCTAssertEqual(e?.data, #"{"type":"ping"}"#)
        XCTAssertNil(p.feed(""))
        // data without an event line: name from the JSON type
        XCTAssertEqual(p.feed(#"data: {"type":"message_stop"}"#)?.event, "message_stop")
    }

    func testTextThinkingAndToolCallAreAssembled() throws {
        let stream = sse([start,
            blockStart(0, ["type": "thinking", "thinking": "", "signature": ""]),
            delta(0, ["type": "thinking_delta", "thinking": "Need the visits."]),
            delta(0, ["type": "signature_delta", "signature": "sig-abc"]),
            blockStop(0),
            blockStart(1, ["type": "text", "text": ""]),
            delta(1, ["type": "text_delta", "text": "Certainly. "]),
            delta(1, ["type": "text_delta", "text": "One moment."]),
            blockStop(1),
            blockStart(2, ["type": "tool_use", "id": "toolu_1", "name": "salesforce_query", "input": [:]]),
            delta(2, ["type": "input_json_delta", "partial_json": "{\"soql\": \"SELECT Id FROM Opp"]),
            delta(2, ["type": "input_json_delta", "partial_json": "ortunity\"}"]),
            blockStop(2),
            ("ping", ["type": "ping"]),
        ] + end("tool_use", output: 55))
        let (a, deltas) = try feed(stream)
        let turn = try a.turn()

        XCTAssertEqual(deltas, ["Certainly. ", "One moment."])
        XCTAssertEqual(turn.stop, .toolCalls)
        XCTAssertEqual(turn.tokens, 1200 + 800 + 55)
        XCTAssertEqual(a.model, "claude-opus-5-5")
        XCTAssertEqual(turn.parts, [
            .opaque(["type": "thinking", "thinking": "Need the visits.", "signature": "sig-abc"]),
            .text("Certainly. One moment."),
            .toolCall(id: "toolu_1", name: "salesforce_query", arguments: ["soql": "SELECT Id FROM Opportunity"]),
        ])
    }

    func testStopReasonsMap() throws {
        func stop(_ r: String) throws -> ChatStopReason {
            try feed(sse([start, blockStart(0, ["type": "text", "text": "x"]), blockStop(0)] + end(r))).0.turn().stop
        }
        XCTAssertEqual(try stop("end_turn"), .done)
        XCTAssertEqual(try stop("refusal"), .refused)
        XCTAssertEqual(try stop("max_tokens"), .truncated)
        XCTAssertEqual(try stop("model_context_window_exceeded"), .truncated)
        XCTAssertEqual(try stop("pause_turn"), .done)
    }

    func testUnparseableToolInputStaysAStringForTheEngine() throws {
        let stream = sse([start,
            blockStart(0, ["type": "tool_use", "id": "toolu_2", "name": "google_create_doc", "input": [:]]),
            delta(0, ["type": "input_json_delta", "partial_json": "{\"title\": \"Briefing\", \"markdown\": \"unterminated"]),
            blockStop(0)] + end("tool_use"))
        let call = try feed(stream).0.turn().parts.first
        guard case let .toolCall(_, _, args)? = call else { return XCTFail("expected a tool call") }
        XCTAssertNil(args.object)
        let problem = ChatEngine.argumentProblem(args, schema: ["type": "object"])
        XCTAssertNotNil(problem?["INVALID_JSON"])
    }

    func testDeclinedPartBeforeFallbackKeepsOnlyText() throws {
        let stream = sse([start,
            blockStart(0, ["type": "thinking", "thinking": "", "signature": "s1"]), blockStop(0),
            blockStart(1, ["type": "text", "text": "Partial answer"]), blockStop(1),
            blockStart(2, ["type": "tool_use", "id": "toolu_x", "name": "salesforce_query", "input": [:]]), blockStop(2),
            blockStart(3, ["type": "fallback", "from": ["model": "claude-opus-5-5"], "to": ["model": "claude-opus-5"]]), blockStop(3),
            blockStart(4, ["type": "text", "text": "Continued answer"]), blockStop(4),
        ] + end("end_turn"))
        let parts = try feed(stream).0.turn().parts
        XCTAssertEqual(parts, [
            .text("Partial answer"),
            .opaque(["type": "fallback", "from": ["model": "claude-opus-5-5"], "to": ["model": "claude-opus-5"]]),
            .text("Continued answer"),
        ])
    }

    func testErrorEventAndCutOffStreamThrow() {
        XCTAssertThrowsError(try feed(sse([start, ("error", ["type": "error", "error": ["type": "overloaded_error", "message": "Overloaded"]])]))) {
            XCTAssertTrue($0.localizedDescription.contains("overloaded"))
        }
        XCTAssertThrowsError(try feed(sse([start, blockStart(0, ["type": "text", "text": "Half"])])).0.turn())
    }
}

// MARK: - Request mapping

final class ClaudeRequestTests: XCTestCase {
    private let history: [AssistantMessage] = [
        .user("Which visits are open?"),
        .context("Context from the app:\n- Today is Monday."),
        AssistantMessage(role: .assistant, parts: [
            .opaque(["type": "thinking", "thinking": "", "signature": "sig-1"]),
            .opaque(["type": "redacted_thinking", "data": "abc"]),
            .text("One moment."),
            .toolCall(id: "toolu_1", name: "salesforce_query", arguments: ["soql": "SELECT Id FROM Opportunity"]),
        ]),
        AssistantMessage(role: .user, parts: [.toolResult(id: "toolu_1", content: #"{"totalSize":2}"#, isError: false),
                                               .toolResult(id: "toolu_2", content: #"{"error":"x"}"#, isError: true)]),
    ]

    func testMessagesReplayAssistantContentInOrder() {
        let w = ClaudeChatRequest.wireMessages(history, model: "claude-opus-5-5", stripThinking: false)
        XCTAssertEqual(w.map { $0["role"] as? String }, ["user", "system", "assistant", "user"])
        XCTAssertEqual(w[1]["content"] as? String, "Context from the app:\n- Today is Monday.")
        XCTAssertEqual(JSONValue(any: w[2]["content"]), [
            ["type": "thinking", "thinking": "", "signature": "sig-1"],
            ["type": "redacted_thinking", "data": "abc"],
            ["type": "text", "text": "One moment."],
            ["type": "tool_use", "id": "toolu_1", "name": "salesforce_query", "input": ["soql": "SELECT Id FROM Opportunity"]],
        ])
        XCTAssertEqual(JSONValue(any: w[3]["content"]), [
            ["type": "tool_result", "tool_use_id": "toolu_1", "content": #"{"totalSize":2}"#],
            ["type": "tool_result", "tool_use_id": "toolu_2", "content": #"{"error":"x"}"#, "is_error": true],
        ])
    }

    func testContextIsFoldedIntoTheUserMessageOnOlderModels() {
        let w = ClaudeChatRequest.wireMessages(history, model: "claude-sonnet-5", stripThinking: false)
        XCTAssertEqual(w.map { $0["role"] as? String }, ["user", "assistant", "user"])
        let first = JSONValue(any: w[0]["content"]).array ?? []
        XCTAssertEqual(first.count, 2)
        XCTAssertTrue(first[1]["text"]?.string?.hasPrefix("<app_context>") ?? false)
    }

    func testStripThinkingRemovesOnlyThinkingBlocks() {
        let w = ClaudeChatRequest.wireMessages(history, model: "claude-opus-5-5", stripThinking: true)
        let types = (JSONValue(any: w[2]["content"]).array ?? []).compactMap { $0["type"]?.string }
        XCTAssertEqual(types, ["text", "tool_use"])
    }

    func testBodyStreamsWithEagerToolsAndFallbacksWhereSupported() {
        let tool = ToolSpec(name: "salesforce_query", description: "Runs SOQL",
                            inputSchema: ["type": "object", "properties": ["soql": ["type": "string"]], "required": ["soql"]], kind: .read)
        let b = JSONValue(any: ClaudeChatRequest.body(model: "claude-opus-5-5", effort: "medium", system: "sys",
                                                      messages: [.user("Hi")], tools: [tool], stripThinking: false))
        XCTAssertEqual(b["stream"], true)
        XCTAssertEqual(b["max_tokens"], 64000)
        XCTAssertEqual(b["system"], "sys")
        XCTAssertEqual(b["thinking"], ["type": "adaptive"])
        XCTAssertEqual(b["output_config"], ["effort": "medium"])
        XCTAssertEqual(b["fallbacks"], "default")
        XCTAssertEqual(b["cache_control"], ["type": "ephemeral"])
        XCTAssertEqual(b["tools"]?.array?.first?["eager_input_streaming"], true)
        XCTAssertEqual(b["tools"]?.array?.first?["input_schema"]?["required"], ["soql"])
        XCTAssertNil(b["temperature"])
        XCTAssertEqual(ClaudeChatRequest.beta(for: "claude-opus-5-5"), "server-side-fallback-2026-07-01")

        let haiku = JSONValue(any: ClaudeChatRequest.body(model: "claude-haiku-5-5", effort: "low", system: "s",
                                                          messages: [.user("Hi")], tools: [], stripThinking: false))
        XCTAssertNil(haiku["fallbacks"])
        XCTAssertNil(haiku["tools"])
        XCTAssertNil(ClaudeChatRequest.beta(for: "claude-haiku-5-5"))
    }

    func testThinkingBindingErrorIsRecognised() {
        let body = #"{"type":"error","error":{"type":"invalid_request_error","message":"messages.5.content.0: Invalid `signature` in `thinking` block. The block is bound to a different conversation."}}"#
        XCTAssertTrue(ClaudeChatProvider.isThinkingBindingError(APIError(service: "Claude", status: 400, body: body)))
        XCTAssertFalse(ClaudeChatProvider.isThinkingBindingError(APIError(service: "Claude", status: 429, body: body)))
        XCTAssertFalse(ClaudeChatProvider.isThinkingBindingError(APIError(service: "Claude", status: 400, body: "max_tokens too large")))
    }
}

// MARK: - Provider against a fake server

/// Answers requests from a queue and records the bodies sent.
private final class FakeClaudeServer: URLProtocol {
    nonisolated(unsafe) static var responses: [(Int, String)] = []
    nonisolated(unsafe) static var bodies: [JSONValue] = []
    nonisolated(unsafe) static var headers: [[String: String]] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let s = request.httpBodyStream {
            s.open(); defer { s.close() }
            var buf = [UInt8](repeating: 0, count: 65_536)
            while s.hasBytesAvailable { let n = s.read(&buf, maxLength: buf.count); if n <= 0 { break }; data.append(buf, count: n) }
        }
        Self.bodies.append(JSONValue.parse(String(decoding: data, as: UTF8.self)))
        Self.headers.append(request.allHTTPHeaderFields ?? [:])
        let (status, body) = Self.responses.isEmpty ? (500, "{}") : Self.responses.removeFirst()
        let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": status == 200 ? "text/event-stream" : "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class ClaudeProviderTests: XCTestCase {
    private let testService = "org.fulbright.studytours.tests.\(UUID().uuidString)"

    override func setUp() {
        Keychain.serviceOverride = testService; Keychain.resetCache()
        Keychain.set("test-key-not-real", for: Keychain.Key.claudeKey)
        FakeClaudeServer.responses = []; FakeClaudeServer.bodies = []; FakeClaudeServer.headers = []
    }
    override func tearDown() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: testService] as CFDictionary)
        Keychain.serviceOverride = nil; Keychain.resetCache()
    }

    private func provider() -> ClaudeChatProvider {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [FakeClaudeServer.self]
        return ClaudeChatProvider(client: ClaudeClient(settings: ClaudeSettings()), session: URLSession(configuration: cfg))
    }

    private let reply = sse([start, blockStart(0, ["type": "text", "text": ""]),
                             delta(0, ["type": "text_delta", "text": "With pleasure."]), blockStop(0)] + end("end_turn"))

    func testStreamsAReply() async throws {
        FakeClaudeServer.responses = [(200, reply)]
        let got = Recorder()
        let turn = try await provider().send(system: "sys", messages: [.user("Hello")], tools: [], onText: { got.add($0) })
        XCTAssertEqual(turn.parts, [.text("With pleasure.")])
        XCTAssertEqual(got.items, ["With pleasure."])
        XCTAssertEqual(FakeClaudeServer.headers.first?["anthropic-version"], "2026-10-21")
        XCTAssertEqual(FakeClaudeServer.headers.first?["anthropic-beta"], "server-side-fallback-2026-07-01")
        XCTAssertEqual(FakeClaudeServer.bodies.first?["model"], "claude-opus-5-5")
    }

    func testRejectedReasoningIsDroppedOnceAndRetried() async throws {
        let bound = #"{"type":"error","error":{"type":"invalid_request_error","message":"messages.2.content.0: Invalid `signature` in `thinking` block. The block is bound to a different conversation."}}"#
        FakeClaudeServer.responses = [(400, bound), (200, reply), (200, reply)]
        let p = provider()
        let history: [AssistantMessage] = [
            .user("Hi"),
            AssistantMessage(role: .assistant, parts: [.opaque(["type": "thinking", "thinking": "", "signature": "old"]), .text("Hello.")]),
            .user("And now?"),
        ]
        _ = try await p.send(system: "sys", messages: history, tools: [], onText: { _ in })
        XCTAssertEqual(FakeClaudeServer.bodies.count, 2)
        func types(_ b: JSONValue) -> [String] { (b["messages"]?.array?[1]["content"]?.array ?? []).compactMap { $0["type"]?.string } }
        XCTAssertEqual(types(FakeClaudeServer.bodies[0]), ["thinking", "text"])
        XCTAssertEqual(types(FakeClaudeServer.bodies[1]), ["text"])
        // stays stripped for the rest of the conversation
        _ = try await p.send(system: "sys", messages: history, tools: [], onText: { _ in })
        XCTAssertEqual(types(FakeClaudeServer.bodies[2]), ["text"])
    }

    func testOtherErrorsSurface() async {
        FakeClaudeServer.responses = [(400, #"{"type":"error","error":{"type":"invalid_request_error","message":"max_tokens: too large"}}"#)]
        do {
            _ = try await provider().send(system: "s", messages: [.user("Hi")], tools: [], onText: { _ in })
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("max_tokens"))
        }
    }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [String] = []
    func add(_ s: String) { lock.withLock { _items.append(s) } }
    var items: [String] { lock.withLock { _items } }
}

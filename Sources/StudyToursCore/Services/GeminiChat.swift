import Foundation

// Bill's connection to Gemini: streamGenerateContent (SSE) with function calling, over plain HTTPS. Same shape as
// ClaudeChat.swift: pure parts (request body, chunk assembly) tested with recorded chunks, and a thin network part.
//
// Gemini 3 and later attach "thought signatures" to reply parts and validate them when the history is sent back:
// the first function call of every step must carry its signature, in its original part. So each Gemini reply is
// kept twice: as neutral parts (text, tool calls) for the engine and the window, and as the raw Gemini parts in
// an opaque `gemini_parts` block, which is replayed unchanged.

enum GeminiChatRequest {

    static let rawKey = "gemini_parts"
    /// Documented value for function calls the API did not produce (e.g. a chat begun with another model).
    static let foreignSignature = "skip_thought_signature_validator"

    static func body(system: String, messages: [AssistantMessage], tools: [ToolSpec]) -> [String: Any] {
        var b: [String: Any] = [
            "systemInstruction": ["parts": [["text": system]]],
            "contents": contents(messages),
        ]
        if !tools.isEmpty {
            b["tools"] = [["functionDeclarations": tools.map { t -> [String: Any] in
                ["name": t.name, "description": t.description, "parametersJsonSchema": t.inputSchema.any]
            }]]
        }
        return b
    }

    /// The raw Gemini parts of a reply, if it came from Gemini.
    static func rawParts(_ m: AssistantMessage) -> [JSONValue]? {
        for p in m.parts { if case .opaque(let v) = p, v["type"]?.string == rawKey { return v["parts"]?.array } }
        return nil
    }

    /// Converts the conversation into Gemini contents. Context notes become user text (Gemini has no system role
    /// inside the conversation); consecutive user parts are merged into one content.
    static func contents(_ messages: [AssistantMessage]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        var names: [String: String] = [:]   // tool call id → function name (functionResponse needs it)

        func append(role: String, _ parts: [[String: Any]]) {
            guard !parts.isEmpty else { return }
            if role == "user", var last = out.last, last["role"] as? String == "user",
               let prev = last["parts"] as? [[String: Any]] {
                last["parts"] = prev + parts
                out[out.count - 1] = last
            } else {
                out.append(["role": role, "parts": parts])
            }
        }

        for m in messages {
            switch m.role {
            case .user:
                var parts: [[String: Any]] = []
                for p in m.parts {
                    switch p {
                    case .text(let t) where !t.isEmpty:
                        parts.append(["text": t])
                    case let .toolResult(id, content, isError):
                        parts.append(["functionResponse": ["id": id, "name": names[id] ?? "unknown",
                                                           "response": response(content, isError: isError)]])
                    default: break
                    }
                }
                append(role: "user", parts)

            case .system:
                let t = m.text
                if !t.isEmpty { append(role: "user", [["text": "<app_context>\n\(t)\n</app_context>"]]) }

            case .assistant:
                for c in m.toolCalls { names[c.id] = c.name }
                if let raw = rawParts(m) {
                    append(role: "model", raw.map { $0.any as? [String: Any] ?? [:] })
                } else {
                    // Written by another model: rebuild, marking the first function call as foreign.
                    var parts: [[String: Any]] = []
                    var signed = false
                    for p in m.parts {
                        switch p {
                        case .text(let t) where !t.isEmpty:
                            parts.append(["text": t])
                        case let .toolCall(id, name, args):
                            var part: [String: Any] = ["functionCall": ["id": id, "name": name,
                                                                        "args": args.object.map { JSONValue.object($0).any } ?? [String: Any]()]]
                            if !signed { part["thoughtSignature"] = foreignSignature; signed = true }
                            parts.append(part)
                        default: break
                        }
                    }
                    append(role: "model", parts)
                }
            }
        }
        return out
    }

    /// A tool result as the object Gemini expects in `functionResponse.response`.
    static func response(_ content: String, isError: Bool) -> Any {
        let v = JSONValue.parse(content)
        if isError { return ["error": v.any] }
        if case .object = v { return v.any }
        return ["result": v.any]
    }
}

// MARK: - Chunk assembly

/// Builds one Gemini reply from the streamed chunks (each SSE `data:` line is a complete response chunk).
struct GeminiTurnAssembler {
    /// Raw parts in order; consecutive plain text pieces are merged.
    private(set) var raw: [[String: Any]] = []
    private(set) var finishReason: String?
    private(set) var blockReason: String?
    private(set) var tokens = 0
    private let makeId: () -> String

    init(makeId: @escaping () -> String = { "call_" + UUID().uuidString.lowercased() }) { self.makeId = makeId }

    var finished: Bool { finishReason != nil || blockReason != nil }

    /// Handles one chunk; returns streamed answer text, if any.
    mutating func handle(_ data: String) throws -> String? {
        let d = JSONValue.parse(data)
        if let e = d["error"] {
            throw AppError("Gemini stopped with an error (\(e["status"]?.string ?? "error")): \(e["message"]?.string ?? "unknown error")")
        }
        if let t = d["usageMetadata"]?["totalTokenCount"]?.int { tokens = t }
        if let b = d["promptFeedback"]?["blockReason"]?.string { blockReason = b }
        guard let cand = d["candidates"]?.array?.first else { return nil }
        var streamed = ""
        for p in cand["content"]?["parts"]?.array ?? [] {
            guard var part = p.any as? [String: Any] else { continue }
            if var call = part["functionCall"] as? [String: Any] {
                if (call["id"] as? String ?? "").isEmpty { call["id"] = makeId() }
                if call["args"] == nil { call["args"] = [String: Any]() }
                part["functionCall"] = call
                raw.append(part)
                continue
            }
            let isThought = part["thought"] as? Bool == true
            if let text = part["text"] as? String, !isThought {
                if part["thoughtSignature"] == nil, part.count == 1, var last = raw.last, last.count == 1,
                   let prev = last["text"] as? String {
                    last["text"] = prev + text
                    raw[raw.count - 1] = last
                } else {
                    raw.append(part)
                }
                streamed += text
                continue
            }
            raw.append(part)   // thought summaries and anything else: replayed, never shown
        }
        if let f = cand["finishReason"]?.string, f != "FINISH_REASON_UNSPECIFIED" { finishReason = f }
        return streamed.isEmpty ? nil : streamed
    }

    func turn() throws -> ChatTurn {
        if blockReason != nil { return ChatTurn(parts: [], stop: .refused, tokens: tokens) }
        guard let finishReason else { throw AppError("Gemini's answer was interrupted. Please try again.") }
        var parts: [ChatPart] = []
        for p in raw {
            if let call = p["functionCall"] as? [String: Any] {
                parts.append(.toolCall(id: call["id"] as? String ?? "", name: call["name"] as? String ?? "",
                                       arguments: JSONValue(any: call["args"])))
            } else if let t = p["text"] as? String, p["thought"] as? Bool != true, !t.isEmpty {
                if case .text(let prev)? = parts.last { parts[parts.count - 1] = .text(prev + t) } else { parts.append(.text(t)) }
            }
        }
        parts.append(.opaque(["type": .string(GeminiChatRequest.rawKey), "parts": .array(raw.map { JSONValue(any: $0) })]))
        let hasCalls = parts.contains { if case .toolCall = $0 { return true }; return false }
        let stop: ChatStopReason
        switch finishReason {
        case "STOP": stop = hasCalls ? .toolCalls : .done
        case "MAX_TOKENS": stop = .truncated
        case "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "LANGUAGE": stop = .refused
        case "MALFORMED_FUNCTION_CALL", "UNEXPECTED_TOOL_CALL", "MALFORMED_RESPONSE":
            throw AppError("Gemini produced an invalid tool call (\(finishReason)). Please try again or rephrase the request.")
        case "TOO_MANY_TOOL_CALLS":
            throw AppError("Gemini tried to call too many tools at once. Please narrow the request.")
        default: stop = hasCalls ? .toolCalls : .done
        }
        return ChatTurn(parts: parts, stop: stop, tokens: tokens)
    }
}

// MARK: - Provider

/// Gemini as Bill's chat model. One instance per conversation.
public final class GeminiChatProvider: ChatProvider, @unchecked Sendable {
    private let client: GeminiClient
    private let session: URLSession

    public init(client: GeminiClient, session: URLSession = .shared) {
        self.client = client
        self.session = session
    }

    public func send(system: String, messages: [AssistantMessage], tools: [ToolSpec],
                     onText: @escaping @Sendable (String) -> Void) async throws -> ChatTurn {
        let body = GeminiChatRequest.body(system: system, messages: messages, tools: tools)
        var attempt = 0
        var model = client.settings.model
        while true {
            try Task.checkCancellation()
            let req = try client.urlRequest("models/\(model):streamGenerateContent?alt=sse", method: "POST", body: body, timeout: 600)
            let (bytes, response) = try await session.bytes(for: req)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            if status != 200 {
                var data = Data()
                for try await b in bytes {
                    data.append(b)
                    if data.count > 200_000 { break }
                }
                let error = APIError(service: "Gemini", status: status, body: String(decoding: data, as: UTF8.self))
                // Google retires models and names the successor: switch once.
                if status == 404, let next = GeminiClient.successorModel(in: error.body), next != model {
                    model = next
                    client.adoptModel(next)
                    continue
                }
                if [429, 500, 502, 503, 504].contains(status) && attempt < 2 {
                    attempt += 1
                    let wait = Double(http?.value(forHTTPHeaderField: "retry-after") ?? "").map { min($0, 20) }
                        ?? Double(attempt * attempt * 2)
                    try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    continue
                }
                if status == 403, !(error.errorDescription ?? "").contains("[") {
                    throw AppError("\(error.errorDescription ?? "Gemini error 403"). Google refused the Gemini API key. "
                                   + "Check in Google AI Studio that the key still exists and its project can use the Gemini API, "
                                   + "then save the current key in Settings.")
                }
                throw error
            }

            var parser = SSEParser()
            var assembler = GeminiTurnAssembler()
            for try await line in bytes.lines {
                guard let ev = parser.feed(line) else { continue }
                if let text = try assembler.handle(ev.data) { onText(text) }
            }
            let turn = try assembler.turn()
            client.onUsage?(turn.tokens)
            return turn
        }
    }
}

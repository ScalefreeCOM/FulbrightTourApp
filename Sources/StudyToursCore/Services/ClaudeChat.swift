import Foundation

// Bill's connection to Claude: the Messages API with streaming and tool use, over plain HTTPS (there is no
// official Swift SDK). Split into pure parts (request body, SSE parsing, turn assembly) that are tested with
// recorded streams, and a thin network part.

// MARK: - Request

enum ClaudeChatRequest {

    /// Beta for server-side refusal fallbacks (`fallbacks: "default"`).
    static let fallbackBeta = "server-side-fallback-2026-07-01"

    /// Models that accept `fallbacks: "default"`.
    static func supportsFallbacks(_ model: String) -> Bool {
        ["claude-fable-5-2", "claude-fable-5-1", "claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5"].contains(model)
    }

    /// Models that accept `role: "system"` messages inside `messages`. Others get the context folded into the
    /// preceding user message.
    static func supportsSystemMessages(_ model: String) -> Bool {
        ["claude-opus-5", "claude-opus-4-8", "claude-fable-", "claude-mythos-", "claude-sonnet-5-5", "claude-haiku-5-5"]
            .contains { model.hasPrefix($0) }
    }

    static func body(model: String, effort: String, system: String, messages: [AssistantMessage], tools: [ToolSpec],
                     stripThinking: Bool) -> [String: Any] {
        var b: [String: Any] = [
            "model": model,
            "max_tokens": 64000,
            "stream": true,
            "system": system,
            "messages": wireMessages(messages, model: model, stripThinking: stripThinking),
            "thinking": ["type": "adaptive"],
            "output_config": ["effort": effort],
            // Caches the stable prefix (system, tools, earlier turns) across the turns of a conversation.
            "cache_control": ["type": "ephemeral"],
        ]
        if !tools.isEmpty {
            b["tools"] = tools.map { t -> [String: Any] in
                ["name": t.name, "description": t.description, "input_schema": t.inputSchema.any,
                 // Long inputs (e.g. a document body) stream as they are written; the engine validates them.
                 "eager_input_streaming": true]
            }
        }
        if supportsFallbacks(model) { b["fallbacks"] = "default" }
        return b
    }

    static func beta(for model: String) -> String? { supportsFallbacks(model) ? fallbackBeta : nil }

    /// Converts the conversation into API messages. Assistant content is replayed exactly as received
    /// (thinking blocks included), because the API checks that earlier turns are unchanged.
    static func wireMessages(_ messages: [AssistantMessage], model: String, stripThinking: Bool) -> [[String: Any]] {
        let systemInline = supportsSystemMessages(model)
        var out: [[String: Any]] = []
        for m in messages {
            switch m.role {
            case .user:
                var content: [[String: Any]] = []
                for p in m.parts {
                    switch p {
                    case .text(let t) where !t.isEmpty:
                        content.append(["type": "text", "text": t])
                    case let .toolResult(id, c, isError):
                        var r: [String: Any] = ["type": "tool_result", "tool_use_id": id, "content": c]
                        if isError { r["is_error"] = true }
                        content.append(r)
                    default: break
                    }
                }
                if !content.isEmpty { out.append(["role": "user", "content": content]) }

            case .assistant:
                var content: [[String: Any]] = []
                for p in m.parts {
                    switch p {
                    case .text(let t):
                        content.append(["type": "text", "text": t])
                    case let .toolCall(id, name, args):
                        content.append(["type": "tool_use", "id": id, "name": name,
                                        "input": args.object.map { JSONValue.object($0).any } ?? [String: Any]()])
                    case .opaque(let block):
                        let type = block["type"]?.string
                        if type == GeminiChatRequest.rawKey { continue }   // another provider's raw reply
                        if stripThinking && (type == "thinking" || type == "redacted_thinking") { continue }
                        content.append(block.any as? [String: Any] ?? [:])
                    case .toolResult: break
                    }
                }
                if !content.isEmpty { out.append(["role": "assistant", "content": content]) }

            case .system:
                let text = m.text
                guard !text.isEmpty else { continue }
                if systemInline {
                    out.append(["role": "system", "content": text])
                } else if var last = out.last, last["role"] as? String == "user",
                          var content = last["content"] as? [[String: Any]] {
                    content.append(["type": "text", "text": "<app_context>\n\(text)\n</app_context>"])
                    last["content"] = content
                    out[out.count - 1] = last
                } else {
                    out.append(["role": "user", "content": [["type": "text", "text": "<app_context>\n\(text)\n</app_context>"]]])
                }
            }
        }
        return out
    }
}

// MARK: - Server-sent events

/// Splits the response stream into events. The API sends one `data:` line per event, so an event is complete
/// at its data line (`URLSession.AsyncBytes.lines` drops the blank separator lines).
struct SSEParser {
    private var eventName: String?

    mutating func feed(_ rawLine: String) -> (event: String, data: String)? {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        if line.isEmpty || line.hasPrefix(":") { return nil }
        if line.hasPrefix("event:") {
            eventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            return nil
        }
        if line.hasPrefix("data:") {
            var data = String(line.dropFirst(5))
            if data.hasPrefix(" ") { data.removeFirst() }
            let name = eventName ?? JSONValue.parse(data)["type"]?.string ?? "message"
            eventName = nil
            return (name, data)
        }
        return nil
    }
}

// MARK: - Turn assembly

/// Builds one model reply from stream events.
struct ClaudeTurnAssembler {
    private enum Block {
        case text(String)
        case toolUse(id: String, name: String, json: String)
        case thinking(thinking: String, signature: String)
        /// Kept and replayed as received: redacted thinking, fallback markers, unknown types.
        case raw(JSONValue)
    }

    private var blocks: [Int: Block] = [:]
    private(set) var stopReason: String?
    private(set) var model: String?
    private(set) var inputTokens = 0
    private(set) var outputTokens = 0
    private(set) var finished = false

    /// Handles one event; returns streamed answer text, if any.
    mutating func handle(event: String, data: String) throws -> String? {
        let d = JSONValue.parse(data)
        switch d["type"]?.string ?? event {
        case "message_start":
            let m = d["message"]
            model = m?["model"]?.string
            let u = m?["usage"]
            inputTokens = (u?["input_tokens"]?.int ?? 0) + (u?["cache_creation_input_tokens"]?.int ?? 0)
                + (u?["cache_read_input_tokens"]?.int ?? 0)
            outputTokens = u?["output_tokens"]?.int ?? 0

        case "content_block_start":
            guard let i = d["index"]?.int, let cb = d["content_block"] else { return nil }
            switch cb["type"]?.string {
            case "text":
                blocks[i] = .text(cb["text"]?.string ?? "")
                return cb["text"]?.string.flatMap { $0.isEmpty ? nil : $0 }
            case "tool_use":
                blocks[i] = .toolUse(id: cb["id"]?.string ?? "", name: cb["name"]?.string ?? "", json: "")
            case "thinking":
                blocks[i] = .thinking(thinking: cb["thinking"]?.string ?? "", signature: cb["signature"]?.string ?? "")
            default:
                blocks[i] = .raw(cb)
            }

        case "content_block_delta":
            guard let i = d["index"]?.int, let delta = d["delta"], let block = blocks[i] else { return nil }
            switch (delta["type"]?.string, block) {
            case ("text_delta", .text(let t)):
                let piece = delta["text"]?.string ?? ""
                blocks[i] = .text(t + piece)
                return piece.isEmpty ? nil : piece
            case let ("input_json_delta", .toolUse(id, name, json)):
                blocks[i] = .toolUse(id: id, name: name, json: json + (delta["partial_json"]?.string ?? ""))
            case let ("thinking_delta", .thinking(t, s)):
                blocks[i] = .thinking(thinking: t + (delta["thinking"]?.string ?? ""), signature: s)
            case let ("signature_delta", .thinking(t, s)):
                blocks[i] = .thinking(thinking: t, signature: s + (delta["signature"]?.string ?? ""))
            default:
                break   // citations and future delta types: not used by Bill
            }

        case "message_delta":
            if let r = d["delta"]?["stop_reason"]?.string { stopReason = r }
            if let o = d["usage"]?["output_tokens"]?.int { outputTokens = o }

        case "message_stop":
            finished = true

        case "error":
            let e = d["error"]
            let kind = e?["type"]?.string ?? "error"
            let msg = e?["message"]?.string ?? "unknown error"
            throw AppError(kind == "overloaded_error"
                           ? "Claude is overloaded at the moment. Please try again shortly."
                           : "Claude stopped with an error (\(kind)): \(msg)")
        default:
            break   // ping, content_block_stop
        }
        return nil
    }

    /// The complete reply. Throws if the stream ended before the message was finished.
    func turn() throws -> ChatTurn {
        guard finished || stopReason != nil else { throw AppError("Claude's answer was interrupted. Please try again.") }
        var parts: [ChatPart] = blocks.keys.sorted().map { i in
            switch blocks[i]! {
            case .text(let t): return .text(t)
            case let .toolUse(id, name, json):
                let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
                // Unparseable input stays a string; the engine answers it with INVALID_JSON instead of running.
                return .toolCall(id: id, name: name, arguments: trimmed.isEmpty ? .object([:]) : JSONValue.parse(trimmed))
            case let .thinking(t, s): return .opaque(["type": "thinking", "thinking": .string(t), "signature": .string(s)])
            case .raw(let v): return .opaque(v)
            }
        }
        // After a refusal fallback mid-answer, the declined part before the last `fallback` marker keeps only its
        // text; its thinking and tool calls must not be replayed (and its tool calls never run).
        if let boundary = parts.lastIndex(where: { if case .opaque(let v) = $0 { return v["type"] == "fallback" }; return false }) {
            parts = parts.enumerated().filter { i, p in
                guard i < boundary else { return true }
                switch p {
                case .text: return true
                case .opaque(let v): return v["type"] == "fallback"
                default: return false
                }
            }.map(\.element)
        }
        let stop: ChatStopReason
        switch stopReason {
        case "tool_use": stop = .toolCalls
        case "refusal": stop = .refused
        case "max_tokens", "model_context_window_exceeded": stop = .truncated
        default: stop = .done   // end_turn, stop_sequence, pause_turn
        }
        return ChatTurn(parts: parts, stop: stop, tokens: inputTokens + outputTokens)
    }
}

// MARK: - Provider

/// Claude as Bill's chat model. One instance per conversation.
public final class ClaudeChatProvider: ChatProvider, @unchecked Sendable {
    private let client: ClaudeClient
    private let session: URLSession
    private let lock = NSLock()
    private var _stripThinking = false

    public init(client: ClaudeClient, session: URLSession = .shared) {
        self.client = client
        self.session = session
    }

    /// Set after the API rejected replayed reasoning (e.g. a conversation saved by an older app version).
    /// From then on this conversation is sent without thinking blocks.
    var stripThinking: Bool {
        get { lock.withLock { _stripThinking } }
        set { lock.withLock { _stripThinking = newValue } }
    }

    public func send(system: String, messages: [AssistantMessage], tools: [ToolSpec],
                     onText: @escaping @Sendable (String) -> Void) async throws -> ChatTurn {
        do {
            return try await stream(system: system, messages: messages, tools: tools, onText: onText)
        } catch let e as APIError where Self.isThinkingBindingError(e) && !stripThinking {
            // The API checks that replayed reasoning belongs to an unchanged conversation. If it doesn't,
            // continue without the saved reasoning (the documented one-time recovery).
            stripThinking = true
            return try await stream(system: system, messages: messages, tools: tools, onText: onText)
        }
    }

    static func isThinkingBindingError(_ e: APIError) -> Bool {
        e.status == 400 && e.body.contains("thinking") && e.body.contains("signature")
    }

    private func stream(system: String, messages: [AssistantMessage], tools: [ToolSpec],
                        onText: @escaping @Sendable (String) -> Void) async throws -> ChatTurn {
        let model = client.settings.model
        let body = ClaudeChatRequest.body(model: model, effort: client.settings.effort, system: system,
                                          messages: messages, tools: tools, stripThinking: stripThinking)
        let req = try client.urlRequest("messages", method: "POST", body: body,
                                        beta: ClaudeChatRequest.beta(for: model), timeout: 600)

        var attempt = 0
        while true {
            try Task.checkCancellation()
            let (bytes, response) = try await session.bytes(for: req)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            if status != 200 {
                var data = Data()
                for try await b in bytes {
                    data.append(b)
                    if data.count > 200_000 { break }
                }
                let error = APIError(service: "Claude", status: status, body: String(decoding: data, as: UTF8.self))
                // Rate limits and overloads before any output: wait and try again, at most twice.
                if [429, 500, 502, 503, 504, 529].contains(status) && attempt < 2 {
                    attempt += 1
                    let wait = Double(http?.value(forHTTPHeaderField: "retry-after") ?? "").map { min($0, 20) }
                        ?? Double(attempt * attempt * 2)
                    try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    continue
                }
                throw error
            }

            var parser = SSEParser()
            var assembler = ClaudeTurnAssembler()
            for try await line in bytes.lines {
                guard let ev = parser.feed(line) else { continue }
                if let text = try assembler.handle(event: ev.event, data: ev.data) { onText(text) }
                if assembler.finished { break }
            }
            let turn = try assembler.turn()
            client.onUsage?(turn.tokens)
            return turn
        }
    }
}

import Foundation

/// What the chat window hears while Bill answers.
public enum ChatEvent: Sendable {
    /// Streamed answer text.
    case textDelta(String)
    /// A message was added to the conversation (Bill's reply, or the tool results sent back).
    case message(AssistantMessage)
    case toolStarted(id: String, name: String)
    case toolFinished(id: String, name: String, summary: String, links: [ToolLink], isError: Bool)
}

/// The read-only switch as the app holds it: read-only until the user switches it in Bill's pane. Thread-safe,
/// so the engine can read it while the user flips it. Only the app's UI should call `set`.
public final class ChangePermission: @unchecked Sendable {
    private let lock = NSLock()
    private var allowed = false
    public init() {}
    public var allowsChanges: Bool { lock.withLock { allowed } }
    public func set(_ allowsChanges: Bool) { lock.withLock { allowed = allowsChanges } }
}

/// How a reply ended.
public enum ChatEnd: Equatable, Sendable {
    case completed
    case cancelled
    /// Bill used the maximum number of tool rounds for one message.
    case roundLimit
    case refused
    case truncated
    case failed(String)
}

public struct ChatOutcome: Sendable {
    /// Messages added to the conversation, in order. Always leaves the history valid for the next request:
    /// every tool call has a result.
    public var messages: [AssistantMessage]
    public var end: ChatEnd
    public var tokens: Int
}

/// The tool loop: ask the model, run the tools it asks for (write tools only after approval), send the results
/// back, until the model is done. No UI and no network of its own, so it is tested with a scripted provider.
public struct ChatEngine: Sendable {
    public var provider: any ChatProvider
    public var registry: ToolRegistry
    public var log: AssistantLog?
    public var chatId: UUID
    /// The program selected when the message was sent. Reads are unrestricted; changes are only allowed to
    /// records of this program (checked in Swift before the user is asked). Nil = no changes at all.
    public var scope: ProgramScope?
    /// Model requests per user message.
    public var maxRounds = 15
    /// Longer tool results are cut, with a note asking the model to narrow the request.
    public var maxResultCharacters = 30_000
    /// Masks passport-like numbers. Applied to the free text in tool results (`sanitizeText`) and to everything
    /// logged.
    public var sanitize: @Sendable (String) -> String = Assistant.redact
    /// The read-only switch. Read at the moment a change would be planned and again right before it runs, so
    /// switching back to read-only stops changes that are still waiting. Only the user sets it (in the Bill
    /// window); no tool can. Read-only unless the app says otherwise.
    public var allowsChanges: @Sendable () -> Bool
    /// Asks the user. Return `.rejected` if the chat is stopped while waiting.
    public var approve: @Sendable (_ tool: String, _ plan: ActionPlan) async -> ApprovalDecision
    public var onEvent: @Sendable (ChatEvent) -> Void

    public init(provider: any ChatProvider, registry: ToolRegistry, scope: ProgramScope?, log: AssistantLog? = nil,
                chatId: UUID = UUID(),
                allowsChanges: @escaping @Sendable () -> Bool = { false },
                approve: @escaping @Sendable (_ tool: String, _ plan: ActionPlan) async -> ApprovalDecision,
                onEvent: @escaping @Sendable (ChatEvent) -> Void = { _ in }) {
        self.provider = provider; self.registry = registry; self.scope = scope; self.log = log; self.chatId = chatId
        self.allowsChanges = allowsChanges; self.approve = approve; self.onEvent = onEvent
    }

    /// Applies `sanitize` to the free text of a result — string values containing whitespace (mail bodies, document
    /// text, notes). Single tokens (record ids, links, email addresses, dates) are left intact: masking them would
    /// hide the ids the model needs to act on records. Passport fields never reach a result in the first place
    /// (`SalesforceGuard`).
    static func sanitizeText(_ v: JSONValue, _ sanitize: (String) -> String) -> JSONValue {
        switch v {
        case .string(let s) where s.contains(where: \.isWhitespace): return .string(sanitize(s))
        case .object(let o): return .object(o.mapValues { sanitizeText($0, sanitize) })
        case .array(let a): return .array(a.map { sanitizeText($0, sanitize) })
        default: return v
        }
    }

    static let readOnlyResult: JSONValue = [
        "error": "read_only_mode",
        "note": "Bill is in read-only mode, so nothing was changed. Only the user can allow changes, with the switch in Bill's pane; you cannot switch it. If the change is wanted, describe it and ask the user to allow changes, then try again.",
    ]

    /// Answers the last user message of `history`.
    public func respond(system: String, history: [AssistantMessage]) async -> ChatOutcome {
        let tools = registry.tools
        var messages = history
        var added: [AssistantMessage] = []
        var tokens = 0

        func add(_ m: AssistantMessage) {
            messages.append(m); added.append(m); onEvent(.message(m))
        }
        func outcome(_ end: ChatEnd) -> ChatOutcome { ChatOutcome(messages: added, end: end, tokens: tokens) }

        for _ in 0..<maxRounds {
            if Task.isCancelled { return outcome(.cancelled) }
            let turn: ChatTurn
            do {
                turn = try await provider.send(system: system, messages: messages, tools: tools.map(\.spec),
                                               onText: { [onEvent] in onEvent(.textDelta($0)) })
            } catch is CancellationError {
                return outcome(.cancelled)
            } catch let e as URLError where e.code == .cancelled {
                return outcome(.cancelled)
            } catch {
                return outcome(.failed(error.localizedDescription))
            }
            tokens += turn.tokens

            // A cut-off reply may hold incomplete tool calls; keep only its text so the history stays valid.
            var parts = turn.parts
            if turn.stop == .truncated || turn.stop == .refused {
                parts = parts.filter { if case .toolCall = $0 { return false }; return true }
            }
            let reply = AssistantMessage(role: .assistant, parts: parts)
            if !parts.isEmpty { add(reply) }

            let calls = reply.toolCalls
            switch turn.stop {
            case .refused: return outcome(.refused)
            case .truncated: return outcome(.truncated)
            case .done where calls.isEmpty, .toolCalls where calls.isEmpty: return outcome(.completed)
            case .done, .toolCalls: break
            }

            var results: [ChatPart] = []
            var cancelled = false
            for call in calls {
                if cancelled || Task.isCancelled {
                    cancelled = true
                    results.append(.toolResult(id: call.id, content: #"{"error":"Stopped by the user before this ran."}"#, isError: true))
                    continue
                }
                results.append(await execute(id: call.id, name: call.name, arguments: call.arguments))
            }
            add(AssistantMessage(role: .user, parts: results))
            if cancelled || Task.isCancelled { return outcome(.cancelled) }
        }
        return outcome(.roundLimit)
    }

    // MARK: Tools

    private func execute(id: String, name: String, arguments: JSONValue) async -> ChatPart {
        onEvent(.toolStarted(id: id, name: name))
        let args = sanitize(arguments.jsonString)

        func finish(_ content: JSONValue, summary: String, links: [ToolLink] = [], isError: Bool) async -> ChatPart {
            onEvent(.toolFinished(id: id, name: name, summary: summary, links: links, isError: isError))
            await log?.record(chatId: chatId, isError ? .error : .result, tool: name, summary: sanitize(summary))
            return .toolResult(id: id, content: cap(Self.sanitizeText(content, sanitize).jsonString), isError: isError)
        }

        guard let tool = registry.tool(named: name) else {
            return await finish(["error": .string("Unknown tool \(name).")], summary: "Unknown tool \(name)", isError: true)
        }
        if let owner = registry.owner(ofTool: name), !owner.isConnected {
            return await finish(["error": .string("\(owner.displayName) is not connected. The user can connect it in Settings.")],
                                summary: "\(owner.displayName) is not connected", isError: true)
        }
        if let problem = Self.argumentProblem(arguments, schema: tool.spec.inputSchema) {
            return await finish(problem, summary: "Invalid arguments for \(name)", isError: true)
        }
        await log?.record(chatId: chatId, .toolCall, tool: name, arguments: args)

        do {
            var approved: ActionPlan?
            if tool.spec.kind == .write {
                guard allowsChanges() else {
                    return await finish(Self.readOnlyResult, summary: "Not changed: read-only mode", isError: true)
                }
                guard let makePlan = tool.plan else { throw AppError("This tool cannot describe its change.") }
                let plan = try await makePlan(arguments, scope)
                await log?.record(chatId: chatId, .plan, tool: name, summary: sanitize(Self.describe(plan)))
                let violations = try await registry.scopeViolations(of: plan, in: scope)
                guard violations.isEmpty else {
                    let program = scope.map { "\"\($0.programName)\"" } ?? "none"
                    return await finish(["error": "outside_selected_program",
                                         "selected_program": .string(program),
                                         "reasons": .array(violations.map { .string($0) }),
                                         "note": "Only records of the selected program can be changed; everything else is read-only. To change another program, the user must select it in the app first."],
                                        summary: "Blocked: outside the selected program (\(violations.count) record\(violations.count == 1 ? "" : "s"))",
                                        isError: true)
                }
                let decision = Task.isCancelled ? .rejected : await approve(name, plan)
                await log?.record(chatId: chatId, .decision, tool: name, decision: decision)
                guard decision == .approved else {
                    return await finish(["status": "rejected_by_user",
                                         "note": "The user declined this change. Do not retry it unless asked."],
                                        summary: "Declined: \(plan.title)", isError: false)
                }
                guard allowsChanges() else {   // switched to read-only while the card was open
                    return await finish(Self.readOnlyResult, summary: "Not changed: read-only mode", isError: true)
                }
                approved = plan
            }
            let out = try await tool.run(arguments, approved, scope: scope)
            return await finish(out.content, summary: out.summary, links: out.links, isError: false)
        } catch is CancellationError {
            return await finish(["error": "Stopped by the user."], summary: "Stopped", isError: true)
        } catch {
            let msg = error.localizedDescription
            return await finish(["error": .string(msg)], summary: msg, isError: true)
        }
    }

    /// Basic check before a tool runs: arguments must be an object with every required key. Tool inputs stream
    /// unvalidated (eager streaming), so unparseable or cut-off input is caught here and sent back to Claude.
    static func argumentProblem(_ args: JSONValue, schema: JSONValue) -> JSONValue? {
        guard let obj = args.object else {
            let raw = args.string ?? args.jsonString
            return ["INVALID_JSON": .string(raw), "note": "The tool input was not a JSON object. Send the call again."]
        }
        let required = schema["required"]?.array?.compactMap(\.string) ?? []
        let missing = required.filter { obj[$0] == nil || obj[$0] == .null }
        guard missing.isEmpty else {
            return ["error": .string("Missing required argument(s): \(missing.joined(separator: ", ")).")]
        }
        return nil
    }

    func cap(_ s: String) -> String {
        guard s.count > maxResultCharacters else { return s }
        return String(s.prefix(maxResultCharacters))
            + "\n[Result truncated after \(maxResultCharacters) characters. Narrow the request (fewer fields, a filter or a LIMIT) to see the rest.]"
    }

    /// One line for the log: title plus the changed records.
    static func describe(_ p: ActionPlan) -> String {
        let rows = p.rows.prefix(50).map { r -> String in
            var s = "\(r.object) \(r.record)"
            if let f = r.field { s += ".\(f)" }
            if r.old != nil || r.new != nil { s += ": \(r.old ?? "—") → \(r.new ?? "—")" }
            return s
        }
        let more = p.rows.count > 50 ? ["… \(p.rows.count - 50) more"] : []
        return ([p.title] + rows + more).joined(separator: "; ")
    }
}

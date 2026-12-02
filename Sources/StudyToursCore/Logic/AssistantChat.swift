import Foundation

// Provider-neutral chat model for Bill, the assistant. Claude is the first provider; others plug in behind
// `ChatProvider`. Everything here is Codable so the one saved conversation can be written to disk.

// MARK: - JSON values

/// A JSON value that is Sendable and Codable — tool arguments, tool schemas and provider-specific blocks.
public enum JSONValue: Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    /// Converts the result of `JSONSerialization` (or a literal dictionary) into a JSONValue.
    public init(any value: Any?) {
        switch value {
        case nil, is NSNull: self = .null
        case let v as JSONValue: self = v
        case let s as String: self = .string(s)
        // Swift Bool/Int/Double and Foundation numbers all bridge to NSNumber; CFBoolean tells booleans apart.
        case let n as NSNumber: self = CFGetTypeID(n) == CFBooleanGetTypeID() ? .bool(n.boolValue) : .number(n.doubleValue)
        case let a as [Any?]: self = .array(a.map { JSONValue(any: $0) })
        case let a as [Any]: self = .array(a.map { JSONValue(any: $0) })
        case let o as [String: Any?]: self = .object(o.mapValues { JSONValue(any: $0) })
        case let o as [String: Any]: self = .object(o.mapValues { JSONValue(any: $0) })
        default: self = .string(String(describing: value!))
        }
    }

    /// The value as Foundation types, for `JSONSerialization`.
    public var any: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n): return n.rounded() == n && abs(n) < 1e15 ? Int(n) as Any : n
        case .string(let s): return s
        case .array(let a): return a.map(\.any)
        case .object(let o): return o.mapValues(\.any)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var int: Int? { if case .number(let n) = self { return Int(exactly: n.rounded()) }; return nil }
    public var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    public var object: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }

    /// Compact JSON text with sorted keys (stable for logs and tests).
    public var jsonString: String {
        let obj = any
        guard JSONSerialization.isValidJSONObject(obj),
              let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            // fragments (string, number …)
            let d = try? JSONSerialization.data(withJSONObject: [obj], options: [.withoutEscapingSlashes])
            let s = d.flatMap { String(data: $0, encoding: .utf8) } ?? "null"
            return String(s.dropFirst().dropLast())
        }
        return String(data: d, encoding: .utf8) ?? "null"
    }

    /// Parses JSON text; invalid text becomes `.string(text)`.
    public static func parse(_ text: String) -> JSONValue {
        guard let d = text.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed]) else { return .string(text) }
        return JSONValue(any: o)
    }
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
                     ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral v: String) { self = .string(v) }
    public init(integerLiteral v: Int) { self = .number(Double(v)) }
    public init(booleanLiteral v: Bool) { self = .bool(v) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
    public init(nilLiteral: ()) { self = .null }
}

// MARK: - Messages

public enum ChatRole: String, Codable, Sendable {
    case user, assistant
    /// Context from the app (date, selected program …), appended after a user message whenever it changes.
    /// The top-level system prompt and the tool list stay unchanged for the whole conversation, so Claude's
    /// saved reasoning stays valid (the API rejects replayed thinking after an edit to the earlier prompt).
    case system
}

/// One piece of a message. Tool results travel in a user message, as the Claude API expects.
public enum ChatPart: Codable, Hashable, Sendable {
    case text(String)
    /// The model asks to run a tool.
    case toolCall(id: String, name: String, arguments: JSONValue)
    /// What the app sends back for a tool call. `content` is JSON text.
    case toolResult(id: String, content: String, isError: Bool)
    /// A provider-specific block (e.g. Claude thinking) that must be sent back unchanged and is never shown.
    case opaque(JSONValue)
}

public struct AssistantMessage: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var role: ChatRole
    public var parts: [ChatPart]
    public var date: Date

    public init(id: UUID = UUID(), role: ChatRole, parts: [ChatPart], date: Date = Date()) {
        self.id = id; self.role = role; self.parts = parts; self.date = date
    }

    public static func user(_ text: String) -> AssistantMessage { AssistantMessage(role: .user, parts: [.text(text)]) }
    public static func context(_ text: String) -> AssistantMessage { AssistantMessage(role: .system, parts: [.text(text)]) }

    /// The visible text of the message.
    public var text: String {
        parts.compactMap { if case .text(let t) = $0 { return t }; return nil }.joined()
    }

    public var toolCalls: [(id: String, name: String, arguments: JSONValue)] {
        parts.compactMap { if case let .toolCall(id, name, args) = $0 { return (id, name, args) }; return nil }
    }
}

// MARK: - Provider

public enum ChatStopReason: String, Codable, Sendable {
    /// The model finished its answer.
    case done
    /// The model wants tools to run.
    case toolCalls
    /// A safety filter declined.
    case refused
    /// The answer hit the output limit.
    case truncated
}

/// One reply of the model.
public struct ChatTurn: Sendable {
    public var parts: [ChatPart]
    public var stop: ChatStopReason
    public var tokens: Int
    public init(parts: [ChatPart], stop: ChatStopReason, tokens: Int = 0) {
        self.parts = parts; self.stop = stop; self.tokens = tokens
    }
}

/// A chat model with tool use. Implementations stream text through `onText` and return the complete reply.
public protocol ChatProvider: Sendable {
    func send(system: String, messages: [AssistantMessage], tools: [ToolSpec],
              onText: @escaping @Sendable (String) -> Void) async throws -> ChatTurn
}

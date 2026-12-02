import Foundation

// Tools and integrations for Bill. Each external service (Salesforce, Google, later Stripe …) is one
// `AssistantIntegration` that brings its own tools; the engine, window, approval card and log don't change.

// MARK: - Tool description

public enum ToolKind: String, Codable, Sendable {
    /// Runs at once (lookups).
    case read
    /// Changes something: the user approves an `ActionPlan` first.
    case write
}

/// What the model sees of a tool.
public struct ToolSpec: Hashable, Sendable {
    /// `<integration>_<action>`, e.g. `salesforce_query`. Letters, digits and underscores only.
    public var name: String
    public var description: String
    /// JSON Schema of the arguments (an object schema).
    public var inputSchema: JSONValue
    public var kind: ToolKind

    public init(name: String, description: String, inputSchema: JSONValue, kind: ToolKind) {
        self.name = name; self.description = description; self.inputSchema = inputSchema; self.kind = kind
    }

    /// Tool names the providers accept.
    public static func isValidName(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 64 && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }
}

// MARK: - Approval

/// One line of the approval card: which record and field changes, from what to what.
public struct ChangeRow: Codable, Hashable, Sendable {
    public var object: String
    public var record: String
    public var field: String?
    public var old: String?
    public var new: String?

    public init(object: String, record: String, field: String? = nil, old: String? = nil, new: String? = nil) {
        self.object = object; self.record = record; self.field = field; self.old = old; self.new = new
    }
}

/// What a write tool is about to do. Shown on the approval card; passed to `run` after approval so the
/// change is exactly what the user saw.
public struct ActionPlan: Codable, Hashable, Sendable {
    /// Card title in Bill's voice, e.g. "May I proceed to update 3 host visits?"
    public var title: String
    public var rows: [ChangeRow]
    public var warnings: [String]
    /// Whatever `run` needs (resolved ids, old values …). Not shown.
    public var payload: JSONValue

    public init(title: String, rows: [ChangeRow] = [], warnings: [String] = [], payload: JSONValue = .null) {
        self.title = title; self.rows = rows; self.warnings = warnings; self.payload = payload
    }
}

public enum ApprovalDecision: String, Codable, Sendable {
    case approved, rejected
}

// MARK: - Tool output

/// A link the chat shows below a tool line (Salesforce record, Drive file …).
public struct ToolLink: Codable, Hashable, Sendable {
    public var title: String
    public var url: String
    public init(title: String, url: String) { self.title = title; self.url = url }
}

public struct ToolOutput: Sendable {
    /// Sent to the model.
    public var content: JSONValue
    /// One line for the chat and the log, e.g. "Queried Opportunity — 12 records".
    public var summary: String
    public var links: [ToolLink]

    public init(content: JSONValue, summary: String, links: [ToolLink] = []) {
        self.content = content; self.summary = summary; self.links = links
    }
}

// MARK: - Tool

public struct AssistantTool: Sendable {
    public var spec: ToolSpec
    /// Write tools: describes the change for the approval card. May read data (e.g. current values).
    public var plan: (@Sendable (JSONValue) async throws -> ActionPlan)?
    /// Runs the tool. Write tools receive the approved plan.
    public var run: @Sendable (JSONValue, ActionPlan?) async throws -> ToolOutput

    public init(spec: ToolSpec,
                plan: (@Sendable (JSONValue) async throws -> ActionPlan)? = nil,
                run: @escaping @Sendable (JSONValue, ActionPlan?) async throws -> ToolOutput) {
        self.spec = spec; self.plan = plan; self.run = run
    }

    public static func read(_ name: String, _ description: String, schema: JSONValue,
                            run: @escaping @Sendable (JSONValue) async throws -> ToolOutput) -> AssistantTool {
        AssistantTool(spec: ToolSpec(name: name, description: description, inputSchema: schema, kind: .read),
                      run: { args, _ in try await run(args) })
    }

    public static func write(_ name: String, _ description: String, schema: JSONValue,
                             plan: @escaping @Sendable (JSONValue) async throws -> ActionPlan,
                             run: @escaping @Sendable (JSONValue, ActionPlan) async throws -> ToolOutput) -> AssistantTool {
        AssistantTool(spec: ToolSpec(name: name, description: description, inputSchema: schema, kind: .write),
                      plan: plan,
                      run: { args, p in
                          guard let p else { throw AppError("This change was not approved.") }
                          return try await run(args, p)
                      })
    }
}

// MARK: - Integration

/// One external service. Tools of a disconnected integration are not offered to the model.
public protocol AssistantIntegration: Sendable {
    /// Short lowercase id, also the tool name prefix: "salesforce", "google".
    var id: String { get }
    var displayName: String { get }
    var isConnected: Bool { get }
    /// Context for the system prompt: vocabulary, object names, conventions.
    var systemNotes: String { get }
    var tools: [AssistantTool] { get }
}

/// The integrations Bill can use.
public struct ToolRegistry: Sendable {
    public var integrations: [any AssistantIntegration]

    public init(_ integrations: [any AssistantIntegration]) { self.integrations = integrations }

    public var connected: [any AssistantIntegration] { integrations.filter(\.isConnected) }

    /// Tools offered to the model (connected integrations only).
    public var tools: [AssistantTool] { connected.flatMap(\.tools) }

    public func tool(named name: String) -> AssistantTool? { tools.first { $0.spec.name == name } }

    /// Problems in the tool definitions: invalid or duplicate names, names without the integration prefix.
    /// Checked by tests so a new integration can't silently break the tool list.
    public func validationErrors() -> [String] {
        var errors: [String] = []
        var seen = Set<String>()
        for i in integrations {
            for t in i.tools {
                let n = t.spec.name
                if !ToolSpec.isValidName(n) { errors.append("\(n): invalid tool name") }
                if !n.hasPrefix(i.id + "_") { errors.append("\(n): should start with \(i.id)_") }
                if !seen.insert(n).inserted { errors.append("\(n): duplicate tool name") }
                if t.spec.kind == .write && t.plan == nil { errors.append("\(n): write tool without a plan") }
                if t.spec.inputSchema["type"]?.string != "object" { errors.append("\(n): input schema must be an object") }
            }
        }
        return errors
    }
}

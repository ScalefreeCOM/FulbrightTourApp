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

// MARK: - Program scope

/// The program selected in the app. Bill may read anything (except blocked personal data), but may only change
/// records that belong to this program. To change another program, the user selects it in the app.
public struct ProgramScope: Codable, Hashable, Sendable {
    /// Salesforce Campaign id of the program.
    public var programId: String
    public var programName: String
    /// The program's Google Drive folder, if it has one.
    public var driveFolderId: String?

    public init(programId: String, programName: String, driveFolderId: String? = nil) {
        self.programId = programId; self.programName = programName; self.driveFolderId = driveFolderId
    }
}

/// A record a write tool will change. Every write plan lists all of them; the engine asks the owning
/// integration whether each one belongs to the selected program before the user is even asked.
public enum RecordTarget: Codable, Hashable, Sendable {
    /// An existing record that will be updated or deleted.
    case existing(system: String, object: String, id: String)
    /// A record that will be created, with the fields that tie it to a program (e.g. CampaignId, parent folder).
    case new(system: String, object: String, fields: JSONValue)

    /// The integration id that owns the record ("salesforce", "google").
    public var system: String {
        switch self { case .existing(let s, _, _), .new(let s, _, _): return s }
    }

    public var label: String {
        switch self {
        case let .existing(_, object, id): return "\(object) \(id)"
        case let .new(_, object, _): return "new \(object)"
        }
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
    /// Every record the change touches. Must not be empty; `run` must only change these records.
    public var targets: [RecordTarget]
    /// Whatever `run` needs (resolved ids, old values …). Not shown.
    public var payload: JSONValue

    public init(title: String, rows: [ChangeRow] = [], warnings: [String] = [], targets: [RecordTarget],
                payload: JSONValue = .null) {
        self.title = title; self.rows = rows; self.warnings = warnings; self.targets = targets; self.payload = payload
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
    /// Receives the selected program (nil if none), for tools that act on it without a target argument.
    public var plan: (@Sendable (JSONValue, ProgramScope?) async throws -> ActionPlan)?
    /// Runs the tool. Write tools receive the approved plan; every tool receives the selected program (nil if none).
    public var perform: @Sendable (JSONValue, ActionPlan?, ProgramScope?) async throws -> ToolOutput

    public init(spec: ToolSpec,
                plan: (@Sendable (JSONValue, ProgramScope?) async throws -> ActionPlan)? = nil,
                run: @escaping @Sendable (JSONValue, ActionPlan?, ProgramScope?) async throws -> ToolOutput) {
        self.spec = spec; self.plan = plan; self.perform = run
    }

    public init(spec: ToolSpec,
                plan: (@Sendable (JSONValue, ProgramScope?) async throws -> ActionPlan)? = nil,
                run: @escaping @Sendable (JSONValue, ActionPlan?) async throws -> ToolOutput) {
        self.init(spec: spec, plan: plan, run: { a, p, _ in try await run(a, p) })
    }

    public func run(_ args: JSONValue, _ plan: ActionPlan?, scope: ProgramScope? = nil) async throws -> ToolOutput {
        try await perform(args, plan, scope)
    }

    public static func read(_ name: String, _ description: String, schema: JSONValue,
                            run: @escaping @Sendable (JSONValue) async throws -> ToolOutput) -> AssistantTool {
        read(name, description, schema: schema, scopedRun: { args, _ in try await run(args) })
    }

    /// A read tool that uses the selected program (e.g. as a default).
    public static func read(_ name: String, _ description: String, schema: JSONValue,
                            scopedRun: @escaping @Sendable (JSONValue, ProgramScope?) async throws -> ToolOutput) -> AssistantTool {
        AssistantTool(spec: ToolSpec(name: name, description: description, inputSchema: schema, kind: .read),
                      run: { args, _, scope in try await scopedRun(args, scope) })
    }

    public static func write(_ name: String, _ description: String, schema: JSONValue,
                             plan: @escaping @Sendable (JSONValue) async throws -> ActionPlan,
                             run: @escaping @Sendable (JSONValue, ActionPlan) async throws -> ToolOutput) -> AssistantTool {
        write(name, description, schema: schema, scopedPlan: { args, _ in try await plan(args) }, run: run)
    }

    /// A write tool whose plan uses the selected program.
    public static func write(_ name: String, _ description: String, schema: JSONValue,
                             scopedPlan: @escaping @Sendable (JSONValue, ProgramScope?) async throws -> ActionPlan,
                             run: @escaping @Sendable (JSONValue, ActionPlan) async throws -> ToolOutput) -> AssistantTool {
        AssistantTool(spec: ToolSpec(name: name, description: description, inputSchema: schema, kind: .write),
                      plan: scopedPlan,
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
    /// For each target of this system that does NOT belong to the selected program, a reason the user can read
    /// ("Opportunity 006… belongs to program 2026.09 Brussels Study Tour"). Empty = all in scope.
    /// Must fail closed: a record whose program can't be determined is out of scope.
    func scopeViolations(_ targets: [RecordTarget], in scope: ProgramScope) async throws -> [String]
}

public extension AssistantIntegration {
    /// Default for integrations without scope rules: nothing may be changed.
    func scopeViolations(_ targets: [RecordTarget], in scope: ProgramScope) async throws -> [String] {
        targets.map { "\($0.label): \(displayName) has no rules for changing records yet" }
    }
}

/// The integrations Bill can use.
public struct ToolRegistry: Sendable {
    public var integrations: [any AssistantIntegration]

    public init(_ integrations: [any AssistantIntegration]) { self.integrations = integrations }

    /// The base integrations plus those optional ones whose id is in `enabled` (order kept). Optional integrations
    /// (e.g. LinkedIn) exist only where set up; a conversation keeps the set it started with, so its tool list
    /// never changes.
    public init(_ base: [any AssistantIntegration], optional: [any AssistantIntegration], enabled: [String]) {
        self.integrations = base + optional.filter { enabled.contains($0.id) }
    }

    /// Whether a system is part of this registry and connected right now — for features that exist only with it.
    public func has(_ id: String) -> Bool { integration(id: id) != nil }

    public var connected: [any AssistantIntegration] { integrations.filter(\.isConnected) }

    /// Tools offered to the model: those of every registered integration, connected or not. The list must stay
    /// the same for the whole conversation (changing it invalidates Claude's saved reasoning); which systems
    /// are connected right now goes into the context note, and a call to a disconnected one returns an error.
    public var tools: [AssistantTool] { integrations.flatMap(\.tools) }

    public func tool(named name: String) -> AssistantTool? { tools.first { $0.spec.name == name } }

    /// Whether a finished call of this tool may have changed data the app is showing (unknown tools count as changes).
    public func mayChangeData(tool name: String) -> Bool { tool(named: name)?.spec.kind != .read }

    /// The integration a tool belongs to (by name prefix).
    public func owner(ofTool name: String) -> (any AssistantIntegration)? {
        integrations.first { name.hasPrefix($0.id + "_") }
    }

    public func integration(id: String) -> (any AssistantIntegration)? { connected.first { $0.id == id } }

    /// Reasons why a plan may not run in this scope. Empty = allowed. Fails closed: no program selected, a plan
    /// without targets, or a target of an unknown or disconnected system are all violations.
    public func scopeViolations(of plan: ActionPlan, in scope: ProgramScope?) async throws -> [String] {
        guard let scope else {
            return ["No program is selected in the app. Changes are only possible for the selected program."]
        }
        guard !plan.targets.isEmpty else { return ["The change does not say which records it touches."] }
        var reasons: [String] = []
        let bySystem = Dictionary(grouping: plan.targets, by: \.system)
        for system in bySystem.keys.sorted() {
            let targets = bySystem[system]!
            guard let i = integration(id: system) else {
                reasons += targets.map { "\($0.label): \(system) is not connected" }
                continue
            }
            reasons += try await i.scopeViolations(targets, in: scope)
        }
        return reasons
    }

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

import Foundation

// Bill's PandaDoc tools: look up documents (open), send a draft for signature (a change: read-only switch,
// approval, and only documents of the selected program's host visits).

/// The PandaDoc calls the integration needs. `PandaDocClient` implements it; tests use a fake.
public protocol PandaDocAPI: Sendable {
    /// `{results: [{id, name, status, date_created, date_modified}]}`.
    func listDocuments(query: String?, opportunityId: String?) async throws -> JSONValue
    /// `{id, name, status, recipients: [...], metadata: {...}, tags: [...], date_created, date_sent, date_completed}`.
    func documentDetails(_ id: String) async throws -> JSONValue
    func sendDocument(_ id: String, subject: String, message: String) async throws
}

extension PandaDocClient: PandaDocAPI {
    public func listDocuments(query: String?, opportunityId: String?) async throws -> JSONValue {
        JSONValue(any: try await listDocuments(query: query, metadata: opportunityId.map { ["salesforce_opportunity_id": $0] } ?? [:]))
    }
    public func documentDetails(_ id: String) async throws -> JSONValue { JSONValue(any: try await details(id)) }
    public func sendDocument(_ id: String, subject: String, message: String) async throws {
        try await send(id, subject: subject, message: message)
    }
}

public struct PandaDocIntegration: AssistantIntegration {
    public let id = "pandadoc"
    public let displayName = "PandaDoc"
    let api: any PandaDocAPI
    /// For the scope check: a document belongs to the program through its host visit
    /// (metadata `salesforce_opportunity_id`). Without Salesforce nothing can be sent.
    let salesforce: (any SalesforceAPI)?
    let connected: @Sendable () -> Bool

    public init(api: any PandaDocAPI, salesforce: (any SalesforceAPI)?, isConnected: @escaping @Sendable () -> Bool) {
        self.api = api; self.salesforce = salesforce; self.connected = isConnected
    }

    public var isConnected: Bool { connected() }

    static let opportunityKey = "salesforce_opportunity_id"

    public var systemNotes: String {
        """
        PandaDoc: e-signatures, mainly the invitation letters (tag "invitation-letter"), which the app creates from \
        the letter Doc and which two teammates sign. Each letter's metadata holds the host visit \
        (\(Self.opportunityKey) = Opportunity id). Statuses: document.draft (not sent), document.sent, \
        document.viewed, document.completed (signed), document.declined, document.voided. pandadoc_send sends a \
        draft for signature; documents are created in the app, not by Bill.
        """
    }

    public var tools: [AssistantTool] { [listTool, detailsTool, sendTool] }

    static func isValidId(_ s: String) -> Bool {
        (10...40).contains(s.count) && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    static func link(_ id: String, _ name: String) -> ToolLink {
        ToolLink(title: name, url: PandaDocClient.appURL(id)?.absoluteString ?? "")
    }

    var listTool: AssistantTool {
        .read("pandadoc_list_documents",
              "Lists PandaDoc documents, newest first: name, status, dates. Filter by part of the name and/or by host visit (Opportunity id).",
              schema: ["type": "object",
                       "properties": ["query": ["type": "string", "description": "Part of the document name (optional)"],
                                      "opportunityId": ["type": "string", "description": "Host visit (Opportunity) id (optional)"]],
                       "additionalProperties": false],
              run: { [api] args in
                  let opp = args["opportunityId"]?.string.flatMap { $0.isEmpty ? nil : $0 }
                  if let opp { guard SFIds.isValid(opp) else { throw AppError("Invalid Opportunity id.") } }
                  let r = try await api.listDocuments(query: args["query"]?.string, opportunityId: opp)
                  let docs = (r["results"]?.array ?? []).map { d -> JSONValue in
                      ["id": d["id"] ?? .null, "name": d["name"] ?? .null, "status": d["status"] ?? .null,
                       "created": d["date_created"] ?? .null, "modified": d["date_modified"] ?? .null]
                  }
                  return ToolOutput(content: ["documents": .array(docs)],
                                    summary: "Listed PandaDoc documents — \(docs.count)",
                                    links: docs.prefix(5).compactMap { d in d["id"]?.string.map { Self.link($0, d["name"]?.string ?? $0) } })
              })
    }

    var detailsTool: AssistantTool {
        .read("pandadoc_get_document",
              "Returns a PandaDoc document's name, status, recipients (and who has signed), metadata and tags.",
              schema: ["type": "object", "properties": ["id": ["type": "string"]], "required": ["id"], "additionalProperties": false],
              run: { [api] args in
                  let id = args["id"]?.string ?? ""
                  guard Self.isValidId(id) else { throw AppError("Not a PandaDoc document id.") }
                  let d = try await api.documentDetails(id)
                  let recipients = (d["recipients"]?.array ?? []).map { r -> JSONValue in
                      ["name": .string([r["first_name"]?.string, r["last_name"]?.string].compactMap { $0 }.joined(separator: " ")),
                       "email": r["email"] ?? .null, "role": r["role"] ?? .null, "signed": r["has_completed"] ?? .null]
                  }
                  let name = d["name"]?.string ?? id
                  return ToolOutput(content: ["id": .string(id), "name": .string(name), "status": d["status"] ?? .null,
                                              "recipients": .array(recipients), "metadata": d["metadata"] ?? .null,
                                              "tags": d["tags"] ?? .null, "created": d["date_created"] ?? .null,
                                              "sent": d["date_sent"] ?? .null, "completed": d["date_completed"] ?? .null],
                                    summary: "PandaDoc “\(name)”: \(d["status"]?.string ?? "unknown")",
                                    links: [Self.link(id, name)])
              })
    }

    var sendTool: AssistantTool {
        .write("pandadoc_send",
               "Sends a draft PandaDoc document to its recipients for signature (PandaDoc emails them). Only drafts of the selected program's host visits. The user approves first.",
               schema: ["type": "object",
                        "properties": ["id": ["type": "string"], "subject": ["type": "string"], "message": ["type": "string"]],
                        "required": ["id", "subject", "message"], "additionalProperties": false],
               plan: { [api] args in
                   let id = args["id"]?.string ?? ""
                   guard Self.isValidId(id) else { throw AppError("Not a PandaDoc document id.") }
                   let subject = (args["subject"]?.string ?? "").components(separatedBy: .newlines).filter { !$0.isEmpty }
                       .joined(separator: " ").trimmingCharacters(in: .whitespaces)
                   let message = (args["message"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                   guard !subject.isEmpty, !message.isEmpty else { throw AppError("Give a subject and a message.") }
                   let d = try await api.documentDetails(id)
                   let name = d["name"]?.string ?? id
                   guard d["status"]?.string == "document.draft" else {
                       throw AppError("“\(name)” is \(d["status"]?.string ?? "not ready"), not a draft; only drafts can be sent.")
                   }
                   let recipients = (d["recipients"]?.array ?? []).map { r in
                       "\([r["first_name"]?.string, r["last_name"]?.string].compactMap { $0 }.joined(separator: " ")) <\(r["email"]?.string ?? "?")>"
                   }
                   guard !recipients.isEmpty else { throw AppError("“\(name)” has no recipients.") }
                   return ActionPlan(title: BillPersona.approvalTitle("send “\(name)” for signature"),
                                     rows: [ChangeRow(object: "PandaDoc", record: name, field: "recipients", new: recipients.joined(separator: ", ")),
                                            ChangeRow(object: "PandaDoc", record: name, field: "subject", new: String(subject.prefix(250))),
                                            ChangeRow(object: "PandaDoc", record: name, field: "message", new: String(message.prefix(2000)))],
                                     warnings: ["PandaDoc emails the recipients at once; this cannot be undone."],
                                     targets: [.existing(system: "pandadoc", object: "document", id: id)],
                                     payload: ["id": .string(id), "name": .string(name),
                                               "subject": .string(String(subject.prefix(250))), "message": .string(String(message.prefix(2000)))])
               },
               run: { [api] _, plan in
                   let id = plan.payload["id"]?.string ?? "", name = plan.payload["name"]?.string ?? ""
                   try await api.sendDocument(id, subject: plan.payload["subject"]?.string ?? "", message: plan.payload["message"]?.string ?? "")
                   return ToolOutput(content: ["sent": true, "id": .string(id)], summary: "Sent “\(name)” for signature",
                                     links: [Self.link(id, name)])
               })
    }

    /// A document is in scope when its host visit (metadata) is a visit of the selected program.
    public func scopeViolations(_ targets: [RecordTarget], in scope: ProgramScope) async throws -> [String] {
        var reasons: [String] = []
        for t in targets {
            guard case let .existing(system, "document", docId) = t, system == id else {
                reasons.append("\(t.label): Bill can only send existing PandaDoc documents"); continue
            }
            guard let salesforce else { reasons.append("\(t.label): Salesforce is needed to check the program"); continue }
            let opp = try await api.documentDetails(docId)["metadata"]?[Self.opportunityKey]?.string ?? ""
            guard SFIds.isValid(opp) else { reasons.append("\(t.label): not linked to a host visit"); continue }
            let ok = try await SalesforceScope(api: salesforce, programId: scope.programId).inScopeIds(object: "Opportunity", ids: [opp])
            if ok.isEmpty { reasons.append("\(t.label): its host visit does not belong to the selected program") }
        }
        return reasons
    }
}

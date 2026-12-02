import Foundation

/// Copies host visits (Opportunities with their contact roles) from one program into another, using the
/// `ProgramCopy` rules: stage starts over, close dates move by the distance between the tours, the outcome of the
/// old visit is noted in the description. Used by "Copy program" and by Bill's `salesforce_copy_host_visits`.
///
/// Two steps, so Bill can show what will be created before anything is written: `prepare` only reads,
/// `execute` only writes what `prepare` produced.
public enum HostVisitCopy {

    public struct Program: Sendable, Equatable {
        public var id: String
        public var name: String
        public var start: Date?
        public init(id: String, name: String, start: Date?) { self.id = id; self.name = name; self.start = start }
    }

    /// One visit to create.
    public struct Visit: Sendable, Equatable {
        public var sourceId: String
        public var sourceName: String
        public var sourceStage: String
        /// Fields of the new Opportunity (CampaignId = target program).
        public var fields: JSONValue
        public var name: String { fields["Name"]?.string ?? sourceName }
    }

    /// One contact role to recreate on the copy of `sourceOpportunityId`.
    public struct Role: Sendable, Equatable {
        public var sourceOpportunityId: String
        public var contactId: String
        public var role: String?
        public var isPrimary: Bool
    }

    public struct Prepared: Sendable, Equatable {
        public var targetProgramId: String
        public var visits: [Visit]
        public var roles: [Role]

        public func roles(of visit: Visit) -> [Role] { roles.filter { $0.sourceOpportunityId == visit.sourceId } }

        /// For an `ActionPlan` payload.
        public var json: JSONValue {
            ["targetProgramId": .string(targetProgramId),
             "visits": .array(visits.map { ["sourceId": .string($0.sourceId), "sourceName": .string($0.sourceName),
                                            "sourceStage": .string($0.sourceStage), "fields": $0.fields] }),
             "roles": .array(roles.map { ["sourceOpportunityId": .string($0.sourceOpportunityId), "contactId": .string($0.contactId),
                                          "role": $0.role.map(JSONValue.string) ?? .null, "isPrimary": .bool($0.isPrimary)] })]
        }

        public init(targetProgramId: String, visits: [Visit], roles: [Role]) {
            self.targetProgramId = targetProgramId; self.visits = visits; self.roles = roles
        }

        public init(json: JSONValue) throws {
            guard let t = json["targetProgramId"]?.string, SFIds.isValid(t) else { throw AppError("The approved copy has no target program.") }
            targetProgramId = t
            visits = (json["visits"]?.array ?? []).compactMap { v in
                guard let id = v["sourceId"]?.string, let f = v["fields"], f["CampaignId"]?.string == t else { return nil }
                return Visit(sourceId: id, sourceName: v["sourceName"]?.string ?? "", sourceStage: v["sourceStage"]?.string ?? "", fields: f)
            }
            roles = (json["roles"]?.array ?? []).compactMap { r in
                guard let o = r["sourceOpportunityId"]?.string, let c = r["contactId"]?.string else { return nil }
                return Role(sourceOpportunityId: o, contactId: c, role: r["role"]?.string, isPrimary: r["isPrimary"] == true)
            }
        }
    }

    public struct Result: Sendable, Equatable {
        public var visits: [(name: String, id: String)] = []
        public var contactRoles = 0
        public var failed: [String] = []
        public init() {}
        public static func == (a: Result, b: Result) -> Bool {
            a.visits.map(\.id) == b.visits.map(\.id) && a.contactRoles == b.contactRoles && a.failed == b.failed
        }
    }

    /// Reads the visits of `source` (all, or only `visitIds`) and their contact roles, and builds the new records.
    /// `fallbackClose`: close date for visits without one.
    public static func prepare(api: any SalesforceAPI, source: Program, target: Program, visitIds: [String]? = nil,
                               fallbackClose: Date) async throws -> Prepared {
        guard SFIds.isValid(source.id), SFIds.isValid(target.id) else { throw AppError("Invalid program id.") }
        let describe = try await api.describeObject("Opportunity")
        let fields = describe["fields"]?.array ?? []
        func names(_ keep: (JSONValue) -> Bool) -> Set<String> { Set(fields.filter(keep).compactMap { $0["name"]?.string }) }
        let creatable = names { $0["createable"] == true }
        let checkboxes = names { $0["createable"] == true && $0["type"] == "boolean" }
        let readable = names { _ in true }
        let select = Set(["Id", "Name", "StageName", "CloseDate", "Description"]).intersection(readable)
            .union(creatable).subtracting(SalesforceGuard.blocked(in: creatable)).sorted()

        var soql = "SELECT \(select.joined(separator: ", ")) FROM Opportunity WHERE CampaignId = '\(source.id)'"
        if let visitIds {
            guard visitIds.allSatisfy(SFIds.isValid) else { throw AppError("Invalid visit id.") }
            guard !visitIds.isEmpty else { return Prepared(targetProgramId: target.id, visits: [], roles: []) }
            soql += " AND Id IN (\(SFIds.list(visitIds)))"
        }
        let opps = try await api.queryAll(soql + " ORDER BY Name")

        let shift = source.start.flatMap { s in target.start.map { ProgramCopy.shiftDays(from: s, to: $0) } } ?? 0
        let visits: [Visit] = opps.compactMap { o in
            guard let id = o["Id"]?.string else { return nil }
            var src = o.any as? [String: Any] ?? [:]
            src["attributes"] = nil
            let f = ProgramCopy.opportunityFields(source: src, creatable: creatable, checkboxes: checkboxes, programId: target.id,
                                                  oldProgramName: source.name, newProgramName: target.name,
                                                  shiftDays: shift, fallbackClose: fallbackClose)
            return Visit(sourceId: id, sourceName: o["Name"]?.string ?? "", sourceStage: o["StageName"]?.string ?? "",
                         fields: SalesforceGuard.strip(JSONValue(any: f)))
        }

        var roles: [Role] = []
        let ids = visits.map(\.sourceId)
        for start in stride(from: 0, to: ids.count, by: 200) {
            let chunk = Array(ids[start..<min(start + 200, ids.count)])
            let rows = try await api.queryAll("SELECT OpportunityId, ContactId, Role, IsPrimary FROM OpportunityContactRole WHERE OpportunityId IN (\(SFIds.list(chunk)))")
            roles += rows.compactMap { r in
                guard let o = r["OpportunityId"]?.string, let c = r["ContactId"]?.string else { return nil }
                let role = r["Role"]?.string.flatMap { $0.isEmpty ? nil : $0 }
                return Role(sourceOpportunityId: o, contactId: c, role: role, isPrimary: r["IsPrimary"] == true)
            }
        }
        return Prepared(targetProgramId: target.id, visits: visits, roles: roles)
    }

    /// Creates the prepared visits, then the contact roles of the visits that were created.
    public static func execute(_ p: Prepared, api: any SalesforceAPI) async throws -> Result {
        var result = Result()
        var newIdFor: [String: String] = [:]
        for start in stride(from: 0, to: p.visits.count, by: 200) {
            let chunk = Array(p.visits[start..<min(start + 200, p.visits.count)])
            let records = chunk.map { v -> JSONValue in
                var o = v.fields.object ?? [:]
                o["attributes"] = ["type": "Opportunity"]
                o["CampaignId"] = .string(p.targetProgramId)
                return .object(o)
            }
            let resp = try await api.compositeCreate(records)
            for (i, v) in chunk.enumerated() {
                let r = i < resp.count ? resp[i] : .null
                if r["success"] == true, let id = r["id"]?.string {
                    newIdFor[v.sourceId] = id
                    result.visits.append((v.name, id))
                } else {
                    result.failed.append("\(v.name): \(r["errors"]?.array?.first?["message"]?.string ?? "failed")")
                }
            }
        }

        let roleRecords: [JSONValue] = p.roles.compactMap { r in
            guard let n = newIdFor[r.sourceOpportunityId] else { return nil }
            var o: [String: JSONValue] = ["attributes": ["type": "OpportunityContactRole"], "OpportunityId": .string(n),
                                          "ContactId": .string(r.contactId), "IsPrimary": .bool(r.isPrimary)]
            if let role = r.role { o["Role"] = .string(role) }
            return .object(o)
        }
        for start in stride(from: 0, to: roleRecords.count, by: 200) {
            let resp = try await api.compositeCreate(Array(roleRecords[start..<min(start + 200, roleRecords.count)]))
            for r in resp {
                if r["success"] == true { result.contactRoles += 1 }
                else { result.failed.append("Contact role: \(r["errors"]?.array?.first?["message"]?.string ?? "failed")") }
            }
        }
        return result
    }
}

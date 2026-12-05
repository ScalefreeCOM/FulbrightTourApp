import Foundation

/// Rules for starting a new tour from an earlier one (e.g. Brussels next year): the program (Campaign) and its host
/// visits (Opportunities, with their contact roles) are copied; attendees, documents and results are not.
public enum ProgramCopy {

    /// Program fields that are never copied: documents of the old tour, its results, and what the user enters.
    public static var excludedCampaignFields: Set<String> {
        var s: Set<String> = ["Id", "Name", "StartDate", "EndDate", "ParentId", "ActualCost", "NumberSent", "Status", "IsActive"]
        for k in ["program.driveFolder", "program.agendaDocument", "program.feedbackForm", "program.feedbackResponses",
                  "program.reportExternal", "program.reportInternal", "program.whatsappGroup", "program.knowledgeBase"] { s.insert(SFMap[k]) }
        return s
    }

    /// Host-visit fields that are never copied: the stage starts over, times and deadlines are agreed anew,
    /// fields Salesforce derives from the stage, and links to other records of last year's deal.
    public static var excludedOpportunityFields: Set<String> {
        var s: Set<String> = ["Id", "Name", "CampaignId", "StageName", "CloseDate", "Probability", "ForecastCategoryName",
                              "ContactId", "SyncedQuoteId", "ContractId", "Loss_Reason__c"]
        for k in ["hostVisit.visitStart", "hostVisit.visitEnd", "hostVisit.listDeadline"] { s.insert(SFMap[k]) }
        return s
    }

    /// Fields for the new program: the old program's creatable fields minus the excluded ones, plus name, dates,
    /// the parent of the old program and the global knowledge base.
    public static func campaignFields(source: [String: Any], creatable: Set<String>, name: String, start: Date, end: Date,
                                      knowledgeBaseURL: String) -> [String: Any] {
        var f = copyable(source, creatable: creatable, excluded: excludedCampaignFields)
        f["Name"] = String(name.trimmingCharacters(in: .whitespaces).prefix(80))
        f["StartDate"] = day(start)
        f["EndDate"] = day(end)
        f["IsActive"] = true
        if let parent = source["ParentId"] as? String, !parent.isEmpty { f["ParentId"] = parent }
        let kb = SFMap["program.knowledgeBase"]
        if creatable.contains(kb), !knowledgeBaseURL.isEmpty { f[kb] = knowledgeBaseURL }
        return f
    }

    /// Fields for a copied host visit: same organization and contacts, stage back to "identified", close date
    /// moved by the distance between the tours, last year's outcome noted in the description.
    /// `checkboxes`: checkbox fields of the object — they start empty (e.g. "Budget Confirmed" is per tour).
    public static func opportunityFields(source: [String: Any], creatable: Set<String>, checkboxes: Set<String> = [],
                                         programId: String, oldProgramName: String, newProgramName: String,
                                         shiftDays: Int, fallbackClose: Date) -> [String: Any] {
        var f = copyable(source, creatable: creatable, excluded: excludedOpportunityFields.union(checkboxes))
        let oldName = source["Name"] as? String ?? ""
        f["Name"] = String(renamed(oldName, from: oldProgramName, to: newProgramName).prefix(120))
        f["CampaignId"] = programId
        f["StageName"] = SFMap["hostVisit.stageIdentified"]
        let close = (source["CloseDate"] as? String).flatMap(dayFormatter.date(from:))
            .flatMap { Calendar(identifier: .gregorian).date(byAdding: .day, value: shiftDays, to: $0) } ?? fallbackClose
        f["CloseDate"] = day(close)
        if creatable.contains("Description") {
            let stage = source["StageName"] as? String ?? ""
            let note = "Copied from “\(oldName)” (\(oldProgramName)), stage there: \(stage)."
            let old = (source["Description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            f["Description"] = String((old.isEmpty ? note : "\(note)\n\n\(old)").prefix(32000))
        }
        return f
    }

    /// Replaces the old program's name in a record name ("2026.09 Brussels Study Tour – EU Commission" →
    /// "2027.09 Brussels Study Tour – EU Commission"); otherwise replaces the leading "yyyy.MM" / year token.
    public static func renamed(_ name: String, from old: String, to new: String) -> String {
        let old = old.trimmingCharacters(in: .whitespaces), new = new.trimmingCharacters(in: .whitespaces)
        guard !old.isEmpty, !new.isEmpty, old != new else { return name }
        if name.contains(old) { return name.replacingOccurrences(of: old, with: new) }
        if let o = datePrefix(old), let n = datePrefix(new), name.contains(o) { return name.replacingOccurrences(of: o, with: n) }
        return name
    }

    /// Suggested name for next year's tour: "2026.09 Brussels Study Tour" → "2027.09 Brussels Study Tour"
    /// (date token from the new start date); without a date token the years in the name are increased.
    public static func suggestedName(for old: String, newStart: Date) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: newStart)
        if let p = datePrefix(old), p.count == 7, let y = c.year, let m = c.month {
            return old.replacingOccurrences(of: p, with: String(format: "%04d.%02d", y, m))
        }
        guard let y = c.year else { return old }
        let years = old.matches(of: try! Regex(#"\b(?:19|20)\d{2}\b"#))
        guard !years.isEmpty else { return "\(old) \(y)" }
        var out = old
        for m in years.reversed() { out.replaceSubrange(m.range, with: String(y)) }
        return out
    }

    /// "2026.09" or "2026" at the start of a program name.
    static func datePrefix(_ s: String) -> String? {
        for pattern in [#"^\s*((?:19|20)\d{2}\.\d{2})\b"#, #"^\s*((?:19|20)\d{2})\b"#] {
            if let m = s.firstMatch(of: try! Regex(pattern)), let g = m.output[1].substring { return String(g) }
        }
        return nil
    }

    /// Whole days between the two start dates (used to move close dates).
    public static func shiftDays(from old: Date, to new: Date) -> Int {
        let cal = Calendar(identifier: .gregorian)
        return cal.dateComponents([.day], from: cal.startOfDay(for: old), to: cal.startOfDay(for: new)).day ?? 0
    }

    static func copyable(_ source: [String: Any], creatable: Set<String>, excluded: Set<String>) -> [String: Any] {
        var f: [String: Any] = [:]
        for (k, v) in source where creatable.contains(k) && !excluded.contains(k) && !(v is NSNull) && !(v is [String: Any]) {
            f[k] = v
        }
        return f
    }

    static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian); f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func day(_ d: Date) -> String {
        // dates picked in the app are local midnight; keep the local calendar day
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 2000, c.month ?? 1, c.day ?? 1)
    }

    /// What will be copied (shown before the user confirms).
    public struct Preview: Sendable, Equatable {
        public var visits = 0
        public var declined = 0
        public var contactRoles = 0
        public var files = 0
        public var memberStatuses: [String] = []
        public init() {}
    }

    public struct Result: Sendable {
        public var programId = ""
        public var visits = 0
        public var contactRoles = 0
        public var statuses = 0
        public var failed: [String] = []
        public init() {}
    }
}

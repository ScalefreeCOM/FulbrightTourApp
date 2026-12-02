import Foundation

/// Keeps the tour's agenda in step with its host visits (Opportunities): every visit with a time that is not declined
/// is an agenda entry — confirmed ones as fixed, the others as tentative. Entries are linked to their Opportunity, so a
/// new time, a rename, a decline or a deletion in the database carries over.
public enum AgendaFromVisits {

    public struct Result {
        public var agenda: [AgendaItem]
        /// Entries whose visit was declined, deleted or lost its time — their calendar events must be removed.
        public var removed: [AgendaItem]
        public var added = 0
        public var updated = 0
    }

    /// Title for the agenda: the Opportunity name without the trailing city and year ("Joint dinner Amore Past Club,
    /// Luxembourg, 2027" → "Joint dinner Amore Past Club"), otherwise the organization.
    public static func title(for v: HostVisit, city: String) -> String {
        var n = v.name.trimmingCharacters(in: .whitespaces)
        // ", 2027" / " 2027" at the end, then ", Luxembourg" at the end
        n = n.replacingOccurrences(of: #"[,\s]+(19|20)\d{2}$"#, with: "", options: .regularExpression)
        if !city.isEmpty { n = n.replacingOccurrences(of: #"[,\s]+\#(NSRegularExpression.escapedPattern(for: city))$"#, with: "", options: [.regularExpression, .caseInsensitive]) }
        n = n.trimmingCharacters(in: CharacterSet(charactersIn: " ,–-"))
        return n.isEmpty ? (v.organization.isEmpty ? v.name : v.organization) : n
    }

    /// Restaurants and dinners are meals, guided tours city tours; everything else a host visit.
    public static func kind(for title: String) -> AgendaKind {
        let t = title.lowercased()
        if ["dinner", "lunch", "breakfast", "restaurant", "stammtisch"].contains(where: t.contains) { return .meal }
        if ["guided tour", "city tour", "walking tour"].contains(where: t.contains) { return .cityTour }
        if ["kickoff", "kick-off", "briefing", "debriefing"].contains(where: t.contains) { return .teamMeeting }
        return .visit
    }

    public static func merge(_ agenda: [AgendaItem], visits: [HostVisit], city: String) -> Result {
        var out = agenda
        var r = Result(agenda: [], removed: [])
        var keep = Set<String>()
        for v in visits where !v.isDeclined {
            guard var item = v.agendaItem() else { continue }
            let title = title(for: v, city: city)
            item.title = title
            item.kind = kind(for: title)
            item.opportunityId = v.id
            item.tentative = !v.isConfirmed
            keep.insert(v.id)
            // linked entry, or an older unlinked one for the same organization on the same day
            let index = out.firstIndex { $0.opportunityId == v.id }
                ?? out.firstIndex { $0.opportunityId == nil && $0.kind == .visit && Calendar.current.isDate($0.start, inSameDayAs: item.start)
                    && ($0.title == title || $0.title == v.organization) }
            if let i = index {
                var e = out[i]
                let before = e
                e.title = item.title; e.kind = item.kind; e.start = item.start; e.end = item.end
                e.location = item.location; e.details = item.details
                e.opportunityId = item.opportunityId; e.tentative = item.tentative
                if e != before { e.modified = Date(); out[i] = e; r.updated += 1 }
            } else {
                out.append(item); r.added += 1
            }
        }
        r.removed = out.filter { $0.opportunityId.map { !keep.contains($0) } ?? false }
        out.removeAll { $0.opportunityId.map { !keep.contains($0) } ?? false }
        r.agenda = out.sorted { $0.start < $1.start }
        return r
    }
}

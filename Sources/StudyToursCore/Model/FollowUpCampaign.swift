import Foundation

/// Campaigns created after a tour, each a child of the tour's program (so they reference it), used to send a
/// campaign email: the thank-you letter to the hosts and organizers, and the feedback survey to the attendees.
public enum FollowUpCampaign {

    public enum Kind: String, Sendable, CaseIterable {
        /// Contacts from the host visits (Opportunities) — the people we visited and who helped organize.
        case thankYou
        /// Program members attending the tour — receive the feedback survey.
        case survey

        public var title: String { self == .thankYou ? "Thank-you letter" : "Feedback survey" }
        public var audience: String { self == .thankYou ? "hosts and organizers" : "attendees" }
    }

    /// A Contact (host side) or Lead (attendee) that becomes a campaign member.
    public struct Person: Sendable, Equatable, Identifiable {
        public let id: String
        public let isLead: Bool
        public let name: String
        public let email: String
        public let organization: String
        public init(id: String, isLead: Bool, name: String, email: String, organization: String) {
            self.id = id; self.isLead = isLead; self.name = name; self.email = email; self.organization = organization
        }
    }

    public struct Result: Sendable {
        public var kind: Kind
        public var campaignId: String
        public var name: String
        public var people: [Person]
        public var created = false
        public var added = 0
        public var alreadyMembers = 0
        public var failed: [String] = []

        public var withoutEmail: Int { people.filter { $0.email.trimmingCharacters(in: .whitespaces).isEmpty }.count }

        public var summary: String {
            var s = "\(created ? "Created" : "Updated") “\(name)”: \(added) \(kind.audience) added"
            if alreadyMembers > 0 { s += ", \(alreadyMembers) already members" }
            if withoutEmail > 0 { s += " (\(withoutEmail) without email)" }
            return s
        }
    }

    /// "Thank-you letter – 2026.09 Brussels Study Tour" (max. 80 characters, the Campaign name limit).
    public static func name(_ kind: Kind, programName: String) -> String {
        let prefix = "\(kind.title) – "
        return prefix + String(programName.trimmingCharacters(in: .whitespaces).prefix(80 - prefix.count))
    }

    public static func description(_ kind: Kind, programName: String, programId: String, detail: String = "") -> String {
        let who = kind == .thankYou
            ? "Hosts and organizers of the visits (contacts of the program's opportunities)"
            : "Attendees of the study tour (program members with attendance status \"\(SFMap["programMember.attendingValue"])\")"
        var d = "\(kind.title) for the study tour \"\(programName)\" (program \(programId)). Members: \(who). Created by the Fulbright Study Tours app."
        if !detail.isEmpty { d += " \(detail)" }
        return String(d.prefix(32000))
    }

    /// One entry per record, first occurrence wins (a person can be on several visits).
    public static func unique(_ people: [Person]) -> [Person] {
        var seen = Set<String>()
        return people.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
    }
}

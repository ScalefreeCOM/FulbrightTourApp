import Foundation

/// Salesforce record ids in text the user reads. The app shows names, never ids: Bill's tool lines replace ids
/// with the records' names (`SalesforceIntegration.namingText`); other messages replace them with a plain word.
public enum RecordIdText {
    /// 15- or 18-character ids of the objects the app works with.
    static let pattern = #"\b(701|006|00Q|003|001|00T|00U|00v|00K|005)[A-Za-z0-9]{12}(?:[A-Za-z0-9]{3})?\b"#

    /// Readable word per object, e.g. "member" for a Lead.
    static let labels = ["Campaign": "program", "Opportunity": "host visit", "Lead": "member", "Contact": "contact",
                         "Account": "account", "Task": "activity", "Event": "event", "CampaignMember": "program member",
                         "OpportunityContactRole": "contact role", "User": "user"]

    /// The ids in `text`, in order, without repeats.
    public static func ids(in text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        var seen = Set<String>()
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            Range(m.range, in: text).map { String(text[$0]) }
        }.filter { $0.rangeOfCharacter(from: .decimalDigits) != nil && seen.insert($0).inserted }
    }

    /// Replaces each id with `name(id)`, or else with "a member", "a program", ….
    public static func replacing(_ text: String, name: (String) -> String? = { _ in nil }) -> String {
        var out = text
        for id in ids(in: text) {
            let label = SFIds.objectType(of: id).flatMap { labels[$0] } ?? "record"
            let article = "aeiou".contains(label.first ?? "x") ? "an" : "a"
            out = out.replacingOccurrences(of: id, with: name(id) ?? "\(article) \(label)")
        }
        return out
    }

    /// For messages without a lookup: ids become "a member", "a program", ….
    public static func scrub(_ text: String) -> String { replacing(text) }
}

import Foundation

/// One of the connected team member's own LinkedIn posts.
public struct LinkedInPost: Equatable, Sendable {
    public var date: Date?
    public var text: String
    public var link: String?
    public init(date: Date?, text: String, link: String? = nil) { self.date = date; self.text = text; self.link = link }
}

/// The connected member's LinkedIn posts as a source for the tour reports: first-hand accounts of the visits, so the
/// AI can describe what actually happened instead of filling gaps. Read through the data portability API
/// (snapshot domain MEMBER_SHARE_INFO, the "Shares" of LinkedIn's data export).
public enum LinkedInPosts {
    public static let domain = "MEMBER_SHARE_INFO"
    /// Posts from a week before the tour until two months after it count.
    static let daysBefore = 7.0, daysAfter = 60.0
    static let maxPosts = 15, maxCharacters = 2_000

    /// All posts of the member, newest first (pages through the snapshot).
    public static func fetch(_ api: any LinkedInAPI, maxPages: Int = 40) async throws -> [LinkedInPost] {
        var posts: [LinkedInPost] = [], start = 0
        for _ in 0..<maxPages {
            guard let page = try await api.snapshot(domain: domain, start: start) else { break }
            let records = (page["elements"]?.array ?? []).flatMap { $0["snapshotData"]?.array ?? [] }
            if records.isEmpty { break }
            posts += parse(records)
            start += max(page["paging"]?["count"]?.int ?? records.count, 1)
        }
        return posts.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    /// Posts from snapshot records ("Date", "ShareCommentary", "ShareLink" …; keys matched loosely). Reposts
    /// without own text are skipped.
    static func parse(_ records: [JSONValue]) -> [LinkedInPost] {
        records.compactMap { r in
            var text = field(r, ["sharecommentary", "commentary", "text"]) ?? ""
            text = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"").union(.whitespacesAndNewlines))
            guard !text.isEmpty else { return nil }
            return LinkedInPost(date: field(r, ["date", "createdat", "created"]).flatMap(date),
                                text: text, link: field(r, ["sharelink", "link", "url"]))
        }
    }

    static func field(_ r: JSONValue, _ keys: [String]) -> String? {
        guard case .object(let o) = r else { return nil }
        for k in keys {
            if let v = o.first(where: { LinkedInIntegration.normalized($0.key) == k })?.value.string, !v.isEmpty { return v }
        }
        return nil
    }

    static func date(_ s: String) -> Date? {
        if let ms = Double(s), ms > 1e11 { return Date(timeIntervalSince1970: ms / 1000) }
        if let d = ISO8601DateFormatter().date(from: s) { return d }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd", "MM/dd/yy, h:mm a"] {
            f.dateFormat = format
            if let d = f.date(from: s) { return d }
        }
        return nil
    }

    /// The posts about this tour: everything published during the tour, and posts from a week before until two
    /// months after it that mention the city, Fulbright, the study tour (English or German) or a confirmed host.
    /// Oldest first, at most 15, long texts shortened.
    public static func about(_ posts: [LinkedInPost], city: String, start: Date, end: Date, hosts: [String]) -> [LinkedInPost] {
        let cal = Calendar.current
        let tourFrom = cal.startOfDay(for: start), tourTo = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: end))!
        let from = tourFrom.addingTimeInterval(-daysBefore * 86_400), to = tourTo.addingTimeInterval(daysAfter * 86_400)
        let keywords = ([city, "Fulbright", "study tour", "studytour", "Studienreise", "study trip"] + hosts.filter { $0.count >= 4 })
            .filter { !$0.isEmpty }.map(fold)
        let hits = posts.filter { p in
            guard let d = p.date, d >= from, d < to else { return false }
            if d >= tourFrom, d < tourTo { return true }
            let t = fold(p.text)
            return keywords.contains { t.contains($0) }
        }
        return hits.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }.prefix(maxPosts).map { p in
            var p = p
            if p.text.count > maxCharacters { p.text = String(p.text.prefix(maxCharacters)) + " …" }
            return p
        }
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).replacingOccurrences(of: "#", with: "")
    }
}

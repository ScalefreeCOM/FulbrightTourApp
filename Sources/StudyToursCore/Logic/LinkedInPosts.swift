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

    /// What decides which posts belong to a tour: its city, dates and confirmed hosts.
    public struct TourWindow: Equatable, Sendable {
        public var city: String
        public var start: Date
        public var end: Date
        public var hosts: [String]
        public init(city: String, start: Date, end: Date, hosts: [String]) {
            self.city = city; self.start = start; self.end = end; self.hosts = hosts
        }
    }

    public static func about(_ posts: [LinkedInPost], tour w: TourWindow) -> [LinkedInPost] {
        about(posts, city: w.city, start: w.start, end: w.end, hosts: w.hosts)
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

    /// Posts grouped by day, oldest first, each labelled "Before the tour", "Day 2 – Thursday, 1 October" or
    /// "After the tour"; posts without a date come last.
    public static func byDay(_ posts: [LinkedInPost], start: Date, end: Date, calendar: Calendar = .current)
        -> [(label: String, posts: [LinkedInPost])] {
        let first = calendar.startOfDay(for: start), last = calendar.startOfDay(for: end)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "EEEE, d MMMM"
        func label(_ d: Date?) -> String {
            guard let d else { return "Undated" }
            let day = calendar.startOfDay(for: d)
            if day < first { return "Before the tour" }
            if day > last { return "After the tour" }
            let n = (calendar.dateComponents([.day], from: first, to: day).day ?? 0) + 1
            return "Day \(n) – \(f.string(from: day))"
        }
        var out: [(label: String, posts: [LinkedInPost])] = []
        for p in posts.sorted(by: { ($0.date ?? .distantFuture) < ($1.date ?? .distantFuture) }) {
            let l = label(p.date)
            if out.last?.label == l { out[out.count - 1].posts.append(p) } else { out.append((l, [p])) }
        }
        return out
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).replacingOccurrences(of: "#", with: "")
    }
}

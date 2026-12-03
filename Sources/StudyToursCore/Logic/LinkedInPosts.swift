import Foundation

/// One of the connected team member's own LinkedIn posts, or a repost of someone else's.
public struct LinkedInPost: Equatable, Sendable {
    public var date: Date?
    /// The member's own words; empty for a plain repost.
    public var text: String
    /// The member's post (or repost) on LinkedIn.
    public var link: String?
    /// What the post shares — for a repost the original post.
    public var sharedUrl: String?
    public init(date: Date?, text: String, link: String? = nil, sharedUrl: String? = nil) {
        self.date = date; self.text = text; self.link = link; self.sharedUrl = sharedUrl
    }

    /// A repost without words of the member's own.
    public var isRepost: Bool { text.isEmpty }
}

/// The connected member's LinkedIn posts as a source for the tour reports: first-hand accounts of the visits, so the
/// AI can describe what actually happened instead of filling gaps. Read through the data portability API
/// (snapshot domain MEMBER_SHARE_INFO, the "Shares" of LinkedIn's data export).
public enum LinkedInPosts {
    public static let domain = "MEMBER_SHARE_INFO"
    /// Posts from a week before the tour until two months after it count.
    static let daysBefore = 7.0, daysAfter = 60.0
    static let maxPosts = 15, maxCharacters = 2_000

    /// All posts of the member, newest first. Pages through the snapshot following LinkedIn's "next" link (else
    /// one page further); duplicates are dropped and paging stops when a page brings nothing new.
    public static func fetch(_ api: any LinkedInAPI, maxPages: Int = 60) async throws -> [LinkedInPost] {
        var posts: [LinkedInPost] = [], seen = Set<String>(), start = 0
        for _ in 0..<maxPages {
            guard let page = try await api.snapshot(domain: domain, start: start) else { break }
            let records = (page["elements"]?.array ?? []).flatMap { $0["snapshotData"]?.array ?? [] }
            // judged on the raw records, so a page of reposts (no text of their own) does not end the paging
            let new = records.filter { seen.insert(recordKey($0)).inserted }
            if new.isEmpty { break }
            posts += parse(new)
            guard let next = nextStart(page, after: start), next > start else { break }
            start = next
        }
        return posts.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    static func recordKey(_ r: JSONValue) -> String {
        field(r, ["sharelink", "link", "url"]) ?? r.jsonString
    }

    /// The `start` of the next snapshot page: from the paging "next" link if LinkedIn sends one, otherwise the
    /// current start plus the number of page elements returned (snapshot pages are counted in elements, not records).
    static func nextStart(_ page: JSONValue, after start: Int) -> Int? {
        let links = page["paging"]?["links"]?.array ?? []
        if let next = links.first(where: { $0["rel"]?.string == "next" }), let href = next["href"]?.string {
            let items = URLComponents(string: href.hasPrefix("/") || href.hasPrefix("http") ? href : "/" + href)?.queryItems ?? []
            return items.first { $0.name == "start" }?.value.flatMap(Int.init)
        }
        let elements = page["elements"]?.array?.count ?? 0
        return elements > 0 ? start + elements : nil
    }

    /// Posts from snapshot records ("Date", "ShareCommentary", "ShareLink", "SharedUrl" …; keys matched loosely).
    /// Reposts without text of their own are kept (with the shared post's link); records with neither are skipped.
    static func parse(_ records: [JSONValue]) -> [LinkedInPost] {
        records.compactMap { r in
            var text = field(r, ["sharecommentary", "commentary", "text"]) ?? ""
            text = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"").union(.whitespacesAndNewlines))
            let link = field(r, ["sharelink", "link", "url"]), shared = field(r, ["sharedurl", "shared"])
            guard !text.isEmpty || link != nil || shared != nil else { return nil }
            return LinkedInPost(date: field(r, ["date", "createdat", "created"]).flatMap(date),
                                text: text, link: link, sharedUrl: shared)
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
            // a repost has no words of its own: its shared link (e.g. ".../posts/fulbright-alumni_...") is matched too
            let t = fold(p.text + " " + (p.sharedUrl ?? "").replacingOccurrences(of: "[-_/]", with: " ", options: .regularExpression))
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

    /// Checks the LinkedIn connection end to end: is data sharing active, can posts be read, and are their fields
    /// (date, text, link) recognised. One line per finding, for Settings; `ok` is false if something needs fixing.
    /// Reports field names and counts only, never post content.
    public static func diagnose(_ api: any LinkedInAPI) async -> (ok: Bool, lines: [String]) {
        var lines: [String] = [], ok = true
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "d MMMM yyyy"
        do {
            let a = try await api.authorization()
            if let ms = a["elements"]?.array?.first?["regulatedAt"]?.int.map(Double.init) {
                lines.append("Data sharing is active (activity recorded since \(f.string(from: Date(timeIntervalSince1970: ms / 1000)))).")
            } else {
                lines.append("Signed in, but LinkedIn reports no data-sharing consent yet — connect again.")
                ok = false
            }
        } catch {
            return (false, ["LinkedIn refused the request: \(error.localizedDescription)"])
        }
        do {
            guard let page = try await api.snapshot(domain: domain, start: 0) else {
                lines.append("No posts found on LinkedIn for this member.")
                return (ok, lines)
            }
            let records = (page["elements"]?.array ?? []).flatMap { $0["snapshotData"]?.array ?? [] }
            var fields: [String] = []
            for r in records { if case .object(let o) = r { for k in o.keys.sorted() where !fields.contains(k) { fields.append(k) } } }
            let posts = try await fetch(api)
            lines.append("Posts can be read: \(records.count) records on the first page (fields: \(fields.joined(separator: ", "))); \(posts.count) posts in all, \(posts.filter(\.isRepost).count) of them reposts.")
            let dated = posts.filter { $0.date != nil }, linked = posts.filter { $0.link != nil }
            lines.append("Recognised: \(posts.filter { !$0.isRepost }.count) with text, \(dated.count) with a date, \(linked.count) with a link"
                         + (dated.compactMap(\.date).max().map { "; newest \(f.string(from: $0))" } ?? "") + ".")
            if let newest = dated.compactMap(\.date).max(), newest < Date().addingTimeInterval(-365 * 86_400) {
                lines.append("The newest post found is over a year old — if you posted since, not all pages were read. Send this result to the developer.")
                ok = false
            }
            if !records.isEmpty && (posts.isEmpty || dated.isEmpty) {
                lines.append("The post fields are not recognised — the posts card, the reports and Bill will find no posts. Send these field names to the developer.")
                ok = false
            } else if !posts.isEmpty && linked.isEmpty {
                lines.append("The posts have no recognised link field — they will be listed without “Open post”.")
            }
        } catch {
            lines.append("Posts could not be read: \(error.localizedDescription)")
            ok = false
        }
        return (ok, lines)
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).replacingOccurrences(of: "#", with: "")
    }
}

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
    /// The post's pictures: from the RICH_MEDIA domain, matched by time (`LinkedInPosts.attach`), or a picture field
    /// of the post record itself, should LinkedIn ever send one.
    public var mediaUrls: [String]
    public init(date: Date?, text: String, link: String? = nil, sharedUrl: String? = nil, mediaUrls: [String] = []) {
        self.date = date; self.text = text; self.link = link; self.sharedUrl = sharedUrl; self.mediaUrls = mediaUrls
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

    /// All posts of the member, newest first.
    public static func fetch(_ api: any LinkedInAPI, maxPages: Int = 60) async throws -> [LinkedInPost] {
        parse(try await records(api, domain: domain, maxPages: maxPages))
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    /// All records of a snapshot domain. Pages through the snapshot following LinkedIn's "next" link (else one page
    /// further); duplicates are dropped and paging stops when a page brings nothing new.
    static func records(_ api: any LinkedInAPI, domain: String, maxPages: Int = 60) async throws -> [JSONValue] {
        var out: [JSONValue] = [], seen = Set<String>(), start = 0
        for _ in 0..<maxPages {
            guard let page = try await api.snapshot(domain: domain, start: start) else { break }
            let records = (page["elements"]?.array ?? []).flatMap { $0["snapshotData"]?.array ?? [] }
            // judged on the raw records, so a page of reposts (no text of their own) does not end the paging
            let new = records.filter { seen.insert(recordKey($0)).inserted }
            if new.isEmpty { break }
            out += new
            guard let next = nextStart(page, after: start), next > start else { break }
            start = next
        }
        return out
    }

    // MARK: Pictures (RICH_MEDIA)

    /// LinkedIn delivers the posts' pictures not with the posts but in their own snapshot domain: "URLs to photos,
    /// videos, or documents shared on LinkedIn" (LinkedIn's Member Snapshot Domains documentation). Its fields
    /// are not documented; they are matched loosely (a date, an https link, a description).
    public static let mediaDomain = "RICH_MEDIA"

    public struct Media: Equatable, Sendable {
        public var date: Date?
        public var url: String
        public var description: String
    }

    public static func fetchMedia(_ api: any LinkedInAPI, maxPages: Int = 60) async throws -> [Media] {
        parseMedia(try await records(api, domain: mediaDomain, maxPages: maxPages))
    }

    /// Media records with a link. The link: a field named like "media link"/"url", else any https value. Videos and
    /// documents are left out where the record says so (the download checks for a picture anyway).
    static func parseMedia(_ records: [JSONValue]) -> [Media] {
        records.compactMap { r -> Media? in
            guard case .object(let o) = r else { return nil }
            let link = field(r, ["medialink", "mediaurl", "link", "url"])
                ?? o.sorted(by: { $0.key < $1.key }).compactMap { $0.value.string }.first { $0.hasPrefix("https://") }
            guard let url = link?.trimmingCharacters(in: .whitespaces), url.hasPrefix("https://") else { return nil }
            let description = field(r, ["mediadescription", "description", "type", "mediatype"]) ?? ""
            let kind = (description + " " + url).lowercased()
            if ["video", "document", ".pdf", ".mp4"].contains(where: kind.contains) { return nil }
            return Media(date: field(r, ["datetime", "date", "createdat", "created", "uploaded"]).flatMap(date),
                         url: url, description: description)
        }
    }

    /// Adds the pictures to the posts they belong to: a picture is uploaded just before its post is published, so it
    /// goes to the first post within six hours after it (or within ten minutes before it).
    public static func attach(_ media: [Media], to posts: [LinkedInPost]) -> [LinkedInPost] {
        var out = posts
        for m in media {
            guard let d = m.date else { continue }
            let near = out.indices.filter { i in
                guard let p = out[i].date, !out[i].isRepost else { return false }
                let gap = p.timeIntervalSince(d)
                return gap >= -600 && gap <= 6 * 3_600
            }
            guard let i = near.min(by: { abs(out[$0].date!.timeIntervalSince(d)) < abs(out[$1].date!.timeIntervalSince(d)) }),
                  !out[i].mediaUrls.contains(m.url) else { continue }
            out[i].mediaUrls.append(m.url)
        }
        return out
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
                                text: text, link: link, sharedUrl: shared, mediaUrls: mediaUrls(r))
        }
    }

    /// Picture addresses of a record ("MediaUrl"; several may be separated by spaces or commas). https only.
    static func mediaUrls(_ r: JSONValue) -> [String] {
        guard case .object(let o) = r else { return [] }
        let keys = ["mediaurl", "mediaurls", "media", "imageurl", "images"]
        var out: [String] = []
        for (k, v) in o where keys.contains(LinkedInIntegration.normalized(k)) {
            let values = v.array?.compactMap(\.string) ?? [v.string ?? ""]
            for u in values.flatMap({ $0.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\n" }) })
            where u.hasPrefix("https://") && !out.contains(String(u)) { out.append(String(u)) }
        }
        return out
    }

    static func field(_ r: JSONValue, _ keys: [String]) -> String? {
        guard case .object(let o) = r else { return nil }
        for k in keys {
            if let v = o.first(where: { LinkedInIntegration.normalized($0.key) == k })?.value.string, !v.isEmpty { return v }
        }
        return nil
    }

    static func date(_ raw: String) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let ms = Double(s), ms > 1e11 { return Date(timeIntervalSince1970: ms / 1000) }
        if let d = ISO8601DateFormatter().date(from: s) { return d }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm:ss 'UTC'", "yyyy-MM-dd HH:mm", "yyyy-MM-dd",
                       "MM/dd/yy, h:mm a", "MMM d, yyyy, h:mm a", "EEE MMM dd HH:mm:ss zzz yyyy",
                       "yyyy-MM-dd'T'HH:mm:ss.SSSZ", "yyyy-MM-dd'T'HH:mm:ss", "dd.MM.yyyy HH:mm:ss", "dd.MM.yyyy HH:mm",
                       "MM/dd/yyyy HH:mm:ss", "MM/dd/yyyy h:mm a", "MM/dd/yyyy"] {
            f.dateFormat = format
            if let d = f.date(from: s) { return d }
        }
        // a date inside a sentence, e.g. "… on September 22, 2026 at 9:36 AM (GMT)" (UTC unless another zone is named)
        if let r = s.range(of: #"[A-Z][a-z]+ \d{1,2}, \d{4}( at)? \d{1,2}:\d{2}( ?[AP]M)?"#, options: .regularExpression) {
            let part = s[r].replacingOccurrences(of: " at ", with: " ")
            for format in ["MMMM d, yyyy h:mm a", "MMM d, yyyy h:mm a", "MMMM d, yyyy H:mm", "MMM d, yyyy H:mm"] {
                f.dateFormat = format
                if let d = f.date(from: part) { return d }
            }
        }
        if let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue),
           let m = det.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let d = m.date {
            return d
        }
        return nil
    }

    /// How pictures and posts line up in time (counts and ranges only), for Test connection.
    static func matchReport(media: [Media], posts: [LinkedInPost]) -> [String] {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "d MMM yyyy"
        func range(_ ds: [Date]) -> String {
            guard let a = ds.min(), let b = ds.max() else { return "none" }
            return "\(f.string(from: a)) – \(f.string(from: b))"
        }
        let own = posts.filter { !$0.isRepost }
        let postDates = own.compactMap(\.date).sorted()
        let mediaDates = media.compactMap(\.date)
        var lines = ["Dates: pictures \(range(mediaDates)); posts with text \(range(postDates))."]
        guard !postDates.isEmpty, !mediaDates.isEmpty else { return lines }
        // signed gap to the nearest post (post time minus picture time), in minutes
        var buckets = [0, 0, 0, 0, 0, 0], gaps: [Double] = []
        for d in mediaDates {
            guard let g = postDates.map({ $0.timeIntervalSince(d) }).min(by: { abs($0) < abs($1) }) else { continue }
            gaps.append(g / 60)
            switch abs(g) {
            case ..<600: buckets[0] += 1
            case ..<3_600: buckets[1] += 1
            case ..<21_600: buckets[2] += 1
            case ..<86_400: buckets[3] += 1
            case ..<(7 * 86_400): buckets[4] += 1
            default: buckets[5] += 1
            }
        }
        // RICH_MEDIA pictures only (the posts' own MediaUrl pictures are counted separately)
        let bare = own.map { p -> LinkedInPost in var p = p; p.mediaUrls = []; return p }
        let matched = attach(media, to: bare).reduce(0) { $0 + $1.mediaUrls.count }
        let ownPictures = own.filter { !$0.mediaUrls.isEmpty }
        lines.append("Posts with their own picture link (MediaUrl, https): \(ownPictures.count) of \(own.count); dates \(range(ownPictures.compactMap(\.date))).")
        gaps.sort()
        let median = gaps[gaps.count / 2]
        lines.append("Matching (\(mediaDomain)): \(matched) of \(mediaDates.count) pictures match a post. Nearest post: ≤10 min \(buckets[0]), ≤1 h \(buckets[1]), ≤6 h \(buckets[2]), ≤1 day \(buckets[3]), ≤1 week \(buckets[4]), further \(buckets[5]); median offset \(Int(median.rounded())) min (positive: post after picture).")
        return lines
    }

    /// The form of a value without its content (digits as 0, letters as a; at most 50 characters), for Test connection.
    static func shape(_ s: String) -> String {
        String(s.prefix(50).map { $0.isNumber ? "0" : $0.isLetter ? "a" : $0 })
    }

    /// Scheme and host of a link (or "urn:…" for an identifier), for Test connection.
    static func linkKind(_ s: String) -> String {
        if s.hasPrefix("urn:") { return s.split(separator: ":").prefix(3).joined(separator: ":") }
        guard let u = URL(string: s), let scheme = u.scheme, let host = u.host else { return "other (\(shape(s).prefix(12)))" }
        return "\(scheme)://\(host)"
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
            let all = try await self.records(api, domain: domain)
            let posts = parse(all).sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
            // the post records' own picture field: how many have one and what kind of value it is
            let mediaValues = all.compactMap { field($0, ["mediaurl"]) }
            if !mediaValues.isEmpty {
                let kinds = Dictionary(grouping: mediaValues.flatMap { $0.split(whereSeparator: { $0 == " " || $0 == "," }) }.map { linkKind(String($0)) }, by: { $0 })
                    .map { "\($0.value.count)× \($0.key)" }.sorted().joined(separator: ", ")
                lines.append("MediaUrl is filled in \(mediaValues.count) posts (\(kinds)).")
            }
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
        // the posts' pictures (for the reports); field names and counts only
        do {
            let records = try await records(api, domain: mediaDomain)
            if records.isEmpty {
                lines.append("Pictures (\(mediaDomain)): LinkedIn delivers none for this member — the reports use WhatsApp photos only.")
            } else {
                var fields: [String] = []
                for r in records { if case .object(let o) = r { for k in o.keys.sorted() where !fields.contains(k) { fields.append(k) } } }
                let media = parseMedia(records)
                lines.append("Pictures (\(mediaDomain)): \(records.count) records (fields: \(fields.joined(separator: ", "))); \(media.count) pictures with a link, \(media.filter { $0.date != nil }.count) of them dated.")
                if let undated = records.lazy.compactMap({ r -> String? in
                    guard let v = field(r, ["datetime", "date", "createdat", "created", "uploaded"]), date(v) == nil else { return nil }
                    return v }).first {
                    lines.append("A date LinkedIn sends that is not recognised has this form: “\(shape(undated))”.")
                }
                lines += matchReport(media: media, posts: (try? await fetch(api)) ?? [])
                lines.append("Picture links: " + Dictionary(grouping: media.map { linkKind($0.url) }, by: { $0 })
                    .map { "\($0.value.count)× \($0.key)" }.sorted().joined(separator: ", ") + ".")
                if media.isEmpty || media.allSatisfy({ $0.date == nil }) {
                    lines.append("The picture fields are not recognised — send this result to the developer.")
                    ok = false
                }
            }
        } catch {
            lines.append("Pictures (\(mediaDomain)) could not be read: \(error.localizedDescription)")
        }
        return (ok, lines)
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).replacingOccurrences(of: "#", with: "")
    }
}

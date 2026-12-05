import Foundation

/// One picture of the connected member's LinkedIn, kept on this Mac.
public struct LinkedInPicture: Codable, Equatable, Sendable {
    /// Address LinkedIn (or the posting tool) delivered it under; with its signature, so it may have expired.
    public var url: String
    /// `ReportPhotos.tag(url)`: the same picture under a newly signed address has the same tag.
    public var tag: String
    /// When it was posted or uploaded.
    public var date: Date?
    /// Where it came from: "post" (a post's MediaUrl), "rich_media" (LinkedIn's picture list), "activity" (a new post
    /// in the activity feed).
    public var source: String
    /// The post it belongs to, where LinkedIn says so.
    public var postLink: String?
    public var file: String
    public var savedAt: Date
}

/// Local cache of the connected member's LinkedIn pictures, each with its timestamp (and its post, where known), so
/// they can be related to posts later — LinkedIn's picture addresses expire, its picture list is incomplete, and its
/// activity feed (the only source for the pictures of new posts) keeps just 28 days. Holds only the member's own
/// pictures; no post text, messages or other people's data.
public final class LinkedInPictureCache: @unchecked Sendable {
    public static var defaultFolder: URL { Store.directory.appendingPathComponent("LinkedInPictures", isDirectory: true) }

    struct Index: Codable {
        var pictures: [LinkedInPicture] = []
        /// Addresses (by tag) that were not pictures or could not be downloaded, with when they were tried.
        var failed: [String: Date] = [:]
        /// The newest activity event read (`processedAt`), to continue from.
        var activityUntil: Date?
        var fullRefresh: Date?
        var refreshed: Date?
    }

    public let folder: URL
    private let lock = NSLock()
    private var index: Index

    public init(folder: URL = LinkedInPictureCache.defaultFolder) {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        index = (try? Data(contentsOf: folder.appendingPathComponent("index.json"))).flatMap { try? dec.decode(Index.self, from: $0) } ?? Index()
    }

    public var pictures: [LinkedInPicture] { lock.withLock { index.pictures } }
    public var lastRefresh: Date? { lock.withLock { index.refreshed } }
    public var lastFullRefresh: Date? { lock.withLock { index.fullRefresh } }

    /// The cached picture for an address (matched by tag, so a newly signed address finds it too).
    public func data(for url: String) -> Data? {
        let t = ReportPhotos.tag(url)
        guard let p = pictures.first(where: { $0.tag == t }) else { return nil }
        return try? Data(contentsOf: folder.appendingPathComponent(p.file))
    }

    public func clear() {
        lock.withLock {
            for p in index.pictures { try? FileManager.default.removeItem(at: folder.appendingPathComponent(p.file)) }
            index = Index()
        }
        save()
    }

    private func save() {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = lock.withLock { try? enc.encode(index) }
        try? data?.write(to: folder.appendingPathComponent("index.json"), options: .atomic)
    }

    // MARK: Finding pictures

    /// A picture address found in LinkedIn's data, not yet downloaded.
    public struct Found: Equatable, Sendable {
        public var url: String
        public var date: Date?
        public var source: String
        public var postLink: String?
    }

    /// The posts' own picture links (MediaUrl).
    static func found(posts: [LinkedInPost]) -> [Found] {
        posts.flatMap { p in p.mediaUrls.map { Found(url: $0, date: p.date, source: "post", postLink: p.link) } }
    }

    static func found(media: [LinkedInPosts.Media]) -> [Found] {
        media.map { Found(url: $0.url, date: $0.date, source: "rich_media", postLink: nil) }
    }

    /// Pictures of new posts in activity-feed events: post events only (never messages or other resources), the
    /// event's time, its post, and the LinkedIn picture addresses in it — of each picture only the largest size.
    static func found(activity events: [JSONValue]) -> [Found] {
        events.flatMap { e -> [Found] in
            let resource = LinkedInIntegration.normalized(e["resourceName"]?.string ?? "")
            guard LinkedInIntegration.postResources.contains(where: resource.contains),
                  !LinkedInIntegration.blockedResources.contains(where: resource.contains),
                  (e["method"]?.string ?? "CREATE") != "DELETE" else { return [] }
            let ms = e["capturedAt"]?.int ?? e["processedAt"]?.int
            let date = ms.map { Date(timeIntervalSince1970: Double($0) / 1000) }
            let id = e["resourceId"]?.string ?? ""
            let link = id.hasPrefix("urn:li:") ? "https://www.linkedin.com/feed/update/\(id)" : nil
            var urls: [String] = []
            collect(e["processedActivity"] ?? .null, into: &urls)
            if urls.isEmpty { collect(e["activity"] ?? .null, into: &urls) }
            return largestPerPicture(urls).map { Found(url: $0, date: date, source: "activity", postLink: link) }
        }
    }

    static func collect(_ v: JSONValue, into out: inout [String]) {
        switch v {
        case .string(let s):
            if isPictureAddress(s), !out.contains(s) { out.append(s) }
        case .array(let a): for x in a { collect(x, into: &out) }
        case .object(let o): for k in o.keys.sorted() { collect(o[k]!, into: &out) }
        default: break
        }
    }

    /// LinkedIn picture addresses (not profile photos, logos or company images).
    static func isPictureAddress(_ s: String) -> Bool {
        guard s.hasPrefix("https://"), let u = URL(string: s), let host = u.host, host.hasSuffix("licdn.com") else { return false }
        let path = u.path.lowercased()
        guard path.contains("/image") || path.contains("feedshare") else { return false }
        return !["profile-displayphoto", "profile-displaybackground", "company-logo", "/logo"].contains(where: path.contains)
    }

    /// LinkedIn lists each picture in several sizes ("…/image/v2/<asset>/feedshare-shrink_800/…"): keeps the largest.
    static func largestPerPicture(_ urls: [String]) -> [String] {
        func asset(_ s: String) -> String {
            let parts = (URL(string: s)?.path ?? s).split(separator: "/")
            if let i = parts.firstIndex(where: { $0 == "image" || $0 == "v2" }), i + 1 < parts.count {
                return String(parts[parts[i] == "image" && parts.count > i + 2 && parts[i + 1] == "v2" ? i + 2 : i + 1])
            }
            return s
        }
        func size(_ s: String) -> Int {
            guard let r = s.range(of: #"shrink_(\d+)"#, options: .regularExpression) else { return 0 }
            return Int(s[r].dropFirst("shrink_".count)) ?? 0
        }
        var best: [String: String] = [:], order: [String] = []
        for u in urls {
            let a = asset(u)
            if best[a] == nil { order.append(a); best[a] = u } else if size(u) > size(best[a]!) { best[a] = u }
        }
        return order.compactMap { best[$0] }
    }

    // MARK: Refreshing

    public struct RefreshResult: Equatable, Sendable {
        public var added = 0, failed = 0, known = 0
        public var notes: [String] = []
    }

    /// Downloads the pictures not yet cached. `full`: also the posts' picture links and LinkedIn's picture list
    /// (slower — all posts are read); otherwise only the activity feed (new posts, at most 28 days back). Addresses
    /// that are not pictures are remembered and tried again after a week.
    public func refresh(_ api: any LinkedInAPI, full: Bool, now: Date = Date(), maxDownloads: Int = 300,
                        download: @Sendable (URL) async throws -> Data) async -> RefreshResult {
        var r = RefreshResult(), found: [Found] = []
        // the activity feed: from where the last refresh stopped, at most 28 days back
        let floor = now.addingTimeInterval(-28 * 86_400)
        var since = max(lock.withLock { index.activityUntil } ?? floor, floor), newest: Date?
        do {
            for _ in 0..<40 {
                let page = try await api.changelog(since: since, count: 20)
                let events = page["elements"]?.array ?? []
                if events.isEmpty { break }
                found += Self.found(activity: events)
                let latest = events.compactMap { $0["processedAt"]?.int }.max().map { Date(timeIntervalSince1970: Double($0) / 1000) }
                guard let latest, latest > since else { break }
                newest = latest; since = latest.addingTimeInterval(0.001)
                if events.count < 20 { break }
            }
        } catch {
            r.notes.append("activity feed not read (\(error.localizedDescription))")
        }
        if full {
            do { found += Self.found(posts: try await LinkedInPosts.fetch(api)) }
            catch { r.notes.append("posts not read (\(error.localizedDescription))") }
            do { found += Self.found(media: try await LinkedInPosts.fetchMedia(api)) }
            catch { r.notes.append("picture list not read (\(error.localizedDescription))") }
        }
        let (known, failed) = lock.withLock { (Set(index.pictures.map(\.tag)), index.failed) }
        var seen = Set<String>(), todo: [Found] = []
        for f in found {
            let t = ReportPhotos.tag(f.url)
            guard seen.insert(t).inserted else { continue }
            if known.contains(t) { r.known += 1; continue }
            if let tried = failed[t], now.timeIntervalSince(tried) < 7 * 86_400 { continue }
            todo.append(f)
        }
        for f in todo.prefix(maxDownloads) {
            let t = ReportPhotos.tag(f.url)
            guard let url = URL(string: f.url), let data = try? await download(url), data.count < 25_000_000,
                  let type = ReportPhotos.imageType(data) else {
                lock.withLock { index.failed[t] = now }
                r.failed += 1
                continue
            }
            let name = (f.date.map { ReportPhotos.nameDate.string(from: $0) } ?? "undated") + " [\(t)].\(type.ext)"
            do {
                try data.write(to: folder.appendingPathComponent(name), options: .atomic)
                let p = LinkedInPicture(url: f.url, tag: t, date: f.date, source: f.source, postLink: f.postLink, file: name, savedAt: now)
                lock.withLock { index.pictures.append(p); index.failed[t] = nil }
                r.added += 1
            } catch {
                r.failed += 1
            }
        }
        if todo.count > maxDownloads { r.notes.append("\(todo.count - maxDownloads) more next time") }
        lock.withLock {
            if let newest { index.activityUntil = newest }
            if full { index.fullRefresh = now }
            index.refreshed = now
        }
        save()
        return r
    }

    // MARK: Relating

    /// Adds the cached pictures to the posts: a picture with its post's link goes to that post; the others by time
    /// (the rule of `LinkedInPosts.attach`). Pictures of posts not in the list are left out.
    public func attach(to posts: [LinkedInPost]) -> [LinkedInPost] {
        let all = pictures
        func key(_ link: String?) -> String? {
            guard let l = link?.removingPercentEncoding,
                  let r = l.range(of: #"urn:li:[A-Za-z]+:\d+"#, options: .regularExpression) else { return nil }
            return String(l[r])
        }
        let linked = Set(posts.compactMap { key($0.link) })
        var out = posts
        for i in out.indices {
            guard let k = key(out[i].link) else { continue }
            for p in all where key(p.postLink) == k && !out[i].mediaUrls.contains(p.url) { out[i].mediaUrls.append(p.url) }
        }
        // by time: pictures without a known post, or whose post is none of these (its link may use another id)
        let byTime = all.filter { p in
            guard let k = key(p.postLink) else { return true }
            return !linked.contains(k) && p.source == "activity"
        }
        out = LinkedInPosts.attach(byTime.map { LinkedInPosts.Media(date: $0.date, url: $0.url, description: "") }, to: out)
        return out
    }

    /// Counts for Settings: pictures per source, their date range.
    public var summary: String {
        let all = pictures
        guard !all.isEmpty else { return "No pictures cached yet." }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "d MMM yyyy"
        let by = Dictionary(grouping: all, by: \.source).mapValues(\.count)
        let names = ["post": "from posts", "rich_media": "from LinkedIn's picture list", "activity": "from new posts"]
        let parts = ["post", "rich_media", "activity"].compactMap { s in by[s].map { "\($0) \(names[s]!)" } }
        let dates = all.compactMap(\.date)
        let range = dates.min().map { "\(f.string(from: $0)) – \(f.string(from: dates.max()!))" } ?? ""
        return "\(all.count) pictures cached (\(parts.joined(separator: ", ")))" + (range.isEmpty ? "" : ", \(range)") + "."
    }
}

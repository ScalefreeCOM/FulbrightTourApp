import Foundation

// Bill's LinkedIn tools (Member Data Portability API, 3rd party). Optional: the integration exists only when a
// LinkedIn app is set up in Settings; without it Bill has no LinkedIn tools at all. Read-only, and limited to the
// signed-in team member's own professional data — no messages, contacts or account data.

/// The LinkedIn calls the integration needs. `LinkedInClient` implements it; tests use a fake.
public protocol LinkedInAPI: Sendable {
    func snapshot(domain: String, start: Int) async throws -> JSONValue?
    func changelog(since startTime: Date, count: Int) async throws -> JSONValue
    func authorization() async throws -> JSONValue
}

extension LinkedInClient: LinkedInAPI {}

public struct LinkedInIntegration: AssistantIntegration {
    public static let integrationId = "linkedin"
    public let id = LinkedInIntegration.integrationId
    public let displayName = "LinkedIn"
    let api: any LinkedInAPI
    let connected: @Sendable () -> Bool
    let now: @Sendable () -> Date
    /// The selected tour (city, dates, confirmed hosts), or nil without a selected program.
    let tour: @Sendable () async -> LinkedInPosts.TourWindow?

    public init(api: any LinkedInAPI, isConnected: @escaping @Sendable () -> Bool, now: @escaping @Sendable () -> Date = { Date() },
                tour: @escaping @Sendable () async -> LinkedInPosts.TourWindow? = { nil }) {
        self.api = api; self.connected = isConnected; self.now = now; self.tour = tour
    }

    public var isConnected: Bool { connected() }

    /// Snapshot domains Bill may read: the member's professional profile and articles. Posts (MEMBER_SHARE_INFO)
    /// only through linkedin_tour_posts, filtered like the app's LinkedIn posts card. Messages, contacts,
    /// connections, account, security, ads and search data stay out.
    static let allowedDomains: [String] = [
        "PROFILE", "PROFILE_SUMMARY", "POSITIONS", "EDUCATION", "SKILLS", "LANGUAGES", "CERTIFICATIONS", "HONORS",
        "ORGANIZATIONS", "PUBLICATIONS", "PROJECTS", "PATENTS", "COURSES", "TEST_SCORES", "VOLUNTEERING_EXPERIENCES",
        "RECOMMENDATIONS", "ENDORSEMENTS", "ARTICLES",
    ]
    /// Private fields removed from every record (compared case- and space-insensitively).
    static let strippedFields: Set<String> = [
        "birthdate", "address", "zipcode", "maidenname", "instantmessengers", "phonenumbers", "emailaddress", "ipaddress",
    ]
    /// Changelog resources that are never passed on (messages and other people's data).
    static let blockedResources = ["message", "conversation", "invitation", "connection", "contact"]
    /// Changelog resources of posts: left out too, posts come only from linkedin_tour_posts.
    static let postResources = ["ugcpost", "share", "post"]
    static let maxChangelogDays = 28

    public var systemNotes: String {
        """
        LinkedIn: the LinkedIn data of the team member who connected LinkedIn in Settings (not of other people), \
        under LinkedIn's data portability program. Read-only. linkedin_tour_posts lists their posts about the \
        selected tour, with links — the same posts the app shows in the Tour days phase and uses for the reports \
        (posted during the tour, or from a week before to two months after it and mentioning the city, Fulbright, \
        the study tour or a confirmed host). Other posts are not available. linkedin_snapshot reads one domain of \
        their professional data (\(Self.allowedDomains.joined(separator: ", "))); linkedin_changelog lists their \
        recent activity other than posts (at most \(Self.maxChangelogDays) days). Use it only when the user asks \
        about their own LinkedIn data. Messages, contacts and account data are not available.
        """
    }

    public var tools: [AssistantTool] { [statusTool, tourPostsTool, snapshotTool, changelogTool] }

    // MARK: Filtering

    static func normalized(_ key: String) -> String {
        key.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func strip(_ v: JSONValue) -> JSONValue {
        switch v {
        case .object(let o):
            return .object(o.filter { !strippedFields.contains(normalized($0.key)) }.mapValues(strip))
        case .array(let a):
            return .array(a.map(strip))
        default:
            return v
        }
    }

    static func isBlocked(_ event: JSONValue) -> Bool {
        let r = (event["resourceName"]?.string ?? "").lowercased()
        return (blockedResources + postResources).contains { r.contains($0) }
    }

    // MARK: Tools

    var statusTool: AssistantTool {
        .read("linkedin_status",
              "Shows whether the connected member's LinkedIn data sharing is active and since when activity is recorded.",
              schema: ["type": "object", "properties": [:], "additionalProperties": false],
              run: { [api] _ in
                  let r = try await api.authorization()
                  return ToolOutput(content: r, summary: "Checked LinkedIn data sharing")
              })
    }

    var tourPostsTool: AssistantTool {
        .read("linkedin_tour_posts",
              "Lists the connected member's LinkedIn posts about the selected tour, grouped by tour day (before the tour, Day 1 …, after the tour), each with its date, text and link.",
              schema: ["type": "object", "properties": [:], "additionalProperties": false],
              run: { [api, tour] _ in
                  guard let w = await tour() else {
                      throw AppError("No program is selected. Ask the user to select the tour's program in the app first.")
                  }
                  let posts = LinkedInPosts.about(try await LinkedInPosts.fetch(api), tour: w)
                  let f = ISO8601DateFormatter()
                  let days: [JSONValue] = LinkedInPosts.byDay(posts, start: w.start, end: w.end).map { g in
                      ["day": .string(g.label), "posts": .array(g.posts.map { p in
                          var o: [String: JSONValue] = ["text": .string(p.text)]
                          if let d = p.date { o["date"] = .string(f.string(from: d)) }
                          if let l = p.link { o["link"] = .string(l) }
                          return .object(o)
                      })]
                  }
                  var links: [ToolLink] = []
                  for (i, p) in posts.enumerated() {
                      if let l = p.link { links.append(ToolLink(title: "Post \(i + 1)", url: l)) }
                  }
                  return ToolOutput(content: ["tour": .string(w.city), "days": .array(days)],
                                    summary: "LinkedIn posts about the tour — \(posts.count)", links: links)
              })
    }

    var snapshotTool: AssistantTool {
        .read("linkedin_snapshot",
              "Reads one domain of the connected member's LinkedIn data, one page at a time. Domains: \(Self.allowedDomains.joined(separator: ", ")). If the result has nextStart, call again with start = nextStart for more.",
              schema: ["type": "object",
                       "properties": ["domain": ["type": "string", "enum": .array(Self.allowedDomains.map { .string($0) })],
                                      "start": ["type": "integer", "description": "Page start, default 0"]],
                       "required": ["domain"], "additionalProperties": false],
              run: { [api] args in
                  let domain = (args["domain"]?.string ?? "").uppercased()
                  guard Self.allowedDomains.contains(domain) else {
                      throw AppError("That LinkedIn domain is not available. Use one of: \(Self.allowedDomains.joined(separator: ", ")).")
                  }
                  let start = Swift.max(args["start"]?.int ?? 0, 0)
                  guard let page = try await api.snapshot(domain: domain, start: start) else {
                      return ToolOutput(content: ["domain": .string(domain), "records": [], "note": "No (more) data in this domain."],
                                        summary: "LinkedIn \(domain.lowercased()) — no data")
                  }
                  let records = (page["elements"]?.array ?? []).flatMap { $0["snapshotData"]?.array ?? [] }.map(Self.strip)
                  var content: [String: JSONValue] = ["domain": .string(domain), "records": .array(records)]
                  if !records.isEmpty {
                      let step = Swift.max(page["paging"]?["count"]?.int ?? 1, 1)
                      content["nextStart"] = .number(Double(start + step))
                  }
                  return ToolOutput(content: .object(content), summary: "LinkedIn \(domain.lowercased()) — \(records.count) records")
              })
    }

    var changelogTool: AssistantTool {
        .read("linkedin_changelog",
              "Lists the connected member's recent LinkedIn activity (posts, profile changes, reactions …), oldest first. Messages and invitations are left out.",
              schema: ["type": "object",
                       "properties": ["sinceDays": ["type": "integer", "description": .string("1–\(Self.maxChangelogDays), default 7")],
                                      "count": ["type": "integer", "description": "1–50, default 20"]],
                       "additionalProperties": false],
              run: { [api, now] args in
                  let days = Swift.min(Swift.max(args["sinceDays"]?.int ?? 7, 1), Self.maxChangelogDays)
                  let count = Swift.min(Swift.max(args["count"]?.int ?? 20, 1), 50)
                  let r = try await api.changelog(since: now().addingTimeInterval(-Double(days) * 86_400), count: count)
                  let all = r["elements"]?.array ?? []
                  let events = all.filter { !Self.isBlocked($0) }.map(Self.strip)
                  var content: [String: JSONValue] = ["events": .array(events)]
                  if events.count < all.count { content["omitted"] = .number(Double(all.count - events.count)) }
                  return ToolOutput(content: .object(content), summary: "LinkedIn activity, last \(days) days — \(events.count)")
              })
    }
}

import XCTest
@testable import StudyToursCore

private final class FakeLinkedIn: LinkedInAPI, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var snapshots: [(domain: String, start: Int)] = []
    private(set) var since: Date?

    func snapshot(domain: String, start: Int) async throws -> JSONValue? {
        lock.withLock { snapshots.append((domain, start)) }
        guard start == 0 else { return nil }
        return ["paging": ["start": 0, "count": 10],
                "elements": [["snapshotDomain": .string(domain),
                              "snapshotData": [["First Name": "Jane", "Last Name": "Doe", "Birth Date": "Jan 1",
                                                "Headline": "Editor at Example Media", "Zip Code": "10115"]]]]]
    }
    func changelog(since startTime: Date, count: Int) async throws -> JSONValue {
        lock.withLock { since = startTime }
        return ["elements": [["resourceName": "ugcPosts", "method": "CREATE", "activity": ["text": "Hello"]],
                             ["resourceName": "messages", "method": "CREATE", "activity": ["body": "private"]],
                             ["resourceName": "invitations", "method": "CREATE"]]]
    }
    func authorization() async throws -> JSONValue { ["elements": [["regulatedAt": 1_700_000_000_000]]] }
}

final class LinkedInToolTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func integration(_ f: FakeLinkedIn) -> LinkedInIntegration {
        LinkedInIntegration(api: f, isConnected: { true }, now: { [now] in now })
    }
    private func tool(_ f: FakeLinkedIn, _ n: String) -> AssistantTool { integration(f).tools.first { $0.spec.name == n }! }

    func testToolsAreValidAndReadOnly() {
        let i = integration(FakeLinkedIn())
        XCTAssertEqual(ToolRegistry([i]).validationErrors(), [])
        XCTAssertTrue(i.tools.allSatisfy { $0.plan == nil })
    }

    func testSnapshotStripsPrivateFieldsAndPages() async throws {
        let f = FakeLinkedIn()
        let out = try await tool(f, "linkedin_snapshot").run(["domain": "profile"], nil)
        let rec = out.content["records"]?.array?.first
        XCTAssertEqual(rec?["Headline"]?.string, "Editor at Example Media")
        XCTAssertNil(rec?["Birth Date"])
        XCTAssertNil(rec?["Zip Code"])
        XCTAssertEqual(out.content["nextStart"]?.int, 10)
        let end = try await tool(f, "linkedin_snapshot").run(["domain": "PROFILE", "start": 10], nil)
        XCTAssertEqual(end.content["records"]?.array?.count, 0)
        XCTAssertNil(end.content["nextStart"])
        XCTAssertEqual(f.snapshots.map(\.domain), ["PROFILE", "PROFILE"])
    }

    func testSensitiveDomainsAreRefused() async {
        let f = FakeLinkedIn()
        for d in ["INBOX", "CONNECTIONS", "EMAIL_ADDRESSES", "LOGIN", "AD_TARGETING", "MEMBER_SHARE_INFO"] {
            do { _ = try await tool(f, "linkedin_snapshot").run(["domain": .string(d)], nil); XCTFail(d) } catch {}
        }
        XCTAssertTrue(f.snapshots.isEmpty)
    }

    func testChangelogDropsMessagesAndClampsDays() async throws {
        let f = FakeLinkedIn()
        let out = try await tool(f, "linkedin_changelog").run(["sinceDays": 90], nil)
        // messages, invitations and posts (posts only via linkedin_tour_posts) are left out
        XCTAssertEqual(out.content["events"]?.array?.count, 0)
        XCTAssertEqual(out.content["omitted"]?.int, 3)
        XCTAssertEqual(f.since, now.addingTimeInterval(-28 * 86_400))
    }

    func testOptionalIntegrationOnlyWhenEnabled() {
        let base: [any AssistantIntegration] = []
        let optional: [any AssistantIntegration] = [integration(FakeLinkedIn())]
        let without = ToolRegistry(base, optional: optional, enabled: [])
        XCTAssertNil(without.tool(named: "linkedin_snapshot"))
        XCTAssertFalse(without.has("linkedin"))
        XCTAssertFalse(BillPersona.systemPrompt(integrations: without.integrations).contains("# LinkedIn"))
        let with = ToolRegistry(base, optional: optional, enabled: ["linkedin"])
        XCTAssertNotNil(with.tool(named: "linkedin_snapshot"))
        XCTAssertTrue(with.has("linkedin"))
        XCTAssertTrue(BillPersona.systemPrompt(integrations: with.integrations).contains("# LinkedIn"))
        let off = ToolRegistry(base, optional: [LinkedInIntegration(api: FakeLinkedIn(), isConnected: { false })], enabled: ["linkedin"])
        XCTAssertFalse(off.has("linkedin"))
    }

    func testConversationKeepsItsOptionalIntegrations() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bill-li-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try BillConversation(optionalIntegrations: ["linkedin"]).save(to: url)
        XCTAssertEqual(BillConversation.load(from: url)?.optionalIntegrations, ["linkedin"])
        // Chats saved before optional integrations existed load with none.
        try Data(#"{"id":"\#(UUID())","messages":[],"tokens":0,"activities":{}}"#.utf8).write(to: url)
        XCTAssertNil(BillConversation.load(from: url)?.optionalIntegrations)
    }

    func testCodeFromPastedRedirectAddress() throws {
        let url = "https://www.linkedin.com/developers/tools/oauth/redirect?code=AQT-example_code&state=S1"
        XCTAssertEqual(try LinkedInClient.code(from: "  \(url)\n", expectedState: "S1"), "AQT-example_code")
        XCTAssertEqual(try LinkedInClient.code(from: "AQT-example_code", expectedState: "S1"), "AQT-example_code")
        XCTAssertThrowsError(try LinkedInClient.code(from: url, expectedState: "S2"))        // another sign-in
        XCTAssertThrowsError(try LinkedInClient.code(from: url, expectedState: nil))         // none started
        XCTAssertThrowsError(try LinkedInClient.code(from: "https://www.linkedin.com/developers/tools/oauth/redirect?error=user_cancelled_authorize&state=S1", expectedState: "S1"))
        XCTAssertThrowsError(try LinkedInClient.code(from: " ", expectedState: "S1"))
    }

    func testOldLinkedInSettingsKeepTheClientId() throws {
        let s = try JSONDecoder().decode(LinkedInSettings.self, from: Data(#"{"clientId":"example-client","callbackPort":8767}"#.utf8))
        XCTAssertEqual(s.clientId, "example-client")
    }

    func testTokenParsing() throws {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let t = try LinkedInClient.token(from: ["access_token": "token-placeholder", "expires_in": 5_184_000,
                                                "refresh_token": "refresh-placeholder", "refresh_token_expires_in": 31_536_000], now: t0)
        XCTAssertEqual(t.expires, t0.addingTimeInterval(5_184_000 - 60))
        XCTAssertEqual(t.refreshExpires, t0.addingTimeInterval(31_536_000))
        XCTAssertThrowsError(try LinkedInClient.token(from: [:]))
        XCTAssertTrue(LinkedInClient.isNoData(APIError(service: "LinkedIn", status: 400, body: #"{"message":"No data found for this memberId"}"#)))
    }
}

final class ClaudeWorkspaceTests: XCTestCase {
    func testOldClaudeSettingsKeepModelAndEffort() throws {
        let s = try JSONDecoder().decode(ClaudeSettings.self, from: Data(#"{"model":"claude-sonnet-5-5","effort":"high"}"#.utf8))
        XCTAssertEqual(s.model, "claude-sonnet-5-5")
        XCTAssertEqual(s.effort, "high")
        XCTAssertEqual(s.workspaceId, "")
    }
}

final class SchemaFixSummaryTests: XCTestCase {
    func testSummarySaysWhatTheFixDoes() {
        let fields = SFFieldCatalog.fields.filter(\.isCustom)
        let grant = SFSchemaReport(missing: fields.prefix(10).map { .init(field: $0, problem: .noAccess) })
        XCTAssertEqual(grant.fixSummary, "Grant access to 10 fields")
        let both = SFSchemaReport(missing: [.init(field: fields[0], problem: .notCreated)] + fields.dropFirst().prefix(3).map { .init(field: $0, problem: .noAccess) })
        XCTAssertEqual(both.fixSummary, "Create 1 field and grant access to 3")
        XCTAssertEqual(SFSchemaReport(missing: [.init(field: fields[0], problem: .notCreated)]).fixSummary, "Create 1 field")
    }
}

/// The member's LinkedIn posts as a report source (fictitious data).
final class LinkedInPostsTests: XCTestCase {
    private final class Posts: LinkedInAPI, @unchecked Sendable {
        let pages: [[JSONValue]]
        init(_ pages: [[JSONValue]]) { self.pages = pages }
        func snapshot(domain: String, start: Int) async throws -> JSONValue? {
            XCTAssertEqual(domain, "MEMBER_SHARE_INFO")
            let i = start / 2
            guard i < pages.count else { return nil }
            return ["paging": ["start": .number(Double(start)), "count": 2],
                    "elements": [["snapshotDomain": "MEMBER_SHARE_INFO", "snapshotData": .array(pages[i])]]]
        }
        func changelog(since startTime: Date, count: Int) async throws -> JSONValue { [:] }
        func authorization() async throws -> JSONValue { [:] }
    }

    private func d(_ s: String) -> Date { LinkedInPosts.date(s)! }

    func testFetchesAllPagesAndKeepsOnlyPostsAboutTheTour() async throws {
        let api = Posts([
            [["Date": "2026-09-30 18:02:11", "ShareCommentary": "\"Day one in Brüssel: a warm welcome at the Example Ministry.\"",
              "ShareLink": "https://www.linkedin.com/feed/update/urn:li:share:1"],
             ["Date": "2026-10-01 09:00:00", "ShareCommentary": "Great talk at Example Agency on energy policy."]],
            [["Date": "2026-10-02 12:00:00", "ShareCommentary": "My new data engineering blog post is out."],
             ["Date": "2026-10-02 13:00:00", "ShareCommentary": ""]],
            [["Date": "2026-05-01 10:00:00", "ShareCommentary": "Looking back at our Fulbright tour to Brussels last year."],
             ["Date": "2026-10-20 10:00:00", "ShareCommentary": "Thank you #Fulbright alumni for an inspiring week!"]],
        ])
        let all = try await LinkedInPosts.fetch(api)
        XCTAssertEqual(all.count, 5)   // the repost without text is skipped
        let tour = LinkedInPosts.about(all, city: "Brussels", start: d("2026-09-30"), end: d("2026-10-03"), hosts: ["Example Agency"])
        // during the tour everything counts; afterwards only posts about it; months before is out of the window
        XCTAssertEqual(tour.map(\.text), ["Day one in Brüssel: a warm welcome at the Example Ministry.",
                                          "Great talk at Example Agency on energy policy.",
                                          "My new data engineering blog post is out.",
                                          "Thank you #Fulbright alumni for an inspiring week!"])
        XCTAssertEqual(tour.first?.link, "https://www.linkedin.com/feed/update/urn:li:share:1")
        let after = [LinkedInPost(date: d("2026-10-10 10:00:00"), text: "Unrelated post"),
                     LinkedInPost(date: d("2026-10-11 10:00:00"), text: "Back from our Studienreise")]
        XCTAssertEqual(LinkedInPosts.about(after, city: "Brussels", start: d("2026-09-30"), end: d("2026-10-03"), hosts: []).map(\.text),
                       ["Back from our Studienreise"])
    }

    func testPostsReachThePromptAsSourceNotAsQuotes() {
        var facts = Feedback.Facts(tourName: "2026.09 Example Study Tour", city: "Brussels", start: d("2026-09-30"), end: d("2026-10-03"),
                                   attendees: nil, visits: [], agenda: [])
        facts.posts = [LinkedInPost(date: d("2026-10-01"), text: "Great talk at Example Agency on energy policy.")]
        let (system, prompt) = Feedback.reportPrompt(facts: facts, summary: nil)
        XCTAssertTrue(prompt.contains("Great talk at Example Agency on energy policy."))
        XCTAssertTrue(prompt.contains("not participant feedback"))
        XCTAssertTrue(system.contains("Never invent"))
        XCTAssertFalse(prompt.contains("2026.09"))
    }

    func testGroupsPostsByTourDay() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let posts = [LinkedInPost(date: d("2026-10-20 10:00:00"), text: "after"), LinkedInPost(date: d("2026-10-01 09:00:00"), text: "day 2 a"),
                     LinkedInPost(date: d("2026-09-25 10:00:00"), text: "before"), LinkedInPost(date: d("2026-10-01 18:00:00"), text: "day 2 b"),
                     LinkedInPost(date: nil, text: "undated")]
        let g = LinkedInPosts.byDay(posts, start: d("2026-09-30"), end: d("2026-10-03"), calendar: cal)
        XCTAssertEqual(g.map(\.label), ["Before the tour", "Day 2 – Thursday, 1 October", "After the tour", "Undated"])
        XCTAssertEqual(g[1].posts.map(\.text), ["day 2 a", "day 2 b"])
    }

    func testBillsTourPostsMatchTheCard() async throws {
        let api = Posts([
            [["Date": "2026-10-01 09:00:00", "ShareCommentary": "Great talk at Example Agency.", "ShareLink": "https://www.linkedin.com/feed/update/urn:li:share:2"],
             ["Date": "2026-05-01 10:00:00", "ShareCommentary": "An older Fulbright post."]],
        ])
        let w = LinkedInPosts.TourWindow(city: "Brussels", start: d("2026-09-30"), end: d("2026-10-03"), hosts: [])
        let i = LinkedInIntegration(api: api, isConnected: { true }, tour: { w })
        let out = try await i.tools.first { $0.spec.name == "linkedin_tour_posts" }!.run([:], nil)
        let days = out.content["days"]?.array ?? []
        XCTAssertEqual(days.count, 1)
        XCTAssertEqual(days[0]["posts"]?.array?.first?["link"]?.string, "https://www.linkedin.com/feed/update/urn:li:share:2")
        XCTAssertEqual(out.links.map(\.url), ["https://www.linkedin.com/feed/update/urn:li:share:2"])
        let card = LinkedInPosts.about(try await LinkedInPosts.fetch(api), tour: w)
        XCTAssertEqual(card.map(\.text), ["Great talk at Example Agency."])   // same selection as the card and the reports

        let none = LinkedInIntegration(api: api, isConnected: { true })   // no program selected
        do { _ = try await none.tools.first { $0.spec.name == "linkedin_tour_posts" }!.run([:], nil); XCTFail() } catch {}
    }
}

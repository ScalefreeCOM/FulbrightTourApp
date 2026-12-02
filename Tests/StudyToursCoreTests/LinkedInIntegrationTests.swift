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
        for d in ["INBOX", "CONNECTIONS", "EMAIL_ADDRESSES", "LOGIN", "AD_TARGETING"] {
            do { _ = try await tool(f, "linkedin_snapshot").run(["domain": .string(d)], nil); XCTFail(d) } catch {}
        }
        XCTAssertTrue(f.snapshots.isEmpty)
    }

    func testChangelogDropsMessagesAndClampsDays() async throws {
        let f = FakeLinkedIn()
        let out = try await tool(f, "linkedin_changelog").run(["sinceDays": 90], nil)
        XCTAssertEqual(out.content["events"]?.array?.count, 1)
        XCTAssertEqual(out.content["omitted"]?.int, 2)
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

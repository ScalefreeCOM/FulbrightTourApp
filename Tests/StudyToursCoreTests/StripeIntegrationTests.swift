import XCTest
@testable import StudyToursCore

private final class FakeStripe: StripeAPI, @unchecked Sendable {
    let isTestMode: Bool
    private let lock = NSLock()
    private(set) var gets: [(path: String, query: [(String, String)])] = []
    private(set) var posts: [(path: String, form: [(String, String)], key: String?)] = []
    var existingCustomer: JSONValue?

    init(test: Bool = true) { isTestMode = test }

    func get(_ path: String, query: [(String, String)]) async throws -> JSONValue {
        lock.withLock { gets.append((path, query)) }
        if path == "/v1/customers" { return ["data": existingCustomer.map { [$0] } ?? []] }
        return ["data": [["id": "in_test0000001", "status": "open"]], "has_more": false]
    }
    func post(_ path: String, form: [(String, String)], idempotencyKey: String?) async throws -> JSONValue {
        lock.withLock { posts.append((path, form, idempotencyKey)) }
        switch path {
        case "/v1/prices": return ["id": "price_test000001"]
        case "/v1/payment_links": return ["id": "plink_test000001", "url": "https://buy.stripe.com/test_example"]
        case "/v1/customers": return ["id": "cus_test00000001"]
        case "/v1/invoices": return ["id": "in_test00000001", "status": "draft"]
        case let p where p.hasSuffix("/send"): return ["id": "in_test00000001", "status": "open", "hosted_invoice_url": "https://invoice.stripe.com/i/example"]
        default: return ["id": "ii_test00000001"]
        }
    }
    func form(_ path: String) -> [String: String] {
        Dictionary(lock.withLock { posts }.filter { $0.path == path }.flatMap(\.form), uniquingKeysWith: { a, _ in a })
    }
}

private let scope = ProgramScope(programId: "701000000000002", programName: "2027.09 Brussels Study Tour")

final class StripeToolTests: XCTestCase {
    private func integration(_ s: FakeStripe) -> StripeIntegration { StripeIntegration(api: s, isConnected: { true }) }
    private func tool(_ s: FakeStripe, _ n: String) -> AssistantTool { integration(s).tools.first { $0.spec.name == n }! }

    func testToolDefinitionsAreValid() {
        XCTAssertEqual(ToolRegistry([integration(FakeStripe())]).validationErrors(), [])
    }

    func testAmounts() throws {
        XCTAssertEqual(try StripeIntegration.minorUnits(.number(19.99), currency: "eur"), 1999)
        XCTAssertEqual(try StripeIntegration.minorUnits(.string("250,5"), currency: "eur"), 25050)
        XCTAssertEqual(try StripeIntegration.minorUnits(.number(1500), currency: "jpy"), 1500)
        XCTAssertThrowsError(try StripeIntegration.minorUnits(.number(0), currency: "eur"))
        XCTAssertThrowsError(try StripeIntegration.minorUnits(.number(60_000), currency: "eur"))
        XCTAssertEqual(StripeIntegration.display(25050, "eur"), "250.50 EUR")
        XCTAssertEqual(StripeClient.formEncode([("metadata[program]", "2027.09 Brussels & more")]),
                       "metadata%5Bprogram%5D=2027.09%20Brussels%20%26%20more")
    }

    func testReadTools() async throws {
        let s = FakeStripe()
        let out = try await tool(s, "stripe_list").run(["object": "invoices", "status": "open", "createdAfter": "2027-01-01", "limit": 500], nil)
        XCTAssertEqual(out.content["data"]?.array?.count, 1)
        XCTAssertEqual(s.gets.last?.path, "/v1/invoices")
        XCTAssertEqual(s.gets.last?.query.first { $0.0 == "limit" }?.1, "100")
        XCTAssertNotNil(s.gets.last?.query.first { $0.0 == "created[gte]" })
        _ = try await tool(s, "stripe_search").run(["object": "invoices", "query": "metadata['salesforce_campaign_id']:'701000000000002'"], nil)
        XCTAssertEqual(s.gets.last?.path, "/v1/invoices/search")
        _ = try await tool(s, "stripe_get").run(["object": "customers", "id": "cus_test00000001"], nil)
        XCTAssertEqual(s.gets.last?.path, "/v1/customers/cus_test00000001")
        do { _ = try await tool(s, "stripe_get").run(["object": "customers", "id": "../v1/charges"], nil); XCTFail() } catch {}
        do { _ = try await tool(s, "stripe_list").run(["object": "accounts"], nil); XCTFail() } catch {}
        do { _ = try await tool(s, "stripe_search").run(["object": "payment_links", "query": "x"], nil); XCTFail() } catch {}
    }

    func testPaymentLinkIsTaggedWithTheProgram() async throws {
        let s = FakeStripe()
        let i = integration(s)
        let t = i.tools.first { $0.spec.name == "stripe_create_payment_link" }!
        let plan = try await t.makePlan(["name": "Participant fee", "amount": 250], scope)
        XCTAssertEqual(plan.title, "May I proceed to create a payment link “Participant fee” for 250.00 EUR?")
        XCTAssertEqual(plan.warnings.first, "Stripe test mode: no real money moves.")
        let v = try await ToolRegistry([i]).scopeViolations(of: plan, in: scope)
        XCTAssertEqual(v, [])
        XCTAssertTrue(s.posts.isEmpty, "planning writes nothing")
        let out = try await t.run([:], plan)
        let price = s.form("/v1/prices")
        XCTAssertEqual(price["unit_amount"], "25000")
        XCTAssertEqual(price["product_data[name]"], "Participant fee")
        XCTAssertEqual(price["metadata[salesforce_campaign_id]"], scope.programId)
        XCTAssertEqual(s.form("/v1/payment_links")["line_items[0][price]"], "price_test000001")
        XCTAssertEqual(s.form("/v1/payment_links")["metadata[salesforce_campaign_id]"], scope.programId)
        XCTAssertNotNil(s.posts.first?.key, "idempotent, so a retry can't create a second link")
        XCTAssertEqual(out.links.first?.url, "https://buy.stripe.com/test_example")
    }

    func testLiveModeIsFlagged() async throws {
        let plan = try await tool(FakeStripe(test: false), "stripe_create_payment_link").makePlan(["name": "Fee", "amount": 10], scope)
        XCTAssertEqual(plan.warnings.first, "Stripe LIVE mode: this involves real money.")
    }

    func testDraftInvoiceForANewCustomer() async throws {
        let s = FakeStripe()
        let t = tool(s, "stripe_create_invoice")
        let plan = try await t.makePlan(["email": "Jane Doe <jane.doe@example.com>", "name": "Jane Doe",
                                         "items": [["description": "Participant fee", "amount": 250], ["description": "Gala dinner", "amount": "45.50"]]], scope)
        XCTAssertEqual(plan.title, "May I proceed to draft an invoice of 295.50 EUR to jane.doe@example.com?")
        XCTAssertEqual(plan.rows.first?.new, "new customer Jane Doe")
        XCTAssertEqual(plan.rows.last?.new, "draft in Stripe, not sent")
        _ = try await t.run([:], plan)
        XCTAssertEqual(s.posts.map(\.path), ["/v1/customers", "/v1/invoices", "/v1/invoiceitems", "/v1/invoiceitems"])
        XCTAssertEqual(s.form("/v1/invoices")["collection_method"], "send_invoice")
        XCTAssertEqual(s.form("/v1/invoices")["metadata[salesforce_campaign_id]"], scope.programId)
        XCTAssertEqual(s.posts[3].form.first { $0.0 == "amount" }?.1, "4550")
    }

    func testSentInvoiceForAnExistingCustomer() async throws {
        let s = FakeStripe()
        s.existingCustomer = ["id": "cus_existing0001", "name": "Jane Doe"]
        let t = tool(s, "stripe_create_invoice")
        let plan = try await t.makePlan(["email": "jane.doe@example.com", "items": [["description": "Fee", "amount": 100]], "send": true], scope)
        XCTAssertTrue(plan.warnings.contains { $0.contains("emails the invoice") })
        let out = try await t.run([:], plan)
        XCTAssertFalse(s.posts.contains { $0.path == "/v1/customers" }, "existing customer reused")
        XCTAssertEqual(s.posts.suffix(2).map(\.path), ["/v1/invoices/in_test00000001/finalize", "/v1/invoices/in_test00000001/send"])
        XCTAssertEqual(out.links.first?.url, "https://invoice.stripe.com/i/example")
    }

    func testRefusalsAndScope() async throws {
        let s = FakeStripe()
        let i = integration(s)
        func reason(_ n: String, _ a: JSONValue, _ sc: ProgramScope? = scope) async -> String {
            do { _ = try await i.tools.first { $0.spec.name == n }!.makePlan(a, sc); return "" } catch { return error.localizedDescription }
        }
        let noProgram = await reason("stripe_create_payment_link", ["name": "x", "amount": 1], nil)
        XCTAssertTrue(noProgram.contains("No program"))
        let badEmail = await reason("stripe_create_invoice", ["email": "nope", "items": [["description": "x", "amount": 1]]])
        XCTAssertTrue(badEmail.contains("email"))
        let badCurrency = await reason("stripe_create_payment_link", ["name": "x", "amount": 1, "currency": "euro"])
        XCTAssertTrue(badCurrency.contains("3-letter"))
        let other = try await i.scopeViolations([.new(system: "stripe", object: "invoice", fields: ["salesforce_campaign_id": "701000000000001"]),
                                                 .existing(system: "stripe", object: "charge", id: "ch_test0000001")], in: scope)
        XCTAssertEqual(other.count, 2)
    }

    func testStripeChangesFollowTheReadOnlySwitch() async {
        let s = FakeStripe()
        let p = Scripted([.toolCall(id: "1", name: "stripe_create_payment_link", arguments: ["name": "Fee", "amount": 10])])
        let out = await ChatEngine(provider: p, registry: ToolRegistry([integration(s)]), scope: scope, approve: { _, _ in .approved })
            .respond(system: "", history: [.user("Make a link")])
        guard case let .toolResult(_, content, _)? = out.messages[1].parts.first else { return XCTFail() }
        XCTAssertTrue(content.contains("read_only_mode"))
        XCTAssertTrue(s.posts.isEmpty)
    }
}

private final class Scripted: ChatProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [ChatPart]?
    init(_ c: [ChatPart]) { calls = c }
    func send(system: String, messages: [AssistantMessage], tools: [ToolSpec],
              onText: @escaping @Sendable (String) -> Void) async throws -> ChatTurn {
        lock.withLock {
            defer { calls = nil }
            return calls.map { ChatTurn(parts: $0, stop: .toolCalls) } ?? ChatTurn(parts: [.text("…")], stop: .done)
        }
    }
}

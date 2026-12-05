import Foundation

// Bill's Stripe tools: look up anything (customers, payments, invoices, links …); create payment links and invoices
// for the selected program (read-only switch, approval card, tagged with the program). No refunds, charges, voids or
// deletions.

/// The Stripe calls the integration needs. `StripeClient` implements it; tests use a fake.
public protocol StripeAPI: Sendable {
    var isTestMode: Bool { get }
    func get(_ path: String, query: [(String, String)]) async throws -> JSONValue
    func post(_ path: String, form: [(String, String)], idempotencyKey: String?) async throws -> JSONValue
}

extension StripeClient: StripeAPI {}

public struct StripeIntegration: AssistantIntegration {
    public let id = "stripe"
    public let displayName = "Stripe"
    let api: any StripeAPI
    let connected: @Sendable () -> Bool

    public init(api: any StripeAPI, isConnected: @escaping @Sendable () -> Bool) {
        self.api = api; self.connected = isConnected
    }

    public var isConnected: Bool { connected() }

    /// Metadata on everything Bill creates, so it can be found per program.
    static let programKey = "salesforce_campaign_id"
    static let programNameKey = "program"
    static let maxItemAmount: Decimal = 50_000
    static let maxItems = 50

    /// Objects that can be listed / fetched, with their API path.
    static let objects: [String: String] = [
        "customers": "/v1/customers", "invoices": "/v1/invoices", "payment_intents": "/v1/payment_intents",
        "charges": "/v1/charges", "payment_links": "/v1/payment_links", "products": "/v1/products", "prices": "/v1/prices",
        "refunds": "/v1/refunds", "checkout_sessions": "/v1/checkout/sessions", "subscriptions": "/v1/subscriptions",
        "balance_transactions": "/v1/balance_transactions", "payouts": "/v1/payouts",
    ]
    /// Objects with Stripe's search API.
    static let searchable: Set<String> = ["customers", "invoices", "payment_intents", "charges", "prices", "products", "subscriptions"]
    /// Currencies without minor units.
    static let zeroDecimal: Set<String> = ["bif", "clp", "djf", "gnf", "jpy", "kmf", "krw", "mga", "pyg", "rwf", "ugx", "vnd", "vuv", "xaf", "xof", "xpf"]

    public var systemNotes: String {
        """
        Stripe: payments for the tours (participant fees and the like). Amounts in tool arguments are in normal \
        currency units (e.g. 250.00 EUR); Stripe's own results use the smallest unit (cents). Everything Bill creates \
        carries metadata \(Self.programKey) = the program's Campaign id, so a program's payment links and invoices \
        can be found with stripe_search, e.g. metadata['\(Self.programKey)']:'701…'. Bill can create payment links \
        and invoices for the selected program; he cannot refund, charge, cancel or delete anything — the user does \
        that in the Stripe dashboard.
        """
    }

    public var tools: [AssistantTool] { [listTool, searchTool, getTool, paymentLinkTool, invoiceTool] }

    // MARK: Helpers

    static func isValidId(_ s: String) -> Bool {
        s.range(of: #"^[a-z]{2,8}_[A-Za-z0-9_]{6,}$"#, options: .regularExpression) != nil
    }

    static func path(_ object: String?) throws -> String {
        guard let object, let p = objects[object] else {
            throw AppError("Unknown Stripe object. Use one of: \(objects.keys.sorted().joined(separator: ", ")).")
        }
        return p
    }

    static func currency(_ v: JSONValue?) throws -> String {
        let c = (v?.string ?? "eur").lowercased()
        guard c.count == 3, c.allSatisfy({ $0.isASCII && $0.isLetter }) else { throw AppError("Currency must be a 3-letter code such as EUR.") }
        return c
    }

    /// Amount in normal units → Stripe's smallest unit (rounded half up).
    static func minorUnits(_ v: JSONValue?, currency: String) throws -> Int {
        let raw: String
        switch v {
        case .number(let n)?: raw = String(n)
        case .string(let s)?: raw = s.replacingOccurrences(of: ",", with: ".")
        default: throw AppError("Give an amount.")
        }
        guard let d = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")), d > 0 else { throw AppError("Amounts must be positive numbers.") }
        guard d <= maxItemAmount else { throw AppError("Amounts above \(maxItemAmount) per item are not accepted; use the Stripe dashboard.") }
        var scaled = d * (zeroDecimal.contains(currency) ? 1 : 100)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .plain)
        return NSDecimalNumber(decimal: rounded).intValue
    }

    static func display(_ minor: Int, _ currency: String) -> String {
        let major = zeroDecimal.contains(currency) ? Decimal(minor) : Decimal(minor) / 100
        let f = NumberFormatter()
        f.numberStyle = .decimal; f.locale = Locale(identifier: "en_US_POSIX")
        f.minimumFractionDigits = zeroDecimal.contains(currency) ? 0 : 2; f.maximumFractionDigits = f.minimumFractionDigits
        return "\(f.string(from: NSDecimalNumber(decimal: major)) ?? "\(major)") \(currency.uppercased())"
    }

    func modeWarning() -> String {
        api.isTestMode ? "Stripe test mode: no real money moves." : "Stripe LIVE mode: this involves real money."
    }

    static func dashboard(_ path: String, test: Bool) -> String {
        "https://dashboard.stripe.com\(test ? "/test" : "")/\(path)"
    }

    static func programMetadata(_ scope: ProgramScope, prefix: String = "metadata") -> [(String, String)] {
        [("\(prefix)[\(programKey)]", scope.programId), ("\(prefix)[\(programNameKey)]", String(scope.programName.prefix(450)))]
    }

    // MARK: Read tools

    var listTool: AssistantTool {
        .read("stripe_list",
              "Lists recent Stripe objects (newest first): customers, invoices, payment_intents, charges, payment_links, products, prices, refunds, checkout_sessions, subscriptions, balance_transactions, payouts. Optional filters: customer id, email (customers), status (invoices, subscriptions), createdAfter (YYYY-MM-DD).",
              schema: ["type": "object",
                       "properties": ["object": ["type": "string"],
                                      "limit": ["type": "integer", "description": "1–100, default 20"],
                                      "customer": ["type": "string"], "email": ["type": "string"], "status": ["type": "string"],
                                      "createdAfter": ["type": "string"]],
                       "required": ["object"], "additionalProperties": false],
              run: { [api] args in
                  let object = args["object"]?.string ?? ""
                  let path = try Self.path(object)
                  var q: [(String, String)] = [("limit", String(Swift.min(Swift.max(args["limit"]?.int ?? 20, 1), 100)))]
                  if let c = args["customer"]?.string, !c.isEmpty {
                      guard Self.isValidId(c) else { throw AppError("Invalid customer id.") }
                      q.append(("customer", c))
                  }
                  if let e = args["email"]?.string, !e.isEmpty { q.append(("email", e)) }
                  if let s = args["status"]?.string, !s.isEmpty { q.append(("status", s)) }
                  if let d = args["createdAfter"]?.string, !d.isEmpty {
                      guard let date = ProgramCopy.dayFormatter.date(from: d) else { throw AppError("createdAfter must be YYYY-MM-DD.") }
                      q.append(("created[gte]", String(Int(date.timeIntervalSince1970))))
                  }
                  let r = try await api.get(path, query: q)
                  let data = r["data"]?.array ?? []
                  return ToolOutput(content: ["data": .array(data), "has_more": r["has_more"] ?? false],
                                    summary: "Listed Stripe \(object) — \(data.count)")
              })
    }

    var searchTool: AssistantTool {
        .read("stripe_search",
              "Searches customers, invoices, payment_intents, charges, prices, products or subscriptions with Stripe's search query language, e.g. email:'jane.doe@example.com' or metadata['\(Self.programKey)']:'701…' or status:'open'.",
              schema: ["type": "object",
                       "properties": ["object": ["type": "string"], "query": ["type": "string"],
                                      "limit": ["type": "integer", "description": "1–100, default 20"]],
                       "required": ["object", "query"], "additionalProperties": false],
              run: { [api] args in
                  let object = args["object"]?.string ?? ""
                  guard Self.searchable.contains(object) else {
                      throw AppError("Search works for: \(Self.searchable.sorted().joined(separator: ", ")). Use stripe_list for others.")
                  }
                  let query = (args["query"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                  guard !query.isEmpty else { throw AppError("Give a search query.") }
                  let limit = String(Swift.min(Swift.max(args["limit"]?.int ?? 20, 1), 100))
                  let r = try await api.get(try Self.path(object) + "/search", query: [("query", query), ("limit", limit)])
                  let data = r["data"]?.array ?? []
                  return ToolOutput(content: ["data": .array(data), "has_more": r["has_more"] ?? false],
                                    summary: "Searched Stripe \(object) — \(data.count)")
              })
    }

    var getTool: AssistantTool {
        .read("stripe_get",
              "Returns one Stripe object by id (object type as in stripe_list).",
              schema: ["type": "object",
                       "properties": ["object": ["type": "string"], "id": ["type": "string"]],
                       "required": ["object", "id"], "additionalProperties": false],
              run: { [api] args in
                  let id = args["id"]?.string ?? ""
                  guard Self.isValidId(id) else { throw AppError("Invalid Stripe id.") }
                  let r = try await api.get(try Self.path(args["object"]?.string) + "/" + id, query: [])
                  return ToolOutput(content: r, summary: "Stripe \(args["object"]?.string ?? "") \(id)")
              })
    }

    // MARK: Write tools

    var paymentLinkTool: AssistantTool {
        .write("stripe_create_payment_link",
               "Creates a Stripe payment link for the selected program (e.g. a participant fee): a product with one price and a link anyone with it can pay. The user approves first.",
               schema: ["type": "object",
                        "properties": ["name": ["type": "string", "description": "What is paid for, shown to the payer"],
                                       "amount": ["type": "number", "description": "Price in normal currency units, e.g. 250.00"],
                                       "currency": ["type": "string", "description": "3-letter code, default EUR"],
                                       "adjustableQuantity": ["type": "boolean", "description": "Payer may buy several (default false)"]],
                        "required": ["name", "amount"], "additionalProperties": false],
               scopedPlan: { [api] args, scope in
                   guard let scope else { throw AppError("No program is selected.") }
                   let name = (args["name"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                   guard !name.isEmpty, name.count <= 250 else { throw AppError("Give a name of at most 250 characters.") }
                   let currency = try Self.currency(args["currency"])
                   let amount = try Self.minorUnits(args["amount"], currency: currency)
                   let adjustable = args["adjustableQuantity"] == true
                   let mode = api.isTestMode ? "test" : "live"
                   return ActionPlan(title: BillPersona.approvalTitle("create a payment link “\(name)” for \(Self.display(amount, currency))"),
                                     rows: [ChangeRow(object: "Payment link", record: name, field: "price", new: Self.display(amount, currency)),
                                            ChangeRow(object: "Payment link", record: name, field: "quantity", new: adjustable ? "payer chooses (1–10)" : "1"),
                                            ChangeRow(object: "Payment link", record: name, field: "program", new: scope.programName),
                                            ChangeRow(object: "Payment link", record: name, field: "mode", new: mode)],
                                     warnings: [modeWarning(), "Anyone who has the link can pay."],
                                     targets: [.new(system: "stripe", object: "payment_link", fields: [Self.programKey: .string(scope.programId)])],
                                     payload: ["name": .string(name), "amount": .number(Double(amount)), "currency": .string(currency),
                                               "adjustable": .bool(adjustable), "programId": .string(scope.programId),
                                               "programName": .string(scope.programName), "idempotency": .string(UUID().uuidString)])
               },
               run: { [api] _, plan in
                   let p = plan.payload
                   let scope = ProgramScope(programId: p["programId"]?.string ?? "", programName: p["programName"]?.string ?? "")
                   let key = p["idempotency"]?.string ?? UUID().uuidString
                   let currency = p["currency"]?.string ?? "eur", name = p["name"]?.string ?? ""
                   let price = try await api.post("/v1/prices", form: [
                       ("currency", currency), ("unit_amount", String(p["amount"]?.int ?? 0)), ("product_data[name]", name),
                   ] + Self.programMetadata(scope, prefix: "product_data[metadata]") + Self.programMetadata(scope), idempotencyKey: key + "-price")
                   guard let priceId = price["id"]?.string else { throw AppError("Stripe did not return a price.") }
                   var form: [(String, String)] = [("line_items[0][price]", priceId), ("line_items[0][quantity]", "1")]
                   if p["adjustable"] == true {
                       form += [("line_items[0][adjustable_quantity][enabled]", "true"),
                                ("line_items[0][adjustable_quantity][minimum]", "1"), ("line_items[0][adjustable_quantity][maximum]", "10")]
                   }
                   let link = try await api.post("/v1/payment_links", form: form + Self.programMetadata(scope), idempotencyKey: key + "-link")
                   let url = link["url"]?.string ?? ""
                   return ToolOutput(content: ["id": link["id"] ?? .null, "url": .string(url), "price": .string(priceId)],
                                     summary: "Created payment link “\(name)”",
                                     links: url.isEmpty ? [] : [ToolLink(title: name, url: url)])
               })
    }

    var invoiceTool: AssistantTool {
        .write("stripe_create_invoice",
               "Creates a Stripe invoice for the selected program to one customer (found by email, or created). Items are description + amount. With send = true Stripe emails it to the customer at once; otherwise it stays a draft for review in Stripe. The user approves first.",
               schema: ["type": "object",
                        "properties": ["email": ["type": "string"], "name": ["type": "string", "description": "Customer name, used if the customer is new"],
                                       "items": ["type": "array",
                                                 "items": ["type": "object",
                                                           "properties": ["description": ["type": "string"], "amount": ["type": "number"]],
                                                           "required": ["description", "amount"]]],
                                       "currency": ["type": "string", "description": "3-letter code, default EUR"],
                                       "daysUntilDue": ["type": "integer", "description": "Default 14"],
                                       "send": ["type": "boolean", "description": "Finalize and email it now (default false: draft)"]],
                        "required": ["email", "items"], "additionalProperties": false],
               scopedPlan: { [api] args, scope in
                   guard let scope else { throw AppError("No program is selected.") }
                   let email = EmailRules.address(from: args["email"]?.string ?? "").trimmingCharacters(in: .whitespaces)
                   guard GoogleIds.isEmail(email) else { throw AppError("Not a valid email address.") }
                   let currency = try Self.currency(args["currency"])
                   let rawItems = args["items"]?.array ?? []
                   guard !rawItems.isEmpty, rawItems.count <= Self.maxItems else { throw AppError("Give 1–\(Self.maxItems) items.") }
                   let items: [(String, Int)] = try rawItems.map {
                       let d = ($0["description"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                       guard !d.isEmpty else { throw AppError("Every item needs a description.") }
                       return (String(d.prefix(500)), try Self.minorUnits($0["amount"], currency: currency))
                   }
                   let days = Swift.min(Swift.max(args["daysUntilDue"]?.int ?? 14, 1), 365)
                   let send = args["send"] == true
                   let existing = try await api.get("/v1/customers", query: [("email", email), ("limit", "1")])["data"]?.array?.first
                   let name = existing?["name"]?.string ?? (args["name"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                   let total = items.reduce(0) { $0 + $1.1 }
                   var rows = [ChangeRow(object: "Invoice", record: email, field: "customer",
                                         new: existing == nil ? "new customer \(name.isEmpty ? email : name)" : "\(name) (\(existing?["id"]?.string ?? ""))")]
                   rows += items.map { ChangeRow(object: "Invoice", record: email, field: $0.0, new: Self.display($0.1, currency)) }
                   rows += [ChangeRow(object: "Invoice", record: email, field: "total", new: Self.display(total, currency)),
                            ChangeRow(object: "Invoice", record: email, field: "due", new: "\(days) days after sending"),
                            ChangeRow(object: "Invoice", record: email, field: "program", new: scope.programName),
                            ChangeRow(object: "Invoice", record: email, field: "afterwards", new: send ? "finalized and emailed to \(email)" : "draft in Stripe, not sent")]
                   var warnings = [modeWarning()]
                   if send { warnings.append("Stripe emails the invoice to \(email) at once; a sent invoice can only be voided in the Stripe dashboard.") }
                   return ActionPlan(title: BillPersona.approvalTitle("\(send ? "send" : "draft") an invoice of \(Self.display(total, currency)) to \(email)"),
                                     rows: rows, warnings: warnings,
                                     targets: [.new(system: "stripe", object: "invoice", fields: [Self.programKey: .string(scope.programId)])],
                                     payload: ["email": .string(email), "name": .string(name), "customerId": existing?["id"] ?? .null,
                                               "items": .array(items.map { ["description": .string($0.0), "amount": .number(Double($0.1))] }),
                                               "currency": .string(currency), "days": .number(Double(days)), "send": .bool(send),
                                               "programId": .string(scope.programId), "programName": .string(scope.programName),
                                               "idempotency": .string(UUID().uuidString)])
               },
               run: { [api] _, plan in
                   let p = plan.payload
                   let scope = ProgramScope(programId: p["programId"]?.string ?? "", programName: p["programName"]?.string ?? "")
                   let key = p["idempotency"]?.string ?? UUID().uuidString
                   let currency = p["currency"]?.string ?? "eur", email = p["email"]?.string ?? ""
                   var customer = p["customerId"]?.string ?? ""
                   if customer.isEmpty {
                       var form: [(String, String)] = [("email", email)]
                       if let n = p["name"]?.string, !n.isEmpty { form.append(("name", n)) }
                       customer = try await api.post("/v1/customers", form: form + Self.programMetadata(scope), idempotencyKey: key + "-customer")["id"]?.string ?? ""
                       guard !customer.isEmpty else { throw AppError("Stripe did not return the customer.") }
                   }
                   let invoice = try await api.post("/v1/invoices", form: [
                       ("customer", customer), ("collection_method", "send_invoice"), ("days_until_due", String(p["days"]?.int ?? 14)),
                       ("currency", currency), ("pending_invoice_items_behavior", "exclude"),
                   ] + Self.programMetadata(scope), idempotencyKey: key + "-invoice")
                   guard let invoiceId = invoice["id"]?.string else { throw AppError("Stripe did not return the invoice.") }
                   for (i, item) in (p["items"]?.array ?? []).enumerated() {
                       _ = try await api.post("/v1/invoiceitems", form: [
                           ("customer", customer), ("invoice", invoiceId), ("currency", currency),
                           ("amount", String(item["amount"]?.int ?? 0)), ("description", item["description"]?.string ?? ""),
                       ] + Self.programMetadata(scope), idempotencyKey: "\(key)-item-\(i)")
                   }
                   var final = invoice
                   if p["send"] == true {
                       _ = try await api.post("/v1/invoices/\(invoiceId)/finalize", form: [], idempotencyKey: key + "-finalize")
                       final = try await api.post("/v1/invoices/\(invoiceId)/send", form: [], idempotencyKey: key + "-send")
                   }
                   let url = final["hosted_invoice_url"]?.string
                   let dash = Self.dashboard("invoices/\(invoiceId)", test: api.isTestMode)
                   return ToolOutput(content: ["id": .string(invoiceId), "status": final["status"] ?? .null,
                                               "hosted_invoice_url": url.map(JSONValue.string) ?? .null, "customer": .string(customer)],
                                     summary: p["send"] == true ? "Sent invoice \(invoiceId) to \(email)" : "Drafted invoice \(invoiceId) for \(email)",
                                     links: [ToolLink(title: "Invoice \(invoiceId)", url: url ?? dash)])
               })
    }

    // MARK: Scope

    /// Bill only creates objects, each tagged with the selected program.
    public func scopeViolations(_ targets: [RecordTarget], in scope: ProgramScope) async throws -> [String] {
        targets.compactMap { t in
            guard case let .new(system, object, fields) = t, system == id, ["payment_link", "invoice"].contains(object) else {
                return "\(t.label): Bill can only create Stripe payment links and invoices"
            }
            return fields[Self.programKey]?.string == scope.programId ? nil : "\(t.label): not tagged with the selected program"
        }
    }
}

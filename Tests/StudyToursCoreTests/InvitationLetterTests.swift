import XCTest
@testable import StudyToursCore

final class InvitationLetterTests: XCTestCase {

    private func addressee(title: String = "Ambassador", greeting: String = "Dear Ambassador Doe:",
                           modified: Date? = Date(), account: String = "001000000000001AAA") -> InvitationLetter.Addressee {
        var a = InvitationLetter.Addressee(id: "003000000000001AAA", name: "Jane Doe")
        a.firstName = "Jane"; a.lastName = "Doe"; a.title = title; a.greeting = greeting
        a.accountId = account; a.accountName = "Example Embassy"; a.lastModified = modified
        return a
    }

    private func visit() -> HostVisit {
        var v = HostVisit(id: "006000000000001AAA", name: "Example Embassy – Visit", stage: "Qualification",
                          accountId: "001000000000001", organization: "Example Embassy",
                          visitStart: date("2027-05-12T09:30:00Z"), visitEnd: date("2027-05-12T11:00:00Z"), listDeadline: nil,
                          recipientId: nil, recipientName: "", recipientEmail: "", recipientGreeting: "")
        v.location = "Example Street 1, 10117 Berlin"
        return v
    }

    private func date(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }

    // MARK: Status

    func testStatusRoundTripsThroughThePicklist() {
        for s in InvitationLetter.Status.allCases where s != .none {
            XCTAssertEqual(InvitationLetter.Status(salesforceValue: s.salesforceValue), s)
        }
        XCTAssertEqual(InvitationLetter.Status(salesforceValue: "in REVIEW"), .inReview)
        XCTAssertEqual(InvitationLetter.Status(salesforceValue: nil), InvitationLetter.Status.none)
        XCTAssertEqual(InvitationLetter.Status(salesforceValue: "Something else"), InvitationLetter.Status.none)
        XCTAssertEqual(InvitationLetter.Status.picklistValues, ["Draft", "In review", "Accepted", "Sent for signature", "Signed"])
        XCTAssertLessThan(InvitationLetter.Status.accepted.stepIndex, InvitationLetter.Status.signed.stepIndex)
    }

    // MARK: Addressee check

    func testCurrentOfficialHasNoConcerns() {
        XCTAssertEqual(InvitationLetter.concerns(for: addressee(), officialCount: 1, visitAccountId: "001000000000001"), [])
    }

    func testFormerAmbassadorIsFlagged() {
        for t in ["Former Ambassador", "Ambassador (ret.) – retired", "Ehemaliger Botschafter", "Botschafter a. D.", "Ex-Minister", "Minister bis 2025"] {
            let c = InvitationLetter.concerns(for: addressee(title: t), officialCount: 1, visitAccountId: nil)
            XCTAssertTrue(c.contains { if case .formerTitle = $0 { return true }; return false }, t)
        }
        let acting = InvitationLetter.concerns(for: addressee(title: "Acting Director"), officialCount: 1, visitAccountId: nil)
        XCTAssertTrue(acting.contains { if case .provisionalTitle = $0 { return true }; return false })
        // "Pastor" must not count as "past"
        XCTAssertEqual(InvitationLetter.concerns(for: addressee(title: "Pastor"), officialCount: 1, visitAccountId: nil), [])
    }

    func testOtherConcerns() {
        let old = Calendar.current.date(byAdding: .day, value: -500, to: Date())!
        let c = InvitationLetter.concerns(for: addressee(title: "", greeting: "", modified: old, account: "001000000000999AAA"),
                                          officialCount: 2, visitAccountId: "001000000000001")
        XCTAssertTrue(c.contains(.noTitle))
        XCTAssertTrue(c.contains(.noGreeting))
        XCTAssertTrue(c.contains(.severalOfficials(2)))
        XCTAssertTrue(c.contains(.otherOrganization("Example Embassy")))
        XCTAssertTrue(c.contains(.stale(old)))
        XCTAssertFalse(c.contains(where: \.isBlocking))
        XCTAssertEqual(InvitationLetter.concerns(for: nil, officialCount: 0, visitAccountId: nil), [.noAddressee])
        XCTAssertTrue(InvitationLetter.Concern.noAddressee.isBlocking)
    }

    func testResearchQuotesAreCheckedOnTheirPages() async {
        let page = ToolLink(title: "example.com", url: "https://example.com/speech")
        let answer = #"""
        {"facts": [{"text": "The embassy runs an investment program."}], "quotes": [
          {"text": "We will spend 5 percent on grüne energy.", "speaker": "Jane Doe", "occasion": "Speech, 2026", "url": "https://example.com/speech"},
          {"text": "We will spend 50 percent on grüne energy.", "speaker": "Jane Doe", "url": "https://example.com/speech"},
          {"text": "We will spend 5 percent on grüne energy.", "speaker": "John Example", "url": null}]}
        """#
        XCTAssertNil(InvitationLetter.parseResearch(WebSearchResult(answer: answer, sources: [])), "no sources, no research")
        let found = InvitationLetter.parseResearch(WebSearchResult(answer: answer, sources: [page]))!
        XCTAssertEqual(found.quotes.count, 3)
        let r = await InvitationLetter.verify(found) { url in
            ("<script>50 percent on grune energy</script><p>Jane Doe: “We will spend 5 percent on <i>gr&uuml;ne</i> energy.”</p>", url)
        }
        XCTAssertEqual(r.quotes.map(\.text), ["We will spend 5 percent on grüne energy."])
        XCTAssertEqual(r.unconfirmed, 2)
        let offline = await InvitationLetter.verify(found) { _ in throw AppError("offline") }
        XCTAssertEqual(offline.quotes, [])

        let p = InvitationLetter.bodyPrompt(sample: "S", values: [:], research: r).prompt
        XCTAssertTrue(p.contains("investment program") && p.contains("5 percent") && !p.contains("50 percent"))
        let body = "As you said, “We will spend 5 percent on grüne energy.”"
        XCTAssertEqual(InvitationLetter.usedQuotes(in: body, r).count, 1)
        XCTAssertEqual(InvitationLetter.unconfirmedQuotes(in: body, r, allowed: []), [])
        XCTAssertEqual(InvitationLetter.unconfirmedQuotes(in: body, nil, allowed: []).count, 1)
        for u in ["http://example.com", "https://localhost/x", "https://127.0.0.1/x", "https://example.com:8080/", "file:///etc/hosts"] {
            XCTAssertFalse(InvitationLetter.isPublicPage(u), u)
        }
    }

    func testChangedOfficials() {
        let a = addressee(title: "Head of Unit"), b = addressee(title: "Acting Head of Unit"), g = addressee(title: "Head of Unit", greeting: "Dear Ms. Doe:")
        XCTAssertEqual(InvitationLetter.changedOfficials(old: ["006A": [a]], new: ["006A": [b]]), [a.id])
        XCTAssertEqual(InvitationLetter.changedOfficials(old: ["006A": [a]], new: ["006A": [g]]), [])
        XCTAssertEqual(InvitationLetter.changedOfficials(old: [:], new: ["006A": [a]]), [])
    }

    func testReviewRole() {
        let have = [(email: "Jane.Doe@example.com", role: "writer"), (email: "john.doe@example.com", role: "owner"), (email: "max@example.com", role: "reader")]
        XCTAssertEqual(InvitationLetter.reviewRole(existing: have, email: "jane.doe@example.com"), "writer", "never lowers access")
        XCTAssertNil(InvitationLetter.reviewRole(existing: have, email: "john.doe@example.com"))
        XCTAssertEqual(InvitationLetter.reviewRole(existing: have, email: "max@example.com"), "commenter")
        XCTAssertEqual(InvitationLetter.reviewRole(existing: [], email: "new@example.com"), "commenter")
    }

    func testApprovalStatus() {
        func item(_ id: String, _ status: String, _ created: String, _ r: [String]) -> [String: Any] {
            ["approvalId": id, "status": status, "createTime": created,
             "reviewerResponses": zip(["Jane Doe", ""], r).map { ["reviewer": ["displayName": $0, "emailAddress": "john.doe@example.com"], "response": $1] as [String: Any] }]
        }
        XCTAssertNil(InvitationLetter.latestApproval([:]))
        let running = InvitationLetter.latestApproval(["items": [item("1", "DECLINED", "2027-01-01T00:00:00Z", ["DECLINED", "NO_RESPONSE"]),
                                                                 item("2", "IN_PROGRESS", "2027-01-02T00:00:00Z", ["APPROVED", "NO_RESPONSE"])]])
        XCTAssertEqual(running?.id, "2"); XCTAssertEqual(running?.isRunning, true); XCTAssertEqual(running?.isApproved, false)
        XCTAssertEqual(running?.summary, "Jane Doe: approved · john.doe@example.com: no answer yet")
        XCTAssertEqual(InvitationLetter.latestApproval(["items": [item("3", "APPROVED", "2027-01-03T00:00:00Z", ["APPROVED", "APPROVED"])]])?.isApproved, true)
    }

    func testGreetingCheck() {
        var a = addressee()   // Jane Doe, Ambassador
        for g in ["Dear Ambassador Doe:", "Dear Ms. Doe:", "Your Excellency:", "Dear Ambassador:", "Dear Jane Doe:", "Sehr geehrte Damen und Herren,"] {
            XCTAssertNil(InvitationLetter.greetingProblem(g, for: a), g)
        }
        XCTAssertEqual(InvitationLetter.greetingProblem("Dear Jane:", for: a), .firstName)
        XCTAssertEqual(InvitationLetter.greetingProblem("Hi Ms. Doe,", for: a), .informal)
        XCTAssertEqual(InvitationLetter.greetingProblem("Dear Ms. Example:", for: a), .otherPerson)
        a.greeting = "Dear Jane:"
        let c = InvitationLetter.concerns(for: a, officialCount: 1, visitAccountId: nil)
        XCTAssertEqual(c, [.greeting(.firstName, "Dear Jane:")])
        XCTAssertFalse(c[0].isBlocking)
        // no guessed "Mr."/"Ms."
        a.salutation = ""; XCTAssertEqual(InvitationLetter.formalGreeting(for: a), "Dear Jane Doe:")
        a.salutation = "Dr."; XCTAssertEqual(InvitationLetter.formalGreeting(for: a), "Dear Dr. Doe:")
        XCTAssertTrue(InvitationLetter.greetingPrompt(a, organization: "Example Embassy", sample: "Text").prompt.contains("Position: Ambassador"))
        XCTAssertEqual(InvitationLetter.parseGreeting(#"{"greeting": " Dear Ambassador Doe: ", "explanation": "Office"}"#, for: a)?.greeting, "Dear Ambassador Doe:")
        XCTAssertNil(InvitationLetter.parseGreeting(#"{"greeting": "Dear Jane:"}"#, for: a), "an informal suggestion is refused")
    }

    func testCityCheck() {
        XCTAssertEqual(InvitationLetter.city(fromProgramName: "2027.04 Luxembourg Study Tour"), "Luxembourg")
        XCTAssertEqual(InvitationLetter.cityProblem(city: " ", programName: "2027.04 Luxembourg Study Tour"), .missing(suggestion: "Luxembourg"))
        XCTAssertEqual(InvitationLetter.cityProblem(city: "Berlin", programName: "2027.04 Luxembourg Study Tour"), .differs(fromName: "Luxembourg"))
        XCTAssertNil(InvitationLetter.cityProblem(city: "Luxembourg", programName: "2027.04 Luxembourg Study Tour"))
        XCTAssertNil(InvitationLetter.cityProblem(city: "New York City", programName: "Study Tour New York 2027"))
        XCTAssertNil(InvitationLetter.cityProblem(city: "Berlin", programName: "Study Tour 2027"))
    }

    func testProposedAddressee() {
        var a = addressee(); a.id = "003A"
        var b = addressee(); b.id = "003B"; b.isPrimary = true
        XCTAssertEqual(InvitationLetter.proposedAddressee([a, b], saved: nil)?.id, "003B")
        XCTAssertEqual(InvitationLetter.proposedAddressee([a, b], saved: "003A")?.id, "003A")
        XCTAssertEqual(InvitationLetter.proposedAddressee([a], saved: "003X")?.id, "003A")
        XCTAssertNil(InvitationLetter.proposedAddressee([], saved: nil))
    }

    // MARK: Signers

    func testDefaultSigners() {
        let users = [
            InvitationLetter.Signer(id: "005A", name: "Jane Doe", email: "jane.doe@example.com"),
            InvitationLetter.Signer(id: "005B", name: "Jörg Example", email: "joerg@example.com"),
            InvitationLetter.Signer(id: "005C", name: "John Doe", email: "john.doe@example.com"),
        ]
        // config names: first name without accents, and an email
        XCTAssertEqual(InvitationLetter.defaultSigners(users: users, preferredIds: [], names: ["jorg", "john.doe@example.com"]).map(\.id), ["005B", "005C"])
        // Settings win
        XCTAssertEqual(InvitationLetter.defaultSigners(users: users, preferredIds: ["005C", "005A"], names: ["Jörg"]).map(\.id), ["005C", "005A"])
        // one from Settings, the second from the config
        XCTAssertEqual(InvitationLetter.defaultSigners(users: users, preferredIds: ["005A"], names: ["Jane", "John"]).map(\.id), ["005A", "005C"])
        XCTAssertEqual(InvitationLetter.defaultSigners(users: users, preferredIds: [], names: []), [])
        XCTAssertEqual(users[1].firstName, "Jörg"); XCTAssertEqual(users[1].lastName, "Example")
    }

    // MARK: Placeholders and Docs requests

    private func context(body: String = "We would be delighted to welcome {{tour}}.") -> InvitationLetter.Context {
        let signers = [InvitationLetter.Signer(id: "005A", name: "Jane Doe", email: "jane.doe@example.com", role: "Executive Director", organization: "Example Commission"),
                       InvitationLetter.Signer(id: "005C", name: "John Doe", email: "john.doe@example.com", role: "Program Manager", organization: "Example Foundation")]
        return InvitationLetter.Context(tourName: "Study Tour Berlin 2027", city: "Berlin", tourStart: date("2027-05-10T08:00:00Z"),
                                        tourEnd: date("2027-05-14T08:00:00Z"), visit: visit(), addressee: addressee(),
                                        address: "Example Street 1\n10117 Berlin", signers: signers, body: body,
                                        date: date("2027-02-01T10:00:00Z"), topic: "Digital Democracy")
    }

    func testValues() {
        let v = InvitationLetter.values(context())
        XCTAssertEqual(v["recipient_name"], "Jane Doe")
        XCTAssertEqual(v["greeting"], "Dear Ambassador Doe:")
        XCTAssertEqual(v["organization"], "Example Embassy")
        XCTAssertEqual(v["dates"], "10–14 May 2027")
        XCTAssertEqual(v["topic"], "Digital Democracy")
        XCTAssertEqual(v["date"], "1 February 2027")
        XCTAssertEqual(v["date_de"], "1. Februar 2027")
        XCTAssertEqual(v["visit_date"], "12 May 2027")
        XCTAssertEqual(v["signer2_organization"], "Example Foundation")
        XCTAssertEqual(v["signature1"], "[signature:signer1________________________]")
        XCTAssertFalse(v["visit_time"]!.isEmpty)
    }

    func testDateRange() {
        XCTAssertEqual(InvitationLetter.dateRange(date("2027-04-30T08:00:00Z"), date("2027-05-03T08:00:00Z")), "30 April – 3 May 2027")
        XCTAssertEqual(InvitationLetter.dateRange(date("2027-05-10T08:00:00Z"), date("2027-05-10T18:00:00Z")), "10 May 2027")
    }

    func testFillRequestsReplaceBodyFirstAndAddSignatureBlock() {
        let v = InvitationLetter.values(context())
        let r = InvitationLetter.fillRequests(values: v, documentText: "Hello {{recipient_name}}\n{{body}}\n")
        XCTAssertNotNil(r.first?["insertText"], "signature block appended when the template has none")
        let replaced = r.compactMap { ($0["replaceAllText"] as? [String: Any]).flatMap { ($0["containsText"] as? [String: Any])?["text"] as? String } }
        XCTAssertEqual(replaced.first, "{{body}}", "body first: it contains placeholders itself")
        XCTAssertTrue(replaced.contains("{{signature2}}"))
        XCTAssertEqual(replaced.count, v.count)
        let withBlock = InvitationLetter.fillRequests(values: v, documentText: "{{body}} {{signature1}} {{signature2}}")
        XCTAssertNil(withBlock.first?["insertText"])
        XCTAssertNotNil(try JSONSerialization.data(withJSONObject: ["requests": r]))
    }

    func testFactCheckOfDates() {
        let now = date("2026-12-17T10:00:00Z"), s = date("2027-04-04T10:00:00Z"), e = date("2027-04-07T10:00:00Z")
        func check(_ t: String, visit: Date? = nil) -> [InvitationLetter.FactCheck.Claim] { InvitationLetter.dateClaims(in: t, start: s, end: e, visit: visit, now: now) }
        let head = "17 December 2026\nDear Dr. Doe:\n"
        XCTAssertEqual(check(head + "A time slot on 14 December 2026 would suit us.").map(\.verdict), [.wrong], "no date of the program")
        XCTAssertTrue(check(head + "on 14 December 2026")[0].note.hasSuffix("Dates in the text: 17 December 2026; 14 December 2026."))
        for ok in ["between April 5 and April 7, 2027", "from 5–7 April 2027", "April 5-7, 2027", "vom 5. bis 7. April 2027", "on 5 April 2027"] {
            XCTAssertEqual(check(head + ok + ". The strategy dates from 3 March 2025."), [], ok)
        }
        for sunday in ["between April 4 and April 7, 2027", "from 4–7 April 2027", "April 4 to 7, 2027", "vom 4. bis 7. April 2027", "4 April – 7 April 2027", "on 4 April 2027"] {
            let c = check(head + sunday + ".")
            XCTAssertEqual(c.map(\.verdict), [.wrong], sunday)
            XCTAssertEqual(c.first?.note, "4 April 2027 is a Sunday. Visits are only possible on working days (5–7 April 2027).")
        }
        XCTAssertEqual(check(head + "on 4 April 2027", visit: date("2027-04-04T08:00:00Z")), [], "planned on the Sunday")
        let other = check(head + "We visit from 5–7 April 2027; a slot on 12. März 2028 is fine.")
        XCTAssertEqual(other.map(\.text), ["12. März 2028"])
        XCTAssertEqual(check(head + "on 5 April 2027", visit: date("2027-04-06T08:00:00Z")).map(\.verdict), [.unclear])
        XCTAssertEqual(check(head + "on 6 April 2027", visit: date("2027-04-06T08:00:00Z")), [])
    }

    func testLettersNameWorkingDaysOnly() {
        func days(_ a: String, _ b: String) -> String { InvitationLetter.workDays(date("\(a)T10:00:00Z"), date("\(b)T10:00:00Z")) }
        XCTAssertEqual(days("2027-04-04", "2027-04-07"), "5–7 April 2027", "starts on a Sunday")
        XCTAssertEqual(days("2027-04-05", "2027-04-07"), "5–7 April 2027")
        XCTAssertEqual(days("2027-04-08", "2027-04-13"), "8–9 April 2027 and 12–13 April 2027")
        XCTAssertEqual(days("2027-04-04", "2027-04-05"), "5 April 2027")
        XCTAssertEqual(days("2027-04-03", "2027-04-04"), "3–4 April 2027", "only a weekend")
        XCTAssertTrue(InvitationLetter.bodyPrompt(sample: "x", values: [:]).system.contains("never a Saturday or Sunday"))
    }

    func testFactCheckAnswer() {
        let letter = "The Example Ministry was founded in 1990. It visits Luxembourg and Brussels. It runs a digital program."
        let page = ToolLink(title: "a", url: "https://example.com/a")
        let answer = """
        {"claims": [{"text": "founded in 1990", "verdict": "confirmed", "basis": "web", "note": "Yes.", "url": "https://example.com/a"},
        {"text": "runs a digital program", "verdict": "confirmed", "basis": "web", "note": "", "url": ""},
        {"text": "Example Ministry", "verdict": "confirmed", "basis": "data", "note": ""},
        {"text": "never in the letter", "verdict": "confirmed", "basis": "web", "url": "https://example.com/a"},
        {"text": "Luxembourg and Brussels", "verdict": "wrong", "basis": "data", "note": "Only Luxembourg.", "url": "http://localhost/x"}]}
        """
        let c = InvitationLetter.parseFactCheck(WebSearchResult(answer: answer, sources: [page]), letter: letter)!
        XCTAssertEqual(c.claims.map(\.verdict), [.wrong, .unclear, .confirmed])
        XCTAssertEqual(c.claims[0].url, "")
        XCTAssertEqual(c.summary, "1 wrong, 1 to check, 1 confirmed")
        let memory = InvitationLetter.parseFactCheck(WebSearchResult(answer: answer, sources: []), letter: letter)!
        XCTAssertEqual(memory.count(.confirmed), 0, "without sources nothing is confirmed")
        XCTAssertNil(InvitationLetter.parseFactCheck(WebSearchResult(answer: "no idea", sources: [page]), letter: letter))
        let q = InvitationLetter.factCheckQuestion(letter: letter, values: ["city": "Luxembourg"])
        XCTAssertTrue(q.contains("the only one): Luxembourg") && q.contains(letter) && q.contains("Planned time of this visit: (not set)"))
    }

    func testDateProblem() {
        let now = date("2026-12-17T10:00:00Z"), visits = [date("2027-04-07T08:00:00Z"), date("2027-04-04T08:00:00Z")]
        func check(_ a: String, _ b: String, _ v: [Date]) -> InvitationLetter.DateProblem? {
            InvitationLetter.dateProblem(start: date("\(a)T10:00:00Z"), end: date("\(b)T10:00:00Z"), visits: v, now: now)
        }
        XCTAssertNil(check("2027-04-04", "2027-04-07", visits))
        XCTAssertNil(check("2027-04-04", "2027-04-07", []), "no visit times yet")
        let past = check("2026-12-14", "2026-12-14", visits)
        XCTAssertEqual(past?.isBlocking, true)
        XCTAssertTrue(past!.message.contains("14 December 2026") && past!.message.contains("4–7 April 2027"), past!.message)
        XCTAssertEqual(past?.suggestion.map { InvitationLetter.dateRange($0.start, $0.end) }, "4–7 April 2027")
        XCTAssertEqual(check("2026-12-17", "2026-12-17", [])?.isBlocking, true, "the placeholder: today")
        XCTAssertEqual(check("2027-04-07", "2027-04-04", [])?.isBlocking, true)
        XCTAssertEqual(check("2027-09-10", "2027-09-14", visits)?.isBlocking, true)
        XCTAssertEqual(check("2027-04-05", "2027-04-07", visits)?.isBlocking, false, "one visit the day before is possible")
    }

    func testAddressNamesThePersonWithoutJobTitle() {
        /// The template text after the requests ran in order, as Google Docs does it.
        func filled(_ template: String, salutation: String) -> String {
            var v = InvitationLetter.values(context()); v["recipient_salutation"] = salutation
            return InvitationLetter.fillRequests(values: v, documentText: template).reduce(template) { t, r in
                guard let a = r["replaceAllText"] as? [String: Any], let k = (a["containsText"] as? [String: Any])?["text"] as? String,
                      let x = a["replaceText"] as? String else { return t }
                return t.replacingOccurrences(of: k, with: x)
            }
        }
        let line = "Attn: {{recipient_salutation}} {{recipient_title}} {{recipient_name}} {{signature1}}"
        XCTAssertTrue(filled(line, salutation: "Dr.").hasPrefix("Attn: Dr. Jane Doe ["))
        XCTAssertTrue(filled(line, salutation: "").hasPrefix("Attn: Jane Doe ["), "no double space without a form of address")
        XCTAssertTrue(filled("{{recipient_salutation}} {{recipient_name}} {{signature1}}", salutation: "").hasPrefix("Jane Doe ["))
        XCTAssertTrue(filled("{{recipient_name}}\n{{recipient_title}}\n{{signature1}}", salutation: "Dr.").hasPrefix("Jane Doe\nAmbassador\n"), "a title on its own line stays")
    }

    func testBodyHasNoEmptyLines() {
        let v = InvitationLetter.values(context(body: "One.\n\nTwo. \n \n\nThree."))
        let r = InvitationLetter.fillRequests(values: v, documentText: "{{body}} {{signature1}}")
        XCTAssertEqual((r.first?["replaceAllText"] as? [String: Any])?["replaceText"] as? String, "One.\nTwo.\nThree.")
    }

    func testTopicDetailsAreBackgroundForTheAI() {
        let v = InvitationLetter.values(context())
        XCTAssertTrue(InvitationLetter.bodyPrompt(sample: "S", values: v, topicDetails: " Who pays? ").prompt.contains("BACKGROUND ON THE TOPIC:\nWho pays?\n"))
        XCTAssertFalse(InvitationLetter.bodyPrompt(sample: "S", values: v).prompt.contains("BACKGROUND"))
    }

    func testContactPerson() {
        var c = context(); c.contact = "Ms. Erika Example"
        let p = InvitationLetter.bodyPrompt(sample: "Sample", values: InvitationLetter.values(c))
        XCTAssertTrue(p.prompt.contains("contact: Ms. Erika Example"))
        func w(_ body: String, sample: String = "Sample", contact: String = "Ms. Erika Example") -> String {
            InvitationLetter.contactWarning(body: body, sample: sample, contact: contact, signers: c.signers)
        }
        XCTAssertEqual(w("Please contact Ms. Erika Example."), "")
        XCTAssertFalse(w("Please contact us.").isEmpty, "configured contact missing")
        XCTAssertFalse(w("Please contact Mr. Doe.", contact: "").isEmpty, "signer named as contact")
        XCTAssertEqual(w("Please contact Mr. Doe.", sample: "Ask Mr. Doe.", contact: ""), "", "the sample names them")
        var s = InvitationLetterSettings(); s.contact = "  Ms. Erika Example "
        XCTAssertEqual(s.effectiveContact, "Ms. Erika Example")
    }

    func testUnfilledPlaceholdersAndMissingTags() {
        XCTAssertEqual(InvitationLetter.unfilledPlaceholders(in: "Dear {{greting}}, {{ city }} {{greting}}"), ["{{greting}}", "{{ city }}"])
        XCTAssertEqual(InvitationLetter.missingSignatureTags(in: "x [signature:signer1___] y"), ["signer2"])
        XCTAssertEqual(InvitationLetter.missingSignatureTags(in: InvitationLetter.signatureTag(0) + InvitationLetter.signatureTag(1)), [])
    }

    func testHideTagRequestsUseUTF16Indexes() throws {
        let tag = InvitationLetter.signatureTag(1)
        let doc: [String: Any] = ["body": ["content": [
            ["paragraph": ["elements": [["startIndex": 1, "textRun": ["content": "Grüße 👋 \(tag)\n"]]]]],
            ["table": ["tableRows": [["tableCells": [["content": [
                ["paragraph": ["elements": [["startIndex": 60, "textRun": ["content": InvitationLetter.signatureTag(0)]]]]],
            ]]]]]]],
        ]]]
        let r = InvitationLetter.hideTagRequests(doc)
        XCTAssertEqual(r.count, 2)
        let range = try XCTUnwrap((r[0]["updateTextStyle"] as? [String: Any])?["range"] as? [String: Int])
        // "Grüße 👋 " = 6 + 2 (emoji is two UTF-16 units) + 1 = 9 units
        XCTAssertEqual(range["startIndex"], 1 + 9)
        XCTAssertEqual(range["endIndex"], 1 + 9 + tag.utf16.count)
        XCTAssertEqual(((r[1]["updateTextStyle"] as? [String: Any])?["range"] as? [String: Int])?["startIndex"], 60)
        XCTAssertTrue(InvitationLetter.plainText(doc).contains(tag))
    }

    // MARK: AI

    func testPromptsAndParsing() {
        let p = InvitationLetter.bodyPrompt(sample: "Sample {{organization}}", values: InvitationLetter.values(context()), notes: "Mention the panel")
        XCTAssertTrue(p.prompt.contains("organization: Example Embassy"))
        XCTAssertFalse(p.prompt.contains("signature1"), "signature tags are not facts")
        XCTAssertFalse(p.prompt.contains("signer") || p.prompt.contains("John Doe"), "the AI must not name signers as the contact")
        XCTAssertTrue(p.system.contains("only point of contact"), "the sample's scheduling contact is kept")
        XCTAssertTrue(p.prompt.contains("Mention the panel"))
        XCTAssertTrue(p.prompt.contains("topic: Digital Democracy"), "the program's topic is a fact for the AI")
        XCTAssertTrue(p.system.contains("guiding topic") && p.system.contains("formal"), "letter is built around the topic, formal register")
        XCTAssertEqual(InvitationLetter.parseBody("```json\n{\"body\": \"Text\\n\\nMore\"}\n```"), "Text\n\nMore")
        XCTAssertNil(InvitationLetter.parseBody("no json"))

        let c = InvitationLetter.checkQuestion(addressee(), organization: "Example Embassy")
        XCTAssertTrue(c.contains("Jane Doe") && c.contains("Ambassador"))
        let page = ToolLink(title: "example.com", url: "https://example.com/staff")
        let now = #"Here: {"status": "current", "explanation": "Listed.", "current_holder": ""}"#
        XCTAssertEqual(InvitationLetter.parseCheck(WebSearchResult(answer: now, sources: [page]))?.isCurrent, true)
        XCTAssertEqual(InvitationLetter.parseCheck(WebSearchResult(answer: now, sources: []))?.isCurrent, false, "not confirmed without a source")
        XCTAssertNil(InvitationLetter.parseCheck(WebSearchResult(answer: "nonsense", sources: [page])))
        let check = InvitationLetter.parseCheck(WebSearchResult(answer: #"{"status": "former", "explanation": "Left in 2026.", "current_holder": "John Doe"}"#, sources: [page]))
        XCTAssertEqual(check?.isCurrent, false)
        XCTAssertEqual(check?.currentHolder, "John Doe")
    }

    // MARK: PandaDoc

    func testPandaDocRequestAndStatus() throws {
        let signers = context().signers
        let d = InvitationLetter.pandaDocCreateData(name: "Letter", signers: signers, opportunityId: "006X")
        let recipients = try XCTUnwrap(d["recipients"] as? [[String: Any]])
        XCTAssertEqual(recipients.map { $0["role"] as? String }, ["signer1", "signer2"])
        XCTAssertEqual(recipients.map { $0["signing_order"] as? Int }, [1, 2])
        XCTAssertEqual(recipients.first?["last_name"] as? String, "Doe")
        XCTAssertEqual(d["parse_form_fields"] as? Bool, false)
        XCTAssertFalse(InvitationLetter.signerRoles.contains { $0.contains("_") }, "PandaDoc roles may not contain underscores")
        XCTAssertNotNil(try JSONSerialization.data(withJSONObject: d))

        XCTAssertEqual(InvitationLetter.status(fromPandaDoc: "document.completed"), .signed)
        XCTAssertEqual(InvitationLetter.status(fromPandaDoc: "document.viewed"), .sentForSignature)
        XCTAssertNil(InvitationLetter.status(fromPandaDoc: "document.draft"))
        XCTAssertTrue(InvitationLetter.isStopped(pandaDoc: "document.declined"))
    }

    func testNamesAndAddress() {
        func name(_ title: String, _ greeting: String = "", _ salutation: String = "") -> String {
            var a = addressee(title: title, greeting: greeting); a.salutation = salutation
            return InvitationLetter.documentName(for: a, organization: "Example Embassy")
        }
        XCTAssertEqual(name("Ambassador"), "Letter to Ambassador Doe")
        XCTAssertEqual(name("Ambassador Extraordinary and Plenipotentiary"), "Letter to Ambassador Doe")
        XCTAssertEqual(name("Deputy Director General, Example Department"), "Letter to Deputy Director General Doe")
        XCTAssertEqual(name("Minister of State/Europe", "Dear Jane:"), "Letter to Minister Doe")
        XCTAssertEqual(name("Head of Unit", "Dear Ambassador Doe:"), "Letter to Ambassador Doe", "office from the greeting")
        XCTAssertEqual(name("Assistant to the Director", "Dear Jane:", "Ms."), "Letter to Ms. Doe")
        XCTAssertEqual(name("Head of Unit"), "Letter to Jane Doe", "no guessed form of address")
        XCTAssertEqual(name("Former Ambassador"), "Letter to Jane Doe")
        XCTAssertEqual(InvitationLetter.documentName(for: nil, organization: "Example Embassy"), "Letter to Example Embassy")
        XCTAssertEqual(InvitationLetter.signedFileName(documentName: "Letter to Ambassador Doe"), "Letter to Ambassador Doe.pdf")
        XCTAssertEqual(InvitationLetter.postalAddress(street: "Example Street 1", postalCode: "10117", city: "Berlin", country: ""),
                       "Example Street 1\n10117 Berlin")
    }

    func testSettingsDecodeOlderData() throws {
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"aiProvider": "Claude"}"#.utf8))
        XCTAssertEqual(s.letters.effectiveFolderName, "Invitation letters")
        XCTAssertTrue(s.letters.adaptWithAI)
        let l = try JSONDecoder().decode(InvitationLetterSettings.self, from: Data(#"{"folderName": "  "}"#.utf8))
        XCTAssertEqual(l.effectiveFolderName, "Invitation letters")
        var typed = InvitationLetterSettings(); typed.sampleText = "  Our text  "
        XCTAssertEqual(typed.effectiveSampleText, "Our text", "text typed in Settings wins over the config file")
    }

    func testLetterFieldsAreInTheCatalog() {
        let ids = Set(SFFieldCatalog.fields.map(\.id))
        XCTAssertFalse(ids.contains("Opportunity.Invitation_Letter_Signer_1__c"), "signers are set per program")
        for f in ["Opportunity.Invitation_Letter_Status__c", "Campaign.Invitation_Letter_Signer_1__c", "Campaign.Invitation_Letter_Signer_2__c",
                  "Campaign.Study_Tour_Topic__c", "Campaign.Study_Tour_Topic_Details__c", "User.Signature_Role__c", "User.Sponsoring_Organization__c"] {
            XCTAssertTrue(ids.contains(f), f)
        }
    }
}

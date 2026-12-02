import XCTest
@testable import StudyToursCore

final class MailContactsTests: XCTestCase {
    private func mail(_ from: String, to: String = "", cc: String = "", subject: String = "Visit", days: Double = 0) -> MailMessage {
        MailMessage(id: UUID().uuidString, threadId: "t", from: from, to: to, subject: subject,
                    date: Date(timeIntervalSince1970: 1_800_000_000 + days * 86400), snippet: "", body: "", labelIds: [], cc: cc)
    }

    private let court = MailContacts.Visit(id: "006A", name: "Court visit", organization: "Example Court", accountId: "001A",
                                           domains: ["court.example.lu"], contactIds: ["003X"])
    private let ministry = MailContacts.Visit(id: "006B", name: "Ministry visit", organization: "Example Ministry", accountId: "001B",
                                              domains: ["ministry.example.lu"])
    private let declined = MailContacts.Visit(id: "006C", name: "Bank visit", organization: "Example Bank", accountId: "001C",
                                              declined: true, domains: ["bank.example.com"])

    func testCollectCountsAddressesAndSkipsTeamAndServices() {
        let mails = [
            mail("\"Doe, Jane\" <jane.doe@court.example.lu>", to: "me@fulbright.example.org", days: 1),
            mail("me@fulbright.example.org", to: "Jane Doe <jane.doe@court.example.lu>, John Roe <john.roe@ministry.example.lu>",
                 cc: "colleague@fulbright.example.org, calendar-notification@google.com", subject: "Agenda", days: 3),
            mail("no-reply@ministry.example.lu", to: "me@fulbright.example.org"),
        ]
        let s = MailContacts.collect(mails, excludeAddresses: ["me@fulbright.example.org"], excludeDomains: ["fulbright.example.org"])
        XCTAssertEqual(s.map(\.address), ["jane.doe@court.example.lu", "john.roe@ministry.example.lu"])
        XCTAssertEqual(s[0].mails, 2)
        XCTAssertEqual(s[0].lastSubject, "Agenda")
        XCTAssertEqual(s[0].displayName, "Doe, Jane")
        XCTAssertEqual(s[0].sentMessageId, mails[0].id)   // the mail Jane sent, not the one she received
        XCTAssertNil(s[1].sentMessageId)
    }

    func testClassifySplitsNewAndUnlinkedAndSuggestsVisits() {
        let sightings = [
            MailContacts.Sighting(address: "jane.doe@court.example.lu", displayName: "Jane Doe", mails: 3, lastDate: Date(), lastSubject: "a"),
            MailContacts.Sighting(address: "john.roe@ministry.example.lu", displayName: "ROE John", mails: 1, lastDate: Date(), lastSubject: "b"),
            MailContacts.Sighting(address: "max.muster@court.example.lu", displayName: "Max Muster", mails: 1, lastDate: Date(), lastSubject: "c"),
            MailContacts.Sighting(address: "linked@court.example.lu", displayName: "Linked", mails: 1, lastDate: Date(), lastSubject: "d"),
            MailContacts.Sighting(address: "member@gmail.com", displayName: "A Member", mails: 1, lastDate: Date(), lastSubject: "e"),
            MailContacts.Sighting(address: "staff@fulbright.example.org", displayName: "Staff", mails: 9, lastDate: Date(), lastSubject: "f"),
            MailContacts.Sighting(address: "info@other.example.net", displayName: "", mails: 2, lastDate: Date(), lastSubject: "g"),
            MailContacts.Sighting(address: "ignored@court.example.lu", displayName: "Ig Nored", mails: 5, lastDate: Date(), lastSubject: "h"),
        ]
        func ref(_ kind: SFRecordRef.Kind, _ id: String, _ email: String, account: String? = nil) -> SFRecordRef {
            SFRecordRef(kind: kind, id: id, name: "Someone", email: email, accountId: account, accountName: account == nil ? nil : "Example Ministry")
        }
        let people: [String: [SFRecordRef]] = [
            "max.muster@court.example.lu": [ref(.contact, "003M", "max.muster@court.example.lu", account: "001B")],
            "linked@court.example.lu": [ref(.contact, "003X", "linked@court.example.lu", account: "001A")],
            "member@gmail.com": [ref(.lead, "00QA", "member@gmail.com")],
            "staff@fulbright.example.org": [ref(.user, "005A", "staff@fulbright.example.org")],
        ]
        let r = MailContacts.classify(sightings, people: people, visits: [court, ministry, declined], ignored: ["ignored@court.example.lu"],
                                      skipLeadIds: ["00QA"])   // the member is a program participant

        XCTAssertEqual(r.newPeople.map(\.address), ["jane.doe@court.example.lu", "john.roe@ministry.example.lu", "info@other.example.net"])
        let jane = r.newPeople[0]
        XCTAssertEqual([jane.firstName, jane.lastName, jane.hostVisit, jane.organization], ["Jane", "Doe", "Example Court", "Example Court"])
        XCTAssertNil(jane.visitId)
        XCTAssertTrue(jane.selected)
        let john = r.newPeople[1]
        XCTAssertEqual([john.firstName, john.lastName, john.hostVisit], ["John", "Roe", "Example Ministry"])
        let info = r.newPeople[2]
        XCTAssertEqual(info.hostVisit, "")
        XCTAssertFalse(info.selected)
        XCTAssertEqual(info.lastName, "")

        // existing contact not on any visit: suggested by its organization, not by its mail domain
        XCTAssertEqual(r.unlinked.map(\.address), ["max.muster@court.example.lu"])
        XCTAssertEqual(r.unlinked[0].visitId, "006B")
        XCTAssertEqual(r.unlinked[0].reason, "same organization")
        XCTAssertEqual(r.visitsWithoutContacts.map(\.id), ["006B"])
    }

    func testSuggestionNeedsAUniqueMatch() {
        let a = MailContacts.Visit(id: "1", name: "A", organization: "A", accountId: "x", domains: ["example.eu"])
        let b = MailContacts.Visit(id: "2", name: "B", organization: "B", accountId: "y", domains: ["example.eu"])
        XCTAssertNil(MailContacts.suggestVisit(address: "p@example.eu", accountId: nil, visits: [a, b]))
        XCTAssertEqual(MailContacts.suggestVisit(address: "p@sub.court.example.lu", accountId: nil, visits: [court, ministry])?.0.id, "006A")
        XCTAssertEqual(MailContacts.suggestVisit(address: "p@bank.example.com", accountId: nil, visits: [court, declined])?.0.id, "006C")
        XCTAssertNil(MailContacts.suggestVisit(address: "p@gmail.com", accountId: nil, visits: [court]))
    }

    func testNamesAndDomains() {
        XCTAssertEqual(MailContacts.splitName(displayName: "Doe, Jane", address: "x@y.z").first, "Jane")
        XCTAssertEqual(MailContacts.splitName(displayName: "DOE Jane Mary", address: "x@y.z").last, "Doe")
        XCTAssertEqual(MailContacts.splitName(displayName: "DOE Jane Mary", address: "x@y.z").first, "Jane Mary")
        XCTAssertEqual(MailContacts.splitName(displayName: "Jane van Doe (Court)", address: "x@y.z").last, "Doe")
        XCTAssertEqual(MailContacts.splitName(displayName: "", address: "jane.doe@example.com").first, "Jane")
        XCTAssertEqual(MailContacts.splitName(displayName: "", address: "jane.doe@example.com").last, "Doe")
        XCTAssertEqual(MailContacts.splitName(displayName: "info@example.com", address: "info@example.com").last, "")
        XCTAssertEqual(MailContacts.domain(fromWebsite: "https://www.court.example.lu/en/about"), "court.example.lu")
        XCTAssertEqual(MailContacts.domain(fromWebsite: "court.example.lu"), "court.example.lu")
        XCTAssertNil(MailContacts.domain(fromWebsite: ""))
        XCTAssertEqual(MailContacts.domains(fromWebsite: "https://visiting.europarl.example.eu/en/x"), ["visiting.europarl.example.eu", "europarl.example.eu"])
        XCTAssertEqual(MailContacts.domains(fromWebsite: "https://ec.example.eu/eurostat"), ["ec.example.eu"])
    }

    func testQueryUsesDomainsCityAndProgramWithinTheWindow() {
        var tour = Tour(name: "Luxembourg", startDate: Date(timeIntervalSince1970: 1_807_000_000), endDate: Date(timeIntervalSince1970: 1_807_300_000))
        tour.city = "Luxembourg"
        tour.campaignName = "2027.04 Luxembourg Study Tour"
        let q = MailContacts.query(tour: tour, visits: [court, ministry])
        XCTAssertTrue(q.hasPrefix("after:2026/"), q)
        XCTAssertTrue(q.contains("{court.example.lu ministry.example.lu \"Luxembourg\""), q)
        XCTAssertTrue(q.contains("\"Luxembourg\""), q)
        XCTAssertTrue(q.contains("\"2027.04 Luxembourg Study Tour\""), q)
        XCTAssertTrue(q.hasSuffix("-in:chats"), q)
    }

    func testSearchDomainsDropSubdomainsAndPrivateServices() {
        XCTAssertEqual(MailContacts.searchDomains(["visiting.europarl.example.eu", "europarl.example.eu", "gmail.com", "Court.example.lu", ""]),
                       ["court.example.lu", "europarl.example.eu"])
    }

    func testRateLimitErrorsAreRecognised() {
        XCTAssertTrue(GoogleClient.isRateLimit(APIError(service: "Google", status: 403, body: "Quota exceeded for quota metric 'Total Query Cost'")))
        XCTAssertTrue(GoogleClient.isRateLimit(APIError(service: "Google", status: 429, body: "")))
        XCTAssertFalse(GoogleClient.isRateLimit(APIError(service: "Google", status: 403, body: "Insufficient Permission")))
    }

    func testAIAnswerFillsTheRows() {
        var rows = [MailContacts.Candidate(address: "jane.doe@court.example.lu", displayName: "jdoe", mails: 2, lastDate: Date(), lastSubject: "Visit"),
                    MailContacts.Candidate(address: "info@court.example.lu", displayName: "", mails: 1, lastDate: Date(), lastSubject: "Visit")]
        let answer = """
        ```json
        {"people": [{"email": "Jane.Doe@court.example.lu", "firstName": "jane", "lastName": "DOE", "company": "Example Court of Justice",
                     "jobTitle": "Head of Protocol", "isPerson": true},
                    {"email": "info@court.example.lu", "firstName": "", "lastName": "", "company": "Example Court of Justice", "isPerson": false}]}
        ```
        """
        XCTAssertEqual(MailContacts.apply(answer, to: &rows), 2)
        XCTAssertEqual([rows[0].firstName, rows[0].lastName, rows[0].organization, rows[0].title], ["Jane", "Doe", "Example Court of Justice", "Head of Protocol"])
        XCTAssertTrue(rows[0].selected)
        XCTAssertTrue(rows[1].isFunctionAddress)
        XCTAssertFalse(rows[1].selected)
        XCTAssertEqual(MailContacts.apply("not json", to: &rows), 0)
    }

    func testPromptCarriesSignatureAndHostHint() {
        var c = MailContacts.Candidate(address: "jane.doe@court.example.lu", displayName: "Jane Doe", mails: 1, lastDate: Date(), lastSubject: "x")
        c.hostVisit = "Example Court"; c.organization = "Example Court"
        let tour = Tour(name: "2027.04 Luxembourg Study Tour", startDate: Date(), endDate: Date())
        let p = MailContacts.extractionPrompt([c], excerpts: [c.address: "Jane Doe\nHead of Protocol"], tour: tour)
        XCTAssertTrue(p.prompt.contains("Head of Protocol"))
        XCTAssertTrue(p.prompt.contains("host organization: Example Court"))
        XCTAssertTrue(p.system.contains("2027.04 Luxembourg Study Tour"))
    }

    func testLeadFields() {
        var c = MailContacts.Candidate(address: "jane.doe@court.example.lu", displayName: "Jane Doe", mails: 3, lastDate: Date(), lastSubject: "Agenda")
        c.firstName = "Jane"; c.lastName = "Doe"; c.organization = "Example Court"; c.title = "Head of Protocol"; c.hostVisit = "Example Court"
        let f = MailContacts.leadFields(c, tourName: "2027.04 Luxembourg Study Tour", leadSource: ("LeadSource", "Other"))
        XCTAssertEqual(f["LastName"] as? String, "Doe")
        XCTAssertEqual(f["Company"] as? String, "Example Court")
        XCTAssertEqual(f["Title"] as? String, "Head of Protocol")
        XCTAssertEqual(f["Website"] as? String, "court.example.lu")
        XCTAssertEqual(f["LeadSource"] as? String, "Other")
        XCTAssertEqual(f["Greeting__c"] as? String, "Dear Jane:")
        XCTAssertTrue((f["Description"] as? String ?? "").contains("Host visit: Example Court"))
        XCTAssertNil(f["CampaignId"])
        // an org without Lead.Description (or Website) gets only what it allows
        let g = MailContacts.leadFields(c, tourName: "T", leadSource: ("LeadSource", "Other"),
                                        allowed: ["FirstName", "LastName", "Email", "Company", "Title", "LeadSource"])
        XCTAssertNil(g["Description"]); XCTAssertNil(g["Website"])
        XCTAssertEqual(g["Company"] as? String, "Example Court")
    }

    func testLeadsThatAreNoParticipantsCanBeRelated() {
        let sightings = ["official@ministry.example.lu", "member@ministry.example.lu", "done@ministry.example.lu"].map {
            MailContacts.Sighting(address: $0, displayName: "X Y", mails: 1, lastDate: Date(), lastSubject: "s")
        }
        let people: [String: [SFRecordRef]] = [
            "official@ministry.example.lu": [SFRecordRef(kind: .lead, id: "00QA", name: "Jane Doe", email: "official@ministry.example.lu",
                                                          accountId: nil, accountName: "Example Ministry")],
            "member@ministry.example.lu": [SFRecordRef(kind: .lead, id: "00QB", name: "John Roe", email: "member@ministry.example.lu",
                                                        accountId: nil, accountName: "Example Ministry")],
            "done@ministry.example.lu": [SFRecordRef(kind: .lead, id: "00QC", name: "Max Muster", email: "done@ministry.example.lu",
                                                      accountId: nil, accountName: "Example Ministry")],
        ]
        let r = MailContacts.classify(sightings, people: people, visits: [court, ministry], skipLeadIds: ["00QB", "00QC"])
        XCTAssertTrue(r.newPeople.isEmpty)
        XCTAssertEqual(r.unlinked.map(\.address), ["official@ministry.example.lu"])
        XCTAssertEqual(r.unlinked[0].existing?.kind, .lead)
        XCTAssertEqual(r.unlinked[0].visitId, "006B")
        XCTAssertEqual(r.unlinked[0].organization, "Example Ministry")
    }

    func testConvertLeadEnvelopeAndResult() {
        let x = SalesforceSOAP.convertLeadEnvelope(sessionId: "tok&en", leadId: "00QA", accountId: "001A", contactId: "003A", convertedStatus: "Qualified")
        XCTAssertTrue(x.contains("<urn:sessionId>tok&amp;en</urn:sessionId>"))
        XCTAssertTrue(x.contains("<urn:accountId>001A</urn:accountId><urn:contactId>003A</urn:contactId><urn:convertedStatus>Qualified</urn:convertedStatus><urn:doNotCreateOpportunity>true</urn:doNotCreateOpportunity><urn:leadId>00QA</urn:leadId>"))
        let ok = """
        <soapenv:Envelope><soapenv:Body><convertLeadResponse><result><accountId>001A</accountId><contactId>003A</contactId>        <leadId>00QA</leadId><opportunityId xsi:nil="true"/><success>true</success></result></convertLeadResponse></soapenv:Body></soapenv:Envelope>
        """
        XCTAssertEqual(SalesforceSOAP.parseConvertResult(ok), .init(success: true, contactId: "003A", accountId: "001A", errors: []))
        let failed = """
        <soapenv:Envelope><soapenv:Body><convertLeadResponse><result><accountId xsi:nil="true"/><contactId xsi:nil="true"/>        <errors><message>Required fields are missing: [Greeting__c]</message><statusCode>REQUIRED_FIELD_MISSING</statusCode></errors>        <success>false</success></result></convertLeadResponse></soapenv:Body></soapenv:Envelope>
        """
        let f = SalesforceSOAP.parseConvertResult(failed)
        XCTAssertFalse(f.success); XCTAssertNil(f.contactId)
        XCTAssertEqual(f.errors, ["Required fields are missing: [Greeting__c]"])
        let fault = "<soapenv:Fault><faultcode>sf:INVALID_SESSION_ID</faultcode><faultstring>INVALID_SESSION_ID: Invalid Session ID</faultstring></soapenv:Fault>"
        XCTAssertEqual(SalesforceSOAP.parseConvertResult(fault).errors, ["INVALID_SESSION_ID: Invalid Session ID"])
    }

    func testIgnoredAddressesSurviveDecoding() throws {
        var tour = Tour(name: "T", startDate: Date(), endDate: Date())
        tour.ignoredContactEmails = ["jane.doe@example.com"]
        let back = try JSONDecoder().decode(Tour.self, from: JSONEncoder().encode(tour))
        XCTAssertEqual(back.ignoredContactEmails, ["jane.doe@example.com"])
    }
}

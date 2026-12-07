import XCTest
@testable import StudyToursCore

/// Feedback form parsing, consent handling and report assembly (fictitious data only).
final class FeedbackTests: XCTestCase {

    /// A form as returned by the Forms API: rating, grid, choice, name, email, consent and two free-text questions.
    let formJSON: [String: Any] = [
        "formId": "form1",
        "info": ["title": "Study Tour Feedback"],
        "responderUri": "https://docs.google.com/forms/d/e/published-id/viewform",
        "items": [
            ["title": "How satisfied were you overall?",
             "questionItem": ["question": ["questionId": "q_overall", "scaleQuestion": ["low": 1, "high": 5]]]],
            ["title": "Rate the visits",
             "questionGroupItem": [
                "grid": ["columns": ["type": "RADIO", "options": [["value": "1"], ["value": "2"], ["value": "3"], ["value": "4"], ["value": "5"]]]],
                "questions": [["questionId": "g_parl", "rowQuestion": ["title": "Parliament"]],
                              ["questionId": "g_emb", "rowQuestion": ["title": "Embassy"]]]]],
            ["title": "Would you recommend the tour?",
             "questionItem": ["question": ["questionId": "q_rec", "choiceQuestion": ["type": "RADIO", "options": [["value": "Yes"], ["value": "No"]]]]]],
            ["title": "Your name (optional)",
             "questionItem": ["question": ["questionId": "q_name", "textQuestion": [String: Any]()]]],
            ["title": "Email",
             "questionItem": ["question": ["questionId": "q_mail", "textQuestion": [String: Any]()]]],
            ["title": "May we quote your answers in our report or in FRANKLY?",
             "questionItem": ["question": ["questionId": "q_consent", "choiceQuestion": ["type": "RADIO", "options": [
                ["value": "Yes, with my name"], ["value": "Yes, but anonymously"], ["value": "No"]]]]]],
            ["title": "What was your highlight?",
             "questionItem": ["question": ["questionId": "q_high", "textQuestion": ["paragraph": true]]]],
            ["title": "Anything else?",
             "questionItem": ["question": ["questionId": "q_else", "textQuestion": ["paragraph": true]]]],
            ["title": "Section header without a question"],
        ],
    ]

    func answer(_ values: String...) -> [String: Any] { ["textAnswers": ["answers": values.map { ["value": $0] }]] }

    var responsesJSON: [[String: Any]] {
        [
            ["responseId": "r1", "answers": [
                "q_overall": answer("5"), "g_parl": answer("5"), "g_emb": answer("4"), "q_rec": answer("Yes"),
                "q_name": answer("Jane Doe"), "q_mail": answer("jane@example.com"), "q_consent": answer("Yes, with my name"),
                "q_high": answer("Meeting the members of parliament was the most inspiring part of the whole week."),
                "q_else": answer("Great")]],
            ["responseId": "r2", "answers": [
                "q_overall": answer("4"), "q_rec": answer("Yes"), "q_name": answer("John Roe"),
                "q_consent": answer("Yes, but anonymously"),
                "q_high": answer("The discussion at the embassy gave me a completely new view on transatlantic relations.")]],
            ["responseId": "r3", "answers": [
                "q_overall": answer("3"), "q_rec": answer("No"), "q_name": answer("Max Muster"), "q_consent": answer("No"),
                "q_high": answer("Too many early mornings, but the content was very good and well organised overall.")]],
        ]
    }

    func testParsesFormQuestionsIncludingGridRows() {
        let f = Feedback.parseForm(formJSON)
        XCTAssertEqual(f.title, "Study Tour Feedback")
        XCTAssertEqual(f.responderURL, "https://docs.google.com/forms/d/e/published-id/viewform")
        XCTAssertEqual(f.questions.count, 9)    // the section header is not a question; the grid gives two rows
        XCTAssertEqual(f.questions.first { $0.id == "g_parl" }?.title, "Rate the visits – Parliament")
        XCTAssertEqual(f.questions.first { $0.id == "g_parl" }?.kind, .scale(low: 1, high: 5))
        XCTAssertEqual(f.questions.first { $0.id == "q_high" }?.kind, .paragraph)
        XCTAssertEqual(f.questions.first { $0.id == "q_name" }?.kind, .text)
    }

    func testDetectsConsentNameAndQuoteQuestions() {
        let r = Feedback.roles(Feedback.parseForm(formJSON))
        XCTAssertEqual(r.consent?.id, "q_consent")
        XCTAssertEqual(r.name?.id, "q_name")
        XCTAssertEqual(r.quoteSources.map(\.id), ["q_high", "q_else"])   // never name or email
        // configured keywords override the built-in list
        XCTAssertNil(Feedback.roles(Feedback.parseForm(formJSON), consentKeywords: ["zustimmung"]).consent)
    }

    /// Only Closed Won visits reach the report — the visit list and the agenda (fictitious data).
    func testReportFactsUseOnlyClosedWonVisits() {
        func visit(_ id: String, _ org: String, _ stage: String) -> HostVisit {
            HostVisit(id: id, name: "Visit \(org)", stage: stage, accountId: nil, organization: org, visitStart: Date(), visitEnd: nil,
                      listDeadline: nil, recipientId: nil, recipientName: "", recipientEmail: "", recipientGreeting: "")
        }
        let visits = [visit("006A", "Example Ministry", "Closed Won"), visit("006B", "Example Agency", "Qualification"),
                      visit("006C", "Example Council", "Closed Lost")]
        var t = Tour(name: "2026.09 Example Study Tour", startDate: Date(), endDate: Date())
        t.city = "Brussels"
        func item(_ title: String, _ kind: AgendaKind, opp: String? = nil, tentative: Bool? = nil) -> AgendaItem {
            var i = AgendaItem(title: title, kind: kind, start: Date(), end: Date()); i.opportunityId = opp; i.tentative = tentative; return i
        }
        t.agenda = [item("Example Ministry", .visit, opp: "006A"), item("Example Agency", .visit, opp: "006B", tentative: true),
                    item("Example Council", .visit, opp: "006C"), item("Unlinked visit", .visit), item("Maybe dinner", .meal, tentative: true),
                    item("Welcome reception", .meal)]
        let (facts, excluded) = Feedback.reportFacts(tour: t, visits: visits, attendees: 12)
        XCTAssertEqual(facts.visits.map(\.organization), ["Example Ministry"])
        XCTAssertEqual(facts.agenda.map(\.title), ["Welcome reception"])
        XCTAssertEqual(Set(excluded), ["Example Agency", "Example Council", "Unlinked visit", "Maybe dinner"])
        let prompt = Feedback.reportPrompt(facts: facts, summary: nil).prompt
        for name in ["Example Agency", "Example Council", "Unlinked visit", "Maybe dinner"] { XCTAssertFalse(prompt.contains(name), name) }
    }

    /// The 2026 form: collected emails instead of a name question, text-column grids, and a free-text
    /// "quote we can publish with your name" question that is both the consent and the only quote source.
    func testPublishQuoteFormCollectingEmails() {
        func q(_ id: String, _ title: String, _ question: [String: Any]) -> [String: Any] {
            ["title": title, "questionItem": ["question": question.merging(["questionId": id]) { a, _ in a }]]
        }
        let text: [String: Any] = ["textQuestion": [String: Any]()]
        let para: [String: Any] = ["textQuestion": ["paragraph": true]]
        let form = Feedback.parseForm(["info": ["title": "Brussels 2026 Study Tour: Post-Trip Feedback & Looking Ahead"], "items": [
            q("sat", "Overall, how satisfied were you with the Brussels Study Tour?", ["ratingQuestion": ["ratingScaleLevel": 5]]),
            q("why", "Regarding the previous question about your satisfaction: can you elaborate / provide more details on your answer?", para),
            q("best", "Which session or site visit was the most interesting and resonated with you the most?",
              ["choiceQuestion": ["type": "RADIO", "options": [["value": "Wednesday: European Parliament"], ["value": "Thursday: NATO Headquarters"]]]]),
            ["title": "How are you satisfied with the organization of the following details?", "questionGroupItem": [
                "grid": ["columns": ["type": "RADIO", "options": [["value": "Neutral"], ["value": "Satisfied"], ["value": "Very Satisfied"]]]],
                "questions": [["questionId": "g_sched", "rowQuestion": ["title": "Schedule"]]]]],
            q("take", "What was your single biggest takeaway or the most insightful moment from the trip?", para),
            q("pub", "Do you have a quote that we can publish with your name? If so, please type here, otherwise leave empty.", text),
            q("inv", "Would you like to get involved in organizing or supporting future study tours?",
              ["choiceQuestion": ["type": "RADIO", "options": [["value": "Yes"], ["value": "No"]]]]),
        ]])
        let roles = Feedback.roles(form)
        XCTAssertEqual(roles.publishQuote?.id, "pub")
        XCTAssertNil(roles.consent)
        XCTAssertNil(roles.name, "the quote question mentions “your name” but is not the name question")
        XCTAssertEqual(roles.quoteSources.map(\.id), ["pub"])

        let quote = "The week in Brussels showed me how much the institutions depend on each other every day."
        let s = Feedback.summarize(form: form, responses: [
            ["sat": ["5"], "g_sched": ["Very Satisfied"], "take": ["Not to be quoted: a long private takeaway about the trip."],
             "pub": [quote], Feedback.respondentEmailKey: ["Jane@Example.com"]],
            ["sat": ["4"], "g_sched": ["Neutral"], "pub": ["  "], Feedback.respondentEmailKey: ["john@example.com"]],
        ], namesByEmail: ["jane@example.com": "Jane Doe", "john@example.com": "John Roe"])
        XCTAssertEqual(s.consented, 1)
        XCTAssertEqual(s.quotes.map(\.text), [quote])
        XCTAssertEqual(s.quotes.first?.attribution, "Jane Doe")
        XCTAssertEqual(s.ratings.map(\.average), [4.5])
        XCTAssertTrue(s.choices.contains { $0.question.hasSuffix("– Schedule") && $0.total == 2 })

        // internal: every free-text answer, anonymous; the publishable quote stays a named quote, not an answer
        XCTAssertEqual(s.answers.map(\.text), ["Not to be quoted: a long private takeaway about the trip."])
        XCTAssertEqual(s.answers.map(\.id), ["A1"])
        XCTAssertNil(s.answers[0].attribution)

        let facts = Feedback.Facts(tourName: "2026.09 Brussels Study Tour", city: "Brussels", start: Date(), end: Date(), attendees: 7, visits: [], agenda: [])
        let (_, internalPrompt) = Feedback.internalReportPrompt(facts: facts, summary: s)
        let (_, externalPrompt) = Feedback.reportPrompt(facts: facts, summary: s)
        // the program's database name is never used, only city and dates
        for prompt in [internalPrompt, externalPrompt] {
            XCTAssertFalse(prompt.contains("2026.09"))
            XCTAssertTrue(prompt.contains("European Fulbright Study Tour to Brussels"))
        }
        // the publication prompt has the general mood in words, no figures, and no anonymous answers
        XCTAssertTrue(externalPrompt.contains("Overall, how satisfied were you with the Brussels Study Tour?: very positive"))
        XCTAssertFalse(externalPrompt.contains("average 4"))
        XCTAssertFalse(externalPrompt.contains("(of 2)"))
        XCTAssertFalse(externalPrompt.contains("private takeaway"))
        XCTAssertTrue(internalPrompt.contains("average 4.5"))
        XCTAssertTrue(internalPrompt.contains("A1: Not to be quoted"))
        for secret in ["Jane", "John", "example.com"] { XCTAssertFalse(internalPrompt.contains(secret)) }

        let draft = Feedback.Draft(title: "T", lead: "Lead {{A1}}", sections: [.init(heading: "H", paragraphs: ["P {{Q1}} {{A1}}"])],
                                   highlightQuotes: ["A1", "Q1"])
        // the publication report drops anonymous answers even if the AI used their markers
        let external = Feedback.reportHTML(draft, summary: s, facts: facts)
        XCTAssertFalse(external.contains("FOR PUBLICATION"))   // no banner in the publication report
        XCTAssertFalse(external.contains("private takeaway"))
        XCTAssertTrue(external.contains("— Jane Doe"))
        // the internal report quotes answers anonymously and names only the publishable quote
        let internalHTML = Feedback.internalReportHTML(draft, summary: s, facts: facts)
        XCTAssertTrue(internalHTML.hasPrefix("<html><head><meta charset=\"utf-8\"></head><body><p style=\"color:#b71c1c\"><b>INTERNAL"))
        XCTAssertTrue(internalHTML.contains("“Not to be quoted: a long private takeaway about the trip.” — a participant"))
        XCTAssertTrue(internalHTML.contains("— Jane Doe"))
        XCTAssertFalse(internalHTML.contains("John"))
        XCTAssertFalse(internalHTML.contains("example.com"))
        // neither document has an editors' section or appendix
        for html in [external, internalHTML] {
            XCTAssertFalse(html.contains("editors"))
            XCTAssertFalse(html.contains("Appendix"))
            XCTAssertFalse(html.contains("Feedback in numbers"))
        }
    }

    func testConsentIsConservative() {
        XCTAssertEqual(Feedback.consent(["Yes, with my name"]), .named)
        XCTAssertEqual(Feedback.consent(["Ja, namentlich"]), .named)
        XCTAssertEqual(Feedback.consent(["Yes, but anonymously"]), .anonymous)
        XCTAssertEqual(Feedback.consent(["Yes, but not with my name"]), .anonymous)
        XCTAssertEqual(Feedback.consent(["Ja, aber nicht namentlich"]), .anonymous)
        XCTAssertEqual(Feedback.consent(["Yes"]), .anonymous)            // a plain yes never publishes a name
        XCTAssertEqual(Feedback.consent(["I agree that my answers may be quoted"]), .anonymous)
        XCTAssertEqual(Feedback.consent(["No"]), .none)
        XCTAssertEqual(Feedback.consent(["Nein"]), .none)
        XCTAssertEqual(Feedback.consent(["I do not want to be quoted"]), .none)
        XCTAssertEqual(Feedback.consent(["No, not even anonymously"]), .none)
        XCTAssertEqual(Feedback.consent(["Nächstes Jahr vielleicht"]), .none)  // "Jahr" is not "ja"; unclear = no
        XCTAssertEqual(Feedback.consent([]), .none)
        XCTAssertEqual(Feedback.consent(["  "]), .none)
    }

    func testSummaryUsesOnlyConsentedQuotesWithChosenAttribution() {
        let s = Feedback.summarize(form: Feedback.parseForm(formJSON), responses: Feedback.parseResponses(responsesJSON))
        XCTAssertEqual(s.responseCount, 3)
        XCTAssertEqual(s.consented, 2)
        XCTAssertEqual(s.named, 1)
        XCTAssertEqual(s.quotes.map(\.id), ["Q1", "Q2"])
        XCTAssertEqual(s.quotes[0].attribution, "Jane Doe")
        XCTAssertNil(s.quotes[1].attribution)                            // anonymous: the name is never attached
        XCTAssertFalse(s.quotes.contains { $0.text.contains("early mornings") })   // declined
        XCTAssertFalse(s.quotes.contains { $0.text == "Great" })                   // too short to be a quote
        let overall = s.ratings.first { $0.question == "How satisfied were you overall?" }
        XCTAssertEqual(overall?.average ?? 0, 4.0, accuracy: 0.001)
        XCTAssertEqual(overall?.count, 3)
        XCTAssertEqual(s.ratings.first { $0.question == "Rate the visits – Parliament" }?.count, 1)
        let rec = s.choices.first { $0.question == "Would you recommend the tour?" }
        XCTAssertEqual(rec?.counts.map(\.option), ["Yes", "No"])
        XCTAssertEqual(rec?.counts.map(\.count), [2, 1])
        XCTAssertFalse(s.choices.contains { $0.question.hasPrefix("May we quote") })   // consent answers are not statistics
    }

    func testNoConsentQuestionMeansNoQuotes() {
        var json = formJSON
        json["items"] = (formJSON["items"] as! [[String: Any]]).filter { ($0["title"] as? String)?.hasPrefix("May we") != true }
        let s = Feedback.summarize(form: Feedback.parseForm(json), responses: Feedback.parseResponses(responsesJSON))
        XCTAssertNil(s.roles.consent)
        XCTAssertTrue(s.quotes.isEmpty)
    }

    func testPromptHasNoNamesOrEmails() {
        let s = Feedback.summarize(form: Feedback.parseForm(formJSON), responses: Feedback.parseResponses(responsesJSON))
        let facts = Feedback.Facts(tourName: "Study Tour Example City 2027", city: "Example City",
                                   start: Date(timeIntervalSince1970: 1_800_000_000), end: Date(timeIntervalSince1970: 1_800_259_200),
                                   attendees: 25, visits: [(organization: "Example Parliament", date: nil, speakers: ["Speaker A"])],
                                   agenda: [])
        let p = Feedback.reportPrompt(facts: facts, summary: s).prompt
        XCTAssertTrue(p.contains("Q1: "))
        XCTAssertTrue(p.contains("Example Parliament — speakers: Speaker A"))
        XCTAssertTrue(p.contains("Number of participants: 25"))
        for secret in ["Jane Doe", "John Roe", "Max Muster", "jane@example.com", "early mornings"] {
            XCTAssertFalse(p.contains(secret), "\(secret) must not be sent to the AI")
        }
    }

    func testReportInsertsQuotesVerbatimAndEscapes() {
        let s = Feedback.summarize(form: Feedback.parseForm(formJSON), responses: Feedback.parseResponses(responsesJSON))
        let draft = Feedback.Draft(title: "A week in <Example City>", lead: "Twenty-five alumni travelled.",
                                   sections: [.init(heading: "Highlights", paragraphs: ["One participant put it this way: {{Q1}} Others agreed {{ Q2 }}. {{Q99}}"])],
                                   highlightQuotes: ["Q2", "Q7"])
        let facts = Feedback.Facts(tourName: "T", city: "", start: Date(), end: Date(), attendees: nil, visits: [], agenda: [])
        let html = Feedback.reportHTML(draft, summary: s, facts: facts)
        XCTAssertTrue(html.contains("A week in &lt;Example City&gt;"))
        XCTAssertTrue(html.contains("“Meeting the members of parliament was the most inspiring part of the whole week.” — Jane Doe"))
        XCTAssertTrue(html.contains("transatlantic relations.” — a participant"))
        XCTAssertFalse(html.contains("{{"))                                  // unknown marker Q99 removed
        XCTAssertFalse(html.contains("Voices from the participants"))      // Q2 is already quoted in the text, Q7 unknown
        XCTAssertFalse(html.contains("John Roe"))                            // anonymous respondent's name never appears
        XCTAssertFalse(html.contains("Max Muster"))
        XCTAssertFalse(html.contains("For the editors"))                  // no editors' section any more
        XCTAssertFalse(html.contains("FOR PUBLICATION"))
    }

    func testDraftDecodesFromAIOutput() {
        let text = """
        ```json
        {"title": "T", "lead": "L", "sections": [{"heading": "H", "paragraphs": ["P {{Q1}}"]}], "highlightQuotes": []}
        ```
        """
        XCTAssertEqual(Assistant.decode(Feedback.Draft.self, from: text)?.sections.first?.paragraphs, ["P {{Q1}}"])
    }

    func testDriveNamesAndFormLinks() {
        XCTAssertEqual(DriveStructure.id(from: DriveStructure.formEditURL("1AbCdEfGhIjKlMnOpQ")), "1AbCdEfGhIjKlMnOpQ")
        XCTAssertEqual(DriveStructure.feedbackFormName(program: "Study Tour X"), "Study Tour X – Feedback")
        XCTAssertEqual(DriveStructure.reportName(program: "Study Tour X"), "Study Tour X – Report (for publication)")
        XCTAssertEqual(DriveStructure.internalReportName(program: "Study Tour X"), "Study Tour X – Report (INTERNAL)")
        XCTAssertEqual(SFMap["program.feedbackForm"], "Feedback_Form__c")
        XCTAssertTrue(PhasePlan.defaultTasks().contains { $0.title.contains("feedback form") && $0.phase == .submissions })
    }

    func testOlderTourDataStillDecodes() throws {
        let t = try JSONDecoder().decode(Tour.self, from: Data(#"{"name": "Old tour"}"#.utf8))
        XCTAssertEqual(t.feedbackFormId, "")
        XCTAssertEqual(t.reportDocId, "")
        XCTAssertEqual(t.feedbackResponsesId, "")
    }

    func testLinkedFilesMapToProgramFieldsAndURLs() {
        XCTAssertEqual(SFMap[DriveStructure.LinkedFile.feedbackResponses.mappingKey], "Feedback_Responses__c")
        XCTAssertEqual(SFMap[DriveStructure.LinkedFile.report.mappingKey], "Report_External__c")
        XCTAssertEqual(SFMap[DriveStructure.LinkedFile.internalReport.mappingKey], "Report_Internal__c")
        XCTAssertTrue(SFMap.customFields.contains { $0 == ("Campaign", "Feedback_Responses__c") })
        XCTAssertTrue(SFMap.customFields.contains { $0 == ("Campaign", "Report_External__c") })
        XCTAssertTrue(SFMap.customFields.contains { $0 == ("Campaign", "Report_Internal__c") })
        let sheet = DriveStructure.LinkedFile.feedbackResponses.url("1SheetIdAbCdEfGh")
        XCTAssertEqual(sheet, "https://docs.google.com/spreadsheets/d/1SheetIdAbCdEfGh/edit")
        XCTAssertEqual(DriveStructure.id(from: sheet), "1SheetIdAbCdEfGh")
        XCTAssertEqual(DriveStructure.id(from: DriveStructure.LinkedFile.report.url("1DocIdAbCdEfGhIj")), "1DocIdAbCdEfGhIj")
        XCTAssertEqual(DriveStructure.LinkedFile.feedbackResponses.mimeType, "application/vnd.google-apps.spreadsheet")
        XCTAssertEqual(DriveStructure.LinkedFile.report.mimeType, "application/vnd.google-apps.document")
    }

    func testRecentFilesQueryEscapesTheSearch() {
        XCTAssertEqual(DriveStructure.recentFilesQuery(mimeType: "application/vnd.google-apps.document"),
                       "mimeType = 'application/vnd.google-apps.document' and trashed = false")
        XCTAssertEqual(DriveStructure.recentFilesQuery(mimeType: "m", nameContains: "  Jane's \\ report "),
                       "mimeType = 'm' and trashed = false and name contains 'Jane\\'s \\\\ report'")
    }

    func testParsesDriveFileList() {
        let json: [String: Any] = ["files": [
            ["id": "1abc", "name": "Study Tour X – Feedback (Responses)", "modifiedTime": "2027-05-02T10:15:00.000Z",
             "viewedByMeTime": "2027-05-03T08:00:00.000Z", "owners": [["displayName": "Jane Doe"]],
             "webViewLink": "https://docs.google.com/spreadsheets/d/1abc/edit"],
            ["name": "no id is skipped"],
            ["id": "2def"],
        ]]
        let files = DriveStructure.DriveFile.list(from: json)
        XCTAssertEqual(files.map(\.id), ["1abc", "2def"])
        XCTAssertEqual(files[0].owner, "Jane Doe")
        XCTAssertEqual(files[0].viewedByMe, ISO8601DateFormatter().date(from: "2027-05-03T08:00:00Z"))
        XCTAssertEqual(files[1].name, "(untitled)")
        XCTAssertNil(files[1].modified)
    }

    // MARK: Reviewers' comments on the first drafts (fictitious data)

    func testSignatureUnderAnAnswerIsRemoved() {
        XCTAssertEqual(Feedback.strippingSignature("Thank you all for a memorable trip! Jane Doe", name: "Jane Doe"),
                       "Thank you all for a memorable trip!")
        XCTAssertEqual(Feedback.strippingSignature("Great week. – Jane", name: "Jane Doe"), "Great week.")
        XCTAssertEqual(Feedback.strippingSignature("Great week.\nJANE DOE ", name: "Jane Doe"), "Great week.")
        // a name inside the text, or no name, stays
        XCTAssertEqual(Feedback.strippingSignature("I thanked Jane Doe", name: "Jane Doe"), "I thanked Jane Doe")
        XCTAssertEqual(Feedback.strippingSignature("Great week. Jane Doe", name: nil), "Great week. Jane Doe")
        XCTAssertEqual(Feedback.strippingSignature("Jane Doe", name: "Jane Doe"), "Jane Doe")
    }

    func testDatesUseOrdinalDays() {
        XCTAssertEqual([1, 2, 3, 4, 11, 12, 13, 21, 22, 23, 30, 31].map(Feedback.ordinal),
                       ["1st", "2nd", "3rd", "4th", "11th", "12th", "13th", "21st", "22nd", "23rd", "30th", "31st"])
        let d = DateComponents(calendar: .current, year: 2026, month: 10, day: 2).date!
        XCTAssertEqual(Feedback.date(d), "2nd October 2026")
        XCTAssertEqual(Feedback.date(d, month: false, year: false), "2nd")
    }

    func testInternalPromptStatesTheResponseRateAndTheRules() {
        let summary = Feedback.Summary(responseCount: 7, roles: .init(consent: nil, name: nil, quoteSources: []), ratings: [], choices: [],
                                       quotes: [], consented: 0, named: 0, answers: [])
        let facts = Feedback.Facts(tourName: "x", city: "Example City", start: Date(), end: Date(), attendees: 38,
                                   visits: [(organization: "Example Agency", date: nil, speakers: ["Jane Doe, Adviser"])], agenda: [])
        let (system, prompt) = Feedback.internalReportPrompt(facts: facts, summary: summary)
        XCTAssertTrue(prompt.contains("7 responses from 38 participants, a response rate of 18% — preliminary"))
        XCTAssertTrue(system.contains("Never use these words or phrases"))
        XCTAssertTrue(system.contains("at every visit, not only at some"))
        XCTAssertTrue(prompt.contains("can't remember her name"))
        let publication = Feedback.reportPrompt(facts: facts, summary: nil)
        XCTAssertTrue(publication.system.contains("Never use these words or phrases"))
        XCTAssertTrue(publication.system.contains("at every visit, not only at some"))
    }

    func testStyleCheckFindsRejectedWordsAndAsksForARevisionKeepingMarkers() throws {
        let d = Feedback.Draft(title: "Inside the Heart of Europe", lead: "An unparalleled week.",
                               sections: [.init(heading: "Visits", paragraphs: ["It was a deep-dive into EU summits. {{Q1}} [[V1]]"])],
                               highlightQuotes: nil)
        XCTAssertEqual(Feedback.styleFindings(d), ["unparalleled", "deep-dive", "heart of Europe", "EU summits"])
        let plain = Feedback.Draft(title: "A week in Example City", lead: "Twenty alumni visited three institutions.",
                                   sections: [], highlightQuotes: nil)
        XCTAssertTrue(Feedback.styleFindings(plain).isEmpty)
        let r = try XCTUnwrap(Feedback.revisionPrompt(d, findings: Feedback.styleFindings(d)))
        XCTAssertTrue(r.prompt.contains("{{Q1}} [[V1]]"))
        XCTAssertTrue(r.prompt.contains("“unparalleled”"))
        XCTAssertEqual(d.quotedIds, ["Q1"])
    }
}

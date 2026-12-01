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
        XCTAssertTrue(p.contains("Q1 (answer to"))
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
        XCTAssertTrue(html.contains("Voices from the participants"))
        XCTAssertFalse(html.contains("John Roe"))                            // anonymous respondent's name never appears
        XCTAssertFalse(html.contains("Max Muster"))
        XCTAssertTrue(html.contains("For the editors"))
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
        XCTAssertEqual(DriveStructure.reportName(program: "Study Tour X"), "Study Tour X – Report")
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
        XCTAssertEqual(SFMap[DriveStructure.LinkedFile.report.mappingKey], "Feedback_Report__c")
        XCTAssertTrue(SFMap.customFields.contains { $0 == ("Campaign", "Feedback_Responses__c") })
        XCTAssertTrue(SFMap.customFields.contains { $0 == ("Campaign", "Feedback_Report__c") })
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
}

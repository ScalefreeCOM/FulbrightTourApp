import XCTest
@testable import StudyToursCore

final class FormAutoFillTests: XCTestCase {
    private func date(_ s: String) -> Date {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.date(from: s)!
    }
    private var values: FormAutoFill.Values {
        FormAutoFill.values(tourName: "2027.09 Brussels Study Tour", city: "Brussels",
                            start: date("2027-09-13 00:00"), end: date("2027-09-17 00:00"),
                            visits: [("Example Ministry", date("2027-09-14 09:00")), ("Example Agency", nil)],
                            sessions: [("Welcome dinner", date("2027-09-13 19:00"))])
    }

    private func grid(_ title: String, rows: [String] = ["Row"]) -> [String: Any] {
        ["itemId": "g1", "title": title, "questionGroupItem": [
            "grid": ["columns": ["type": "RADIO", "options": [["value": "1"], ["value": "5"]]]],
            "questions": rows.map { ["questionId": "q-\($0)", "required": true, "rowQuestion": ["title": $0]] },
        ] as [String: Any]]
    }
    private func scale(_ id: String, _ title: String) -> [String: Any] {
        ["itemId": id, "title": title, "questionItem": ["question": ["questionId": "q\(id)", "scaleQuestion": ["low": 1, "high": 5, "highLabel": "Great in {{city}}"]]]]
    }

    func testValuesForATour() {
        let v = values
        XCTAssertEqual(v.text["city"], "Brussels")
        XCTAssertEqual(v.text["year"], "2027")
        XCTAssertEqual(v.text["dates"], "13–17 September 2027")
        XCTAssertEqual(v.visits, ["Tuesday: Example Ministry", "Example Agency"])
        XCTAssertEqual(v.sessions, ["Monday: Welcome dinner"])
        XCTAssertEqual(v.agenda, ["Monday: Welcome dinner", "Tuesday: Example Ministry", "Example Agency"])
    }

    func testTextPlaceholdersEverywhere() {
        let form: [String: Any] = [
            "info": ["title": "Feedback: {{ Tour }}", "description": "Your days in {{city}}, {{dates}}"],
            "items": [
                ["itemId": "a", "title": "Would you recommend a tour to {{city}}?",
                 "questionItem": ["question": ["questionId": "qa", "choiceQuestion": ["type": "RADIO", "options": [["value": "Yes, {{city}} again"], ["value": "No"]]]]]],
                ["itemId": "b", "title": "Anything else?", "questionItem": ["question": ["questionId": "qb", "textQuestion": [:] as [String: Any]]]],
            ],
        ]
        let plan = FormAutoFill.plan(form: form, template: nil, values: values)
        XCTAssertEqual(plan.requests.count, 2)
        let info = (plan.requests[0]["updateFormInfo"] as? [String: Any])?["info"] as? [String: Any]
        XCTAssertEqual(info?["title"] as? String, "Feedback: 2027.09 Brussels Study Tour")
        XCTAssertEqual(info?["description"] as? String, "Your days in Brussels, 13–17 September 2027")
        let upd = plan.requests[1]["updateItem"] as? [String: Any]
        let item = upd?["item"] as? [String: Any]
        XCTAssertEqual(item?["title"] as? String, "Would you recommend a tour to Brussels?")
        XCTAssertEqual(item?["itemId"] as? String, "a")
        XCTAssertEqual((upd?["location"] as? [String: Any])?["index"] as? Int, 0)
        let opts = ((item?["questionItem"] as? [String: Any])?["question"] as? [String: Any])?["choiceQuestion"] as? [String: Any]
        XCTAssertEqual((opts?["options"] as? [[String: Any]])?.first?["value"] as? String, "Yes, Brussels again")
    }

    func testGridRowsBecomeTheVisits() throws {
        let form: [String: Any] = ["info": ["title": "Feedback"], "items": [grid("How did you like the visits? {{visits}}")]]
        let plan = FormAutoFill.plan(form: form, template: nil, values: values)
        let item = try XCTUnwrap((plan.requests.first?["updateItem"] as? [String: Any])?["item"] as? [String: Any])
        XCTAssertEqual(item["title"] as? String, "How did you like the visits?")
        let rows = (item["questionGroupItem"] as? [String: Any])?["questions"] as? [[String: Any]] ?? []
        XCTAssertEqual(rows.compactMap { ($0["rowQuestion"] as? [String: Any])?["title"] as? String },
                       ["Tuesday: Example Ministry", "Example Agency"])
        XCTAssertNil(rows.first?["questionId"])
        XCTAssertEqual(rows.first?["required"] as? Bool, true)
        XCTAssertEqual(plan.filled, ["Grid “How did you like the visits?”: 2 visits"])
    }

    func testQuestionRepeatedPerVisit() {
        let form: [String: Any] = ["info": ["title": "Feedback"], "items": [
            scale("1", "Intro"), scale("2", "How useful was the visit to {{visit}}?"), scale("3", "Overall"),
        ]]
        let plan = FormAutoFill.plan(form: form, template: nil, values: values)
        let kinds = plan.requests.map { $0.keys.first ?? "" }
        // text updates first (high labels with {{city}}), then delete the marked question and create one per visit
        XCTAssertEqual(kinds, ["updateItem", "updateItem", "deleteItem", "createItem", "createItem"])
        let created = plan.requests.compactMap { ($0["createItem"] as? [String: Any]) }
        XCTAssertEqual(created.compactMap { ($0["item"] as? [String: Any])?["title"] as? String },
                       ["How useful was the visit to Tuesday: Example Ministry?", "How useful was the visit to Example Agency?"])
        XCTAssertEqual(created.compactMap { ($0["location"] as? [String: Any])?["index"] as? Int }, [1, 2])
        let q = ((created.first?["item"] as? [String: Any])?["questionItem"] as? [String: Any])?["question"] as? [String: Any]
        XCTAssertNil(q?["questionId"])
        XCTAssertEqual((q?["scaleQuestion"] as? [String: Any])?["highLabel"] as? String, "Great in Brussels")
    }

    func testFilledQuestionsAreFoundAgainThroughTheTemplate() {
        let template: [String: Any] = ["info": ["title": "T"], "items": [
            grid("Visits in {{city}} {{visits}}"), scale("t2", "How useful was the visit to {{visit}}?"),
        ]]
        // a copy filled earlier with one visit
        let copy: [String: Any] = ["info": ["title": "T"], "items": [
            grid("Visits in Brussels", rows: ["Old visit"]), scale("c2", "How useful was the visit to Old visit?"), scale("c3", "Overall"),
        ]]
        let plan = FormAutoFill.plan(form: copy, template: template, values: values)
        let kinds = plan.requests.map { $0.keys.first ?? "" }
        // "Overall" (index 2) only gets its {{city}} label filled; then the visit question is rebuilt, then the grid
        XCTAssertEqual(kinds, ["updateItem", "deleteItem", "createItem", "createItem", "updateItem"])
        XCTAssertEqual(((plan.requests[0]["updateItem"] as? [String: Any])?["location"] as? [String: Any])?["index"] as? Int, 2)
        XCTAssertEqual(((plan.requests[1]["deleteItem"] as? [String: Any])?["location"] as? [String: Any])?["index"] as? Int, 1)
        let rows = ((((plan.requests[4]["updateItem"] as? [String: Any])?["item"] as? [String: Any])?["questionGroupItem"] as? [String: Any])?["questions"] as? [[String: Any]])?.count
        XCTAssertEqual(rows, 2)
    }

    private func choice(_ id: String, _ title: String, _ options: [[String: Any]]) -> [String: Any] {
        ["itemId": id, "title": title, "questionItem": ["question": ["questionId": "q\(id)", "required": true,
            "choiceQuestion": ["type": "RADIO", "options": options]]]]
    }

    func testAnswerOptionsBecomeTheAgenda() throws {
        let form: [String: Any] = ["info": ["title": "F"], "items": [
            choice("s", "Which session or site visit was the most interesting?", [["value": "{{ Agenda }}"], ["isOther": true]]),
        ]]
        let plan = FormAutoFill.plan(form: form, template: nil, values: values)
        let item = try XCTUnwrap((plan.requests.first?["updateItem"] as? [String: Any])?["item"] as? [String: Any])
        let q = (item["questionItem"] as? [String: Any])?["question"] as? [String: Any]
        let opts = (q?["choiceQuestion"] as? [String: Any])?["options"] as? [[String: Any]] ?? []
        XCTAssertEqual(opts.compactMap { $0["value"] as? String }, ["Monday: Welcome dinner", "Tuesday: Example Ministry", "Example Agency"])
        XCTAssertEqual(opts.last?["isOther"] as? Bool, true)       // "Other" stays
        XCTAssertEqual(q?["questionId"] as? String, "qs")             // same question, answers stay comparable
        XCTAssertEqual(plan.filled, ["Answers of “Which session or site visit was the most interesting?”: 3 visits and sessions"])

        // filled before: found again through the template and refreshed
        let copy: [String: Any] = ["info": ["title": "F"], "items": [
            choice("s", "Which session or site visit was the most interesting?", [["value": "Old visit"], ["isOther": true]]),
        ]]
        let again = FormAutoFill.plan(form: copy, template: form, values: values)
        let opts2 = ((((again.requests.first?["updateItem"] as? [String: Any])?["item"] as? [String: Any])?["questionItem"] as? [String: Any])?["question"] as? [String: Any])
        XCTAssertEqual(((opts2?["choiceQuestion"] as? [String: Any])?["options"] as? [[String: Any]])?.count, 4)
    }

    func testWaitsWhenThereAreNoVisitsYet() {
        var v = values; v.visits = []
        let form: [String: Any] = ["info": ["title": "F"], "items": [grid("Visits in {{city}} {{visits}}")]]
        let plan = FormAutoFill.plan(form: form, template: nil, values: v)
        XCTAssertEqual(plan.waiting, ["“Visits in Brussels” — no visits yet"])
        // the city is filled in, the marker stays for later
        let item = (plan.requests.first?["updateItem"] as? [String: Any])?["item"] as? [String: Any]
        XCTAssertEqual(item?["title"] as? String, "Visits in Brussels {{visits}}")
    }
}

final class PublishQuoteTests: XCTestCase {
    func testQuoteQuestionIsTheConsentAndNamesComeFromTheEmail() {
        let form = Feedback.Form(title: "F", responderURL: "", questions: [
            .init(id: "sat", title: "Overall, how satisfied were you with the Brussels Study Tour?", kind: .scale(low: 1, high: 5)),
            .init(id: "why", title: "Why was this session the most interesting of the program?", kind: .paragraph),
            .init(id: "q", title: "Do you have a quote that we can publish with your name? If so, please type here, otherwise leave empty.", kind: .paragraph),
        ])
        let roles = Feedback.roles(form)
        XCTAssertEqual(roles.publishQuote?.id, "q")
        XCTAssertNil(roles.consent)
        XCTAssertEqual(roles.quoteSources.map(\.id), ["q"])        // other free texts are not quoted
        let responses: [[String: [String]]] = [
            ["sat": ["5"], "why": ["A long answer about the visit that would be quotable otherwise."], "q": ["A tour I will never forget!"],
             Feedback.respondentEmailKey: ["Jane.Doe@example.com"]],
            ["sat": ["4"], "q": ["No"], Feedback.respondentEmailKey: ["john@example.com"]],
            ["sat": ["3"], "q": ["Great people, great places."], Feedback.respondentEmailKey: ["unknown@example.com"]],
        ]
        let s = Feedback.summarize(form: form, responses: responses, namesByEmail: ["jane.doe@example.com": "Jane Doe"])
        XCTAssertEqual(s.quotes.map(\.text), ["A tour I will never forget!", "Great people, great places."])
        XCTAssertEqual(s.quotes.map(\.attribution), ["Jane Doe", nil])
        XCTAssertEqual(s.consented, 2)
        XCTAssertEqual(s.named, 1)
        XCTAssertEqual(s.ratings.first?.count, 3)
    }

    func testRespondentEmailIsParsed() {
        let parsed = Feedback.parseResponses([["respondentEmail": "jane@example.com",
                                               "answers": ["q": ["textAnswers": ["answers": [["value": "Hi"]]]]]]])
        XCTAssertEqual(parsed.first?[Feedback.respondentEmailKey], ["jane@example.com"])
        XCTAssertEqual(parsed.first?["q"], ["Hi"])
    }
}

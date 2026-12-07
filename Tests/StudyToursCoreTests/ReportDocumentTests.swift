import XCTest
@testable import StudyToursCore

/// Filling the report template (fictitious data only).
final class ReportDocumentTests: XCTestCase {

    /// A Docs API document: "Header\n" (1–8), "{{title}}\n" (8–18), "{{body}}\n" (18–27).
    let template: [String: Any] = ["body": ["content": [
        ["endIndex": 1, "sectionBreak": [String: Any]()],
        ["startIndex": 1, "endIndex": 8, "paragraph": ["elements": [["startIndex": 1, "textRun": ["content": "Header\n"]]]]],
        ["startIndex": 8, "endIndex": 18, "paragraph": ["elements": [["startIndex": 8, "textRun": ["content": "{{title}}\n"]]]]],
        ["startIndex": 18, "endIndex": 27, "paragraph": ["elements": [["startIndex": 18, "textRun": ["content": "{{body}}\n"]]]]],
    ]]]

    let quotes = [Feedback.Quote(id: "Q1", text: "Brussels was eye-opening.", attribution: "Jane Doe", question: "Quote?"),
                  Feedback.Quote(id: "A1", text: "Too rushed on Thursday.", attribution: nil, question: "Pacing?")]

    let draft = Feedback.Draft(title: "A week in Brussels", lead: "Lead {{Q1}}",
                               sections: [.init(heading: "Visits", paragraphs: ["As one put it, {{A1}} Then {{Q9}} more."])],
                               highlightQuotes: ["Q1"])

    func testResolvesMarkersWithExactItalicRanges() {
        let r = ReportDocument.resolve("As one put it, {{A1}} Then {{Q9}} more.", quotes: quotes)
        XCTAssertEqual(r.text, "As one put it, “Too rushed on Thursday.” — a participant Then more.")
        let ns = r.text as NSString
        XCTAssertEqual(r.italic.count, 1)
        XCTAssertEqual(ns.substring(with: NSRange(location: r.italic[0].lowerBound, length: r.italic[0].count)), "“Too rushed on Thursday.”")
    }

    func testBlocksSkipWhatTheTemplateHasPlaceholdersFor() {
        let b = ReportDocument.blocks(draft, quotes: quotes, highlightsHeading: "Voices", classification: "INTERNAL", templateText: "{{title}}\n{{body}}")
        // Q1 is already quoted in the lead: not highlighted again
        XCTAssertEqual(b.map(\.style), [.classification, .lead, .heading, .paragraph])
        var other = draft
        other.lead = "Lead"
        let withHighlight = ReportDocument.blocks(other, quotes: quotes, highlightsHeading: "Voices", classification: "INTERNAL", templateText: "{{title}}\n{{body}}")
        XCTAssertEqual(withHighlight.map(\.style), [.classification, .lead, .heading, .paragraph, .heading, .quote])
        XCTAssertEqual(withHighlight.last?.text, "“Brussels was eye-opening.” — Jane Doe")
        // no banner block for an empty classification (the publication report)
        XCTAssertEqual(ReportDocument.blocks(draft, quotes: quotes, highlightsHeading: "V", classification: "", templateText: "").first?.style, .title)
        let withAll = ReportDocument.blocks(draft, quotes: quotes, highlightsHeading: "Voices", classification: "X",
                                            templateText: "{{classification}} {{title}} {{lead}} {{body}}")
        XCTAssertEqual(withAll.first?.style, .heading)
    }

    func testFillsBodyPlaceholderThenReplacesTheRest() {
        let facts = Feedback.Facts(tourName: "2026.09 Brussels Study Tour", city: "Brussels",
                                   start: DateComponents(calendar: .current, year: 2026, month: 9, day: 30).date!,
                                   end: DateComponents(calendar: .current, year: 2026, month: 10, day: 3).date!,
                                   attendees: nil, visits: [], agenda: [])
        let blocks = ReportDocument.blocks(draft, quotes: quotes, highlightsHeading: "Voices", classification: "FOR PUBLICATION",
                                           templateText: "Header\n{{title}}\n{{body}}\n")
        let values = ReportDocument.values(draft, quotes: quotes, classification: "FOR PUBLICATION", facts: facts)
        XCTAssertEqual(values["dates"], "30th September – 3rd October 2026")
        XCTAssertEqual(values["year"], "2026")
        XCTAssertFalse(values.values.contains { $0.contains("2026.09") })   // never the program name

        let r = ReportDocument.fillRequests(document: template, blocks: blocks, values: values, classificationColor: (0, 0.5, 0))
        // the placeholder is deleted and the article inserted at its index, before any text replacement
        XCTAssertEqual((r[0]["deleteContentRange"] as? [String: Any])?["range"] as? [String: Int], ["startIndex": 18, "endIndex": 26])
        let insert = r[1]["insertText"] as? [String: Any]
        XCTAssertEqual((insert?["location"] as? [String: Int])?["index"], 18)
        let text = insert?["text"] as? String ?? ""
        XCTAssertTrue(text.hasPrefix("FOR PUBLICATION\nLead “Brussels was eye-opening.” — Jane Doe\nVisits\n"))
        let firstReplace = r.firstIndex { $0["replaceAllText"] != nil }!
        XCTAssertTrue(r[..<firstReplace].allSatisfy { $0["replaceAllText"] == nil })
        XCTAssertTrue(r[firstReplace...].allSatisfy { $0["replaceAllText"] != nil })
        // headings are styled; every styled range lies inside the inserted text
        let paraStyles = r.compactMap { $0["updateParagraphStyle"] as? [String: Any] }
        XCTAssertEqual(paraStyles.filter { ($0["paragraphStyle"] as? [String: Any])?["namedStyleType"] as? String == "HEADING_2" }.count, 1)
        let end = 18 + text.utf16.count
        for s in r.compactMap({ ($0["updateTextStyle"] ?? $0["updateParagraphStyle"]) as? [String: Any] }) {
            let range = s["range"] as? [String: Int] ?? [:]
            XCTAssertGreaterThanOrEqual(range["startIndex"] ?? -1, 18); XCTAssertLessThanOrEqual(range["endIndex"] ?? .max, end)
        }
    }

    func testAppendsAtTheEndWithoutBodyPlaceholder() {
        let doc: [String: Any] = ["body": ["content": [
            ["startIndex": 1, "endIndex": 8, "paragraph": ["elements": [["startIndex": 1, "textRun": ["content": "Header\n"]]]]]]]]
        let blocks = [ReportDocument.Block(style: .heading, text: "H")]
        let r = ReportDocument.fillRequests(document: doc, blocks: blocks, values: [:], classificationColor: (0, 0, 0))
        XCTAssertNil(r.first { $0["deleteContentRange"] != nil })
        XCTAssertEqual(((r[0]["insertText"] as? [String: Any])?["location"] as? [String: Int])?["index"], 7)
        XCTAssertEqual((r[0]["insertText"] as? [String: Any])?["text"] as? String, "\nH")
    }

    // MARK: Sources as footnotes

    let sources: [String: String] = ["V1": "Confirmed host visit in Salesforce: Example Agency", "L1": "LinkedIn post by the organizer",
                                     "A1": "Feedback form: anonymous answer to “Pacing?”"]

    func testCitationsBecomeFootnotesAtTheEndOfTheSentence() {
        let r = ReportDocument.resolve("We met the agency. [[V1, L1]] Pace was an issue: {{A1}} Odd claim. [[X9]]", quotes: quotes, sources: sources)
        XCTAssertEqual(r.text, "We met the agency. Pace was an issue: “Too rushed on Thursday.” — a participant Odd claim.")
        XCTAssertEqual(r.footnotes.map(\.text), ["Confirmed host visit in Salesforce: Example Agency; LinkedIn post by the organizer",
                                                 "Feedback form: anonymous answer to “Pacing?”"])   // unknown X9 dropped
        let ns = r.text as NSString
        XCTAssertEqual(ns.substring(to: r.footnotes[0].offset), "We met the agency.")
        XCTAssertEqual(ns.substring(to: r.footnotes[1].offset), "We met the agency. Pace was an issue: “Too rushed on Thursday.” — a participant")
        // the italic range still covers exactly the quote
        XCTAssertEqual(ns.substring(with: NSRange(location: r.italic[0].lowerBound, length: r.italic[0].count)), "“Too rushed on Thursday.”")
    }

    func testInternalReferencesBecomeEndnotes() {
        let d = Feedback.Draft(title: "T", lead: "Lead. [[V1]]", sections: [.init(heading: "H", paragraphs: ["One. [[L1]] Two. [[V1]]", "Pace: {{A1}}"])],
                               highlightQuotes: nil)
        let blocks = ReportDocument.blocks(d, quotes: quotes, highlightsHeading: "V", classification: "C",
                                           templateText: "{{classification}} {{title}} {{body}}",
                                           sources: sources.map { Feedback.Source(id: $0.key, text: $0.value) })
        // numbers in the text (V1 cited twice keeps 1), then the numbered list
        XCTAssertEqual(blocks.map(\.text), ["Lead.1", "H", "One.2 Two.1", "Pace: “Too rushed on Thursday.” — a participant3",
                                            "Sources", "1. Confirmed host visit in Salesforce: Example Agency",
                                            "2. LinkedIn post by the organizer", "3. Feedback form: anonymous answer to “Pacing?”"])
        XCTAssertEqual(blocks[2].superscript, [4..<5, 10..<11])
        XCTAssertEqual(blocks.last?.style, .endnote)
        // the quote's italic range is unchanged by the number after the attribution
        let q = blocks[3].text as NSString
        XCTAssertEqual(q.substring(with: NSRange(location: blocks[3].italic[0].lowerBound, length: blocks[3].italic[0].count)), "“Too rushed on Thursday.”")
        let r = ReportDocument.fillRequests(document: template, blocks: blocks, values: [:], classificationColor: (0, 0, 0))
        XCTAssertNil(r.first { $0["createFootnote"] != nil })
        let supers = r.compactMap { $0["updateTextStyle"] as? [String: Any] }.filter { ($0["fields"] as? String) == "baselineOffset" }
        XCTAssertEqual(supers.count, 4)
        // body starts at 18: "Lead.1" → the "1" is 23..<24
        XCTAssertEqual(supers.first?["range"] as? [String: Int], ["startIndex": 23, "endIndex": 24])
        // the references are left-aligned, the body keeps the template's alignment
        let paras = r.compactMap { $0["updateParagraphStyle"] as? [String: Any] }.compactMap { $0["paragraphStyle"] as? [String: Any] }
        XCTAssertEqual(paras.filter { $0["alignment"] as? String == "START" }.count, 3)
        XCTAssertEqual(paras.count, blocks.count)
    }

    func testPublicationReportHasNoReferences() {
        let d = Feedback.Draft(title: "T", lead: "Lead. [[V1]]", sections: [.init(heading: "H", paragraphs: ["One. [[L1]]"])], highlightQuotes: ["Q1"])
        let blocks = ReportDocument.blocks(d, quotes: [quotes[0]], highlightsHeading: "V", classification: "C",
                                           templateText: "{{classification}} {{title}} {{body}}", sources: [])
        XCTAssertEqual(blocks.map(\.text), ["Lead.", "H", "One.", "V", "“Brussels was eye-opening.” — Jane Doe"])
        XCTAssertTrue(blocks.allSatisfy { $0.superscript.isEmpty })
    }

    func testHTMLFallbackListsSourcesOnlyInTheInternalReport() {
        var facts = Feedback.Facts(tourName: "2026.09 Example Study Tour", city: "Brussels", start: Date(), end: Date(), attendees: nil,
                                   visits: [(organization: "Example Agency", date: nil, speakers: [])], agenda: [])
        facts.posts = [LinkedInPost(date: nil, text: "Great talk.", link: "https://www.linkedin.com/feed/update/urn:li:share:1")]
        let summary = Feedback.Summary(responseCount: 1, roles: .init(consent: nil, name: nil, quoteSources: []), ratings: [], choices: [],
                                       quotes: [quotes[0]], consented: 1, named: 1, answers: [quotes[1]])
        let d = Feedback.Draft(title: "T", lead: "Lead. [[V1]]", sections: [.init(heading: "H", paragraphs: ["Rushed. [[A1, L1]] Again. [[V1]]"])],
                               highlightQuotes: nil)
        let external = Feedback.reportHTML(d, summary: summary, facts: facts)
        XCTAssertFalse(external.contains("<sup>"))
        XCTAssertFalse(external.contains("Sources"))
        XCTAssertFalse(Feedback.reportPrompt(facts: facts, summary: summary).prompt.contains("[V1]"))   // no ids, no citation rule
        XCTAssertFalse(Feedback.internalReportHTML(d, summary: summary, facts: facts).contains("<sup>"))   // the internal report: none
        let internalHTML = Feedback.internalReportHTML(d, summary: summary, facts: facts, withSources: true)   // the copy for checking
        XCTAssertTrue(internalHTML.contains("Lead.<sup>1</sup>"))
        XCTAssertTrue(internalHTML.contains("Again.<sup>1</sup>"))   // same source, same number
        XCTAssertTrue(internalHTML.contains("<li>Feedback form: anonymous answer to “Pacing?”; LinkedIn post by the organizer: https://www.linkedin.com/feed/update/urn:li:share:1</li>"))
        XCTAssertTrue(Feedback.internalReportPrompt(facts: facts, summary: summary).prompt.contains("[V1] Example Agency"))
    }

    func testPublicationPromptLeavesOutNegativeFeedback() {
        let facts = Feedback.Facts(tourName: "x", city: "Brussels", start: Date(), end: Date(), attendees: nil, visits: [], agenda: [])
        let summary = Feedback.Summary(responseCount: 3, roles: .init(consent: nil, name: nil, quoteSources: []),
                                       ratings: [.init(question: "Overall experience?", average: 4.8, low: 1, high: 5, count: 3),
                                                 .init(question: "Transport?", average: 2.1, low: 1, high: 5, count: 3)],
                                       choices: [], quotes: [quotes[0]], consented: 1, named: 1, answers: [quotes[1]])
        let p = Feedback.reportPrompt(facts: facts, summary: summary).prompt
        XCTAssertTrue(p.contains("Overall experience?: very positive"))
        XCTAssertFalse(p.contains("Transport?"))            // a poor rating is not passed on at all
        XCTAssertFalse(p.contains("critical"))
        XCTAssertTrue(p.contains("Never quote or report negative feedback"))
        XCTAssertTrue(p.contains("Use only quotes that are positive or appreciative"))
        XCTAssertFalse(p.contains("Too rushed"))            // anonymous answers never reach it
    }

    func testExecutiveSummaryAsBulletsAfterTheLeadAndTheAppLineLast() {
        var d = draft
        d.executiveSummary = ["Satisfaction 4.6 of 5. [[V1]]", "Next time: fewer visits per day."]
        let blocks = ReportDocument.blocks(d, quotes: quotes, highlightsHeading: "Voices", classification: "INTERNAL",
                                           templateText: "{{title}}\n{{body}}", sources: [Feedback.Source(id: "V1", text: "Feedback form")])
        XCTAssertEqual(Array(blocks.map(\.style).prefix(5)), [.classification, .lead, .heading, .bullet, .bullet])
        XCTAssertEqual(blocks[2].text, "Executive summary")
        XCTAssertEqual(blocks[3].text, "Satisfaction 4.6 of 5.1")   // the endnote number

        let r = ReportDocument.fillRequests(document: template, blocks: blocks, values: [:], classificationColor: (0, 0, 0),
                                            footer: ReportDocument.appFooter)
        XCTAssertEqual(r.filter { $0["createParagraphBullets"] != nil }.count, 2)
        // the footer is inserted first, at the very end of the template (after anything below {{body}})
        let first = r[0]["insertText"] as? [String: Any]
        XCTAssertEqual((first?["location"] as? [String: Int])?["index"], ReportDocument.endIndex(of: template))
        XCTAssertEqual(first?["text"] as? String, "\n" + ReportDocument.appFooter)
        XCTAssertTrue(r.contains { (($0["updateTextStyle"] as? [String: Any])?["textStyle"] as? [String: Any])?["link"] != nil })

        let summary = Feedback.Summary(responseCount: 1, roles: .init(consent: nil, name: nil, quoteSources: []), ratings: [], choices: [],
                                       quotes: [], consented: 0, named: 0, answers: [])
        let html = Feedback.internalReportHTML(d, summary: summary, facts: Feedback.Facts(tourName: "x", city: "Example City", start: Date(),
                                                                                          end: Date(), attendees: nil, visits: [], agenda: []))
        XCTAssertTrue(html.contains("<h2>Executive summary</h2><ul><li>Satisfaction 4.6 of 5."))
        XCTAssertTrue(html.hasSuffix("<a href=\"\(ReportDocument.repository)\">\(ReportDocument.repository)</a></p></body></html>"))
    }
}

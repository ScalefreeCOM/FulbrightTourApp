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
        XCTAssertEqual(b.map(\.style), [.classification, .lead, .heading, .paragraph, .heading, .quote])
        XCTAssertEqual(b.last?.text, "“Brussels was eye-opening.” — Jane Doe")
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
        XCTAssertEqual(values["dates"], "30 September – 3 October 2026")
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
        XCTAssertEqual(paraStyles.filter { ($0["paragraphStyle"] as? [String: Any])?["namedStyleType"] as? String == "HEADING_2" }.count, 2)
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
}

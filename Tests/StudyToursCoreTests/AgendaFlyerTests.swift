import XCTest
@testable import StudyToursCore

/// One-page agenda (flyer): any number of days flow into one text box.
final class AgendaFlyerTests: XCTestCase {
    let utc = TimeZone(identifier: "UTC")!
    private func d(_ s: String) -> Date {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; f.timeZone = TimeZone(identifier: "UTC"); return f.date(from: s)!
    }
    private func tour(days: Int) -> Tour {
        var t = Tour(name: "2027.09 Brussels Study Tour", startDate: d("2027-09-29 00:00"),
                     endDate: Calendar(identifier: .gregorian).date(byAdding: .day, value: days - 1, to: d("2027-09-29 00:00"))!)
        t.city = "Brussels"
        t.agenda = [AgendaItem(title: "European Parliament", kind: .visit, start: d("2027-09-29 10:00"), end: d("2027-09-29 12:30")),
                    AgendaItem(title: "NATO Headquarters", kind: .visit, start: d("2027-09-30 10:00"), end: d("2027-09-30 12:00"))]
        return t
    }
    private func run(_ content: String, _ style: [String: Any]) -> [String: Any] { ["textRun": ["content": content, "style": style]] }
    private var presentation: [String: Any] {
        ["slides": [["objectId": "p1", "pageElements": [
            ["objectId": "header", "shape": ["text": ["textElements": [run("{{CITY}}, {{shortdates}}\n", ["bold": true])]]]],
            ["objectId": "dayBox", "transform": ["scaleX": 1, "scaleY": 1, "translateX": 100, "translateY": 2000, "unit": "EMU"], "shape": ["text": ["textElements": [
                ["paragraphMarker": ["style": ["spaceAbove": ["magnitude": 6, "unit": "PT"]]]],
                run("{{agenda.day}}\n", ["foregroundColor": ["opaqueColor": ["rgbColor": ["blue": 1]]], "bold": true])]]]],
            ["objectId": "agenda", "transform": ["scaleX": 1, "scaleY": 1, "translateX": 100, "translateY": 2300, "unit": "EMU"], "shape": ["text": ["textElements": [
                ["paragraphMarker": ["style": ["indentStart": ["magnitude": 10, "unit": "PT"]]]],
                run("{{agenda.time}}", ["foregroundColor": ["opaqueColor": ["rgbColor": ["blue": 0.8]]]]),
                run(" ", [:]),
                run("{{agenda.title}}\n", ["bold": true, "link": ["url": "https://example.com"]])]]]],
        ]]]]
    }

    func testGlobals() {
        let g = AgendaSlides.globals(tour(days: 3), timeZone: utc)
        XCTAssertEqual(g["{{CITY}}"], "BRUSSELS")
        XCTAssertEqual(g["{{shortdates}}"], "9/29 – 10/1 2027")
        XCTAssertEqual(g["{{day1}}"], "WEDNESDAY • 9/29 2027")
        XCTAssertEqual(g["{{day3}}"], "FRIDAY • 10/1 2027")
        XCTAssertEqual(g["{{day4}}"], "")
        XCTAssertEqual(g["{{daycount}}"], "three")
        XCTAssertEqual(AgendaSlides.globals(tour(days: 4), timeZone: utc)["{{daycount}}"], "four")
    }

    func testAnyNumberOfDaysFlowIntoTheAgendaBox() throws {
        for days in [2, 4] {
            let (requests, layout) = AgendaSlides.fillRequests(presentation: presentation, tour: tour(days: days), timeZone: utc)
            XCTAssertEqual(layout, "agenda box")
            let insert = try XCTUnwrap(requests.compactMap { $0["insertText"] as? [String: Any] }.first)
            let lines = (insert["text"] as? String ?? "").components(separatedBy: "\n")
            XCTAssertEqual(lines.filter { $0.contains(" • ") }.count, days, "one header per day")
            XCTAssertEqual(Array(lines.prefix(4)), ["WEDNESDAY • 9/29 2027", "10:00 – 12:30 European Parliament",
                                                    "THURSDAY • 9/30 2027", "10:00 – 12:00 NATO Headquarters"])
            XCTAssertTrue(requests.contains { ($0["deleteObject"] as? [String: Any])?["objectId"] as? String == "dayBox" })
            // the agenda box moves up into the day header's place
            let move = requests.compactMap { $0["updatePageElementTransform"] as? [String: Any] }.first
            XCTAssertEqual((move?["transform"] as? [String: Any])?["translateY"] as? Double, 2000)
            XCTAssertEqual(((move?["transform"] as? [String: Any])?["translateX"] as? NSNumber)?.doubleValue, 100)
        }
    }

    func testEachPartKeepsItsFormatting() throws {
        let (requests, _) = AgendaSlides.fillRequests(presentation: presentation, tour: tour(days: 2), timeZone: utc)
        let styles = requests.compactMap { $0["updateTextStyle"] as? [String: Any] }
        func range(_ r: [String: Any]) -> [Int] { let t = r["textRange"] as? [String: Any]; return [t?["startIndex"] as? Int ?? -1, t?["endIndex"] as? Int ?? -1] }
        // "WEDNESDAY • 9/29 2027" = 21 UTF-16 units, then "\n", then "10:00 – 12:30" (13) + " " + "European Parliament" (19)
        XCTAssertEqual(range(styles[0]), [0, 21]); XCTAssertEqual(styles[0]["fields"] as? String, "bold,foregroundColor")
        XCTAssertEqual(range(styles[1]), [22, 35])
        XCTAssertEqual(range(styles[2]), [36, 55]); XCTAssertEqual(styles[2]["fields"] as? String, "bold")   // link not copied
        let paragraphs = requests.compactMap { $0["updateParagraphStyle"] as? [String: Any] }
        XCTAssertEqual(paragraphs.first?["fields"] as? String, "spaceAbove")
        XCTAssertEqual(paragraphs.dropFirst().first?["fields"] as? String, "indentStart")
        // tour-wide placeholders come last
        let replaced = requests.compactMap { (($0["replaceAllText"] as? [String: Any])?["containsText"] as? [String: Any])?["text"] as? String }
        XCTAssertTrue(replaced.contains("{{CITY}}"))
    }

    func testEntrySlideTemplatesStillWork() {
        let p: [String: Any] = ["slides": [["objectId": "s1", "pageElements": [["objectId": "x", "shape": ["text": ["textElements": [run("{{title}}", [:])]]]]]]]]
        XCTAssertEqual(AgendaSlides.fillRequests(presentation: p, tour: tour(days: 2), timeZone: utc).layout, "entry slide")
    }
}

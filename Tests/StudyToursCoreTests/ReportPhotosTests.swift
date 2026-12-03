import XCTest
@testable import StudyToursCore

/// Photo choice and placement in the reports (fictitious data only).
final class ReportPhotosTests: XCTestCase {
    private func day(_ s: String) -> Date { ReportPhotos.date(fromName: s + " 00.00.00")! }

    func testCandidatesPreferTheTourDaysAndSpreadEvenly() {
        var files: [JSONValue] = [["id": "doc1", "name": "notes.pdf", "mimeType": "application/pdf"],
                                  ["id": "old", "name": "2026-08-01 10.00.00 Jane Doe [AAA].jpg", "mimeType": "image/jpeg"]]
        for i in 0..<40 {
            let h = String(format: "%02d", 8 + i % 12)
            files.append(["id": .string("p\(i)"), "name": .string("2026-09-3\(i % 2) \(h).00.00 Jane Doe [T\(i)].jpg"), "mimeType": "image/jpeg"])
        }
        let c = ReportPhotos.candidates(files: files, start: day("2026-09-30"), end: day("2026-10-02"), max: 10)
        XCTAssertEqual(c.count, 10)
        XCTAssertFalse(c.contains { $0.fileId == "old" || $0.fileId == "doc1" })
        XCTAssertEqual(c, c.sorted { $0.date! < $1.date! })
        // nothing from the tour days: all photos are candidates
        let only = ReportPhotos.candidates(files: Array(files.prefix(2)), start: day("2026-09-30"), end: day("2026-10-02"))
        XCTAssertEqual(only.map(\.fileId), ["old"])
    }

    func testChoicesKeepKnownIdsAtMostFive() {
        let c = (1...8).map { ReportPhotos.Candidate(fileId: "f\($0)", name: "\($0).jpg", date: nil) }
        let json = #"{"photos":[{"id":"P2","caption":"The group at the\nExample Ministry"},{"id":"P2","caption":"dup"},{"id":"P9","caption":"x"},{"id":"p3","caption":"Atomium"},{"id":"P4"},{"id":"P5","caption":"a"},{"id":"P6","caption":"b"},{"id":"P7","caption":"c"}]}"#
        let r = ReportPhotos.choices(fromJSON: json, candidates: c)
        XCTAssertEqual(r.map(\.photo.fileId), ["f2", "f3", "f4", "f5", "f6"])
        XCTAssertEqual(r[0].caption, "The group at the Example Ministry")
        XCTAssertTrue(ReportPhotos.choices(fromJSON: "nonsense", candidates: c).isEmpty)
    }

    /// A Docs document with the given paragraphs (start index 1).
    private func doc(_ paragraphs: [String]) -> [String: Any] {
        var content: [[String: Any]] = [], i = 1
        for p in paragraphs {
            let len = p.utf16.count
            content.append(["startIndex": i, "endIndex": i + len,
                            "paragraph": ["elements": [["startIndex": i, "endIndex": i + len, "textRun": ["content": p]]]]])
            i += len
        }
        return ["body": ["content": content]]
    }

    private func photos() -> [(uri: String, caption: String)] { [("https://x/1", "Atomium"), ("https://x/2", "Ministry")] }

    func testPhotosReplaceTheMarker() {
        let d = doc(["Intro\n", "{{photos}}\n", "Sources\n", "1. Agenda\n"])
        let r = ReportPhotos.insertRequests(document: d, photos: photos())
        XCTAssertEqual((r[0]["deleteContentRange"] as? [String: Any])?["range"] as? [String: Int], ["startIndex": 7, "endIndex": 17])
        let insert = r[1]["insertText"] as! [String: Any]
        XCTAssertEqual(insert["text"] as? String, "Impressions from the tour\n\nAtomium\n\nMinistry")
        XCTAssertEqual((insert["location"] as? [String: Int])?["index"], 7)
        // images on the empty lines, bottom one first
        let images = r.compactMap { $0["insertInlineImage"] as? [String: Any] }
        XCTAssertEqual(images.map { ($0["location"] as? [String: Int])?["index"] }, [7 + 26 + 1 + 8, 7 + 26])
        XCTAssertEqual(images.map { $0["uri"] as? String }, ["https://x/2", "https://x/1"])
        XCTAssertTrue(r.last?["insertInlineImage"] != nil)
    }

    func testWithoutMarkerBeforeSourcesOrAtTheEnd() {
        let r = ReportPhotos.insertRequests(document: doc(["Intro\n", "Sources\n", "1. Agenda\n"]), photos: photos())
        let insert = r[0]["insertText"] as! [String: Any]
        XCTAssertEqual((insert["location"] as? [String: Int])?["index"], 7)
        XCTAssertTrue((insert["text"] as! String).hasSuffix("Ministry\n"))
        let end = ReportPhotos.insertRequests(document: doc(["Intro\n", "Thanks\n"]), photos: photos())
        let e = end[0]["insertText"] as! [String: Any]
        XCTAssertEqual((e["location"] as? [String: Int])?["index"], 13)
        XCTAssertTrue((e["text"] as! String).hasPrefix("\nImpressions"))
        XCTAssertEqual(end.compactMap { $0["insertInlineImage"] as? [String: Any] }.last.flatMap { ($0["location"] as? [String: Int])?["index"] }, 14 + 26)
        XCTAssertTrue(ReportPhotos.insertRequests(document: doc(["x\n"]), photos: []).isEmpty)
    }

    func testMarkerRemovedWhenThereAreNoPhotos() {
        let r = ReportPhotos.removeMarkerRequests(document: doc(["Intro\n", "{{photos}}\n", "Sources\n"]))
        XCTAssertEqual((r.first?["deleteContentRange"] as? [String: Any])?["range"] as? [String: Int], ["startIndex": 7, "endIndex": 18])
        XCTAssertTrue(ReportPhotos.removeMarkerRequests(document: doc(["Intro\n"])).isEmpty)
    }

    func testMarkerBlockComesBeforeTheEndnotes() {
        let d = Feedback.Draft(title: "T", lead: "L", sections: [.init(heading: "H", paragraphs: ["Text [[T]]"])], highlightQuotes: nil)
        let b = ReportDocument.blocks(d, quotes: [], highlightsHeading: "V", classification: "C", templateText: "{{title}}{{lead}}{{classification}}",
                                      sources: [Feedback.Source(id: "T", text: "Agenda")], photosMarker: true)
        let i = b.firstIndex { $0.text == ReportPhotos.marker }!
        XCTAssertEqual(b[i + 1].text, "Sources")
    }

    func testPreviewIsSmallJPEG() throws {
        // 2000×1000 image made with ImageIO
        let w = 2000, h = 1000
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let big = ReportPhotos.preview(try XCTUnwrap(pngData(ctx.makeImage()!)), maxPixels: 4000)!
        let small = try XCTUnwrap(ReportPhotos.preview(big, maxPixels: 500))
        let src = CGImageSourceCreateWithData(small as CFData, nil)!
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as! [CFString: Any]
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 500)
    }

    private func pngData(_ img: CGImage) -> Data? {
        let out = NSMutableData()
        guard let d = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(d, img, nil)
        return CGImageDestinationFinalize(d) ? out as Data : nil
    }
}

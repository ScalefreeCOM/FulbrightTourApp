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

    func testLinkedInPicturesFromThePostRecords() {
        let records: [JSONValue] = [
            ["Date": "2026-09-30 18:20:00", "ShareCommentary": "Great visit at the Example Ministry.",
             "ShareLink": "https://www.linkedin.com/feed/update/urn:li:share:1",
             "MediaUrl": "https://media.example.com/a.jpg?e=1&t=x https://media.example.com/b.jpg"],
            ["Date": "2026-10-01 09:00:00", "ShareCommentary": "No picture", "ShareLink": "https://www.linkedin.com/feed/update/urn:li:share:2",
             "MediaUrl": "http://insecure.example.com/c.jpg"],
        ]
        let posts = LinkedInPosts.parse(records)
        XCTAssertEqual(posts[0].mediaUrls, ["https://media.example.com/a.jpg?e=1&t=x", "https://media.example.com/b.jpg"])
        XCTAssertEqual(posts[1].mediaUrls, [])

        let plan = ReportPhotos.linkedInPlan(posts: posts, existingNames: [])
        XCTAssertEqual(plan.count, 2)
        XCTAssertTrue(plan[0].name.hasPrefix("2026-09-30 "))
        XCTAssertTrue(plan[0].name.contains(" LinkedIn ["))
        // the signature changes, the picture is the same: saved once
        var resigned = posts[0]; resigned.mediaUrls = ["https://media.example.com/a.jpg?e=2&t=y"]
        let again = ReportPhotos.linkedInPlan(posts: [resigned], existingNames: plan.map(\.name))
        XCTAssertEqual(again.count, 0)
    }

    func testRichMediaPicturesAreMatchedToTheirPostsByTime() {
        let records: [JSONValue] = [
            ["Date/Time": "2026-09-30 18:05:00", "Media Description": "Photo", "Media Link": "https://media.example.com/p1.jpg?e=1"],
            ["Date/Time": "2026-09-30 18:06:00", "Media Description": "Video", "Media Link": "https://media.example.com/v1.mp4"],
            ["Date/Time": "2026-10-01 07:00:00", "Media Link": "https://media.example.com/p2.jpg"],     // no post nearby
            ["Date/Time": "2026-09-30 18:07:00", "Media Description": "Photo"],                         // no link
            ["Uploaded": "2026-09-30 18:10:00", "Something": "https://media.example.com/p3.jpg"],       // other field names
        ]
        let media = LinkedInPosts.parseMedia(records)
        XCTAssertEqual(media.map(\.url), ["https://media.example.com/p1.jpg?e=1", "https://media.example.com/p2.jpg",
                                          "https://media.example.com/p3.jpg"])
        let posts = [LinkedInPost(date: LinkedInPosts.date("2026-09-30 18:20:00"), text: "Visit to the Example Ministry."),
                     LinkedInPost(date: LinkedInPosts.date("2026-09-30 18:21:00"), text: "", sharedUrl: "https://example.com/x")]
        let withPictures = LinkedInPosts.attach(media, to: posts)
        XCTAssertEqual(withPictures[0].mediaUrls, ["https://media.example.com/p1.jpg?e=1", "https://media.example.com/p3.jpg"])
        XCTAssertEqual(withPictures[1].mediaUrls, [])   // reposts get no pictures
    }

    func testLinkedInDateFormsAndShapes() {
        let utc = { (s: String) in ISO8601DateFormatter().date(from: s)! }
        XCTAssertEqual(LinkedInPosts.date("You uploaded a feed photo on September 22, 2026 at 9:36 AM (GMT)"), utc("2026-09-22T09:36:00Z"))
        XCTAssertEqual(LinkedInPosts.date("22.09.2026 09:36:00"), utc("2026-09-22T09:36:00Z"))
        XCTAssertEqual(LinkedInPosts.date("09/22/2026 9:36 AM"), utc("2026-09-22T09:36:00Z"))
        XCTAssertEqual(LinkedInPosts.shape("Sep 22, 2026 at 9:36"), "aaa 00, 0000 aa 0:00")
        XCTAssertEqual(LinkedInPosts.linkKind("https://media.example.com/a.jpg?e=1"), "https://media.example.com")
        XCTAssertEqual(LinkedInPosts.linkKind("urn:li:digitalmediaAsset:ABC"), "urn:li:digitalmediaAsset")
    }

    func testLinkedInPicturesComeFirstWithThePostText() {
        let url = "https://media.example.com/a.jpg"
        let post = LinkedInPost(date: day("2026-10-20"), text: "Our visit to the Example Ministry on digital policy.",
                                mediaUrls: [url])
        let li = ReportPhotos.linkedInPhotoName(date: post.date!, url: url)
        var wa: [JSONValue] = []
        for i in 0..<10 { wa.append(["id": .string("w\(i)"), "name": .string("2026-09-30 1\(i).00.00 Jane Doe [W\(i)].jpg"), "mimeType": "image/jpeg"]) }
        // the LinkedIn picture is posted weeks after the tour and still comes first
        let c = ReportPhotos.candidates(files: wa, preferred: [["id": "li1", "name": .string(li), "mimeType": "image/jpeg"]],
                                        start: day("2026-09-30"), end: day("2026-10-02"), max: 5)
        XCTAssertEqual(c.map(\.fileId).first, "li1")
        XCTAssertEqual(c.count, 5)

        var facts = Feedback.Facts(tourName: "Example Tour", city: "Example City", start: day("2026-09-30"), end: day("2026-10-02"),
                                   attendees: nil, visits: [], agenda: [])
        facts.posts = [post]
        let p = ReportPhotos.prompt(candidates: c, facts: facts, publication: true)
        XCTAssertTrue(p.labels[0].contains("LinkedIn picture"))
        XCTAssertTrue(p.labels[0].contains("Example Ministry on digital policy"))
        XCTAssertFalse(p.labels[1].contains("LinkedIn"))
        XCTAssertTrue(p.system.contains("pick them first"))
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

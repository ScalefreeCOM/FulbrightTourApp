import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import StudyToursCore

/// The local LinkedIn picture cache (fictitious data, a temporary folder).
final class LinkedInPictureCacheTests: XCTestCase {
    private final class API: LinkedInAPI, @unchecked Sendable {
        var posts: [JSONValue] = [], media: [JSONValue] = [], events: [JSONValue] = []
        private(set) var changelogCalls = 0
        func snapshot(domain: String, start: Int) async throws -> JSONValue? {
            guard start == 0 else { return nil }
            let data = domain == "RICH_MEDIA" ? media : posts
            return data.isEmpty ? nil : ["elements": [["snapshotDomain": .string(domain), "snapshotData": .array(data)]]]
        }
        func changelog(since startTime: Date, count: Int) async throws -> JSONValue {
            changelogCalls += 1
            let ms = startTime.timeIntervalSince1970 * 1000
            return ["elements": .array(events.filter { Double($0["processedAt"]?.int ?? 0) >= ms })]
        }
        func authorization() async throws -> JSONValue { [:] }
    }

    private var folder: URL!
    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("li-cache-\(UUID().uuidString)")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    /// A tiny real PNG.
    private static let png: Data = {
        let ctx = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }()

    private func ms(_ s: String) -> JSONValue { .number(ISO8601DateFormatter().date(from: s)!.timeIntervalSince1970 * 1000) }

    func testActivityEventsGivePostPicturesInTheirLargestSize() {
        let events: [JSONValue] = [
            ["resourceName": "ugcPosts", "method": "CREATE", "resourceId": "urn:li:ugcPost:111", "capturedAt": ms("2026-12-01T10:00:00Z"),
             "processedActivity": ["specificContent": ["media": [
                ["thumbnails": ["https://media.licdn.com/dms/image/v2/ASSET1/feedshare-shrink_160/0/1?e=1",
                                "https://media.licdn.com/dms/image/v2/ASSET1/feedshare-shrink_2048_1536/0/1?e=1"]],
                ["original": "https://media.licdn.com/dms/image/v2/ASSET2/feedshare-shrink_800/0/2?e=1"]]],
                                   "author~": ["picture": "https://media.licdn.com/dms/image/v2/ME/profile-displayphoto-shrink_100_100/0/3"]]],
            ["resourceName": "messages", "method": "CREATE", "capturedAt": ms("2026-12-01T11:00:00Z"),
             "processedActivity": ["file": "https://media.licdn.com/dms/image/v2/SECRET/feedshare-shrink_800/0/4"]],
            ["resourceName": "ugcPosts", "method": "DELETE", "resourceId": "urn:li:ugcPost:222", "capturedAt": ms("2026-12-01T12:00:00Z")],
        ]
        let found = LinkedInPictureCache.found(activity: events)
        XCTAssertEqual(found.map(\.url), ["https://media.licdn.com/dms/image/v2/ASSET1/feedshare-shrink_2048_1536/0/1?e=1",
                                          "https://media.licdn.com/dms/image/v2/ASSET2/feedshare-shrink_800/0/2?e=1"])
        XCTAssertEqual(found.first?.postLink, "https://www.linkedin.com/feed/update/urn:li:ugcPost:111")
        XCTAssertEqual(found.first?.source, "activity")
    }

    func testRefreshDownloadsOnceAndRelatesPicturesToPosts() async throws {
        let api = API()
        api.posts = [["Date": "2026-09-30 18:20:00", "ShareCommentary": "Visit to the Example Ministry.",
                      "ShareLink": "https://www.linkedin.com/feed/update/urn%3Ali%3Ashare%3A1",
                      "MediaUrl": "https://cdn.example.com/a.jpg"],
                     ["Date": "2026-10-01 09:00:00", "ShareCommentary": "Interesting article.",
                      "ShareLink": "https://www.linkedin.com/feed/update/urn%3Ali%3Ashare%3A2",
                      "MediaUrl": "https://www.example.com/article"]]
        api.media = [["Date/Time": "2026-10-01 08:58:00", "Media Link": "https://media.licdn.com/dms/image/v2/R/feedshare-shrink_800/0/r"]]
        api.events = [["resourceName": "ugcPosts", "method": "CREATE", "resourceId": "urn:li:ugcPost:9",
                       "capturedAt": ms("2026-12-01T10:00:00Z"), "processedAt": ms("2026-12-01T10:00:05Z"),
                       "processedActivity": ["media": "https://media.licdn.com/dms/image/v2/N/feedshare-shrink_800/0/n"]]]
        final class Count: @unchecked Sendable { var n = 0 }
        let downloads = Count()
        let cache = LinkedInPictureCache(folder: folder)
        let now = ISO8601DateFormatter().date(from: "2026-12-03T12:00:00Z")!
        let r = await cache.refresh(api, full: true, now: now) { url in
            downloads.n += 1
            if url.host == "www.example.com" { return Data("<html>".utf8) }   // a web page, not a picture
            return Self.png
        }
        XCTAssertEqual(r.added, 3)
        XCTAssertEqual(r.failed, 1)
        XCTAssertEqual(Set(cache.pictures.map(\.source)), ["post", "rich_media", "activity"])
        XCTAssertTrue(cache.pictures.allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.file).path) })
        XCTAssertNotNil(cache.data(for: "https://cdn.example.com/a.jpg?signature=new"))   // same picture, new signature

        // again: nothing new is downloaded, the web page is not tried again, the activity feed continues where it stopped
        let again = await LinkedInPictureCache(folder: folder).refresh(api, full: true, now: now.addingTimeInterval(3_600)) { _ in
            downloads.n += 1; return Self.png
        }
        XCTAssertEqual(again.added, 0)
        XCTAssertEqual(downloads.n, 4)

        // related: by the post's link, and LinkedIn's list picture by time; the article link is no picture
        let posts = LinkedInPosts.parse(api.posts).map { p -> LinkedInPost in var p = p; p.mediaUrls = []; return p }
        let related = cache.attach(to: posts)
        XCTAssertEqual(related[0].mediaUrls, ["https://cdn.example.com/a.jpg"])
        XCTAssertEqual(related[1].mediaUrls, ["https://media.licdn.com/dms/image/v2/R/feedshare-shrink_800/0/r"])

        // a new post's picture goes to the post published at that time
        let newPost = LinkedInPost(date: ISO8601DateFormatter().date(from: "2026-12-01T10:00:30Z"), text: "Day 1 in Example City",
                                   link: "https://www.linkedin.com/feed/update/urn:li:activity:77")
        XCTAssertEqual(cache.attach(to: [newPost])[0].mediaUrls, ["https://media.licdn.com/dms/image/v2/N/feedshare-shrink_800/0/n"])

        cache.clear()
        XCTAssertTrue(cache.pictures.isEmpty)
        XCTAssertEqual(cache.summary, "No pictures cached yet.")
    }
}

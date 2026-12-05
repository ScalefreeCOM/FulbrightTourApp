import XCTest
import SQLite3
@testable import StudyToursCore

/// WhatsApp group reading, sync planning and Bill's tool — with a made-up database (fictitious names only).
final class WhatsAppTests: XCTestCase {
    let group = "120363000000000001@g.us", other = "120363000000000002@g.us"
    let t0 = Date(timeIntervalSinceReferenceDate: 812_000_000)

    func testFieldValueRoundTrip() {
        let g = WhatsAppGroup(jid: group, name: "Study Tour (Brussels) 2026")
        XCTAssertEqual(WhatsAppGroup.parse(fieldValue: g.fieldValue), g)
        XCTAssertEqual(WhatsAppGroup.parse(fieldValue: group)?.jid, group)
        XCTAssertNil(WhatsAppGroup.parse(fieldValue: "Some group"))
        XCTAssertNil(WhatsAppGroup.parse(fieldValue: "Jane (491700000000@s.whatsapp.net)"))
    }

    func testPlanAddsOnlyNewMessagesAndPhotos() {
        let a = WhatsAppMessage(id: "3EB0AAAA1111", date: t0, sender: "Jane Doe", kind: .text, text: "Bus at 9?")
        let b = WhatsAppMessage(id: "3EB0BBBB2222", date: t0 + 60, sender: "", fromMe: true, kind: .photo, text: "Atomium", mediaPath: "Media/x/1.jpg")
        let c = WhatsAppMessage(id: "3EB0CCCC3333", date: t0 + 120, sender: "John Roe", kind: .text, text: "Line 1\nLine 2")
        let first = WhatsAppSync.plan(messages: [c, a, b], docText: "", photoNames: [], me: "Max Example")
        XCTAssertEqual(first.newMessages, 3)
        XCTAssertEqual(first.photos.count, 1)
        XCTAssertTrue(first.photos[0].name.hasSuffix("Max Example [3EB0BBBB2222].jpg"), first.photos[0].name)
        XCTAssertTrue(first.append.contains("· Max Example: [Photo] Atomium"))
        XCTAssertTrue(first.append.contains("John Roe: Line 1\n    Line 2"))
        XCTAssertLessThan(first.append.range(of: "Bus at 9")!.lowerBound, first.append.range(of: "Line 1")!.lowerBound)
        // second run: the document and the folder already have them
        let again = WhatsAppSync.plan(messages: [a, b, c], docText: "Intro\n" + first.append,
                                      photoNames: first.photos.map(\.name), me: "Max Example")
        XCTAssertEqual(again.newMessages, 0); XCTAssertEqual(again.append, ""); XCTAssertTrue(again.photos.isEmpty)
    }

    // MARK: Reading the database

    private func makeStore() throws -> WhatsAppStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wa-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Message/Media/g1"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Message/Media/g2"), withIntermediateDirectories: true)
        try Data("photo-1".utf8).write(to: dir.appendingPathComponent("Message/Media/g1/p1.jpg"))
        try Data("photo-2".utf8).write(to: dir.appendingPathComponent("Message/Media/g2/p2.jpg"))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("ChatStorage.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let d = t0.timeIntervalSinceReferenceDate
        let sql = """
        CREATE TABLE ZWACHATSESSION (Z_PK INTEGER PRIMARY KEY, ZSESSIONTYPE INTEGER, ZREMOVED INTEGER, ZCONTACTJID TEXT, ZPARTNERNAME TEXT, ZLASTMESSAGEDATE REAL);
        CREATE TABLE ZWAGROUPMEMBER (Z_PK INTEGER PRIMARY KEY, ZCONTACTNAME TEXT, ZFIRSTNAME TEXT);
        CREATE TABLE ZWAMEDIAITEM (Z_PK INTEGER PRIMARY KEY, ZMEDIALOCALPATH TEXT, ZTITLE TEXT);
        CREATE TABLE ZWAMESSAGE (Z_PK INTEGER PRIMARY KEY, ZCHATSESSION INTEGER, ZGROUPMEMBER INTEGER, ZMEDIAITEM INTEGER, ZSTANZAID TEXT,
                                 ZMESSAGEDATE REAL, ZISFROMME INTEGER, ZMESSAGETYPE INTEGER, ZTEXT TEXT, ZPUSHNAME TEXT);
        INSERT INTO ZWACHATSESSION VALUES (1, 0, 0, '491700000000@s.whatsapp.net', 'Jane Doe', \(d + 500));
        INSERT INTO ZWACHATSESSION VALUES (2, 1, 0, '\(group)', 'Study Tour Example 2026', \(d + 300));
        INSERT INTO ZWACHATSESSION VALUES (3, 1, 0, '\(other)', 'Family', \(d + 400));
        INSERT INTO ZWAGROUPMEMBER VALUES (1, 'Jane Doe', 'Jane'), (2, '+49 170 0000000', NULL);
        INSERT INTO ZWAMEDIAITEM VALUES (1, 'Media/g1/p1.jpg', 'Atomium'), (2, 'Media/g2/p2.jpg', NULL);
        INSERT INTO ZWAMESSAGE VALUES (1, 1, NULL, NULL, 'DM1', \(d + 10), 0, 0, 'private message', 'Jane');
        INSERT INTO ZWAMESSAGE VALUES (2, 2, 1, NULL, 'G1', \(d + 20), 0, 0, 'Bus at 9?', 'Jane');
        INSERT INTO ZWAMESSAGE VALUES (3, 2, NULL, 1, 'G2', \(d + 30), 1, 1, NULL, NULL);
        INSERT INTO ZWAMESSAGE VALUES (4, 2, 2, NULL, 'G3', \(d + 40), 0, 6, NULL, NULL);
        INSERT INTO ZWAMESSAGE VALUES (5, 2, 2, NULL, 'G4', \(d + 50), 0, 0, 'Thanks!', NULL);
        INSERT INTO ZWAMESSAGE VALUES (6, 3, NULL, 2, 'O1', \(d + 60), 0, 1, NULL, 'Mum');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        return WhatsAppStore(folder: dir)
    }

    func testGroupsListNamesOfGroupsOnly() throws {
        let s = try makeStore()
        let g = try s.groups()
        XCTAssertEqual(g.map(\.name), ["Family", "Study Tour Example 2026"])   // newest first, never the direct chat
        XCTAssertNil(try s.group("491700000000@s.whatsapp.net"))
        XCTAssertEqual(try s.group(group)?.name, "Study Tour Example 2026")
    }

    func testMessagesOnlyFromTheSelectedGroup() throws {
        let s = try makeStore()
        let m = try s.messages(group: group, from: nil, to: nil)
        XCTAssertEqual(m.map(\.id), ["G1", "G2", "G4"])                    // no DM, no other group, no system event
        XCTAssertEqual(m[0].sender, "Jane Doe")
        XCTAssertEqual(m[1].kind, .photo); XCTAssertEqual(m[1].text, "Atomium"); XCTAssertTrue(m[1].fromMe)
        XCTAssertEqual(m[2].sender, "")                                     // a phone number is never used as a name
        XCTAssertEqual(try s.messages(group: group, from: t0 + 25, to: t0 + 45).map(\.id), ["G2"])
        XCTAssertThrowsError(try s.messages(group: "491700000000@s.whatsapp.net", from: nil, to: nil))
    }

    func testMediaOnlyFromTheGroupAndItsFolder() throws {
        let s = try makeStore()
        let photo = try s.messages(group: group, from: nil, to: nil).first { $0.kind == .photo }!
        XCTAssertEqual(try s.mediaData(group: group, message: photo), Data("photo-1".utf8))
        // a message of another group, or a forged path, is refused
        let foreign = WhatsAppMessage(id: "O1", date: t0, sender: "", kind: .photo, mediaPath: "Media/g2/p2.jpg")
        XCTAssertNil(try s.mediaData(group: group, message: foreign))
        var forged = photo; forged.mediaPath = "Media/g2/p2.jpg"
        XCTAssertNil(try s.mediaData(group: group, message: forged))
        forged.mediaPath = "../ChatStorage.sqlite"
        XCTAssertNil(try s.mediaData(group: group, message: forged))
    }

    // MARK: Bill

    func testBillReadsTheGroupReadOnly() async throws {
        let msgs = [WhatsAppMessage(id: "A", date: t0, sender: "Jane Doe", kind: .text, text: "Bus at 9?"),
                    WhatsAppMessage(id: "B", date: t0 + 60, sender: "John Roe", kind: .text, text: "Thanks!")]
        let w = WhatsAppIntegration(messages: { _, _ in ("Study Tour Example 2026", msgs) }, me: { "Max Example" })
        XCTAssertEqual(ToolRegistry([w]).validationErrors(), [])
        XCTAssertTrue(w.tools.allSatisfy { $0.spec.kind == .read })
        let out = try await w.tools[0].run(["contains": "bus"], nil)
        XCTAssertEqual(out.content["shown"], .number(1))
        XCTAssertTrue(out.content["messages"]?.array?.first?.string?.hasSuffix("Jane Doe: Bus at 9?") == true)
        let none = WhatsAppIntegration(messages: { _, _ in nil }, me: { "" })
        do { _ = try await none.tools[0].run([:], nil); XCTFail() } catch {}
    }
}

/// Against WhatsApp for Mac on this computer (opt-in: WHATSAPP_LIVE=1 swift test --filter WhatsAppLiveTests):
/// checks the queries still match WhatsApp's format. Prints counts only — never names or messages.
final class WhatsAppLiveTests: XCTestCase {
    func testQueriesMatchInstalledWhatsApp() throws {
        guard ProcessInfo.processInfo.environment["WHATSAPP_LIVE"] == "1" else { throw XCTSkip("set WHATSAPP_LIVE=1") }
        let s = WhatsAppStore()
        let groups = try s.groups()
        XCTAssertFalse(groups.isEmpty)
        var messages = 0, photos = 0, readable = 0, named = 0
        for g in groups.prefix(5) {
            let m = try s.messages(group: g.jid, from: nil, to: nil)
            messages += m.count; named += m.filter { !$0.sender.isEmpty || $0.fromMe }.count
            for p in m where p.kind == .photo && p.mediaPath != nil { photos += 1; if try s.mediaData(group: g.jid, message: p) != nil { readable += 1 } }
        }
        print("WHATSAPP-LIVE groups=\(groups.count) messages(5 groups)=\(messages) withSender=\(named) photos=\(photos) readable=\(readable)")
    }
}

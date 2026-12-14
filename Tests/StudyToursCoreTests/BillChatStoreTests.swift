import XCTest
@testable import StudyToursCore

final class BillChatStoreTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("bill-chats-\(UUID().uuidString)", isDirectory: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func chat(_ prompt: String, program: String? = "2027.09 Brussels Study Tour", updated: Date) -> BillConversation {
        var c = BillConversation()
        c.title = BillConversation.title(from: prompt)
        c.programName = program
        c.addUserMessage(prompt, context: "ctx")
        c.apply(.message(AssistantMessage(role: .assistant, parts: [.text("Certainly. The answer about \(prompt).")])))
        c.updated = updated
        return c
    }

    func testSavedChatsAreListedNewestFirst() throws {
        let store = BillChatStore(directory: dir)
        let old = chat("Which host visits are confirmed?", updated: Date(timeIntervalSince1970: 1_000))
        let new = chat("Draft a briefing", program: nil, updated: Date(timeIntervalSince1970: 2_000))
        try store.save(old); try store.save(new)
        try store.save(BillConversation())   // empty chats are not kept
        let list = store.list()
        XCTAssertEqual(list.map(\.title), ["Draft a briefing", "Which host visits are confirmed?"])
        XCTAssertEqual(list.last?.programName, "2027.09 Brussels Study Tour")
        XCTAssertNil(list.first?.programName)
    }

    func testLoadAndDelete() throws {
        let store = BillChatStore(directory: dir)
        let c = chat("Which host visits are confirmed?", updated: Date())
        try store.save(c)
        let loaded = try XCTUnwrap(store.load(c.id))
        XCTAssertEqual(loaded.messages, c.messages)
        XCTAssertEqual(loaded.displayTitle, "Which host visits are confirmed?")
        store.delete(c.id)
        XCTAssertNil(store.load(c.id))
        XCTAssertEqual(store.list(), [])
    }

    func testSearchLooksIntoTheConversation() throws {
        let store = BillChatStore(directory: dir)
        try store.save(chat("Which host visits are confirmed?", updated: Date()))
        try store.save(chat("Draft a briefing", updated: Date()))
        let all = store.list()
        XCTAssertEqual(store.search("briefing", in: all).map(\.title), ["Draft a briefing"])
        XCTAssertEqual(store.search("answer about which host", in: all).map(\.title), ["Which host visits are confirmed?"])
        XCTAssertEqual(store.search("brussels", in: all).count, 2)   // program name
        XCTAssertEqual(store.search("  ", in: all).count, 2)
    }

    func testICloudPlaceholdersAndOtherFilesAreSkipped() throws {
        let store = BillChatStore(directory: dir)
        try store.save(chat("Which host visits are confirmed?", updated: Date()))
        try Data("x".utf8).write(to: dir.appendingPathComponent(".\(UUID().uuidString).json.icloud"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("notes.json"))
        XCTAssertEqual(store.list().count, 1)
    }

    func testTitles() {
        XCTAssertEqual(BillConversation.title(from: "  Kindly list the visits\nand more"), "Kindly list the visits")
        XCTAssertEqual(BillConversation.title(from: ""), "New chat")
        XCTAssertEqual(BillConversation.title(from: String(repeating: "a", count: 80)).count, 60)
    }

    func testSections() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "Europe/Berlin")!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 12))!
        func ago(_ d: Int) -> Date { cal.date(byAdding: .day, value: -d, to: now)! }
        XCTAssertEqual(BillChatStore.section(for: ago(0), now: now, calendar: cal), "Today")
        XCTAssertEqual(BillChatStore.section(for: ago(1), now: now, calendar: cal), "Yesterday")
        XCTAssertEqual(BillChatStore.section(for: ago(5), now: now, calendar: cal), "Previous 7 Days")
        XCTAssertEqual(BillChatStore.section(for: ago(20), now: now, calendar: cal), "Previous 30 Days")
        XCTAssertEqual(BillChatStore.section(for: ago(60), now: now, calendar: cal), "October")
        XCTAssertEqual(BillChatStore.section(for: ago(400), now: now, calendar: cal), "November 2025")
    }

    func testChatsSavedBeforeTheHistoryStillLoad() throws {
        // a file of the single-chat version: no title, program or dates
        var c = BillConversation()
        c.addUserMessage("Old question", context: "ctx")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        var obj = try JSONSerialization.jsonObject(with: enc.encode(c)) as! [String: Any]
        for k in ["title", "programName", "created", "updated"] { obj.removeValue(forKey: k) }
        try JSONSerialization.data(withJSONObject: obj).write(to: dir.appendingPathComponent("\(c.id.uuidString).json"))
        let list = BillChatStore(directory: dir).list()
        XCTAssertEqual(list.first?.title, "Old question")
    }
}

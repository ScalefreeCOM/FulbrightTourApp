import XCTest
@testable import StudyToursCore

final class BillAuditTests: XCTestCase {
    private let program = "701000000000001"
    private let chat = UUID()

    private func entry(_ kind: BillAudit.Kind, _ text: String, actions: [String] = [], note: String? = nil) -> BillAudit.Entry {
        BillAudit.Entry(kind: kind, text: text, programId: program, programName: "2027.09 Brussels Study Tour", chatId: chat,
                        provider: "Claude", userName: "Jane Doe", actions: actions, note: note,
                        date: Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testPromptBecomesACompletedTaskOnTheProgram() {
        let f = BillAudit.taskFields(entry(.prompt, "Which host visits does this program have?\nAnd when?"))
        XCTAssertEqual(f["WhatId"], program)
        XCTAssertEqual(f["Subject"], "Bill · Prompt: Which host visits does this program have?")
        XCTAssertEqual(f["Status"], "Completed")
        XCTAssertEqual(f["ActivityDate"], "2027-01-15")
        let d = f["Description"] ?? ""
        XCTAssertTrue(d.hasPrefix("Which host visits does this program have?\nAnd when?"))
        XCTAssertTrue(d.contains("Asked by: Jane Doe"))
        XCTAssertTrue(d.contains("AI: Claude"))
        XCTAssertTrue(d.contains(chat.uuidString))
        XCTAssertNil(f["Phase__c"], "no phase, so it never shows up as a checklist item")
    }

    func testAnswerListsActionsAndHowItEnded() {
        let d = BillAudit.description(entry(.answer, "Certainly. Three visits.", actions: ["salesforce_query: Queried Opportunity — 3 records"],
                                            note: "stopped by the user"))
        XCTAssertTrue(d.contains("Note: stopped by the user"))
        XCTAssertTrue(d.contains("- salesforce_query: Queried Opportunity — 3 records"))
        XCTAssertTrue(d.contains("Answered for: Jane Doe"))
    }

    func testLongTextsFitSalesforceLimits() {
        let long = String(repeating: "x", count: 50_000)
        let f = BillAudit.taskFields(entry(.answer, long))
        XCTAssertLessThanOrEqual(f["Subject"]!.count, 255)
        XCTAssertLessThanOrEqual(f["Description"]!.count, 32_000)
        XCTAssertTrue(f["Description"]!.contains("shortened"))
        XCTAssertTrue(f["Description"]!.contains("Bill audit trail"), "the footer is never cut off")
    }

    func testEmptyAnswerStillRecorded() {
        let f = BillAudit.taskFields(entry(.answer, "", note: "error: timeout"))
        XCTAssertEqual(f["Subject"], "Bill · Answer")
        XCTAssertTrue(f["Description"]!.hasPrefix("(no text)"))
    }

    func testAuditSubjectsAreRecognised() {
        XCTAssertTrue(BillAudit.isAuditSubject("Bill · Answer: x"))
        XCTAssertFalse(BillAudit.isAuditSubject("Book the bus"))
        XCTAssertFalse(BillAudit.isAuditSubject(nil))
    }

    func testWriterKeepsOrderAndReportsFailures() async {
        final class Box: @unchecked Sendable { var subjects: [String] = []; var errors: [String] = []; let lock = NSLock() }
        let box = Box()
        let w = BillAuditWriter(write: { f in
            if f["Subject"]!.contains("fail") { throw AppError("INSUFFICIENT_ACCESS") }
            try await Task.sleep(nanoseconds: f["Subject"]!.contains("Prompt") ? 20_000_000 : 0)
            box.lock.withLock { box.subjects.append(f["Subject"]!) }
        }, onError: { m in box.lock.withLock { box.errors.append(m) } })
        await w.record(entry(.prompt, "first"))
        await w.record(entry(.answer, "second"))
        await w.record(entry(.answer, "fail"))
        await w.flush()
        XCTAssertEqual(box.subjects, ["Bill · Prompt: first", "Bill · Answer: second"])
        XCTAssertEqual(box.errors.count, 1)
        XCTAssertTrue(box.errors[0].contains("INSUFFICIENT_ACCESS"))
    }

    func testAnswerCollectsTextAndToolCallsAfterThePrompt() {
        var c = BillConversation()
        c.addUserMessage("old question", context: "ctx")
        c.apply(.message(AssistantMessage(role: .assistant, parts: [.text("old answer")])))
        c.addUserMessage("Which visits?", context: "ctx")
        let i = c.messages.count - 1
        c.apply(.message(AssistantMessage(role: .assistant, parts: [.text("Let me look."), .toolCall(id: "t1", name: "salesforce_query", arguments: [:])])))
        c.apply(.toolFinished(id: "t1", name: "salesforce_query", summary: "Queried Opportunity — 3 records", links: [], isError: false))
        c.apply(.message(AssistantMessage(role: .user, parts: [.toolResult(id: "t1", content: "{}", isError: false)])))
        c.apply(.message(AssistantMessage(role: .assistant, parts: [.text("There are three.")])))
        let a = c.answer(after: i)
        XCTAssertEqual(a.text, "Let me look.\n\nThere are three.")
        XCTAssertEqual(a.actions, ["salesforce_query: Queried Opportunity — 3 records"])
    }
}

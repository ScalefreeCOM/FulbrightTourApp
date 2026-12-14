import XCTest
@testable import StudyToursCore

final class FollowUpCampaignTests: XCTestCase {

    func testNamesReferenceTheProgram() {
        XCTAssertEqual(FollowUpCampaign.name(.thankYou, programName: "2026.09 Brussels Study Tour"),
                       "Thank-you letter – 2026.09 Brussels Study Tour")
        XCTAssertEqual(FollowUpCampaign.name(.survey, programName: " 2026.09 Brussels Study Tour "),
                       "Feedback survey – 2026.09 Brussels Study Tour")
        let long = FollowUpCampaign.name(.thankYou, programName: String(repeating: "x", count: 120))
        XCTAssertEqual(long.count, 80)                         // Campaign name limit
        XCTAssertTrue(long.hasPrefix("Thank-you letter – "))
    }

    func testDescriptionNamesProgramAndAudience() {
        let d = FollowUpCampaign.description(.survey, programName: "2026.09 Brussels Study Tour", programId: "701000000000001",
                                             detail: "Feedback form: https://docs.google.com/forms/d/abc/edit")
        XCTAssertTrue(d.contains("2026.09 Brussels Study Tour"))
        XCTAssertFalse(d.contains("701000000000001"))   // names, not record ids
        XCTAssertTrue(d.contains("Attending"))
        XCTAssertTrue(d.hasSuffix("Feedback form: https://docs.google.com/forms/d/abc/edit"))
        XCTAssertTrue(FollowUpCampaign.description(.thankYou, programName: "T", programId: "1").contains("opportunities"))
    }

    func testPeopleAreUniqueAndSummaryCountsMissingEmails() {
        let people = FollowUpCampaign.unique([
            .init(id: "003A", isLead: false, name: "Jane Doe", email: "jane@example.com", organization: "Example Ministry"),
            .init(id: "003A", isLead: false, name: "Jane Doe", email: "jane@example.com", organization: "Other visit"),
            .init(id: "003B", isLead: false, name: "John Doe", email: " ", organization: "Example Agency"),
            .init(id: "", isLead: false, name: "No id", email: "", organization: ""),
        ])
        XCTAssertEqual(people.map(\.id), ["003A", "003B"])
        XCTAssertEqual(people.first?.organization, "Example Ministry")
        var r = FollowUpCampaign.Result(kind: .thankYou, campaignId: "701X", name: "Thank-you letter – T", people: people)
        r.created = true; r.added = 1; r.alreadyMembers = 1
        XCTAssertEqual(r.withoutEmail, 1)
        XCTAssertEqual(r.summary, "Created “Thank-you letter – T”: 1 hosts and organizers added, 1 already members (1 without email)")
    }

    func testFeedbackFormCanBeLinkedLikeOtherFiles() {
        let k = DriveStructure.LinkedFile.feedbackForm
        XCTAssertEqual(k.mimeType, "application/vnd.google-apps.form")
        XCTAssertEqual(SFMap[k.mappingKey], "Feedback_Form__c")
        XCTAssertEqual(DriveStructure.id(from: k.url("1FormIdAbCdEfGh")), "1FormIdAbCdEfGh")
        XCTAssertEqual(SFMap["program.followUpTypeValue"], "Email")
    }

    func testTemplateSettingIsOptionalInOlderSettings() throws {
        let g = try JSONDecoder().decode(GoogleSettings.self, from: Data(#"{"clientId": "x"}"#.utf8))
        XCTAssertEqual(g.feedbackFormTemplateId, "")
        var n = GoogleSettings(); n.feedbackFormTemplateId = "1Tpl"; n.feedbackFormTemplateName = "Feedback template"
        let back = try JSONDecoder().decode(GoogleSettings.self, from: try JSONEncoder().encode(n))
        XCTAssertEqual(back.feedbackFormTemplateId, "1Tpl")
        XCTAssertEqual(back.feedbackFormTemplateName, "Feedback template")
    }
}

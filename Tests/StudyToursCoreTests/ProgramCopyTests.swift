import XCTest
@testable import StudyToursCore

final class ProgramCopyTests: XCTestCase {
    private func date(_ s: String) -> Date {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.date(from: s)!
    }

    func testSuggestedNameFollowsTheNewStart() {
        XCTAssertEqual(ProgramCopy.suggestedName(for: "2026.09 Brussels Study Tour", newStart: date("2027-09-14")), "2027.09 Brussels Study Tour")
        XCTAssertEqual(ProgramCopy.suggestedName(for: "2026.04 Luxembourg Study Tour", newStart: date("2027-05-02")), "2027.05 Luxembourg Study Tour")
        XCTAssertEqual(ProgramCopy.suggestedName(for: "Study Tour Brussels 2026", newStart: date("2027-09-14")), "Study Tour Brussels 2027")
        XCTAssertEqual(ProgramCopy.suggestedName(for: "Study Tour Brussels", newStart: date("2027-09-14")), "Study Tour Brussels 2027")
    }

    func testVisitNamesAreRenamed() {
        XCTAssertEqual(ProgramCopy.renamed("2026.09 Brussels Study Tour – Example Ministry", from: "2026.09 Brussels Study Tour", to: "2027.09 Brussels Study Tour"),
                       "2027.09 Brussels Study Tour – Example Ministry")
        XCTAssertEqual(ProgramCopy.renamed("Example Agency 2026.09", from: "2026.09 Brussels Study Tour", to: "2027.09 Brussels Study Tour"),
                       "Example Agency 2027.09")
        XCTAssertEqual(ProgramCopy.renamed("Example Agency", from: "2026.09 Brussels Study Tour", to: "2027.09 Brussels Study Tour"), "Example Agency")
    }

    func testCampaignDropsDocumentsAndResults() {
        let source: [String: Any] = [
            "Id": "701A", "Name": "2026.09 Brussels Study Tour", "ParentId": "701P", "Type": "Study Tour", "Status": "Completed",
            "StartDate": "2026-09-14", "EndDate": "2026-09-18", "ActualCost": 1200, "NumberSent": 40, "BudgetedCost": 5000,
            "Study_Tour_City__c": "Brussels", "Drive_Folder__c": "https://drive.example.com/f", "Agenda_Document__c": "https://docs.example.com/a",
            "Feedback_Form__c": "https://docs.example.com/form", "Feedback_Responses__c": "https://docs.example.com/s",
            "Report_External__c": "https://docs.example.com/r", "Report_Internal__c": "https://docs.example.com/ri", "Knowledge_Base__c": "https://docs.example.com/own-kb",
            "OwnerId": "005A", "Description": NSNull(),
        ]
        let creatable = Set(source.keys).subtracting(["Id"])
        let f = ProgramCopy.campaignFields(source: source, creatable: creatable, name: " 2027.09 Brussels Study Tour ",
                                           start: date("2027-09-13"), end: date("2027-09-17"), knowledgeBaseURL: "https://docs.example.com/global-kb")
        XCTAssertEqual(f["Name"] as? String, "2027.09 Brussels Study Tour")
        XCTAssertEqual(f["StartDate"] as? String, "2027-09-13")
        XCTAssertEqual(f["EndDate"] as? String, "2027-09-17")
        XCTAssertEqual(f["ParentId"] as? String, "701P")
        XCTAssertEqual(f["Type"] as? String, "Study Tour")
        XCTAssertEqual(f["Study_Tour_City__c"] as? String, "Brussels")
        XCTAssertEqual(f["BudgetedCost"] as? Int, 5000)
        XCTAssertEqual(f["Knowledge_Base__c"] as? String, "https://docs.example.com/global-kb")
        XCTAssertEqual(f["IsActive"] as? Bool, true)
        for gone in ["Id", "Status", "ActualCost", "NumberSent", "Drive_Folder__c", "Agenda_Document__c", "Feedback_Form__c",
                     "Feedback_Responses__c", "Report_External__c", "Report_Internal__c", "Description"] {
            XCTAssertNil(f[gone], gone)
        }
    }

    func testVisitStartsOverButKeepsOrganizationAndPeople() {
        let source: [String: Any] = [
            "Id": "006A", "Name": "2026.09 Brussels Study Tour – Example Ministry", "AccountId": "001A", "StageName": "Closed Lost",
            "CloseDate": "2026-08-01", "Probability": 0, "ForecastCategoryName": "Omitted", "Loss_Reason__c": "No time",
            "Visit_Start__c": "2026-09-15T09:00:00.000+0000", "Visit_End__c": "2026-09-15T11:00:00.000+0000", "List_Deadline__c": "2026-09-01",
            "Visit_Location__c": "Example Street 1, 1000 Brussels", "Attendee_List_Recipient__c": "003R", "ContactId": "003C",
            "Description": "Ask for the large room.", "CampaignId": "701A", "Account": ["Name": "Example Ministry"],
            "Budget_Confirmed__c": true, "Discovery_Completed__c": true, "ROI_Analysis_Completed__c": false,
        ]
        let creatable = Set(source.keys).subtracting(["Id", "Account"])
        let f = ProgramCopy.opportunityFields(source: source, creatable: creatable,
                                              checkboxes: ["Budget_Confirmed__c", "Discovery_Completed__c", "ROI_Analysis_Completed__c"],
                                              programId: "701B",
                                              oldProgramName: "2026.09 Brussels Study Tour", newProgramName: "2027.09 Brussels Study Tour",
                                              shiftDays: 364, fallbackClose: date("2027-09-17"))
        XCTAssertEqual(f["Name"] as? String, "2027.09 Brussels Study Tour – Example Ministry")
        XCTAssertEqual(f["CampaignId"] as? String, "701B")
        XCTAssertEqual(f["AccountId"] as? String, "001A")
        XCTAssertEqual(f["StageName"] as? String, "Qualification")
        XCTAssertEqual(f["CloseDate"] as? String, "2027-07-31")
        XCTAssertEqual(f["Visit_Location__c"] as? String, "Example Street 1, 1000 Brussels")
        XCTAssertEqual(f["Attendee_List_Recipient__c"] as? String, "003R")
        let d = f["Description"] as? String ?? ""
        XCTAssertTrue(d.hasPrefix("Copied from “2026.09 Brussels Study Tour – Example Ministry” (2026.09 Brussels Study Tour), stage there: Closed Lost."))
        XCTAssertTrue(d.hasSuffix("Ask for the large room."))
        for gone in ["Id", "Probability", "ForecastCategoryName", "Loss_Reason__c", "Visit_Start__c", "Visit_End__c",
                     "List_Deadline__c", "ContactId", "Account", "Budget_Confirmed__c", "Discovery_Completed__c", "ROI_Analysis_Completed__c"] {
            XCTAssertNil(f[gone], gone)
        }
        XCTAssertEqual(ProgramCopy.shiftDays(from: date("2026-09-14"), to: date("2027-09-13")), 364)
    }
}

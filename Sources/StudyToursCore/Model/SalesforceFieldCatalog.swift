import Foundation

/// What each field the app uses looks like, so a missing field can be checked and created in any org.
///
/// The catalog is keyed by Salesforce mapping key ("program.feedbackForm" …). The API name always comes from the
/// mapping (`SFMap`), so an org that renamed a field in `salesforce-mapping.json` is checked and created under its
/// own name. Definitions mirror the metadata package in `salesforce/` (incl. `salesforce/prerequisites`).
public enum SFFieldCatalog {

    public enum Kind: Sendable, Equatable {
        case text(Int), textArea, longText(Int), url, phone, email, date, dateTime, checkbox
        case picklist([String])
        case lookup(to: String, relationshipName: String, relationshipLabel: String)
    }

    public struct Spec: Sendable {
        public let key: String
        public let label: String
        public let kind: Kind
        public let description: String
    }

    /// One field the app needs, resolved against the current mapping.
    public struct Field: Sendable, Equatable, Identifiable {
        public let key: String
        /// Object to describe ("Task" for activity fields).
        public let object: String
        /// Object custom fields are created on ("Activity" for Task/Event fields).
        public let metadataObject: String
        public let name: String
        public let label: String
        public let kind: Kind
        public let description: String
        public var id: String { "\(object).\(name)" }
        /// Standard fields (no "__c") cannot be created — they need a different mapping instead.
        public var isCustom: Bool { name.hasSuffix("__c") }
        public var fullName: String { "\(metadataObject).\(name)" }
    }

    static let objects = ["member": "Lead", "programMember": "CampaignMember", "program": "Campaign",
                          "task": "Task", "hostVisit": "Opportunity", "contact": "Contact", "user": "User"]

    /// Every mapping key that names a field (the others are picklist values or relationship names).
    public static var specs: [Spec] {
        let attendance = unique(["Invited", "Applied", SFMap["programMember.attendingValue"], "Cancelled"])
        let idTypes = unique([SFMap["member.idTypeIdCardValue"], SFMap["member.idTypePassportValue"]])
        // child relationship on Contact (must be unique there); the Opportunity side uses "<field>__r" automatically
        let recipient = SFMap["hostVisit.recipient"]
        let relName = recipient == "Attendee_List_Recipient__c" ? "Attendee_List_Opportunities"
            : String(recipient.replacingOccurrences(of: "__c", with: "").prefix(26)) + "_Opps"
        return [
            // Member (Lead)
            Spec(key: "member.firstName", label: "First Name", kind: .text(40), description: "First name of the member."),
            Spec(key: "member.lastName", label: "Last Name", kind: .text(80), description: "Last name of the member."),
            Spec(key: "member.email", label: "Email", kind: .email, description: "Email of the member."),
            Spec(key: "member.phone", label: "Mobile", kind: .phone, description: "Mobile phone of the member."),
            Spec(key: "member.organization", label: "Organization", kind: .text(255), description: "Organization of the member."),
            Spec(key: "member.title", label: "Title", kind: .text(128), description: "Job title of the member."),
            Spec(key: "member.leadSource", label: "Lead Source", kind: .picklist([SFMap["member.leadSourceValue"]]),
                 description: "Where the member came from."),
            Spec(key: "member.birthDate", label: "Birth Date", kind: .date, description: "Date of birth (passport data, deleted after the tour)."),
            Spec(key: "member.nationality", label: "Citizenship", kind: .picklist(OrgPicklists.countries),
                 description: "Citizenship of the member (passport data)."),
            Spec(key: "member.identificationType", label: "Identification Type", kind: .picklist(idTypes),
                 description: "Passport or national ID card."),
            Spec(key: "member.passportNumber", label: "Identification Number", kind: .text(20),
                 description: "Passport or ID card number (deleted after the tour)."),
            Spec(key: "member.passportExpiry", label: "Expiry Date", kind: .date, description: "Expiry date of the passport or ID card."),
            Spec(key: "member.passportIssuingCountry", label: "Issuing Country", kind: .picklist(OrgPicklists.countries),
                 description: "Country that issued the passport or ID card."),
            Spec(key: "member.greeting", label: "Greeting", kind: .text(100),
                 description: "Salutation (\"Dear first name:\"); carried over to the Contact when a lead is converted."),
            Spec(key: "member.dietary", label: "Dietary Needs", kind: .text(255), description: "Dietary requirements for restaurants."),
            Spec(key: "member.emergencyContact", label: "Emergency Contact Name", kind: .text(120),
                 description: "Emergency contact during the tour; deleted after the tour."),
            Spec(key: "member.emergencyPhone", label: "Emergency Contact Phone", kind: .phone,
                 description: "Phone of the emergency contact; deleted after the tour."),
            // Program member (CampaignMember)
            Spec(key: "programMember.attendanceStatus", label: "Attendance Status", kind: .picklist(attendance),
                 description: "Whether the member attends the tour."),
            Spec(key: "programMember.status", label: "Status", kind: .picklist([SFMap["programMember.newMemberStatusValue"]]),
                 description: "Program member status."),
            // Program (Campaign)
            Spec(key: "program.type", label: "Type", kind: .picklist([SFMap["program.studyTourTypeValue"]]), description: "Program type."),
            Spec(key: "program.city", label: "Study Tour City", kind: .text(80), description: "City/region of the tour; shown in the app header."),
            Spec(key: "program.topic", label: "Study Tour Topic", kind: .text(255),
                 description: "Guiding theme of the tour, e.g. European Sovereignty; the meeting-request letters are written around it."),
            Spec(key: "program.topicDetails", label: "Study Tour Topic Details", kind: .longText(InvitationLetter.topicDetailsLimit),
                 description: "Background on the topic (questions, focus), used by the AI to write better letters."),
            Spec(key: "program.driveFolder", label: "Drive Folder", kind: .url, description: "Link to the tour folder in the shared study-tour Drive folder."),
            Spec(key: "program.agendaDocument", label: "Agenda Document", kind: .url, description: "Link to the tour's copy of the agenda Slides template."),
            Spec(key: "program.knowledgeBase", label: "Knowledge Base", kind: .url, description: "Google Doc the email assistant uses."),
            Spec(key: "program.feedbackForm", label: "Feedback Form", kind: .url, description: "Link to the tour's feedback form."),
            Spec(key: "program.feedbackResponses", label: "Feedback Responses", kind: .url,
                 description: "Link to the Google Sheet with the feedback form's responses."),
            Spec(key: "program.reportExternal", label: "Report External", kind: .url,
                 description: "Link to the tour report for publication (Google Doc)."),
            Spec(key: "program.reportInternal", label: "Report Internal", kind: .url,
                 description: "Link to the internal tour report with all feedback (Google Doc); not for publication."),
            Spec(key: "program.whatsappGroup", label: "Public WhatsApp Group", kind: .text(255),
                 description: "The study group's WhatsApp group as \"Group name (group id)\"; chosen in the app (Mac, optional)."),
            Spec(key: "program.letterSigner1", label: "Invitation Letter Signer 1",
                 kind: .lookup(to: "User", relationshipName: "Program_Letter_Signer_1", relationshipLabel: "Programs (Invitation Letter Signer 1)"),
                 description: "First teammate who signs the invitation letters of all host visits of this program."),
            Spec(key: "program.letterSigner2", label: "Invitation Letter Signer 2",
                 kind: .lookup(to: "User", relationshipName: "Program_Letter_Signer_2", relationshipLabel: "Programs (Invitation Letter Signer 2)"),
                 description: "Second teammate who signs the invitation letters of all host visits of this program."),
            // Checklist (Task)
            Spec(key: "task.phase", label: "Study Tour Phase", kind: .picklist(SFMap.list("task.phaseValues")),
                 description: "Marks a Task as checklist item of a study tour phase."),
            // Host visit (Opportunity)
            Spec(key: "hostVisit.visitStart", label: "Visit Start", kind: .dateTime, description: "Start of the meeting with the host."),
            Spec(key: "hostVisit.visitEnd", label: "Visit End", kind: .dateTime, description: "End of the meeting with the host."),
            Spec(key: "hostVisit.listDeadline", label: "List Deadline", kind: .date, description: "Date the host needs the attendee list."),
            Spec(key: "hostVisit.location", label: "Visit Location", kind: .textArea,
                 description: "Meeting address if it differs from the host organization's address."),
            Spec(key: "hostVisit.recipient", label: "Attendee List Recipient",
                 kind: .lookup(to: "Contact", relationshipName: relName, relationshipLabel: "Attendee Lists (Study Tours)"),
                 description: "Contact who receives the filled attendee form."),
            Spec(key: "hostVisit.letterStatus", label: "Invitation Letter Status", kind: .picklist(InvitationLetter.Status.picklistValues),
                 description: "Where the invitation letter stands: draft, in review, accepted, sent for signature, signed."),
            Spec(key: "hostVisit.letterDocument", label: "Invitation Letter", kind: .url,
                 description: "Google Doc of the invitation letter (in the tour folder's letters sub-folder)."),
            Spec(key: "hostVisit.letterAddressee", label: "Invitation Letter Addressee",
                 kind: .lookup(to: "Contact", relationshipName: "Invitation_Letters", relationshipLabel: "Invitation Letters (Study Tours)"),
                 description: "Official the invitation letter is addressed to."),
            Spec(key: "hostVisit.letterAddresseeChecked", label: "Invitation Letter Addressee Checked", kind: .dateTime,
                 description: "When a team member confirmed that the addressee currently holds the office."),
            Spec(key: "hostVisit.letterSigningId", label: "Invitation Letter Signing Id", kind: .text(64),
                 description: "PandaDoc document id of the letter sent for signature."),
            // Contact
            Spec(key: "contact.greeting", label: "Greeting", kind: .text(100), description: "Salutation used in letters and emails."),
            Spec(key: "contact.vip", label: "VIP", kind: .checkbox, description: "Official role or the person visited (not assistants)."),
            // User (signers of invitation letters)
            Spec(key: "user.signatureRole", label: "Signature Role", kind: .text(120),
                 description: "Role printed under the signature on invitation letters, e.g. Executive Director."),
            Spec(key: "user.sponsoringOrganization", label: "Sponsoring Organization", kind: .text(120),
                 description: "Sponsoring organization the user represents when signing invitation letters."),
        ]
    }

    /// The fields of the current mapping (sorted by object and name). Entries mapped to "" are skipped.
    public static var fields: [Field] {
        specs.compactMap { s -> Field? in
            guard let g = s.key.split(separator: ".").first, let obj = objects[String(g)] else { return nil }
            let name = SFMap[s.key]
            guard !name.isEmpty else { return nil }
            return Field(key: s.key, object: obj, metadataObject: obj == "Task" || obj == "Event" ? "Activity" : obj,
                         name: name, label: s.label, kind: s.kind, description: s.description)
        }.sorted { ($0.object, $0.name) < ($1.object, $1.name) }
    }

    /// Tooling API `CustomField.Metadata` for a field.
    public static func metadata(_ f: Field, knowledgeBaseURL: String = "") -> [String: Any] {
        var m: [String: Any] = ["label": f.label, "description": f.description, "required": false]
        switch f.kind {
        case .text(let n): m["type"] = "Text"; m["length"] = n
        case .textArea: m["type"] = "TextArea"
        case .longText(let n): m["type"] = "LongTextArea"; m["length"] = n; m["visibleLines"] = 6
        case .url: m["type"] = "Url"
        case .phone: m["type"] = "Phone"
        case .email: m["type"] = "Email"
        case .date: m["type"] = "Date"
        case .dateTime: m["type"] = "DateTime"
        case .checkbox: m["type"] = "Checkbox"; m["defaultValue"] = "false"
        case .picklist(let values):
            m["type"] = "Picklist"
            m["valueSet"] = ["restricted": true, "valueSetDefinition": [
                "sorted": false,
                "value": values.map { ["fullName": $0, "label": $0, "default": false] },
            ] as [String: Any]] as [String: Any]
        case .lookup(let to, let relName, let relLabel):
            m["type"] = "Lookup"; m["referenceTo"] = to; m["relationshipName"] = relName
            m["relationshipLabel"] = relLabel; m["deleteConstraint"] = "SetNull"
        }
        if f.key == "program.knowledgeBase", !knowledgeBaseURL.isEmpty {
            m["defaultValue"] = "\"" + knowledgeBaseURL.replacingOccurrences(of: "\"", with: "") + "\""
        }
        return m
    }

    private static func unique(_ a: [String]) -> [String] {
        var seen = Set<String>()
        return a.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

/// Result of checking the org against the field catalog.
public struct SFSchemaReport: Sendable, Equatable {
    public enum Problem: String, Sendable { case notCreated, noAccess }
    public struct Missing: Sendable, Equatable, Identifiable {
        public let field: SFFieldCatalog.Field
        public let problem: Problem
        public var id: String { field.id }
        public var canCreate: Bool { field.isCustom }
    }
    public var missing: [Missing] = []
    public init(missing: [Missing] = []) { self.missing = missing }

    public var isComplete: Bool { missing.isEmpty }
    /// Missing fields the app can create (custom fields; also grants access to existing ones it cannot see).
    public var fixable: [Missing] { missing.filter(\.canCreate) }
    /// "Object.Field" for every missing entry (what the rest of the app checks against).
    public var ids: [String] { missing.map(\.id) }

    /// Fixable fields that don't exist yet / that exist but this user can't see.
    public var toCreate: [Missing] { fixable.filter { $0.problem == .notCreated } }
    public var toGrant: [Missing] { fixable.filter { $0.problem == .noAccess } }

    /// What the fix does, e.g. "Create 2 fields and grant access to 10" — for buttons and headlines.
    public var fixSummary: String {
        func n(_ c: Int) -> String { c == 1 ? "1 field" : "\(c) fields" }
        switch (toCreate.count, toGrant.count) {
        case (0, 0): return ""
        case (let c, 0): return "Create \(n(c))"
        case (0, let g): return "Grant access to \(n(g))"
        case let (c, g): return "Create \(n(c)) and grant access to \(g)"
        }
    }
}

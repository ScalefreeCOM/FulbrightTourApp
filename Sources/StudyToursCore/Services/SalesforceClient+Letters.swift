import Foundation

/// Field names of the invitation-letter workflow (from the Salesforce mapping).
extension F {
    static var letterStatus: String { SFMap["hostVisit.letterStatus"] }
    static var letterDocument: String { SFMap["hostVisit.letterDocument"] }
    static var letterAddressee: String { SFMap["hostVisit.letterAddressee"] }
    static var letterChecked: String { SFMap["hostVisit.letterAddresseeChecked"] }
    static var letterSigner1: String { SFMap["program.letterSigner1"] }
    static var letterSigner2: String { SFMap["program.letterSigner2"] }
    static var programTopic: String { SFMap["program.topic"] }
    static var programTopicDetails: String { SFMap["program.topicDetails"] }
    static var letterSigningId: String { SFMap["hostVisit.letterSigningId"] }
    static var signatureRole: String { SFMap["user.signatureRole"] }
    static var sponsoringOrganization: String { SFMap["user.sponsoringOrganization"] }

    static var letterFields: [String] {
        [letterStatus, letterDocument, letterAddressee, letterChecked, letterSigningId]
    }
}

/// Invitation letters: state on the Opportunity, addressees (contact role "Official"), signers (Users), signed PDF as a file on the visit.
extension SalesforceClient {

    /// Letter fields of the mapping that are missing ("Object.Field"; empty = the workflow can store its state):
    /// the letter on the host visit (Opportunity), the signers on the program (Campaign).
    public func missingLetterFields() async throws -> [String] {
        let opp = try await fieldNames(of: "Opportunity"), program = try await fieldNames(of: "Campaign")
        return F.letterFields.filter { !opp.contains($0) }.map { "Opportunity.\($0)" }
            + [F.letterSigner1, F.letterSigner2, F.programTopic].filter { !program.contains($0) }.map { "Campaign.\($0)" }
    }

    /// User Ids of the program's two signers ("" where not set).
    public func programLetterSigners(programId: String) async throws -> [String] {
        let have = try await fieldNames(of: "Campaign")
        let fields = [F.letterSigner1, F.letterSigner2].filter(have.contains)
        guard fields.count == 2 else { return [] }
        let r = try await query("SELECT \(fields.joined(separator: ", ")) FROM Campaign WHERE Id = '\(Self.esc(programId))' LIMIT 1").first
        return fields.map { r?[$0] as? String ?? "" }
    }

    /// The program's guiding topic ("" if not set or the org lacks the field). The letters are written around it.
    public func programTopic(programId: String) async throws -> String {
        guard try await fieldNames(of: "Campaign").contains(F.programTopic) else { return "" }
        let r = try await query("SELECT \(F.programTopic) FROM Campaign WHERE Id = '\(Self.esc(programId))' LIMIT 1").first
        return (r?[F.programTopic] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func setProgramTopic(programId: String, topic: String) async throws {
        let t = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        try await call("PATCH", "/sobjects/Campaign/\(programId)", body: [F.programTopic: t.isEmpty ? NSNull() : String(t.prefix(255))] as [String: Any])
    }

    /// Background on the topic, for the AI (nil if the org lacks the field).
    public func programTopicDetails(programId: String) async throws -> String? {
        guard try await fieldNames(of: "Campaign").contains(F.programTopicDetails) else { return nil }
        let r = try await query("SELECT \(F.programTopicDetails) FROM Campaign WHERE Id = '\(Self.esc(programId))' LIMIT 1").first
        return (r?[F.programTopicDetails] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func setProgramTopicDetails(programId: String, details: String) async throws {
        guard details.count <= InvitationLetter.topicDetailsLimit else {
            throw AppError("The additional information on the topic is too long (\(details.count) of \(InvitationLetter.topicDetailsLimit) characters).")
        }
        try await call("PATCH", "/sobjects/Campaign/\(programId)", body: [F.programTopicDetails: details.isEmpty ? NSNull() : details] as [String: Any])
    }

    public func setProgramCity(programId: String, city: String) async throws {
        guard try await fieldNames(of: "Campaign").contains(F.city) else { throw AppError("The program field \(F.city) is missing — create it in Settings → Salesforce.") }
        try await call("PATCH", "/sobjects/Campaign/\(programId)", body: [F.city: String(city.prefix(80))])
    }

    /// Saves the greeting on the Contact (used in letters and emails).
    public func setContactGreeting(contactId: String, greeting: String) async throws {
        guard try await fieldNames(of: "Contact").contains(F.greeting) else { throw AppError("The contact field \(F.greeting) is missing — create it in Settings → Salesforce.") }
        try await call("PATCH", "/sobjects/Contact/\(contactId)", body: [F.greeting: greeting])
    }

    /// Sets the program's two signers (used for every invitation letter of the program).
    public func setProgramLetterSigners(programId: String, userIds: [String]) async throws {
        try await call("PATCH", "/sobjects/Campaign/\(programId)", body: [
            F.letterSigner1: userIds.first.flatMap { $0.isEmpty ? nil : $0 } ?? NSNull(),
            F.letterSigner2: (userIds.count > 1 && !userIds[1].isEmpty) ? userIds[1] : NSNull(),
        ] as [String: Any])
    }

    private static let isoFull: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    private static func date(_ v: Any?) -> Date? {
        (v as? String).flatMap { isoFull.date(from: $0) ?? ISO8601DateFormatter().date(from: $0) }
    }

    /// Letter state per Opportunity (only the fields the org has).
    public func invitationLetters(opportunityIds ids: [String]) async throws -> [String: InvitationLetter.Record] {
        guard !ids.isEmpty else { return [:] }
        let have = try await fieldNames(of: "Opportunity")
        let fields = F.letterFields.filter(have.contains)
        guard !fields.isEmpty else { return [:] }
        let list = ids.map { "'\(Self.esc($0))'" }.joined(separator: ",")
        var out: [String: InvitationLetter.Record] = [:]
        for r in try await query("SELECT Id, \(fields.joined(separator: ", ")) FROM Opportunity WHERE Id IN (\(list))") {
            guard let id = r["Id"] as? String else { continue }
            func s(_ k: String) -> String { r[k] as? String ?? "" }
            var rec = InvitationLetter.Record()
            rec.status = .init(salesforceValue: s(F.letterStatus))
            rec.documentURL = s(F.letterDocument)
            rec.addresseeId = (r[F.letterAddressee] as? String).flatMap { $0.isEmpty ? nil : $0 }
            rec.signingId = s(F.letterSigningId)
            rec.addresseeCheckedAt = Self.date(r[F.letterChecked])
            out[id] = rec
        }
        return out
    }

    /// Contacts linked to the visits with the contact role "Official" — possible addressees, with what is needed to check them.
    public func letterAddressees(opportunityIds ids: [String]) async throws -> [String: [InvitationLetter.Addressee]] {
        guard !ids.isEmpty else { return [:] }
        let contact = try await fieldNames(of: "Contact")
        let greeting = contact.contains(F.greeting) ? ", Contact.\(F.greeting)" : ""
        let list = ids.map { "'\(Self.esc($0))'" }.joined(separator: ",")
        var out: [String: [InvitationLetter.Addressee]] = [:]
        for r in try await query("""
            SELECT OpportunityId, IsPrimary, ContactId, Contact.Name, Contact.FirstName, Contact.LastName, Contact.Salutation, \
            Contact.Title, Contact.Email, Contact.AccountId, Contact.Account.Name, Contact.LastModifiedDate\(greeting) \
            FROM OpportunityContactRole WHERE OpportunityId IN (\(list)) AND Role = '\(Self.esc(F.officialRole))' \
            ORDER BY IsPrimary DESC, Contact.LastName
            """) {
            guard let oid = r["OpportunityId"] as? String, let cid = r["ContactId"] as? String,
                  let c = r["Contact"] as? [String: Any] else { continue }
            func s(_ k: String) -> String { (c[k] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            var a = InvitationLetter.Addressee(id: cid, name: s("Name"))
            a.firstName = s("FirstName"); a.lastName = s("LastName"); a.salutation = s("Salutation")
            a.title = s("Title"); a.email = s("Email"); a.greeting = s(F.greeting)
            a.accountId = c["AccountId"] as? String
            a.accountName = (c["Account"] as? [String: Any])?["Name"] as? String ?? ""
            a.lastModified = Self.date(c["LastModifiedDate"])
            a.isPrimary = r["IsPrimary"] as? Bool ?? false
            if !(out[oid] ?? []).contains(where: { $0.id == cid }) { out[oid, default: []].append(a) }
        }
        return out
    }

    /// Postal address of the host organization (Account billing address, several lines).
    public func postalAddress(accountId: String) async throws -> String {
        let rows = try await query("SELECT BillingStreet, BillingPostalCode, BillingCity, BillingCountry FROM Account WHERE Id = '\(Self.esc(accountId))' LIMIT 1")
        guard let r = rows.first else { return "" }
        func s(_ k: String) -> String { r[k] as? String ?? "" }
        return InvitationLetter.postalAddress(street: s("BillingStreet"), postalCode: s("BillingPostalCode"),
                                              city: s("BillingCity"), country: s("BillingCountry"))
    }

    /// Active users who can sign, with role and sponsoring organization if the org has those fields.
    public func letterSigners() async throws -> [InvitationLetter.Signer] {
        let have = try await fieldNames(of: "User")
        let extra = [F.signatureRole, F.sponsoringOrganization].filter(have.contains)
        let fields = (["Id", "Name", "Email"] + extra).joined(separator: ", ")
        return try await query("SELECT \(fields) FROM User WHERE IsActive = true AND UserType = 'Standard' ORDER BY Name LIMIT 500").map { r in
            InvitationLetter.Signer(id: r["Id"] as? String ?? "", name: r["Name"] as? String ?? "",
                                    email: (r["Email"] as? String ?? "").lowercased(),
                                    role: r[F.signatureRole] as? String ?? "", organization: r[F.sponsoringOrganization] as? String ?? "")
        }
    }

    /// Saves a signer's role and sponsoring organization on the User (needs "Manage Users" for other users).
    public func saveSignerDefaults(userId: String, role: String, organization: String) async throws {
        let have = try await fieldNames(of: "User")
        var f: [String: Any] = [:]
        if have.contains(F.signatureRole) { f[F.signatureRole] = role.isEmpty ? NSNull() : role }
        if have.contains(F.sponsoringOrganization) { f[F.sponsoringOrganization] = organization.isEmpty ? NSNull() : organization }
        guard !f.isEmpty else { throw AppError("The user fields for role and sponsoring organization are missing — create them in Settings → Salesforce.") }
        try await call("PATCH", "/sobjects/User/\(userId)", body: f)
    }

    /// Writes letter fields on the Opportunity. Keys are mapping keys without the group ("letterStatus" …).
    public func updateLetter(opportunityId: String, _ values: [String: Any?]) async throws {
        let have = try await fieldNames(of: "Opportunity")
        var body: [String: Any] = [:]
        for (key, value) in values {
            let field = SFMap["hostVisit.\(key)"]
            guard have.contains(field) else { continue }
            body[field] = value ?? NSNull()
        }
        guard !body.isEmpty else { return }
        try await call("PATCH", "/sobjects/Opportunity/\(opportunityId)", body: body)
    }

    public func setStage(opportunityId: String, stage: String) async throws {
        try await call("PATCH", "/sobjects/Opportunity/\(opportunityId)", body: ["StageName": stage])
    }

    /// Uploads a file and links it to a record (ContentVersion with FirstPublishLocationId). Returns the version id.
    @discardableResult
    public func attachFile(to recordId: String, title: String, fileName: String, data: Data) async throws -> String {
        try await create("ContentVersion", ["Title": title, "PathOnClient": fileName,
                                            "VersionData": data.base64EncodedString(), "FirstPublishLocationId": recordId])
    }
}

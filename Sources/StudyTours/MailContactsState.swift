import Foundation
import StudyToursCore

/// Wrap-up: "Contacts from emails" — find people in the tour's mails who are missing in the database, or exist
/// but are not on any host visit, and add / relate them after the user reviewed each row.
extension AppState {

    /// Scans the mailbox (headers only) with the user's search or the automatic one, then checks every address
    /// against the database. Nothing is written.
    func scanMailContacts() {
        run("Scanning emails for contacts…") {
            guard self.googleConnected else { throw AppError("Connect Google first — the scan reads the Gmail mailbox.") }
            guard self.salesforce.isConnected else { throw AppError("Connect Salesforce first.") }
            let tour = self.tour
            guard !tour.campaignId.isEmpty else { throw AppError("Select the tour's program first.") }
            let visits = try await self.salesforce.mailScanVisits(programId: tour.campaignId)
            let custom = self.mailContactsQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let query = custom.isEmpty ? MailContacts.query(tour: tour, visits: visits) : custom

            if self.myMailAddress.isEmpty { self.myMailAddress = (try? await self.google.myAddress()) ?? "" }
            let messages = try await self.google.listMessageHeaders(query: query, max: 500)

            // the team: own mailbox (and its domain), calendar guests, tour team, database users
            var skip = Set(self.settings.google.calendarGuests.map { $0.lowercased() })
            skip.formUnion(tour.team.map { $0.email.lowercased() })
            skip.formUnion(self.users.map { $0.email.lowercased() })
            var skipDomains: Set<String> = []
            if !self.myMailAddress.isEmpty {
                skip.insert(self.myMailAddress)
                let own = MailContacts.domain(of: self.myMailAddress)
                if !EmailRules.freemailDomains.contains(own) { skipDomains.insert(own) }
            }
            let sightings = MailContacts.collect(messages, excludeAddresses: skip, excludeDomains: skipDomains)
            let people = try await self.salesforce.people(emails: sightings.map(\.address))
            let leadIds = people.values.flatMap { $0 }.filter { $0.kind == .lead }.map(\.id)
            let skipLeads = leadIds.isEmpty ? [] : try await self.salesforce.participantOrConvertedLeadIds(leadIds)
            self.mailContacts = MailContacts.classify(sightings, people: people, visits: visits,
                                                      ignored: self.allIgnoredMailAddresses, skipLeadIds: skipLeads, query: query,
                                                      scannedMails: messages.count)
            self.mailContactsTourId = tour.id
            let read = try await self.readContactDetailsWithAI(tour: tour)
            let r = self.mailContacts!
            self.flash("\(messages.count) mails scanned: \(r.newPeople.count) not in the database\(read > 0 ? " (\(read) read by \(self.ai.name))" : ""), \(r.unlinked.count) not on a host visit")
        }
    }

    /// The scan of the selected tour (a scan of another tour is not shown).
    var currentMailContacts: MailContacts.Result? {
        mailContactsTourId == tour.id ? mailContacts : nil
    }

    /// The AI reads first name, last name, organization and job title from each person's latest signature
    /// (one Gmail read per person who wrote; numbers masked if configured). Returns how many were read.
    func readContactDetailsWithAI(tour: Tour) async throws -> Int {
        guard ai.isConfigured, var people = mailContacts?.newPeople, !people.isEmpty else { return 0 }
        busy = "Reading names and organizations with \(ai.name)…"
        var excerpts: [String: String] = [:]
        for c in people.prefix(80) {
            guard let id = c.sentMessageId, let m = try? await google.message(id) else { continue }
            let e = MailContacts.signatureExcerpt(m.body)
            excerpts[c.address] = settings.gemini.redactNumbers ? Assistant.redact(e) : e
        }
        var read = 0
        for start in stride(from: 0, to: min(people.count, 80), by: 20) {
            let chunk = Array(people[start..<min(start + 20, people.count)])
            let p = MailContacts.extractionPrompt(chunk, excerpts: excerpts, tour: tour)
            guard let answer = try? await ai.generate(system: p.system, prompt: p.prompt, json: true) else { continue }
            read += MailContacts.apply(answer, to: &people)
        }
        mailContacts?.newPeople = people
        return read
    }

    /// Adds one reviewed person as Lead (converted to a Contact in Salesforce by hand).
    func addMailContact(_ address: String) {
        guard let c = mailContacts?.newPeople.first(where: { $0.address == address }) else { return }
        run("Adding \(c.firstName) \(c.lastName) as lead…") {
            let allowed = try await self.salesforce.creatableFields(of: "Lead")
            self.flash(try await self.createMailLead(c, allowed: allowed))
        }
    }

    /// Adds every selected row of "not in the database". Before writing, all addresses are checked again in one
    /// query and rows that exist by now are removed; each insert re-checks its own address. One failure does not
    /// stop the others.
    func addSelectedMailContacts() {
        let rows = mailContacts?.newPeople.filter(\.selected) ?? []
        guard !rows.isEmpty else { return }
        run("Adding \(rows.count) leads…") {
            let existing = try await self.salesforce.people(emails: rows.map(\.address))
            for a in existing.keys { self.removeMailContactRow(a) }
            let todo = rows.filter { existing[$0.address] == nil }
            let allowed = try await self.salesforce.creatableFields(of: "Lead")
            var ok = 0, skipped = rows.count - todo.count, failed: [String] = []
            for c in todo {
                do { _ = try await self.createMailLead(c, allowed: allowed); ok += 1 }
                catch let e as AlreadyInDatabase { _ = e; skipped += 1 }
                catch { failed.append("\(c.address): \(error.localizedDescription)") }
            }
            let note = "\(ok) leads added — convert them in Salesforce" + (skipped > 0 ? "; \(skipped) already in the database (removed from the list)" : "")
            if failed.isEmpty { self.flash(note) }
            else { self.lastError = note + ". \(failed.count) failed: " + failed.prefix(3).joined(separator: " | ") }
        }
    }

    struct AlreadyInDatabase: LocalizedError {
        let name: String, kind: String
        var errorDescription: String? { "\(name) already exists as \(kind) — nothing created." }
    }

    /// Creates the Lead (not added to the program — program members are the attendees) and removes the row.
    /// Re-checks the address (contacts, leads incl. converted, users) right before writing.
    private func createMailLead(_ c: MailContacts.Candidate, allowed: Set<String>) async throws -> String {
        guard !c.lastName.trimmingCharacters(in: .whitespaces).isEmpty else { throw AppError("Enter the last name of \(c.address) first.") }
        guard !c.organization.trimmingCharacters(in: .whitespaces).isEmpty else { throw AppError("Enter the company of \(c.address) first.") }
        if let existing = try await salesforce.people(emails: [c.address])[c.address]?.first {
            removeMailContactRow(c.address)
            throw AlreadyInDatabase(name: existing.name, kind: existing.kind.displayName)
        }
        let tourName = tour.campaignName.isEmpty ? tour.name : tour.campaignName
        let fields = MailContacts.leadFields(c, tourName: tourName,
                                             leadSource: (SFMap["member.leadSource"], SFMap["member.leadSourceValue"]),
                                             allowed: allowed)
        _ = try await salesforce.create("Lead", fields)
        senderCache[c.address] = nil
        removeMailContactRow(c.address)
        return "\(c.firstName) \(c.lastName) added as lead"
    }

    /// Relates an existing Contact to the chosen host visit.
    func linkMailContact(_ address: String) {
        guard let c = mailContacts?.unlinked.first(where: { $0.address == address }), let contact = c.existing else { return }
        guard let v = c.visitId.flatMap({ id in mailContacts?.visits.first { $0.id == id } }) else {
            lastError = "Choose the host visit for \(contact.name) first."
            return
        }
        if contact.kind == .lead {
            run("Converting \(contact.name) and relating to \(v.label)…") {
                let contactId = try await self.convertMailLead(contact.id, visit: v)
                try await self.salesforce.addContactRole(opportunityId: v.id, contactId: contactId)
                self.senderCache[address] = nil
                self.markLinked(contactId, visitId: v.id, address: address)
                self.flash("\(contact.name) converted to a contact of \(v.label) and related to the visit")
            }
            return
        }
        run("Relating \(contact.name) to \(v.label)…") {
            try await self.salesforce.addContactRole(opportunityId: v.id, contactId: contact.id)
            self.markLinked(contact.id, visitId: v.id, address: address)
            self.flash("\(contact.name) related to \(v.label)")
        }
    }

    /// Converts a lead from the mails into a Contact at the host visit's organization (no opportunity). The lead's
    /// greeting is filled if empty and carried over to the Contact by the lead field mapping. An existing Contact
    /// with the address is converted into instead of creating one. In an org whose leads have no greeting field the
    /// Contact is created first and deleted again if the conversion fails. Returns the Contact id.
    private func convertMailLead(_ leadId: String, visit v: MailContacts.Visit) async throws -> String {
        let lead = try await salesforce.lead(leadId)
        if lead["IsConverted"] as? Bool == true {
            if let c = lead["ConvertedContactId"] as? String { return c }
            throw AppError("The lead was already converted.")
        }
        func text(_ k: String) -> String { (lead[k] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let email = text("Email").lowercased()
        let domain = MailContacts.domain(of: email)
        let isPrivate = EmailRules.freemailDomains.contains(domain)

        // the organization: the host visit's, else one with the mail domain or the lead's company, else a new one
        var accountId = v.accountId
        if accountId == nil, !isPrivate, !domain.isEmpty {
            accountId = try await salesforce.findAccounts(name: "", domain: domain).first?.id
        }
        let company = text("Company")
        if accountId == nil, !company.isEmpty {
            accountId = try await salesforce.findAccounts(name: company, domain: nil)
                .first { $0.name.caseInsensitiveCompare(company) == .orderedSame }?.id
        }
        if accountId == nil {
            var fields: [String: Any] = ["Name": company.isEmpty ? (isPrivate ? text("LastName") : domain) : company]
            if !isPrivate, !domain.isEmpty { fields["Website"] = domain }
            accountId = try await salesforce.create("Account", fields)
        }

        // the contact: an existing one with this address; else the conversion creates it — with the lead's greeting
        // (mapped to the Contact's), or, in an org whose leads have no greeting field, the app creates it first
        var contactId = email.isEmpty ? nil
            : try await salesforce.people(emails: [email])[email]?.first { $0.kind == .contact }?.id
        var created = false
        let leadGreeting = SFMap["member.greeting"]
        let leadHasGreeting = try await salesforce.fieldNames(of: "Lead").contains(leadGreeting)
        if contactId == nil, leadHasGreeting {
            let current = (try await salesforce.query("SELECT \(leadGreeting) FROM Lead WHERE Id = '\(SalesforceClient.esc(leadId))'")
                .first?[leadGreeting] as? String ?? "").trimmingCharacters(in: .whitespaces)
            if current.isEmpty {
                try await salesforce.update("Lead", leadId, [leadGreeting: String(Assistant.defaultGreeting(suggested: nil, firstName: text("FirstName")).prefix(100))])
            }
        } else if contactId == nil {
            let first = text("FirstName")
            var fields: [String: Any] = ["FirstName": first, "LastName": text("LastName").isEmpty ? email : text("LastName"),
                                         "Email": email, "AccountId": accountId!]
            if !text("Title").isEmpty { fields["Title"] = text("Title") }
            if try await salesforce.fieldNames(of: "Contact").contains(SFMap["contact.greeting"]) {
                fields[SFMap["contact.greeting"]] = String(Assistant.defaultGreeting(suggested: nil, firstName: first).prefix(100))
            }
            contactId = try await salesforce.create("Contact", fields)
            created = true
        }
        var contactAccount = accountId!
        if let c = contactId, !created {
            contactAccount = try await salesforce.query("SELECT AccountId FROM Contact WHERE Id = '\(SalesforceClient.esc(c))'")
                .first?["AccountId"] as? String ?? accountId!
        }

        let result: SalesforceSOAP.ConvertResult
        do { result = try await salesforce.convertLead(leadId, accountId: contactAccount, contactId: contactId) }
        catch {
            if created { try? await salesforce.delete("Contact", contactId!) }
            throw error
        }
        guard result.success else {
            if created { try? await salesforce.delete("Contact", contactId!) }
            throw AppError("The lead could not be converted: " + (result.errors.first ?? "unknown error"))
        }
        guard let converted = result.contactId ?? contactId else { throw AppError("The conversion returned no contact.") }
        return converted
    }

    /// All ignored addresses: this Mac's list plus the ones dismissed per tour by earlier versions.
    var allIgnoredMailAddresses: Set<String> {
        Set((ignoredMailAddresses + tour.ignoredContactEmails).map { $0.lowercased() })
    }

    /// Never propose this address again (in any tour). Stored locally on this Mac.
    func ignoreMailContact(_ address: String) {
        let a = address.lowercased()
        if !ignoredMailAddresses.contains(a) { ignoredMailAddresses.append(a) }
        removeMailContactRow(a)
    }

    /// Proposes an ignored address again (from the next scan).
    func unignoreMailContact(_ address: String) {
        let a = address.lowercased()
        ignoredMailAddresses.removeAll { $0 == a }
        if tour.ignoredContactEmails.contains(a) {
            var t = tour
            t.ignoredContactEmails.removeAll { $0 == a }
            tour = t
        }
    }

    /// Shows all ignored addresses again (after the next scan).
    func resetIgnoredMailContacts() {
        ignoredMailAddresses = []
        if !tour.ignoredContactEmails.isEmpty {
            var t = tour
            t.ignoredContactEmails = []
            tour = t
        }
    }

    /// Ticks or unticks the given rows of "not in the database"; ticking skips rows without last name or company.
    func setMailContactsSelected(_ on: Bool, addresses: [String]) {
        guard var rows = mailContacts?.newPeople else { return }
        let set = Set(addresses)
        for i in rows.indices where set.contains(rows[i].address) {
            rows[i].selected = on && !rows[i].lastName.trimmingCharacters(in: .whitespaces).isEmpty
                && !rows[i].organization.trimmingCharacters(in: .whitespaces).isEmpty
        }
        mailContacts?.newPeople = rows
    }

    private func markLinked(_ contactId: String, visitId: String, address: String) {
        if let i = mailContacts?.visits.firstIndex(where: { $0.id == visitId }) { mailContacts?.visits[i].contactIds.insert(contactId) }
        removeMailContactRow(address)
    }

    private func removeMailContactRow(_ address: String) {
        mailContacts?.newPeople.removeAll { $0.address == address }
        mailContacts?.unlinked.removeAll { $0.address == address }
    }
}

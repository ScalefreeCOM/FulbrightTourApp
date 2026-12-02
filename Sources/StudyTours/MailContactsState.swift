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
            self.mailContacts = MailContacts.classify(sightings, people: people, visits: visits,
                                                      ignored: Set(tour.ignoredContactEmails), query: query,
                                                      scannedMails: messages.count)
            self.mailContactsTourId = tour.id
            let r = self.mailContacts!
            self.flash("\(messages.count) mails scanned: \(r.newPeople.count) not in the database, \(r.unlinked.count) not on a host visit")
        }
    }

    /// The scan of the selected tour (a scan of another tour is not shown).
    var currentMailContacts: MailContacts.Result? {
        mailContactsTourId == tour.id ? mailContacts : nil
    }

    /// Adds one reviewed person as Contact (and relates them to the chosen host visit).
    func addMailContact(_ address: String) {
        guard let c = mailContacts?.newPeople.first(where: { $0.address == address }) else { return }
        run("Adding \(c.firstName) \(c.lastName)…") {
            let what = try await self.createMailContact(c)
            self.flash(what)
        }
    }

    /// Adds every selected row of "not in the database"; one failure does not stop the others.
    func addSelectedMailContacts() {
        let rows = mailContacts?.newPeople.filter(\.selected) ?? []
        guard !rows.isEmpty else { return }
        run("Adding \(rows.count) contacts…") {
            var ok = 0, failed: [String] = []
            for c in rows {
                do { _ = try await self.createMailContact(c); ok += 1 }
                catch { failed.append("\(c.address): \(error.localizedDescription)") }
            }
            if failed.isEmpty { self.flash("\(ok) contacts added") }
            else { self.lastError = "\(ok) added, \(failed.count) failed: " + failed.prefix(3).joined(separator: " | ") }
        }
    }

    /// Creates the Contact (organization: the host visit's, else one with the mail domain, else a new one),
    /// relates it to the chosen visit, and removes the row. Re-checks for duplicates right before writing.
    private func createMailContact(_ c: MailContacts.Candidate) async throws -> String {
        let first = c.firstName.trimmingCharacters(in: .whitespaces), last = c.lastName.trimmingCharacters(in: .whitespaces)
        guard !last.isEmpty else { throw AppError("Enter the last name of \(c.address) first.") }
        let visit = c.visitId.flatMap { id in mailContacts?.visits.first { $0.id == id } }

        if let existing = try await salesforce.findPeople(email: c.address).first {
            guard existing.kind == .contact, let v = visit else {
                removeMailContactRow(c.address)
                throw AppError("\(existing.name) already exists as \(existing.kind.displayName) — nothing created.")
            }
            try await salesforce.addContactRole(opportunityId: v.id, contactId: existing.id)
            markLinked(existing.id, visitId: v.id, address: c.address)
            return "\(existing.name) already existed — related to \(v.label)"
        }

        var accountId = visit?.accountId
        if accountId == nil, !c.isPrivateAddress {
            accountId = try await salesforce.findAccounts(name: "", domain: c.domain).first?.id
        }
        let org = c.organization.trimmingCharacters(in: .whitespaces)
        if accountId == nil, !org.isEmpty {
            accountId = try await salesforce.findAccounts(name: org, domain: nil)
                .first { $0.name.caseInsensitiveCompare(org) == .orderedSame }?.id
        }
        if accountId == nil {
            var fields: [String: Any] = ["Name": org.isEmpty ? (c.isPrivateAddress ? "\(first) \(last)".trimmingCharacters(in: .whitespaces) : c.domain) : org]
            if !c.isPrivateAddress { fields["Website"] = c.domain }
            accountId = try await salesforce.create("Account", fields)
        }
        var contact: [String: Any] = ["FirstName": first, "LastName": last, "Email": c.address, "AccountId": accountId!]
        let title = c.title.trimmingCharacters(in: .whitespaces)
        if !title.isEmpty { contact["Title"] = String(title.prefix(128)) }
        if try await salesforce.fieldNames(of: "Contact").contains(SFMap["contact.greeting"]) {
            contact[SFMap["contact.greeting"]] = String(Assistant.defaultGreeting(suggested: nil, firstName: first).prefix(100))
        }
        let id = try await salesforce.create("Contact", contact)
        senderCache[c.address] = nil
        if let v = visit {
            try await salesforce.addContactRole(opportunityId: v.id, contactId: id)
            markLinked(id, visitId: v.id, address: c.address)
            return "\(first) \(last) added and related to \(v.label)"
        }
        removeMailContactRow(c.address)
        return "\(first) \(last) added"
    }

    /// Relates an existing Contact to the chosen host visit.
    func linkMailContact(_ address: String) {
        guard let c = mailContacts?.unlinked.first(where: { $0.address == address }), let contact = c.existing else { return }
        guard let v = c.visitId.flatMap({ id in mailContacts?.visits.first { $0.id == id } }) else {
            lastError = "Choose the host visit for \(contact.name) first."
            return
        }
        run("Relating \(contact.name) to \(v.label)…") {
            try await self.salesforce.addContactRole(opportunityId: v.id, contactId: contact.id)
            self.markLinked(contact.id, visitId: v.id, address: address)
            self.flash("\(contact.name) related to \(v.label)")
        }
    }

    /// Hides an address for this tour (also in later scans).
    func ignoreMailContact(_ address: String) {
        var t = tour
        if !t.ignoredContactEmails.contains(address) { t.ignoredContactEmails.append(address) }
        tour = t
        removeMailContactRow(address)
    }

    /// Shows all dismissed addresses again (after the next scan).
    func resetIgnoredMailContacts() {
        var t = tour
        t.ignoredContactEmails = []
        tour = t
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

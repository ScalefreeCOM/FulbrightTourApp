import SwiftUI
import StudyToursCore

/// Invitation letters of the selected tour (in memory; the state itself is stored on the Opportunities).
struct LetterState {
    /// Program the data below belongs to.
    var loadedFor = ""
    /// When the officials' contact data was last read.
    var contactsLoadedAt: Date?
    var records: [String: InvitationLetter.Record] = [:]
    /// Contacts with the contact role "Official" per Opportunity.
    var addressees: [String: [InvitationLetter.Addressee]] = [:]
    /// Addressee picked on the card (Contact Id), per Opportunity.
    var chosenAddressee: [String: String] = [:]
    /// Users who can sign.
    var users: [InvitationLetter.Signer] = []
    /// The program's two signers (User Ids on the Campaign; empty = not chosen yet). Same for every letter of the program.
    var programSignerIds: [String] = []
    /// Background on the topic for the AI (Campaign); false = the org lacks the field.
    var topicDetails = ""
    var topicDetailsAvailable = true
    /// The program's guiding topic (Campaign); every letter is written around it.
    var topic = ""
    /// Role / organization typed on the card for the program's signers (not saved on the user record), per User Id.
    var signerEdits: [String: InvitationLetter.Signer] = [:]
    /// AI answer per Contact Id.
    var aiChecks: [String: InvitationLetter.AICheck] = [:]
    /// Greeting typed or suggested on the card and why it was suggested, per Contact Id (not saved yet).
    var greetingEdits: [String: String] = [:]
    var greetingReasons: [String: String] = [:]
    /// Last PandaDoc status per Opportunity.
    var pandaStatus: [String: String] = [:]
    /// Open review comments per Opportunity (shown before accepting).
    var openComments: [String: [String]] = [:]
    /// Web research used for the letter created in this session, per Opportunity.
    var research: [String: InvitationLetter.Research] = [:]
    /// Fact check of the letter's Doc, per Opportunity (this session).
    var factChecks: [String: InvitationLetter.FactCheck] = [:]
    /// Google's approval by the signers, per Opportunity (loaded with the comments and before accepting).
    var approvals: [String: InvitationLetter.Approval] = [:]
    /// Why "Accept" stopped (not approved by both), per Opportunity.
    var acceptWarning: [String: String] = [:]
    /// Team notes for the AI when adapting the text, per Opportunity.
    var notes: [String: String] = [:]
    /// Letter fields missing on Opportunity (state cannot be saved until created).
    var missingFields: [String] = []

    func record(_ id: String) -> InvitationLetter.Record { records[id] ?? .init() }

    func addressee(for visitId: String) -> InvitationLetter.Addressee? {
        let vips = addressees[visitId] ?? []
        if let c = chosenAddressee[visitId], let a = vips.first(where: { $0.id == c }) { return a }
        return InvitationLetter.proposedAddressee(vips, saved: records[visitId]?.addresseeId)
    }

    /// The addressee was confirmed for exactly the person currently picked.
    func addresseeConfirmed(_ visitId: String) -> Bool {
        let r = record(visitId)
        guard r.addresseeCheckedAt != nil, let saved = r.addresseeId, let a = addressee(for: visitId) else { return false }
        return saved.prefix(15) == a.id.prefix(15)
    }
}

extension AppState {

    var letterTemplateId: String { settings.letters.effectiveTemplateId }

    /// The program's signers are saved on the program (otherwise the defaults are only proposed).
    var programSignersSaved: Bool { letters.programSignerIds.filter { !$0.isEmpty }.count == 2 }

    /// Signers of all letters of the program: the two on the program, else the defaults (Settings, config file).
    /// Role and organization typed on the card replace the user record's values.
    var letterSigners: [InvitationLetter.Signer] {
        let saved = letters.programSignerIds.compactMap { id in letters.users.first { $0.id.prefix(15) == id.prefix(15) } }
        let base = saved.count == 2 ? saved
            : InvitationLetter.defaultSigners(users: letters.users, preferredIds: settings.letters.defaultSignerIds,
                                              names: AppConfig.current.invitationLetterSigners)
        return base.map { letters.signerEdits[$0.id] ?? $0 }
    }

    /// Picks a signer of the program and saves both on the program (Campaign).
    func setProgramSigner(index: Int, userId: String) {
        var ids = letterSigners.map(\.id)
        while ids.count <= index { ids.append("") }
        ids[index] = userId
        saveProgramSigners(ids)
    }

    /// Saves the proposed signers on the program.
    func saveProgramSigners(_ ids: [String]? = nil) {
        let ids = ids ?? letterSigners.map(\.id)
        let cid = tour.campaignId
        run("Saving the program's signers…") {
            try await self.salesforce.setProgramLetterSigners(programId: cid, userIds: ids)
            self.letters.programSignerIds = ids
        }
    }

    /// Saves the program's guiding topic and its background on the program (Campaign).
    func saveProgramTopic(_ topic: String, details: String) {
        let cid = tour.campaignId
        let t = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        run("Saving the program's topic…") {
            try await self.salesforce.setProgramTopic(programId: cid, topic: t)
            self.letters.topic = t
            let d = details.trimmingCharacters(in: .whitespacesAndNewlines)
            if self.letters.topicDetailsAvailable, d != self.letters.topicDetails {
                try await self.salesforce.setProgramTopicDetails(programId: cid, details: d)
                self.letters.topicDetails = d
            }
        }
    }

    func editLetterSigner(index: Int, role: String? = nil, organization: String? = nil) {
        let s = letterSigners
        guard index < s.count else { return }
        var e = s[index]
        if let role { e.role = role }
        if let organization { e.organization = organization }
        letters.signerEdits[e.id] = e
    }

    // MARK: Loading

    func loadLetters(force: Bool = false) {
        guard salesforceConnected, !tour.campaignId.isEmpty else { return }
        if !force && letters.loadedFor == tour.campaignId {
            // back on this screen: show what was changed meanwhile
            Task { try? await refreshLetterContacts(unlessWithin: 5) }
            return
        }
        let cid = tour.campaignId
        letterReads += 1
        let read = letterReads
        run("Loading invitation letters…") {
            if force || self.hostVisits.isEmpty { self.hostVisits = try await self.salesforce.hostVisits(programId: cid) }
            let ids = self.hostVisits.map(\.id)
            var l = LetterState()
            l.loadedFor = cid
            l.missingFields = (try? await self.salesforce.missingLetterFields()) ?? []
            l.records = try await self.salesforce.invitationLetters(opportunityIds: ids)
            l.addressees = try await self.salesforce.letterAddressees(opportunityIds: ids)
            l.users = try await self.salesforce.letterSigners()
            l.programSignerIds = (try? await self.salesforce.programLetterSigners(programId: cid)) ?? []
            if let d = try? await self.salesforce.programTopicDetails(programId: cid) { l.topicDetails = d } else { l.topicDetailsAvailable = false }
            l.topic = (try? await self.salesforce.programTopic(programId: cid)) ?? ""
            // keep what was picked/typed on the cards
            l.chosenAddressee = self.letters.chosenAddressee; l.signerEdits = self.letters.signerEdits
            l.greetingEdits = self.letters.greetingEdits; l.greetingReasons = self.letters.greetingReasons
            l.research = self.letters.research
            l.aiChecks = self.letters.aiChecks; l.notes = self.letters.notes; l.pandaStatus = self.letters.pandaStatus
            for id in InvitationLetter.changedOfficials(old: self.letters.addressees, new: l.addressees) { l.aiChecks[id] = nil }
            self.letters = l
            self.letters.contactsLoadedAt = Date()
            if read != self.letterReads { try await self.refreshLetterContacts() }    // changed while this was loading
            if force { self.flash("Invitation letters and contacts reloaded") }
            // letters out for signature: ask PandaDoc whether they are signed
            if self.pandaDoc.isConfigured {
                for v in self.hostVisits where l.records[v.id]?.status == .sentForSignature {
                    try? await self.checkSignature(v)
                }
            }
        }
    }

    /// Reads the officials, their contact data and the letters' state again, without touching what is typed on the cards.
    /// `unlessWithin`: skipped if read that recently (used when the app comes back to the front).
    func refreshLetterContacts(unlessWithin seconds: TimeInterval = 0) async throws {
        let cid = tour.campaignId
        guard salesforceConnected, !cid.isEmpty, letters.loadedFor == cid else { return }
        if seconds > 0, let t = letters.contactsLoadedAt, Date().timeIntervalSince(t) < seconds { return }
        letterReads += 1
        let read = letterReads
        let ids = hostVisits.map(\.id)
        let people = try await salesforce.letterAddressees(opportunityIds: ids)
        let records = try await salesforce.invitationLetters(opportunityIds: ids)
        // another program or a newer read meanwhile
        guard letters.loadedFor == cid, tour.campaignId == cid, read == letterReads else { return }
        letters.contactsLoadedAt = Date()
        for id in InvitationLetter.changedOfficials(old: letters.addressees, new: people) { letters.aiChecks[id] = nil }
        letters.addressees = people
        letters.records = records
    }

    private func reloadLetter(_ visitId: String) async throws {
        if let r = try await salesforce.invitationLetters(opportunityIds: [visitId])[visitId] { letters.records[visitId] = r }
    }

    /// Title of the letter and its PDFs: for the addressee saved on the visit, not one only picked on the card.
    private func letterName(_ visit: HostVisit) -> String {
        InvitationLetter.documentName(for: InvitationLetter.proposedAddressee(letters.addressees[visit.id] ?? [], saved: letters.records[visit.id]?.addresseeId),
                                      organization: visit.organization.isEmpty ? visit.name : visit.organization)
    }

    // MARK: 1 Addressee check

    /// Searches the web through the AI: does the addressee still hold the office?
    func aiCheckAddressee(_ visit: HostVisit) {
        guard let a = letters.addressee(for: visit.id) else { return }
        run("Searching the web for \(a.name) with \(ai.name)…") {
            guard self.ai.isConfigured else { throw AppError("No AI key — add one in Settings → AI assistant.") }
            let r = try await self.ai.webSearch(InvitationLetter.checkQuestion(a, organization: visit.organization))
            guard let c = InvitationLetter.parseCheck(r) else { throw AppError("\(self.ai.name) gave no usable answer — check the person yourself.") }
            self.letters.aiChecks[a.id] = c
        }
    }

    /// Proposes a formal greeting (AI, else form of address and name). Nothing is saved until “Save on contact”.
    func suggestGreeting(_ visit: HostVisit) {
        guard let a = letters.addressee(for: visit.id) else { return }
        guard ai.isConfigured else {
            letters.greetingEdits[a.id] = InvitationLetter.formalGreeting(for: a)
            letters.greetingReasons[a.id] = "From the form of address and name on the contact (no AI key is set up)."
            return
        }
        run("Suggesting a greeting with \(ai.name)…") {
            let p = InvitationLetter.greetingPrompt(a, organization: visit.organization, sample: self.settings.letters.effectiveSampleText)
            let text = try await self.ai.generate(system: p.system, prompt: p.prompt, json: true, temperature: 0)
            if let s = InvitationLetter.parseGreeting(text, for: a) {
                self.letters.greetingEdits[a.id] = s.greeting
                self.letters.greetingReasons[a.id] = s.explanation ?? ""
            } else {
                self.letters.greetingEdits[a.id] = InvitationLetter.formalGreeting(for: a)
                self.letters.greetingReasons[a.id] = "\(self.ai.name) gave no usable greeting; this one uses the form of address and name on the contact."
            }
        }
    }

    /// Saves the greeting on the Contact.
    func saveGreeting(contactId: String, _ greeting: String) {
        let g = greeting.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !g.isEmpty else { return }
        run("Saving the greeting…") {
            guard g.count <= InvitationLetter.greetingLimit else { throw AppError("The greeting is too long (at most \(InvitationLetter.greetingLimit) characters).") }
            try await self.salesforce.setContactGreeting(contactId: contactId, greeting: g)
            for (visit, list) in self.letters.addressees {
                self.letters.addressees[visit] = list.map { a in var a = a; if a.id == contactId { a.greeting = g }; return a }
            }
            self.letters.greetingEdits[contactId] = nil; self.letters.greetingReasons[contactId] = nil
            self.flash("Greeting saved on the contact")
        }
    }

    var letterCityProblem: InvitationLetter.CityProblem? {
        InvitationLetter.cityProblem(city: tour.city, programName: tour.campaignName.isEmpty ? tour.name : tour.campaignName)
    }

    var letterDateProblem: InvitationLetter.DateProblem? {
        InvitationLetter.dateProblem(start: tour.startDate, end: tour.endDate, visits: hostVisits.filter { !$0.isDeclined }.compactMap(\.visitStart))
    }

    /// Saves the program's dates (they are named in the letters).
    func saveProgramDates(start: Date, end: Date) {
        let cid = tour.campaignId
        run("Saving the program's dates…") {
            guard end >= start else { throw AppError("The program cannot end before it starts.") }
            let t = self.tour
            guard !cid.isEmpty, t.campaignId == cid else { return }
            try await self.salesforce.saveProgramBasics(cid, name: t.name, start: start, end: end, city: t.city)
            await self.refreshProgram()
            self.flash("Dates saved on the program")
        }
    }

    /// Saves the program's city (it is named in the letters).
    func saveProgramCity(_ city: String) {
        let cid = tour.campaignId, c = city.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { return }
        run("Saving the program's city…") {
            try await self.salesforce.setProgramCity(programId: cid, city: c)
            if self.tour.campaignId == cid { self.tour.city = c }
            self.flash("City saved on the program")
        }
    }

    /// The user confirmed that the picked official currently holds the office → saved on the Opportunity.
    func confirmAddressee(_ visit: HostVisit) {
        guard let a = letters.addressee(for: visit.id) else { return }
        run("Saving the addressee…") {
            try await self.salesforce.updateLetter(opportunityId: visit.id, [
                "letterAddressee": a.id, "letterAddresseeChecked": ISO8601DateFormatter().string(from: Date()),
            ])
            try await self.reloadLetter(visit.id)
            self.flash("\(a.name) confirmed as addressee")
        }
    }

    // MARK: 2 Create the Google Doc

    func createLetter(_ visit: HostVisit) {
        run("Creating the invitation letter for \(visit.organization)…") {
            try await self.makeLetter(visit)
            let made = self.toast
            do {
                let c = try await self.factCheck(visit)
                self.flash("\(made ?? "Letter created"). Fact check: \(c.summary)")
            } catch { self.lastError = "The letter was created, but the fact check failed: \(error.localizedDescription) Use “Check facts” on the card." }
        }
    }

    /// Checks the Doc as it is now, e.g. after it was edited.
    func checkLetterFacts(_ visit: HostVisit) {
        run("Checking the facts in the letter…") { self.flash("Fact check: \(try await self.factCheck(visit).summary)") }
    }

    @discardableResult
    private func factCheck(_ visit: HostVisit) async throws -> InvitationLetter.FactCheck {
        guard let doc = letters.record(visit.id).documentId else { throw AppError("There is no letter for this visit yet.") }
        guard let addressee = letters.addressee(for: visit.id) else { throw AppError("No official is linked to this visit.") }
        letters.factChecks[visit.id] = nil
        busy = "Checking the facts in the letter…"
        let letter = InvitationLetter.plainText(try await google.document(doc))
        var address = ""
        if let acc = visit.accountId, !acc.isEmpty { address = (try? await salesforce.postalAddress(accountId: acc)) ?? "" }
        let ctx = InvitationLetter.Context(tourName: tour.name, city: tour.city, tourStart: tour.startDate, tourEnd: tour.endDate,
                                           visit: visit, addressee: addressee, address: address, signers: letterSigners, body: "",
                                           topic: letters.topic, topicDetails: letters.topicDetails, contact: settings.letters.effectiveContact)
        let dates = InvitationLetter.dateClaims(in: letter, start: tour.startDate, end: tour.endDate, visit: visit.visitStart)
        var result = InvitationLetter.FactCheck(claims: dates, incomplete: "Only the dates were checked: no AI key is set up.")
        if ai.isConfigured {
            do {
                let r = try await ai.webSearch(InvitationLetter.factCheckQuestion(letter: letter, values: InvitationLetter.values(ctx)))
                if let found = InvitationLetter.parseFactCheck(r, letter: letter) {
                    result = .init(claims: dates + found.claims, sources: found.sources)
                } else { result.incomplete = "Only the dates were checked: \(ai.name) gave no usable answer." }
            } catch { result.incomplete = "Only the dates were checked: \(error.localizedDescription)" }
        }
        if let p = letterDateProblem { result = .init(claims: [.init(text: "", verdict: p.isBlocking ? .wrong : .unclear, note: p.message)] + result.claims, sources: result.sources, incomplete: result.incomplete) }
        letters.factChecks[visit.id] = result
        return result
    }

    private func makeLetter(_ visit: HostVisit) async throws {
        guard letters.missingFields.isEmpty else {
            throw AppError("Create the invitation-letter fields first (Settings → Salesforce → missing fields).")
        }
        guard letters.addresseeConfirmed(visit.id), let addressee = letters.addressee(for: visit.id) else {
            throw AppError("Confirm the addressee first — it must be the person currently in office.")
        }
        if let p = letterCityProblem, p.isBlocking { throw AppError(p.message) }
        if let p = letterDateProblem, p.isBlocking { throw AppError(p.message) }
        guard !addressee.greeting.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw AppError("\(addressee.name) has no greeting — enter or suggest one on the card and save it on the contact.")
        }
        let template = letterTemplateId
        guard !template.isEmpty else { throw AppError("No letter template chosen — choose the Google Doc in Settings → Templates.") }
        guard !tour.driveFolderId.isEmpty else { throw AppError("Create the tour folder in Drive first (Setup phase).") }
        let signers = letterSigners
        guard signers.count == 2, signers[0].id != signers[1].id else { throw AppError("Choose the program's two signers (different people).") }
        if !programSignersSaved {
            try await salesforce.setProgramLetterSigners(programId: tour.campaignId, userIds: signers.map(\.id))
            letters.programSignerIds = signers.map(\.id)
        }

        let sample = settings.letters.effectiveSampleText
        if !sample.isEmpty, settings.letters.adaptWithAI, letters.topic.isEmpty {
            throw AppError("Enter the program's topic first — every letter is written around it.")
        }
        let templateText = InvitationLetter.plainText(try await google.document(template))
        if !sample.isEmpty && !templateText.contains("{{body}}") {
            throw AppError("The template has no {{body}} placeholder — add it where the letter text goes (or clear the sample text in Settings).")
        }
        var address = ""
        if let acc = visit.accountId, !acc.isEmpty { address = try await salesforce.postalAddress(accountId: acc) }
        var ctx = InvitationLetter.Context(tourName: tour.name, city: tour.city, tourStart: tour.startDate, tourEnd: tour.endDate,
                                           visit: visit, addressee: addressee, address: address, signers: signers, body: sample,
                                           topic: letters.topic, topicDetails: letters.topicDetails, contact: settings.letters.effectiveContact)
        var research: InvitationLetter.Research?, warnings: [String] = []
        if !sample.isEmpty, settings.letters.adaptWithAI, ai.isConfigured {
            busy = "Researching \(visit.organization) and the topic on the web…"
            do {
                let q = InvitationLetter.researchQuestion(addressee, organization: visit.organization, topic: ctx.topic, topicDetails: ctx.topicDetails, sample: sample)
                if let found = InvitationLetter.parseResearch(try await ai.webSearch(q)) {
                    if !found.quotes.isEmpty { busy = "Checking the quotes on their web pages…" }
                    research = await InvitationLetter.verify(found)
                } else { warnings.append("The web research found nothing usable") }
            } catch { warnings.append("Without web research (\(error.localizedDescription))") }
            busy = "Adapting the letter text with \(ai.name)…"
            let p = InvitationLetter.bodyPrompt(sample: sample, values: InvitationLetter.values(ctx), topicDetails: ctx.topicDetails,
                                                notes: letters.notes[visit.id] ?? "", research: research)
            if let text = try? await ai.generate(system: p.system, prompt: p.prompt, json: true, temperature: 0.3),
               let body = InvitationLetter.parseBody(text) {
                ctx.body = body
            } else {
                warnings.append("\(ai.name) could not adapt the text — the sample text is used; adjust it in Google Docs")
            }
        }
        busy = "Creating the Google Doc…"
        let folder = try await google.subfolder(named: settings.letters.effectiveFolderName, in: tour.driveFolderId)
        let name = letterName(visit)
        let doc = try await google.copyFile(template, name: name, parent: folder)
        try await google.updateDocument(doc, requests: InvitationLetter.fillRequests(values: InvitationLetter.values(ctx), documentText: templateText))
        let filled = try await google.document(doc)
        try await google.updateDocument(doc, requests: InvitationLetter.hideTagRequests(filled))
        try await salesforce.updateLetter(opportunityId: visit.id, [
            "letterStatus": InvitationLetter.Status.draft.salesforceValue, "letterDocument": DriveStructure.docURL(doc),
            "letterSigningId": nil,
        ])
        try await reloadLetter(visit.id)
        let open = InvitationLetter.unfilledPlaceholders(in: InvitationLetter.plainText(filled))
        let contactWarning = sample.isEmpty ? "" : InvitationLetter.contactWarning(body: ctx.body, sample: sample, contact: ctx.contact, signers: signers)
        letters.research[visit.id] = research
        if let research {
            for q in InvitationLetter.usedQuotes(in: ctx.body, research) {
                do { try await google.addComment(doc, InvitationLetter.quoteComment(q)) } catch { warnings.append("The source of the quote could not be added as a comment") }
            }
        }
        if !sample.isEmpty, !InvitationLetter.unconfirmedQuotes(in: ctx.body, research, allowed: [sample, ctx.topic, ctx.topicDetails, letters.notes[visit.id] ?? ""]).isEmpty {
            warnings.insert("The text has a quote without a confirmed source — remove or check it", at: 0)
        }
        if !contactWarning.isEmpty { warnings.insert(contactWarning, at: 0) }
        if !open.isEmpty { warnings.insert("Not filled: \(open.joined(separator: ", "))", at: 0) }
        flash(warnings.isEmpty ? "Letter created — review it in Google Docs" : "Letter created. \(warnings.joined(separator: ". "))")
        if let u = URL(string: DriveStructure.docURL(doc)) { Platform.open(u) }
    }

    // MARK: 3 Review and accept

    private func setLetterStatus(_ visit: HostVisit, _ s: InvitationLetter.Status, extra: [String: Any?] = [:]) async throws {
        var v = extra
        v["letterStatus"] = s.salesforceValue
        try await salesforce.updateLetter(opportunityId: visit.id, v)
        try await reloadLetter(visit.id)
    }

    /// Shares the Doc with both signers (Google emails them the link), then marks the letter "in review".
    func requestLetterReview(_ visit: HostVisit) {
        run("Sharing the letter with the signers…") {
            guard let doc = self.letters.record(visit.id).documentId else { throw AppError("The letter's Google Doc is not linked on the visit.") }
            let signers = self.letterSigners
            guard signers.count == 2, signers.allSatisfy({ !$0.email.isEmpty }) else { throw AppError("Choose two signers with an email address first.") }
            let canApprove = (try? await self.google.canRequestApproval(doc)) ?? false
            let message = InvitationLetter.reviewMessage(organization: visit.organization, tourName: self.tour.name, approval: canApprove)
            var sent: [String] = [], owners: [String] = []
            for s in signers {
                do {
                    if try await self.google.shareForReview(doc, email: s.email, message: message) { sent.append(s.name) } else { owners.append(s.name) }
                } catch {
                    let before = sent.isEmpty ? "" : " \(sent.joined(separator: " and ")) already got the email."
                    throw AppError("The letter could not be shared with \(s.name) (\(s.email)): \(error.localizedDescription)\(before) The letter is still a draft.")
                }
            }
            var approval = "Google does not offer approvals for this Doc, so ask for a yes by comment"
            if canApprove {
                do {
                    try await self.google.requestApproval(doc, emails: signers.map(\.email), message: message)
                    approval = "Approval requested from both"
                } catch { approval = "The approval could not be requested: \(error.localizedDescription)" }
            }
            self.letters.acceptWarning[visit.id] = nil
            self.letters.approvals[visit.id] = try? await self.google.approval(doc)
            try await self.setLetterStatus(visit, .inReview)
            self.flash("In review. \(approval)" + (sent.isEmpty ? "" : " — Google emailed the Doc to \(sent.joined(separator: " and "))")
                       + (owners.isEmpty ? "" : ". \(owners.joined(separator: " and ")) owns the Doc, so no email was sent there"))
        }
    }

    /// Loads the open comments of the letter (shown before accepting).
    func loadLetterComments(_ visit: HostVisit) {
        guard let doc = letters.record(visit.id).documentId else { return }
        run("Checking the review…") {
            self.letters.openComments[visit.id] = try await self.google.openComments(doc)
            self.letters.approvals[visit.id] = try await self.google.approval(doc)
        }
    }

    /// Stops with a warning if the signers were asked to approve and have not both done so.
    func acceptLetter(_ visit: HostVisit, anyway: Bool = false) {
        run("Accepting the letter…") {
            if !anyway, let doc = self.letters.record(visit.id).documentId {
                do {
                    let a = try await self.google.approval(doc)
                    self.letters.approvals[visit.id] = a
                    if let a, !a.isApproved { self.letters.acceptWarning[visit.id] = "Not approved by both signers yet."; return }
                } catch {
                    self.letters.acceptWarning[visit.id] = "The approval could not be checked: \(error.localizedDescription)"; return
                }
            }
            self.letters.acceptWarning[visit.id] = nil
            try await self.setLetterStatus(visit, .accepted)
            self.flash("Letter accepted — ready to send for signature")
        }
    }

    /// Back to draft (e.g. after a change was requested, or a signing was declined in PandaDoc).
    func reopenLetter(_ visit: HostVisit) {
        run("Reopening the letter…") {
            try await self.setLetterStatus(visit, .draft, extra: ["letterSigningId": nil])
            self.letters.acceptWarning[visit.id] = nil; self.letters.approvals[visit.id] = nil
            if let doc = self.letters.record(visit.id).documentId { try? await self.google.cancelApproval(doc) }
            self.letters.pandaStatus[visit.id] = nil
        }
    }

    // MARK: 4 PandaDoc

    func sendLetterForSignature(_ visit: HostVisit) {
        run("Sending the letter to PandaDoc…") {
            let rec = self.letters.record(visit.id)
            guard rec.status == .accepted else { throw AppError("Accept the letter first.") }
            guard let doc = rec.documentId else { throw AppError("The letter's Google Doc is not linked on the visit.") }
            let signers = self.letterSigners
            guard signers.count == 2, signers.allSatisfy({ !$0.email.isEmpty }) else { throw AppError("Both signers need an email address.") }
            let text = InvitationLetter.plainText(try await self.google.document(doc))
            let missing = InvitationLetter.missingSignatureTags(in: text)
            if !missing.isEmpty {
                throw AppError("The signature field for \(missing.joined(separator: " and ")) was removed from the Doc. Put \(missing.map { "{{signature\($0.last!)}}" }.joined(separator: " / ")) back where the signature goes and create the letter again, or add the tag \(InvitationLetter.signatureTag(0)) by hand.")
            }
            let open = InvitationLetter.unfilledPlaceholders(in: text)
            if !open.isEmpty { throw AppError("The letter still has placeholders: \(open.joined(separator: ", ")) — fill them in the Doc first.") }
            // an earlier attempt uploaded the PDF but failed before sending: send that document
            var id = rec.signingId
            if !id.isEmpty, let s = try? await self.pandaDoc.status(id), ["document.uploaded", "document.draft"].contains(s) {
            } else {
                let pdf = try await self.google.export(doc, mimeType: "application/pdf")
                let name = self.letterName(visit)
                id = try await self.pandaDoc.createDocument(pdf: pdf, fileName: "\(name).pdf",
                                                            data: InvitationLetter.pandaDocCreateData(name: name, signers: signers, opportunityId: visit.id))
                // save the id right away, so a failure while sending can be retried without a second upload
                try await self.salesforce.updateLetter(opportunityId: visit.id, ["letterSigningId": id])
            }
            self.busy = "Waiting for PandaDoc to process the PDF…"
            try await self.pandaDoc.waitUntilDraft(id)
            try await self.pandaDoc.send(id, subject: "Please sign: invitation letter \(visit.organization)",
                                         message: "Please sign the invitation letter to \(visit.organization) for \(self.tour.name). \(signers[1].name) signs after \(signers[0].name).")
            try await self.setLetterStatus(visit, .sentForSignature)
            self.letters.pandaStatus[visit.id] = "document.sent"
            self.flash("Sent to \(signers.map(\.name).joined(separator: " and ")) for signature")
        }
    }

    func refreshSignature(_ visit: HostVisit) {
        run("Checking the signature status…") { try await self.checkSignature(visit) }
    }

    /// Asks PandaDoc for the status; when signed: signed PDF next to the Doc in Drive and on the Opportunity.
    private func checkSignature(_ visit: HostVisit) async throws {
        let rec = letters.record(visit.id)
        guard rec.status == .sentForSignature, !rec.signingId.isEmpty else { return }
        let s = try await pandaDoc.status(rec.signingId)
        letters.pandaStatus[visit.id] = s
        guard InvitationLetter.status(fromPandaDoc: s) == .signed else { return }
        let pdf = try await pandaDoc.download(rec.signingId)
        let name = letterName(visit)
        let file = InvitationLetter.signedFileName(documentName: name)
        var folder: String? = nil
        if let doc = rec.documentId { folder = try? await google.parentFolder(of: doc) }
        if folder == nil, !tour.driveFolderId.isEmpty {
            folder = try await google.subfolder(named: settings.letters.effectiveFolderName, in: tour.driveFolderId)
        }
        _ = try await google.upload(name: file, data: pdf, mimeType: "application/pdf", parent: folder)
        try await salesforce.attachFile(to: visit.id, title: name, fileName: file, data: pdf)
        try await setLetterStatus(visit, .signed)
        hostVisits = (try? await salesforce.hostVisits(programId: tour.campaignId)) ?? hostVisits
        flash("Signed letter for \(visit.organization) saved in Drive and on the visit")
    }

    /// After the signed letter went out: the visit's stage becomes "letter sent".
    func markLetterSent(_ visit: HostVisit) {
        run("Updating the stage…") {
            try await self.salesforce.setStage(opportunityId: visit.id, stage: SFMap["hostVisit.stageLetterSent"])
            self.hostVisits = try await self.salesforce.hostVisits(programId: self.tour.campaignId)
        }
    }

    // MARK: Signers

    /// Saves role and sponsoring organization on the user record (used as default for all letters).
    func saveSignerDefaults(_ s: InvitationLetter.Signer) {
        run("Saving \(s.name)'s role…") {
            try await self.salesforce.saveSignerDefaults(userId: s.id, role: s.role, organization: s.organization)
            if let i = self.letters.users.firstIndex(where: { $0.id == s.id }) { self.letters.users[i] = s }
            self.letters.signerEdits[s.id] = nil
            self.flash("Saved on \(s.name)'s user record")
        }
    }
}

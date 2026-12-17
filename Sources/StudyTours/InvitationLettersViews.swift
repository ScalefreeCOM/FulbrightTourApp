import SwiftUI
import StudyToursCore

/// Host outreach: one invitation letter per host visit — check the addressee, create the Doc, review, sign via PandaDoc.
struct InvitationLettersCard: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let visits = state.hostVisits.filter { !$0.isDeclined }
        Card(title: "Invitation letters") {
            HStack(alignment: .top) {
                Text("For each visit: check the official who receives the letter (currently in office?), create the letter from the template in the tour folder → “\(state.settings.letters.effectiveFolderName)”, review it in Google Docs, accept it, and send it via PandaDoc to the two signers. The signed PDF is saved next to the Doc and attached to the visit.")
                    .font(.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Reload") { state.loadLetters(force: true) }
                    .disabled(!state.salesforceConnected || state.tour.campaignId.isEmpty)
            }
            if state.letterTemplateId.isEmpty {
                setupHint("No letter template chosen yet.")
            }
            if !state.pandaDoc.isConfigured {
                setupHint("No PandaDoc API key yet — needed to send letters for signature.")
            }
            if !state.letters.missingFields.isEmpty {
                HStack {
                    Label("Missing on the host visit: \(state.letters.missingFields.joined(separator: ", "))", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(Theme.warnOnDark)
                    Spacer()
                    CreateFieldsButton(prominent: false)
                }
            }
            if !state.tour.campaignId.isEmpty && !state.letters.users.isEmpty {
                ProgramSignersView()
                Divider()
            }
            if visits.isEmpty {
                Text(state.tour.campaignId.isEmpty ? "Select the program first." : "No host visits yet.").foregroundStyle(Theme.textSecondary)
            }
            ForEach(visits) { v in
                InvitationLetterRow(visit: v)
                if v.id != visits.last?.id { Divider() }
            }
        }
        .task(id: "\(state.tour.campaignId)|\(state.hostVisits.count)") {
            if state.salesforceConnected && !state.hostVisits.isEmpty { state.loadLetters() }
        }
        // back from Salesforce in the browser: show what was changed there
        .onReceive(NotificationCenter.default.publisher(for: Platform.didBecomeActive)) { _ in
            Task { try? await state.refreshLetterContacts(unlessWithin: 5) }
        }
    }

    private func setupHint(_ text: String) -> some View {
        HStack {
            Label(text, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Theme.warnOnDark)
            Button("Settings…") { state.selection = .settings }.font(.caption)
        }
    }
}

struct InvitationLetterRow: View {
    @Environment(AppState.self) private var state
    let visit: HostVisit
    @State private var expanded = false
    @State private var confirmSend = false
    @State private var confirmRecreate = false
    @State private var confirmGreeting = false
    @State private var confirmReview = false

    var body: some View {
        let rec = state.letters.record(visit.id)
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                addresseeSection
                Divider()
                letterSection(rec)
            }
            .padding(.top, 6)
        } label: {
            HStack {
                Text(visit.organization.isEmpty ? visit.name : visit.organization).bold()
                if let s = visit.visitStart { Text(s.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(Theme.textSecondary) }
                Spacer()
                StepDots(current: rec.status)
                Text(rec.status.label).font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 2)
                    .background((rec.status == .signed ? Theme.okFill : rec.status == .none ? Theme.slate : Theme.fbMid).opacity(0.75), in: Capsule())
            }
            .contentShape(Rectangle())
            .onTapGesture { expanded.toggle() }
        }
        .confirmationDialog("Send the letter to \(state.letterSigners.map(\.name).joined(separator: " and ")) for signature?",
                            isPresented: $confirmSend) {
            Button("Send via PandaDoc") { state.sendLetterForSignature(visit) }
        } message: { Text("PandaDoc emails both signers (in this order). The accepted Google Doc is sent as PDF.") }
        .confirmationDialog("Create a new letter? The current Doc stays in the folder but is no longer linked.", isPresented: $confirmRecreate) {
            Button("Create new letter") { state.createLetter(visit) }
        } message: { Text(greetingWarning ?? "") }
        .confirmationDialog("Share the letter with \(state.letterSigners.map(\.name).joined(separator: " and ")) for review?", isPresented: $confirmReview) {
            Button("Share and send email") { state.requestLetterReview(visit) }
        } message: { Text(factWarning + "Google emails the Doc to \(state.letterSigners.map(\.email).joined(separator: " and ")). They can comment and suggest changes, and Google asks them to approve the letter.") }
        .confirmationDialog("Create the letter with this greeting?", isPresented: $confirmGreeting) {
            Button("Create anyway") { state.createLetter(visit) }
        } message: { Text(greetingWarning ?? "") }
    }

    // MARK: 1 Addressee

    @ViewBuilder private var addresseeSection: some View {
        let vips = state.letters.addressees[visit.id] ?? []
        let a = state.letters.addressee(for: visit.id)
        let confirmed = state.letters.addresseeConfirmed(visit.id)
        let concerns = InvitationLetter.concerns(for: a, officialCount: vips.count, visitAccountId: visit.accountId)
        Text("1 · Addressee (official of the visit)").font(.subheadline.bold())
        if vips.count > 1 {
            Picker("Addressee", selection: Binding(get: { a?.id ?? "" }, set: { state.letters.chosenAddressee[visit.id] = $0 })) {
                ForEach(vips) { v in Text(v.title.isEmpty ? v.name : "\(v.name) — \(v.title)").tag(v.id) }
            }
            .frame(maxWidth: 520)
        }
        if let a {
            VStack(alignment: .leading, spacing: 2) {
                Text([a.salutation, a.name].filter { !$0.isEmpty }.joined(separator: " ")).bold()
                Text(a.title.isEmpty ? "No title" : a.title).font(.callout)
                Text([a.accountName, a.email].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(Theme.textSecondary)
                if let m = a.lastModified {
                    Text("Contact last updated \(m.formatted(date: .abbreviated, time: .omitted))").font(.caption).foregroundStyle(Theme.textSecondary)
                }
            }
            .textSelection(.enabled)
            if let u = state.salesforce.recordURL(a.id) { Link("Open contact", destination: u).font(.caption) }
            GreetingEditor(visit: visit, addressee: a)
        }
        ForEach(concerns, id: \.self) { c in
            Label(c.message, systemImage: c.isBlocking ? "xmark.octagon" : "exclamationmark.triangle")
                .font(.caption).foregroundStyle(c.isBlocking ? Theme.alertOnDark : Theme.warnOnDark)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let a, let check = state.letters.aiChecks[a.id] {
            Label("\(state.ai.name): \(check.status) — \(check.explanation)\((check.currentHolder ?? "").isEmpty ? "" : " Current holder: \(check.currentHolder!).")",
                  systemImage: check.isCurrent ? "checkmark.seal" : "questionmark.diamond")
                .font(.caption).foregroundStyle(check.isCurrent ? Theme.textSecondary : Theme.warnOnDark)
                .textSelection(.enabled)        // e.g. the name of the current holder
                .fixedSize(horizontal: false, vertical: true)
            if check.sources.isEmpty {
                Text("No web sources — this is only the AI's own knowledge and may be outdated. Check the person yourself.")
                    .font(.caption).foregroundStyle(Theme.warnOnDark).fixedSize(horizontal: false, vertical: true)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { sourceLinks(check.sources) }
                    VStack(alignment: .leading, spacing: 2) { sourceLinks(check.sources) }
                }
            }
        }
        HStack {
            if confirmed, let d = state.letters.record(visit.id).addresseeCheckedAt {
                Label("Confirmed in office on \(d.formatted(date: .abbreviated, time: .omitted))", systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(Theme.okOnDark)
            }
            Spacer()
            Button("Ask \(state.ai.name)") { state.aiCheckAddressee(visit) }
                .disabled(a == nil || !state.ai.isConfigured)
                .help("Searches the web for whether this person still holds the office and shows the sources. Open them before you confirm.")
            Button(confirmed ? "Confirm again" : "I checked: currently in office") { state.confirmAddressee(visit) }
                .disabled(a == nil || concerns.contains(where: \.isBlocking) || !state.letters.missingFields.isEmpty)
                .help("Saves the addressee and the date of the check on the host visit")
        }
    }

    @ViewBuilder private func sourceLinks(_ links: [ToolLink]) -> some View {
        Text("Sources:").font(.caption.bold())
        ForEach(links.prefix(5), id: \.url) { l in
            if let u = URL(string: l.url) { Link(l.title, destination: u).font(.caption).lineLimit(1) }
        }
    }

    // MARK: 2 Letter

    @ViewBuilder private func letterSection(_ rec: InvitationLetter.Record) -> some View {
        Text("2 · Letter").font(.subheadline.bold())
        if rec.status == .none || rec.status == .draft {
            TextField("Notes for the AI (optional), e.g. “mention the panel on transatlantic research”",
                      text: Binding(get: { state.letters.notes[visit.id] ?? "" }, set: { state.letters.notes[visit.id] = $0 }), axis: .vertical)
                .font(.caption)
        }
        HStack {
            if let doc = rec.documentId, let u = URL(string: DriveStructure.docURL(doc)) { Link("Open in Google Docs", destination: u) }
            if !rec.signingId.isEmpty, rec.status == .sentForSignature, let u = PandaDocClient.appURL(rec.signingId) { Link("Open in PandaDoc", destination: u) }
            Spacer()
            switch rec.status {
            case .none:
                Button("Create letter") { if greetingWarning != nil { confirmGreeting = true } else { state.createLetter(visit) } }.glassButton(prominent: true)
                    .disabled(!canCreate)
            case .draft:
                Button("Create again") { confirmRecreate = true }.disabled(!canCreate)
                checkFactsButton
                Button("Ask team to review…") { confirmReview = true }.glassButton(prominent: true)
                    .disabled(!state.googleConnected || state.letterSigners.count < 2 || state.letterSigners.contains { $0.email.isEmpty })
                    .help("Shares the Google Doc with both signers and asks them to approve it; Google emails them")
            case .inReview:
                Button("Back to draft") { state.reopenLetter(visit) }
                checkFactsButton
                Button("Check review") { state.loadLetterComments(visit) }
                Button("Accept") { state.acceptLetter(visit) }.glassButton(prominent: true)
            case .accepted:
                Button("Back to draft") { state.reopenLetter(visit) }
                Button("Send for signature…") { confirmSend = true }.glassButton(prominent: true)
                    .disabled(!state.pandaDoc.isConfigured || state.letterSigners.count < 2)
            case .sentForSignature:
                Button("Stop and rework") { state.reopenLetter(visit) }
                    .help("Sets the letter back to draft. Void the document in PandaDoc as well.")
                Button("Check signature status") { state.refreshSignature(visit) }.glassButton(prominent: true)
                    .disabled(!state.pandaDoc.isConfigured)
            case .signed:
                Label("Signed — PDF in Drive and on the visit", systemImage: "checkmark.seal.fill").foregroundStyle(Theme.okOnDark)
                if visit.stage == SFMap["hostVisit.stageIdentified"] {
                    Button("Mark as letter sent") { state.markLetterSent(visit) }
                        .help("Sets the visit's stage to “letter sent” once you sent the signed letter to the host")
                }
            }
        }
        if rec.status == .draft || rec.status == .inReview, let r = state.letters.research[visit.id], !r.sources.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text("Web research for this letter (open the links to check what it uses)" + (r.quotes.isEmpty ? ": no confirmed quote found" : ": quotes confirmed on their web pages")
                     + (r.unconfirmed > 0 ? " (\(r.unconfirmed) left out, not found word for word)" : ""))
                    .font(.caption.bold())
                ForEach(r.facts, id: \.self) { f in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("• \(f.text)").font(.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                        if let s = f.url, s.hasPrefix("https://"), let u = URL(string: s) { Link(u.host ?? "Source", destination: u).font(.caption).lineLimit(1) }
                    }
                }
                ForEach(r.quotes, id: \.self) { q in
                    Text("“\(q.text)” — \(q.speaker)").font(.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    if let u = URL(string: q.url ?? "") { Link(u.host ?? "Source", destination: u).font(.caption) }
                }
                HStack(spacing: 10) { sourceLinks(r.sources) }
            }
        }
        if rec.status == .draft || rec.status == .inReview, let c = state.letters.factChecks[visit.id] { factCheckResult(c) }
        if rec.status == .none && !state.letters.addresseeConfirmed(visit.id) {
            Text("Confirm the addressee first.").font(.caption).foregroundStyle(Theme.textSecondary)
        }
        if rec.status == .none || rec.status == .draft {
            if state.letterDateProblem?.isBlocking == true {
                Text("Correct the program's dates first (top of this card).").font(.caption).foregroundStyle(Theme.warnOnDark)
            }
            if state.letterCityProblem?.isBlocking == true {
                Text("Set the program's city first (top of this card).").font(.caption).foregroundStyle(Theme.warnOnDark)
            }
            if let a = state.letters.addressee(for: visit.id), a.greeting.trimmingCharacters(in: .whitespaces).isEmpty {
                Text("Save a greeting on the contact first.").font(.caption).foregroundStyle(Theme.warnOnDark)
            }
        }
        if let s = state.letters.pandaStatus[visit.id], rec.status == .sentForSignature {
            Text("PandaDoc: \(s.replacingOccurrences(of: "document.", with: ""))")
                .font(.caption).foregroundStyle(InvitationLetter.isStopped(pandaDoc: s) ? Theme.alertOnDark : Theme.textSecondary)
        }
        if rec.status == .inReview, let a = state.letters.approvals[visit.id] {
            Label("Approval — \(a.summary)", systemImage: a.isApproved ? "checkmark.seal.fill" : a.status == "DECLINED" ? "xmark.seal" : "hourglass")
                .font(.caption).foregroundStyle(a.isApproved ? Theme.okOnDark : a.status == "DECLINED" ? Theme.alertOnDark : Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if rec.status == .inReview, let w = state.letters.acceptWarning[visit.id] {
            HStack {
                Label(w, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Theme.warnOnDark)
                Button("Accept anyway") { state.acceptLetter(visit, anyway: true) }.font(.caption)
            }
        }
        if rec.status == .inReview, let comments = state.letters.openComments[visit.id] {
            if comments.isEmpty {
                Label("No open comments in the Doc", systemImage: "checkmark.bubble").font(.caption).foregroundStyle(Theme.textSecondary)
            } else {
                Label("\(comments.count) open comment\(comments.count == 1 ? "" : "s") — resolve them before accepting", systemImage: "exclamationmark.bubble")
                    .font(.caption).foregroundStyle(Theme.warnOnDark)
                ForEach(comments.prefix(8), id: \.self) { Text("• \($0)").font(.caption).lineLimit(2) }
            }
        }
        let files = visit.documents.filter { $0.title.localizedCaseInsensitiveContains("invitation letter") || $0.title.hasPrefix("Letter to ") }
        ForEach(files) { f in
            if let u = state.salesforce.recordURL(f.documentId) {
                Link(destination: u) { Label("\(f.title).\(f.fileExtension)", systemImage: "doc.richtext") }.font(.caption)
            }
        }
    }

    private var checkFactsButton: some View {
        Button("Check facts") { state.checkLetterFacts(visit) }
            .disabled(!state.googleConnected)
            .help("Compares the Google Doc with the program's data and checks its statements on the web. Nothing in the Doc is changed.")
    }

    @ViewBuilder private func factCheckResult(_ c: InvitationLetter.FactCheck) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Fact check: \(c.summary)").font(.caption.bold())
            if !c.incomplete.isEmpty { Label(c.incomplete, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Theme.warnOnDark) }
            ForEach(Array(c.claims.enumerated()), id: \.offset) { _, k in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: k.verdict == .wrong ? "xmark.octagon" : k.verdict == .unclear ? "questionmark.circle" : "checkmark.circle")
                        .accessibilityLabel(k.verdict == .wrong ? "Wrong" : k.verdict == .unclear ? "To check" : "Confirmed")
                    Text((k.text.isEmpty ? "" : "“\(k.text)” — ") + k.note).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if let u = URL(string: k.url), !k.url.isEmpty { Link("Source", destination: u) }
                }
                .font(.caption)
                .foregroundStyle(k.verdict == .wrong ? Theme.alertOnDark : k.verdict == .unclear ? Theme.warnOnDark : Theme.textSecondary)
            }
            if !c.sources.isEmpty { HStack(spacing: 10) { sourceLinks(c.sources) } }
            Text("The web check is done by AI and can miss mistakes. Correct the Doc, then check again.").font(.caption).foregroundStyle(Theme.textSecondary)
        }
    }

    private var factWarning: String {
        guard let c = state.letters.factChecks[visit.id] else { return "The facts were not checked in this session. " }
        return c.count(.wrong) > 0 ? "The last fact check found \(c.count(.wrong)) mistake\(c.count(.wrong) == 1 ? "" : "s"). " : ""
    }

    /// The greeting on the contact is unsuitable: ask before creating the letter.
    private var greetingWarning: String? {
        guard let a = state.letters.addressee(for: visit.id), let p = InvitationLetter.greetingProblem(a.greeting, for: a) else { return nil }
        return InvitationLetter.Concern.greeting(p, a.greeting).message
    }

    private var canCreate: Bool {
        state.letterCityProblem?.isBlocking != true && state.letterDateProblem?.isBlocking != true
            && !(state.letters.addressee(for: visit.id)?.greeting.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
            && state.letters.addresseeConfirmed(visit.id) && !state.letterTemplateId.isEmpty && state.googleConnected
            && !state.tour.driveFolderId.isEmpty && state.letterSigners.count == 2 && state.letters.missingFields.isEmpty
            && (!state.letters.topic.isEmpty || !state.settings.letters.adaptWithAI)
    }
}

/// The contact's greeting: edit it, let the AI suggest a formal one, save it on the Contact.
struct GreetingEditor: View {
    @Environment(AppState.self) private var state
    let visit: HostVisit
    let addressee: InvitationLetter.Addressee

    var body: some View {
        let edit = state.letters.greetingEdits[addressee.id]
        let changed = edit.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.map { !$0.isEmpty && $0 != addressee.greeting } ?? false
        HStack(spacing: 8) {
            Text("Greeting").font(.caption.bold())
            TextField("e.g. Dear Ambassador Doe:", text: Binding(get: { edit ?? addressee.greeting }, set: {
                state.letters.greetingEdits[addressee.id] = $0; state.letters.greetingReasons[addressee.id] = nil
            }))
            .frame(maxWidth: 340)
            Button("Suggest") { state.suggestGreeting(visit) }
                .help("Suggests a formal greeting from the person's position and form of address. Nothing is saved yet.")
            if changed, let edit {
                Button("Save on contact") { state.saveGreeting(contactId: addressee.id, edit) }.glassButton(prominent: true)
                Button("Undo") { state.letters.greetingEdits[addressee.id] = nil; state.letters.greetingReasons[addressee.id] = nil }
            }
        }
        if changed {
            let why = state.letters.greetingReasons[addressee.id] ?? ""
            Text([why, "Not saved yet — the letter uses the greeting on the contact."].filter { !$0.isEmpty }.joined(separator: " "))
                .font(.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Shown when the program's dates cannot be right; proposes the days of the host visits.
struct ProgramDatesCheck: View {
    @Environment(AppState.self) private var state
    @State private var start = Date()
    @State private var end = Date()

    var body: some View {
        if let p = state.letterDateProblem {
            Label(p.message, systemImage: p.isBlocking ? "xmark.octagon" : "exclamationmark.triangle")
                .font(.caption).foregroundStyle(p.isBlocking ? Theme.alertOnDark : Theme.warnOnDark)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("Dates of this program").font(.subheadline.bold())
                DatePicker("Start", selection: $start, displayedComponents: .date).fixedSize()
                DatePicker("End", selection: $end, displayedComponents: .date).fixedSize()
                Button("Save") { state.saveProgramDates(start: start, end: end) }
                    .disabled(end < start)
                    .help("Saves the start and end date on the program in the database")
            }
            .onAppear { propose(p) }
            .onChange(of: p) { _, new in propose(new) }
            Divider()
        }
    }

    private func propose(_ p: InvitationLetter.DateProblem) {
        start = p.suggestion?.start ?? state.tour.startDate
        end = p.suggestion?.end ?? state.tour.endDate
    }
}

/// Shown when the program's city is missing or does not match its name.
struct ProgramCityCheck: View {
    @Environment(AppState.self) private var state
    @State private var city = ""

    var body: some View {
        if let p = state.letterCityProblem {
            Label(p.message, systemImage: p.isBlocking ? "xmark.octagon" : "exclamationmark.triangle")
                .font(.caption).foregroundStyle(p.isBlocking ? Theme.alertOnDark : Theme.warnOnDark)
            HStack {
                Text("City of this program").font(.subheadline.bold())
                TextField("e.g. Berlin", text: $city).frame(maxWidth: 260)
                Button("Save") { state.saveProgramCity(city) }
                    .disabled(city.trimmingCharacters(in: .whitespaces).isEmpty || city == state.tour.city)
            }
            .onAppear { city = p.suggestion }
            .onChange(of: state.tour.campaignId) { city = state.letterCityProblem?.suggestion ?? "" }
            Divider()
        }
    }
}

/// The program's two signers — the same for every invitation letter of the program (saved on the program).
struct ProgramSignersView: View {
    @Environment(AppState.self) private var state
    @State private var topic = ""
    @State private var details = ""

    private var topicChanged: Bool {
        topic.trimmingCharacters(in: .whitespacesAndNewlines) != state.letters.topic
            || details.trimmingCharacters(in: .whitespacesAndNewlines) != state.letters.topicDetails
    }

    var body: some View {
        let signers = state.letterSigners
        ProgramDatesCheck()
        ProgramCityCheck()
        HStack {
            Text("Topic of this program").font(.subheadline.bold())
            TextField("e.g. European Sovereignty", text: $topic)
                .onSubmit { state.saveProgramTopic(topic, details: details) }
            if topicChanged {
                Button("Save") { state.saveProgramTopic(topic, details: details) }
                    .disabled(state.letters.missingFields.contains { $0.hasPrefix("Campaign.") })
            }
        }
        .onAppear { topic = state.letters.topic; details = state.letters.topicDetails }
        .onChange(of: state.letters.topicDetails) { _, d in details = d }
        .onChange(of: state.letters.loadedFor) { topic = state.letters.topic; details = state.letters.topicDetails }
        .onChange(of: state.letters.topic) { _, t in topic = t }
        Text(state.letters.topic.isEmpty
             ? "Needed before creating letters: the AI connects each host, the group and this topic."
             : "Every letter connects the host, the group and this topic.")
            .font(.caption).foregroundStyle(state.letters.topic.isEmpty ? .orange : .secondary)
        Text("Additional information on the topic").font(.subheadline.bold())
        if state.letters.topicDetailsAvailable {
            TextEditor(text: $details)
                .font(.callout).frame(height: 110).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
            Text("For the AI only: questions, focus, background. It picks what fits each host; the text is not copied into the letters.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
        } else {
            Text("The database field for this is missing: create it in Settings → Salesforce.").font(.caption).foregroundStyle(Theme.warnOnDark)
        }
        Divider()
        HStack {
            Text("Signers of all letters of this program").font(.subheadline.bold())
            Spacer()
            if !state.programSignersSaved && signers.count == 2 {
                Text("Proposed — not saved on the program yet").font(.caption).foregroundStyle(Theme.warnOnDark)
                Button("Save for this program") { state.saveProgramSigners() }
                    .disabled(!state.letters.missingFields.filter { $0.hasPrefix("Campaign.") }.isEmpty)
            }
        }
        ForEach(0..<2, id: \.self) { i in
            let s = i < signers.count ? signers[i] : nil
            HStack {
                Picker("Signer \(i + 1)", selection: Binding(get: { s?.id ?? "" }, set: { state.setProgramSigner(index: i, userId: $0) })) {
                    Text("Choose…").tag("")
                    ForEach(state.letters.users) { u in Text(u.name).tag(u.id) }
                }
                .frame(width: 260)
                TextField("Role", text: Binding(get: { s?.role ?? "" }, set: { state.editLetterSigner(index: i, role: $0) }))
                    .disabled(s == nil)
                TextField("Sponsoring organization", text: Binding(get: { s?.organization ?? "" },
                                                                  set: { state.editLetterSigner(index: i, organization: $0) }))
                    .disabled(s == nil)
                if let s, let saved = state.letters.users.first(where: { $0.id == s.id }), saved.role != s.role || saved.organization != s.organization {
                    Button("Save on user") { state.saveSignerDefaults(s) }
                        .help("Saves role and organization on \(s.name)'s user record in the database")
                }
            }
        }
        Text("Role and sponsoring organization come from the user record. Changes here apply to the letters created now; “Save on user” keeps them.")
            .font(.caption).foregroundStyle(Theme.textSecondary)
    }
}

/// Five dots: draft → in review → accepted → sent for signature → signed.
struct StepDots: View {
    let current: InvitationLetter.Status
    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(InvitationLetter.Status.steps.enumerated()), id: \.offset) { i, s in
                Circle().fill(i <= current.stepIndex ? Color.green : Color.gray.opacity(0.35)).frame(width: 7)
                    .help(s.label)
            }
        }
    }
}

/// Settings → Templates: the letter template, the sample text, the folder name and the default signers.
struct InvitationLetterSettingsView: View {
    @Environment(AppState.self) private var state
    @State private var choosing = false

    private var letterUsers: [InvitationLetter.Signer] {
        state.letters.users.isEmpty ? state.users.map { InvitationLetter.Signer(id: $0.id, name: $0.name, email: $0.email) } : state.letters.users
    }

    var body: some View {
        @Bindable var state = state
        let l = state.settings.letters
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "envelope.open")
                Text("Invitation letter template").bold()
                Spacer()
                if !state.letterTemplateId.isEmpty, let u = URL(string: DriveStructure.docURL(state.letterTemplateId)) { Link("Open", destination: u) }
                Button(state.letterTemplateId.isEmpty ? "Choose…" : "Change…") { choosing = true }.disabled(!state.googleConnected)
            }
            Text(!l.templateId.isEmpty ? l.templateName
                 : !AppConfig.current.invitationLetterTemplateId.isEmpty ? "From the config file" : "Not chosen — needed for “Create letter” (host outreach)")
                .font(.caption).foregroundStyle(state.letterTemplateId.isEmpty ? Theme.warnOnDark : Theme.textSecondary)
            Text("A Google Doc with placeholders: {{date}}, {{recipient_name}}, {{recipient_title}}, {{greeting}}, {{organization}}, {{address}}, {{visit_date}}, {{visit_time}}, {{tour}}, {{city}}, {{topic}}, {{dates}}, {{contact}}, {{body}}, {{signer1_name}}, {{signer1_role}}, {{signer1_organization}} (same for signer2) and {{signature1}} / {{signature2}} where the signatures go (added at the end if missing).")
                .font(.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Text("Sample text (goes where the template has {{body}}; adapted per visit and to the program's topic by the AI)").font(.caption.bold())
            if l.sampleText.isEmpty && !AppConfig.current.invitationLetterSampleText.isEmpty {
                Text("Empty here — the sample text from the config file is used.").font(.caption).foregroundStyle(Theme.textSecondary)
            }
            TextEditor(text: $state.settings.letters.sampleText)
                .font(.callout).frame(height: 110).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
            Toggle("Let the AI adapt the sample text to each visit", isOn: $state.settings.letters.adaptWithAI)
            Text("Contact person for scheduling").font(.caption.bold())
            HStack {
                TextField(AppConfig.current.invitationLetterContact.isEmpty ? "e.g. Ms. Jane Doe (jane.doe@example.com)"
                          : "From config: \(AppConfig.current.invitationLetterContact)", text: $state.settings.letters.contact)
                Menu("Choose user") {
                    ForEach(letterUsers) { u in
                        Button(u.name) { state.settings.letters.contact = u.email.isEmpty ? u.name : "\(u.name) (\(u.email))" }
                    }
                }
                .fixedSize().disabled(letterUsers.isEmpty)
            }
            Text("Named in new letters exactly as written here, so add “Mr.” or “Ms.” if you want it. Empty: the person in the sample text stays. The signers are never used as the contact.")
                .font(.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            TextField("Sub-folder in the tour folder", text: $state.settings.letters.folderName)
            HStack {
                ForEach(0..<2, id: \.self) { i in
                    Picker("Default signer \(i + 1)", selection: Binding(
                        get: { i < l.defaultSignerIds.count ? l.defaultSignerIds[i] : "" },
                        set: { v in
                            var ids = state.settings.letters.defaultSignerIds
                            while ids.count <= i { ids.append("") }
                            ids[i] = v
                            state.settings.letters.defaultSignerIds = ids
                        })) {
                        Text(i < AppConfig.current.invitationLetterSigners.count ? "From config: \(AppConfig.current.invitationLetterSigners[i])" : "None").tag("")
                        ForEach(letterUsers) {
                            Text($0.name).tag($0.id)
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $choosing) {
            DriveFilePicker(kind: .report, heading: "Choose the invitation letter template",
                            explanation: "Recently used Google Docs of your Google account, newest first. The template is saved in this Mac's settings.",
                            actionTitle: "Use as template", currentId: state.letterTemplateId) { f in
                state.settings.letters.templateId = f.id
                state.settings.letters.templateName = f.name
                state.flash("Letter template: \(f.name)")
            }
        }
    }
}

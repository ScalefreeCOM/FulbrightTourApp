import SwiftUI
import StudyToursCore

/// Wrap-up: people from the tour's emails who are missing in the database (or not on any host visit).
/// Every row is reviewed by the user; nothing is written before "Add" / "Relate".
struct MailContactsCard: View {
    @Environment(AppState.self) private var state
    @State private var showPrivate = false

    var body: some View {
        @Bindable var state = state
        let result = state.currentMailContacts
        Card(title: "Contacts from emails") {
            Text("Scans the mailbox for mails about this tour (host organizations' domains, the city and the program name, from ten months before until three months after the tour — only sender, recipients and subject are read) and lists the people who are not in the database yet. The AI reads name, organization and job title from their signatures. New people are added as leads — convert them in Salesforce (to a contact of the host organization, with the contact role on the host visit). Do this before creating the thank-you campaign so they get the letter.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            HStack {
                TextField("Gmail search — empty: automatic", text: $state.mailContactsQuery)
                    .textFieldStyle(.roundedBorder).font(.caption)
                    .help("Leave empty for the automatic search, or enter a Gmail search, e.g. label:luxembourg-2027")
                Button(result == nil ? "Scan emails" : "Scan again") { state.scanMailContacts() }
                    .buttonStyle(.borderedProminent).tint(Theme.fbBlue)
                    .disabled(!state.googleConnected || !state.salesforceConnected || state.tour.campaignId.isEmpty || state.busy != nil)
            }
            if !state.googleConnected || !state.salesforceConnected {
                Text("Needs Google (mailbox) and Salesforce connected.").font(.caption).foregroundStyle(Theme.warnOnDark)
            }
            if let r = result {
                Text("\(r.scannedMails) mails scanned\(r.scannedMails >= 500 ? " (the newest 500 — narrow the search to see older ones)" : "") · search: \(r.query)")
                    .font(.caption2).foregroundStyle(Theme.textSecondary).textSelection(.enabled).lineLimit(3)
                if !r.visitsWithoutContacts.isEmpty {
                    Label("Host visits without contacts: " + r.visitsWithoutContacts.map(\.label).joined(separator: ", "),
                          systemImage: "person.crop.circle.badge.questionmark")
                        .font(.caption).foregroundStyle(Theme.warnOnDark)
                }
                newPeopleSection(r)
                Divider()
                unlinkedSection(r)
                IgnoredAddressesView()
            }
        }
    }

    // MARK: Not in the database

    @ViewBuilder private func newPeopleSection(_ r: MailContacts.Result) -> some View {
        let privateCount = r.newPeople.filter(\.isPrivateAddress).count
        let rows = r.newPeople.filter { showPrivate || !$0.isPrivateAddress }
        HStack {
            Text("Not in the database — add as leads (\(r.newPeople.count))").bold()
            Spacer()
            if privateCount > 0 {
                Toggle("Private addresses (\(privateCount))", isOn: $showPrivate).toggleStyle(.checkbox).font(.caption)
                    .help("Addresses at gmail.com, gmx.de, … — usually members or private contacts")
            }
            let selected = rows.filter(\.selected).count
            Button("Check all") { state.setMailContactsSelected(true, addresses: rows.map(\.address)) }
                .disabled(rows.isEmpty).font(.caption)
                .help("Ticks every row shown that has a last name and a company")
            Button("Uncheck all") { state.setMailContactsSelected(false, addresses: rows.map(\.address)) }
                .disabled(selected == 0).font(.caption)
            Button("Add selected (\(selected))") { state.addSelectedMailContacts() }
                .disabled(selected == 0 || state.busy != nil)
                .help("Creates a lead for every ticked row")
        }
        if rows.isEmpty {
            Text("Everyone in the tour's mails is in the database.").font(.caption).foregroundStyle(Theme.textSecondary)
        }
        ForEach(rows) { c in
            NewPersonRow(candidate: binding(c.address), visits: r.visits)
        }
    }

    // MARK: Existing contacts without a host visit

    @ViewBuilder private func unlinkedSection(_ r: MailContacts.Result) -> some View {
        Text("In the database, not on any host visit (\(r.unlinked.count))").bold()
        Text("Contacts from the mails who are not a contact role on any of this tour's host visits, and leads that are no program participants (e.g. added above). Relate them where they belong — a lead is converted into a contact of the host organization first. Host visits without contacts are listed first.")
            .font(.caption).foregroundStyle(Theme.textSecondary)
        if r.unlinked.isEmpty {
            Text("Nothing to relate.").font(.caption).foregroundStyle(Theme.textSecondary)
        }
        ForEach(r.unlinked) { c in
            UnlinkedContactRow(candidate: binding(c.address), visits: r.visits)
        }
    }

    /// Edits go straight into the scan result, so they survive switching phases.
    private func binding(_ address: String) -> Binding<MailContacts.Candidate> {
        let fallback = state.mailContacts?.newPeople.first { $0.address == address }
            ?? state.mailContacts?.unlinked.first { $0.address == address }
            ?? MailContacts.Candidate(address: address, displayName: "", mails: 0, lastDate: Date(), lastSubject: "")
        return Binding(
            get: {
                state.mailContacts?.newPeople.first { $0.address == address }
                    ?? state.mailContacts?.unlinked.first { $0.address == address } ?? fallback
            },
            set: { new in
                if let i = state.mailContacts?.newPeople.firstIndex(where: { $0.address == address }) { state.mailContacts?.newPeople[i] = new }
                else if let i = state.mailContacts?.unlinked.firstIndex(where: { $0.address == address }) { state.mailContacts?.unlinked[i] = new }
            })
    }
}

/// Picker of the tour's host visits: those without contacts first, declined ones last.
struct VisitPicker: View {
    @Binding var candidate: MailContacts.Candidate
    let visits: [MailContacts.Visit]

    var body: some View {
        let sorted = visits.sorted { a, b in
            if a.declined != b.declined { return !a.declined }
            if a.hasContacts != b.hasContacts { return !a.hasContacts }
            return a.label.localizedCaseInsensitiveCompare(b.label) == .orderedAscending
        }
        Picker("Host visit", selection: Binding(get: { candidate.visitId ?? "" }, set: { id in
            candidate.visitId = id.isEmpty ? nil : id
            candidate.reason = ""
            candidate.selected = true
        })) {
            Text("No host visit").tag("")
            Divider()
            ForEach(sorted) { v in
                Text(v.label + (v.declined ? " (declined)" : v.hasContacts ? "" : " — no contacts yet")).tag(v.id)
            }
        }
        .labelsHidden().frame(width: 240)
    }
}

struct MailSummary: View {
    let candidate: MailContacts.Candidate
    var body: some View {
        HStack(spacing: 6) {
            Text(candidate.address).font(.caption.monospaced()).textSelection(.enabled)
            if let u = URL(string: "https://mail.google.com/mail/u/0/#search/" + (candidate.address.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "")) {
                Link(destination: u) { Image(systemName: "envelope") }.font(.caption).help("Show the mails in Gmail")
            }
        }
        Text("\(candidate.mails) mail\(candidate.mails == 1 ? "" : "s") · latest \(candidate.lastDate.formatted(date: .abbreviated, time: .omitted)): \(candidate.lastSubject)")
            .font(.caption2).foregroundStyle(Theme.textSecondary).lineLimit(1)
    }
}

struct NewPersonRow: View {
    @Environment(AppState.self) private var state
    @Binding var candidate: MailContacts.Candidate
    let visits: [MailContacts.Visit]

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: $candidate.selected).toggleStyle(.checkbox).labelsHidden()
                .help("Include in “Add selected”")
            VStack(alignment: .leading, spacing: 4) {
                MailSummary(candidate: candidate)
                HStack {
                    TextField("First name", text: $candidate.firstName).frame(width: 120)
                    TextField("Last name (required)", text: $candidate.lastName).frame(width: 140)
                    TextField("Company (required)", text: $candidate.organization).frame(minWidth: 180)
                    TextField("Job title", text: $candidate.title).frame(minWidth: 160)
                }
                .textFieldStyle(.roundedBorder).font(.caption)
                HStack(spacing: 10) {
                    if !candidate.hostVisit.isEmpty {
                        Label("host visit: \(candidate.hostVisit)", systemImage: "building.columns").font(.caption2).foregroundStyle(Theme.textSecondary)
                    }
                    if candidate.isFunctionAddress {
                        Text("function address, not a person").font(.caption2).foregroundStyle(Theme.warnOnDark)
                    }
                    if candidate.isPrivateAddress {
                        Text("private address").font(.caption2).foregroundStyle(Theme.warnOnDark)
                    }
                }
            }
            Spacer()
            VStack(alignment: .trailing) {
                Button("Add lead") { state.addMailContact(candidate.address) }
                    .disabled(candidate.lastName.trimmingCharacters(in: .whitespaces).isEmpty
                              || candidate.organization.trimmingCharacters(in: .whitespaces).isEmpty || state.busy != nil)
                    .help("Creates a lead in Salesforce — convert it there")
                Button("Ignore") { state.ignoreMailContact(candidate.address) }
                    .buttonStyle(.borderless).font(.caption)
                    .help("Never propose this address again (any tour; remembered on this Mac only)")
            }
        }
        .padding(.vertical, 4)
    }
}

struct UnlinkedContactRow: View {
    @Environment(AppState.self) private var state
    @Binding var candidate: MailContacts.Candidate
    let visits: [MailContacts.Visit]

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(candidate.existing?.name ?? candidate.displayName).bold()
                    if candidate.existing?.kind == .lead {
                        Text("lead").font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Theme.fbMid.opacity(0.75), in: Capsule())
                            .help("A lead that is no program participant — it becomes a contact when related")
                    }
                    if !candidate.organization.isEmpty { Text(candidate.organization).font(.caption).foregroundStyle(Theme.textSecondary) }
                    if let id = candidate.existing?.id, let u = state.salesforce.recordURL(id) { Link("Open", destination: u).font(.caption) }
                }
                MailSummary(candidate: candidate)
                HStack {
                    VisitPicker(candidate: $candidate, visits: visits)
                    if !candidate.reason.isEmpty {
                        Text("suggested: \(candidate.reason)").font(.caption2).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            Spacer()
            VStack(alignment: .trailing) {
                Button(candidate.existing?.kind == .lead ? "Convert & relate" : "Relate") { state.linkMailContact(candidate.address) }
                    .disabled(candidate.visitId == nil || state.busy != nil)
                    .help(candidate.existing?.kind == .lead
                          ? "Converts the lead into a contact of the host organization and adds it to the host visit as contact role"
                          : "Adds the contact to the host visit as contact role")
                Button("Ignore") { state.ignoreMailContact(candidate.address) }
                    .buttonStyle(.borderless).font(.caption)
            }
        }
        .padding(.vertical, 4)
    }
}

/// The addresses ignored on this Mac, with a way to propose them again.
struct IgnoredAddressesView: View {
    @Environment(AppState.self) private var state
    @State private var open = false

    var body: some View {
        let ignored = state.allIgnoredMailAddresses.sorted()
        if !ignored.isEmpty {
            DisclosureGroup(isExpanded: $open) {
                ForEach(ignored, id: \.self) { a in
                    HStack {
                        Text(a).font(.caption.monospaced())
                        Spacer()
                        Button("Restore") { state.unignoreMailContact(a) }.buttonStyle(.borderless).font(.caption)
                            .help("Propose this address again from the next scan")
                    }
                }
                Button("Restore all") { state.resetIgnoredMailContacts() }.font(.caption)
            } label: {
                Text("\(ignored.count) ignored address\(ignored.count == 1 ? "" : "es") (stored on this Mac, all tours)")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
        }
    }
}

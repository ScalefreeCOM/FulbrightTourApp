import SwiftUI
import StudyToursCore

// MARK: - Agenda & calendar

struct AgendaView: View {
    @Environment(AppState.self) private var state
    @State private var editing: AgendaItem?

    var body: some View {
        let tour = state.tour
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                FulbrightHeader(title: "Agenda & Calendar",
                                subtitle: "One agenda → database events · Google Calendar (team invites) · agenda Google Doc",
                                systemImage: "calendar")
                Card {
                    HStack {
                        Button { editing = AgendaItem(title: "", kind: .visit, start: tour.startDate.addingTimeInterval(9 * 3600),
                                                      end: tour.startDate.addingTimeInterval(11 * 3600)) } label: { Label("New item", systemImage: "plus") }
                        Spacer()
                        TextField("Google Calendar ID", text: Binding(get: { state.tour.googleCalendarId }, set: { state.tour.googleCalendarId = $0 }))
                            .frame(width: 220).help("“primary” or the ID of a shared tour calendar")
                        if !tour.agendaDocId.isEmpty, let u = GoogleClient.fileURL(tour.agendaDocId) { Link("Agenda doc", destination: u) }
                        Button { state.generateAgendaSlides() } label: { Label("Create agenda", systemImage: "rectangle.on.rectangle.angled") }
                            .disabled(!state.googleConnected || tour.driveFolderId.isEmpty)
                            .help("Fills a fresh copy of the Slides template with the public entries (time, address, speakers); the previous agenda is kept as “previous version”")
                        Button { state.syncAgenda() } label: { Label("Sync now (\(tour.agenda.filter(\.needsSync).count) pending)", systemImage: "arrow.triangle.2.circlepath") }
                            .buttonStyle(.borderedProminent).tint(Theme.fbBlue)
                            .disabled(!state.salesforceConnected && !state.googleConnected)
                        Button { state.shareToTeam(agendaText()) } label: { Image(systemName: "bubble.left.and.bubble.right") }.help("Post the agenda to the team chat (you review it before sending)")
                    }
                }
                CalendarGuestsCard()
                let byDay = Dictionary(grouping: tour.agenda) { Calendar.current.startOfDay(for: $0.start) }
                ForEach(byDay.keys.sorted(), id: \.self) { day in
                    Card(title: day.formatted(date: .complete, time: .omitted)) {
                        ForEach(byDay[day]!.sorted { $0.start < $1.start }) { item in
                            HStack {
                                Text("\(item.start.formatted(date: .omitted, time: .shortened))–\(item.end.formatted(date: .omitted, time: .shortened))")
                                    .font(.callout.monospacedDigit()).frame(width: 120, alignment: .leading)
                                Image(systemName: icon(item.kind)).foregroundStyle(Theme.skyOnDark)
                                VStack(alignment: .leading) {
                                    Text(item.title).bold()
                                    if !item.location.isEmpty { Text(item.location).font(.caption).foregroundStyle(Theme.textSecondary) }
                                    if !item.details.isEmpty { Text(item.details).font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(2) }
                                }
                                Spacer()
                                if item.tentative == true { Text("tentative").font(.caption2).padding(3).background(.orange.opacity(0.25), in: Capsule())
                                    .help("The visit is not confirmed yet — tentative in Google Calendar") }
                                if item.opportunityId != nil { Image(systemName: "link").font(.caption).foregroundStyle(Theme.textSecondary)
                                    .help("Comes from a host visit in the database: changes there are taken over, time and place edited here are written back") }
                                if !item.publicItem { Text("internal").font(.caption2).padding(3).background(.quaternary, in: Capsule()) }
                                syncBadge(item.salesforceEventId != nil, "SF")
                                syncBadge(item.googleEventId != nil, "G")
                                if item.needsSync { Image(systemName: "circle.dotted").foregroundStyle(Theme.warnOnDark).help("Not yet synced") }
                                Button("Edit") { editing = item }
                            }
                        }
                    }
                }
                if tour.agenda.isEmpty { Card { Text("No agenda items yet. Add host visits, meals, the city tour and team meetings.").foregroundStyle(Theme.textSecondary) } }
            }
            .padding(.bottom, 60)
        }
        .sheet(item: $editing) { item in AgendaEditor(item: item) }
    }

    private func syncBadge(_ on: Bool, _ s: String) -> some View {
        Text(s).font(.caption2.bold()).padding(.horizontal, 5).padding(.vertical, 2)
            .background(on ? Theme.fbCyan.opacity(0.25) : Color.gray.opacity(0.15), in: Capsule())
    }

    private func icon(_ k: AgendaKind) -> String {
        switch k {
        case .visit: return "building.columns"
        case .meal: return "fork.knife"
        case .cityTour: return "figure.walk"
        case .travel: return "tram"
        case .teamMeeting: return "person.3"
        case .other: return "star"
        }
    }

    private func agendaText() -> String {
        "*\(state.tour.name) – agenda*\n" + state.tour.agenda.filter(\.publicItem).map {
            "• \($0.start.formatted(.dateTime.weekday(.abbreviated).day().month().hour().minute())) \($0.title)\($0.location.isEmpty ? "" : " – \($0.location)")\($0.details.isEmpty ? "" : " (\($0.details))")"
        }.joined(separator: "\n")
    }
}

struct AgendaEditor: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State var item: AgendaItem

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(item.title.isEmpty ? "New agenda item" : item.title).font(.title2.bold()).foregroundStyle(.primary)
            Form {
                TextField("Title", text: $item.title)
                Picker("Type", selection: $item.kind) { ForEach(AgendaKind.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                DatePicker("Start", selection: $item.start)
                DatePicker("End", selection: $item.end, in: item.start...)
                TextField("Location", text: $item.location)
                Picker("Host", selection: $item.hostId) {
                    Text("—").tag(UUID?.none)
                    ForEach(state.tour.hosts) { Text($0.name).tag(Optional($0.id)) }
                }
                Toggle("Show in participant agenda document", isOn: $item.publicItem)
                TextField("Details", text: $item.details, axis: .vertical).lineLimit(3...8)
            }
            HStack {
                if state.tour.agenda.contains(where: { $0.id == item.id }) {
                    Button("Delete", role: .destructive) { state.deleteAgenda(item); dismiss() }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    if item.kind == .visit, item.location.isEmpty, let h = state.tour.hosts.first(where: { $0.id == item.hostId }) { item.location = h.name }
                    state.touchAgenda(item); dismiss()
                }
                .keyboardShortcut(.defaultAction).disabled(item.title.isEmpty)
            }
        }
        .padding(20).frame(width: 520)
    }
}

// MARK: - Inbox

struct InboxView: View {
    @Environment(AppState.self) private var state
    @State private var importantOnly = false
    @AppStorage("inboxUnreadOnly") private var unreadOnly = true

    var body: some View {
        @Bindable var state = state
        // everything except the team's own mails; officials are also highlighted in "At a Glance"
        let items = state.inbox.filter {
            $0.identity.kind != .team && (!importantOnly || $0.important)
                && (!unreadOnly || $0.message.labelIds.contains("UNREAD"))
        }
        SplitPane {
            VStack(spacing: 0) {
                HStack {
                    Button { state.refreshInbox() } label: { Label("Scan", systemImage: "arrow.clockwise") }
                        .disabled(!state.googleConnected || state.scanning)
                        .help(state.lastScan.map { "Last scan: \($0.formatted(date: .omitted, time: .shortened)) — the Inbox also scans when you open it" } ?? "Scan the mailbox")
                    if state.scanning { ProgressView().controlSize(.small) }
                    Toggle("Unread only", isOn: $unreadOnly).toggleStyle(.switch).controlSize(.small)
                        .help("Show only mails that are unread in Gmail")
                    Toggle("Important only", isOn: $importantOnly).toggleStyle(.switch).controlSize(.small)
                    Spacer()
                }
                .padding(10)
                List(items, selection: $state.inboxSelection) { item in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: item.important ? "star.fill" : "circle").foregroundStyle(item.important ? Theme.alertOnDark : Theme.textSecondary).font(.caption)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                if item.identity.record?.vip == true { VIPBadge() }
                                Text(item.message.fromName).bold().lineLimit(1)
                                Spacer()
                                Text(item.message.date.formatted(date: .abbreviated, time: .omitted)).font(.caption2).foregroundStyle(Theme.textSecondary)
                            }
                            Text(item.message.subject).lineLimit(1)
                            HStack(spacing: 6) {
                                tag(item.identity.kind.rawValue, item.identity.kind == .official ? Theme.usRed : item.identity.kind == .attendee ? Theme.fbMid : Theme.slate)
                                if item.proposal != nil { tag("New?", Theme.warnFill) }
                                if item.answered { tag("Answered", Theme.okFill) }
                                if item.logged { tag("Logged", Theme.slate) }
                            }
                        }
                    }
                    .tag(item.id)
                    .contextMenu {
                        Button { state.archiveMail(item.id) } label: { Label("Archive (no action needed)", systemImage: "archivebox") }
                    }
                }
                .scrollContentBackground(.hidden)
                if !state.googleConnected { Text("Connect your Google account in Settings to scan your inbox.").font(.caption).padding() }
            }
            .frame(minWidth: 260, idealWidth: 330)
            .glassPanel(cornerRadius: 22)
            .padding(.trailing, 6)

            Group {
                if let id = state.inboxSelection, state.inbox.contains(where: { $0.id == id }) { MessageDetail(itemId: id) }
                else { ContentUnavailableView("Select a message", systemImage: "envelope.open") }
            }
            .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            .glassPanel(cornerRadius: 22)
            .padding(.leading, 6)
        }
        .onAppear { state.scanInboxIfStale() }
        // new member/contact: reviewed in a pop-up in front of everything
        .sheet(isPresented: Binding(get: { state.reviewingProposal != nil }, set: { if !$0 { state.reviewingProposal = nil } })) {
            if let id = state.reviewingProposal, let p = state.inbox.first(where: { $0.id == id })?.proposal {
                ProposalSheet(itemId: id, proposal: p)
            }
        }
    }

    private func tag(_ s: String, _ c: Color) -> some View {
        Text(s).font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 1).background(c.opacity(0.75), in: Capsule()).foregroundStyle(.white)
    }
}

struct MessageDetail: View {
    @Environment(AppState.self) private var state
    let itemId: String
    @State private var showQuoted = false

    var body: some View {
        let i = state.inbox.firstIndex { $0.id == itemId }!
        let item = state.inbox[i]
        let parts = MailBody.split(item.message.body.isEmpty ? item.message.snippet : item.message.body)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if item.identity.record?.vip == true { VIPBadge(withLabel: true) }
                        Text(item.message.subject).font(.title3.bold())
                        Spacer()
                        Button { state.archiveMail(itemId) } label: { Label("Archive", systemImage: "archivebox") }
                            .help("No action needed: archive in Gmail and remove from the list (nothing is logged)")
                            .keyboardShortcut("e", modifiers: .command)
                    }
                    Text("\(item.message.from) · \(item.message.date.formatted())").font(.caption).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                    HStack {
                        Text("Sender: \(item.identity.kind.rawValue) (\(item.identity.source))").font(.caption)
                        if let r = item.identity.record, let u = state.salesforce.recordURL(r.id) { Link("Open in the database", destination: u).font(.caption) }
                    }
                }
                if let t = item.triage {
                    Card(title: "Assessment") {
                        Text("\(t.relatedToTour ? "Study tour" : "Not tour-related") · importance \(t.importance) · \(t.topic)")
                        Text(t.reason).font(.caption).foregroundStyle(Theme.textSecondary)
                    }
                }
                if item.identity.kind == .official {
                    Label("Official or assistant of a host organization — check the draft carefully before sending.", systemImage: "building.columns.fill")
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.usRed.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }
                if let p = item.proposal {
                    HStack {
                        Label("Not in the database — suggested: new \(p.kind == .lead ? "member" : "contact") \(p.firstName) \(p.lastName)\(p.vip ? " (VIP)" : "")",
                              systemImage: "person.crop.circle.badge.plus")
                        Spacer()
                        Button("Review…") { state.reviewingProposal = itemId }
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                }
                else if item.identity.kind == .unknown {
                    HStack {
                        Label("This sender is not in the database.", systemImage: "person.crop.circle.badge.questionmark")
                        Spacer()
                        Button("Add sender to the database…") { state.proposeRecord(itemId) }
                            .disabled(!state.salesforceConnected)
                            .help("Review name, organization and record type before anything is created")
                    }
                    .padding(10)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                }

                Card(title: "Message") {
                    Text(parts.new.isEmpty ? parts.quoted : parts.new).textSelection(.enabled)
                    if !parts.new.isEmpty && !parts.quoted.isEmpty {
                        DisclosureGroup(isExpanded: $showQuoted) {
                            Text(parts.quoted).font(.callout).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } label: {
                            Text(showQuoted ? "Hide earlier messages" : "Show earlier messages").font(.caption)
                        }
                    }
                }
            }
            .padding(18)
        }
        .id(itemId)   // reset "earlier messages" when switching mails
        // reply panel stays visible at the bottom, no scrolling needed
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if item.identity.kind != .team { ReplyPanel(itemId: itemId) }
        }
    }
}

/// CC recipients of a reply: everyone on the original mail by default, plus Salesforce users on request.
struct CCRow: View {
    @Environment(AppState.self) private var state
    let itemId: String
    let cc: [String]
    @State private var typed = ""

    var body: some View {
        // one line when there is room, otherwise the add controls move to a second line
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 6) { label; chips; Spacer(minLength: 8); controls }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) { label; chips }
                HStack(spacing: 6) { controls; Spacer() }
            }
        }
    }

    private var label: some View {
        Text("CC").font(.caption.bold()).foregroundStyle(Theme.textSecondary).frame(width: 22, alignment: .leading)
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                if cc.isEmpty { Text("nobody").font(.caption).foregroundStyle(Theme.textTertiary) }
                ForEach(cc, id: \.self) { a in
                    HStack(spacing: 3) {
                        Text(name(for: a)).font(.caption).lineLimit(1)
                        Button { state.setReplyCC(itemId, cc.filter { $0 != a }) } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(Theme.textSecondary).help("Remove \(a)")
                    }
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
                    .help(a)
                }
            }
        }
        .frame(minWidth: 80)
    }

    private var controls: some View {
        HStack(spacing: 6) {
            TextField("add address", text: $typed).textFieldStyle(.roundedBorder).font(.caption).frame(width: 150)
                .onSubmit { add(typed) }
            Menu {
                if candidates.isEmpty { Text(state.users.isEmpty ? "Team members not loaded" : "Everyone is already in CC") }
                ForEach(candidates, id: \.id) { u in Button("\(u.name) <\(u.email)>") { add(u.email) } }
            } label: { Label("Add CC", systemImage: "person.badge.plus") }
            .menuStyle(.borderlessButton).fixedSize()
            .help("Add a team member in CC")
        }
    }

    /// Salesforce users that can be CC'd: real people with an email, not technical/integration users.
    private var candidates: [(id: String, name: String, email: String)] {
        state.users.filter {
            !$0.email.isEmpty && !cc.contains($0.email) && $0.email != state.myMailAddress
                && !$0.name.localizedCaseInsensitiveContains("integration") && !Assistant.isAutomated($0.email)
        }
    }

    private func add(_ address: String) {
        let a = EmailRules.address(from: address)
        guard EmailRules.isValid(a), !cc.contains(a) else { return }
        state.setReplyCC(itemId, cc + [a])
        typed = ""
    }

    private func name(for address: String) -> String {
        state.users.first { $0.email == address }?.name ?? address
    }
}

/// Reply composer pinned below the message: Gemini drafts, the user edits and sends.
struct ReplyPanel: View {
    @Environment(AppState.self) private var state
    let itemId: String
    @AppStorage("replyPanelExpanded") private var expanded = true
    @State private var confirmSend = false

    var body: some View {
        @Bindable var state = state
        if let i = state.inbox.firstIndex(where: { $0.id == itemId }) {
            let item = state.inbox[i]
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(item.answered ? "Replied" : "Reply", systemImage: item.answered ? "checkmark.circle.fill" : "arrowshape.turn.up.left")
                        .font(.headline)
                    Text(item.draft == nil ? "Drafted by \(state.ai.name) — sent only when you click Send" : item.status)
                        .font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.tail)
                        .layoutPriority(-1)
                    Spacer()
                    Button { withAnimation { expanded.toggle() } } label: { Image(systemName: expanded ? "chevron.down" : "chevron.up") }
                        .buttonStyle(.plain).help(expanded ? "Fold the reply panel" : "Show the reply panel")
                }
                if expanded {
                    CCRow(itemId: itemId, cc: state.replyCC(for: item))
                    if item.draft == nil {
                        HStack {
                            Button("Draft reply with \(state.ai.name)") { state.draftReply(itemId) }.disabled(!state.ai.isConfigured)
                            Spacer()
                        }
                    } else {
                        if let missing = item.draft?.missingInfo, !missing.isEmpty {
                            Label("Missing: " + missing.joined(separator: "; "), systemImage: "exclamationmark.triangle")
                                .foregroundStyle(Theme.warnOnDark).font(.callout)
                                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        TextEditor(text: $state.inbox[i].draftBody)
                            .font(.body).frame(height: 170)
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                        if item.identity.record == nil {
                            Text("Add the sender to the database first, so the email is logged.").font(.caption).foregroundStyle(Theme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if item.draftBody.contains("[CHECK") {
                            Text("Replace the [CHECK …] parts before sending.").font(.caption).foregroundStyle(Theme.warnOnDark)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack {
                            Spacer()
                            Button("Re-draft") { state.draftReply(itemId) }
                            Button("Send via Gmail") { confirmSend = true }
                                .buttonStyle(.borderedProminent).tint(Theme.fbBlue)
                                .disabled(item.answered || item.draftBody.contains("[CHECK") || item.identity.record == nil)
                        }
                    }
                }
            }
            .padding(14)
            .background(.regularMaterial)
            .overlay(alignment: .top) { Divider() }
            .confirmationDialog("Send this reply to \(item.message.fromAddress)\(state.replyCC(for: item).isEmpty ? "" : " (CC: \(state.replyCC(for: item).joined(separator: ", ")))") via Gmail?", isPresented: $confirmSend) {
                Button("Send") { state.sendManually(itemId) }
            }
        }
    }
}

struct ProposalSheet: View {
    @Environment(AppState.self) private var state
    let itemId: String
    @State var proposal: RecordProposal

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add to the database").font(.title2.bold())
            Text("\(proposal.email) is not in the database yet. Check the details, then create the record.")
                .foregroundStyle(Theme.textSecondary)
            Picker("Type", selection: $proposal.kind) {
                Text("Member — attendee").tag(RecordProposal.Kind.lead)
                Text("Contact + organization — official/assistant").tag(RecordProposal.Kind.contact)
            }.pickerStyle(.segmented).labelsHidden()
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow { Text("First name"); TextField("First name", text: $proposal.firstName) }
                GridRow { Text("Last name"); TextField("Last name (required)", text: $proposal.lastName) }
                GridRow { Text("Organization"); TextField("Organization", text: $proposal.organization) }
                GridRow { Text("Job title"); TextField("Job title", text: $proposal.jobTitle) }
                if proposal.kind == .contact {
                    GridRow { Text("Greeting"); TextField("e.g. Dear Jane:", text: $proposal.greeting) }
                }
            }
            .textFieldStyle(.roundedBorder)
            if proposal.kind == .contact {
                Toggle(isOn: $proposal.vip) {
                    HStack(spacing: 6) { VIPBadge(); Text("VIP — holds an official role or is the person the group visits (not an assistant)") }
                }
                Text(proposal.existingAccount.map { "Will be added to the existing organization “\($0.name)”." } ?? "A new organization “\(proposal.organization)” will be created.")
                    .font(.callout).foregroundStyle(Theme.textSecondary)
            } else {
                Text("The member is added to the selected program.").font(.callout).foregroundStyle(Theme.textSecondary)
            }
            if !proposal.possibleDuplicates.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Same name already exists — check before creating:", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.warnOnDark)
                    ForEach(proposal.possibleDuplicates) { d in
                        HStack { Text("\(d.kind.displayName.capitalized): \(d.name) <\(d.email)>"); if let u = state.salesforce.recordURL(d.id) { Link("Open", destination: u) } }.font(.caption)
                    }
                }
            }
            Text("Right before creating, the app checks the database again by email, so no duplicates are written.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            HStack {
                Button("Don't add") {
                    if let i = state.inbox.firstIndex(where: { $0.id == itemId }) { state.inbox[i].proposal = nil }
                    state.reviewingProposal = nil
                }
                .help("Discard this suggestion")
                Spacer()
                Button("Cancel", role: .cancel) { state.reviewingProposal = nil }.keyboardShortcut(.cancelAction)
                Button("Create") { state.createRecord(itemId, proposal: proposal) }
                    .buttonStyle(.borderedProminent).tint(Theme.fbBlue).keyboardShortcut(.defaultAction)
                    .disabled(proposal.lastName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 560)
    }
}

/// Marks Contacts flagged as VIP in Salesforce.
struct VIPBadge: View {
    var withLabel = false
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "crown.fill")
            if withLabel { Text("VIP").font(.caption.bold()) }
        }
        .foregroundStyle(Color(red: 0.95, green: 0.75, blue: 0.2))
        .help("VIP — official role or the person visited")
        .accessibilityLabel("VIP")
    }
}


/// Which calendar the app writes to, and which team mates are invited to every entry.
struct CalendarGuestsCard: View {
    @Environment(AppState.self) private var state
    @State private var extra = ""

    var body: some View {
        let guests = state.settings.google.calendarGuests
        Card(title: "Calendar") {
            HStack {
                Image(systemName: "calendar.badge.checkmark")
                if let c = state.calendarInUse { Text("Google Calendar: \(c)").bold() }
                else { Text("Google Calendar: \(state.tour.googleCalendarId) (not checked yet)") }
                Spacer()
                Button("Check") { Task { state.calendarInUse = try? await state.google.calendarInfo(state.tour.googleCalendarId).id } }
                    .disabled(!state.googleConnected)
            }
            Text("Every agenda entry is kept in the database (Event on the visit or program) and in this Google Calendar — automatically a few seconds after each change. Visits with a time come from the database; unconfirmed ones are tentative, declined ones are removed.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            Text("Invited to every Google Calendar entry (team mates only — the officials of the visits are never invited):").font(.callout.bold())
            ForEach(state.users, id: \.id) { u in
                Toggle(isOn: Binding(get: { guests.contains { $0.caseInsensitiveCompare(u.email) == .orderedSame } },
                                     set: { on in setGuest(u.email, on) })) {
                    Text(u.name) + Text("  \(u.email)").foregroundStyle(Theme.textSecondary)
                }
            }
            ForEach(guests.filter { g in !state.users.contains { $0.email.caseInsensitiveCompare(g) == .orderedSame } }, id: \.self) { g in
                HStack { Text(g); Spacer(); Button { setGuest(g, false) } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain) }
            }
            HStack {
                TextField("Other email (e.g. a private address)", text: $extra).onSubmit(addExtra)
                Button("Add", action: addExtra).disabled(!EmailRules.isValid(extra.trimmingCharacters(in: .whitespaces)))
            }
        }
    }

    private func addExtra() {
        let e = extra.trimmingCharacters(in: .whitespaces)
        guard EmailRules.isValid(e) else { return }
        setGuest(e, true); extra = ""
    }

    private func setGuest(_ email: String, _ on: Bool) {
        var g = state.settings.google.calendarGuests.filter { $0.caseInsensitiveCompare(email) != .orderedSame }
        if on { g.append(email) }
        state.settings.google.calendarGuests = g
        // invitations change: every entry is updated with the new guest list
        for i in state.tour.agenda.indices { state.tour.agenda[i].modified = Date() }
        state.scheduleCalendarSync()
    }
}

import SwiftUI
import StudyToursCore

// MARK: - Overview

struct OverviewView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let tour = state.tour
        let df = Date.FormatStyle(date: .abbreviated, time: .omitted)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                FulbrightHeader(title: state.tourTitle,
                                subtitle: "\(tour.city.isEmpty ? "City not set" : tour.city) · \(tour.startDate.formatted(df)) – \(tour.endDate.formatted(df))",
                                systemImage: "globe.europe.africa")
                Card(title: "Timeline") {
                    ForEach(PhaseID.allCases) { p in
                        let (s, e) = tour.window(p)
                        HStack {
                            Image(systemName: p.systemImage).frame(width: 22).foregroundStyle(Theme.skyOnDark)
                            Text(p.title).frame(width: 230, alignment: .leading)
                            Text("\(s.formatted(df)) – \(e.formatted(df))").font(.caption).foregroundStyle(Theme.textSecondary).frame(width: 190, alignment: .leading)
                            ProgressView(value: tour.progress(p)).tint(Theme.fbCyan)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { state.selection = .phase(p) }
                    }
                }

                HStack(alignment: .top, spacing: 16) {
                    Card(title: "Next 14 days") {
                        let upcoming = tour.tasks.filter { !$0.done }
                            .filter { let d = tour.dueDate($0); return d >= Calendar.current.startOfDay(for: Date()) && d <= Date().addingTimeInterval(14 * 86400) }
                            .sorted { tour.dueDate($0) < tour.dueDate($1) }
                        if upcoming.isEmpty { Text("Nothing due.").foregroundStyle(Theme.textSecondary) }
                        ForEach(upcoming) { t in
                            HStack { Text(tour.dueDate(t).formatted(df)).font(.caption).frame(width: 90, alignment: .leading); Text(t.title) }
                        }
                    }
                    Card(title: "Tour status") {
                        LabeledContent("Program", value: tour.campaignName.isEmpty ? "not linked" : tour.campaignName)
                        LabeledContent("Hosts confirmed", value: "\(tour.hosts.filter { $0.status == .confirmed || $0.status == .submitted }.count) / \(tour.hosts.count)")
                        LabeledContent("Members loaded", value: "\(state.participants.count)")
                        LabeledContent("Agenda items", value: "\(tour.agenda.count)")
                        LabeledContent("Important mails", value: "\(state.inbox.filter { $0.important && !$0.answered }.count)")
                    }
                }
            }
            .padding(.bottom, 60)
        }
    }
}

// MARK: - Phase screen

struct PhaseView: View {
    @Environment(AppState.self) private var state
    let phase: PhaseID

    var body: some View {
        let (s, e) = state.tour.window(phase)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                FulbrightHeader(title: "Phase \(phase.rawValue): \(phase.title)",
                                subtitle: "\(s.formatted(date: .abbreviated, time: .omitted)) – \(e.formatted(date: .abbreviated, time: .omitted)) · \(phase.summary)",
                                systemImage: phase.systemImage)
                TaskChecklist(phase: phase)
                switch phase {
                case .setup: SetupTools()
                case .outreach: HostsTools()
                case .program: ProgramTools()
                case .registration: RegistrationTools()
                case .submissions: SubmissionTools()
                case .tour: TourDayTools()
                case .wrapup: WrapUpTools()
                }
            }
            .padding(.bottom, 60)
        }
    }
}

struct TaskChecklist: View {
    @Environment(AppState.self) private var state
    let phase: PhaseID
    @State private var newTitle = ""

    var body: some View {
        let items = state.tour.tasks.filter { $0.phase == phase }.sorted { state.tour.dueDate($0) < state.tour.dueDate($1) }
        Card(title: "Checklist") {
            if state.checklistInSalesforce && state.tour.tasks.isEmpty {
                HStack {
                    Text("This program has no checklist yet.").foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button("Create default checklist") { state.createDefaultChecklistAction() }.glassButton()
                }
            }
            ForEach(items) { task in
                HStack {
                    Toggle("", isOn: Binding(get: { task.done }, set: { var t = task; t.done = $0; state.updateTask(t) })).labelsHidden()
                    TextField("Task", text: Binding(get: { task.title }, set: { v in
                        if let i = state.tour.tasks.firstIndex(where: { $0.id == task.id }) { state.tour.tasks[i].title = v }
                    }))
                    .textFieldStyle(.plain).strikethrough(task.done)
                    .onSubmit { if let t = state.tour.tasks.first(where: { $0.id == task.id }) { state.updateTask(t) } }
                    Spacer()
                    if state.checklistInSalesforce {
                        Picker("", selection: Binding(get: { task.ownerId ?? "" }, set: { var t = task; t.ownerId = $0; state.updateTask(t) })) {
                            if task.ownerId == nil { Text("—").tag("") }
                            ForEach(state.users, id: \.id) { Text($0.name).tag($0.id) }
                        }
                        .labelsHidden().frame(width: 160)
                    }
                    let due = state.tour.dueDate(task)
                    DatePicker("", selection: Binding(get: { due }, set: { var t = task; t.dueDate = $0; state.updateTask(t) }), displayedComponents: .date)
                        .labelsHidden().frame(width: 110)
                        .foregroundStyle(!task.done && due < Calendar.current.startOfDay(for: Date()) ? Theme.alertOnDark : .primary)
                    if let sf = task.salesforceId, let u = state.salesforce.recordURL(sf) {
                        Link(destination: u) { Image(systemName: "arrow.up.right.square") }.help("Open in the database")
                    }
                    Button { state.deleteTask(task) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                }
            }
            HStack {
                TextField("Add task…", text: $newTitle, prompt: Text("Add task…").foregroundStyle(Theme.textTertiary)).onSubmit(add)
                Button("Add", action: add).disabled(newTitle.isEmpty)
            }
            if !state.checklistInSalesforce {
                Text(state.tour.campaignId.isEmpty ? "Local checklist — select a program to work with the team's shared checklist."
                     : "Local checklist — the checklist phase field is not deployed in the database yet.")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private func add() {
        state.addTask(phase: phase, title: newTitle)
        newTitle = ""
    }
}

// MARK: - 0 Setup

struct SetupTools: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var state = state
        let i = state.tourIndex
        Card(title: "Tour") {
            Form {
                TextField("Program name (renames the program for the whole team)", text: $state.data.tours[i].name)
                    .disabled(state.tour.campaignId.isEmpty)
                TextField("City / region", text: $state.data.tours[i].city)
                DatePicker("Start", selection: $state.data.tours[i].startDate, displayedComponents: .date)
                DatePicker("End", selection: $state.data.tours[i].endDate, in: state.tour.startDate..., displayedComponents: .date)
            }
            .onChange(of: state.tour) { state.save() }
        }
        Card(title: "Program (shared with the team)") {
            HStack {
                Text(state.tour.campaignName.isEmpty ? "No program selected — choose one in the sidebar" : state.tour.campaignName)
                Spacer()
                if !state.tour.campaignId.isEmpty, let u = state.salesforce.recordURL(state.tour.campaignId) { Link("Open in the database", destination: u) }
            }
            Text("Name, dates, city, Drive folder and agenda are fields of the program; the checklist is stored as Tasks and the host visits as Opportunities — the whole team works on the same data. Status: \(state.syncStatus)")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            if !state.storageMissingFields.isEmpty {
                HStack {
                    Label("Missing in Salesforce: \(state.storageMissingFields.joined(separator: ", "))",
                          systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warnOnDark)
                    Spacer()
                    CreateFieldsButton(prominent: false)
                }
            }
            if !state.tour.programs.isEmpty {
                Text("Additional programs").font(.subheadline.bold())
                ForEach(state.tour.programs) { p in
                    HStack { Text(p.name); Text(p.purpose).font(.caption).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        if let u = state.salesforce.recordURL(p.id) { Link("Open", destination: u) } }
                }
            }
            if !state.salesforceConnected { Text("Connect the database in Settings first.").font(.caption).foregroundStyle(Theme.textSecondary) }
        }
        Card(title: "Google Drive") {
            Text("Each study tour has its own folder in the shared study tours folder, named like the program, with a copy of the agenda template. Both links are stored on the program.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            HStack {
                if state.tour.driveFolderId.isEmpty { Text("No folder yet") }
                else if let u = URL(string: DriveStructure.folderURL(state.tour.driveFolderId)) { Link("Open tour folder", destination: u) }
                if !state.tour.agendaDocId.isEmpty, let u = URL(string: DriveStructure.slidesURL(state.tour.agendaDocId)) { Link("Open agenda", destination: u) }
                Spacer()
                Button("Create folder & agenda") { state.createDriveFolder() }
                    .disabled(!state.googleConnected || !state.salesforceConnected || state.tour.campaignId.isEmpty || !state.tour.driveFolderId.isEmpty)
            }
        }
    }
}


// MARK: - 1 Hosts

struct HostsTools: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Card(title: "Host institutions (Opportunities on this program)") {
            HStack {
                Text("Stages: Qualification = identified · Needs Analysis = letter sent · Proposal/Negotiation = in discussion · Closed Won = confirmed · Closed Lost = declined")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Reload") { state.loadHostVisits() }.disabled(!state.salesforceConnected || state.tour.campaignId.isEmpty)
                Button("Add confirmed visits to agenda") { state.addVisitsToAgenda() }
                    .disabled(!state.hostVisits.contains { $0.isConfirmed })
                    .help("Creates or updates the agenda entries with time, address and speakers")
            }
            if state.hostVisits.isEmpty {
                Text(state.tour.campaignId.isEmpty ? "Select the program first." : "No host visits linked to this program yet — create them in the database (with this program selected on the visit).")
                    .foregroundStyle(Theme.textSecondary)
            }
            ForEach(state.hostVisits) { v in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(v.organization.isEmpty ? v.name : v.organization).bold()
                        Text(v.visitStart.map { $0.formatted(date: .abbreviated, time: .shortened) + (v.visitEnd.map { " – " + $0.formatted(date: .omitted, time: .shortened) } ?? "") } ?? "Visit time not set")
                            .font(.caption).foregroundStyle(Theme.textSecondary)
                        Label(v.location.isEmpty ? "No address — set Visit Location or the organization's address" : v.location, systemImage: "mappin.and.ellipse")
                            .font(.caption).foregroundStyle(v.location.isEmpty ? Theme.warnOnDark : Theme.textSecondary)
                        Label(v.speakers.isEmpty ? "No speakers — link the contacts to the visit with the contact role “Official”" : v.speakers.joined(separator: " · "),
                              systemImage: "person.wave.2")
                            .font(.caption).foregroundStyle(v.speakers.isEmpty ? Theme.warnOnDark : Theme.textSecondary)
                        ForEach(v.documents) { f in
                            if let u = state.salesforce.recordURL(f.documentId) {
                                Link(destination: u) { Label("\(f.title).\(f.fileExtension)", systemImage: "doc") }.font(.caption)
                                    .help("Open the attached document")
                            }
                        }
                    }
                    .textSelection(.enabled)
                    Spacer()
                    Text(v.statusLabel).font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 2)
                        .background((v.isConfirmed ? Theme.okFill : v.isDeclined ? Theme.usRed : Theme.fbMid).opacity(0.75), in: Capsule())
                    if let u = state.salesforce.recordURL(v.id) { Link("Open", destination: u).font(.caption) }
                }
            }
        }
        .task(id: state.tour.campaignId) { if state.hostVisits.isEmpty && state.salesforceConnected { state.loadHostVisits() } }
        InvitationLettersCard()
    }
}

struct OptionalDatePicker: View {
    let label: String
    @Binding var date: Date?
    var body: some View {
        HStack {
            Toggle(label, isOn: Binding(get: { date != nil }, set: { date = $0 ? (date ?? Date()) : nil }))
            if date != nil {
                DatePicker("", selection: Binding(get: { date ?? Date() }, set: { date = $0 }), displayedComponents: .date).labelsHidden()
            }
        }
    }
}

// MARK: - 2 Program

struct ProgramTools: View {
    @Environment(AppState.self) private var state
    @State private var newLink = ""

    var body: some View {
        @Bindable var state = state
        Card(title: "Agenda") {
            HStack {
                Text("\(state.tour.agenda.count) items in the calendar.")
                if !state.tour.agendaDocId.isEmpty, let u = GoogleClient.fileURL(state.tour.agendaDocId) { Link("Open agenda document", destination: u) }
                Spacer()
                Button("Edit agenda") { state.selection = .agenda }
            }
        }
        KnowledgeBaseCard()
        #if os(macOS)
        if state.settings.whatsApp.enabled { WhatsAppGroupCard() }
        #endif
        Card(title: "Documents & links (flyer, marketing, registration form)") {
            ForEach(state.tour.links, id: \.self) { l in
                HStack { if let u = URL(string: l) { Link(l, destination: u) } else { Text(l) }
                    Spacer(); Button { state.tour.links.removeAll { $0 == l } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless) }
            }
            HStack { TextField("https://…", text: $newLink); Button("Add") { state.tour.links.append(newLink); newLink = "" }.disabled(newLink.isEmpty) }
        }
    }
}

// MARK: - 3 Registration & data quality

struct RegistrationTools: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var state = state
        Card(title: "Members of the tour program") {
            HStack {
                Button("Load members") { state.loadParticipants() }.disabled(!state.salesforceConnected)
                Button("Run cleansing & passport check") { state.runCleansing() }.disabled(state.participants.isEmpty)
                Spacer()
                Text("\(state.participants.count) members").foregroundStyle(Theme.textSecondary)
            }
            Text("Member data, including passport fields, is held in memory only and never saved on this Mac.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
        }
        if let report = state.report {
            Card(title: "Proposed corrections (\(report.changes.count))") {
                if report.changes.isEmpty { Text("No formatting issues found.").foregroundStyle(Theme.textSecondary) }
                else {
                    HStack {
                        Button("Select all") { state.selectedChanges = Set(report.changes.map(\.id)) }
                        Button("Select none") { state.selectedChanges = [] }
                        let phones = report.changes.filter { $0.field == .phone || $0.field == .emergencyPhone }.count
                        if phones > 0 {
                            Button("Convert all \(phones) phone numbers") { state.convertAllPhoneNumbers() }
                                .help("Saves only the phone numbers, in international format (ITU-T E.164, e.g. +4917612345678)")
                        }
                        Spacer()
                        Button("Save \(state.selectedChanges.count) corrections") { state.applySelectedChanges() }
                            .buttonStyle(.borderedProminent).tint(Theme.fbBlue).disabled(state.selectedChanges.isEmpty)
                    }
                    Table(report.changes) {
                        TableColumn("") { c in
                            Toggle("", isOn: Binding(get: { state.selectedChanges.contains(c.id) },
                                                     set: { if $0 { state.selectedChanges.insert(c.id) } else { state.selectedChanges.remove(c.id) } })).labelsHidden()
                        }.width(24)
                        TableColumn("Member") { Text($0.participantName) }
                        TableColumn("Field") { Text($0.field.label) }
                        TableColumn("Current") { c in Text(c.field.isPassportData && c.field == .passportNumber ? mask(c.oldValue) : c.oldValue) }
                        TableColumn("New") { c in Text(c.field == .passportNumber ? mask(c.newValue) : c.newValue).foregroundStyle(Theme.skyOnDark) }
                        TableColumn("Why") { Text($0.reason).foregroundStyle(Theme.textSecondary) }
                    }
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 220)
                }
            }
            Card(title: "Issues (\(report.issues.count))") {
                if report.issues.isEmpty { Label("No issues — ready for host submissions.", systemImage: "checkmark.seal").foregroundStyle(Theme.okOnDark) }
                ForEach(report.issues) { issue in
                    HStack(alignment: .top) {
                        Image(systemName: issue.severity == .error ? "xmark.octagon.fill" : issue.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle")
                            .foregroundStyle(issue.severity == .error ? Theme.alertOnDark : issue.severity == .warning ? Theme.warnOnDark : Theme.textSecondary)
                        Text(issue.participantName).bold().frame(width: 170, alignment: .leading)
                        Text(issue.message)
                        Spacer()
                        if let u = state.salesforce.recordURL(issue.participantId) { Link("Open", destination: u).font(.caption) }
                    }
                }
            }
        }
        if !state.participants.isEmpty { IDDocumentMails() }
    }

    private func mask(_ s: String) -> String { s.count <= 3 ? s : String(repeating: "•", count: s.count - 3) + s.suffix(3) }
}

/// Mails to attendees about their ID document: ask for missing/invalid details, remind them to bring it.
/// The mails never contain document data; each one is logged on the member.
struct IDDocumentMails: View {
    @Environment(AppState.self) private var state
    @State private var confirmAll = false
    @State private var confirmReminder = false

    var body: some View {
        let problems = state.membersWithPassportProblems
        let open = problems.filter { !state.passportRequestSent.contains($0.member.id) }
        Card(title: "ID documents — \(problems.count) of \(state.participants.count) attendees need an update") {
            Text("Documents must be complete and valid until at least one week after the last day of the program. The update request explains that the institutions require the details, lists only what kind of problem there is (no numbers or dates) and links to the update form.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            ForEach(problems, id: \.member.id) { entry in
                HStack {
                    Text(entry.member.displayName).bold().frame(width: 170, alignment: .leading)
                    Text(summary(entry.problems)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                    Spacer()
                    if state.passportRequestSent.contains(entry.member.id) {
                        Label("Requested", systemImage: "checkmark").font(.caption).foregroundStyle(Theme.okOnDark)
                    } else {
                        Button("Ask for update") { state.requestPassportUpdates([entry.member.id]) }
                            .disabled(!EmailRules.isValid(entry.member[.email]) || !state.googleConnected)
                            .help(EmailRules.isValid(entry.member[.email]) ? "Sends the update request to \(entry.member[.email])" : "No valid email address")
                    }
                }
            }
            HStack {
                if !open.isEmpty {
                    Button("Ask all \(open.count) for an update…") { confirmAll = true }
                        .buttonStyle(.borderedProminent).tint(Theme.fbBlue).disabled(!state.googleConnected)
                }
                Spacer()
                // only useful before the tour: disabled from the first day of the program on
                let beforeTour = Date() < Calendar.current.startOfDay(for: state.tour.startDate)
                Button("Remind all \(state.participants.count) attendees to bring their ID document…") { confirmReminder = true }
                    .disabled(!state.googleConnected || !beforeTour)
                    .help(beforeTour ? "Names the document type on record (passport or national ID card) — never the number"
                                     : "Only available before the first day of the tour")
            }
        }
        .confirmationDialog("Send the update request to \(open.count) attendees?", isPresented: $confirmAll) {
            Button("Send \(open.count) emails") { state.requestPassportUpdates(open.map(\.member.id)) }
        } message: { Text("One email per attendee via your Gmail, each logged on the member.") }
        .confirmationDialog("Remind all \(state.participants.count) attendees to bring their passport or ID card?", isPresented: $confirmReminder) {
            Button("Send \(state.participants.count) emails") { state.sendDocumentReminders() }
        } message: { Text("One email per attendee via your Gmail, each logged on the member. The email names the document type on record, not the number.") }
    }

    private func summary(_ problems: [PassportProblem]) -> String {
        problems.map {
            switch $0 {
            case .missing(let f): return "\(f.label) missing"
            case .unreadable(let f): return "\(f.label) unreadable"
            case .expired: return "expired"
            case .notValidLongEnough: return "not valid long enough"
            }
        }.joined(separator: " · ")
    }
}

// MARK: - 4 Submissions & logistics

struct SubmissionTools: View {
    @Environment(AppState.self) private var state

    var body: some View {
        FeedbackFormCard()
        Card(title: "Attendee lists for host organizations") {
            Text("For each confirmed visit: the host's Excel form attached to the Opportunity is filled with the attending members, reviewed here and sent via Gmail to the Opportunity's “Attendee List Recipient”. The AI only sees the form's headers — never member data.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            HStack {
                Text("\(state.participants.count) attending members loaded").font(.caption)
                Spacer()
                Button("Reload members") { state.loadParticipants() }.disabled(!state.salesforceConnected)
                Button("Reload visits") { state.loadHostVisits() }.disabled(!state.salesforceConnected)
            }
        }
        #if os(macOS)
        ForEach(state.hostVisits.filter { !$0.isDeclined }) { v in HostListCard(visit: v) }
        #else
        Card(title: "Host forms") {
            Label("Filling and sending the hosts' Excel forms is done in the Mac app.", systemImage: "desktopcomputer")
                .foregroundStyle(Theme.textSecondary)
        }
        #endif
        Card(title: "Logistics headcount") {
            let n = state.participants.count
            LabeledContent("Attending members", value: "\(n)")
            let diets = Dictionary(grouping: state.participants.map { $0[.dietary].trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }, by: { $0.lowercased() })
            ForEach(diets.keys.sorted(), id: \.self) { k in LabeledContent(diets[k]!.first!, value: "\(diets[k]!.count)") }
        }
        .task(id: state.tour.campaignId) { if state.hostVisits.isEmpty && state.salesforceConnected { state.loadHostVisits() } }
    }
}

#if os(macOS)
struct HostListCard: View {
    @Environment(AppState.self) private var state
    let visit: HostVisit
    @State private var confirmSend = false
    @State private var showIds = false

    var body: some View {
        let draft = state.hostListDrafts[visit.id]
        Card(title: visit.organization.isEmpty ? visit.name : visit.organization) {
            HStack {
                Text(visit.statusLabel).font(.caption.bold())
                if let s = visit.visitStart { Text("Visit \(s.formatted(date: .abbreviated, time: .shortened))").font(.caption) }
                if let d = visit.listDeadline {
                    Text("List due \(d.formatted(date: .abbreviated, time: .omitted))").font(.caption.bold())
                        .foregroundStyle(d < Date() && draft?.sentAt == nil ? Theme.alertOnDark : Theme.textSecondary)
                }
                Spacer()
                if let u = state.salesforce.recordURL(visit.id) { Link("Opportunity", destination: u).font(.caption) }
            }
            HStack {
                Image(systemName: visit.recipientEmail.isEmpty ? "person.crop.circle.badge.exclamationmark" : "person.crop.circle")
                Text(visit.recipientEmail.isEmpty ? "No attendee list recipient set on the Opportunity" : "\(visit.recipientName) <\(visit.recipientEmail)>")
                    .foregroundStyle(visit.recipientEmail.isEmpty ? Theme.warnOnDark : .primary)
                Spacer()
                Button(draft == nil ? "Prepare list" : "Prepare again") { state.prepareHostList(visit) }
                    .glassButton()
                    .disabled(!state.salesforceConnected || state.tour.campaignId.isEmpty)
            }
            if let d = draft {
                Divider()
                Text("Form “\(d.file.title)” · sheet “\(d.template.sheetName)” · header row \(d.mapping.headerRow), \(d.participantCount) members from row \(d.mapping.firstDataRow) · columns mapped by \(d.mappingSource)")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
                ForEach(d.mapping.columns) { c in
                    HStack {
                        Text(c.column).font(.caption.monospaced()).frame(width: 26, alignment: .leading)
                        Text(c.header).frame(width: 230, alignment: .leading).lineLimit(1)
                        Picker("", selection: Binding(get: { c.source }, set: { state.updateMapping(visit.id, column: c.column, source: $0) })) {
                            ForEach(Array(ColumnSource.allChoices.enumerated()), id: \.offset) { _, src in Text(src.label).tag(src) }
                            if case .constant = c.source { Text(c.source.label).tag(c.source) }
                        }
                        .labelsHidden().frame(width: 200)
                        if c.countryFormat == .iso3 { Text("ISO3").font(.caption2).padding(3).background(.quaternary, in: Capsule()) }
                        if !c.allowedValues.isEmpty { Text("dropdown").font(.caption2).padding(3).background(.quaternary, in: Capsule()) }
                        Spacer()
                        if let p = state.participants.sorted(by: { $0[.lastName] < $1[.lastName] }).first {
                            let sample = XLSXTemplate.cellText(c, participant: p, index: 1, dateFormat: d.mapping.dateFormat)
                            Text(c.source == .field(.passportNumber) && !showIds ? String(repeating: "•", count: max(0, sample.count - 3)) + sample.suffix(3) : sample)
                                .font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        }
                    }
                }
                ForEach(d.missing, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warnOnDark).font(.caption) }
                HStack {
                    Toggle("Show ID numbers in preview", isOn: $showIds).font(.caption)
                    Spacer()
                    if let url = d.localURL { Button("Open filled form in Excel") { Platform.open(url) } }
                }
                TextField("Subject", text: Binding(get: { d.subject }, set: { state.hostListDrafts[visit.id]?.subject = $0 }))
                TextEditor(text: Binding(get: { d.body }, set: { state.hostListDrafts[visit.id]?.body = $0 }))
                    .frame(height: 140).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                HStack {
                    if let sent = d.sentAt { Label("Sent \(sent.formatted(date: .abbreviated, time: .shortened))", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.okOnDark) }
                    Spacer()
                    Button("Send to \(visit.recipientName.isEmpty ? "recipient" : visit.recipientName)") { confirmSend = true }
                        .glassButton(prominent: true)
                        .disabled(visit.recipientEmail.isEmpty || d.filled == nil || !state.googleConnected)
                }
            }
        }
        .confirmationDialog("Send the attendee list (\(draft?.participantCount ?? 0) members, incl. ID data) to \(visit.recipientEmail)?", isPresented: $confirmSend) {
            Button("Send via Gmail") { state.sendHostList(visit.id) }
        } message: { Text("The email is logged on the recipient and the Opportunity; each member gets a data-disclosure record.") }
    }
}
#endif

// MARK: - 5 Tour days

struct TourDayTools: View {
    @Environment(AppState.self) private var state
    var body: some View {
        Card(title: "Lists for the road") {
            Text("Attendance sheet per day for the attending members — loaded from the database if needed.").font(.caption).foregroundStyle(Theme.textSecondary)
            Button("Export attendance list") { state.exportTourLists() }
                .disabled(!state.salesforceConnected || state.tour.campaignId.isEmpty)
                .help(state.tour.campaignId.isEmpty ? "Select the tour's program first" : "Choose where to save the Excel file")
        }
        Card(title: "Today") {
            let today = state.tour.agenda.filter { Calendar.current.isDateInToday($0.start) }
            if today.isEmpty { Text("No agenda items today.").foregroundStyle(Theme.textSecondary) }
            ForEach(today) { i in HStack { Text(i.start.formatted(date: .omitted, time: .shortened)).frame(width: 60); Text(i.title).bold(); Text(i.location).foregroundStyle(Theme.textSecondary) } }
            Button("Post today's plan to the team chat…") {
                let lines = today.map { "• \($0.start.formatted(date: .omitted, time: .shortened)) \($0.title) – \($0.location)" }
                state.shareToTeam("*\(state.tour.name) – today*\n" + lines.joined(separator: "\n"))
            }.disabled(today.isEmpty)
        }
        if state.linkedInConfigured { LinkedInPostsCard() }
        #if os(macOS)
        if state.settings.whatsApp.enabled { WhatsAppGroupCard() }
        #endif
    }
}

/// The connected team member's LinkedIn posts about the tour, per tour day, with links to the posts. The same
/// posts are a source for the reports.
struct LinkedInPostsCard: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Card(title: "LinkedIn posts") {
            Text("Your posts during the tour, and posts from a week before to two months after it that mention the city, Fulbright, the study tour or a confirmed host. The reports use them as a source.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            HStack {
                Button(state.tourPostsFor == state.tour.campaignId ? "Reload posts" : "Load posts") { state.loadTourPosts() }
                    .disabled(!state.linkedInConnected || state.busy != nil)
                if !state.linkedInConnected { Text("Connect LinkedIn in Settings first.").font(.caption).foregroundStyle(Theme.textSecondary) }
                Spacer()
                if state.tourPostsFor == state.tour.campaignId, !state.linkedInPhotosFolderId.isEmpty,
                   let u = URL(string: DriveStructure.folderURL(state.linkedInPhotosFolderId)) {
                    Link("Pictures in Drive", destination: u).font(.caption)
                }
            }
            Text("Loading the posts also saves their pictures to “\(ReportPhotos.linkedInFolderName(program: state.tour.name))” in the tour folder; the reports pick those first.")
                .font(.caption).foregroundStyle(Theme.textTertiary)
            if state.tourPostsFor == state.tour.campaignId {
                if state.tourPosts.isEmpty { Text("No posts about this tour found.").foregroundStyle(Theme.textSecondary) }
                ForEach(Array(LinkedInPosts.byDay(state.tourPosts, start: state.tour.startDate, end: state.tour.endDate).enumerated()), id: \.offset) { _, group in
                    Text(group.label).font(.callout.bold()).padding(.top, 4)
                    ForEach(Array(group.posts.enumerated()), id: \.offset) { _, post in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                if let d = post.date { Text(d.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(Theme.textSecondary) }
                                if !post.mediaUrls.isEmpty {
                                    Label("\(post.mediaUrls.count)", systemImage: "photo").font(.caption).foregroundStyle(Theme.textSecondary)
                                        .help("\(post.mediaUrls.count) picture\(post.mediaUrls.count == 1 ? "" : "s")")
                                }
                                Spacer()
                                if let l = post.link, let u = URL(string: l) { Link("Open post", destination: u).font(.caption) }
                            }
                            if post.isRepost {
                                HStack(spacing: 4) {
                                    Label("Repost", systemImage: "arrow.2.squarepath").font(.callout)
                                    if let l = post.sharedUrl, let u = URL(string: l) { Link("original post", destination: u).font(.caption) }
                                }
                            } else {
                                Text(post.text).font(.callout).lineLimit(4)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
    }
}

// MARK: - 6 Wrap-up & data protection

struct WrapUpTools: View {
    @Environment(AppState.self) private var state
    @State private var confirmSF = false
    @State private var confirmFiles = false

    var body: some View {
        FeedbackFormCard()
        ReportCard()
        MailContactsCard()
        FollowUpCampaignsCard()
        if state.isSalesforceAdmin { OrgWideScrub() }
        Card(title: "Scrub passport data — this program") {
            Text("Clears the personal data below on every member of this tour's program (\(state.tour.campaignName)) in the database — whatever their attendance status, including cancelled — and deletes every exported list (on this Mac and in Google Drive). Each step is written to the audit log below.")
                .font(.callout).foregroundStyle(Theme.textSecondary)
            Text("Fields: " + ParticipantField.defaultScrub.map(\.label).joined(separator: ", "))
                .font(.callout.bold())
            HStack {
                // only after the tour: enabled from the day after the program's last day
                let tourOver = Date() >= (Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: state.tour.endDate)) ?? state.tour.endDate)
                Button("Clear fields in the database…") { confirmSF = true }
                    .buttonStyle(.borderedProminent).tint(Theme.usRed)
                    .disabled(!state.salesforceConnected || !tourOver)
                    .help(tourOver ? "Clears the fields listed above on all program members"
                                   : "Available from the day after the last day of the tour (\(state.tour.endDate.formatted(date: .abbreviated, time: .omitted)))")
                Button("Delete all exported files…") { confirmFiles = true }.tint(Theme.usRed)
            }
        }
        .confirmationDialog("Permanently clear \(ParticipantField.defaultScrub.count) fields on all members of \(state.tour.campaignName)?", isPresented: $confirmSF) {
            Button("Clear in the database", role: .destructive) { state.scrubSalesforce() }
        } message: { Text("This cannot be undone from the app.") }
        .confirmationDialog("Permanently delete all exported participant lists (local and Google Drive)?", isPresented: $confirmFiles) {
            Button("Delete files", role: .destructive) { state.deleteExports() }
        }
        Card(title: "Data-protection audit log") {
            if state.tour.scrubLog.isEmpty { Text("Nothing deleted yet.").foregroundStyle(Theme.textSecondary) }
            ForEach(state.tour.scrubLog) { e in
                HStack { Text(e.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).frame(width: 150, alignment: .leading); Text(e.action).bold(); Text("(\(e.count))"); Text(e.detail).foregroundStyle(Theme.textSecondary) }
            }
        }
    }
}

/// After the tour: campaigns for the campaign emails, each a child of the program.
struct FollowUpCampaignsCard: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Card(title: "Campaigns for the follow-up emails") {
            Text("Each campaign is created under this tour's program (\(state.tour.campaignName.isEmpty ? "not selected" : state.tour.campaignName)) and used to send a campaign email. Clicking again adds people who were added since; nobody is emailed by the app.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            row(.thankYou, detail: "Everyone on the host visits — contact roles of the opportunities and the attendee-list recipients (declined visits left out). Not the tour members.")
            Divider()
            row(.survey, detail: "The program members attending the tour — to send them the feedback survey. Adjust the feedback form to this tour before the email goes out.")
            if state.tour.feedbackFormId.isEmpty {
                Text("No feedback form linked yet — create or choose one above so its link can go into the survey email.")
                    .font(.caption).foregroundStyle(Theme.warnOnDark)
            }
        }
    }

    private func row(_ kind: FollowUpCampaign.Kind, detail: String) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title).bold()
                Text(detail).font(.caption).foregroundStyle(Theme.textSecondary)
                if let p = state.followUpCampaign(kind) {
                    HStack {
                        Label(p.name, systemImage: "checkmark.circle").font(.caption)
                        if let u = state.salesforce.recordURL(p.id) { Link("Open", destination: u).font(.caption) }
                    }
                }
            }
            Spacer()
            Button(state.followUpCampaign(kind) == nil ? "Create campaign" : "Update members") { state.createFollowUpCampaign(kind) }
                .disabled(!state.salesforceConnected || state.tour.campaignId.isEmpty || state.busy != nil)
                .fixedSize()
        }
    }
}

/// Admin-only: delete passport data on every member (Lead) in the org.
struct OrgWideScrub: View {
    @Environment(AppState.self) private var state
    private let fields = ParticipantField.defaultScrub
    @State private var confirmText = ""
    private let phrase = "DELETE ALL PASSPORT DATA"

    var body: some View {
        Card(title: "Administrator: delete passport data across the whole database") {
            Label("Visible because you are a database administrator (“Modify All Data”).", systemImage: "person.badge.key").font(.caption)
            Text("Clears \(fields.map(\.label).sorted().joined(separator: ", ")) on **every member in the database**, regardless of program. Converted members are read-only in the database and will be reported, not changed.")
                .font(.callout).foregroundStyle(Theme.textSecondary)
            HStack {
                TextField("Type \(phrase) to confirm", text: $confirmText)
                Button("Delete org-wide") { state.scrubOrgWide(); confirmText = "" }
                    .buttonStyle(.borderedProminent).tint(Theme.usRed)
                    .disabled(confirmText != phrase || fields.isEmpty)
            }
        }
    }
}

/// The Google Doc with confirmed facts the email assistant may use (shared across tours by default).
struct KnowledgeBaseCard: View {
    @Environment(AppState.self) private var state
    @State private var editing = false
    @State private var url = ""

    var body: some View {
        Card(title: "Knowledge base for the email assistant") {
            Text("Confirmed facts (meeting points, dress code, documents, costs …) the assistant may use when answering attendees. By default all programs share one document; a program can point to its own.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            HStack {
                if let u = URL(string: state.knowledgeBaseURL) { Link("Open knowledge base document", destination: u) }
                if state.knowledgeBaseURL != KnowledgeBase.defaultURL { Text("program-specific").font(.caption2).padding(3).background(.quaternary, in: Capsule()) }
                Spacer()
                Button("Reload") { Task { _ = await state.knowledgeBaseText(force: true) } }.disabled(!state.googleConnected)
                Button(editing ? "Cancel" : "Change…") { url = state.knowledgeBaseURL; editing.toggle() }
                    .disabled(!state.salesforceConnected || state.tour.campaignId.isEmpty)
            }
            if editing {
                HStack {
                    TextField("https://docs.google.com/document/d/…", text: $url)
                    Button("Use shared default") { url = KnowledgeBase.defaultURL }
                    Button("Save to program") { state.setKnowledgeBase(url: url); editing = false }
                }
            }
            Text(state.knowledgeBaseStatus).font(.caption).foregroundStyle(Theme.textSecondary)
        }
        .task(id: state.tour.campaignId) { _ = await state.knowledgeBaseText() }
    }
}

// MARK: - Feedback form and report

/// The tour's feedback form: create it from the template, share the link, read the responses.
struct FeedbackFormCard: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Card(title: "Feedback form") {
            Text("Each tour gets its own copy of the feedback form template in the tour folder — or choose an existing form below; the link is saved on the program in the database. Quotes are only used from attendees who agreed in the form to be quoted.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            if state.tour.feedbackFormId.isEmpty {
                HStack {
                    Button("Create feedback form") { state.createFeedbackForm() }
                        .disabled(!state.googleConnected || !state.salesforceConnected || state.tour.driveFolderId.isEmpty
                                  || state.feedbackFormTemplateId.isEmpty)
                    Spacer()
                }
                if state.feedbackFormTemplateId.isEmpty {
                    HStack {
                        Label("No feedback form template chosen yet.", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(Theme.warnOnDark)
                        Button("Choose in Settings…") { state.selection = .settings }.font(.caption)
                    }
                } else if state.tour.driveFolderId.isEmpty {
                    Text("Create the tour folder first (Setup phase).").font(.caption).foregroundStyle(Theme.textSecondary)
                }
            } else {
                let loaded = state.feedbackLoadedFor == state.tour.feedbackFormId
                let noResponses = !loaded || (state.feedbackSummary?.responseCount ?? 0) == 0
                if noResponses {
                    Label("Before sending: check the form. The app fills in the tour's details ({{city}}, {{tour}}, {{dates}} …) and one row or question per confirmed visit ({{visits}}, {{visit}}) — everything else is the template's text. Fill in again after more visits are confirmed.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(Theme.warnOnDark).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Fill tour into form") { state.updateFeedbackFormFromTour() }
                            .disabled(!state.googleConnected || state.busy != nil)
                            .help("Replaces the placeholders and the lists of visits and sessions — only while the form has no responses")
                        if let p = state.lastFormFill {
                            Text((p.filled + p.waiting.map { "open: \($0)" }).joined(separator: " · "))
                                .font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(2)
                        }
                        Spacer()
                    }
                }
                HStack {
                    if let u = URL(string: DriveStructure.formEditURL(state.tour.feedbackFormId)) { Link("Edit form", destination: u) }
                    if loaded, let r = state.feedbackForm?.responderURL, !r.isEmpty, let u = URL(string: r) {
                        Link("Open as attendee", destination: u)
                        Button("Copy link for attendees") { Platform.copy(r); state.flash("Link copied") }
                    }
                    Spacer()
                    Button(loaded ? "Reload responses" : "Load responses") { state.loadFeedback() }.disabled(!state.googleConnected)
                }
                if loaded, let s = state.feedbackSummary { FeedbackSummaryView(summary: s) }
            }
            LinkedFileRow(kind: .feedbackForm)
            LinkedFileRow(kind: .feedbackResponses)
        }
        .task(id: state.tour.feedbackFormId) {
            if !state.tour.feedbackFormId.isEmpty, state.googleConnected, state.feedbackLoadedFor != state.tour.feedbackFormId {
                state.loadFeedback()
            }
        }
    }
}

struct FeedbackSummaryView: View {
    let summary: Feedback.Summary

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(summary.responseCount) responses · \(summary.consented) agreed to be quoted (\(summary.named) with their name) · \(summary.quotes.count) quotable answers")
                .font(.callout.bold())
            if let p = summary.roles.publishQuote {
                Label("Quote question: “\(p.title)” — answering it is the consent; the name comes from the attendee with the collected email",
                      systemImage: "checkmark.shield").font(.caption)
            } else if let c = summary.roles.consent {
                Label("Consent question: “\(c.title)”", systemImage: "checkmark.shield").font(.caption)
            } else {
                Label("No consent question found — no quotes will be used. Check the question's wording or set feedbackConsentKeywords in the config file.",
                      systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Theme.warnOnDark)
            }
            if let n = summary.roles.name { Label("Name question: “\(n.title)”", systemImage: "person").font(.caption) }
            if !summary.roles.quoteSources.isEmpty {
                Label("Quotes from: " + summary.roles.quoteSources.map { "“\($0.title)”" }.joined(separator: ", "), systemImage: "quote.opening")
                    .font(.caption)
            }
            ForEach(summary.ratings, id: \.question) { r in
                HStack {
                    Text(r.question).font(.caption).lineLimit(1)
                    Spacer()
                    Text(String(format: "%.1f / %d", r.average, r.high)).font(.caption.monospacedDigit()).bold()
                }
            }
            if !summary.quotes.isEmpty {
                DisclosureGroup("Quotable answers (\(summary.quotes.count))") {
                    ForEach(summary.quotes) { q in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("“\(q.text)”").font(.callout).italic().textSelection(.enabled)
                            Text("— \(q.attribution ?? "anonymous") · \(q.question)").font(.caption).foregroundStyle(Theme.textSecondary)
                        }.padding(.vertical, 2)
                    }
                }.font(.caption)
            }
        }
    }
}

/// Report for the association (and for publications such as FRANKLY), drafted by the AI as a Google Doc.
struct ReportCard: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Card(title: "Report for the association") {
            Text("Two Google Docs from the report template, saved in the tour folder and linked on the program. **For publication** (Report External): an article about the tour — programme, visits, speakers, encounters — with only the quotes attendees agreed to publish, with their names; no figures. **Internal** (Report Internal): the same account of the tour, extended with the evaluation — figures, every answer in the form quoted anonymously, criticism and recommendations. Not for publication. A copy of the internal report with the sources as endnotes is saved next to it for checking.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            let blocked = !state.ai.isConfigured || !state.googleConnected || state.tour.driveFolderId.isEmpty
            Button("Draft report for publication") { state.draftReport() }
                .buttonStyle(.borderedProminent).tint(Theme.fbBlue).disabled(blocked)
            LinkedFileRow(kind: .report)
            Divider()
            Button("Draft internal report") { state.draftInternalReport() }
                .disabled(blocked || state.tour.feedbackFormId.isEmpty)
                .help(state.tour.feedbackFormId.isEmpty ? "Needs the tour's feedback form" : "Drafts the internal report and links it on the program")
            LinkedFileRow(kind: .internalReport)
            if !state.tour.internalReportSourcesDocId.isEmpty, let u = URL(string: DriveStructure.docURL(state.tour.internalReportSourcesDocId)) {
                HStack(spacing: 6) {
                    Image(systemName: "list.number").foregroundStyle(Theme.textSecondary)
                    Link("Internal report with sources (for checking)", destination: u).font(.caption)
                }
                .help("The same internal report with numbered references to the material each statement rests on. Not linked on the program.")
            }
            Text("Drafted with \(state.settings.aiProvider.rawValue). Only visits that are Closed Won in the database are used. The internal report sends every free-text answer (without names or emails) to the AI; both send your LinkedIn posts about the tour if LinkedIn is connected.")
                .font(.caption2).foregroundStyle(Theme.textSecondary)
            if state.tour.feedbackFormId.isEmpty {
                Text("No feedback form for this tour — the report for publication will be written without feedback and quotes; the internal report needs the form.").font(.caption).foregroundStyle(Theme.textSecondary)
            }
        }
    }
}


// MARK: - Linking Google files on the program

/// Shows the linked file (responses sheet / report document) and lets the user choose one from their recent Google files.
struct LinkedFileRow: View {
    @Environment(AppState.self) private var state
    let kind: DriveStructure.LinkedFile
    @State private var choosing = false

    var body: some View {
        let id = state.linkedFileId(kind)
        let field = SFMap[kind.mappingKey]
        let notDeployed = state.storageMissingFields.contains("Campaign.\(field)")
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: kind == .feedbackForm ? "list.bullet.clipboard" : kind == .feedbackResponses ? "tablecells"
                      : kind == .internalReport ? "lock.doc" : "doc.richtext")
                Text(kind.title).font(.callout.bold())
                if !id.isEmpty, let u = URL(string: kind.url(id)) {
                    Link("Open", destination: u)
                } else {
                    Text("not linked").font(.caption).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                Button(id.isEmpty ? "Choose from recent files…" : "Change…") { choosing = true }
                    .disabled(!state.googleConnected || !state.salesforceConnected || state.tour.campaignId.isEmpty || notDeployed)
                if !id.isEmpty {
                    Button { state.linkFile(kind, nil) } label: { Image(systemName: "link.badge.minus") }
                        .buttonStyle(.plain).help("Remove the link from the program (the file itself stays)")
                        .disabled(!state.salesforceConnected || notDeployed)
                }
            }
            if notDeployed {
                Text("The field \(field) is not deployed yet — deploy the metadata package (salesforce/deploy.sh).")
                    .font(.caption).foregroundStyle(Theme.warnOnDark)
            }
        }
        .sheet(isPresented: $choosing) { DriveFilePicker(kind: kind) }
    }
}

/// The user's recent Google Sheets or Docs, searchable by name; choosing one links it on the program.
struct DriveFilePicker: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let kind: DriveStructure.LinkedFile
    /// Set to use the picker for something other than linking on the program (e.g. choosing a template).
    var heading: String? = nil
    var explanation: String? = nil
    var actionTitle = "Link to program"
    var currentId: String? = nil
    var onPick: ((DriveStructure.DriveFile) -> Void)? = nil
    @State private var query = ""
    @State private var files: [DriveStructure.DriveFile] = []
    @State private var selection: String?
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(heading ?? "Link \(kind.title.lowercased())").font(.title2.bold())
            Text(explanation ?? "Recently used \(kind == .feedbackForm ? "Google Forms" : kind == .feedbackResponses ? "Google Sheets" : "Google Docs") of your Google account, newest first. The link is saved on the program “\(state.tour.name)” for the whole team.")
                .font(.callout).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            TextField("Search by name", text: $query).textFieldStyle(.roundedBorder)
            ZStack {
                List(files, selection: $selection) { f in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(f.name).lineLimit(1)
                        Text([f.owner, (f.viewedByMe ?? f.modified).map { "used \($0.formatted(date: .abbreviated, time: .shortened))" }]
                                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(Theme.textSecondary)
                    }
                    .tag(f.id)
                    .contextMenu {
                        if let u = URL(string: f.url) { Link("Open in browser", destination: u) }
                    }
                }
                if loading { ProgressView() }
                else if let error { Text(error).foregroundStyle(Theme.alertOnDark).padding() }
                else if files.isEmpty { Text("No files found").foregroundStyle(Theme.textSecondary) }
            }
            .frame(minHeight: 280)
            HStack {
                if let f = files.first(where: { $0.id == selection }), let u = URL(string: f.url) {
                    Link("Open selected", destination: u)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(actionTitle) {
                    if let f = files.first(where: { $0.id == selection }) {
                        if let onPick { onPick(f) } else { state.linkFile(kind, f) }
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection == nil)
            }
        }
        .padding(20)
        .frame(width: 560, height: 520)
        .task(id: query) {
            // short pause so typing does not send a request per key
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(350)) }
            guard !Task.isCancelled else { return }
            loading = true; error = nil
            defer { loading = false }
            do {
                files = try await state.recentFiles(for: kind, nameContains: query)
                if selection == nil { selection = files.first { $0.id == (currentId ?? state.linkedFileId(kind)) }?.id }
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

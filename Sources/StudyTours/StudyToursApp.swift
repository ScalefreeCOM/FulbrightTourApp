import SwiftUI
#if os(macOS)
import AppKit
#endif
import StudyToursCore

@main
struct StudyToursApp: App {
    @State private var state: AppState
    #if os(macOS)
    @State private var bill: BillSession
    #endif

    init() {
        #if os(macOS)
        // snapshot runs never touch the real secrets (no Keychain prompt, no connections)
        if CommandLine.arguments.contains("--bill-snapshot") { Keychain.useSeparateService("org.fulbright.studytours.snapshot") }
        // README screenshots (public): signed out, no saved tour, no local data — never real records on screen
        if CommandLine.arguments.contains("--capture") {
            Keychain.useSeparateService("org.fulbright.studytours.capture")
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("StudyToursCapture-\(UUID().uuidString)")
            Store.directoryOverride = tmp
        }
        #endif
        let s = AppState()
        _state = State(initialValue: s)
        #if os(macOS)
        _bill = State(initialValue: BillSession(app: s))
        #endif
        #if os(macOS)
        // Needed when launched via `swift run` (no app bundle): become a regular foreground app.
        NSApplication.shared.setActivationPolicy(.regular)
        #endif
    }

    var body: some Scene {
        WindowGroup("Fulbright Study Tours") {
            ContentView()
                .environment(state)
                #if os(macOS)
                .environment(bill)
                #endif
                #if os(macOS)
                .frame(minWidth: 1240, minHeight: 760)
                #endif
                .preferredColorScheme(.dark)
                .readableText()
                // fulbright-tours://open?screen=…&program=… (from the Google Apps Script web app): show a screen / program
                .onOpenURL { url in
                    guard let link = DeepLink.parse(url) else { return }
                    state.open(link)
                    #if os(macOS)
                    NSApp.activate(ignoringOtherApps: true)
                    #endif
                }
                .onAppear {
                    #if os(macOS)
                    NSApp.activate(ignoringOtherApps: true)
                    Snapshot.runIfRequested(state)
                    // web remote control: listens while the app runs (not for screenshot runs)
                    if !Snapshot.active && !CommandLine.arguments.contains("--capture") { RemoteControl.shared.apply(state) }
                    #endif
                    Task { await state.refreshMetrics() }
                    if state.salesforceConnected { state.loadPrograms() }
                }
        }
        #if os(macOS)
        // a link reuses the open window instead of opening a second one
        .handlesExternalEvents(matching: ["*"])
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .newItem) {
                Button("New Study Tour…") { state.showNewProgram = true }.keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(!state.salesforceConnected)
                Button("Copy Study Tour…") { state.showCopyProgram = true }
                    .disabled(!state.salesforceConnected)
            }
            CommandMenu("Bill") {
                Button("Ask Bill") { state.selection = .bill; NSApp.activate(ignoringOtherApps: true) }
                    .keyboardShortcut("b", modifiers: [.command, .shift])
            }
            CommandMenu("Tour") {
                Button("Scan Inbox") { state.refreshInbox() }.keyboardShortcut("r")
                Button("Sync Calendar & Agenda") { state.syncAgenda() }.keyboardShortcut("s", modifiers: [.command, .shift])
                Button("Post Team Status to Chat…") { state.shareToTeam(Assistant.teamDigest(state.tour)) }
            }
        }
        #endif
        #if os(macOS)
        Settings {
            SettingsView().environment(state).frame(width: 720, height: 560).preferredColorScheme(.dark).readableText()
        }
        #endif
    }
}

/// Layout: full-window artwork · glass navigation (left) · content (center) · monitoring (right) · partner footer.
struct ContentView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        ZStack {
            #if os(macOS)
            Color.clear.frame(width: 0, height: 0).onAppear {
                if let u = Snapshot.billSnapshotURL { Snapshot.captureBill(to: u) { state.selection = .bill } }
            }
            #endif
            AppBackground()
            VStack(spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    Sidebar().frame(width: 250)
                        #if os(macOS)
                        .padding(.top, 20)      // only here: room for the window buttons (hidden title bar)
                        #endif
                    ZStack(alignment: .bottom) {
                        DetailRouter().frame(maxWidth: .infinity, maxHeight: .infinity)
                        StatusBar()
                    }
                    VStack(spacing: 12) {
                        MonitoringPanel().frame(maxHeight: .infinity)
                        TeamChatPanel().frame(height: 330)
                    }
                    .frame(width: 270)
                }
                PartnerFooter()
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 12)
            #if os(macOS)
            // the hidden title bar still counts as safe area: use it, so the panels start at the top
            .ignoresSafeArea(.container, edges: .top)
            #endif
        }
    }
}

struct DetailRouter: View {
    @Environment(AppState.self) private var state
    var body: some View {
        switch state.selection ?? .overview {
        case .overview: OverviewView()
        case .phase(let p): PhaseView(phase: p)
        case .agenda: AgendaView()
        case .inbox: InboxView()
        case .bill:
            #if os(macOS)
            BillView().glassPanel(cornerRadius: 22)
            #else
            OverviewView()
            #endif
        case .settings: SettingsView().glassPanel(cornerRadius: 22)
        }
    }
}

struct StatusBar: View {
    @Environment(AppState.self) private var state
    var body: some View {
        VStack(spacing: 6) {
            if let b = state.busy {
                HStack { ProgressView().controlSize(.small); Text(b) }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .glassPanel(cornerRadius: 20)
            }
            if state.salesforceConnected && !state.schemaReport.isComplete && !state.schemaWarningDismissed {
                SchemaWarningBanner()
            }
            if let e = state.lastError {
                // solid background: error text must stay readable on any artwork behind it
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.title3)
                    Text(e).lineLimit(8).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if state.salesforceProblem != nil && state.salesforceConnected {
                        Button("Reconnect") { state.reconnectSalesforce() }
                            .buttonStyle(.borderedProminent).tint(.white.opacity(0.25)).fixedSize()
                    }
                    Button { state.lastError = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("Dismiss")
                }
                .foregroundStyle(.white, Theme.textSecondary, Theme.textTertiary)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .frame(maxWidth: 640, alignment: .leading)
                .background(Color(red: 0.42, green: 0.05, blue: 0.09), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.25)))
                .shadow(radius: 8, y: 2)
            }
            if let t = state.toast {
                Label(t, systemImage: "checkmark.circle.fill")
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .glassPanel(cornerRadius: 20)
            }
        }
        .padding(.bottom, 14)
        .animation(.default, value: state.busy)
        .animation(.default, value: state.toast)
    }
}

// MARK: - Left: navigation

struct Sidebar: View {
    @Environment(AppState.self) private var state

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "star.fill")
                Text("STUDY TOURS").font(.system(size: 13, weight: .heavy)).kerning(2)
            }
            .padding(.horizontal, 12).padding(.top, 14)

            ProgramSelector().padding(.horizontal, 8).padding(.vertical, 8)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    NavRow(title: "Overview", icon: "house", item: .overview)
                    NavRow(title: "Agenda & Calendar", icon: "calendar", item: .agenda)
                    NavRow(title: "Inbox", icon: "tray.full", item: .inbox,
                           badge: state.inbox.filter { $0.important && !$0.answered && $0.identity.kind == .attendee }.count)

                    Text("PHASES").font(.caption.bold()).kerning(1.5).opacity(0.85)
                        .padding(.horizontal, 12).padding(.top, 14).padding(.bottom, 4)
                    ForEach(PhaseID.allCases) { p in
                        NavRow(title: p.shortTitle, number: p.rawValue, item: .phase(p), progress: state.tour.progress(p))
                    }
                    Divider().padding(.vertical, 10).padding(.horizontal, 12)
                    #if os(macOS)
                    AskBillRow()
                    #endif
                    NavRow(title: "Settings", icon: "gearshape", item: .settings)
                }
                .padding(.horizontal, 6)
            }
        }
        .foregroundStyle(.white, Theme.textSecondary, Theme.textTertiary)
        .frame(maxHeight: .infinity, alignment: .top)
        .glassPanel(cornerRadius: 22)
        .sheet(isPresented: Binding(get: { state.showNewProgram }, set: { state.showNewProgram = $0 })) { NewProgramSheet() }
        .sheet(isPresented: Binding(get: { state.showCopyProgram }, set: { state.showCopyProgram = $0 })) { CopyProgramSheet() }
    }
}

/// Links the tour to its Salesforce program (Campaign). Members of that program are the tour's attendees.
struct ProgramSelector: View {
    @Environment(AppState.self) private var state

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !state.salesforceConnected {
                Text(state.tourTitle).font(.callout).padding(.horizontal, 4)
                Button { state.selection = .settings } label: {
                    Label("Connect the database…", systemImage: "link").frame(maxWidth: .infinity)
                }
                .glassButton()
            } else {
                HStack(spacing: 6) {
                    Picker("", selection: Binding(
                        get: { state.tour.campaignId },
                        set: { id in state.selectProgram(id: id, name: state.programsInOrg.first { $0.id == id }?.name ?? "") })) {
                        Text(state.programsInOrg.isEmpty ? (state.salesforceProblem != nil ? "Not reachable" : "Loading programs…") : "Choose program…").tag("")
                        // keep the linked program selectable even if it is no longer active
                        if !state.tour.campaignId.isEmpty, !state.programsInOrg.contains(where: { $0.id == state.tour.campaignId }) {
                            Text(state.tour.campaignName).tag(state.tour.campaignId)
                        }
                        ForEach(state.programsInOrg, id: \.id) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden()
                    Button { state.reloadSalesforce() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.plain).help("Reload from the database: programs, host visits and contacts")
                    if !state.tour.campaignId.isEmpty, let u = state.salesforce.recordURL(state.tour.campaignId) {
                        Link(destination: u) { Image(systemName: "arrow.up.right.square") }.help("Open program in the database")
                    }
                }
                if state.salesforceProblem != nil {
                    Button { state.reconnectSalesforce() } label: {
                        Label("Database not reachable — Reconnect", systemImage: "arrow.triangle.2.circlepath").frame(maxWidth: .infinity)
                    }
                    .glassButton()
                    .help(state.salesforceProblem ?? "")
                }
                HStack {
                    Image(systemName: state.storageMissingFields.isEmpty ? "icloud.and.arrow.up" : "exclamationmark.icloud")
                    Text(state.storageMissingFields.isEmpty ? state.syncStatus : "\(state.storageMissingFields.count) database fields missing")
                        .lineLimit(1)
                        .onTapGesture { state.schemaWarningDismissed = false }
                    Spacer()
                    Button("New…") { state.showNewProgram = true }.buttonStyle(.plain).font(.caption.bold())
                        .help("Create a new study tour (program)")
                    Button("Copy…") { state.showCopyProgram = true }.buttonStyle(.plain).font(.caption.bold())
                        .disabled(!state.salesforceConnected)
                        .help("New study tour based on an earlier one (e.g. the same city next year)")
                }
                .font(.caption2).opacity(0.8).padding(.horizontal, 4)
                .help(state.storageMissingFields.isEmpty ? "Tour data lives in the database (program, checklist, host visits) and is shared with the team"
                      : "Missing: " + state.storageMissingFields.joined(separator: ", ") + " — click to show the warning")
            }
        }
    }
}

struct NavRow: View {
    @Environment(AppState.self) private var state
    let title: String
    var icon: String? = nil
    var number: Int? = nil
    let item: SidebarItem
    var badge: Int = 0
    var progress: Double? = nil

    var body: some View {
        let selected = (state.selection ?? .overview) == item
        Button { state.selection = item } label: {
            HStack(spacing: 10) {
                if let n = number {
                    Text("\(n)").font(.caption.monospacedDigit().bold())
                        .frame(width: 20, height: 20)
                        .background(Circle().fill((progress ?? 0) >= 1 ? Theme.usRed : .white.opacity(0.18)))
                } else if let icon {
                    Image(systemName: icon).frame(width: 20)
                }
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
                if badge > 0 {
                    Text("\(badge)").font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Theme.usRed))
                }
                if let progress { Text("\(Int(progress * 100))%").font(.caption2).opacity(0.9) }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(selected ? Theme.fbMid.opacity(0.75) : .clear))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Right: monitoring

struct MonitoringPanel: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let tour = state.tour
        let today = Calendar.current.startOfDay(for: Date())
        let overdue = tour.tasks.filter { !$0.done && tour.dueDate($0) < today }.count
        let important = state.inbox.filter { $0.important && !$0.answered && $0.identity.kind != .official }.count
        let drafts = state.inbox.filter { $0.draft != nil && !$0.answered && $0.identity.kind != .team }.count
        // VIPs first, then newest
        let officials = state.inbox.filter { $0.identity.kind == .official && $0.message.labelIds.contains("INBOX") }
            .sorted { ($0.identity.record?.vip == true ? 1 : 0, $0.message.date) > ($1.identity.record?.vip == true ? 1 : 0, $1.message.date) }
        let proposals = state.inbox.filter { $0.proposal != nil }.count
        let errors = state.report?.issues.filter { $0.severity == .error }.count
        let passportIssues = state.report?.issues.filter { $0.field?.isPassportData == true }.count
        let confirmed = tour.hosts.filter { $0.status == .confirmed || $0.status == .submitted }.count
        let days = Calendar.current.dateComponents([.day], from: today, to: Calendar.current.startOfDay(for: tour.startDate)).day ?? 0
        let next = tour.agenda.filter { $0.start > Date() }.min { $0.start < $1.start }

        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("At a Glance").font(Theme.font(17, .semibold))
                    Spacer()
                    Button { state.refreshAll() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.plain).help("Refresh the numbers, host visits and their contacts")
                }
                Metric(icon: "calendar.badge.clock", label: days > 0 ? "Days until tour" : days == 0 ? "Tour starts today" : "Days since start",
                       value: "\(abs(days))", tint: Theme.fbCyan)

                // tiles with nothing to report (0, or not loaded yet) are hidden
                let tiles: [Metric] = [
                    Metric(icon: "envelope.badge", label: "Unread mails", value: state.unreadCount.map(String.init) ?? "–",
                           tint: Theme.fbMid) { state.selection = .inbox },
                    Metric(icon: "exclamationmark.bubble", label: "Important", value: "\(important)",
                           tint: important > 0 ? Theme.usRed : Theme.fbMid) { state.selection = .inbox },
                    Metric(icon: "person.3", label: "Attendees", value: state.memberCount.map(String.init) ?? (state.participants.isEmpty ? "–" : "\(state.participants.count)"),
                           tint: Theme.fbMid) { state.selection = .phase(.registration) },
                    Metric(icon: "building.columns", label: "Hosts confirmed", value: tour.hosts.isEmpty ? "0" : "\(confirmed)/\(tour.hosts.count)",
                           tint: Theme.fbMid) { state.selection = .phase(.outreach) },
                    Metric(icon: "xmark.octagon", label: "Data errors", value: errors.map(String.init) ?? "–",
                           tint: (errors ?? 0) > 0 ? Theme.usRed : Theme.fbMid) { state.selection = .phase(.registration) },
                    Metric(icon: "person.crop.rectangle.badge.xmark", label: "Passport incomplete",
                           value: state.incompletePassports.map(String.init) ?? "–",
                           tint: (state.incompletePassports ?? 0) > 0 ? Theme.usRed : Theme.fbMid) { state.selection = .phase(.registration) },
                    Metric(icon: "person.text.rectangle", label: "Passport issues", value: passportIssues.map(String.init) ?? "–",
                           tint: (passportIssues ?? 0) > 0 ? .orange : Theme.fbMid) { state.selection = .phase(.registration) },
                    Metric(icon: "checklist", label: "Overdue tasks", value: "\(overdue)",
                           tint: overdue > 0 ? Theme.usRed : Theme.fbMid),
                    Metric(icon: "person.badge.plus", label: "New contacts", value: "\(proposals)",
                           tint: proposals > 0 ? .orange : Theme.fbMid) { state.selection = .inbox },
                    Metric(icon: "building.columns.fill", label: "Officials' mails", value: "\(officials.count)",
                           tint: officials.isEmpty ? Theme.fbMid : Theme.usRed),
                    Metric(icon: "square.and.pencil", label: "Drafts to review", value: "\(drafts)",
                           tint: drafts > 0 ? .orange : Theme.fbMid) { state.selection = .inbox },
                    Metric(icon: "calendar", label: "Agenda items", value: "\(tour.agenda.count)", tint: Theme.fbMid) { state.selection = .agenda },
                ].filter { $0.value != "0" && $0.value != "–" }
                if !tiles.isEmpty {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                        ForEach(tiles, id: \.label) { $0 }
                    }
                }

                if !officials.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Officials & assistants (\(officials.count))", systemImage: "building.columns")
                            .font(.caption.bold())
                        ForEach(officials.prefix(6)) { o in
                            Button { state.inboxSelection = o.id; state.selection = .inbox } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 4) {
                                        if o.identity.record?.vip == true { VIPBadge() }
                                        Text(o.message.subject).font(.callout).lineLimit(1)
                                    }
                                    Text("\(o.message.fromName) · \(o.message.date.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption2).opacity(0.75)
                                }
                            }
                            .buttonStyle(.plain).foregroundStyle(.white)
                            .help("Open in the Inbox to read and reply")
                        }
                    }
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .insetPanel(cornerRadius: 14, tint: Theme.usRed.opacity(0.4))
                }

                if let next {
                    VStack(alignment: .leading, spacing: 3) {
                        Label("Next on the agenda", systemImage: "clock").font(.caption).opacity(0.9)
                        Text(next.title).font(.callout.bold()).lineLimit(2)
                        Text(next.start.formatted(.dateTime.weekday(.abbreviated).day().month().hour().minute())).font(.caption).opacity(0.8)
                    }
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .insetPanel(cornerRadius: 14)
                }

            }
            .padding(14)
        }
        .foregroundStyle(.white, Theme.textSecondary, Theme.textTertiary)
        .glassPanel(cornerRadius: 22)
    }
}

struct Metric: View {
    let icon: String
    let label: String
    let value: String
    var tint: Color = Theme.fbMid
    var action: (() -> Void)? = nil

    var body: some View {
        if let action {
            Button(action: action) { tile }.buttonStyle(.plain)
        } else {
            tile   // informational only — not a disabled (greyed-out) button
        }
    }

    private var tile: some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: icon).font(.caption).opacity(0.85)
            Text(value).font(Theme.font(24, .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(.caption2).lineLimit(1)
        }
        .foregroundStyle(.white, Theme.textSecondary, Theme.textTertiary)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .insetPanel(cornerRadius: 14, tint: tint.opacity(0.3))
    }
}

/// Compact connection status for the footer: dot + name, details on hover; click opens Settings.
struct ConnectionDot: View {
    @Environment(AppState.self) private var state
    let name: String
    let on: Bool
    var detail: String? = nil
    /// Signed in but not reachable: orange dot, click runs `reconnect`.
    var problem: String? = nil
    var reconnect: (() -> Void)? = nil
    var body: some View {
        Button { if on, problem != nil, let reconnect { reconnect() } else { state.selection = .settings } } label: {
            HStack(spacing: 4) {
                Circle().fill(!on ? Color.gray : problem != nil ? Color.orange : Color.green).frame(width: 6, height: 6)
                Text(name).font(.system(size: 9.5, weight: .medium))
            }
            .frame(height: 12)
            .foregroundStyle(.white.opacity(on ? 0.95 : 0.78))
        }
        .buttonStyle(.plain)
        .help(!on ? "\(name): not set up — click to open Settings"
              : problem != nil ? "\(name): connection problem — click to reconnect (\(problem!))"
              : "\(name): connected\(detail.map { " · " + $0 } ?? "")")
    }
}

// MARK: - Footer: partner logos

struct PartnerFooter: View {
    @Environment(AppState.self) private var state
    var body: some View {
        HStack(spacing: 14) {
            // connection status — stacked, compact
            VStack(alignment: .leading, spacing: 0) {
                ConnectionDot(name: "Salesforce", on: state.salesforceConnected,
                              problem: state.salesforceProblem, reconnect: { state.reconnectSalesforce() })
                ConnectionDot(name: "Google", on: state.googleConnected,
                              detail: state.lastScan.map { "inbox scanned \($0.formatted(date: .omitted, time: .shortened))" })
                ConnectionDot(name: state.settings.aiProvider.rawValue, on: state.geminiConfigured)
            }
            .padding(.trailing, 6)
            #if os(macOS)
            WebRemoteAddress()
            #endif
            Divider().frame(height: 22).overlay(.white.opacity(0.3))
            Text("A cooperation of").font(.caption).foregroundStyle(.white.opacity(0.9))
            ForEach(Partner.allCases) { p in
                PartnerLogo(partner: p, height: 30, white: true)
                    .padding(.horizontal, 6)
                    .help(p.name)
            }
            Spacer()
            // App and Salesforce backend are built and maintained by Scalefree
            let sponsored = state.geminiSponsored
            let tokens = state.geminiTokensUsed.formatted(.number.notation(.compactName))
            if !sponsored && state.geminiConfigured {
                // someone else's key: say so, separate from the Scalefree credit
                Text("Custom \(state.settings.aiProvider.rawValue) AI key applied · \(tokens) tokens used").font(.caption).foregroundStyle(Theme.textSecondary)
                    .padding(.trailing, 10)
                    .help("\(state.geminiTokensUsed.formatted()) AI tokens used on this Mac")
            }
            HStack(spacing: 8) {
                VStack(alignment: .trailing, spacing: 1) {
                    Text("Created and maintained by")
                    if sponsored {
                        Text("\(tokens) AI tokens sponsored by")
                            .help("\(state.geminiTokensUsed.formatted()) AI tokens used on this Mac")
                    }
                }
                .font(.caption).foregroundStyle(.white.opacity(0.8))
                if let sf = BrandImage.load("scalefree-white", trimWhitespace: false) {
                    SharpLogo(image: sf, key: "scalefree-white", height: 34)
                        .accessibilityLabel("Scalefree")
                } else {
                    Text("Scalefree").font(.caption.bold()).foregroundStyle(.white)
                }
            }
            .help("Fulbright Study Tours app and database backend by Scalefree")
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .glassPanel(cornerRadius: 18)
    }
}

#if os(macOS)
/// Footer: address of the web remote control with a copy button (hover shows other addresses and the fingerprint).
struct WebRemoteAddress: View {
    @Environment(AppState.self) private var state
    @State private var copied = false
    private var remote: RemoteControl { .shared }

    var body: some View {
        if let url = remote.url {
            HStack(spacing: 6) {
                Image(systemName: "globe").font(.caption)
                Text(url).font(.system(size: 11, weight: .medium).monospaced()).textSelection(.enabled)
                Button {
                    Platform.copy(url)
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(2)); copied = false }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.caption).frame(width: 14)
                }
                .buttonStyle(.plain)
                .help("Copy the address")
            }
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Capsule().fill(.white.opacity(0.1)))
            .help(help)
        } else if remote.status.hasPrefix("Could not") {
            Button { state.selection = .settings } label: {
                Label("Web remote off", systemImage: "globe").font(.caption)
            }
            .buttonStyle(.plain).foregroundStyle(Theme.warnOnDark)
            .help(remote.status)
        }
    }

    private var help: String {
        var s = "Web remote control: open this address in a browser on a device in the same network and sign in with "
            + "the Mac user's name (\(MacAccount.shortName)) and password."
        if !remote.alternativeURLs.isEmpty { s += "\nAlso reachable at: " + remote.alternativeURLs.joined(separator: ", ") }
        s += "\nThe browser warns about the certificate once. Its SHA-256 fingerprint must be:\n\(remote.fingerprint)"
        if remote.signedInBrowsers > 0 { s += "\n\(remote.signedInBrowsers) browser session(s) signed in." }
        return s
    }
}

/// Debug helper: `StudyTours --snapshot <dir>` renders each main screen to PNG and quits.
enum Snapshot {
    static let active = CommandLine.arguments.contains("--snapshot") || CommandLine.arguments.contains("--bill-snapshot")

    /// `--bill-snapshot <file.png>`: shows Bill in the center pane, saves a picture of it and quits (no chat is sent).
    static var billSnapshotURL: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--bill-snapshot"), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }

    @MainActor static func captureBill(to url: URL, open: () -> Void) {
        open()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            if let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.height > 300 }),
               let v = w.contentView,
               let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
            }
            NSApp.terminate(nil)
        }
    }
    @MainActor static func runIfRequested(_ state: AppState) {
        let args = CommandLine.arguments
        // `--capture <dir>`: like --snapshot, but photographs the real window with screencapture,
        // so Liquid Glass is rendered (used for the README screenshots).
        if let i = args.firstIndex(of: "--capture"), i + 1 < args.count {
            let dir = URL(fileURLWithPath: args[i + 1])
            let screens: [(String, SidebarItem)] = [("overview", .overview), ("host-outreach", .phase(.outreach)),
                                                    ("registration", .phase(.registration)), ("host-lists", .phase(.submissions)),
                                                    ("agenda", .agenda), ("wrap-up", .phase(.wrapup)), ("bill", .bill)]
            Task { @MainActor in
                for (name, item) in screens {
                    state.selection = item
                    try? await Task.sleep(for: .seconds(2))
                    guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.height > 300 }) else { continue }
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    p.arguments = ["-x", "-o", "-l", "\(w.windowNumber)", dir.appendingPathComponent("\(name).png").path]
                    try? p.run(); p.waitUntilExit()
                }
                NSApp.terminate(nil)
            }
            return
        }
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return }
        let dir = URL(fileURLWithPath: args[i + 1])
        let screens: [(String, SidebarItem)] = [("overview", .overview), ("registration", .phase(.registration)),
                                                ("submissions", .phase(.submissions)), ("agenda", .agenda), ("inbox", .inbox)]
        Task { @MainActor in
            for (name, item) in screens {
                state.selection = item
                try? await Task.sleep(for: .seconds(1.5))
                guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }), let v = w.contentView,
                      let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name).png"))
            }
            NSApp.terminate(nil)
        }
    }
}
#endif

struct NewProgramSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var nameEdited = false
    @State private var city = ""
    @State private var start = Calendar.current.date(byAdding: .day, value: 120, to: Date())!
    @State private var end = Calendar.current.date(byAdding: .day, value: 123, to: Date())!

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New study tour").font(.title2.bold())
            Text("Creates a program in the database. The whole team sees it in the program list.")
                .font(.callout).foregroundStyle(Theme.textSecondary)
            Form {
                TextField("City / region", text: $city)
                DatePicker("Start", selection: $start, displayedComponents: .date)
                DatePicker("End", selection: $end, in: start..., displayedComponents: .date)
                TextField("Program name", text: Binding(get: { nameEdited ? name : suggested }, set: { name = $0; nameEdited = true }))
                Text("The program name is the tour's title everywhere.").font(.caption).foregroundStyle(Theme.textSecondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create program") { state.createProgramTour(name: finalName, start: start, end: end, city: city); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(finalName.trimmingCharacters(in: .whitespaces).isEmpty || city.isEmpty)
            }
        }
        .padding(20).frame(width: 460)
    }

    /// "Study Tour <City> <Year>" — follows city and start date until edited by hand.
    private var suggested: String {
        let year = Calendar.current.component(.year, from: start)
        let c = city.trimmingCharacters(in: .whitespaces)
        return c.isEmpty ? "Study Tour \(year)" : "Study Tour \(c) \(year)"
    }
    private var finalName: String { nameEdited ? name : suggested }
}

/// New tour based on an earlier one: program and host visits (with contacts) are copied; attendees and documents not.
struct CopyProgramSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var sourceId = ""
    @State private var sourceName = ""
    @State private var name = ""
    @State private var nameEdited = false
    @State private var start = Date()
    @State private var end = Date()
    @State private var preview: ProgramCopy.Preview?
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Copy study tour").font(.title2.bold())
            Text("Starts a new tour from an earlier one — typically the same city next year.")
                .font(.callout).foregroundStyle(Theme.textSecondary)
            Form {
                Picker("Copy from", selection: $sourceId) {
                    Text("Choose…").tag("")
                    ForEach(state.programsInOrg, id: \.id) { p in Text(p.name).tag(p.id) }
                }
                DatePicker("Start", selection: $start, displayedComponents: .date)
                DatePicker("End", selection: $end, in: start..., displayedComponents: .date)
                TextField("New program name", text: Binding(get: { finalName }, set: { name = $0; nameEdited = true }))
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    if loading { ProgressView().controlSize(.small) }
                    else if let error { Text(error).foregroundStyle(Theme.alertOnDark).font(.caption) }
                    else if let p = preview {
                        Label("Program fields (city, type, owner, budget …) — without its documents", systemImage: "checkmark.circle")
                        Label("\(p.visits) host visits\(p.declined > 0 ? ", incl. \(p.declined) declined" : "") — stage reset to “\(SFMap["hostVisit.stageIdentified"])”, visit times, list deadlines and checkboxes cleared, last year's stage noted in the description",
                              systemImage: "checkmark.circle")
                        Label("\(p.contactRoles) contacts on the visits", systemImage: "checkmark.circle")
                        if !p.memberStatuses.isEmpty {
                            Label("Member statuses: " + p.memberStatuses.joined(separator: ", "), systemImage: "checkmark.circle")
                        }
                        Label("Not copied: attendees, files\(p.files > 0 ? " (\(p.files) on the visits)" : ""), Drive folder, agenda, feedback form, responses, report, checklist, follow-up campaigns",
                              systemImage: "xmark.circle").foregroundStyle(Theme.textSecondary)
                        Label("Knowledge base: the shared default document. A new tour folder (in the shared study-tour folder) with the agenda and a new feedback form from the template — all linked on the program — and the default checklist are created.", systemImage: "info.circle")
                            .foregroundStyle(Theme.textSecondary)
                        if state.googleConnected && state.feedbackFormTemplateId.isEmpty {
                            Label("No feedback form template chosen (Settings → Templates) — the feedback form is not created.",
                                  systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warnOnDark)
                        }
                        if !state.googleConnected {
                            Label("Google is not connected: the new tour folder cannot be created now — connect Google first, or create it later in the Setup phase.",
                                  systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warnOnDark)
                        }
                    } else {
                        Text("Choose the program to copy.").foregroundStyle(Theme.textSecondary)
                    }
                }
                .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Copy program") {
                    state.copyProgramTour(from: sourceId, name: finalName, start: start, end: end)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(sourceId.isEmpty || preview == nil || finalName.trimmingCharacters(in: .whitespaces).isEmpty
                          || state.programsInOrg.contains { $0.name == finalName.trimmingCharacters(in: .whitespaces) })
            }
            if state.programsInOrg.contains(where: { $0.name == finalName.trimmingCharacters(in: .whitespaces) }) {
                Text("A program with this name exists already.").font(.caption).foregroundStyle(Theme.warnOnDark)
            }
        }
        .padding(20).frame(width: 560)
        .onAppear { if sourceId.isEmpty { sourceId = state.tour.campaignId } }
        .task(id: sourceId) {
            guard !sourceId.isEmpty else { preview = nil; return }
            loading = true; error = nil
            defer { loading = false }
            do {
                let p = try await state.salesforce.loadProgram(sourceId)
                sourceName = p.name
                let cal = Calendar.current
                // same dates one year later by default
                if let s = p.startDate { start = cal.date(byAdding: .year, value: 1, to: s) ?? start }
                if let e = p.endDate { end = cal.date(byAdding: .year, value: 1, to: e) ?? end } else { end = start }
                preview = try await state.salesforce.previewProgramCopy(sourceId)
            } catch {
                self.error = error.localizedDescription; preview = nil
            }
        }
    }

    /// "2026.09 Brussels Study Tour" → "2027.09 Brussels Study Tour" (follows the start date until edited).
    private var finalName: String { nameEdited ? name : (sourceName.isEmpty ? "" : ProgramCopy.suggestedName(for: sourceName, newStart: start)) }
}

#if os(macOS)
/// Sidebar entry for Bill, shown in the center pane like the other entries (menu Bill → Ask Bill, ⇧⌘B).
struct AskBillRow: View {
    @Environment(AppState.self) private var state
    var body: some View {
        let selected = state.selection == .bill
        Button { state.selection = .bill } label: {
            HStack(spacing: 10) {
                BillAvatar(size: 22)
                Text("Ask Bill")
                Spacer()
                Text("⇧⌘B").font(.caption2).opacity(0.8)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(selected ? Theme.fbMid.opacity(0.75) : .clear))
        }
        .buttonStyle(.plain)
        .help("Bill, the assistant (⇧⌘B)")
    }
}
#endif

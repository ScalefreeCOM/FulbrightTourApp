#if os(macOS)
import SwiftUI
import AppKit
import StudyToursCore

/// Web remote control: an HTTPS page served by the running app (no daemon) that shows the selected tour and
/// triggers the app's actions from a browser. Sign-in with the password of the Mac user running the app.
/// Passport data, mail bodies and keys are never served.
@MainActor
@Observable
final class RemoteControl {
    static let shared = RemoteControl()

    private(set) var url: String?
    /// Other addresses that reach this Mac (Bonjour name, further network interfaces).
    private(set) var alternativeURLs: [String] = []
    private(set) var fingerprint = ""
    private(set) var status = "Off"
    private(set) var running = false
    private(set) var signedInBrowsers = 0

    @ObservationIgnored private var server: WebServer?
    @ObservationIgnored private weak var state: AppState?
    @ObservationIgnored let sessions = WebSessions()
    @ObservationIgnored private var addressTimer: Timer?
    /// Increased on every start/stop, so a start that finishes after the settings changed is discarded.
    @ObservationIgnored private var generation = 0
    /// First port of the server that is running or starting (nil = stopped).
    @ObservationIgnored private var activePort: Int?
    /// Looked up once: Host.current() can be slow and the browser polls the state every few seconds.
    @ObservationIgnored private lazy var computerName: String = Foundation.Host.current().localizedName ?? "this Mac"

    /// Called when the window appears and when the settings change. Safe to call repeatedly.
    func apply(_ state: AppState) {
        self.state = state
        let s = state.settings.webRemote
        if !s.enabled { stop(); status = "Off"; return }
        if activePort == s.port { return }     // already running or starting with these settings
        stop()
        start(port: s.port)
    }

    func restart(renewCertificate: Bool = false) {
        guard let state else { return }
        stop()
        if renewCertificate { _ = try? WebCertificate.load(renew: true) }
        apply(state)
    }

    func signOutAll() { sessions.revokeAll(); signedInBrowsers = 0 }

    private func stop() {
        generation += 1
        activePort = nil
        server?.stop(); server = nil
        running = false; url = nil; alternativeURLs = []
        addressTimer?.invalidate(); addressTimer = nil
    }

    private func start(port: Int) {
        status = "Starting…"
        generation += 1
        let gen = generation
        activePort = port
        Task {
            do {
                let cert = try await Task.detached { try WebCertificate.load() }.value
                // the controller lives as long as the app (shared instance)
                let srv = WebServer(identity: cert.identity) { req in await RemoteControl.shared.handle(req) }
                let p = try await srv.start(port: UInt16(clamping: port))
                // settings changed (stopped or restarted) while starting: this server is no longer wanted
                guard gen == generation else { srv.stop(); return }
                server = srv
                fingerprint = cert.fingerprint
                running = true
                status = "Running on port \(p)"
                updateAddresses()
                // the Mac may change networks (Wi-Fi, VPN): keep the shown address current
                addressTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
                    Task { @MainActor in RemoteControl.shared.updateAddresses() }
                }
            } catch {
                guard gen == generation else { return }
                activePort = nil
                running = false
                status = "Could not start: \(error.localizedDescription)"
            }
        }
    }

    private func updateAddresses() {
        guard let srv = server else { return }
        let ips = NetworkAddresses.ipv4().map { "https://\($0):\(srv.port)" }
        let bonjour = WebCertificate.localHostName.map { "https://\($0).local:\(srv.port)" }
        url = ips.first ?? bonjour ?? "https://localhost:\(srv.port)"
        alternativeURLs = (Array(ips.dropFirst()) + [bonjour].compactMap { $0 }).filter { $0 != url }
        signedInBrowsers = sessions.activeCount
    }

    // MARK: Routing

    func handle(_ req: HTTPRequest) async -> HTTPResponse {
        switch (req.method, req.path) {
        case ("GET", "/"), ("GET", "/index.html"): return .text(WebUIAssets.html, type: "text/html; charset=utf-8")
        case ("GET", "/app.js"): return .text(WebUIAssets.js, type: "text/javascript; charset=utf-8")
        case ("GET", "/app.css"): return .text(WebUIAssets.css, type: "text/css; charset=utf-8")
        case ("GET", "/favicon.ico"): return HTTPResponse(status: 204)
        default: break
        }
        guard req.path.hasPrefix("/api/") else { return .error("Not found", status: 404) }
        if req.method == "POST" {
            // JSON only (a cross-site form cannot send it) and only from this page's own origin
            guard (req.headers["content-type"] ?? "").hasPrefix("application/json") else { return .error("JSON expected", status: 400) }
            if let origin = req.headers["origin"], URLComponents(string: origin).map({ hostPort($0) }) != req.headers["host"] {
                return .error("Wrong origin", status: 403)
            }
        }
        switch (req.method, req.path) {
        case ("POST", "/api/login"): return await login(req)
        case ("POST", "/api/logout"):
            sessions.revoke(req.cookie(WebSessions.cookieName))
            signedInBrowsers = sessions.activeCount
            return HTTPResponse(status: 204, headers: [("Set-Cookie", WebSessions.clearCookie)])
        default: break
        }
        guard let user = sessions.validate(req.cookie(WebSessions.cookieName)) else { return .error("Sign in first", status: 401) }
        switch (req.method, req.path) {
        case ("GET", "/api/state"): return .json(snapshot(user: user))
        case ("POST", "/api/action"): return perform(req)
        default: return .error("Not found", status: 404)
        }
    }

    private func hostPort(_ c: URLComponents) -> String {
        (c.host ?? "") + (c.port.map { ":\($0)" } ?? "")
    }

    private struct LoginBody: Decodable { let user: String; let password: String }

    private func login(_ req: HTTPRequest) async -> HTTPResponse {
        let wait = sessions.retryAfter(req.remoteAddress)
        if wait > 0 {
            return HTTPResponse.error("Too many wrong passwords. Try again in \(Int((Double(wait) / 60).rounded(.up))) min.", status: 429)
        }
        guard let b = try? JSONDecoder().decode(LoginBody.self, from: req.body) else { return .error("Bad request", status: 400) }
        let ok = await Task.detached { MacAccount.verify(user: b.user, password: b.password) }.value
        guard ok else {
            sessions.recordFailure(req.remoteAddress)
            try? await Task.sleep(for: .seconds(1))
            return .error("User name or password is wrong. Use the account of the person signed in on this Mac (\(MacAccount.fullName)).", status: 401)
        }
        sessions.recordSuccess(req.remoteAddress)
        let token = sessions.create(user: MacAccount.fullName)
        signedInBrowsers = sessions.activeCount
        state?.flash("Web remote: a browser signed in from \(req.remoteAddress)")
        return HTTPResponse(status: 204, headers: [("Set-Cookie", sessions.cookie(token))])
    }

    // MARK: Actions

    private struct ActionBody: Decodable {
        let action: String
        var id: String?
        var done: Bool?
        var phase: Int?
        var title: String?
        var screen: String?
    }

    private func perform(_ req: HTTPRequest) -> HTTPResponse {
        guard let state, let a = try? JSONDecoder().decode(ActionBody.self, from: req.body) else { return .error("Bad request", status: 400) }
        if state.busy != nil, Self.longRunning.contains(a.action) {
            return .error("The app is busy (\(state.busy!)). Try again when it has finished.", status: 409)
        }
        switch a.action {
        case "selectProgram":
            guard let id = a.id, let p = state.programsInOrg.first(where: { $0.id == id }) else { return .error("Unknown program", status: 400) }
            state.selectProgram(id: p.id, name: p.name)
        case "setTask":
            guard let id = a.id.flatMap(UUID.init(uuidString:)), var t = state.tour.tasks.first(where: { $0.id == id }), let done = a.done
            else { return .error("Unknown task", status: 400) }
            t.done = done
            state.updateTask(t)
        case "addTask":
            guard let p = a.phase.flatMap(PhaseID.init(rawValue:)),
                  let title = a.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty, title.count <= 255
            else { return .error("Phase and title needed", status: 400) }
            state.addTask(phase: p, title: title)
        case "refresh":
            state.run("Reloading study tour…") {
                await state.refreshProgram()
                await state.refreshMetrics()
            }
        case "loadPrograms": state.loadPrograms()
        case "reconnectSalesforce": state.reconnectSalesforce()
        case "scanInbox": state.refreshInbox()
        case "syncAgenda": state.syncAgenda()
        case "addVisitsToAgenda": state.addVisitsToAgenda()
        case "generateAgendaSlides": state.generateAgendaSlides()
        case "createDriveFolder": state.createDriveFolder()
        case "createChecklist": state.createDefaultChecklistAction()
        case "loadMembers": state.loadParticipants()
        case "loadHostVisits": state.loadHostVisits()
        case "createFeedbackForm": state.createFeedbackForm()
        case "loadFeedback": state.loadFeedback()
        case "draftReport": state.draftReport()
        case "draftInternalReport": state.draftInternalReport()
        case "fillFeedbackForm": state.updateFeedbackFormFromTour()
        case "createThankYouCampaign": state.createFollowUpCampaign(.thankYou)
        case "createSurveyCampaign": state.createFollowUpCampaign(.survey)
        case "dismissError": state.lastError = nil
        case "createMissingFields":
            guard state.canCreateFields, state.salesforceConnected else { return .error("Creating fields needs a Salesforce administrator", status: 403) }
            state.createMissingFields()
        case "showOnMac":
            state.selection = Self.screen(a.screen) ?? .overview
            NSApp.activate(ignoringOtherApps: true)
        default:
            return .error("Unknown action", status: 400)
        }
        return HTTPResponse(status: 204)
    }

    /// Actions that start work in the background (refused while another one is running).
    static let longRunning: Set<String> = ["selectProgram", "refresh", "loadPrograms", "reconnectSalesforce", "scanInbox",
                                           "syncAgenda", "addVisitsToAgenda", "generateAgendaSlides", "createDriveFolder",
                                           "createChecklist", "loadMembers", "loadHostVisits", "createFeedbackForm",
                                           "loadFeedback", "draftReport", "draftInternalReport", "fillFeedbackForm",
                                           "createThankYouCampaign", "createSurveyCampaign"]

    static func screen(_ s: String?) -> SidebarItem? {
        switch s {
        case "overview": return .overview
        case "agenda": return .agenda
        case "inbox": return .inbox
        case let s? where s.hasPrefix("phase"): return Int(s.dropFirst(5)).flatMap(PhaseID.init(rawValue:)).map { .phase($0) }
        default: return nil
        }
    }

    static func screenName(_ i: SidebarItem?) -> String {
        switch i ?? .overview {
        case .overview: return "overview"
        case .agenda: return "agenda"
        case .inbox: return "inbox"
        case .bill: return "bill"
        case .settings: return "settings"
        case .phase(let p): return "phase\(p.rawValue)"
        }
    }

    // MARK: State for the browser

    struct Snapshot: Encodable {
        struct Connections: Encodable { let salesforce: Bool; let salesforceProblem: String?; let google: Bool; let ai: Bool; let aiName: String }
        struct Program: Encodable { let id: String; let name: String }
        struct TourInfo: Encodable {
            let campaignId: String; let name: String; let city: String; let start: Date; let end: Date; let daysUntilStart: Int
            let folderURL: String?; let agendaURL: String?; let feedbackFormURL: String?; let responsesURL: String?; let reportURL: String?; let internalReportURL: String?
        }
        struct Metric: Encodable { let label: String; let value: String; let alert: Bool }
        struct TaskRow: Encodable { let id: String; let title: String; let done: Bool; let due: Date; let overdue: Bool; let owner: String?; let notes: String }
        struct Phase: Encodable { let id: Int; let title: String; let summary: String; let progress: Double; let tasks: [TaskRow] }
        struct Agenda: Encodable { let title: String; let kind: String; let start: Date; let end: Date; let location: String }
        struct Mail: Encodable { let subject: String; let from: String; let date: Date; let kind: String; let important: Bool; let answered: Bool; let hasDraft: Bool; let status: String }
        struct Visit: Encodable { let organization: String; let stage: String; let start: Date?; let listDeadline: Date? }
        let user: String
        let computer: String
        let busy: String?
        let error: String?
        let toast: String?
        let screen: String
        let syncStatus: String
        let connections: Connections
        let programs: [Program]
        let tour: TourInfo
        let metrics: [Metric]
        let phases: [Phase]
        let agenda: [Agenda]
        let inbox: [Mail]
        let hostVisits: [Visit]
        let feedback: String?
        /// Fields of the Salesforce mapping missing in the org ("Object.Field").
        let missingFields: [String]
        let creatableFields: Int
        let canCreateFields: Bool
    }

    func snapshot(user: String) -> Snapshot {
        let s = state!
        let t = s.tour
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let overdue = t.tasks.filter { !$0.done && t.dueDate($0) < today }.count
        let important = s.inbox.filter { $0.important && !$0.answered && $0.identity.kind != .official }.count
        let drafts = s.inbox.filter { $0.draft != nil && !$0.answered && $0.identity.kind != .team }.count
        let confirmed = t.hosts.filter { $0.status == .confirmed || $0.status == .submitted }.count
        let errors = s.report?.issues.filter { $0.severity == .error }.count
        var metrics: [Snapshot.Metric] = [
            .init(label: "Unread mails", value: s.unreadCount.map(String.init) ?? "–", alert: false),
            .init(label: "Important mails", value: "\(important)", alert: important > 0),
            .init(label: "Attendees", value: s.memberCount.map(String.init) ?? "–", alert: false),
            .init(label: "Overdue tasks", value: "\(overdue)", alert: overdue > 0),
            .init(label: "Drafts to review", value: "\(drafts)", alert: drafts > 0),
            .init(label: "Agenda items", value: "\(t.agenda.count)", alert: false),
        ]
        if !t.hosts.isEmpty { metrics.append(.init(label: "Hosts confirmed", value: "\(confirmed)/\(t.hosts.count)", alert: false)) }
        if let errors { metrics.append(.init(label: "Data errors", value: "\(errors)", alert: errors > 0)) }
        if let p = s.incompletePassports { metrics.append(.init(label: "Passport incomplete", value: "\(p)", alert: p > 0)) }

        let phases = PhaseID.allCases.map { p in
            Snapshot.Phase(id: p.rawValue, title: p.title, summary: p.summary, progress: t.progress(p),
                           tasks: t.tasks.filter { $0.phase == p }.sorted { t.dueDate($0) < t.dueDate($1) }.map { k in
                               let due = t.dueDate(k)
                               return .init(id: k.id.uuidString, title: k.title, done: k.done, due: due,
                                            overdue: !k.done && due < today, owner: k.ownerName, notes: k.notes)
                           })
        }
        let fb = s.feedbackLoadedFor == t.feedbackFormId ? s.feedbackSummary : nil
        return Snapshot(
            user: user,
            computer: computerName,
            busy: s.busy, error: s.lastError, toast: s.toast,
            screen: Self.screenName(s.selection),
            syncStatus: s.syncStatus,
            connections: .init(salesforce: s.salesforceConnected, salesforceProblem: s.salesforceProblem,
                               google: s.googleConnected, ai: s.geminiConfigured, aiName: s.settings.aiProvider.rawValue),
            programs: s.programsInOrg.map { .init(id: $0.id, name: $0.name) },
            tour: .init(campaignId: t.campaignId, name: s.tourTitle, city: t.city, start: t.startDate, end: t.endDate,
                        daysUntilStart: cal.dateComponents([.day], from: today, to: cal.startOfDay(for: t.startDate)).day ?? 0,
                        folderURL: t.driveFolderId.isEmpty ? nil : DriveStructure.folderURL(t.driveFolderId),
                        agendaURL: t.agendaDocId.isEmpty ? nil : DriveStructure.slidesURL(t.agendaDocId),
                        feedbackFormURL: t.feedbackFormId.isEmpty ? nil : DriveStructure.formEditURL(t.feedbackFormId),
                        responsesURL: t.feedbackResponsesId.isEmpty ? nil : DriveStructure.sheetURL(t.feedbackResponsesId),
                        reportURL: t.reportDocId.isEmpty ? nil : DriveStructure.docURL(t.reportDocId),
                        internalReportURL: t.internalReportDocId.isEmpty ? nil : DriveStructure.docURL(t.internalReportDocId)),
            metrics: metrics,
            phases: phases,
            agenda: t.agenda.filter { $0.end >= today }.sorted { $0.start < $1.start }.prefix(30)
                .map { .init(title: $0.title, kind: $0.kind.rawValue, start: $0.start, end: $0.end, location: $0.location) },
            inbox: s.inbox.sorted { $0.message.date > $1.message.date }.prefix(40)
                .map { .init(subject: $0.message.subject, from: $0.message.fromName, date: $0.message.date, kind: $0.identity.kind.rawValue,
                             important: $0.important, answered: $0.answered, hasDraft: $0.draft != nil, status: $0.status) },
            hostVisits: s.hostVisits.map { .init(organization: $0.organization.isEmpty ? $0.name : $0.organization, stage: $0.stage,
                                                 start: $0.visitStart, listDeadline: $0.listDeadline) },
            feedback: fb.map { "\($0.responseCount) responses · \($0.consented) agreed to be quoted · \($0.quotes.count) quotes" },
            missingFields: s.salesforceConnected ? s.schemaReport.ids : [],
            creatableFields: s.schemaReport.fixable.count,
            canCreateFields: s.canCreateFields
        )
    }
}
#endif

import SwiftUI
import UniformTypeIdentifiers
import StudyToursCore

#if os(macOS)  // host Excel forms are filled on the Mac only
/// A prepared attendee list for one host visit (in memory only — contains passport data).
struct HostListDraft {
    var visit: HostVisit
    var file: SalesforceFile
    var template: XLSXTemplate
    var mapping: TemplateMapping
    var mappingSource: String
    var filled: Data?
    var localURL: URL?
    var participantCount = 0
    var missing: [String] = []
    var subject = ""
    var body = ""
    var sentAt: Date?

    func fileName(tour: String) -> String {
        let safe = { (s: String) in s.filter { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" } }
        return "\(safe(tour)) – \(safe(visit.organization.isEmpty ? visit.name : visit.organization)) – attendees.xlsx"
    }
}

#endif

struct InboxItem: Identifiable, Hashable {
    var id: String { message.id }
    var message: MailMessage
    var identity: SenderIdentity
    var triage: MailTriage?
    var important: Bool
    var draft: DraftReply?
    var draftBody: String = ""
    var status: String = ""
    var answered: Bool = false
    var logged: Bool = false
    var proposal: RecordProposal?
    /// CC recipients of the reply; nil = not edited yet (defaults to "reply all").
    var replyCC: [String]?
}

enum SidebarItem: Hashable {
    case overview, phase(PhaseID), agenda, inbox, bill, settings
}

extension SidebarItem {
    /// The screens that can be named from outside (web remote control, `fulbright-tours://` links):
    /// `overview`, `agenda`, `inbox`, `phase0`…`phase6`. Bill and Settings are not reachable this way.
    init?(screenName: String?) {
        switch screenName {
        case "overview": self = .overview
        case "agenda": self = .agenda
        case "inbox": self = .inbox
        case let s? where s.hasPrefix("phase"):
            guard let p = Int(s.dropFirst(5)).flatMap(PhaseID.init(rawValue:)) else { return nil }
            self = .phase(p)
        default: return nil
        }
    }
}

struct SignInPrompt: Identifiable, Equatable {
    let service: String
    let url: URL
    let port: Int
    var id: String { url.absoluteString }
}

@MainActor
@Observable
final class AppState {
    var data: AppData
    var selection: SidebarItem? = .overview
    /// Program named by a `fulbright-tours://` link that arrived before the program list was loaded.
    @ObservationIgnored private var pendingProgramId: String?

    // live, in-memory only (never written to disk — contains passport data)
    var participants: [Participant] = []
    var report: CleansingReport?
    var selectedChanges: Set<String> = []

    var inbox: [InboxItem] = []
    var programsInOrg: [(id: String, name: String)] = []

    // monitoring
    var memberCount: Int?
    /// Attendees with at least one empty ID-document field (At a Glance).
    var incompletePassports: Int?
    var unreadCount: Int?
    var lastScan: Date?

    // central storage (Salesforce program) & team sync
    var syncStatus = "Local only"
    var showNewProgram = false
    var showCopyProgram = false
    var currentUserId: String?
    /// First name of the signed-in Salesforce user, used to sign drafts.
    var signOffName: String { Assistant.signOffName(userName: users.first { $0.id == currentUserId }?.name) }
    /// Full name of the signed-in Salesforce user, used when writing to officials.
    var signOffFullName: String { Assistant.signOffFullName(userName: users.first { $0.id == currentUserId }?.name) }

    /// Members get the first name; officials the full name (or the first name if the draft already used it).
    func ensureSignOff(_ body: String, to sender: SenderKind) -> String {
        sender == .official ? Assistant.ensureSignOff(body, name: signOffFullName, accept: [signOffName])
                            : Assistant.ensureSignOff(body, name: signOffName)
    }
    var users: [(id: String, name: String, email: String)] = []
    /// Address of the signed-in user's own mailbox (never CC'd on replies).
    var myMailAddress = ""
    /// "Contacts from emails" (wrap-up): the last scan of the selected tour and the Gmail search used for it.
    var mailContacts: MailContacts.Result?
    var mailContactsTourId: UUID?
    var mailContactsQuery = ""
    /// Addresses never to propose again (any tour). Stored only on this Mac, not shared with the team.
    var ignoredMailAddresses: [String] = UserDefaults.standard.stringArray(forKey: "ignoredMailAddresses") ?? [] {
        didSet { UserDefaults.standard.set(ignoredMailAddresses, forKey: "ignoredMailAddresses") }
    }
    var lastSavedBasics: [String: Basics] = [:]
    private var pendingProgramSave: Task<Void, Never>?
    var storageMissingFields: [String] = []
    /// Fields of the mapping that are missing in the org (checked on connect).
    var schemaReport = SFSchemaReport()
    /// May the signed-in user create fields ("Customize Application")?
    var canCreateFields = false
    /// The missing-fields banner was closed for this session.
    var schemaWarningDismissed = false
    var isSalesforceAdmin = false
    private var pullTask: Task<Void, Never>?
    /// Observable mirror of the login state. The clients read the Keychain, which SwiftUI cannot observe,
    /// so views use these and they are refreshed after every connect/disconnect.
    private(set) var salesforceConnected = false
    /// Signed in, but the last attempt to reach Salesforce failed (shown in the footer, offers "Reconnect").
    var salesforceProblem: String?
    private(set) var googleConnected = false
    /// LinkedIn (optional): app set up in Settings / a member signed in.
    private(set) var linkedInConfigured = false
    private(set) var linkedInConnected = false
    /// WhatsApp group sync (Mac only): last result shown on the card, and whether a sync is running.
    var whatsAppStatus = ""
    var whatsAppSyncing = false
    /// Result of the last access check (nil = not checked yet). Mac only.
    var whatsAppAccessGranted: Bool?
    @ObservationIgnored var whatsAppTask: Task<Void, Never>?
    /// Local cache of the connected member's LinkedIn pictures with their timestamps (see `LinkedInPictureCache`).
    @ObservationIgnored let linkedInPictures = LinkedInPictureCache()
    @ObservationIgnored var linkedInPictureTask: Task<Void, Never>?
    /// Last result of updating the picture cache, for Settings.
    var linkedInPictureStatus = ""
    var linkedInPicturesUpdating = false
    private(set) var geminiConfigured = false
    /// The saved Gemini key is the sponsored one (footer: "Gemini AI is sponsored by Scalefree").
    private(set) var geminiSponsored = false
    /// Gemini tokens used on this Mac since the counter was introduced (kept across launches).
    private(set) var geminiTokensUsed: Int = UserDefaults.standard.integer(forKey: "geminiTokensUsed")

    // host visits (Opportunities) and attendee-list drafts
    var hostVisits: [HostVisit] = []
    /// Feedback form of the selected tour (loaded on demand) and the summary of its responses.
    var feedbackForm: Feedback.Form?
    var feedbackSummary: Feedback.Summary?
    /// Form id the two values above belong to (they are ignored after switching to another tour).
    var feedbackLoadedFor = ""
    /// The connected member's LinkedIn posts about the current tour (Tour days phase), and the program they belong to.
    var tourPosts: [LinkedInPost] = []
    var tourPostsFor: String?
    /// Result of the last automatic fill of the feedback form (shown on the card).
    var lastFormFill: FormAutoFill.Plan?
    #if os(macOS)
    var hostListDrafts: [String: HostListDraft] = [:]     // Opportunity Id → draft (contains passport data; memory only)
    #endif

    var busy: String?
    /// Shown in the error bar (and the web remote); record ids in it are replaced by plain words.
    var lastError: String? {
        didSet { if let e = lastError, !RecordIdText.ids(in: e).isEmpty { lastError = RecordIdText.scrub(e) } }
    }
    var toast: String?
    /// Sign-in waiting for the browser: shown as a sheet so the user can pick the browser/profile.
    var signIn: SignInPrompt?
    /// Open LinkedIn sign-in (consent link), shown as a sheet in Settings.
    var linkedInSignIn: URL?
    /// Inbox item whose "new record" proposal is open in the review pop-up.
    var reviewingProposal: String?
    /// Mail selected in the Inbox (also set from "At a Glance").
    var inboxSelection: String?

    let salesforce: SalesforceClient
    let google: GoogleClient
    let gemini: GeminiClient
    let claude: ClaudeClient
    /// The AI chosen in Settings (Gemini or Claude) — all assistant features go through this.
    let ai: AIService
    /// E-signatures for the invitation letters.
    let pandaDoc = PandaDocClient()
    /// LinkedIn Member Data Portability — optional; Bill has LinkedIn tools only when it is set up.
    let linkedIn: LinkedInClient
    /// Invitation letters of the selected tour's host visits (see InvitationLettersState.swift).
    var letters = LetterState()

    // knowledge base (Google Doc referenced by the program's knowledge base field)
    var knowledgeBaseURL = KnowledgeBase.defaultURL
    var knowledgeBaseStatus = "Not loaded"
    private var kbText = ""
    private var kbLoadedAt: Date?
    private var kbLoadedURL = ""

    private var triageCache: [String: MailTriage] = [:]
    var senderCache: [String: [SFRecordRef]] = [:]
    private var pollTask: Task<Void, Never>?

    // team chat (Google Chat)
    var chatMessages: [ChatMessage] = []
    var chatDraft = ""
    var chatError: String?
    var chatSending = false
    private var chatTask: Task<Void, Never>?
    private var chatNames: [String: String] = [:]
    private(set) var myChatUserId = ""
    private var chatSpaceLoaded = ""

    init() {
        let d = Store.load()
        data = d
        salesforce = SalesforceClient(settings: d.settings.salesforce)
        google = GoogleClient(settings: d.settings.google)
        linkedIn = LinkedInClient(settings: d.settings.linkedIn)
        gemini = GeminiClient(settings: d.settings.gemini)
        claude = ClaudeClient(settings: d.settings.claude)
        ai = AIService(gemini: gemini, claude: claude, provider: d.settings.aiProvider)
        claude.onUsage = { [weak self] tokens in
            Task { @MainActor in
                guard let self else { return }
                self.geminiTokensUsed += tokens
                UserDefaults.standard.set(self.geminiTokensUsed, forKey: "geminiTokensUsed")
            }
        }
        gemini.onUsage = { [weak self] tokens in
            Task { @MainActor in
                guard let self else { return }
                self.geminiTokensUsed += tokens
                UserDefaults.standard.set(self.geminiTokensUsed, forKey: "geminiTokensUsed")
            }
        }
        gemini.onModelChanged = { [weak self] model in
            Task { @MainActor in
                self?.settings.gemini.model = model
                self?.flash("Gemini model updated to \(model) (the previous one was retired by Google)")
            }
        }
        if data.tours.isEmpty { newLocalTour() }
        refreshConnectionState()
        startPolling()
        startPulling()
        startChatPolling()
        #if os(macOS)
        startWhatsAppSync()
        #endif
        startLinkedInPictureCache()
    }

    // MARK: LinkedIn picture cache

    /// Every hour while the app runs (LinkedIn recommends reading the activity feed hourly; it keeps 28 days):
    /// pictures of new posts; once a day also the posts' picture links and LinkedIn's picture list.
    func startLinkedInPictureCache() {
        linkedInPictureTask?.cancel()
        linkedInPictureTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            while !Task.isCancelled {
                if let self, self.linkedIn.isConfigured, self.linkedIn.isConnected {
                    let full = (self.linkedInPictures.lastFullRefresh ?? .distantPast) < Date().addingTimeInterval(-86_400)
                    await self.updateLinkedInPictures(full: full)
                }
                try? await Task.sleep(for: .seconds(60 * 60))
            }
        }
    }

    /// Downloads the pictures not yet cached (see `LinkedInPictureCache.refresh`).
    @discardableResult
    func updateLinkedInPictures(full: Bool) async -> LinkedInPictureCache.RefreshResult? {
        guard !linkedInPicturesUpdating, linkedIn.isConnected else { return nil }
        linkedInPicturesUpdating = true
        defer { linkedInPicturesUpdating = false }
        let r = await linkedInPictures.refresh(linkedIn, full: full) { url in
            try await HTTP.send(URLRequest(url: url), service: "LinkedIn picture")
        }
        var status = "Updated \(Date().formatted(date: .abbreviated, time: .shortened)): \(r.added) new"
        if r.failed > 0 { status += ", \(r.failed) not pictures or not downloadable" }
        if !r.notes.isEmpty { status += " · " + r.notes.joined(separator: " · ") }
        linkedInPictureStatus = status
        return r
    }

    /// Button (Settings → LinkedIn).
    func updateLinkedInPicturesNow() {
        Task {
            busy = "Updating the LinkedIn picture cache…"
            defer { busy = nil }
            await updateLinkedInPictures(full: true)
        }
    }

    func clearLinkedInPictures() { linkedInPictures.clear(); linkedInPictureStatus = "Cache cleared" }

    // MARK: Tour access

    var tourIndex: Int {
        data.tours.firstIndex { $0.id == data.selectedTourId } ?? 0
    }

    var tour: Tour {
        get { data.tours[tourIndex] }
        set { data.tours[tourIndex] = newValue; save() }
    }

    /// Display title: always the Salesforce program name (contains city and year).
    var tourTitle: String { tour.campaignId.isEmpty ? "No program selected" : tour.name }

    var isCentral: Bool { !tour.campaignId.isEmpty && salesforceConnected && storageMissingFields.isEmpty == true }

    /// Feedback form template: chosen in Settings, otherwise the config file value.
    var feedbackFormTemplateId: String {
        settings.google.feedbackFormTemplateId.isEmpty ? DriveStructure.feedbackFormTemplateId : settings.google.feedbackFormTemplateId
    }

    var settings: AppSettings {
        get { data.settings }
        set {
            data.settings = newValue
            salesforce.settings = newValue.salesforce
            google.settings = newValue.google
            linkedIn.settings = newValue.linkedIn
            gemini.settings = newValue.gemini
            claude.settings = newValue.claude
            ai.provider = newValue.aiProvider
            save()
        }
    }

    /// Offline tour used until a Salesforce program is selected.
    func newLocalTour() {
        let cal = Calendar.current
        let start = cal.date(byAdding: .day, value: 120, to: cal.startOfDay(for: Date()))!
        let t = Tour(name: "Study Tour \(cal.component(.year, from: start))", startDate: start,
                     endDate: cal.date(byAdding: .day, value: 3, to: start)!)
        data.tours.append(t)
        data.selectedTourId = t.id
        save()
    }

    /// Persists locally and (debounced) pushes the tour to its Salesforce program.
    func save() {
        do { try Store.save(data) } catch { lastError = "Could not save: \(error.localizedDescription)" }
        scheduleSync()
    }

    // MARK: Helpers

    func run(_ label: String, _ work: @escaping () async throws -> Void) {
        Task {
            busy = label
            lastError = nil
            defer { busy = nil }
            do { try await work() } catch { lastError = error.localizedDescription }
            refreshConnectionState()   // a failed token refresh signs the client out
        }
    }

    /// Counts Bill's changes and the reads of the letters' officials (an older answer never replaces a newer one).
    @ObservationIgnored private var billChanges = 0
    @ObservationIgnored var letterReads = 0

    func flash(_ s: String) {
        toast = s
        Task { try? await Task.sleep(for: .seconds(4)); if toast == s { toast = nil } }
    }

    nonisolated static func open(_ url: URL) { Task { @MainActor in Platform.open(url) } }

    var requiredFields: Set<ParticipantField> {
        Set(tour.hosts.filter { $0.status != .declined }.flatMap(\.requiredFields))
    }


    // MARK: Connections

    func connectSalesforce() {
        let port = settings.salesforce.callbackPort
        run("Connecting to Salesforce…") {
            defer { self.endSignIn() }
            try await self.salesforce.connect(openURL: self.showSignIn("Salesforce", port: port))
            self.refreshConnectionState()
            self.flash("Salesforce connected")
            try await self.salesforceStartup()
        }
    }

    /// Programs, schema check, admin check, users — on connect and at app start.
    func salesforceStartup() async throws {
        programsInOrg = try await salesforce.campaigns()
        await checkSchema()
        isSalesforceAdmin = (try? await salesforce.hasModifyAllData()) ?? false
        currentUserId = try? await salesforce.currentUserId()
        users = (try? await salesforce.activeUsers()) ?? []
        if !tour.campaignId.isEmpty { await refreshProgram() }
    }
    /// Checks every field of the Salesforce mapping; warns about missing ones.
    func checkSchema() async {
        guard let r = try? await salesforce.schemaReport() else { return }
        schemaReport = r
        storageMissingFields = r.ids
        if !r.isComplete {
            schemaWarningDismissed = false
            canCreateFields = (try? await salesforce.canCustomizeApplication()) ?? false
        }
    }

    /// Creates the missing custom fields in the org, grants the team permission set access, re-checks.
    func createMissingFields() {
        let todo = schemaReport.fixable
        guard !todo.isEmpty else { return }
        let summary = schemaReport.fixSummary
        run((summary.isEmpty ? "Updating Salesforce fields" : summary.replacingOccurrences(of: "Create", with: "Creating").replacingOccurrences(of: "Grant", with: "Granting").replacingOccurrences(of: " grant ", with: " granting ")) + "…") {
            let r = try await self.salesforce.createFields(todo, knowledgeBaseURL: KnowledgeBase.defaultURL)
            await self.checkSchema()
            if !self.tour.campaignId.isEmpty { await self.refreshProgram() }
            if !r.failed.isEmpty {
                self.lastError = "\(r.failed.count) field\(r.failed.count == 1 ? "" : "s") could not be set up: "
                    + r.failed.prefix(3).map { "\($0.field): \($0.message)" }.joined(separator: " | ")
            } else {
                let grantedOnly = r.granted.count - r.created.count
                var parts: [String] = []
                if !r.created.isEmpty { parts.append("Created \(r.created.count) field\(r.created.count == 1 ? "" : "s")") }
                if grantedOnly > 0 { parts.append((parts.isEmpty ? "Granted" : "granted") + " access to \(grantedOnly) field\(grantedOnly == 1 ? "" : "s")") }
                var msg = parts.isEmpty ? "Salesforce fields updated" : parts.joined(separator: ", ")
                if r.assignedToMe { msg += "; permission set \(SalesforceClient.permissionSetName) assigned to you" }
                self.flash(msg)
            }
        }
    }

    func connectGoogle() {
        let port = settings.google.callbackPort
        run("Connecting to Google…") {
            defer { self.endSignIn() }
            try await self.google.connect(openURL: self.showSignIn("Google", port: port))
            self.refreshConnectionState()
            self.flash("Google connected")
        }
    }

    /// Instead of opening the default browser right away, show the link so the user can choose
    /// the browser or profile that is signed in with the right account.
    private func showSignIn(_ service: String, port: Int) -> (URL) -> Void {
        { url in Task { @MainActor in
            self.signIn = SignInPrompt(service: service, url: url, port: port)
            #if os(iOS)
            InAppSignIn.shared.start(url) { [weak self] in self?.cancelSignIn() }   // in-app browser sheet
            #endif
        } }
    }

    private func endSignIn() {
        #if os(iOS)
        InAppSignIn.shared.finish()
        #endif
        signIn = nil
    }

    func cancelSignIn() {
        if let p = signIn { LoopbackReceiver.cancel(port: p.port) }
        signIn = nil
    }

    func disconnectSalesforce() { salesforce.disconnect(); refreshConnectionState() }
    func disconnectGoogle() { google.disconnect(); refreshConnectionState() }

    /// LinkedIn sign-in, step 1: shows the sheet with the consent link (LinkedIn redirects to its own page, so
    /// the user pastes that page's address in step 2).
    func connectLinkedIn() {
        lastError = nil
        do { linkedInSignIn = try linkedIn.authorizationURL() } catch { lastError = error.localizedDescription }
    }

    /// Step 2: the pasted address of LinkedIn's redirect page.
    func completeLinkedIn(pasted: String) {
        run("Connecting to LinkedIn…") {
            try await self.linkedIn.completeSignIn(pasted: pasted)
            self.linkedInSignIn = nil
            try? await self.linkedIn.enableChangelog()   // start recording activity; harmless if already on
            self.refreshConnectionState()
            self.flash("LinkedIn connected")
        }
    }

    func disconnectLinkedIn() { linkedIn.disconnect(); refreshConnectionState() }

    /// Result of the last LinkedIn connection test (Settings).
    var linkedInCheck: (ok: Bool, lines: [String])?

    /// Button (Settings): checks data sharing and that posts can be read and their fields recognised.
    func testLinkedIn() {
        run("Testing the LinkedIn connection…") {
            self.linkedInCheck = await LinkedInPosts.diagnose(self.linkedIn)
            self.refreshConnectionState()
        }
    }

    func refreshConnectionState() {
        salesforceConnected = salesforce.isConnected
        googleConnected = google.isConnected
        linkedInConfigured = linkedIn.isConfigured
        linkedInConnected = linkedIn.isConnected
        geminiConfigured = ai.isConfigured
        geminiSponsored = settings.aiProvider == .gemini && AppConfig.geminiKeyIsSponsored
    }

    // MARK: Setup

    /// The refresh arrow of the database: programs, the selected program, its host visits and the letters' officials.
    func reloadSalesforce() {
        run("Reloading from Salesforce…") {
            do { self.programsInOrg = try await self.salesforce.campaigns(); self.salesforceProblem = nil }
            catch { self.salesforceProblem = error.localizedDescription; throw error }
            self.applyPendingProgram()
            await self.refreshProgram()
            try await self.refreshLetterContacts()
        }
    }

    /// Bill saved something: show it. Several changes in a row lead to one reload.
    func billChangedData() {
        billChanges += 1
        let change = billChanges
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard change == billChanges else { return }
            await refreshProgram()
            do { try await refreshLetterContacts() }
            catch { flash("Bill's change could not be shown yet. Use the refresh arrow next to the program.") }
        }
    }

    func loadPrograms() {
        run("Loading programs…") {
            do { self.programsInOrg = try await self.salesforce.campaigns(); self.salesforceProblem = nil }
            catch { self.salesforceProblem = error.localizedDescription; throw error }
            self.applyPendingProgram()
        }
    }

    // MARK: Links (`fulbright-tours://open?screen=…&program=…`)

    /// Opens the screen and program a link names. Only selects what to show; it never starts work.
    func open(_ link: DeepLink) {
        if let item = SidebarItem(screenName: link.screen) { selection = item }
        guard let id = link.programId else { return }
        if selectLinkedProgram(id) { return }
        guard salesforceConnected else { flash("Connect to Salesforce to open this program"); return }
        pendingProgramId = id
        loadPrograms()
    }

    /// Ids may arrive with 15 or 18 characters; the first 15 identify the record.
    private func selectLinkedProgram(_ id: String) -> Bool {
        guard let p = programsInOrg.first(where: { $0.id.prefix(15) == id.prefix(15) }) else { return false }
        selectProgram(id: p.id, name: p.name)
        return true
    }

    private func applyPendingProgram() {
        guard let id = pendingProgramId else { return }
        pendingProgramId = nil
        if !selectLinkedProgram(id) { flash("This program is not available for your Salesforce user") }
    }

    /// Starts a fresh Salesforce session with the saved login and reloads programs, fields and users.
    func reconnectSalesforce() {
        guard salesforce.isConnected else { selection = .settings; return }
        run("Reconnecting to Salesforce…") {
            self.salesforce.resetSession()
            do {
                try await self.salesforceStartup()
                self.salesforceProblem = nil
                self.lastError = nil
                await self.refreshProgram()
                try await self.refreshLetterContacts()
                self.flash("Salesforce reconnected")
            } catch {
                self.salesforceProblem = error.localizedDescription
                throw error
            }
            self.refreshConnectionState()
        }
    }

    // MARK: Tour = Salesforce program (native fields, Tasks, Opportunities)

    /// Switches to the study tour of this program.
    func selectProgram(id: String, name: String) {
        guard !id.isEmpty, id != tour.campaignId else { return }
        participants = []; report = nil; memberCount = nil; incompletePassports = nil; inbox = []; hostVisits = []
        #if os(macOS)
        hostListDrafts = [:]
        #endif
        if let cached = data.tours.first(where: { $0.campaignId == id }) {
            data.selectedTourId = cached.id
        } else {
            var t = Tour(name: name, startDate: Date(), endDate: Date())
            t.campaignId = id; t.campaignName = name; t.tasks = []
            data.tours.append(t)
            data.selectedTourId = t.id
        }
        try? Store.save(data)
        run("Loading study tour…") { await self.refreshProgram() }
    }

    /// Creates a new program in Salesforce (with folder, agenda and default checklist) and selects it.
    func createProgramTour(name: String, start: Date, end: Date, city: String) {
        run("Creating program…") {
            let id = try await self.salesforce.createProgram(name: name, start: start, end: end, city: city)
            var t = Tour(name: name, startDate: start, endDate: end)
            t.city = city; t.campaignId = id; t.campaignName = name; t.tasks = []
            self.data.tours.append(t)
            self.data.selectedTourId = t.id
            self.programsInOrg.insert((id: id, name: name), at: 0)
            self.participants = []; self.report = nil; self.memberCount = nil; self.incompletePassports = nil; self.inbox = []; self.hostVisits = []
            self.lastSavedBasics[id] = Basics(t)
            try await self.createDefaultChecklist()
            if self.google.isConnected { try await self.setUpDrive() }
            self.flash("Program “\(name)” created")
        }
    }

    /// Next year's tour from an earlier one: copies the program and its host visits with their contacts
    /// (not attendees or documents), then sets up the checklist and the Drive folder like a new program.
    func copyProgramTour(from sourceId: String, name: String, start: Date, end: Date) {
        run("Copying the program…") {
            let r = try await self.salesforce.copyProgram(sourceId, name: name, start: start, end: end)
            let city = (try? await self.salesforce.loadProgram(r.programId).city) ?? nil
            var t = Tour(name: name, startDate: start, endDate: end)
            t.city = city ?? ""; t.campaignId = r.programId; t.campaignName = name; t.tasks = []
            self.data.tours.append(t)
            self.data.selectedTourId = t.id
            self.programsInOrg.insert((id: r.programId, name: name), at: 0)
            self.participants = []; self.report = nil; self.memberCount = nil; self.incompletePassports = nil; self.inbox = []; self.hostVisits = []
            self.lastSavedBasics[r.programId] = Basics(t)
            try await self.createDefaultChecklist()
            var problems = r.failed
            if self.google.isConnected {
                try await self.setUpDrive()
                // a new feedback form from the template; a problem here must not undo the copy
                if !self.feedbackFormTemplateId.isEmpty {
                    do { try await self.setUpFeedbackForm() } catch { problems.append("Feedback form: \(error.localizedDescription)") }
                }
            }
            self.hostVisits = (try? await self.salesforce.hostVisits(programId: r.programId)) ?? []
            await self.syncVisitsIntoAgenda()
            var summary = "Program “\(name)” created: \(r.visits) host visits with \(r.contactRoles) contacts copied"
            if !self.tour.driveFolderId.isEmpty { summary += ", tour folder" + (self.tour.feedbackFormId.isEmpty ? "" : " and feedback form") + " created" }
            if problems.isEmpty { self.flash(summary) }
            else { self.lastError = summary + ". \(problems.count) problems: " + problems.prefix(3).joined(separator: " | ") }
        }
    }

    /// Reloads everything the team shares: program fields, links, child programs, checklist, host visits.
    func refreshProgram() async {
        let cid = tour.campaignId, localId = tour.id
        guard !cid.isEmpty, salesforce.isConnected, pendingProgramSave == nil else { return }
        do {
            let r = try await salesforce.loadProgram(cid)
            // another program was selected meanwhile: it loads by itself, this answer must not end up in it
            guard tour.id == localId, tour.campaignId == cid else { return }
            var t = tour
            t.name = r.name; t.campaignName = r.name
            if let s = r.startDate { t.startDate = s }
            if let e = r.endDate { t.endDate = e }
            if let c = r.city { t.city = c }
            if let f = r.folder.flatMap(DriveStructure.id(from:)) { t.driveFolderId = f }
            if let a = r.agenda.flatMap(DriveStructure.id(from:)) { t.agendaDocId = a }
            if let f = r.feedbackForm.flatMap(DriveStructure.id(from:)) { t.feedbackFormId = f }
            // the program's link fields are the shared truth once deployed (also when a team mate removed a link)
            if let f = r.feedbackResponses { t.feedbackResponsesId = DriveStructure.id(from: f) ?? "" }
            if let f = r.reportExternal { t.reportDocId = DriveStructure.id(from: f) ?? "" }
            if let f = r.reportInternal { t.internalReportDocId = DriveStructure.id(from: f) ?? "" }
            if let w = r.whatsappGroup {
                let g = WhatsAppGroup.parse(fieldValue: w)
                t.whatsappGroupJid = g?.jid ?? ""; t.whatsappGroupName = g?.name ?? ""
            }
            for c in try await salesforce.childCampaigns(parentId: cid) where !t.programs.contains(where: { $0.id == c.id }) {
                t.programs.append(LinkedProgram(id: c.id, name: c.name, purpose: "Linked"))
            }
            if !storageMissingFields.contains("Task.\(SFMap["task.phase"])") {
                t.tasks = try await salesforce.checklist(programId: cid)
            }
            lastSavedBasics[cid] = Basics(t)
            if let i = data.tours.firstIndex(where: { $0.id == localId }) { data.tours[i] = t }
            try? Store.save(data)
            let visits = try? await salesforce.hostVisits(programId: cid)
            guard tour.id == localId, tour.campaignId == cid else { return }
            hostVisits = visits ?? hostVisits
            await syncVisitsIntoAgenda()
            syncStatus = "Up to date \(Date().formatted(date: .omitted, time: .shortened))"
            await refreshMetrics()
        } catch {
            syncStatus = "Offline — showing last known state"
        }
    }

    /// Name, dates, city as last read from / written to Salesforce (to detect local edits).
    struct Basics: Equatable {
        let name: String, start: Date, end: Date, city: String
        init(_ t: Tour) { name = t.name; start = t.startDate; end = t.endDate; city = t.city }
    }

    /// Debounced save of name / dates / city to the program fields. Only once the program was read: until then the tour
    /// holds placeholders (today as start and end) or old data, which must never replace what the team entered.
    func scheduleSync() {
        let cid = tour.campaignId
        guard !cid.isEmpty, salesforce.isConnected, let known = lastSavedBasics[cid], Basics(tour) != known else { return }
        pendingProgramSave?.cancel()
        pendingProgramSave = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, !Task.isCancelled else { return }
            defer { self.pendingProgramSave = nil }
            let t = self.tour
            guard t.campaignId == cid else { return }
            do {
                try await self.salesforce.saveProgramBasics(cid, name: t.name, start: t.startDate, end: t.endDate, city: t.city)
                self.lastSavedBasics[cid] = Basics(t)
                if let i = self.programsInOrg.firstIndex(where: { $0.id == cid }) { self.programsInOrg[i].name = t.name }
                self.syncStatus = "Saved \(Date().formatted(date: .omitted, time: .shortened))"
            } catch {
                self.syncStatus = "Save failed"; self.lastError = error.localizedDescription
            }
        }
    }

    func startPulling() {
        pullTask?.cancel()
        pullTask = Task { [weak self] in
            if let self, self.salesforce.isConnected {
                do { try await self.salesforceStartup(); self.salesforceProblem = nil }
                catch { self.salesforceProblem = error.localizedDescription }
            }
            self?.refreshConnectionState()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                await self?.refreshProgram()
                self?.refreshConnectionState()
            }
        }
    }

    // MARK: Checklist (Salesforce Tasks)

    var checklistInSalesforce: Bool {
        !tour.campaignId.isEmpty && salesforceConnected && !storageMissingFields.contains("Task.\(SFMap["task.phase"])")
    }

    /// Default plan → Tasks on the program, due dates from the tour dates, owned by the current user.
    func createDefaultChecklist() async throws {
        guard checklistInSalesforce else { tour.tasks = PhasePlan.defaultTasks(); return }
        let t = tour
        for var item in PhasePlan.defaultTasks() {
            item.ownerId = currentUserId
            _ = try await salesforce.createChecklistTask(item, due: t.dueDate(item), programId: t.campaignId)
        }
        tour.tasks = try await salesforce.checklist(programId: t.campaignId)
    }

    func createDefaultChecklistAction() { run("Creating checklist…") { try await self.createDefaultChecklist() } }

    /// Updates a checklist item locally and on its Salesforce Task.
    func updateTask(_ item: TaskItem) {
        guard let i = tour.tasks.firstIndex(where: { $0.id == item.id }) else { return }
        tour.tasks[i] = item
        guard let sfId = item.salesforceId, salesforce.isConnected else { return }
        let due = tour.dueDate(item)
        run("Saving checklist item…") {
            var f = SalesforceClient.taskFields(item, due: due, programId: nil)
            f[SFMap["task.phase"]] = nil
            try await self.salesforce.updateTask(sfId, fields: f)
            if let o = item.ownerId { self.tour.tasks[i].ownerName = self.users.first { $0.id == o }?.name }
        }
    }

    func addTask(phase: PhaseID, title: String) {
        var item = TaskItem(phase: phase, title: title, role: "", offsetDays: phase == .wrapup ? phase.defaultWindow.upperBound : phase.defaultWindow.upperBound)
        item.ownerId = currentUserId
        item.ownerName = users.first { $0.id == currentUserId }?.name
        item.dueDate = tour.dueDate(item)
        tour.tasks.append(item)
        guard checklistInSalesforce else { return }
        let due = item.dueDate!, pid = tour.campaignId, localId = item.id
        run("Creating task…") {
            let sfId = try await self.salesforce.createChecklistTask(item, due: due, programId: pid)
            if let i = self.tour.tasks.firstIndex(where: { $0.id == localId }) { self.tour.tasks[i].salesforceId = sfId }
        }
    }

    func deleteTask(_ item: TaskItem) {
        tour.tasks.removeAll { $0.id == item.id }
        guard let sfId = item.salesforceId else { return }
        run("Deleting task…") { try await self.salesforce.deleteTask(sfId) }
    }

    func createDriveFolder() {
        run("Creating tour folder and agenda…") { try await self.setUpDrive() }
    }

    /// New folder (named like the program) in the shared study-tour folder, a copy of the agenda
    /// template inside it, and both links on the program in Salesforce.
    func setUpDrive() async throws {
        guard !tour.campaignId.isEmpty else { throw AppError("Select or create the program first.") }
        let existing = try await salesforce.programLinks(programId: tour.campaignId)
        if let f = existing.folder, let fid = DriveStructure.id(from: f) {
            tour.driveFolderId = fid
            if let a = existing.agenda, let aid = DriveStructure.id(from: a) { tour.agendaDocId = aid }
            flash("This program already has a Drive folder")
            return
        }
        let folder = try await google.createFolder(name: tour.name, parent: DriveStructure.parentFolderId)
        let agenda = try await google.copyFile(DriveStructure.agendaTemplateId, name: DriveStructure.agendaName(program: tour.name), parent: folder)
        // fill what is known already: city, dates, the tour's days (and entries, if any); "Create agenda slides" redoes it later
        if let p = try? await google.presentation(agenda) {
            let fill = AgendaSlides.fillRequests(presentation: p, tour: tour)
            // an entry-slide template keeps its entry slide until "Create agenda slides": only the tour-wide placeholders now
            let requests = fill.layout == "entry slide"
                ? AgendaSlides.globals(tour).sorted { $0.key < $1.key }.map { ["replaceAllText": ["containsText": ["text": $0.key, "matchCase": true], "replaceText": $0.value]] as [String: Any] }
                : fill.requests
            try? await google.updatePresentation(agenda, requests: requests)
        }
        try await salesforce.setProgramLinks(programId: tour.campaignId, folder: DriveStructure.folderURL(folder),
                                             agenda: DriveStructure.slidesURL(agenda))
        tour.driveFolderId = folder
        tour.agendaDocId = agenda
        flash("Tour folder and agenda created in the shared Drive")
    }

    /// Builds the agenda presentation: a fresh copy of the Slides template, filled with the public agenda entries
    /// (time, address, speakers). The previous agenda is kept, renamed "… – previous version"; the program links to the new one.
    func generateAgendaSlides() {
        run("Creating the agenda presentation…") {
            guard !self.tour.campaignId.isEmpty else { throw AppError("Select the tour's program first.") }
            guard !self.tour.driveFolderId.isEmpty else { throw AppError("Create the tour folder in Drive first (Setup phase).") }
            let entries = AgendaSlides.entries(self.tour.agenda)
            // check the template before copying anything
            let layout = AgendaSlides.fillRequests(presentation: try await self.google.presentation(DriveStructure.agendaTemplateId), tour: self.tour).layout
            guard layout != "" else {
                throw AppError("The agenda template has neither an agenda box ({{agenda.time}} {{agenda.title}}) nor an entry slide ({{title}}) — see the README for the placeholders.")
            }
            // a one-page agenda can show the days without entries; an entry-slide agenda needs entries
            guard !entries.isEmpty || layout == "agenda box" else {
                throw AppError("The agenda has no public entries yet — add the confirmed visits first (Host Outreach).")
            }
            let name = DriveStructure.agendaName(program: self.tour.name)
            let previous = self.tour.agendaDocId
            let copy = try await self.google.copyFile(DriveStructure.agendaTemplateId, name: name, parent: self.tour.driveFolderId)
            try await self.google.updatePresentation(copy, requests: AgendaSlides.fillRequests(presentation: try await self.google.presentation(copy), tour: self.tour).requests)
            if !previous.isEmpty, previous != copy {
                try? await self.google.renameFile(previous, to: "\(name) – previous version \(Date().formatted(date: .numeric, time: .shortened))")
            }
            try await self.salesforce.setProgramLinks(programId: self.tour.campaignId, folder: DriveStructure.folderURL(self.tour.driveFolderId),
                                                      agenda: DriveStructure.slidesURL(copy))
            self.tour.agendaDocId = copy
            if let u = URL(string: DriveStructure.slidesURL(copy)) { Platform.open(u) }
            self.flash("Agenda created with \(entries.count) entries")
        }
    }

    // MARK: Feedback form and report

    /// Copies the feedback form template into the tour folder, titles it for this tour, publishes it and
    /// saves its link on the program. An existing form is kept (one form per tour).
    func createFeedbackForm() {
        run("Creating the feedback form…") {
            if try await self.setUpFeedbackForm() { self.flash("Feedback form created and linked to the program") }
            else { self.flash("This program already has a feedback form") }
        }
    }

    /// Copies the feedback form template into the tour folder and links it on the program.
    /// Returns false if the program already has a form (that one is kept).
    @discardableResult
    func setUpFeedbackForm() async throws -> Bool {
        guard !tour.campaignId.isEmpty else { throw AppError("Select the tour's program first.") }
        guard !tour.driveFolderId.isEmpty else { throw AppError("Create the tour folder in Drive first (Setup phase).") }
        guard !feedbackFormTemplateId.isEmpty else {
            throw AppError("No feedback form template chosen — choose one in Settings → Templates.")
        }
        if let existing = try await salesforce.loadProgram(tour.campaignId).feedbackForm, let id = DriveStructure.id(from: existing) {
            tour.feedbackFormId = id
            return false
        }
        let name = DriveStructure.feedbackFormName(program: tour.name)
        let copy = try await google.copyFile(feedbackFormTemplateId, name: name, parent: tour.driveFolderId)
        // the template's own title is kept when it has placeholders ({{tour}}, {{city}} …); they are filled below
        let templateTitle = ((try? await google.form(copy))?["info"] as? [String: Any])?["title"] as? String ?? ""
        try await google.prepareForm(copy, title: templateTitle.contains("{{") ? nil : "Feedback: \(tour.name)")
        lastFormFill = try? await fillFeedbackForm(copy)
        try await salesforce.setFeedbackFormURL(programId: tour.campaignId, url: DriveStructure.formEditURL(copy))
        tour.feedbackFormId = copy
        feedbackForm = Feedback.parseForm(try await google.form(copy))
        feedbackSummary = nil
        feedbackLoadedFor = copy
        return true
    }

    /// Fills the tour's details into the form: {{city}}, {{tour}}, {{dates}} … and one grid row or question per
    /// confirmed visit / public session. Refused once the form has responses (questions would no longer match them).
    @discardableResult
    func fillFeedbackForm(_ formId: String) async throws -> FormAutoFill.Plan {
        if !(try await google.formResponses(formId)).isEmpty {
            throw AppError("The form already has responses — change it by hand in Google Forms.")
        }
        let form = try await google.form(formId)
        let template = feedbackFormTemplateId.isEmpty ? nil : try? await google.form(feedbackFormTemplateId)
        let plan = FormAutoFill.plan(form: form, template: template, values: formValues())
        try await google.updateForm(formId, requests: plan.requests)
        if !plan.isEmpty, formId == tour.feedbackFormId {
            feedbackForm = Feedback.parseForm(try await google.form(formId)); feedbackLoadedFor = formId
        }
        return plan
    }

    /// The tour's details for the feedback form (confirmed visits from the database, public sessions from the agenda).
    func formValues() -> FormAutoFill.Values {
        let visits = hostVisits.filter(\.isConfirmed).sorted { ($0.visitStart ?? .distantFuture) < ($1.visitStart ?? .distantFuture) }
            .map { (name: $0.organization.isEmpty ? $0.name : $0.organization, date: $0.visitStart) }
        let sessions = tour.agenda.filter { $0.publicItem && $0.kind != .visit }.sorted { $0.start < $1.start }
            .map { (title: $0.title, date: $0.start) }
        return FormAutoFill.values(tourName: tour.name, city: tour.city, start: tour.startDate, end: tour.endDate,
                                   visits: visits, sessions: sessions)
    }

    /// Button: refresh the tour's details in the form (e.g. after more visits were confirmed).
    func updateFeedbackFormFromTour() {
        run("Filling the tour into the feedback form…") {
            guard !self.tour.feedbackFormId.isEmpty else { throw AppError("This tour has no feedback form yet.") }
            if self.hostVisits.isEmpty, !self.tour.campaignId.isEmpty {
                self.hostVisits = (try? await self.salesforce.hostVisits(programId: self.tour.campaignId)) ?? []
            }
            let plan = try await self.fillFeedbackForm(self.tour.feedbackFormId)
            self.lastFormFill = plan
            if plan.isEmpty && plan.waiting.isEmpty {
                self.flash("Nothing to fill — the form has no placeholders (see the README for {{city}}, {{visits}} …)")
            } else if plan.waiting.isEmpty {
                self.flash("Form updated: " + plan.filled.joined(separator: "; "))
            } else {
                self.lastError = "Form updated" + (plan.filled.isEmpty ? "" : ": " + plan.filled.joined(separator: "; "))
                    + ". Still open: " + plan.waiting.joined(separator: "; ")
            }
        }
    }

    /// Reads the form and its responses and summarises them (ratings, consented quotes).
    func loadFeedback() {
        run("Reading the feedback…") { try await self.refreshFeedback() }
    }

    private func refreshFeedback() async throws {
        guard !tour.feedbackFormId.isEmpty else { throw AppError("This tour has no feedback form yet.") }
        let form = Feedback.parseForm(try await google.form(tour.feedbackFormId))
        let responses = Feedback.parseResponses(try await google.formResponses(tour.feedbackFormId))
        feedbackForm = form
        // forms that collect emails instead of asking the name: attribute quotes to the attendee with that email
        var names: [String: String] = [:]
        if !tour.campaignId.isEmpty, salesforce.isConnected {
            for p in (try? await salesforce.attendeePeople(programId: tour.campaignId)) ?? [] where !p.email.isEmpty {
                names[p.email.lowercased()] = p.name
            }
        }
        feedbackSummary = Feedback.summarize(form: form, responses: responses, consentKeywords: AppConfig.current.feedbackConsentKeywords,
                                             namesByEmail: names)
        feedbackLoadedFor = tour.feedbackFormId
    }

    /// Drafts the report for the association with the AI and saves it as a Google Doc in the tour folder.
    /// The AI gets public tour facts, overall feedback figures and consented quotes (no names); the app inserts
    /// the quotes verbatim with their attribution.
    func draftReport() {
        run("Drafting the report…") {
            guard !self.tour.driveFolderId.isEmpty else { throw AppError("Create the tour folder in Drive first (Setup phase).") }
            if !self.tour.feedbackFormId.isEmpty { try await self.refreshFeedback() }
            let (facts, factsNote) = try await self.verifiedReportFacts()
            let summary = self.feedbackLoadedFor == self.tour.feedbackFormId ? self.feedbackSummary : nil
            let (system, prompt) = Feedback.reportPrompt(facts: facts, summary: summary)
            let text = try await self.ai.generate(system: system, prompt: prompt, json: true, temperature: 0.5)
            guard let first = Assistant.decode(Feedback.Draft.self, from: text) else {
                throw AppError("The AI did not return a usable report — please try again.")
            }
            let (draft, styleNote) = await self.polished(first)
            let note = factsNote + styleNote
            let name = DriveStructure.reportName(program: self.tour.name)
            let previous = self.tour.reportDocId
            let doc = try await self.createReportDocument(
                name: name, draft: draft, quotes: summary?.quotes ?? [],
                sources: [], classification: "",   // no banner and no references in the publication report
                color: (0.11, 0.37, 0.13), highlightsHeading: "Voices from the participants", facts: facts) {
                Feedback.reportHTML(draft, summary: summary, facts: facts)
            }
            guard !doc.isEmpty else { throw AppError("Google Drive did not return the report document.") }
            self.busy = "Choosing photos…"
            if !previous.isEmpty, previous != doc {
                try? await self.google.renameFile(previous, to: "\(name) – previous version \(Date().formatted(date: .numeric, time: .shortened))")
            }
            let photoNote = await self.addReportPhotos(doc: doc, facts: facts, publication: true)
            self.tour.reportDocId = doc
            if let u = URL(string: DriveStructure.docURL(doc)) { Platform.open(u) }
            // link it on the program so the whole team finds it (skipped if the field is not deployed yet)
            if !self.tour.campaignId.isEmpty, self.salesforce.isConnected {
                do {
                    try await self.salesforce.setProgramLink(programId: self.tour.campaignId, field: SFMap["program.reportExternal"],
                                                             url: DriveStructure.docURL(doc))
                    self.flash("Report draft created in the tour folder and linked to the program" + note + photoNote)
                } catch {
                    self.flash("Report draft created in the tour folder (not linked in the database: \(error.localizedDescription))" + note + photoNote)
                }
            } else {
                self.flash("Report draft created in the tour folder" + note + photoNote)
            }
        }
    }

    /// One editing pass when the draft uses words the reviewers rejected (exaggerated or AI-sounding): the AI rewrites
    /// only those sentences. The revision is used only if it keeps every quote marker; what is left is named in the note.
    private func polished(_ draft: Feedback.Draft) async -> (Feedback.Draft, String) {
        let findings = Feedback.styleFindings(draft)
        guard !findings.isEmpty, let (system, prompt) = Feedback.revisionPrompt(draft, findings: findings) else { return (draft, "") }
        busy = "Editing the wording…"
        guard let text = try? await ai.generate(system: system, prompt: prompt, json: true, temperature: 0.3),
              let revised = Assistant.decode(Feedback.Draft.self, from: text), !revised.sections.isEmpty,
              revised.quotedIds == draft.quotedIds else {
            return (draft, " · wording to check: " + findings.joined(separator: ", "))
        }
        var r = revised
        r.highlightQuotes = draft.highlightQuotes   // the editing pass never changes the choice of quotes
        let left = Feedback.styleFindings(r)
        return (r, left.isEmpty ? "" : " · wording to check: " + left.joined(separator: ", "))
    }

    /// `sources`: the references to list as endnotes (internal report); empty → none.
    /// Creates a report as a copy of the report template (config `reportTemplateId`), filled with the draft;
    /// without a template, the HTML version is uploaded as a plain Google Doc.
    private func createReportDocument(name: String, draft: Feedback.Draft, quotes: [Feedback.Quote], sources: [Feedback.Source],
                                      classification: String, color: (red: Double, green: Double, blue: Double),
                                      highlightsHeading: String, facts: Feedback.Facts, photos: Bool = true,
                                      html: () -> String) async throws -> String {
        let template = AppConfig.current.reportTemplateId
        guard !template.isEmpty else {
            let doc = try await google.upload(name: name, data: Data(html().utf8), mimeType: "text/html",
                                              parent: tour.driveFolderId, convertTo: "application/vnd.google-apps.document")
            return doc
        }
        let doc = try await google.copyFile(template, name: name, parent: tour.driveFolderId)
        let structure = try await google.document(doc)
        let blocks = ReportDocument.blocks(draft, quotes: quotes, highlightsHeading: highlightsHeading,
                                           classification: classification, templateText: InvitationLetter.plainText(structure),
                                           sources: sources, photosMarker: photos)
        let values = ReportDocument.values(draft, quotes: quotes, classification: classification, facts: facts)
        try await google.updateDocument(doc, requests: ReportDocument.fillRequests(document: structure, blocks: blocks, values: values,
                                                                                   classificationColor: color,
                                                                                   footer: ReportDocument.appFooter))
        return doc
    }

    /// Lets the AI pick 3–5 photos from the WhatsApp photos folder and inserts the originals (full resolution) into the
    /// report. Docs only inserts images from a public address: each chosen photo is copied, the copy shared by link
    /// for the moment of inserting, then deleted — the originals are never shared. Never fails the report; returns a
    /// note for the status line.
    private func addReportPhotos(doc: String, facts: Feedback.Facts, publication: Bool) async -> String {
        let t = tour
        do {
            var folder = t.whatsappPhotosFolderId
            if folder.isEmpty, !t.driveFolderId.isEmpty {
                let name = WhatsAppSync.photosFolderName(program: t.name)
                folder = try await (google as any GoogleAPI).listFolder(t.driveFolderId).first { $0["name"]?.string == name }?["id"]?.string ?? ""
            }
            let files = folder.isEmpty ? [] : try await (google as any GoogleAPI).listFolder(folder)
            // the pictures of the organizer's LinkedIn posts about the tour come first
            // already saved when the posts were loaded: only the folder's pictures are listed here
            let linkedIn = await saveLinkedInPhotos(posts: [])
            var folderOf: [String: String] = [:]
            for f in files { if let id = f["id"]?.string { folderOf[id] = folder } }
            for f in linkedIn.files { if let id = f["id"]?.string { folderOf[id] = linkedIn.folder } }
            let candidates = ReportPhotos.candidates(files: files, preferred: linkedIn.files, start: t.startDate, end: t.endDate)
            guard !candidates.isEmpty else {
                try? await google.updateDocument(doc, requests: ReportPhotos.removeMarkerRequests(document: try await google.document(doc)))
                return linkedIn.note
            }
            // the AI looks at reduced previews
            var images: [AIImage] = [], shown: [ReportPhotos.Candidate] = []
            let (system, prompt, labels) = ReportPhotos.prompt(candidates: candidates, facts: facts, publication: publication)
            for (i, c) in candidates.enumerated() {
                guard let full = try? await google.fileContent(c.fileId), let small = ReportPhotos.preview(full) else { continue }
                images.append(AIImage(label: labels[i], data: small)); shown.append(c)
            }
            let relabeled = ReportPhotos.prompt(candidates: shown, facts: facts, publication: publication)
            images = zip(images, relabeled.labels).map { AIImage(label: $1, data: $0.data) }
            let answer = try await ai.generate(system: system, prompt: prompt, json: true, temperature: 0.3, images: images)
            let chosen = ReportPhotos.choices(fromJSON: answer, candidates: shown)
            guard !chosen.isEmpty else {
                try? await google.updateDocument(doc, requests: ReportPhotos.removeMarkerRequests(document: try await google.document(doc)))
                return linkedIn.note + " · no photos chosen"
            }
            // temporary copies of the originals, shared by link only while Docs fetches them
            var copies: [String] = []
            defer { let ids = copies; Task { for id in ids { try? await self.google.deleteFile(id) } } }
            var photos: [(uri: String, caption: String)] = []
            for c in chosen {
                let copy = try await google.copyFile(c.photo.fileId, name: "(temporary) \(c.photo.name)", parent: folderOf[c.photo.fileId] ?? folder)
                copies.append(copy)
                try await google.shareWithLink(copy)
                photos.append(("https://drive.google.com/uc?export=download&id=\(copy)", c.caption))
            }
            try await google.updateDocument(doc, requests: ReportPhotos.insertRequests(document: try await google.document(doc), photos: photos))
            let fromLinkedIn = chosen.filter { folderOf[$0.photo.fileId] == linkedIn.folder && !linkedIn.folder.isEmpty }.count
            return linkedIn.note + " · \(photos.count) photos added" + (fromLinkedIn > 0 ? " (\(fromLinkedIn) from LinkedIn)" : "") + (publication ? " (check that the people shown agree before publishing)" : "")
        } catch {
            try? await google.updateDocument(doc, requests: ReportPhotos.removeMarkerRequests(document: (try? await google.document(doc)) ?? [:]))
            return " · photos not added (\(error.localizedDescription))"
        }
    }

    /// Saves the pictures of the organizer's LinkedIn posts about the tour to "<program> – LinkedIn photos" in the
    /// tour folder (each once; LinkedIn's picture addresses expire, the saved copies don't) and returns the folder's
    /// images. Never throws: problems end up in the note.
    private func saveLinkedInPhotos(posts: [LinkedInPost]) async -> (folder: String, files: [JSONValue], note: String) {
        let t = tour
        guard !t.driveFolderId.isEmpty else { return ("", [], "") }
        let api: any GoogleAPI = google
        let name = ReportPhotos.linkedInFolderName(program: t.name)
        do {
            var folder = try await api.listFolder(t.driveFolderId).first { $0["name"]?.string == name }?["id"]?.string ?? ""
            var existing = folder.isEmpty ? [] : try await api.listFolder(folder)
            let plan = ReportPhotos.linkedInPlan(posts: posts, existingNames: existing.compactMap { $0["name"]?.string })
            var saved = 0, failed = 0
            for item in plan.prefix(30) {
                guard let url = URL(string: item.url) else { continue }
                do {
                    let data: Data
                    if let cached = linkedInPictures.data(for: item.url) { data = cached }
                    else { data = try await HTTP.send(URLRequest(url: url), service: "LinkedIn picture") }
                    guard data.count < 25_000_000, let type = ReportPhotos.imageType(data) else { failed += 1; continue }
                    if folder.isEmpty { folder = try await google.createFolder(name: name, parent: t.driveFolderId) }
                    let file = type.ext == "jpg" || type.ext == "jpeg" ? item.name : String(item.name.dropLast(3)) + type.ext
                    _ = try await google.upload(name: file, data: data, mimeType: type.mime, parent: folder)
                    saved += 1
                } catch { failed += 1 }
            }
            if saved > 0 { existing = try await api.listFolder(folder) }
            var note = saved > 0 ? " · \(saved) LinkedIn picture\(saved == 1 ? "" : "s") saved to Drive" : ""
            if failed > 0 { note += " · \(failed) LinkedIn picture\(failed == 1 ? "" : "s") could not be downloaded" }
            return (folder, existing, note)
        } catch {
            return ("", [], " · LinkedIn pictures not saved (\(error.localizedDescription))")
        }
    }

    /// Public tour facts for both reports (no attendee data). Reloads the host visits from the database first, so
    /// only visits that are Closed Won right now count (see `Feedback.reportFacts`); refuses if that can't be checked.
    /// Adds the connected member's LinkedIn posts about the tour. `note` says what was left out and what was used.
    private func verifiedReportFacts() async throws -> (facts: Feedback.Facts, note: String) {
        if !tour.campaignId.isEmpty {
            guard salesforce.isConnected else {
                throw AppError("Connect to the database first — the report only uses Closed Won visits, which must be checked before drafting.")
            }
            do { hostVisits = try await salesforce.hostVisits(programId: tour.campaignId) }
            catch { throw AppError("Could not check the visits' stages in the database: \(error.localizedDescription)") }
        } else {
            hostVisits = []
        }
        let checked = Feedback.reportFacts(tour: tour, visits: hostVisits, attendees: memberCount)
        var facts = checked.facts
        let excluded = checked.excluded
        var note = excluded.isEmpty ? "" : " · left out (not Closed Won): " + excluded.joined(separator: ", ")
        // the reports name every speaker with role and affiliation: visits without speakers in the database are named
        let noSpeakers = facts.visits.filter(\.speakers.isEmpty).map(\.organization)
        if !noSpeakers.isEmpty {
            note += " · no speakers in the database for: " + noSpeakers.joined(separator: ", ") + " (add them as contact roles with name and title)"
        }
        // the connected team member's own LinkedIn posts about the tour, as a first-hand source (optional)
        if linkedIn.isConfigured {
            if !linkedIn.isConnected {
                note += " · LinkedIn not connected, drafted without your posts"
            } else {
                do {
                    facts.posts = try await fetchTourPosts(hosts: facts.visits.map(\.organization))
                    note += " · \(facts.posts.count) LinkedIn post\(facts.posts.count == 1 ? "" : "s") used" + linkedInMediaNote
                } catch {
                    note += " · LinkedIn posts not read (\(error.localizedDescription))"
                }
            }
        }
        return (facts, note)
    }

    /// What decides which LinkedIn posts belong to the selected tour — the same for the LinkedIn posts card, the
    /// reports and Bill. Reloads the visits so only currently Closed Won hosts count; nil without a program.
    func linkedInTourWindow() async -> LinkedInPosts.TourWindow? {
        guard !tour.campaignId.isEmpty else { return nil }
        if salesforce.isConnected {
            hostVisits = (try? await salesforce.hostVisits(programId: tour.campaignId)) ?? hostVisits
        }
        return window(hosts: hostVisits.filter(\.isConfirmed).map { $0.organization.isEmpty ? $0.name : $0.organization })
    }

    private func window(hosts: [String]) -> LinkedInPosts.TourWindow {
        LinkedInPosts.TourWindow(city: tour.city, start: tour.startDate, end: tour.endDate, hosts: hosts)
    }

    /// The Drive folder the loaded posts' pictures were saved to ("" until saved).
    private(set) var linkedInPhotosFolderId = ""

    /// Why the last loaded posts have no pictures, if their pictures could not be read ("" otherwise).
    private var linkedInMediaNote = ""

    /// The connected member's LinkedIn posts about this tour (see `LinkedInPosts.about`), with their pictures:
    /// LinkedIn delivers those separately (RICH_MEDIA) and they are matched to the posts by time. Posts still load
    /// when the pictures can't be read.
    private func fetchTourPosts(hosts: [String]) async throws -> [LinkedInPost] {
        let posts = await storeTourPostPictures(LinkedInPosts.about(try await LinkedInPosts.fetch(linkedIn), tour: window(hosts: hosts)))
        tourPosts = posts; tourPostsFor = tour.campaignId
        return posts
    }

    /// Whenever the app loads the posts about the tour (Load posts, a report, Bill), their pictures are matched to
    /// them and saved to "<program> – LinkedIn photos" in the tour folder (each once). Only the pictures of these
    /// posts — those that pass the tour filter — are stored; nothing else of the member's LinkedIn. Never throws:
    /// `linkedInMediaNote` says what happened.
    @discardableResult
    func storeTourPostPictures(_ about: [LinkedInPost]) async -> [LinkedInPost] {
        let posts = await cachedPictures(for: about)
        await saveTourPostPictures(posts)
        return posts
    }

    /// The posts with their pictures from the local cache (updated first: new pictures; everything if the last full
    /// update is over an hour old), related by post link or time. A post's raw picture link counts only once it was
    /// downloaded as a picture — links to web pages drop out.
    func cachedPictures(for about: [LinkedInPost]) async -> [LinkedInPost] {
        linkedInMediaNote = ""
        guard !about.isEmpty else { return about }
        let full = (linkedInPictures.lastFullRefresh ?? .distantPast) < Date().addingTimeInterval(-3_600)
        if let r = await updateLinkedInPictures(full: full), !r.notes.isEmpty {
            linkedInMediaNote = " · LinkedIn pictures partly read (" + r.notes.joined(separator: "; ") + ")"
        }
        return linkedInPictures.attach(to: about.map { var p = $0; p.mediaUrls = []; return p })
    }

    /// Saves the posts' (cached) pictures to "<program> – LinkedIn photos" in the tour folder, each once.
    func saveTourPostPictures(_ posts: [LinkedInPost]) async {
        linkedInPhotosFolderId = ""
        guard !posts.isEmpty else { return }
        let pictures = posts.reduce(0) { $0 + $1.mediaUrls.count }
        if pictures == 0 {
            let newest = linkedInPictures.pictures.compactMap(\.date).max()
                .map { " ends \($0.formatted(date: .abbreviated, time: .omitted))" } ?? " is still empty"
            linkedInMediaNote += " · no pictures: none matches these posts (the local picture cache\(newest))"
        } else if tour.driveFolderId.isEmpty {
            linkedInMediaNote += " · create the tour folder in Drive to save their \(pictures) pictures"
        } else {
            let saved = await saveLinkedInPhotos(posts: posts)
            linkedInPhotosFolderId = saved.folder
            linkedInMediaNote += saved.note.isEmpty ? " · \(pictures) pictures, all already in Drive" : saved.note
        }
    }

    // MARK: Tour data for Bill

    /// The selected tour's calendar and dates (Bill's calendar_events); nil without a program.
    func billCalendar() -> (calendarId: String, start: Date, end: Date)? {
        tour.campaignId.isEmpty ? nil : (tour.googleCalendarId, tour.startDate, tour.endDate)
    }

    /// The team chat space from Settings (Bill's chat tools); nil if none is set up.
    func billChatSpace() -> String? {
        let s = settings.google.effectiveChatSpace
        return s.isEmpty ? nil : s
    }

    /// The selected tour's agenda as the app keeps it (Bill's tour_agenda); nil without a program.
    func billAgenda() -> (programId: String, items: [AgendaItem])? {
        tour.campaignId.isEmpty ? nil : (tour.campaignId, tour.agenda)
    }

    /// Saves an agenda entry Bill changed (after the user approved it); the calendars follow as for any edit.
    func billSaveAgenda(_ item: AgendaItem) throws {
        guard !tour.campaignId.isEmpty else { throw AppError("No program is selected.") }
        guard item.opportunityId == nil else { throw AppError("Host visit entries follow Salesforce.") }
        touchAgenda(item)
    }

    /// The feedback form's results, freshly loaded (Bill's tour_feedback); nil if the tour has no form.
    func billFeedback() async throws -> Feedback.Summary? {
        guard !tour.feedbackFormId.isEmpty else { return nil }
        try await refreshFeedback()
        return feedbackSummary
    }

    /// Bill's linkedin_save_tour_pictures (after the user approved): loads the tour's posts, which saves their
    /// pictures to the tour folder; returns what happened and the folder's address.
    func billSaveLinkedInPictures() async throws -> (note: String, folderURL: String?) {
        guard !tour.driveFolderId.isEmpty else { throw AppError("Create the tour folder in Drive first (Setup phase).") }
        guard let w = await linkedInTourWindow() else { throw AppError("Select the tour's program first.") }
        _ = try await fetchTourPosts(hosts: w.hosts)
        return (linkedInMediaNote, linkedInPhotosFolderId.isEmpty ? nil : DriveStructure.folderURL(linkedInPhotosFolderId))
    }

    /// Button (Tour days): loads the LinkedIn posts about the tour, listed per day with links to the posts.
    func loadTourPosts() {
        run("Reading your LinkedIn posts…") {
            guard self.linkedIn.isConfigured, self.linkedIn.isConnected else {
                throw AppError("Connect LinkedIn in Settings first.")
            }
            guard let w = await self.linkedInTourWindow() else { throw AppError("Select the tour's program first.") }
            self.busy = "Reading your LinkedIn posts and saving their pictures…"
            let posts = try await self.fetchTourPosts(hosts: w.hosts)
            guard !posts.isEmpty else { self.flash("No LinkedIn posts about this tour found"); return }
            let note = self.linkedInMediaNote
            self.flash("\(posts.count) LinkedIn posts about this tour" + note)
        }
    }

    /// Drafts the INTERNAL report for the organizing team from all form input (answers anonymous, only the
    /// publishable quotes named) and saves it as a Google Doc in the tour folder. Not linked on the program.
    func draftInternalReport() {
        run("Drafting the internal report…") {
            guard !self.tour.driveFolderId.isEmpty else { throw AppError("Create the tour folder in Drive first (Setup phase).") }
            guard !self.tour.feedbackFormId.isEmpty else { throw AppError("The internal report needs the tour's feedback form.") }
            try await self.refreshFeedback()
            guard let summary = self.feedbackSummary, summary.responseCount > 0 else {
                throw AppError("The feedback form has no responses yet.")
            }
            let (facts, factsNote) = try await self.verifiedReportFacts()
            let (system, prompt) = Feedback.internalReportPrompt(facts: facts, summary: summary)
            let text = try await self.ai.generate(system: system, prompt: prompt, json: true, temperature: 0.4)
            guard let first = Assistant.decode(Feedback.Draft.self, from: text) else {
                throw AppError("The AI did not return a usable report — please try again.")
            }
            let (draft, styleNote) = await self.polished(first)
            let note = factsNote + styleNote
            let name = DriveStructure.internalReportName(program: self.tour.name)
            let previous = self.tour.internalReportDocId
            // the internal report reads without references; a copy with the sources as endnotes shows where each
            // statement comes from (for checking, not linked on the program, no photos)
            let doc = try await self.createReportDocument(
                name: name, draft: draft, quotes: summary.quotes + summary.answers,
                sources: [], classification: Feedback.internalBanner,
                color: (0.72, 0.11, 0.11), highlightsHeading: "Selected voices", facts: facts) {
                Feedback.internalReportHTML(draft, summary: summary, facts: facts)
            }
            guard !doc.isEmpty else { throw AppError("Google Drive did not return the report document.") }
            self.busy = "Saving the copy with sources…"
            let sourcesName = DriveStructure.internalReportSourcesName(program: self.tour.name)
            let previousSources = self.tour.internalReportSourcesDocId
            var sourcesNote = ""
            do {
                let copy = try await self.createReportDocument(
                    name: sourcesName, draft: draft, quotes: summary.quotes + summary.answers,
                    sources: Feedback.sources(facts: facts, summary: summary, answers: true), classification: Feedback.internalBanner,
                    color: (0.72, 0.11, 0.11), highlightsHeading: "Selected voices", facts: facts, photos: false) {
                    Feedback.internalReportHTML(draft, summary: summary, facts: facts, withSources: true)
                }
                if !previousSources.isEmpty, previousSources != copy {
                    try? await self.google.renameFile(previousSources, to: "\(sourcesName) – previous version \(Date().formatted(date: .numeric, time: .shortened))")
                }
                self.tour.internalReportSourcesDocId = copy
            } catch {
                sourcesNote = " · copy with sources not saved: \(error.localizedDescription)"
            }
            self.busy = "Choosing photos…"
            if !previous.isEmpty, previous != doc {
                try? await self.google.renameFile(previous, to: "\(name) – previous version \(Date().formatted(date: .numeric, time: .shortened))")
            }
            let photoNote = await self.addReportPhotos(doc: doc, facts: facts, publication: false) + sourcesNote
            self.tour.internalReportDocId = doc
            if let u = URL(string: DriveStructure.docURL(doc)) { Platform.open(u) }
            // link it on the program (Report_Internal__c) so the team finds it; skipped if the field is not deployed yet
            if !self.tour.campaignId.isEmpty, self.salesforce.isConnected {
                do {
                    try await self.salesforce.setProgramLink(programId: self.tour.campaignId, field: SFMap["program.reportInternal"],
                                                             url: DriveStructure.docURL(doc))
                    self.flash("Internal report created in the tour folder and linked to the program — not for publication" + note + photoNote)
                } catch {
                    self.flash("Internal report created in the tour folder — not for publication (not linked in the database: \(error.localizedDescription))" + note + photoNote)
                }
            } else {
                self.flash("Internal report created in the tour folder — not for publication" + note + photoNote)
            }
        }
    }

    /// The user's recent Google files of the kind needed for this link (newest first).
    func recentFiles(for kind: DriveStructure.LinkedFile, nameContains: String = "") async throws -> [DriveStructure.DriveFile] {
        try await google.recentFiles(mimeType: kind.mimeType, nameContains: nameContains)
    }

    func linkedFileId(_ kind: DriveStructure.LinkedFile) -> String {
        switch kind {
        case .feedbackForm: return tour.feedbackFormId
        case .feedbackResponses: return tour.feedbackResponsesId
        case .report: return tour.reportDocId
        case .internalReport: return tour.internalReportDocId
        }
    }

    /// Links a chosen Google file (feedback form, responses sheet or report document) on the program; nil removes the link.
    func linkFile(_ kind: DriveStructure.LinkedFile, _ file: DriveStructure.DriveFile?) {
        run(file == nil ? "Removing the link…" : "Linking \(kind.title.lowercased())…") {
            guard !self.tour.campaignId.isEmpty else { throw AppError("Select the tour's program first.") }
            try await self.salesforce.setProgramLink(programId: self.tour.campaignId, field: SFMap[kind.mappingKey],
                                                     url: file.map { kind.url($0.id) })
            switch kind {
            case .feedbackForm:
                self.tour.feedbackFormId = file?.id ?? ""
                self.feedbackForm = nil; self.feedbackSummary = nil; self.feedbackLoadedFor = ""
            case .feedbackResponses: self.tour.feedbackResponsesId = file?.id ?? ""
            case .report: self.tour.reportDocId = file?.id ?? ""
            case .internalReport: self.tour.internalReportDocId = file?.id ?? ""
            }
            self.flash(file.map { "“\($0.name)” linked to the program" } ?? "\(kind.title) unlinked")
        }
    }

    // MARK: Team key file

    func exportTeamKeys(passphrase: String) throws -> Data {
        var secrets: [String: String] = [:]
        for item in TeamKeys.shareable { if let v = Keychain.get(item.key), !v.isEmpty { secrets[item.key] = v } }
        return try TeamKeys.seal(secrets: secrets, aiProvider: settings.aiProvider.rawValue, passphrase: passphrase)
    }

    /// Stores the keys from a team key file in this Mac's Keychain (existing values are replaced).
    func importTeamKeys(_ data: Data, passphrase: String) throws {
        let r = try TeamKeys.open(data, passphrase: passphrase)
        for (k, v) in r.secrets { Keychain.set(v, for: k) }
        if let p = r.aiProvider.flatMap(AIProvider.init(rawValue:)) { settings.aiProvider = p }
        refreshConnectionState()
        let names = TeamKeys.shareable.filter { r.secrets[$0.key] != nil }.map(\.label)
        flash("Imported: " + names.joined(separator: ", "))
    }

    // MARK: Participants & cleansing

    func loadParticipants() {
        run("Loading members…") {
            self.participants = try await self.salesforce.leads(campaignId: self.tour.campaignId)
            self.report = nil
            self.flash("\(self.participants.count) members loaded")
        }
    }

    var cleanser: Cleanser { Cleanser(settings: settings.cleansing, tourEnd: tour.endDate, requiredFields: requiredFields) }

    func runCleansing() {
        report = cleanser.run(participants)
        selectedChanges = Set(report?.changes.map(\.id) ?? [])
    }

    /// Selects only the phone-number conversions (international format) and saves them.
    func convertAllPhoneNumbers() {
        guard let report else { return }
        selectedChanges = Set(report.changes.filter { $0.field == .phone || $0.field == .emergencyPhone }.map(\.id))
        applySelectedChanges()
    }

    // MARK: Mails to members about their ID document (no document data in the mail; every mail is logged)

    /// Members who were asked to update / reminded in this session (shown in the list).
    var passportRequestSent: Set<String> = []
    var documentReminderSent: Set<String> = []

    /// Attendees with a problem in their ID-document data.
    var membersWithPassportProblems: [(member: Participant, problems: [PassportProblem])] {
        let c = cleanser
        return participants.map { ($0, c.passportProblems($0)) }.filter { !$0.1.isEmpty }
    }

    func requestPassportUpdates(_ ids: [String]) {
        let c = cleanser
        let targets = participants.filter { ids.contains($0.id) }.map { ($0, c.passportProblems($0)) }.filter { !$0.1.isEmpty }
        sendMemberMails(label: "update requests", targets.map { member, problems in
            (member, Assistant.passportUpdateMail(firstName: member[.firstName], tourName: tour.name, problems: problems,
                                                  signOffName: signOffName))
        }) { self.passportRequestSent.insert($0) }
    }

    func sendDocumentReminders() {
        sendMemberMails(label: "reminders", participants.map { member in
            (member, Assistant.bringDocumentMail(firstName: member[.firstName], tourName: tour.name,
                                                 documentType: member[.identificationType], tourStart: tour.startDate,
                                                 signOffName: signOffName))
        }) { self.documentReminderSent.insert($0) }
    }

    /// Sends one mail per member via Gmail and logs each on the member in Salesforce. One failure doesn't stop the rest.
    private func sendMemberMails(label: String, _ mails: [(Participant, (subject: String, body: String))], sent mark: @escaping (String) -> Void) {
        run("Sending \(mails.count) \(label)…") {
            var sent = 0, noEmail = 0, failed = 0, notLogged = 0
            for (member, mail) in mails {
                guard EmailRules.isValid(member[.email]) else { noEmail += 1; continue }
                do {
                    let how = try await self.sendViaGmail(to: member[.email], subject: mail.subject, body: mail.body,
                                                          whoId: member.id, whatId: nil)
                    if how.contains("failed") || how.contains("no database record") { notLogged += 1 }
                    sent += 1
                    mark(member.id)
                } catch { failed += 1 }
            }
            var note = "\(label.prefix(1).uppercased() + label.dropFirst()) sent to \(sent) members"
            if noEmail > 0 { note += " · \(noEmail) without a valid email" }
            if failed > 0 { note += " · \(failed) failed" }
            if notLogged > 0 { note += " · \(notLogged) not logged in the database" }
            if failed > 0 || notLogged > 0 { throw AppError(note) } else { self.flash(note) }
        }
    }

    func applySelectedChanges() {
        guard let report else { return }
        let chosen = report.changes.filter { selectedChanges.contains($0.id) }
        var updates: [String: [ParticipantField: String?]] = [:]
        for c in chosen { updates[c.participantId, default: [:]][c.field] = c.newValue }
        run("Saving \(chosen.count) corrections to the database…") {
            let results = try await self.salesforce.updateLeads(updates)
            let failed = results.filter { !$0.success }
            for c in chosen where !failed.contains(where: { $0.id == c.participantId }) {
                if let i = self.participants.firstIndex(where: { $0.id == c.participantId }) {
                    self.participants[i][c.field] = c.newValue
                }
            }
            self.runCleansing()
            if failed.isEmpty { self.flash("\(chosen.count) corrections saved") }
            else { self.lastError = "\(failed.count) records failed: " + failed.prefix(3).map { f in
                "\(self.participants.first { $0.id == f.id }?.displayName ?? "a member"): \(f.message)" }.joined(separator: " | ") }
        }
    }

    // MARK: Hosts

    func addHost(accountId: String, name: String) {
        var h = Host(name: name, accountId: accountId)
        run("Loading contacts of \(name)…") {
            h.contacts = try await self.salesforce.contacts(accountId: accountId)
            self.tour.hosts.append(h)
        }
    }

    func refreshContacts(_ hostId: UUID) {
        guard let i = tour.hosts.firstIndex(where: { $0.id == hostId }), let acc = tour.hosts[i].accountId else { return }
        run("Refreshing contacts…") { self.tour.hosts[i].contacts = try await self.salesforce.contacts(accountId: acc) }
    }

    // MARK: Exports

    @discardableResult
    func writeExport(sheet: XLSXWriter.Sheet, fileName: String, containsPassport: Bool, count: Int, upload: Bool) async throws -> ExportRecord {
        let data = XLSXWriter.build([sheet])
        let url = Store.exportsDirectory.appendingPathComponent(fileName)
        try data.write(to: url, options: [.atomic])
        var rec = ExportRecord(fileName: fileName, createdAt: Date(), localPath: url.path, driveFileId: nil,
                               containsPassportData: containsPassport, participantCount: count)
        if upload, google.isConnected, !tour.driveFolderId.isEmpty {
            rec.driveFileId = try await google.upload(name: fileName, data: data,
                mimeType: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", parent: tour.driveFolderId)
        }
        return rec
    }

    func exportHost(_ hostId: UUID, upload: Bool) {
        guard let i = tour.hosts.firstIndex(where: { $0.id == hostId }) else { return }
        guard !participants.isEmpty else { lastError = "Load members first (Registration phase)."; return }
        let host = tour.hosts[i]
        let errors = (report?.issues ?? []).filter { $0.severity == .error && ($0.field.map(host.requiredFields.contains) ?? false) }
        run("Exporting list for \(host.name)…") {
            let sheet = ParticipantExport.sheet(host: host, tour: self.tour, participants: self.participants)
            let rec = try await self.writeExport(sheet: sheet, fileName: ParticipantExport.fileName(host: host, tour: self.tour),
                                                 containsPassport: host.requiredFields.contains(where: \.isPassportData),
                                                 count: self.participants.count, upload: upload)
            self.tour.hosts[i].exports.append(rec)
            Platform.reveal(URL(fileURLWithPath: rec.localPath ?? ""))
            self.flash(errors.isEmpty ? "Export created" : "Export created — note: \(errors.count) data errors remain")
        }
    }

    /// Attendance sheet for the road: loads the attending members if needed, then the user chooses where to save it.
    func exportTourLists() {
        run("Preparing attendance list…") {
            if self.participants.isEmpty {
                guard !self.tour.campaignId.isEmpty else { throw AppError("Select the tour's program first.") }
                self.participants = try await self.salesforce.leads(campaignId: self.tour.campaignId)
                self.report = nil
            }
            guard !self.participants.isEmpty else { throw AppError("This program has no attending members yet.") }
            let sorted = self.participants.sorted { $0[.lastName] < $1[.lastName] }
            let attendance = XLSXWriter.Sheet(name: "Attendance", title: "\(self.tour.name) – attendance",
                headers: ["No.", "Last name", "First name", "Organization", "Phone", "Day 1", "Day 2", "Day 3", "Day 4"],
                rows: sorted.enumerated().map { [String($0.offset + 1), $0.element[.lastName], $0.element[.firstName], $0.element[.organization], $0.element[.phone], "", "", "", ""] })
            let data = XLSXWriter.build([attendance])
            let name = "\(self.tour.name.replacingOccurrences(of: "/", with: "-")) – attendance.xlsx"
            let url: URL?
            do { url = try Platform.saveFile(data, name: name, title: "Save attendance list") }
            catch { throw AppError("Could not save the attendance list: \(error.localizedDescription)") }
            guard let url else { return }
            self.flash("Attendance list ready: \(url.lastPathComponent) (\(sorted.count) attendees)")
        }
    }

    // MARK: Agenda / calendar

    /// Puts the host visits on the agenda (button): see `syncVisitsIntoAgenda`.
    func addVisitsToAgenda() {
        Task { await self.syncVisitsIntoAgenda(announce: true) }
    }

    /// Keeps the agenda in step with the host visits: every visit with a time that is not declined is an entry
    /// (unconfirmed = tentative); declined, deleted or time-less visits are removed with their calendar events.
    /// Then the calendars are updated.
    func syncVisitsIntoAgenda(announce: Bool = false) async {
        guard !tour.campaignId.isEmpty else { return }
        let r = AgendaFromVisits.merge(tour.agenda, visits: hostVisits, city: tour.city)
        if r.added + r.updated + r.removed.count > 0 { tour.agenda = r.agenda }
        for item in r.removed { await removeCalendarEvents(item) }
        if announce {
            let noTime = hostVisits.filter { !$0.isDeclined && $0.visitStart == nil }.count
            flash("Agenda: \(r.added) added, \(r.updated) updated, \(r.removed.count) removed"
                  + (noTime > 0 ? " · \(noTime) visits have no time yet" : ""))
        }
        scheduleCalendarSync()
    }

    private func removeCalendarEvents(_ item: AgendaItem) async {
        do {
            if let id = item.salesforceEventId, salesforce.isConnected { try await salesforce.deleteEvent(id) }
            if let id = item.googleEventId, google.isConnected { try await google.deleteEvent(calendarId: tour.googleCalendarId, eventId: id) }
        } catch { lastError = "Could not remove the calendar entry “\(item.title)”: \(error.localizedDescription)" }
    }

    func touchAgenda(_ item: AgendaItem) {
        var i = item
        i.modified = Date()
        // an entry of a host visit: the new time and place go to the Opportunity too (else the next refresh resets them)
        if let opp = item.opportunityId, let old = tour.agenda.first(where: { $0.id == item.id }),
           old.start != item.start || old.end != item.end || old.location != item.location, salesforce.isConnected {
            Task {
                do {
                    try await self.salesforce.updateVisitTime(opp, start: item.start, end: item.end, location: item.location)
                    if let v = self.hostVisits.firstIndex(where: { $0.id == opp }) {
                        self.hostVisits[v].visitStart = item.start; self.hostVisits[v].visitEnd = item.end; self.hostVisits[v].location = item.location
                    }
                } catch { self.lastError = "The visit in the database was not updated: \(error.localizedDescription)" }
            }
        }
        var t = tour
        if let idx = t.agenda.firstIndex(where: { $0.id == item.id }) { t.agenda[idx] = i } else { t.agenda.append(i) }
        t.agenda.sort { $0.start < $1.start }
        tour = t
        scheduleCalendarSync()
    }

    func deleteAgenda(_ item: AgendaItem) {
        tour.agenda.removeAll { $0.id == item.id }
        Task { await self.removeCalendarEvents(item) }
    }

    private var calendarSyncTask: Task<Void, Never>?

    /// Updates the calendars a moment after the last change (edits come in bursts while typing).
    func scheduleCalendarSync() {
        calendarSyncTask?.cancel()
        calendarSyncTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            await self.pushCalendar()
        }
    }

    /// Button: update the calendars now.
    func syncAgenda() {
        calendarSyncTask?.cancel()
        Task { await self.pushCalendar(announce: true) }
    }

    /// The calendar the app writes to (id = the account's email for the primary calendar), checked on first use.
    var calendarInUse: String?

    /// Writes changed agenda entries to Salesforce (Event on the visit or the program) and to Google Calendar
    /// (inviting the calendar guests). Runs automatically after changes.
    func pushCalendar(announce: Bool = false) async {
        let tourId = tour.id
        let pending = tour.agenda.filter(\.needsSync)
        guard !pending.isEmpty || announce else { return }
        guard salesforce.isConnected || google.isConnected else { return }
        let tz = TimeZone.current.identifier
        let guests = settings.google.calendarGuests
        var done = 0
        do {
            if google.isConnected, let c = try? await google.calendarInfo(tour.googleCalendarId).id { calendarInUse = c }
            for item in pending {
                guard tour.id == tourId else { return }       // another tour was opened meanwhile
                var synced = item
                let whatId = item.opportunityId ?? item.hostId.flatMap { hid in tour.hosts.first { $0.id == hid }?.accountId }
                    ?? (tour.campaignId.isEmpty ? nil : tour.campaignId)
                if salesforce.isConnected {
                    synced.salesforceEventId = try await salesforce.upsertEvent(item, whatId: whatId, tourName: tour.name)
                }
                if google.isConnected {
                    synced.googleEventId = try await google.upsertEvent(calendarId: tour.googleCalendarId, item: item, tourName: tour.name,
                                                                        attendees: guests, timeZone: tz)
                }
                synced.lastSynced = Date()
                // keep edits made while syncing: only the links and the sync time are written back
                if let i = tour.agenda.firstIndex(where: { $0.id == item.id }) {
                    tour.agenda[i].salesforceEventId = synced.salesforceEventId
                    tour.agenda[i].googleEventId = synced.googleEventId
                    if tour.agenda[i].modified == item.modified { tour.agenda[i].lastSynced = synced.lastSynced }
                }
                done += 1
            }
            if announce { flash("Calendar updated (\(done) entries)" + (calendarInUse.map { " · \($0)" } ?? "")) }
        } catch {
            lastError = "Calendar not updated: \(error.localizedDescription)"
        }
    }

    // MARK: Monitoring

    /// The refresh arrow: numbers, host visits and the officials on the letters.
    func refreshAll() {
        Task { await refreshMetrics() }
        if salesforceConnected, !tour.campaignId.isEmpty { loadHostVisits() }
    }

    func refreshMetrics() async {
        if google.isConnected {
            unreadCount = try? await google.estimate(query: "is:unread " + settings.google.inboxQuery)
        }
        if salesforce.isConnected, !tour.campaignId.isEmpty {
            memberCount = try? await salesforce.memberCount(campaignId: tour.campaignId)
            incompletePassports = try? await salesforce.incompletePassportCount(campaignId: tour.campaignId)
        }
    }

    // MARK: Knowledge base

    /// Current knowledge base text; re-read at most every 10 minutes (or when forced / the URL changed).
    func knowledgeBaseText(force: Bool = false) async -> String {
        if salesforce.isConnected, !tour.campaignId.isEmpty,
           let url = try? await salesforce.knowledgeBaseURL(programId: tour.campaignId) {
            knowledgeBaseURL = url
        } else if tour.campaignId.isEmpty {
            knowledgeBaseURL = KnowledgeBase.defaultURL
        }
        let fresh = kbLoadedAt.map { Date().timeIntervalSince($0) < 600 } ?? false
        if !force, fresh, kbLoadedURL == knowledgeBaseURL { return kbText }
        guard google.isConnected else { knowledgeBaseStatus = "Connect Google to read the knowledge base"; return kbText }
        guard let id = KnowledgeBase.documentId(from: knowledgeBaseURL) else { knowledgeBaseStatus = "Not a Google Docs link"; return "" }
        do {
            kbText = try await google.documentText(id: id)
            kbLoadedAt = Date(); kbLoadedURL = knowledgeBaseURL
            knowledgeBaseStatus = "Loaded \(kbText.count) characters at \(Date().formatted(date: .omitted, time: .shortened))"
        } catch let e as APIError where e.status == 403 || e.status == 404 {
            knowledgeBaseStatus = "No access — ask the owner to share the document with your Google account"
        } catch {
            knowledgeBaseStatus = "Could not read: \(error.localizedDescription)"
        }
        return kbText
    }

    /// Appends new, general facts from an approved reply to the knowledge base document.
    func learnFromReply(question: String, answer: String) async {
        guard ai.isConfigured, google.isConnected, let id = KnowledgeBase.documentId(from: knowledgeBaseURL) else { return }
        let kb = await knowledgeBaseText(force: true)
        let p = KnowledgeBase.learningPrompt(question: question, answer: answer, knowledgeBase: kb)
        guard let text = try? await ai.generate(system: p.system, prompt: p.prompt, json: true) else { return }
        let facts = KnowledgeBase.parseFacts(text)
        guard !facts.isEmpty else { return }
        do {
            try await google.appendToDocument(id: id, text: KnowledgeBase.appendix(facts: facts))
            _ = await knowledgeBaseText(force: true)
            flash("Knowledge base: \(facts.count) new fact\(facts.count == 1 ? "" : "s") added")
        } catch {
            knowledgeBaseStatus = "Could not update the knowledge base: \(error.localizedDescription)"
        }
    }

    func setKnowledgeBase(url: String) {
        run("Saving knowledge base link…") {
            guard KnowledgeBase.documentId(from: url) != nil else { throw AppError("Please paste a Google Docs link.") }
            try await self.salesforce.setKnowledgeBaseURL(programId: self.tour.campaignId, url: url)
            self.knowledgeBaseURL = url
            _ = await self.knowledgeBaseText(force: true)
        }
    }

    // MARK: Inbox

    func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                let minutes = max(self?.settings.assistant.pollMinutes ?? 0, 5)
                try? await Task.sleep(for: .seconds(Double(minutes) * 60))
                guard let self, self.google.isConnected, self.busy == nil, !self.scanning, self.settings.assistant.pollMinutes > 0 else { continue }
                self.scanning = true
                await self.processInbox()
                self.scanning = false
            }
        }
    }

    private(set) var scanning = false

    func refreshInbox() {
        guard !scanning else { return }   // never two scans at once
        scanning = true
        run("Scanning inbox…") { defer { self.scanning = false }; await self.processInbox() }
    }

    /// Opening the Inbox scans automatically, unless the last scan is less than `maxAge` seconds old.
    func scanInboxIfStale(maxAge: TimeInterval = 120) {
        guard googleConnected, !scanning else { return }
        if let last = lastScan, Date().timeIntervalSince(last) < maxAge { return }
        refreshInbox()
    }

    private func lookupSender(_ address: String) async -> [SFRecordRef] {
        if let c = senderCache[address] { return c }
        guard salesforce.isConnected else { return [] }
        let r = ((try? await salesforce.findUsers(email: address)) ?? []) + ((try? await salesforce.findPeople(email: address)) ?? [])
        senderCache[address] = r
        return r
    }

    private func gmailLabelQuery(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: " ", with: "-").replacingOccurrences(of: "/", with: "-")
    }

    /// Scan → identify sender → triage → highlight → log activity → propose records → draft replies (never sent automatically).
    func processInbox() async {
        let s = settings
        do {
            if myMailAddress.isEmpty { myMailAddress = (try? await google.myAddress()) ?? "" }
            let messages = try await google.listMessages(query: s.google.inboxQuery, max: 50)
            let kb = await knowledgeBaseText()
            let loggedLabel = try await google.labelId("Study Tour/Logged")
            let answeredLabel = try await google.labelId(s.google.answeredLabel)
            var items: [InboxItem] = []

            for m in messages {
                let matches = await lookupSender(m.fromAddress)
                let identity = Assistant.identify(address: m.fromAddress, tour: tour, salesforceMatches: matches)
                var item = inbox.first(where: { $0.id == m.id }) ?? InboxItem(message: m, identity: identity, triage: nil, important: false)
                item.identity = identity
                item.logged = m.labelIds.contains(loggedLabel)
                item.answered = item.answered || m.labelIds.contains(answeredLabel) || tour.handledMessageIds.contains(m.id)
                if identity.kind == .team { items.append(item); continue }

                // 1. triage (cached per message)
                if let cached = triageCache[m.id] { item.triage = cached }
                else if ai.isConfigured {
                    let p = Assistant.triagePrompt(m, identity: identity, tour: tour, knowledgeBase: kb, redact: s.gemini.redactNumbers)
                    if let text = try? await ai.generate(system: p.system, prompt: p.prompt, json: true),
                       let t = Assistant.decode(MailTriage.self, from: text) {
                        triageCache[m.id] = t
                        item.triage = t
                    }
                }

                // 2. importance: officials always, urgent keywords, or model says high
                let wasImportant = item.important
                item.important = identity.kind == .official || (item.triage?.isHigh ?? false)
                    || Assistant.hasUrgentKeyword(m, keywords: s.assistant.urgentKeywords)
                if item.important && !wasImportant && !m.labelIds.contains("STARRED") {
                    try? await google.addLabels(m.id, names: [s.google.importantLabel], star: true)
                }

                // 3. track as Salesforce activity
                let related = item.triage?.relatedToTour ?? (identity.kind != .unknown)
                if related, !item.logged, let rec = identity.record, rec.kind != .account {
                    try? await salesforce.logEmailTask(whoId: rec.id, whatId: rec.accountId, subject: m.subject,
                                                       body: MailBody.stripQuoted(m.body), date: m.date,
                                                       direction: .inbound, counterpart: m.fromAddress)
                    try? await google.addLabels(m.id, names: ["Study Tour/Logged"])
                    item.logged = true
                }

                // 4. propose new Lead / Contact for unknown, tour-related senders
                if item.proposal == nil, let t = item.triage, var p = Assistant.recordProposal(m, triage: t, identity: identity) {
                    p.possibleDuplicates = (try? await salesforce.findPeople(firstName: p.firstName, lastName: p.lastName)) ?? []
                    if p.kind == .contact {
                        let domain = p.email.split(separator: "@").last.map(String.init)
                        p.existingAccount = (try? await salesforce.findAccounts(name: p.organization, domain: domain))?.first
                    }
                    item.proposal = p
                }

                // 5. draft a reply for every mail that needs one — the user reviews and sends it, nothing is sent automatically
                if !item.answered, identity.kind != .team, let t = item.triage, t.needsReply,
                   t.relatedToTour || identity.kind != .unknown, item.draft == nil, ai.isConfigured {
                    let p = Assistant.replyPrompt(m, sender: identity.kind, greeting: identity.record?.greeting,
                                                  signOffName: signOffName, signOffFullName: signOffFullName,
                                                  tour: tour, knowledgeBase: kb,
                                                  settings: s.assistant, redact: s.gemini.redactNumbers)
                    if let text = try? await ai.generate(system: p.system, prompt: p.prompt, json: true, temperature: 0.3),
                       let d = Assistant.decode(DraftReply.self, from: text) {
                        item.draft = d
                        item.draftBody = ensureSignOff(d.body, to: identity.kind)
                        item.status = d.confident && (d.missingInfo ?? []).isEmpty && !d.body.contains("[CHECK")
                            ? "Draft ready — review and send" : "Draft ready — fill in the [CHECK] parts before sending"
                    }
                }
                items.append(item)
            }
            inbox = items.sorted { ($0.important ? 1 : 0, $0.message.date) > ($1.important ? 1 : 0, $1.message.date) }
            lastScan = Date()
            await refreshMetrics()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Sends from the Fulbright Gmail account (full thread stays in Gmail), then logs it as an
    /// activity on the Lead / Contact (+ Account) in Salesforce.
    @discardableResult
    func sendViaGmail(to: String, cc: [String] = [], subject: String, body: String, threadId: String? = nil,
                      inReplyTo: String? = nil, references: String? = nil,
                      attachments: [MailComposer.Attachment] = [],
                      whoId: String?, whatId: String?) async throws -> String {
        // "via …" line right under the name, then the user's own Gmail signature (once; replies already have it)
        let body = Assistant.withFooter(body, signature: (try? await google.gmailSignature()) ?? "")
        let raw = MailComposer.raw(to: to, cc: cc, subject: subject, body: body, attachments: attachments,
                                   inReplyTo: inReplyTo, references: references)
        try await google.send(raw: raw, threadId: threadId)
        guard let whoId else { return "Sent via Gmail (no database record to log on)" }
        do {
            let note = attachments.isEmpty ? "" : "\n\nAttachments: " + attachments.map(\.fileName).joined(separator: ", ")
            try await salesforce.logEmailTask(whoId: whoId, whatId: whatId, subject: subject, body: body + note,
                                              date: Date(), direction: .outbound, counterpart: to)
            return "Sent via Gmail, logged in the database"
        } catch {
            return "Sent via Gmail — logging in the database failed: \(error.localizedDescription)"
        }
    }

    /// CCs for the reply: what the user set, else everyone who was on the original mail ("reply all").
    func replyCC(for item: InboxItem) -> [String] {
        item.replyCC ?? Assistant.replyCC(item.message, ownAddress: myMailAddress)
    }

    func setReplyCC(_ itemId: String, _ cc: [String]) {
        if let i = inbox.firstIndex(where: { $0.id == itemId }) { inbox[i].replyCC = cc }
    }

    /// Replies in the original Gmail thread and marks the message as answered.
    @discardableResult
    func sendReply(_ item: InboxItem, body: String) async throws -> String {
        let m = item.message
        let full = Assistant.composeBody(body, signature: (try? await google.gmailSignature()) ?? "", original: m)
        // incoming email on the member (if the scan has not logged it yet)
        if !item.logged, let rec = item.identity.record, rec.kind == .lead || rec.kind == .contact {
            try? await salesforce.logEmailTask(whoId: rec.id, whatId: rec.accountId, subject: m.subject, body: MailBody.stripQuoted(m.body),
                                               date: m.date, direction: .inbound, counterpart: m.fromAddress)
            try? await google.addLabels(m.id, names: ["Study Tour/Logged"])
        }
        // outgoing reply via Gmail (same thread), logged on the member
        let how = try await sendViaGmail(to: m.fromAddress, cc: replyCC(for: item), subject: Assistant.replySubject(m.subject), body: full,
                                         threadId: m.threadId, inReplyTo: m.rfcMessageId, references: m.references,
                                         whoId: item.identity.record?.id, whatId: item.identity.record?.accountId)
        try? await google.addLabels(m.id, names: [settings.google.answeredLabel])
        try? await google.archive(m.id)
        tour.handledMessageIds.append(m.id)
        // learn: new general facts from the approved answer go into the knowledge base
        Task { await self.learnFromReply(question: MailBody.stripQuoted(m.body), answer: body) }
        return how
    }

    func sendManually(_ itemId: String) {
        guard let item = inbox.first(where: { $0.id == itemId }) else { return }
        run("Sending via Gmail…") {
            let how = try await self.sendReply(item, body: item.draftBody)
            if let j = self.inbox.firstIndex(where: { $0.id == itemId }) {
                self.inbox[j].answered = true
                self.inbox[j].status = how
            }
            self.flash(how)
        }
    }

    func draftReply(_ itemId: String) {
        guard let i = inbox.firstIndex(where: { $0.id == itemId }) else { return }
        let m = inbox[i].message
        let sender = inbox[i].identity.kind
        let greeting = inbox[i].identity.record?.greeting
        run("Drafting reply with Gemini…") {
            let kb = await self.knowledgeBaseText()
            let p = Assistant.replyPrompt(m, sender: sender, greeting: greeting, signOffName: self.signOffName,
                                          signOffFullName: self.signOffFullName, tour: self.tour, knowledgeBase: kb, settings: self.settings.assistant, redact: self.settings.gemini.redactNumbers)
            let text = try await self.ai.generate(system: p.system, prompt: p.prompt, json: true, temperature: 0.3)
            guard let d = Assistant.decode(DraftReply.self, from: text) else { throw AppError("Could not read Gemini's reply") }
            if let j = self.inbox.firstIndex(where: { $0.id == itemId }) {
                self.inbox[j].draft = d
                self.inbox[j].draftBody = self.ensureSignOff(d.body, to: sender)
            }
        }
    }

    /// Creates the proposed Lead or Contact (+Account) after re-checking that it doesn't exist.
    /// Archives a mail that needs no action: removed from the Gmail inbox and from the list — nothing is logged or sent.
    func archiveMail(_ itemId: String) {
        guard let i = inbox.firstIndex(where: { $0.id == itemId }) else { return }
        let next = inbox.indices.contains(i + 1) ? inbox[i + 1].id : (i > 0 ? inbox[i - 1].id : nil)
        run("Archiving…") {
            try await self.google.archive(itemId)
            self.inbox.removeAll { $0.id == itemId }
            if self.inboxSelection == itemId { self.inboxSelection = next }
            self.flash("Archived")
        }
    }

    /// "Add sender to Salesforce": prepares the review card for an unknown sender (nothing is written yet).
    func proposeRecord(_ itemId: String) {
        guard let item = inbox.first(where: { $0.id == itemId }) else { return }
        run("Checking the database for this sender…") {
            var p = Assistant.manualProposal(item.message, triage: item.triage)
            if let existing = try await self.salesforce.findPeople(email: p.email).first {
                self.senderCache[p.email] = [existing]
                throw AppError("\(existing.name) already exists in the database as \(existing.kind.displayName).")
            }
            p.possibleDuplicates = (try? await self.salesforce.findPeople(firstName: p.firstName, lastName: p.lastName)) ?? []
            let domain = p.email.split(separator: "@").last.map(String.init)
            p.existingAccount = (try? await self.salesforce.findAccounts(name: p.organization, domain: domain))?.first
            if let i = self.inbox.firstIndex(where: { $0.id == itemId }) { self.inbox[i].proposal = p }
            self.reviewingProposal = itemId
        }
    }

    func createRecord(_ itemId: String, proposal p: RecordProposal) {
        guard let i = inbox.firstIndex(where: { $0.id == itemId }) else { return }
        let m = inbox[i].message
        reviewingProposal = nil
        run("Creating \(p.kind.displayName)…") {
            // Duplicate check right before writing.
            if let existing = try await self.salesforce.findPeople(email: p.email).first {
                self.senderCache[p.email] = [existing]
                self.inbox[i].proposal = nil
                throw AppError("\(existing.name) already exists as \(existing.kind.displayName) — nothing created.")
            }
            let whoId: String
            var whatId: String?
            switch p.kind {
            case .lead:
                whoId = try await self.salesforce.create("Lead", [
                    "FirstName": p.firstName, "LastName": p.lastName.isEmpty ? p.email : p.lastName, "Email": p.email,
                    "Company": p.organization.isEmpty ? "[not provided]" : p.organization,
                    "Title": p.jobTitle, SFMap["member.leadSource"]: SFMap["member.leadSourceValue"]])
                try await self.salesforce.addToCampaign(leadId: whoId, campaignId: self.tour.campaignId)
            case .contact:
                var accountId = p.existingAccount?.id
                if accountId == nil {
                    let domain = p.email.split(separator: "@").last.map(String.init) ?? ""
                    var fields: [String: Any] = ["Name": p.organization.isEmpty ? domain : p.organization]
                    if !EmailRules.freemailDomains.contains(domain) { fields["Website"] = domain }
                    accountId = try await self.salesforce.create("Account", fields)
                }
                whatId = accountId
                var contact: [String: Any] = [
                    "FirstName": p.firstName, "LastName": p.lastName.isEmpty ? p.email : p.lastName,
                    "Email": p.email, "Title": p.jobTitle, "AccountId": accountId!]
                if p.vip, try await self.salesforce.hasContactVIP() { contact[SFMap["contact.vip"]] = true }
                if try await self.salesforce.fieldNames(of: "Contact").contains(SFMap["contact.greeting"]) {
                    contact[SFMap["contact.greeting"]] = String(Assistant.defaultGreeting(suggested: p.greeting, firstName: p.firstName).prefix(100))
                }
                whoId = try await self.salesforce.create("Contact", contact)
            }
            try await self.salesforce.logEmailTask(whoId: whoId, whatId: whatId, subject: m.subject,
                                                   body: MailBody.stripQuoted(m.body), date: m.date,
                                                   direction: .inbound, counterpart: m.fromAddress)
            try? await self.google.addLabels(m.id, names: ["Study Tour/Logged"])
            self.senderCache[p.email] = nil
            self.inbox[i].proposal = nil
            self.inbox[i].logged = true
            self.inbox[i].identity = SenderIdentity(kind: p.kind == .lead ? .attendee : .official,
                record: SFRecordRef(kind: p.kind == .lead ? .lead : .contact, id: whoId, name: "\(p.firstName) \(p.lastName)",
                                    email: p.email, accountId: whatId, accountName: p.organization,
                                    vip: p.kind == .contact && p.vip,
                                    greeting: p.kind == .contact ? Assistant.defaultGreeting(suggested: p.greeting, firstName: p.firstName) : nil),
                source: "Created now")
            self.flash("\(p.kind.displayName.capitalized) created and email logged")
        }
    }

    // MARK: Follow-up campaigns (children of the program)

    /// The follow-up campaign of this kind, if it was created (it shows up as linked program).
    func followUpCampaign(_ kind: FollowUpCampaign.Kind) -> LinkedProgram? {
        let name = FollowUpCampaign.name(kind, programName: tour.campaignName.isEmpty ? tour.name : tour.campaignName)
        return tour.programs.first { $0.name == name }
    }

    /// Creates the thank-you (hosts and organizers) or survey (attendees) campaign as a child of the program and
    /// adds its members. Clicking again adds people who joined since.
    func createFollowUpCampaign(_ kind: FollowUpCampaign.Kind) {
        run("Creating the \(kind.title.lowercased()) campaign…") {
            guard !self.tour.campaignId.isEmpty else { throw AppError("Select the tour's program first.") }
            let programName = self.tour.campaignName.isEmpty ? self.tour.name : self.tour.campaignName
            let detail = kind == .survey && !self.tour.feedbackFormId.isEmpty
                ? "Feedback form: \(DriveStructure.formEditURL(self.tour.feedbackFormId))" : ""
            let r = try await self.salesforce.syncFollowUpCampaign(kind, programId: self.tour.campaignId,
                                                                   programName: programName, detail: detail)
            if !self.tour.programs.contains(where: { $0.id == r.campaignId }) {
                self.tour.programs.append(LinkedProgram(id: r.campaignId, name: r.name, purpose: kind.title))
                self.save()
            }
            if r.people.isEmpty {
                self.lastError = kind == .thankYou
                    ? "No contacts found on the host visits — add the people as contact roles on the opportunities."
                    : "No attending members found on the program."
            } else if !r.failed.isEmpty {
                self.lastError = r.summary + ". \(r.failed.count) could not be added: " + r.failed.prefix(3).joined(separator: " | ")
            } else {
                self.flash(r.summary)
            }
        }
    }

    // MARK: Attendee lists for host organizations

    func loadHostVisits() {
        guard !tour.campaignId.isEmpty else { return }
        run("Loading host visits (Opportunities)…") {
            self.hostVisits = try await self.salesforce.hostVisits(programId: self.tour.campaignId)
            try await self.refreshLetterContacts()      // officials (contact roles) shown on the letters
            await self.syncVisitsIntoAgenda()
        }
    }

    /// Downloads the host's Excel form from the Opportunity, maps its columns (Gemini sees headers only),
    /// fills in the attending members locally and prepares the email — for review before sending.
    #if os(macOS)
    func prepareHostList(_ visit: HostVisit) {
        run("Preparing attendee list for \(visit.organization)…") {
            guard let file = try await self.salesforce.spreadsheets(on: visit.id).first else {
                throw AppError("No Excel form attached to the host visit “\(visit.name)”. Attach the host's template to the host visit in the database first.")
            }
            let template = try XLSXTemplate(data: try await self.salesforce.download(versionId: file.id))
            let preview = try template.preview()
            var mapping: TemplateMapping?
            var source = "header keywords"
            if self.ai.isConfigured {
                let p = TemplateMapper.prompt(preview)
                if let text = try? await self.ai.generate(system: p.system, prompt: p.prompt, json: true),
                   let m = TemplateMapper.parse(text, preview: preview) { mapping = m; source = self.ai.name }
            }
            guard let base = mapping ?? TemplateMapper.fallback(preview) else {
                throw AppError("Could not recognise the columns of “\(file.title)”. Please check the form.")
            }
            if self.participants.isEmpty {
                self.participants = try await self.salesforce.leads(campaignId: self.tour.campaignId)
            }
            var d = HostListDraft(visit: visit, file: file, template: template, mapping: try template.enrich(base), mappingSource: source)
            d.subject = "Attendee list – \(self.tour.name)\(visit.visitStart.map { " – visit on " + $0.formatted(date: .long, time: .omitted) } ?? "")"
            let greeting = visit.recipientGreeting.isEmpty ? "Dear \(visit.recipientName.isEmpty ? "Sir or Madam" : visit.recipientName)," :
                (visit.recipientGreeting.hasSuffix(",") ? visit.recipientGreeting : visit.recipientGreeting + ",")
            d.body = """
            \(greeting)

            please find attached the list of participants of the Fulbright study tour “\(self.tour.name)”\(visit.visitStart.map { " for our visit on " + $0.formatted(date: .long, time: .shortened) } ?? ""), entered in your form.

            Please do not hesitate to contact us if you need any further information.

            \(Assistant.signOff(self.signOffFullName))
            """
            try self.refill(&d)
            self.hostListDrafts[visit.id] = d
        }
    }

    /// Re-applies the (possibly edited) mapping to the template.
    func refill(_ d: inout HostListDraft) throws {
        d.filled = try d.template.filled(with: participants, mapping: d.mapping)
        d.participantCount = participants.count
        d.missing = d.mapping.columns.compactMap { c -> String? in
            guard case .field(let f) = c.source else { return nil }
            let n = participants.filter { $0[f].isEmpty }.count
            return n > 0 ? "\(n) member(s) without \(f.label) (column \(c.column))" : nil
        }
        let url = Store.exportsDirectory.appendingPathComponent(d.fileName(tour: tour.name))
        try d.filled?.write(to: url, options: [.atomic])
        d.localURL = url
    }

    func updateMapping(_ visitId: String, column: String, source: ColumnSource) {
        guard var d = hostListDrafts[visitId], let i = d.mapping.columns.firstIndex(where: { $0.column == column }) else { return }
        d.mapping.columns[i].source = source
        do { try refill(&d); hostListDrafts[visitId] = d } catch { lastError = error.localizedDescription }
    }

    /// Sends the filled form via Gmail to the Opportunity's recipient and logs it in Salesforce:
    /// email activity on the recipient (+ Opportunity) and a data-disclosure record on every member.
    func sendHostList(_ visitId: String) {
        guard let d = hostListDrafts[visitId], let data = d.filled else { return }
        run("Sending attendee list to \(d.visit.organization)…") {
            guard EmailRules.isValid(d.visit.recipientEmail) else {
                throw AppError("Set the “Attendee List Recipient” (with email) on the Opportunity first.")
            }
            let how = try await self.sendViaGmail(to: d.visit.recipientEmail, subject: d.subject, body: d.body,
                                                  attachments: [.init(fileName: d.fileName(tour: self.tour.name), mimeType: MailComposer.Attachment.xlsxMime, data: data)],
                                                  whoId: d.visit.recipientId, whatId: d.visit.id)
            // record of disclosure on each member (GDPR accountability)
            let fields = d.mapping.columns.compactMap { c -> ParticipantField? in if case .field(let f) = c.source { return f } else { return nil } }
            try? await self.salesforce.createTasks(self.participants.map {
                ["WhoId": $0.id, "Subject": "Data protection: attendee data sent to \(d.visit.organization)",
                 "Description": "Shared fields: \(fields.map(\.label).joined(separator: ", ")).\nRecipient: \(d.visit.recipientName) <\(d.visit.recipientEmail)>.\nVisit: \(d.visit.name).",
                 "Status": SFMap["task.completedValue"], "Priority": SFMap["task.priorityValue"], "ActivityDate": Dates.iso(Date())]
            })
            self.hostListDrafts[visitId]?.sentAt = Date()
            // passport data stays in Salesforce only: remove the local copy of the filled form
            if let url = d.localURL { try? FileManager.default.removeItem(at: url) }
            self.hostListDrafts[visitId]?.localURL = nil
            self.flash(how)
        }
    }
    #endif

    // MARK: Data protection scrub

    /// Clears the fixed set of personal-data fields on ALL members of the program, whatever their attendance status.
    func scrubSalesforce() {
        let fields = ParticipantField.defaultScrub
        run("Deleting passport data…") {
            let ids = try await self.salesforce.programLeadIdsWithData(campaignId: self.tour.campaignId, in: fields)
            let updates = Dictionary(uniqueKeysWithValues: ids.map { ($0, Dictionary(uniqueKeysWithValues: fields.map { ($0, Optional<String>.none) })) })
            let results = try await self.salesforce.updateLeads(updates)
            let ok = results.filter(\.success).count
            // Data-protection record on each affected member (Lead)
            try await self.salesforce.createTasks(results.filter(\.success).map {
                SalesforceClient.dataProtectionTask(leadId: $0.id, fields: fields, scope: "Program \(self.tour.campaignName)")
            })
            self.tour.scrubLog.append(ScrubLogEntry(date: Date(), action: "Database fields cleared",
                detail: fields.map(\.label).joined(separator: ", ") + (results.count > ok ? " — \(results.count - ok) failed" : ""), count: ok))
            for i in self.participants.indices { for f in fields { self.participants[i].values[f] = nil } }
            self.flash("Cleared on \(ok) members")
        }
    }

    /// Admin only: clears passport fields on every (unconverted) Lead in the org.
    func scrubOrgWide() {
        let fields = ParticipantField.defaultScrub
        run("Deleting passport data for all members…") {
            guard try await self.salesforce.hasModifyAllData() else { throw AppError("Only database administrators (Modify All Data) can run the deletion for all members.") }
            let ids = try await self.salesforce.leadIdsWithData(in: fields)
            let updates = Dictionary(uniqueKeysWithValues: ids.map { ($0, Dictionary(uniqueKeysWithValues: fields.map { ($0, Optional<String>.none) })) })
            let results = try await self.salesforce.updateLeads(updates)
            let ok = results.filter(\.success).count
            try await self.salesforce.createTasks(results.filter(\.success).map {
                SalesforceClient.dataProtectionTask(leadId: $0.id, fields: fields, scope: "Org-wide deletion by an administrator")
            })
            let converted = try await self.salesforce.convertedLeadCountWithData(in: fields)
            self.tour.scrubLog.append(ScrubLogEntry(date: Date(), action: "ALL MEMBERS: database fields cleared",
                detail: fields.map(\.label).joined(separator: ", ")
                    + (results.count > ok ? " — \(results.count - ok) failed" : "")
                    + (converted > 0 ? " — \(converted) converted members are read-only and were skipped" : ""), count: ok))
            for i in self.participants.indices { for f in fields { self.participants[i].values[f] = nil } }
            self.flash("Cleared on \(ok) members org-wide")
        }
    }

    func deleteExports() {
        run("Deleting exported files…") {
            var t = self.tour
            var n = 0
            for h in t.hosts.indices {
                for e in t.hosts[h].exports.indices where t.hosts[h].exports[e].deletedAt == nil {
                    let rec = t.hosts[h].exports[e]
                    if let p = rec.localPath { try? FileManager.default.removeItem(atPath: p) }
                    if let id = rec.driveFileId { try await self.google.deleteFile(id) }
                    t.hosts[h].exports[e].deletedAt = Date()
                    n += 1
                }
            }
            // tour lists and any other leftovers in the export folder
            for f in (try? FileManager.default.contentsOfDirectory(atPath: Store.exportsDirectory.path)) ?? [] {
                try? FileManager.default.removeItem(at: Store.exportsDirectory.appendingPathComponent(f)); n += 1
            }
            t.scrubLog.append(ScrubLogEntry(date: Date(), action: "Export files deleted", detail: "Local + Google Drive", count: n))
            self.tour = t
            self.flash("\(n) files deleted")
        }
    }

    // MARK: Team chat (Google Chat space, as the signed-in Google user)

    var chatSpace: String { settings.google.effectiveChatSpace }
    var chatReady: Bool { googleConnected && !chatSpace.isEmpty }

    /// Puts text into the chat composer for review — nothing is posted until the user presses Send.
    func shareToTeam(_ text: String) {
        chatDraft = text
        if !chatReady { flash("Choose the team's Google Chat space in Settings first") }
    }

    func refreshChat() async {
        guard chatReady else { chatMessages = []; return }
        let space = chatSpace
        do {
            if chatSpaceLoaded != space {
                chatMessages = []
                myChatUserId = (try? await google.chatMyUserId(space: space)) ?? ""
                if settings.google.chatSpaceTitle.isEmpty, let s = try? await google.chatSpace(space) {
                    settings.google.chatSpaceTitle = s.name
                }
                chatSpaceLoaded = space
            }
            var msgs = try await google.chatMessages(space: space)
            for i in msgs.indices where msgs[i].senderName.isEmpty {
                msgs[i].senderName = await chatName(msgs[i].senderId)
            }
            chatMessages = msgs
            chatError = nil
        } catch {
            chatError = error.localizedDescription
        }
    }

    private func chatName(_ userId: String) async -> String {
        if userId == myChatUserId { return "You" }
        if let n = chatNames[userId] { return n }
        let n = (try? await google.personName(chatUserId: userId)).flatMap { $0.isEmpty ? nil : $0 } ?? "Team member"
        chatNames[userId] = n
        return n
    }

    func sendChat() {
        let text = chatDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard chatReady, !text.isEmpty, !chatSending else { return }
        chatSending = true
        Task {
            defer { chatSending = false }
            do {
                try await google.postChatMessage(space: chatSpace, text: text)
                chatDraft = ""
                await refreshChat()
            } catch {
                chatError = error.localizedDescription
            }
        }
    }

    func startChatPolling() {
        chatTask?.cancel()
        chatTask = Task { [weak self] in
            while !Task.isCancelled {
                // poll only while the app is in front (saves quota); otherwise check once a minute
                if let self, self.chatReady, Platform.isActive || self.chatMessages.isEmpty { await self.refreshChat() }
                try? await Task.sleep(for: .seconds(Platform.isActive ? 20 : 60))
            }
        }
    }
}

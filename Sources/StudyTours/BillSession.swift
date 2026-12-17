#if os(macOS)
import SwiftUI
import AppKit
import StudyToursCore

/// Bill's state: the current conversation (a new, empty one at launch), the chat history (saved per user, in iCloud
/// Drive when available), the answer streaming in, an open approval card and the
/// read-only switch. Drives `ChatEngine`; the rules themselves live in Core.
@MainActor
@Observable
final class BillSession {
    struct PendingApproval: Identifiable {
        let id = UUID()
        let tool: String
        let plan: ActionPlan
        let program: String
    }

    private unowned let app: AppState

    private(set) var conversation: BillConversation
    /// Saved chats, newest first.
    private(set) var history: [BillChatStore.Summary] = []
    /// The last problem saving a chat (shown in the history list).
    var historyProblem: String?
    @ObservationIgnored let store = BillChatStore.standard()
    /// Text of the answer being written (not yet part of a message).
    private(set) var streaming = ""
    private(set) var isRunning = false
    private(set) var pending: PendingApproval?
    var error: String?
    var draft = ""

    /// The read-only switch: off at every launch; set only from the window's toggle.
    var allowsChanges = false {
        didSet { permission.set(allowsChanges) }
    }

    @ObservationIgnored private let permission = ChangePermission()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var approval: CheckedContinuation<ApprovalDecision, Never>?
    /// One instance per provider and conversation (the Claude provider remembers per conversation whether to
    /// drop saved reasoning). Which one is used follows the provider chosen in Settings.
    @ObservationIgnored private var providers: [AIProvider: any ChatProvider] = [:]
    @ObservationIgnored private let log = AssistantLog()
    /// Audit trail: prompts and answers become Tasks on the program in Salesforce.
    @ObservationIgnored private var audit: BillAuditWriter!
    /// The turn being answered: where the prompt is in the conversation and the program it was asked about.
    @ObservationIgnored private var turn: (index: Int, programId: String, programName: String)?
    /// The last audit write that failed (shown under the chat until the next one succeeds).
    var auditProblem: String?
    @ObservationIgnored private let base: [any AssistantIntegration]
    @ObservationIgnored private let optional: [any AssistantIntegration]
    /// Tools and system prompt are fixed for the whole conversation (Claude's prompt prefix must not change);
    /// both are rebuilt when a new chat starts.
    @ObservationIgnored private(set) var registry: ToolRegistry
    @ObservationIgnored private var systemPrompt: String

    init(app: AppState) {
        self.app = app
        let sf = app.salesforce, google = app.google, pandaDoc = app.pandaDoc, stripe = StripeClient(), linkedIn = app.linkedIn
        base = [
            SalesforceIntegration(api: sf, isConnected: { sf.isConnected }),
            GoogleDriveIntegration(api: google, isConnected: { google.isConnected }),
            GmailIntegration(api: google, isConnected: { google.isConnected }),
            PandaDocIntegration(api: pandaDoc, salesforce: sf, isConnected: { pandaDoc.isConfigured }),
            StripeIntegration(api: stripe, isConnected: { stripe.isConfigured }),
            GoogleCalendarIntegration(api: google, isConnected: { google.isConnected },
                                      tour: { [weak app] in await app?.billCalendar() }),
            TeamChatIntegration(api: google, isConnected: { google.isConnected },
                                space: { [weak app] in await app?.billChatSpace() }),
            TourIntegration(access: TourAccess(
                agenda: { [weak app] in await app?.billAgenda() },
                saveAgenda: { [weak app] item in
                    guard let app else { throw AppError("The app is closing.") }
                    try await app.billSaveAgenda(item)
                },
                feedback: { [weak app] in try await app?.billFeedback() })),
            WebSearchIntegration(search: { [ai = app.ai] q in try await ai.webSearch(q) },
                                 isConnected: { [ai = app.ai] in ai.isConfigured },
                                 providerName: { [ai = app.ai] in ai.name }),
        ]
        var optional: [any AssistantIntegration] = [
            LinkedInIntegration(api: linkedIn, isConnected: { linkedIn.isConfigured && linkedIn.isConnected },
                                tour: { [weak app] in await app?.linkedInTourWindow() },
                                tourPostsLoaded: { [weak app] posts in await app?.saveTourPostPictures(posts) },
                                saveTourPictures: { [weak app] in
                                    guard let app else { throw AppError("The app is closing.") }
                                    return try await app.billSaveLinkedInPictures()
                                },
                                pictures: { [weak app] posts in await app?.cachedPictures(for: posts) ?? posts }),
        ]
        #if os(macOS)
        // read-only, the selected program's group only
        optional.append(WhatsAppIntegration(messages: { [weak app] from, to in try await app?.billWhatsApp(from: from, to: to) },
                                            me: { [weak app] in await app?.whatsAppMe ?? "" }))
        #endif
        self.optional = optional
        // Every launch starts with a new chat; earlier ones are in the history. (The single-chat file of early
        // versions is removed.)
        BillConversation.delete()
        let c = BillConversation(optionalIntegrations: Self.available(app))
        conversation = c
        registry = ToolRegistry(base, optional: optional, enabled: c.optionalIntegrations ?? [])
        systemPrompt = BillPersona.systemPrompt(integrations: registry.integrations)
        audit = BillAuditWriter(
            write: { fields in _ = try await sf.create("Task", fields) },
            onError: { [weak self] m in Task { @MainActor in self?.auditProblem = m } })
        refreshHistory()
    }

    /// Whether prompts and answers are being recorded (a program is selected and the database is connected).
    var isRecording: Bool { scope != nil && app.salesforce.isConnected }

    private var userName: String? { app.users.first { $0.id == app.currentUserId }?.name }

    private func record(_ kind: BillAudit.Kind, _ text: String, programId: String, programName: String,
                        actions: [String] = [], note: String? = nil) {
        guard app.salesforce.isConnected else { return }
        let e = BillAudit.Entry(kind: kind, text: text, programId: programId, programName: programName,
                                chatId: conversation.id, provider: providerName, userName: userName,
                                actions: actions, note: note)
        let a = audit!
        Task { await a.record(e) }
    }

    /// The AI provider chosen in Settings (Claude or Gemini) — the same for all of the app's AI features.
    var aiProvider: AIProvider { app.settings.aiProvider }
    var providerName: String { aiProvider.rawValue }

    private func currentProvider() -> any ChatProvider {
        if let p = providers[aiProvider] { return p }
        let p: any ChatProvider
        switch aiProvider {
        case .claude: p = ClaudeChatProvider(client: app.claude)
        case .gemini: p = GeminiChatProvider(client: app.gemini)
        }
        providers[aiProvider] = p
        return p
    }

    /// Optional integrations that are set up on this Mac; a new chat includes exactly these.
    private static func available(_ app: AppState) -> [String] {
        var ids = app.linkedIn.isConfigured ? [LinkedInIntegration.integrationId] : []
        #if os(macOS)
        if app.whatsAppAvailable { ids.append(WhatsAppIntegration.integrationId) }
        #endif
        return ids
    }

    /// Whether a system is available in this chat right now (e.g. LinkedIn), for features that need it.
    func has(_ integrationId: String) -> Bool { registry.has(integrationId) }

    // MARK: Situation

    var isConfigured: Bool {
        switch aiProvider {
        case .claude: return app.claude.isConfigured
        case .gemini: return app.gemini.isConfigured
        }
    }

    var scope: ProgramScope? {
        let t = app.tour
        guard !t.campaignId.isEmpty else { return nil }
        return ProgramScope(programId: t.campaignId, programName: t.name, driveFolderId: t.driveFolderId.isEmpty ? nil : t.driveFolderId)
    }

    var programName: String? { scope?.programName }
    var phase: PhaseID? { BillPersona.currentPhase(of: app.tour.tasks) }
    var connectedSystems: [String] { registry.integrations.filter(\.isConnected).map(\.displayName) }
    var suggestedPrompts: [String] { BillPersona.suggestedPrompts(for: phase) }

    private var contextNote: String {
        let s = scope
        let user = userName
        return BillPersona.contextNote(
            BillPersona.Context(programName: s?.programName, programId: s?.programId, phase: s == nil ? nil : phase,
                                today: Date(), userName: user, allowsChanges: allowsChanges),
            connected: connectedSystems)
    }

    // MARK: Actions

    func send(_ text: String? = nil) {
        let message = (text ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, !isRunning else { return }
        guard isConfigured else { error = "Enter a \(providerName) API key in Settings first."; return }
        if text == nil { draft = "" }
        error = nil; auditProblem = nil
        if conversation.title == nil { conversation.title = BillConversation.title(from: message); conversation.created = Date() }
        if conversation.programName == nil { conversation.programName = scope?.programName }
        conversation.addUserMessage(message, context: contextNote)
        persist()
        if let s = scope {
            turn = (conversation.messages.count - 1, s.programId, s.programName)
            record(.prompt, message, programId: s.programId, programName: s.programName)
        } else {
            turn = nil
        }

        let (events, sink) = AsyncStream<ChatEvent>.makeStream()
        let engine = ChatEngine(provider: currentProvider(), registry: registry, scope: scope, log: log, chatId: conversation.id,
                                allowsChanges: { [permission] in permission.allowsChanges },
                                approve: { [weak self] tool, plan in
                                    guard let self else { return .rejected }
                                    return await self.requestApproval(tool, plan)
                                },
                                onEvent: { sink.yield($0) })
        let system = systemPrompt, history = conversation.messages, chat = conversation.id
        isRunning = true
        task = Task { [weak self] in
            let consumer = Task { @MainActor [weak self] in
                for await e in events { self?.handle(e, chat: chat) }
            }
            let outcome = await engine.respond(system: system, history: history)
            sink.finish()
            await consumer.value
            self?.finish(outcome, chat: chat)
        }
    }

    /// Events of a conversation the user has since replaced ("New chat") are dropped.
    private func handle(_ e: ChatEvent, chat: UUID) {
        // also for a chat the user has left, and after an error: part of the change may have been saved
        if case .toolFinished(_, let name, _, _, _) = e, registry.mayChangeData(tool: name) { app.billChangedData() }
        guard chat == conversation.id else { return }
        switch e {
        case .textDelta(let t): streaming += t
        case .message(let m):
            if m.role == .assistant { streaming = "" }
            conversation.apply(e)
        default: conversation.apply(e)
        }
    }

    private func finish(_ outcome: ChatOutcome, chat: UUID) {
        guard chat == conversation.id else { return }
        conversation.tokens += outcome.tokens
        conversation.closeOpenToolCalls()
        if let t = turn {
            let a = conversation.answer(after: t.index)
            let note: String?
            switch outcome.end {
            case .completed: note = nil
            case .cancelled: note = "stopped by the user"
            case .refused: note = "\(providerName) declined to answer (safety filter)"
            case .truncated: note = "the answer was cut off (too long)"
            case .roundLimit: note = "Bill stopped after many steps without finishing"
            case .failed(let m): note = "error: \(m)"
            }
            record(.answer, a.text, programId: t.programId, programName: t.programName, actions: a.actions, note: note)
            turn = nil
        }
        streaming = ""
        isRunning = false
        task = nil
        persist()
        switch outcome.end {
        case .completed, .cancelled: break
        case .refused: error = "\(providerName) declined to answer this (safety filter). Please rephrase the request."
        case .truncated: error = "The answer was cut off because it became too long. Ask for a shorter answer or a narrower request."
        case .roundLimit: error = "Bill stopped after many steps without finishing. Ask him to continue, or narrow the request."
        case .failed(let m): error = m
        }
    }

    private func requestApproval(_ tool: String, _ plan: ActionPlan) async -> ApprovalDecision {
        await withCheckedContinuation { c in
            approval = c
            pending = PendingApproval(tool: tool, plan: plan, program: programName ?? "no program")
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    func decide(_ decision: ApprovalDecision) {
        pending = nil
        approval?.resume(returning: decision)
        approval = nil
    }

    func stop() {
        task?.cancel()
        if approval != nil { decide(.rejected) }
    }

    /// The user selected another program: an open card is declined; the next message uses the new program.
    func programChanged() {
        if pending != nil { decide(.rejected) }
    }

    // MARK: History

    /// Saves the current chat (only once it has a prompt) and reloads the list.
    private func persist() {
        guard !conversation.isEmpty else { return }
        conversation.updated = Date()
        do { try store.save(conversation); historyProblem = nil }
        catch { historyProblem = "The chat could not be saved: \(error.localizedDescription)" }
        refreshHistory()
    }

    func refreshHistory() {
        let store = store
        Task.detached(priority: .utility) { [weak self] in
            let list = store.list()
            await MainActor.run { self?.history = list }
        }
    }

    /// Leaves the current chat: an answer in progress stops (and is recorded as far as it got), an open card is
    /// declined, and the chat is saved.
    private func leaveCurrentChat(_ why: String) {
        stop()
        if let t = turn {
            let a = conversation.answer(after: t.index)
            let text = [a.text, streaming].filter { !$0.isEmpty }.joined(separator: "\n\n")
            record(.answer, text, programId: t.programId, programName: t.programName, actions: a.actions,
                   note: "\(why) before the answer finished")
            turn = nil
        }
        conversation.closeOpenToolCalls()
        persist()
    }

    /// Makes `c` the current chat, with the tools it was started with.
    private func show(_ c: BillConversation) {
        isRunning = false; task = nil; pending = nil
        conversation = c
        registry = ToolRegistry(base, optional: optional, enabled: c.optionalIntegrations ?? [])
        systemPrompt = BillPersona.systemPrompt(integrations: registry.integrations)
        providers = [:]
        streaming = ""; error = nil; draft = ""; auditProblem = nil
    }

    /// Starts a new chat; the current one stays in the history.
    func newChat() {
        if conversation.isEmpty && !isRunning { return }
        leaveCurrentChat("a new chat was started")
        show(BillConversation(optionalIntegrations: Self.available(app)))
    }

    /// Opens a chat from the history to read or continue it.
    func open(_ id: UUID) {
        guard id != conversation.id else { return }
        guard let c = store.load(id) else { error = "This chat could not be opened (it may still be syncing)."; refreshHistory(); return }
        leaveCurrentChat("another chat was opened")
        show(c)
    }

    /// Removes a chat from the history (the user's decision; Bill cannot delete chats).
    func deleteChat(_ id: UUID) {
        if id == conversation.id {
            stop()
            show(BillConversation(optionalIntegrations: Self.available(app)))
        }
        store.delete(id)
        history.removeAll { $0.id == id }
        refreshHistory()
    }

    func showHistoryInFinder() {
        try? FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([store.directory])
    }

    func showLog() {
        NSWorkspace.shared.activateFileViewerSelecting([AssistantLog.defaultURL])
    }
}
#endif

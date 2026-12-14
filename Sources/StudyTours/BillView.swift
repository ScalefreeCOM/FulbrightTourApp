#if os(macOS)
import SwiftUI
import AppKit
import StudyToursCore

/// Bill's avatar (Resources/Bill/bill-avatar.png), with a plain symbol if the image is missing.
struct BillAvatar: View {
    var size: CGFloat = 40
    private static let image: NSImage? = {
        var urls: [URL] = []
        if let r = Bundle.main.resourceURL { urls.append(r.appendingPathComponent("Bill/bill-avatar.png")) }
        urls.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/Bill/bill-avatar.png"))
        return urls.lazy.compactMap { NSImage(contentsOf: $0) }.first
    }()

    var body: some View {
        Group {
            if let i = Self.image { Image(nsImage: i).resizable().interpolation(.high) }
            else { Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(Theme.skyOnDark) }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityLabel("Bill")
    }
}

/// Bill in the center pane: the chat history on the left, the conversation with streaming answers, tool lines,
/// approval cards and the read-only switch on the right.
struct BillView: View {
    @Environment(AppState.self) private var state
    @Environment(BillSession.self) private var bill
    @AppStorage("billHistoryVisible") private var showHistory = true
    @FocusState private var composerFocused: Bool

    var body: some View {
        HStack(spacing: 0) {
            if showHistory {
                BillHistoryList().frame(width: 210)
                Divider()
            }
            chat
        }
        .foregroundStyle(.white, Theme.textSecondary, Theme.textTertiary)
        .onChange(of: state.tour.campaignId) { bill.programChanged() }
        .onAppear { composerFocused = true; bill.refreshHistory() }
    }

    private var chat: some View {
        VStack(spacing: 0) {
            header
            if bill.allowsChanges { changesBanner }
            Divider()
            transcript
            if let p = bill.pending { ApprovalCard(pending: p).padding(12) }
            Divider()
            composer
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            Button { withAnimation(.snappy) { showHistory.toggle() } } label: { Image(systemName: "sidebar.left") }
                .buttonStyle(.plain).help(showHistory ? "Hide chat history" : "Show chat history")
            BillAvatar(size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("Bill").font(.headline)
                Text(bill.programName ?? "No program selected").font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
                Text("Uses \(bill.providerName) (Settings)").font(.caption2).foregroundStyle(Theme.textTertiary).lineLimit(1)
            }
            Spacer()
            Toggle(isOn: Binding(get: { bill.allowsChanges }, set: { bill.allowsChanges = $0 })) {
                Text("Allow changes")
            }
            .toggleStyle(.switch)
            .tint(.orange)
            .help("Off: Bill can only look things up. On: Bill may propose changes, and each one still needs your approval. Only you can switch this.")
            Menu {
                Button("New Chat") { bill.newChat(); composerFocused = true }.keyboardShortcut("n", modifiers: .command)
                Button("Show Chat History in Finder") { bill.showHistoryInFinder() }
                Button("Show Log in Finder") { bill.showLog() }
                if bill.conversation.tokens > 0 {
                    Divider()
                    Text("\(bill.conversation.tokens.formatted()) tokens in this chat")
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var changesBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "pencil.circle.fill")
            Text("Changes allowed. Each change still needs your approval.")
            Spacer()
            Button("Back to read-only") { bill.allowsChanges = false }.buttonStyle(.link)
        }
        .font(.caption)
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(Color.orange.opacity(0.18))
    }

    // MARK: Transcript

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if bill.conversation.isEmpty && !bill.isRunning {
                        EmptyChat(send: { bill.send($0) }).padding(.top, 30)
                    }
                    ForEach(bill.conversation.items) { item in
                        switch item {
                        case let .user(_, text): UserBubble(text: text)
                        case let .bill(_, text): BillBubble(text: text)
                        case let .tool(_, activity): ToolLine(activity: activity)
                        }
                    }
                    if !bill.streaming.isEmpty { BillBubble(text: bill.streaming) }
                    if bill.isRunning && bill.streaming.isEmpty && bill.pending == nil {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Bill is considering…").foregroundStyle(Theme.textSecondary) }
                            .font(.callout).padding(.leading, 40)
                    }
                    if let e = bill.error {
                        Label(e, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(Theme.alertOnDark)
                            .textSelection(.enabled).padding(.leading, 40)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(14)
            }
            .onChange(of: bill.conversation.messages.count) { withAnimation { proxy.scrollTo("bottom") } }
            .onChange(of: bill.streaming) { proxy.scrollTo("bottom") }
            .onChange(of: bill.pending?.id) { withAnimation { proxy.scrollTo("bottom") } }
            .onAppear { proxy.scrollTo("bottom") }
        }
    }

    // MARK: Composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !bill.isConfigured {
                HStack {
                    Text("Bill needs a \(bill.providerName) API key.").foregroundStyle(Theme.textSecondary)
                    Button("Open Settings") { state.selection = .settings }
                }
                .font(.callout)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Ask Bill…", text: Binding(get: { bill.draft }, set: { bill.draft = $0 }), axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...8)
                    .focused($composerFocused)
                    .onSubmit { bill.send() }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
                    .disabled(!bill.isConfigured)
                if bill.isRunning {
                    Button { bill.stop() } label: { Image(systemName: "stop.circle.fill").font(.title2) }
                        .buttonStyle(.plain).help("Stop").keyboardShortcut(".", modifiers: .command)
                } else {
                    Button { bill.send() } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                        .buttonStyle(.plain).foregroundStyle(Theme.skyOnDark).help("Send (Return)")
                        .disabled(bill.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !bill.isConfigured)
                }
            }
            if let p = bill.auditProblem {
                Label(p, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    .textSelection(.enabled).lineLimit(3)
            }
            HStack(spacing: 4) {
                Text("Return sends · ⌥↩ new line · ⌘. stops")
                Spacer()
                Label(bill.isRecording ? "Chat history is kept in the database (program activities)"
                                       : "Not recorded: select a program and connect the database",
                      systemImage: "archivebox")
                    .help(bill.isRecording
                          ? "Every prompt and answer is saved as a completed activity on the selected program in the database, so the team can trace what was asked and done. Bill cannot change or delete these entries."
                          : "Prompts and answers are saved as activities on the selected program. Without a selected program or database connection nothing is recorded.")
            }
            .font(.caption2).foregroundStyle(Theme.textTertiary)
        }
        .padding(12)
    }
}

// MARK: - History

/// Saved chats, grouped by date, with search, New chat and Delete. Kept per user (iCloud Drive when available).
private struct BillHistoryList: View {
    @Environment(BillSession.self) private var bill
    @State private var query = ""
    @State private var results: [BillChatStore.Summary]?
    @State private var toDelete: BillChatStore.Summary?

    private var shown: [BillChatStore.Summary] { results ?? bill.history }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { bill.newChat() } label: {
                Label("New chat", systemImage: "square.and.pencil").frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.10)))
            }
            .buttonStyle(.plain)
            .help("Start a new chat (⌘N); this one stays in the history")
            TextField("Search chats", text: $query)
                .textFieldStyle(.plain).padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
                .onSubmit { search() }
                .onChange(of: query) { if query.isEmpty { results = nil } else { search() } }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if shown.isEmpty {
                        Text(query.isEmpty ? "No saved chats yet." : "No chats found.")
                            .font(.caption).foregroundStyle(Theme.textTertiary).padding(.top, 8)
                    }
                    ForEach(sections, id: \.title) { s in
                        Text(s.title).font(.caption2.bold()).foregroundStyle(Theme.textTertiary)
                            .padding(.top, 10).padding(.bottom, 2).padding(.horizontal, 6)
                        ForEach(s.chats) { c in row(c) }
                    }
                }
            }
            if let p = bill.historyProblem {
                Label(p, systemImage: "exclamationmark.triangle").font(.caption2).foregroundStyle(.orange).lineLimit(3)
            }
            Button { bill.showHistoryInFinder() } label: {
                Label(bill.store.syncsWithICloud ? "Synced via iCloud Drive" : "Saved on this Mac",
                      systemImage: bill.store.syncsWithICloud ? "icloud" : "internaldrive")
            }
            .buttonStyle(.plain).font(.caption2).foregroundStyle(Theme.textTertiary)
            .help("Your chats are kept for you only, in \(bill.store.directory.path). Click to show them in Finder.")
        }
        .padding(10)
        .confirmationDialog("Delete this chat?", isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }),
                            presenting: toDelete) { c in
            Button("Delete", role: .destructive) { bill.deleteChat(c.id); results?.removeAll { $0.id == c.id } }
        } message: { c in
            Text("“\(c.title)” is removed from your history\(bill.store.syncsWithICloud ? " on all your Macs" : ""). The record in the program's activities stays.")
        }
    }

    private var sections: [(title: String, chats: [BillChatStore.Summary])] {
        var out: [(title: String, chats: [BillChatStore.Summary])] = []
        for c in shown {
            let t = BillChatStore.section(for: c.updated)
            if out.last?.title == t { out[out.count - 1].chats.append(c) } else { out.append((t, [c])) }
        }
        return out
    }

    private func row(_ c: BillChatStore.Summary) -> some View {
        let selected = c.id == bill.conversation.id
        return Button { bill.open(c.id) } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(c.title).lineLimit(1).font(.callout)
                if let p = c.programName { Text(p).lineLimit(1).font(.caption2).foregroundStyle(Theme.textTertiary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Theme.fbMid.opacity(0.75) : .clear))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Delete…", role: .destructive) { toDelete = c }
        }
        .help(c.updated.formatted(date: .abbreviated, time: .shortened))
    }

    private func search() {
        let q = query, store = bill.store, all = bill.history
        Task.detached(priority: .userInitiated) {
            let r = store.search(q, in: all)
            await MainActor.run { if query == q { results = r } }
        }
    }
}

// MARK: - Pieces

private struct EmptyChat: View {
    @Environment(BillSession.self) private var bill
    let send: (String) -> Void

    var body: some View {
        VStack(spacing: 14) {
            BillAvatar(size: 96)
            Text(BillPersona.greeting()).font(.title3).multilineTextAlignment(.center)
            if bill.programName == nil {
                Text("Select a program in the sidebar so that Bill knows which tour you mean.")
                    .font(.callout).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
            }
            FlowChips(items: bill.suggestedPrompts, action: send)
                .disabled(!bill.isConfigured)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct FlowChips: View {
    let items: [String]
    let action: (String) -> Void
    var body: some View {
        VStack(spacing: 8) {
            ForEach(items, id: \.self) { p in
                Button { action(p) } label: {
                    Text(p).font(.callout).padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Capsule().strokeBorder(Theme.fbMid.opacity(0.6)))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct UserBubble: View {
    let text: String
    var body: some View {
        HStack {
            Spacer(minLength: 60)
            Text(text).textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.fbMid.opacity(0.35)))
        }
    }
}

private struct BillBubble: View {
    let text: String
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            BillAvatar(size: 28)
            Text(Self.markdown(text)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Bold, italics, links and code; line breaks kept (lists and tables show as plain lines).
    static func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}

private struct ToolLine: View {
    let activity: BillConversation.ToolActivity
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Group {
                if !activity.finished { ProgressView().controlSize(.mini) }
                else if activity.isError { Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.warnOnDark) }
                else { Image(systemName: "checkmark.circle").foregroundStyle(Theme.okOnDark) }
            }
            .frame(width: 14)
            Text(activity.summary).foregroundStyle(Theme.textSecondary).lineLimit(2).help(activity.name)
            ForEach(activity.links.prefix(3), id: \.url) { l in
                if let u = URL(string: l.url) { Link(l.title, destination: u).lineLimit(1) }
            }
        }
        .font(.caption)
        .padding(.leading, 38)
    }
}

private struct ApprovalCard: View {
    @Environment(BillSession.self) private var bill
    let pending: BillSession.PendingApproval

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                BillAvatar(size: 24)
                Text(pending.plan.title).font(.headline)
            }
            Text("Program: \(pending.program)").font(.caption).foregroundStyle(Theme.textSecondary)
            ScrollView {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    ForEach(Array(pending.plan.rows.enumerated()), id: \.offset) { _, r in
                        GridRow(alignment: .top) {
                            Text(r.record).bold().lineLimit(2)
                            Text(r.field ?? r.object).foregroundStyle(Theme.textSecondary)
                            Text(change(r)).textSelection(.enabled)
                        }
                        .font(.callout)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
            ForEach(pending.plan.warnings, id: \.self) { w in
                Label(w, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(Theme.warnOnDark)
            }
            HStack {
                Spacer()
                Button("Reject") { bill.decide(.rejected) }
                Button("Approve") { bill.decide(.approved) }.buttonStyle(.borderedProminent).tint(Theme.fbBlue)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.orange.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.orange.opacity(0.6)))
    }

    private func change(_ r: ChangeRow) -> String {
        switch (r.old, r.new) {
        case let (o?, n?): return "\(o) → \(n)"
        case let (nil, n?): return n
        case let (o?, nil): return "\(o) → (removed)"
        default: return ""
        }
    }
}
#endif

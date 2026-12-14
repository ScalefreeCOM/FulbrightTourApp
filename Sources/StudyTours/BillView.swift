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

/// Bill in the center pane: one conversation with streaming answers, tool lines, approval cards and the read-only switch.
struct BillView: View {
    @Environment(AppState.self) private var state
    @Environment(BillSession.self) private var bill
    @State private var confirmNewChat = false
    @FocusState private var composerFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            if bill.allowsChanges { changesBanner }
            Divider()
            transcript
            if let p = bill.pending { ApprovalCard(pending: p).padding(12) }
            Divider()
            composer
        }
        .foregroundStyle(.white, Theme.textSecondary, Theme.textTertiary)
        .onChange(of: state.tour.campaignId) { bill.programChanged() }
        .confirmationDialog("Start a new chat?", isPresented: $confirmNewChat) {
            Button("New chat", role: .destructive) { bill.newChat() }
        } message: {
            Text("The current conversation will be cleared.")
        }
        // Switching to another pane keeps the conversation; it is cleared at launch and with New chat.
        .onAppear { composerFocused = true }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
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
                Button("New Chat") { confirmNewChat = true }.keyboardShortcut("n", modifiers: .command)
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
                Text("Return sends · Option-Return adds a line · ⌘. stops")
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

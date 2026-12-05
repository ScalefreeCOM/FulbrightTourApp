import SwiftUI
#if os(macOS)
import AppKit
#endif
import UniformTypeIdentifiers
import StudyToursCore

struct SettingsView: View {
    @Environment(AppState.self) private var state
    @AppStorage("settingsTab") private var tab = ConnectionPane.salesforce.rawValue
    var body: some View {
        // the chosen tab is kept outside the view, so a rebuild (e.g. while a test runs) does not jump back to the first
        TabView(selection: $tab) {
            // one tab per connected system
            ForEach(ConnectionPane.allCases) { pane in
                ConnectionsSettings(pane: pane).tabItem { Label(pane.title, systemImage: pane.icon) }.tag(pane.rawValue)
            }
            AssistantSettingsView().tabItem { Label("Email assistant", systemImage: "envelope.badge") }.tag("assistant")
            BrandingSettings().tabItem { Label("Branding", systemImage: "photo") }.tag("branding")
        }
        .padding(20)
        #if os(macOS)
        .sheet(item: Binding(get: { state.signIn }, set: { if $0 == nil { state.cancelSignIn() } })) { SignInSheet(prompt: $0) }
        #endif
    }
}

/// Lets the user open the sign-in page in the browser/profile of their choice (e.g. the one signed in to the Fulbright account).
struct SignInSheet: View {
    @Environment(AppState.self) private var state
    let prompt: SignInPrompt
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sign in to \(prompt.service)").font(.title2.bold())
            Text("Open the sign-in page in the browser where you are signed in with the right account. If that is not your default browser, copy the link and paste it into the other browser or profile.")
                .fixedSize(horizontal: false, vertical: true)
            if prompt.service == "Google" {
                Text("Use your own Google account. If Google says the app isn't verified, choose Advanced → Go to … (unsafe).")
                    .font(.callout).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                ProgressView().controlSize(.small)
                Text("Waiting for the sign-in… Keep this window open until the browser says “Signed in”.").font(.caption).foregroundStyle(Theme.textSecondary)
            }
            HStack {
                Button("Cancel", role: .cancel) { state.cancelSignIn() }
                Spacer()
                Button(copied ? "Link copied" : "Copy link") {
                    Platform.copy(prompt.url.absoluteString)
                    copied = true
                }
                Button("Open in default browser") { AppState.open(prompt.url) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}

private struct LinkedInSignIn: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

/// LinkedIn sign-in: LinkedIn sends the browser to its own redirect page, so the user copies that page's address
/// back into the app.
struct LinkedInSignInSheet: View {
    @Environment(AppState.self) private var state
    let url: URL
    @State private var pasted = ""
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sign in to LinkedIn").font(.title2.bold())
            Text("1. Open the LinkedIn page in the browser where you are signed in to your own LinkedIn account and agree to share your data.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open LinkedIn") { AppState.open(url) }
                Button(copied ? "Link copied" : "Copy link") { Platform.copy(url.absoluteString); copied = true }
            }
            Text("2. LinkedIn then shows a developer page. Copy the full address from the browser's address bar (it contains “code=”) and paste it here.")
                .fixedSize(horizontal: false, vertical: true)
            TextField("https://www.linkedin.com/developers/tools/oauth/redirect?code=…", text: $pasted, axis: .vertical)
                .lineLimit(2...4)
            if let e = state.lastError {
                Label(e, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(Theme.alertOnDark).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Cancel", role: .cancel) { state.linkedInSignIn = nil }
                Spacer()
                Button("Connect") { state.completeLinkedIn(pasted: pasted) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 520)
    }
}

struct SecretField: View {
    @Environment(AppState.self) private var appState
    let title: String
    let key: String
    @State private var value = ""
    @State private var stored = false

    var body: some View {
        HStack {
            SecureField(title, text: $value, prompt: Text(stored ? "•••••••• (saved in Keychain)" : title))
            Button("Save") { Keychain.set(value, for: key); value = ""; stored = Keychain.get(key) != nil; appState.refreshConnectionState() }.disabled(value.isEmpty)
            if stored { Button("Remove") { Keychain.set(nil, for: key); stored = false; appState.refreshConnectionState() } }
        }
        .onAppear { stored = Keychain.get(key) != nil }
    }
}

/// Text that is shown as bullets until the eye button is pressed (client IDs / consumer keys).
struct MaskedField: View {
    let title: String
    @Binding var text: String
    @State private var revealed = false

    var body: some View {
        HStack {
            if revealed { TextField(title, text: $text) } else { SecureField(title, text: $text) }
            Button { revealed.toggle() } label: { Image(systemName: revealed ? "eye.slash" : "eye") }
                .buttonStyle(.borderless).help(revealed ? "Hide" : "Show")
        }
    }
}

/// The Settings tabs for the connected systems.
enum ConnectionPane: String, CaseIterable, Identifiable {
    case salesforce, google, pandaDoc, stripe, linkedIn
    #if os(macOS)
    case whatsApp
    #endif
    case ai, team
    var id: String { rawValue }
    var title: String {
        switch self {
        case .salesforce: return "Salesforce"
        case .google: return "Google"
        case .pandaDoc: return "PandaDoc"
        case .stripe: return "Stripe"
        case .linkedIn: return "LinkedIn"
        #if os(macOS)
        case .whatsApp: return "WhatsApp"
        #endif
        case .ai: return "AI"
        case .team: return "Team"
        }
    }
    var icon: String {
        switch self {
        case .salesforce: return "cloud"
        case .google: return "envelope"
        case .pandaDoc: return "signature"
        case .stripe: return "creditcard"
        case .linkedIn: return "person.crop.square"
        #if os(macOS)
        case .whatsApp: return "bubble.left.and.bubble.right"
        #endif
        case .ai: return "sparkles"
        case .team: return "person.2"
        }
    }
}

struct ConnectionsSettings: View {
    var pane: ConnectionPane
    @Environment(AppState.self) private var state
    @State private var models: [String] = []
    @State private var refresh = 0

    var body: some View {
        @Bindable var state = state
        Form {
            switch pane {
            case .salesforce:
            Section("Salesforce") {
                LabeledContent("Organisation", value: SalesforceSettings.productionURL)
                SchemaStatus()
                MaskedField(title: "Consumer Key (External Client App)", text: $state.settings.salesforce.clientId)
                Text("Callback URL to register: http://localhost:\(state.settings.salesforce.callbackPort)/callback · OAuth scopes: api, refresh_token · PKCE on").font(.caption).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                status(state.salesforceConnected, state.salesforce.instanceURL) {
                    state.connectSalesforce()
                } disconnect: { state.disconnectSalesforce() }
            }
            case .google:
            Section("Google (Gmail · Drive · Docs · Calendar · Chat)") {
                MaskedField(title: "OAuth client ID (Desktop app)", text: $state.settings.google.clientId)
                SecretField(title: "OAuth client secret", key: Keychain.Key.googleSecret)
                Text("Sign in with your own Google account. Scopes: Gmail modify, Drive, Docs, Calendar events, Chat messages and spaces (read), directory (sender names in the chat).").font(.caption).foregroundStyle(Theme.textSecondary)
                status(state.googleConnected, "") { state.connectGoogle() } disconnect: { state.disconnectGoogle() }
            }
            Section("Templates") {
                FeedbackTemplateSettings()
                InvitationLetterSettingsView()
            }
            Section("Team chat (Google Chat)") {
                ChatSpaceSettings()
            }
            case .pandaDoc:
            Section("PandaDoc (signatures for invitation letters)") {
                SecretField(title: "PandaDoc API key", key: Keychain.Key.pandaDocKey)
                Text("Create the key in PandaDoc → Settings → API and Integrations (a sandbox key works for testing). It is stored in the Keychain and can be shared with the team key file.")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
            case .stripe:
            Section("Stripe (payments, used by Bill)") {
                SecretField(title: "Stripe API key", key: Keychain.Key.stripeKey)
                Text("Use a restricted key (Stripe → Developers → API keys → Create restricted key) with read access, plus write access to Products, Prices, Payment Links, Customers and Invoices if Bill may create payment links and invoices. A test key (rk_test_…) only touches test data. It is stored in the Keychain and can be shared with the team key file.")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
            case .linkedIn:
            Section("LinkedIn (optional — Bill, posts and pictures for the reports)") {
                MaskedField(title: "Client ID", text: $state.settings.linkedIn.clientId)
                SecretField(title: "Client secret", key: Keychain.Key.linkedInSecret)
                Text("Optional. Needs a LinkedIn developer app that LinkedIn has approved for the product “Member Data Portability API (3rd Party)”; only members in the EEA can connect. Redirect URL to register: \(LinkedInClient.redirectURI) · scope r_dma_portability_3rd_party. Without it, Bill has no LinkedIn functions. Bill reads only the connected member's professional data (no messages or contacts). New chats include LinkedIn once it is set up.")
                    .font(.caption).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                if state.linkedInConfigured {
                    status(state.linkedInConnected, state.linkedIn.connectedUntil.map { "until \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "") {
                        state.connectLinkedIn()
                    } disconnect: { state.disconnectLinkedIn() }
                    if state.linkedInConnected {
                        HStack {
                            Button("Test connection") { state.testLinkedIn() }.disabled(state.busy != nil)
                            Text("Checks data sharing and that your posts can be read.").font(.caption).foregroundStyle(Theme.textSecondary)
                        }
                        if let c = state.linkedInCheck {
                            VStack(alignment: .leading, spacing: 2) {
                                Label(c.ok ? "Connection works" : "Needs attention", systemImage: c.ok ? "checkmark.circle" : "exclamationmark.triangle")
                                    .foregroundStyle(c.ok ? Theme.okOnDark : Theme.warnOnDark)
                                // one block, so the whole result can be selected and copied at once
                                Text(c.lines.joined(separator: "\n")).font(.caption).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button("Copy result") { Platform.copy(c.lines.joined(separator: "\n")) }.font(.caption)
                            }
                        }
                        LinkedInPictureCacheView()
                    }
                }
            }
            .onChange(of: state.settings.linkedIn.clientId) { state.refreshConnectionState() }
            .sheet(item: Binding(get: { state.linkedInSignIn.map(LinkedInSignIn.init) }, set: { if $0 == nil { state.linkedInSignIn = nil } })) {
                LinkedInSignInSheet(url: $0.url)
            }
            #if os(macOS)
            case .whatsApp:
            WhatsAppSettingsSection()
            #endif
            case .team:
            Section("Share keys with the team") {
                TeamKeysSettings()
            }
            #if os(macOS)
            Section("Web remote control") {
                WebRemoteSettingsView()
            }
            #endif
            case .ai:
            Section("AI assistant") {
                Picker("Provider", selection: $state.settings.aiProvider) {
                    ForEach(AIProvider.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: state.settings.aiProvider) { models = []; state.refreshConnectionState() }
                if state.settings.aiProvider == .gemini {
                    SecretField(title: "Gemini API key", key: Keychain.Key.geminiKey)
                    HStack {
                        TextField("Model", text: $state.settings.gemini.model)
                        Button("List models") { state.run("Loading models…") { models = try await state.ai.listModels() } }
                    }
                    if !models.isEmpty {
                        Picker("Available", selection: $state.settings.gemini.model) { ForEach(models, id: \.self) { Text($0).tag($0) } }
                    }
                } else {
                    SecretField(title: "Claude API key", key: Keychain.Key.claudeKey)
                    TextField("Workspace ID (only for organization-wide keys)", text: $state.settings.claude.workspaceId, prompt: Text("wrkspc_… — leave empty for a workspace key"))
                    HStack {
                        TextField("Model", text: $state.settings.claude.model)
                        Button("List models") { state.run("Loading models…") { models = try await state.ai.listModels() } }
                    }
                    if !models.isEmpty {
                        Picker("Available", selection: $state.settings.claude.model) { ForEach(models, id: \.self) { Text($0).tag($0) } }
                    }
                    Picker("Thinking effort", selection: $state.settings.claude.effort) {
                        ForEach(["low", "medium", "high", "xhigh", "max"], id: \.self) { Text($0).tag($0) }
                    }
                    Text("Claude keys come from console.anthropic.com. A key created inside a workspace needs no workspace ID; a key valid for all workspaces needs the ID of the workspace to use (Console → Settings → Workspaces). Higher effort gives more careful drafts but is slower and uses more tokens.")
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                }
                Toggle("Redact ID/passport/phone-like numbers before sending mail text to the AI", isOn: $state.settings.gemini.redactNumbers)
            }
            }
        }
        .formStyle(.grouped)
        .id(refresh)
    }

    private func status(_ connected: Bool, _ detail: String, connect: @escaping () -> Void, disconnect: @escaping () -> Void) -> some View {
        HStack {
            Circle().fill(connected ? .green : .gray).frame(width: 8)
            Text(connected ? "Connected \(detail)" : "Not connected")
            Spacer()
            if connected { Button("Disconnect", action: disconnect) } else { Button("Connect…", action: connect) }
        }
    }
}

/// The Google Form copied for each tour's feedback form.
struct FeedbackTemplateSettings: View {
    @Environment(AppState.self) private var state
    @State private var choosing = false

    var body: some View {
        let g = state.settings.google
        let fromConfig = g.feedbackFormTemplateId.isEmpty && !DriveStructure.feedbackFormTemplateId.isEmpty
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "list.bullet.clipboard")
                Text("Feedback form template").bold()
                Spacer()
                if !state.feedbackFormTemplateId.isEmpty, let u = URL(string: DriveStructure.formEditURL(state.feedbackFormTemplateId)) {
                    Link("Open", destination: u)
                }
                Button(state.feedbackFormTemplateId.isEmpty ? "Choose…" : "Change…") { choosing = true }
                    .disabled(!state.googleConnected)
                if !g.feedbackFormTemplateId.isEmpty {
                    Button("Reset") {
                        state.settings.google.feedbackFormTemplateId = ""
                        state.settings.google.feedbackFormTemplateName = ""
                    }
                    .help("Use the template from the config file again")
                }
            }
            Text(!g.feedbackFormTemplateId.isEmpty ? g.feedbackFormTemplateName
                 : fromConfig ? "From the config file" : "Not chosen — needed for “Create feedback form” (wrap-up)")
                .font(.caption).foregroundStyle(state.feedbackFormTemplateId.isEmpty ? Theme.warnOnDark : Theme.textSecondary)
            Text("Each tour gets a copy of this Google Form in its tour folder. Existing forms can also be linked to a tour directly (wrap-up → Feedback form).")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            if !state.googleConnected { Text("Connect Google first.").font(.caption).foregroundStyle(Theme.textSecondary) }
        }
        .sheet(isPresented: $choosing) {
            DriveFilePicker(kind: .feedbackForm, heading: "Choose the feedback form template",
                            explanation: "Recently used Google Forms of your Google account, newest first. The template is saved in this Mac's settings.",
                            actionTitle: "Use as template", currentId: state.feedbackFormTemplateId) { f in
                state.settings.google.feedbackFormTemplateId = f.id
                state.settings.google.feedbackFormTemplateName = f.name
                state.flash("Feedback form template: \(f.name)")
            }
        }
    }
}

struct SchemaStatus: View {
    @Environment(AppState.self) private var state
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(state.schemaReport.isComplete ? "All study-tour fields are available"
                     : "\(state.schemaReport.missing.count) field\(state.schemaReport.missing.count == 1 ? "" : "s") missing")
                    .font(.caption).foregroundStyle(state.schemaReport.isComplete ? Theme.okOnDark : Theme.warnOnDark)
                Spacer()
                Button("Check again") { state.run("Checking Salesforce fields…") { await state.checkSchema() } }
                    .disabled(!state.salesforceConnected)
            }
            if !state.schemaReport.isComplete { MissingFieldsList() }
        }
    }
}

struct AssistantSettingsView: View {
    @Environment(AppState.self) private var state
    var body: some View {
        @Bindable var state = state
        Form {
            Section("Inbox") {
                TextField("Gmail search", text: $state.settings.google.inboxQuery)
                Stepper("Scan every \(state.settings.assistant.pollMinutes) min (0 = manual)", value: $state.settings.assistant.pollMinutes, in: 0...120, step: 5)
                TextField("Label for important mail", text: $state.settings.google.importantLabel)
                TextField("Label for answered mail", text: $state.settings.google.answeredLabel)
                TextField("Urgent keywords (comma separated)", text: Binding(
                    get: { state.settings.assistant.urgentKeywords.joined(separator: ", ") },
                    set: { state.settings.assistant.urgentKeywords = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }))
            }
            Section("Data quality") {
                TextField("Default country calling code", text: $state.settings.cleansing.defaultCountryCallingCode)
                Text("Passports/IDs must be valid until at least one week after the last day of the program.")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
            Section("Reply drafts") {
                Text("Gemini drafts a reply for every mail that needs one — from members, officials and new senders. Nothing is ever sent automatically: you review, edit and send each reply yourself.")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
                TextField("Tone", text: $state.settings.assistant.tone)
                Text("Drafts are signed with “Best regards,” and the first name of the Salesforce user who is signed in.")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
        }
        .formStyle(.grouped)
        .onChange(of: state.settings.assistant.pollMinutes) { state.startPolling() }
    }
}

struct BrandingSettings: View {
    @State private var refresh = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Partner logos").font(.headline)
            Text("Drop a PNG/JPG on a slot (or click to choose). Logos are stored in the app's support folder.").font(.caption).foregroundStyle(Theme.textSecondary)
            ForEach(Partner.allCases) { p in
                HStack {
                    PartnerLogo(partner: p, height: 44).frame(width: 260, height: 60, alignment: .leading)
                        .padding(8).background(RoundedRectangle(cornerRadius: 8).fill(.white))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4])).foregroundStyle(Theme.textSecondary))
                        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                            _ = providers.first?.loadObject(ofClass: URL.self) { url, _ in
                                if let url { DispatchQueue.main.async { install(url, for: p) } }
                            }
                            return true
                        }
                    #if os(macOS)
                    Button("Choose…") {
                        let panel = NSOpenPanel(); panel.allowedContentTypes = [.png, .jpeg]
                        if panel.runModal() == .OK, let u = panel.url { install(u, for: p) }
                    }
                    #endif
                    Text(p.name)
                }
            }
            Spacer()
        }
        .id(refresh)
    }

    private func install(_ url: URL, for p: Partner) {
        let ext = url.pathExtension.lowercased() == "png" ? "png" : "jpg"
        for e in ["png", "jpg", "jpeg"] { try? FileManager.default.removeItem(at: Store.logosDirectory.appendingPathComponent("\(p.rawValue).\(e)")) }
        try? FileManager.default.copyItem(at: url, to: Store.logosDirectory.appendingPathComponent("\(p.rawValue).\(ext)"))
        BrandImage.invalidate()
        refresh += 1
    }
}


// MARK: - Team key file (encrypted export / import of the shared API keys)

struct TeamKeysDocument: FileDocument {
    static var readableContentTypes: [UTType] { [TeamKeysDocument.type, .json, .data] }
    static let type = UTType(filenameExtension: TeamKeys.fileExtension) ?? .data
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct TeamKeysSettings: View {
    @Environment(AppState.self) private var state
    enum Mode: Identifiable { case export, importFile(Data); var id: String { if case .export = self { "e" } else { "i" } } }
    @State private var mode: Mode?
    @State private var exportDoc: TeamKeysDocument?
    @State private var showExporter = false
    @State private var showImporter = false

    var body: some View {
        Text("Hand the shared keys (AI keys, Google client secret) to a team member as an encrypted file. Personal sign-ins are never included — everyone still signs in to Google and Salesforce themselves. Send the file and the passphrase through different channels, e.g. the file by email and the passphrase by phone.")
            .font(.caption).foregroundStyle(Theme.textSecondary)
        HStack {
            Button("Export team key file…") { mode = .export }
            Button("Import team key file…") { showImporter = true }
        }
        .sheet(item: $mode) { m in
            PassphraseSheet(exporting: { if case .export = m { true } else { false } }()) { passphrase in
                switch m {
                case .export:
                    exportDoc = TeamKeysDocument(data: try state.exportTeamKeys(passphrase: passphrase))
                    DispatchQueue.main.async { showExporter = true }
                case .importFile(let data):
                    try state.importTeamKeys(data, passphrase: passphrase)
                }
            }
        }
        .fileExporter(isPresented: $showExporter, document: exportDoc, contentType: TeamKeysDocument.type,
                      defaultFilename: "Fulbright team keys.\(TeamKeys.fileExtension)") { result in
            if case .failure(let e) = result { state.lastError = e.localizedDescription }
            else { state.flash("Team key file saved — send the passphrase separately") }
            exportDoc = nil
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: TeamKeysDocument.readableContentTypes) { result in
            switch result {
            case .success(let url):
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                do { mode = .importFile(try Data(contentsOf: url)) } catch { state.lastError = error.localizedDescription }
            case .failure(let e): state.lastError = e.localizedDescription
            }
        }
    }
}

/// Asks for the passphrase (twice when exporting) and runs the action; errors stay in the sheet.
struct PassphraseSheet: View {
    @Environment(\.dismiss) private var dismiss
    let exporting: Bool
    let action: (String) throws -> Void
    @State private var pass = ""
    @State private var repeatPass = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(exporting ? "Encrypt the team key file" : "Import team key file").font(.headline)
            Text(exporting ? "Choose a passphrase of at least \(TeamKeys.minimumPassphraseLength) characters. Your team member needs it to open the file." :
                             "Enter the passphrase you received separately from the file.")
                .font(.callout).foregroundStyle(Theme.textSecondary)
            SecureField("Passphrase", text: $pass)
            if exporting { SecureField("Repeat passphrase", text: $repeatPass) }
            if let error { Text(error).font(.callout).foregroundStyle(Theme.alertOnDark) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(exporting ? "Encrypt…" : "Import") {
                    if exporting && pass != repeatPass { error = "The passphrases do not match."; return }
                    do { try action(pass); dismiss() } catch { self.error = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(pass.count < (exporting ? TeamKeys.minimumPassphraseLength : 1))
            }
        }
        .padding(20).frame(width: 420)
    }
}

#if os(macOS)
/// On/off, port, address and certificate of the web remote control.
struct WebRemoteSettingsView: View {
    @Environment(AppState.self) private var state
    @State private var port = 8443
    private var remote: RemoteControl { .shared }

    var body: some View {
        @Bindable var state = state
        Toggle("Control the app from a browser (HTTPS, sign-in with this Mac user's password)", isOn: $state.settings.webRemote.enabled)
            .onChange(of: state.settings.webRemote.enabled) { remote.apply(state) }
        HStack {
            TextField("Port", value: $port, format: .number.grouping(.never)).frame(width: 140)
            Button("Apply") {
                state.settings.webRemote.port = min(max(port, 1024), 65000)
                port = state.settings.webRemote.port
                remote.apply(state)
            }
            .disabled(port == state.settings.webRemote.port)
            Spacer()
            Text(remote.status).font(.caption).foregroundStyle(Theme.textSecondary)
        }
        .onAppear { port = state.settings.webRemote.port }
        if let url = remote.url {
            LabeledContent("Address") {
                HStack {
                    Text(url).textSelection(.enabled)
                    Button("Copy") { Platform.copy(url) }
                }
            }
            if !remote.alternativeURLs.isEmpty {
                LabeledContent("Also reachable at") { Text(remote.alternativeURLs.joined(separator: "\n")).textSelection(.enabled) }
            }
            LabeledContent("Certificate fingerprint (SHA-256)") {
                Text(remote.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
            }
            HStack {
                Text("\(remote.signedInBrowsers) browser session(s) signed in").font(.caption).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Sign out all browsers") { remote.signOutAll() }
                Button("New certificate") { remote.restart(renewCertificate: true) }
                    .help("Creates a new self-signed certificate (browsers warn again)")
            }
        }
        Text("Anyone in the same network can open the page, but only the Mac user \(MacAccount.shortName) can sign in. The connection is encrypted with a certificate made on this Mac: the browser warns once; compare the fingerprint before you continue. After 5 wrong passwords that device is locked out for 15 minutes. Passport data and mail texts are never shown in the browser.")
            .font(.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
    }
}
#endif

/// Settings → LinkedIn: the local picture cache.
struct LinkedInPictureCacheView: View {
    @Environment(AppState.self) private var state
    @State private var confirmClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Picture cache").font(.callout.bold()).padding(.top, 6)
            Text("Keeps your LinkedIn pictures on this Mac with their date and post — from your posts, LinkedIn's picture list and, every hour, your new posts (LinkedIn keeps those only 28 days). Load posts, the reports and Bill take the tour posts' pictures from here.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            Text(state.linkedInPicturesUpdating ? "Updating…" : state.linkedInPictures.summary).font(.caption).textSelection(.enabled)
            if !state.linkedInPictureStatus.isEmpty {
                Text(state.linkedInPictureStatus).font(.caption).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
            }
            HStack {
                Button("Update now") { state.updateLinkedInPicturesNow() }.disabled(state.busy != nil || state.linkedInPicturesUpdating)
                #if os(macOS)
                Button("Show in Finder") { Platform.reveal(state.linkedInPictures.folder) }
                #endif
                Button("Clear cache…") { confirmClear = true }
            }
        }
        .confirmationDialog("Delete all cached LinkedIn pictures from this Mac?", isPresented: $confirmClear) {
            Button("Delete", role: .destructive) { state.clearLinkedInPictures() }
        } message: {
            Text("Pictures already saved to Google Drive stay there. Pictures of posts older than 28 days that LinkedIn no longer lists can't be downloaded again.")
        }
    }
}

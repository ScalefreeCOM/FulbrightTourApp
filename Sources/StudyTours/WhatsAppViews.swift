#if os(macOS)
import SwiftUI
import StudyToursCore

/// The program's WhatsApp group (Mac only, optional): choose the study group, then the app keeps its photos and a
/// chat document in the tour's Drive folder.
struct WhatsAppGroupCard: View {
    @Environment(AppState.self) private var state
    @State private var choosing = false

    var body: some View {
        Card(title: "WhatsApp group") {
            let t = state.tour
            let notDeployed = state.storageMissingFields.contains("Campaign.\(SFMap["program.whatsappGroup"])")
            if !state.whatsAppAvailable {
                Text(state.settings.whatsApp.enabled ? "WhatsApp for Mac was not found on this Mac." : "Turn on WhatsApp in Settings to use the study group's WhatsApp group.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "bubble.left.and.bubble.right")
                    if t.whatsappGroupJid.isEmpty {
                        Text("No group chosen").foregroundStyle(.secondary)
                    } else {
                        Text(t.whatsappGroupName.isEmpty ? "Group" : t.whatsappGroupName).font(.callout.bold())
                    }
                    Spacer()
                    Button(t.whatsappGroupJid.isEmpty ? "Choose group…" : "Change…") { choosing = true }
                        .disabled(t.campaignId.isEmpty || state.busy != nil || notDeployed)
                    if !t.whatsappGroupJid.isEmpty {
                        Button { state.selectWhatsAppGroup(nil) } label: { Image(systemName: "link.badge.minus") }
                            .buttonStyle(.plain).help("Remove the group from the program (Drive files stay)")
                    }
                }
                if notDeployed {
                    Text("The field \(SFMap["program.whatsappGroup"]) is not deployed yet — deploy the metadata package (salesforce/deploy.sh).")
                        .font(.caption).foregroundStyle(.orange)
                }
                if !t.whatsappGroupJid.isEmpty {
                    HStack {
                        Button(state.whatsAppSyncing ? "Syncing…" : "Sync now") { state.syncWhatsAppNow() }
                            .disabled(state.whatsAppSyncing || !state.googleConnected || t.driveFolderId.isEmpty)
                        if !t.whatsappPhotosFolderId.isEmpty, let u = URL(string: DriveStructure.folderURL(t.whatsappPhotosFolderId)) { Link("Photos", destination: u) }
                        if !t.whatsappChatDocId.isEmpty, let u = URL(string: DriveStructure.docURL(t.whatsappChatDocId)) { Link("Chat document", destination: u) }
                    }
                    if !state.whatsAppStatus.isEmpty { Text(state.whatsAppStatus).font(.caption).foregroundStyle(.secondary) }
                    else if let d = t.whatsappLastSync { Text("Last synced \(d.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary) }
                }
                Text("Photos posted in the group (those downloaded by WhatsApp on this Mac) go into a folder in the tour's Drive folder; the messages are kept in a Google Doc next to it\(state.settings.whatsApp.autoSync ? ", updated every 15 minutes while the app runs" : ""). Only this group is read — never direct messages or other groups. Bill can read the group's messages.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $choosing) { WhatsAppGroupPicker() }
    }
}

/// Lists the group chats on this Mac (names only, held only while the sheet is open).
struct WhatsAppGroupPicker: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var groups: [WhatsAppGroup] = []
    @State private var filter = ""
    @State private var problem: String?
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Choose the study group's WhatsApp group").font(.title2.bold())
            Text("Only group chats are listed. The app reads nothing else from WhatsApp and does not keep this list.")
                .font(.caption).foregroundStyle(.secondary)
            TextField("Filter", text: $filter)
            if loading { ProgressView() }
            if let problem { Text(problem).foregroundStyle(.orange).textSelection(.enabled) }
            List(groups.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }) { g in
                Button {
                    state.selectWhatsAppGroup(g); dismiss()
                } label: {
                    HStack {
                        Text(g.name.isEmpty ? "(unnamed group)" : g.name)
                        Spacer()
                        if let d = g.lastMessage { Text(d.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary) }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            .frame(minHeight: 300)
            HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(20).frame(width: 480, height: 480)
        .task {
            do { groups = try await state.whatsAppGroups() } catch { problem = error.localizedDescription }
            loading = false
        }
        .onDisappear { groups = [] }
    }
}

/// Settings → WhatsApp.
struct WhatsAppSettingsSection: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var state = state
        Section("WhatsApp (optional, Mac only)") {
            Toggle("Use the study group's WhatsApp group", isOn: $state.settings.whatsApp.enabled)
            if state.settings.whatsApp.enabled {
                Toggle("Sync photos and messages to Drive automatically (every 15 minutes)", isOn: $state.settings.whatsApp.autoSync)
                if !AppState.whatsAppStore.isInstalled {
                    Text("WhatsApp for Mac was not found on this Mac.").font(.caption).foregroundStyle(.orange)
                }
            }
            Text("Reads WhatsApp for Mac's chats on this computer, read-only. Only the group chosen for the program is read: its photos go into the tour's Drive folder, its messages into a Google Doc, and Bill can read them. Direct messages and other groups are never read, stored or shared; choosing the group shows group names only. macOS asks once to allow access to WhatsApp's data. Not available on the iPad.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
#endif

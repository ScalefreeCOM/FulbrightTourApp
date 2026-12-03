#if os(macOS)
import Foundation
import StudyToursCore

/// WhatsApp group of the study tour — Mac only, optional (Settings). Reads only the group chosen for the program;
/// the list of groups for choosing it is returned to the picker and never kept.
extension AppState {
    static let whatsAppStore = WhatsAppStore()

    /// Turned on in Settings and WhatsApp for Mac is installed.
    var whatsAppAvailable: Bool { settings.whatsApp.enabled && Self.whatsAppStore.isInstalled }

    /// Name used for the user's own messages in the chat document.
    var whatsAppMe: String { signOffFullName }

    /// Asks for access to WhatsApp's data: the attempt makes macOS show its permission prompt; if access is still
    /// denied, opens System Settings → Full Disk Access (apps can't grant that themselves). Reads no chats.
    @discardableResult
    func requestWhatsAppAccess(openSettingsIfDenied: Bool = true) async -> Bool {
        let store = Self.whatsAppStore
        let access = await Task.detached { store.checkAccess() }.value
        whatsAppAccessGranted = access == .granted
        if access == .denied && openSettingsIfDenied { openFullDiskAccessSettings() }
        return access == .granted
    }

    /// Opens System Settings → Full Disk Access and shows this app in Finder, so it can be dragged into the list
    /// (apps can't add themselves).
    func openFullDiskAccessSettings() {
        Platform.open(WhatsAppStore.fullDiskAccessSettingsURL)
        Platform.reveal(Bundle.main.bundleURL)
    }

    /// Group chats on this Mac (names only), for the picker.
    func whatsAppGroups() async throws -> [WhatsAppGroup] {
        guard settings.whatsApp.enabled else { throw AppError("Turn on WhatsApp in Settings first.") }
        guard await requestWhatsAppAccess() else {
            throw AppError("The app may not read WhatsApp's data yet. Drag “Fulbright Study Tours” from the Finder window into System Settings → Privacy & Security → Full Disk Access, turn it on, then try again.")
        }
        let store = Self.whatsAppStore
        return try await Task.detached { try store.groups() }.value
    }

    /// Sets (or clears) the program's WhatsApp group — on the program in Salesforce, shared with the team — and
    /// syncs it right away.
    func selectWhatsAppGroup(_ g: WhatsAppGroup?) {
        run(g == nil ? "Removing the WhatsApp group…" : "Linking the WhatsApp group…") {
            guard !self.tour.campaignId.isEmpty else { throw AppError("Select the tour's program first.") }
            if self.salesforce.isConnected {
                try await self.salesforce.setProgramLink(programId: self.tour.campaignId, field: SFMap["program.whatsappGroup"],
                                                         url: g?.fieldValue)
            }
            var t = self.tour
            t.whatsappGroupJid = g?.jid ?? ""; t.whatsappGroupName = g?.name ?? ""
            self.tour = t
            self.whatsAppStatus = ""
            if g != nil { await self.syncWhatsApp() }
        }
    }

    /// Keeps the photos folder and the chat document up to date every 15 minutes while the app runs.
    func startWhatsAppSync() {
        whatsAppTask?.cancel()
        whatsAppTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            while !Task.isCancelled {
                if let self, self.settings.whatsApp.enabled, self.settings.whatsApp.autoSync { await self.syncWhatsApp(quiet: true) }
                try? await Task.sleep(for: .seconds(15 * 60))
            }
        }
    }

    /// Button and timer: uploads new photos of the group to the program's Drive folder and appends new messages to
    /// the chat document. Only this group's messages are read.
    func syncWhatsApp(quiet: Bool = false) async {
        guard !whatsAppSyncing else { return }
        let t = tour
        guard whatsAppAvailable, !t.whatsappGroupJid.isEmpty, !t.campaignId.isEmpty else { return }
        guard google.isConnected, !t.driveFolderId.isEmpty else {
            if !quiet { whatsAppStatus = "Needs Google and the tour's Drive folder." }
            return
        }
        whatsAppSyncing = true
        defer { whatsAppSyncing = false }
        let store = Self.whatsAppStore, jid = t.whatsappGroupJid, me = whatsAppMe, program = t.name
        do {
            guard try await Task.detached(operation: { try store.group(jid) }).value != nil else {
                whatsAppStatus = "This Mac's WhatsApp is not in the group “\(t.whatsappGroupName)”."
                return
            }
            let messages = try await Task.detached { try store.messages(group: jid, from: nil, to: nil) }.value
            let api: any GoogleAPI = google
            // folder and document in the tour folder (found by name if a team mate already created them)
            let existing = try await api.listFolder(t.driveFolderId)
            func find(_ name: String) -> String? { existing.first { $0["name"]?.string == name }?["id"]?.string }
            var folderId = t.whatsappPhotosFolderId, docId = t.whatsappChatDocId
            if folderId.isEmpty || !existing.contains(where: { $0["id"]?.string == folderId }) {
                if let f = find(WhatsAppSync.photosFolderName(program: program)) { folderId = f }
                else { folderId = try await google.createFolder(name: WhatsAppSync.photosFolderName(program: program), parent: t.driveFolderId) }
            }
            if docId.isEmpty || !existing.contains(where: { $0["id"]?.string == docId }) {
                if let d = find(WhatsAppSync.chatDocName(program: program)) { docId = d }
                else {
                    docId = try await api.createDocument(title: WhatsAppSync.chatDocName(program: program),
                                                         html: WhatsAppSync.docIntro(group: t.whatsappGroupName, program: program),
                                                         parent: t.driveFolderId)
                }
            }
            let docText = try await api.documentText(docId)
            let photoNames = try await api.listFolder(folderId).compactMap { $0["name"]?.string }
            let plan = WhatsAppSync.plan(messages: messages, docText: docText, photoNames: photoNames, me: me)
            if !plan.append.isEmpty { try await google.appendToDocument(id: docId, text: plan.append) }
            var uploaded = 0
            for (m, name) in plan.photos.prefix(60) {
                guard let data = try await Task.detached(operation: { try store.mediaData(group: jid, message: m) }).value else { continue }
                _ = try await google.upload(name: name, data: data, mimeType: "image/jpeg", parent: folderId)
                uploaded += 1
            }
            if let i = data.tours.firstIndex(where: { $0.campaignId == t.campaignId }) {
                data.tours[i].whatsappPhotosFolderId = folderId
                data.tours[i].whatsappChatDocId = docId
                data.tours[i].whatsappLastSync = Date()
                try? Store.save(data)
            }
            let more = plan.photos.count > 60 ? " (more next time)" : ""
            whatsAppStatus = "Synced \(Date().formatted(date: .omitted, time: .shortened)): \(plan.newMessages) new messages, \(uploaded) photos\(more)"
            if !quiet { flash(whatsAppStatus) }
        } catch {
            whatsAppStatus = "WhatsApp sync failed: \(error.localizedDescription)"
            if !quiet { lastError = whatsAppStatus }
        }
    }

    func syncWhatsAppNow() { Task { await syncWhatsApp() } }

    /// Bill's read-only view of the selected program's group (nothing else in WhatsApp).
    func billWhatsApp(from: Date?, to: Date?) async throws -> (group: String, messages: [WhatsAppMessage])? {
        let t = tour
        guard whatsAppAvailable, !t.campaignId.isEmpty, WhatsAppGroup.isGroupJid(t.whatsappGroupJid) else { return nil }
        let store = Self.whatsAppStore, jid = t.whatsappGroupJid
        let msgs = try await Task.detached { try store.messages(group: jid, from: from, to: to) }.value
        return (t.whatsappGroupName, msgs)
    }
}
#endif

import Foundation

/// Google Docs / Drive calls of the invitation-letter workflow.
extension GoogleClient {

    /// A Google Doc's structure (first tab's body is in `body`).
    public func document(_ id: String) async throws -> [String: Any] {
        try await call("GET", "https://docs.googleapis.com/v1/documents/\(id)") as? [String: Any] ?? [:]
    }

    /// Applies Docs API requests (replaceAllText, insertText, updateTextStyle …) in one batch. Returns the replies,
    /// one per request (e.g. the new footnote's id for createFootnote).
    @discardableResult
    public func updateDocument(_ id: String, requests: [[String: Any]]) async throws -> [[String: Any]] {
        guard !requests.isEmpty else { return [] }
        let r = try await call("POST", "https://docs.googleapis.com/v1/documents/\(id):batchUpdate", json: ["requests": requests])
        return (r as? [String: Any])?["replies"] as? [[String: Any]] ?? []
    }

    /// Exports a Google Doc (e.g. as "application/pdf").
    public func export(_ id: String, mimeType: String) async throws -> Data {
        let mt = mimeType.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? mimeType
        return try await data("https://www.googleapis.com/drive/v3/files/\(id)/export?mimeType=\(mt)")
    }

    /// The sub-folder with this name in `parent` (created if missing).
    public func subfolder(named name: String, in parent: String) async throws -> String {
        let escaped = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        var c = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        c.queryItems = [
            .init(name: "q", value: "'\(parent)' in parents and name = '\(escaped)' and mimeType = 'application/vnd.google-apps.folder' and trashed = false"),
            .init(name: "fields", value: "files(id)"),
            .init(name: "supportsAllDrives", value: "true"),
            .init(name: "includeItemsFromAllDrives", value: "true"),
        ]
        let url = c.url!.absoluteString.replacingOccurrences(of: "+", with: "%2B")
        let r = try await call("GET", url) as? [String: Any] ?? [:]
        if let id = (r["files"] as? [[String: Any]])?.first?["id"] as? String { return id }
        return try await createFolder(name: name, parent: parent)
    }

    /// Parent folder of a file (e.g. to put the signed PDF next to the letter).
    public func parentFolder(of id: String) async throws -> String? {
        let r = try await call("GET", "https://www.googleapis.com/drive/v3/files/\(id)?fields=parents&supportsAllDrives=true") as? [String: Any]
        return (r?["parents"] as? [String])?.first
    }

    /// Open (unresolved) comments on a file — review remarks that are not dealt with yet.
    public func openComments(_ id: String) async throws -> [String] {
        let r = try await call("GET", "https://www.googleapis.com/drive/v3/files/\(id)/comments?fields=comments(content,resolved,deleted,author(displayName))&pageSize=100") as? [String: Any] ?? [:]
        return (r["comments"] as? [[String: Any]] ?? []).filter { ($0["resolved"] as? Bool) != true && ($0["deleted"] as? Bool) != true }
            .map { c in
                let who = (c["author"] as? [String: Any])?["displayName"] as? String ?? ""
                return (who.isEmpty ? "" : "\(who): ") + (c["content"] as? String ?? "")
            }
    }

    /// Shares the Doc with one person through Google Drive; Google emails them the link with the message.
    /// Returns false if they own the Doc (nothing to share, no email).
    public func shareForReview(_ id: String, email: String, message: String) async throws -> Bool {
        let base = "https://www.googleapis.com/drive/v3/files/\(id)/permissions"
        // not readable for everyone (shared drives): then commenter, which never lowers inherited access there
        let r = try? await call("GET", "\(base)?supportsAllDrives=true&pageSize=100&fields=permissions(emailAddress,role)") as? [String: Any]
        let existing = (r?["permissions"] as? [[String: Any]] ?? []).map { (email: $0["emailAddress"] as? String ?? "", role: $0["role"] as? String ?? "") }
        guard let role = InvitationLetter.reviewRole(existing: existing, email: email) else { return false }
        _ = try await call("POST", "\(base)?supportsAllDrives=true&sendNotificationEmail=true&emailMessage=\(Self.q(message))",
                           json: ["type": "user", "role": role, "emailAddress": email])
        return true
    }

    private static let files = "https://www.googleapis.com/drive/v3/files"

    /// Google allows an approval on this file (depends on the Workspace edition, the admin's settings and the owner's domain).
    public func canRequestApproval(_ id: String) async throws -> Bool {
        let r = try await call("GET", "\(Self.files)/\(id)?supportsAllDrives=true&fields=capabilities(canStartApproval)") as? [String: Any]
        return (r?["capabilities"] as? [String: Any])?["canStartApproval"] as? Bool ?? false
    }

    /// The running approval of the file, else the latest one; nil = none was requested.
    public func approval(_ id: String) async throws -> InvitationLetter.Approval? {
        let fields = "items(approvalId,status,createTime,reviewerResponses(reviewer(displayName,emailAddress),response))"
        return InvitationLetter.latestApproval(try await call("GET", "\(Self.files)/\(id)/approvals?pageSize=100&fields=\(fields)") as? [String: Any] ?? [:])
    }

    /// Asks the people to approve the file; Google notifies them. An approval resets when the text changes, and the
    /// file is locked once all approved. A request still running is replaced.
    public func requestApproval(_ id: String, emails: [String], message: String) async throws {
        try await cancelApproval(id)
        _ = try await call("POST", "\(Self.files)/\(id)/approvals:start?fields=approvalId",
                           json: ["reviewerEmails": emails, "message": message, "fileContentChangeBehavior": "RESET_APPROVAL"] as [String: Any])
    }

    /// Cancels the running approval, if any.
    public func cancelApproval(_ id: String) async throws {
        guard let a = try await approval(id), a.isRunning else { return }
        _ = try await call("POST", "\(Self.files)/\(id)/approvals/\(a.id):cancel?fields=approvalId", json: [String: Any]())
    }

    /// Adds a comment to the file as a whole.
    public func addComment(_ id: String, _ text: String) async throws {
        _ = try await call("POST", "\(Self.files)/\(id)/comments?fields=id", json: ["content": text])
    }
}

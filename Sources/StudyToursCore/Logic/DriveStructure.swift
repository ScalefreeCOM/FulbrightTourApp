import Foundation

/// Google Drive structure of the study tours (shared with all team members). IDs come from the config file.
public enum DriveStructure {
    /// Shared parent folder; every study tour gets its own sub-folder named like its program (from the config file).
    public static var parentFolderId: String { AppConfig.current.driveParentFolderId }
    /// Google Slides template copied into each tour folder as the agenda (from the config file).
    public static var agendaTemplateId: String { AppConfig.current.agendaTemplateId }
    /// Google Form copied into each tour folder as the feedback form (from the config file; optional).
    public static var feedbackFormTemplateId: String { AppConfig.current.feedbackFormTemplateId }

    public static func folderURL(_ id: String) -> String { "https://drive.google.com/drive/folders/\(id)" }
    public static func slidesURL(_ id: String) -> String { "https://docs.google.com/presentation/d/\(id)/edit" }
    public static func formEditURL(_ id: String) -> String { "https://docs.google.com/forms/d/\(id)/edit" }
    public static func docURL(_ id: String) -> String { "https://docs.google.com/document/d/\(id)/edit" }
    public static func sheetURL(_ id: String) -> String { "https://docs.google.com/spreadsheets/d/\(id)/edit" }

    /// Files of a tour that are chosen from the user's recent Google files and linked on the program.
    public enum LinkedFile: String, CaseIterable, Sendable {
        case feedbackForm, feedbackResponses, report, internalReport

        public var title: String {
            switch self {
            case .feedbackForm: return "Feedback form"
            case .feedbackResponses: return "Responses sheet"
            case .report: return "Report for publication"
            case .internalReport: return "Internal report"
            }
        }
        public var mimeType: String {
            switch self {
            case .feedbackForm: return "application/vnd.google-apps.form"
            case .feedbackResponses: return "application/vnd.google-apps.spreadsheet"
            case .report, .internalReport: return "application/vnd.google-apps.document"
            }
        }
        /// Mapping key of the program field that holds the link.
        public var mappingKey: String {
            switch self {
            case .feedbackForm: return "program.feedbackForm"
            case .feedbackResponses: return "program.feedbackResponses"
            case .report: return "program.reportExternal"
            case .internalReport: return "program.reportInternal"
            }
        }
        public func url(_ id: String) -> String {
            switch self {
            case .feedbackForm: return DriveStructure.formEditURL(id)
            case .feedbackResponses: return DriveStructure.sheetURL(id)
            case .report, .internalReport: return DriveStructure.docURL(id)
            }
        }
    }

    /// A file from the user's Google Drive (for choosing a file to link).
    public struct DriveFile: Identifiable, Hashable, Sendable {
        public var id: String
        public var name: String
        public var modified: Date?
        public var viewedByMe: Date?
        public var owner: String
        public var url: String

        /// Parses a Drive API `files.list` response.
        public static func list(from json: [String: Any]) -> [DriveFile] {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let date = { (s: Any?) in (s as? String).flatMap { f.date(from: $0) } }
            return (json["files"] as? [[String: Any]] ?? []).compactMap { d in
                guard let id = d["id"] as? String, !id.isEmpty else { return nil }
                let owners = (d["owners"] as? [[String: Any]] ?? []).compactMap { $0["displayName"] as? String }
                return DriveFile(id: id, name: d["name"] as? String ?? "(untitled)", modified: date(d["modifiedTime"]),
                                 viewedByMe: date(d["viewedByMeTime"]), owner: owners.first ?? "",
                                 url: d["webViewLink"] as? String ?? "")
            }
        }
    }

    /// Drive search query for recent files of one type, optionally filtered by name.
    public static func recentFilesQuery(mimeType: String, nameContains: String = "") -> String {
        var q = "mimeType = '\(mimeType)' and trashed = false"
        let n = nameContains.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty {
            q += " and name contains '\(n.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'"))'"
        }
        return q
    }

    /// File/folder id from a Drive, Docs or Slides URL.
    public static func id(from url: String) -> String? {
        for pattern in [#"/folders/([A-Za-z0-9_-]{10,})"#, #"/d/([A-Za-z0-9_-]{10,})"#, #"[?&]id=([A-Za-z0-9_-]{10,})"#] {
            if let r = url.range(of: pattern, options: .regularExpression) {
                let m = String(url[r])
                if let i = m.lastIndex(where: { $0 == "/" || $0 == "=" }) { return String(m[m.index(after: i)...]) }
            }
        }
        return nil
    }

    public static func agendaName(program: String) -> String { "\(program) – Agenda" }
    public static func feedbackFormName(program: String) -> String { "\(program) – Feedback" }
    public static func reportName(program: String) -> String { "\(program) – Report (for publication)" }
    public static func internalReportName(program: String) -> String { "\(program) – Report (INTERNAL)" }
    /// The internal report with its sources as endnotes, to check where statements come from.
    public static func internalReportSourcesName(program: String) -> String { "\(program) – Report (INTERNAL, with sources)" }
}

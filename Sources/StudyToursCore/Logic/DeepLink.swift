import Foundation

/// Links that open the app on a screen and, optionally, a program:
/// `fulbright-tours://open?screen=phase4&program=<Salesforce Campaign id>`.
///
/// Used by the Google Apps Script web app ("Do this step in the desktop app"). A link only selects what to show;
/// it never starts work, sends data or carries member data. Anything unexpected is dropped rather than guessed.
public struct DeepLink: Equatable, Sendable {
    public static let scheme = "fulbright-tours"

    /// Screens a link may name: the same names as the web remote control (`overview`, `agenda`, `inbox`, `phase0`…`phase6`).
    public static let screens: Set<String> = Set(["overview", "agenda", "inbox"] + (0...6).map { "phase\($0)" })

    public var screen: String?
    /// Salesforce id of the program (Campaign).
    public var programId: String?

    public init(screen: String? = nil, programId: String? = nil) { self.screen = screen; self.programId = programId }

    /// Campaign ids: prefix 701, 15 or 18 characters.
    static func isProgramId(_ s: String) -> Bool {
        s.range(of: #"^701[A-Za-z0-9]{12}(?:[A-Za-z0-9]{3})?$"#, options: .regularExpression) != nil
    }

    /// The link for `url`, or nil when it is not one of ours (other scheme, other action, a malformed value).
    public static func parse(_ url: URL) -> DeepLink? {
        guard url.scheme?.lowercased() == scheme, url.host?.lowercased() == "open",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var link = DeepLink()
        for item in parts.queryItems ?? [] {
            guard let value = item.value, !value.isEmpty else { continue }
            switch item.name {
            case "screen":
                guard screens.contains(value) else { return nil }
                link.screen = value
            case "program":
                guard isProgramId(value) else { return nil }
                link.programId = value
            default:
                continue   // unknown parameters are ignored, so newer links still open older apps
            }
        }
        return link
    }

    /// The URL for this link (what the web app builds; kept here so both sides agree).
    public var url: URL {
        var c = URLComponents()
        c.scheme = Self.scheme; c.host = "open"
        var q: [URLQueryItem] = []
        if let screen { q.append(.init(name: "screen", value: screen)) }
        if let programId { q.append(.init(name: "program", value: programId)) }
        c.queryItems = q.isEmpty ? nil : q
        return c.url!
    }
}

import Foundation

/// Web research for an invitation letter: goals and strategies of the addressee and their office, what the host does on
/// the program's topic, and quotes that fit it.
/// A quote is only used if its exact words (and the speaker) are found on the page it comes from, because AI answers
/// sometimes invent quotes or change their wording.
extension InvitationLetter {

    public struct Research: Hashable, Sendable {
        public struct Fact: Hashable, Sendable, Decodable { public var text: String; public var url: String? }
        public struct Quote: Hashable, Sendable, Decodable {
            public var text: String
            public var speaker: String
            public var occasion: String?
            public var url: String?
        }
        public var facts: [Fact] = []
        /// Candidates from `parseResearch`; after `verify` only those found word for word on a page.
        public var quotes: [Quote] = []
        public var sources: [ToolLink] = []
        /// Quotes left out because no page confirmed them.
        public var unconfirmed = 0
        public init() {}
        public var isEmpty: Bool { facts.isEmpty && quotes.isEmpty }
    }

    public static func researchQuestion(_ a: Addressee, organization: String, topic: String, topicDetails: String, sample: String) -> String {
        """
        We prepare an official letter asking this host to receive a group of Fulbright grantees and alumni.
        Host: \(organization.isEmpty ? a.accountName : organization)
        Addressee: \(a.name)\(a.title.isEmpty ? "" : ", \(a.title)")
        Topic of the program: \(topic)
        \(topicDetails.isEmpty ? "" : "Background on the topic: \(topicDetails.prefix(1500))\n")
        The topic is the bridge between the addressee or their office and our delegation. Look for anything public and \
        professional that links them to the topic, so the letter can show why this conversation matters to both sides.
        Always search the web. Find:
        1. Up to 8 such links, strongest first, each with the address of its page:
           - goals, priorities and strategies the addressee has stated publicly in this office (professional only, \
        nothing about their private life, and only if the page is clearly about this person);
           - the strategy, current goals and programs of the office or institution (strategy papers, work programs, \
        annual reports), and its mandate;
           - anything else that ties them to the topic: speeches, publications, initiatives, events, earlier posts or \
        expertise of the addressee, and ties to the United States, to transatlantic exchange or to Fulbright.
        Word each one so that the link to the topic is clear, but do not stretch it: leave out what is only loosely related.
        Say who holds the goal (the person or the institution) and since when. Prefer the host's own website and the \
        last two years; leave out plans that have ended or were replaced.
        2. Up to 4 short quotes (at most 40 words) that fit the topic, by the addressee, the host's leadership or an \
        official document of the host. Copy them word for word from the page, as published, without omissions and \
        without translating; only quotes in the language of this text: "\(sample.prefix(200))". Give the address of \
        the page with the exact words. The speaker is who says these words: the author of the speech or text, not a \
        person it only cites or mentions. Leave out anything partisan, controversial or critical of a government. If you \
        find no fitting quote, return none; never compose or paraphrase one.
        Reply with JSON only: {"facts": [{"text": "...", "url": "..."}], "quotes": [{"text": "exact words", \
        "speaker": "name of the person or institution", "occasion": "e.g. speech at …, date", "url": "..."}]}
        """
    }

    public static func parseResearch(_ r: WebSearchResult) -> Research? {
        struct Raw: Decodable { var facts: [Research.Fact]?; var quotes: [Research.Quote]? }
        guard !r.sources.isEmpty, let raw = Assistant.decode(Raw.self, from: r.answer) else { return nil }
        var out = Research()
        out.sources = r.sources.filter { isPublicPage($0.url) }
        out.facts = (raw.facts ?? []).filter { !$0.text.isEmpty }.prefix(8).map { $0 }
        out.quotes = (raw.quotes ?? []).filter { quoteWords($0.text).count >= 5 && !quoteWords($0.speaker).isEmpty }.prefix(4).map { $0 }
        return out
    }

    /// Words and numbers, folded ("5 %" and "50 %" must differ).
    static func quoteWords(_ s: String) -> [String] { fold(s).split { !$0.isLetter && !$0.isNumber }.map(String.init) }

    static func containsText(_ text: String, _ part: String) -> Bool {
        let p = quoteWords(part)
        return !p.isEmpty && " \(quoteWords(text).joined(separator: " ")) ".contains(" \(p.joined(separator: " ")) ")
    }

    /// The readable text of a web page.
    static func pageText(_ html: String) -> String {
        var t = html.replacingOccurrences(of: #"(?is)<(script|style|noscript)\b.*?</\1>|<!--.*?-->|<[^>]+>"#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"&([A-Za-z])(uml|acute|grave|circ|cedil|tilde|ring);"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: "&szlig;", with: "ß")
        for (code, char) in [("&#39;", "'"), ("&#x27;", "'"), ("&#228;", "a"), ("&#246;", "o"), ("&#252;", "u"), ("&#223;", "ß"), ("&#233;", "e")] {
            t = t.replacingOccurrences(of: code, with: char, options: .caseInsensitive)
        }
        return t.replacingOccurrences(of: #"&#?\w+;"#, with: " ", options: .regularExpression)
    }

    /// An https address on the public internet (the addresses come from an AI answer).
    static func isPublicPage(_ url: String) -> Bool {
        guard let u = URL(string: url), u.scheme?.lowercased() == "https", let h = u.host?.lowercased(), h.contains("."), u.user == nil, u.port == nil else { return false }
        return !h.hasSuffix(".local") && !h.hasSuffix(".internal") && !h.hasSuffix(".localhost") && !h.contains(":")
            && h.range(of: #"^[0-9.]+$"#, options: .regularExpression) == nil
    }

    public typealias PageLoader = @Sendable (URL) async throws -> (html: String, url: URL)

    /// Keeps the quotes whose exact words and speaker are on the page given for them or on one of the sources.
    public static func verify(_ r: Research, load: PageLoader = loadPage) async -> Research {
        var out = r, pages: [String: (text: String, url: URL)?] = [:]
        out.quotes = []
        for var q in r.quotes {
            var found = false
            for link in ([q.url ?? ""] + r.sources.prefix(5).map(\.url)) where isPublicPage(link) {
                if pages[link] == nil {
                    pages[link] = .some((try? await load(URL(string: link)!)).map { (pageText($0.html), $0.url) })
                }
                guard let page = pages[link] ?? nil, containsText(page.text, q.text),
                      let name = quoteWords(q.speaker).last, containsText(page.text, name) else { continue }
                q.url = page.url.absoluteString      // the page itself instead of the search engine's redirect
                found = true
                break
            }
            if found { out.quotes.append(q) } else { out.unconfirmed += 1 }
        }
        return out
    }

    @Sendable public static func loadPage(_ url: URL) async throws -> (html: String, url: URL) {
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue("Mozilla/5.0 (compatible; quote check)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200, data.count < 5_000_000 else { throw AppError("The page could not be read.") }
        return (String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? "", resp.url ?? url)
    }

    /// The research as part of the letter prompt ("" = nothing found).
    static func researchText(_ r: Research?) -> String {
        guard let r, !r.isEmpty else { return "" }
        var t = "\n\nWEB RESEARCH ON THE HOST AND THE TOPIC:\n" + r.facts.map { "- \($0.text)" }.joined(separator: "\n")
        if !r.quotes.isEmpty {
            t += "\nQUOTES:\n" + r.quotes.map { q in
                "- “\(q.text)” — \(q.speaker)\((q.occasion ?? "").isEmpty ? "" : ", \(q.occasion!)")"
            }.joined(separator: "\n")
        }
        return t
    }

    /// The confirmed quotes that the letter really uses.
    public static func usedQuotes(in body: String, _ r: Research) -> [Research.Quote] { r.quotes.filter { containsText(body, $0.text) } }

    /// Quoted passages in the letter that are neither a confirmed quote nor in the given texts (sample, topic).
    public static func unconfirmedQuotes(in body: String, _ r: Research?, allowed: [String]) -> [String] {
        let ns = body as NSString
        let re = try! NSRegularExpression(pattern: #"[“„«"]([^“”„«»"]+)[”“»"]"#)
        return re.matches(in: body, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }.filter { q in
            quoteWords(q).count >= 5 && !(allowed + (r?.quotes.map(\.text) ?? [])).contains { containsText($0, q) }
        }
    }

    /// Comment on the Doc, so the reviewers can check the quote.
    public static func quoteComment(_ q: Research.Quote) -> String {
        "Quote used in this letter: “\(q.text)” — \(q.speaker)\((q.occasion ?? "").isEmpty ? "" : ", \(q.occasion!)"). Source: \(q.url ?? "")\nPlease check that it fits, then resolve this comment."
    }
}

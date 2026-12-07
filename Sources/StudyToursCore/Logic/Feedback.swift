import Foundation

/// The attendees' feedback form (a Google Form copied from the template) and the report built from its responses.
///
/// Data protection: quotes are only taken from respondents who agreed in the form's consent question; a name is
/// only shown when the consent answer says so. The AI drafting the report sees the quote texts (no names),
/// overall ratings and public tour facts — the app inserts the quotes and their attribution itself.
public enum Feedback {

    // MARK: Form structure

    public enum Kind: Hashable, Sendable {
        case scale(low: Int, high: Int)      // linear scale, rating, or a grid row with numeric columns
        case choice([String])                // radio / checkbox / dropdown
        case text                            // short answer
        case paragraph                       // long answer
        case other                           // date, time, file upload …
    }

    public struct Question: Hashable, Sendable {
        public var id: String
        public var title: String
        public var kind: Kind
        public init(id: String, title: String, kind: Kind) { self.id = id; self.title = title; self.kind = kind }
    }

    public struct Form: Hashable, Sendable {
        public var title: String
        public var responderURL: String
        public var questions: [Question]
    }

    /// Parses a Forms API `forms.get` result.
    public static func parseForm(_ json: [String: Any]) -> Form {
        let info = json["info"] as? [String: Any] ?? [:]
        var questions: [Question] = []
        for item in json["items"] as? [[String: Any]] ?? [] {
            let itemTitle = clean(item["title"] as? String ?? "")
            if let qi = item["questionItem"] as? [String: Any], let q = qi["question"] as? [String: Any],
               let id = q["questionId"] as? String {
                questions.append(Question(id: id, title: itemTitle, kind: kind(of: q)))
            } else if let group = item["questionGroupItem"] as? [String: Any] {
                // grid: one question per row; numeric columns (1…5) count as a scale
                let cols = ((group["grid"] as? [String: Any])?["columns"] as? [String: Any])?["options"] as? [[String: Any]] ?? []
                let values = cols.compactMap { $0["value"] as? String }
                let numbers = values.compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                let k: Kind = !numbers.isEmpty && numbers.count == values.count
                    ? .scale(low: numbers.min()!, high: numbers.max()!) : .choice(values)
                for q in group["questions"] as? [[String: Any]] ?? [] {
                    guard let id = q["questionId"] as? String else { continue }
                    let row = clean((q["rowQuestion"] as? [String: Any])?["title"] as? String ?? "")
                    questions.append(Question(id: id, title: row.isEmpty ? itemTitle : "\(itemTitle) – \(row)", kind: k))
                }
            }
        }
        return Form(title: info["title"] as? String ?? "", responderURL: json["responderUri"] as? String ?? "", questions: questions)
    }

    private static func kind(of q: [String: Any]) -> Kind {
        if let s = q["scaleQuestion"] as? [String: Any] {
            return .scale(low: s["low"] as? Int ?? 1, high: s["high"] as? Int ?? 5)
        }
        if let r = q["ratingQuestion"] as? [String: Any] { return .scale(low: 1, high: r["ratingScaleLevel"] as? Int ?? 5) }
        if let c = q["choiceQuestion"] as? [String: Any] {
            return .choice((c["options"] as? [[String: Any]] ?? []).compactMap { $0["value"] as? String })
        }
        if let t = q["textQuestion"] as? [String: Any] { return (t["paragraph"] as? Bool ?? false) ? .paragraph : .text }
        return .other
    }

    private static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Parses `forms.responses.list` results: one dictionary per response, question id → answer values.
    public static func parseResponses(_ responses: [[String: Any]]) -> [[String: [String]]] {
        responses.map { r in
            var out: [String: [String]] = [:]
            for (qid, a) in r["answers"] as? [String: Any] ?? [:] {
                let values = (((a as? [String: Any])?["textAnswers"] as? [String: Any])?["answers"] as? [[String: Any]] ?? [])
                    .compactMap { $0["value"] as? String }
                if !values.isEmpty { out[qid] = values }
            }
            // collected email (forms set to collect emails) — used to find the attendee's name
            if let e = r["respondentEmail"] as? String, !e.isEmpty { out[respondentEmailKey] = [e] }
            return out
        }
    }

    // MARK: Question roles

    public static let defaultConsentKeywords = ["quote", "quoted", "quoting", "publish", "publication", "consent", "permission",
                                                "zitier", "veröffentlich", "einverstanden", "einwilligung"]

    /// Key of the respondent's collected email in a parsed response.
    public static let respondentEmailKey = "_respondentEmail"

    public struct Roles: Hashable, Sendable {
        public var consent: Question?
        public var name: Question?
        public var quoteSources: [Question]
        /// A free-text question asking for a quote to publish ("Do you have a quote we can publish with your name?"):
        /// answering it is the consent, and only its answers are quoted — with the respondent's name.
        public var publishQuote: Question? = nil
    }

    /// Which question asks for consent, which for the name, and which free-text questions may supply quotes.
    public static func roles(_ form: Form, consentKeywords: [String] = []) -> Roles {
        let keywords = (consentKeywords.isEmpty ? defaultConsentKeywords : consentKeywords).map { $0.lowercased() }
        func matches(_ q: Question) -> Bool { let t = q.title.lowercased(); return keywords.contains { t.contains($0) } }
        // prefer a choice question (yes / anonymously / no); otherwise a free-text question asking for a quote to
        // publish is the quote itself; otherwise any matching question
        let choiceConsent = form.questions.first { if case .choice = $0.kind { return matches($0) } else { return false } }
        let publishQuote = choiceConsent == nil
            ? form.questions.first { ($0.kind == .text || $0.kind == .paragraph) && matches($0) } : nil
        let consent = choiceConsent ?? (publishQuote == nil ? form.questions.first(where: matches) : nil)
        let personal = ["mail", "phone", "telefon", "organi", "company", "institution", "firma", "position", "job"]
        let name = form.questions.first { q in
            // the quote question ("… publish with your name?") mentions a name but is not the name question
            guard q.id != consent?.id, q.id != publishQuote?.id, q.kind == .text else { return false }
            let t = q.title.lowercased()
            return t.range(of: #"\bname\b"#, options: .regularExpression) != nil && !personal.contains { t.contains($0) }
        }
        let quoteSources = form.questions.filter { q in
            guard q.id != consent?.id, q.id != name?.id, q.kind == .text || q.kind == .paragraph else { return false }
            let t = q.title.lowercased()
            return !personal.contains { t.contains($0) } && t.range(of: #"\bname\b"#, options: .regularExpression) == nil
        }
        if let publishQuote { return Roles(consent: nil, name: name, quoteSources: [publishQuote], publishQuote: publishQuote) }
        return Roles(consent: consent, name: name, quoteSources: quoteSources)
    }

    // MARK: Consent

    public enum Consent: String, Hashable, Sendable { case named, anonymous, none }

    /// Interprets the answer to the consent question. Conservative: unclear answers are "no",
    /// and a plain "yes" quotes anonymously — a name is only used when the answer mentions it.
    public static func consent(_ answers: [String]) -> Consent {
        let a = answers.joined(separator: " ").lowercased()
        guard !a.trimmingCharacters(in: .whitespaces).isEmpty else { return .none }
        let anonymous = ["anonym", "without my name", "without name", "without naming", "not with my name", "no name",
                         "initials", "ohne namen", "ohne meinen namen", "nicht namentlich", "nicht mit namen", "nicht mit meinem namen"]
        if isNegative(a) { return .none }
        if anonymous.contains(where: a.contains) { return .anonymous }
        let words = ["yes", "ja", "ok", "okay", "sure", "may"]              // whole words only ("ja" ≠ "Jahr")
        let stems = ["agree", "consent", "einverstanden", "zustimm", "gerne", "happy to"]
        let positive = words.contains { a.range(of: #"\b\#($0)\b"#, options: .regularExpression) != nil } || stems.contains(where: a.contains)
        guard positive else { return .none }
        let named = ["with my name", "with name", "full name", "by name", "mit namen", "mit meinem namen", "namentlich"]
        return named.contains(where: a.contains) ? .named : .anonymous
    }

    private static func isNegative(_ a: String) -> Bool {
        let negatives = [#"^\s*no\b"#, #"^\s*nein\b"#, #"\bdo not\b"#, #"\bdon't\b"#, #"\bdisagree\b"#, #"\bnot agree\b"#,
                         #"\bnot at all\b"#, #"\bnot be quoted\b"#, #"\bnot to be quoted\b"#, #"\bkeine\b"#, #"\bnicht einverstanden\b"#,
                         #"\bmöchte nicht\b"#]
        return negatives.contains { a.range(of: $0, options: .regularExpression) != nil }
    }

    // MARK: Summary

    public struct Rating: Hashable, Sendable {
        public var question: String
        public var average: Double
        public var low: Int, high: Int
        public var count: Int
    }

    public struct Choice: Hashable, Sendable {
        public var question: String
        public var counts: [(option: String, count: Int)]
        public var total: Int
        public static func == (a: Choice, b: Choice) -> Bool {
            a.question == b.question && a.total == b.total && a.counts.map(\.option) == b.counts.map(\.option) && a.counts.map(\.count) == b.counts.map(\.count)
        }
        public func hash(into h: inout Hasher) { h.combine(question); h.combine(total) }
    }

    public struct Quote: Identifiable, Hashable, Sendable {
        public var id: String            // "Q1", "Q2" … — the marker the AI uses
        public var text: String
        public var attribution: String?  // the respondent's name, only with consent to be named
        public var question: String
    }

    public struct Summary: Hashable, Sendable {
        public var responseCount: Int
        public var roles: Roles
        public var ratings: [Rating]
        public var choices: [Choice]
        public var quotes: [Quote]
        public var consented: Int        // respondents who allow quotes (named or anonymous)
        public var named: Int
        /// Every free-text answer of every respondent, without names ("A1", "A2" …) — for the internal report only.
        /// Excludes the name, consent and personal-data questions and the publishable-quote question (those are `quotes`).
        public var answers: [Quote] = []
    }

    /// Minimum length for an answer to be offered as a quote (short answers like "Berlin" are not quotes).
    public static func isQuotable(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count >= 25 && t.split(whereSeparator: \.isWhitespace).count >= 5
    }

    /// Answers to a publishable-quote question that mean "no quote".
    static func isNoQuote(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        return t.isEmpty || ["no", "none", "nope", "n/a", "na", "nothing", "no quote", "nein", "keine", "kein", "nichts", "-"].contains(t)
    }

    /// `namesByEmail`: attendees' names by lower-cased email, for forms that collect emails instead of asking the name.
    public static func summarize(form: Form, responses: [[String: [String]]], consentKeywords: [String] = [],
                                 namesByEmail: [String: String] = [:]) -> Summary {
        let roles = roles(form, consentKeywords: consentKeywords)
        var ratings: [Rating] = [], choices: [Choice] = []
        for q in form.questions where q.id != roles.consent?.id && q.id != roles.name?.id {
            switch q.kind {
            case .scale(let low, let high):
                let v = responses.compactMap { $0[q.id]?.first.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } }
                if !v.isEmpty { ratings.append(Rating(question: q.title, average: v.reduce(0, +) / Double(v.count), low: low, high: high, count: v.count)) }
            case .choice(let options):
                var c: [String: Int] = [:]
                for r in responses { for v in r[q.id] ?? [] { c[v, default: 0] += 1 } }
                let total = responses.filter { $0[q.id] != nil }.count
                guard total > 0 else { continue }
                let ordered = options.filter { c[$0] != nil } + c.keys.filter { !options.contains($0) }.sorted()
                choices.append(Choice(question: q.title, counts: ordered.map { ($0, c[$0] ?? 0) }, total: total))
            default: break
            }
        }
        var quotes: [Quote] = [], consented = 0, named = 0
        if let pq = roles.publishQuote {
            for r in responses {
                let texts = (r[pq.id] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !isNoQuote($0) }
                guard !texts.isEmpty else { continue }
                consented += 1
                let typed = roles.name.flatMap { r[$0.id]?.first?.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
                let byEmail = r[respondentEmailKey]?.first.flatMap { namesByEmail[$0.lowercased()] }
                let attribution = typed ?? byEmail
                if attribution != nil { named += 1 }
                for text in texts {
                    quotes.append(Quote(id: "Q\(quotes.count + 1)", text: strippingSignature(text, name: attribution ?? typed),
                                        attribution: attribution, question: pq.title))
                }
            }
        } else if let consentQ = roles.consent {
            for r in responses {
                let level = consent(r[consentQ.id] ?? [])
                guard level != .none else { continue }
                consented += 1
                let name = roles.name.flatMap { r[$0.id]?.first?.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
                let attribution = level == .named ? name : nil
                if attribution != nil { named += 1 }
                for q in roles.quoteSources {
                    for text in r[q.id] ?? [] where isQuotable(text) {
                        quotes.append(Quote(id: "Q\(quotes.count + 1)", text: strippingSignature(text, name: name),
                                            attribution: attribution, question: q.title))
                    }
                }
            }
        }
        // all free-text answers, anonymous, grouped by question in form order (internal report)
        let personal = ["mail", "phone", "telefon", "organi", "company", "institution", "firma", "position", "job"]
        var answers: [Quote] = []
        for q in form.questions where q.kind == .text || q.kind == .paragraph {
            guard q.id != roles.consent?.id, q.id != roles.name?.id, q.id != roles.publishQuote?.id else { continue }
            let t = q.title.lowercased()
            guard !personal.contains(where: t.contains), t.range(of: #"\bname\b"#, options: .regularExpression) == nil else { continue }
            for r in responses {
                // a signature under the answer would give the respondent away: removed
                let name = roles.name.flatMap { r[$0.id]?.first?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    ?? r[respondentEmailKey]?.first.flatMap { namesByEmail[$0.lowercased()] }
                for v in r[q.id] ?? [] where !isNoQuote(v) {
                    answers.append(Quote(id: "A\(answers.count + 1)", text: strippingSignature(v, name: name),
                                         attribution: nil, question: q.title))
                }
            }
        }
        return Summary(responseCount: responses.count, roles: roles, ratings: ratings, choices: choices,
                       quotes: quotes, consented: consented, named: named, answers: answers)
    }

    /// The answer without the respondent's own name signed at its end ("… study trip! Jane Doe"), which would
    /// otherwise appear twice next to the attribution (or give an anonymous answer away). Full name or first name.
    public static func strippingSignature(_ text: String, name: String?) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return t }
        let candidates = [name] + (name.split(separator: " ").first.map { String($0) }.flatMap { $0.count >= 3 && $0 != name ? [$0] : [] } ?? [])
        for n in candidates {
            guard let r = t.range(of: n, options: [.caseInsensitive, .diacriticInsensitive, .backwards, .anchored]) else { continue }
            let before = t[..<r.lowerBound]
            // only a signature: after the end of a sentence, a line break or a dash — not the end of a sentence about someone
            let gap = before.reversed().prefix { $0 == " " || $0 == "\t" }.count
            let mark = before.dropLast(gap).last
            guard before.isEmpty || before.dropLast(gap).hasSuffix("\n") || mark.map({ ".!?…)\"”-–—,;".contains($0) }) == true
            else { continue }
            let rest = String(before).trimmingCharacters(in: CharacterSet(charactersIn: " \n\t-–—,;"))
            guard !rest.isEmpty else { return t }
            t = rest
            break
        }
        return t
    }

    // MARK: Report

    /// Public facts about the tour for the report (no attendee data).
    public struct Facts: Sendable {
        public var tourName: String
        public var city: String
        public var start: Date
        public var end: Date
        public var attendees: Int?
        public var visits: [(organization: String, date: Date?, speakers: [String])]
        public var agenda: [(title: String, date: Date, location: String)]
        /// The organizer's own LinkedIn posts about the tour (see `LinkedInPosts.about`).
        public var posts: [LinkedInPost] = []
        public init(tourName: String, city: String, start: Date, end: Date, attendees: Int?,
                    visits: [(organization: String, date: Date?, speakers: [String])], agenda: [(title: String, date: Date, location: String)]) {
            self.tourName = tourName; self.city = city; self.start = start; self.end = end; self.attendees = attendees
            self.visits = visits; self.agenda = agenda
        }
    }

    /// The report's tour facts. Only Closed Won host visits (Opportunities) count: the visit list holds just those,
    /// and the agenda drops every entry linked to another visit, every tentative entry and visit entries that are
    /// not linked to an Opportunity (they cannot be checked). `excluded` names the agenda entries left out.
    /// `visits` should be freshly loaded from the database.
    public static func reportFacts(tour: Tour, visits: [HostVisit], attendees: Int?) -> (facts: Facts, excluded: [String]) {
        let won = visits.filter(\.isConfirmed).sorted { ($0.visitStart ?? .distantFuture) < ($1.visitStart ?? .distantFuture) }
        let wonIds = Set(won.map(\.id))
        var agenda: [AgendaItem] = [], excluded: [String] = []
        for item in tour.agenda.filter(\.publicItem).sorted(by: { $0.start < $1.start }) {
            if let opp = item.opportunityId {
                // the visit itself is in the visit list; a non-won one is left out
                if !wonIds.contains(opp) { excluded.append(item.title) }
            } else if item.tentative == true || item.kind == .visit {
                excluded.append(item.title)
            } else {
                agenda.append(item)
            }
        }
        let facts = Facts(tourName: tour.name, city: tour.city, start: tour.startDate, end: tour.endDate, attendees: attendees,
                          visits: won.map { (organization: $0.organization.isEmpty ? $0.name : $0.organization,
                                             date: $0.visitStart, speakers: $0.speakers) },
                          agenda: agenda.map { (title: $0.title, date: $0.start, location: $0.location) })
        return (facts, excluded)
    }

    public struct Draft: Codable, Hashable, Sendable {
        public struct Section: Codable, Hashable, Sendable { public var heading: String; public var paragraphs: [String] }
        public var title: String
        public var lead: String
        public var sections: [Section]
        public var highlightQuotes: [String]?
        /// Internal report: the key points for readers in a hurry (shown as bullets after the lead).
        public var executiveSummary: [String]?

        /// The quote markers ({{Q1}}, {{A3}}) used in the text.
        public var quotedIds: Set<String> {
            let all = ([lead] + (executiveSummary ?? []) + sections.flatMap(\.paragraphs)).joined(separator: "\n")
            return Set(ReportDocument.quoteRE.matches(in: all, range: NSRange(all.startIndex..., in: all))
                .compactMap { Range($0.range(at: 1), in: all).map { String(all[$0]) } })
        }

        /// The quotes to highlight: known, not already quoted in the text, each once.
        public func highlights(_ quotes: [Quote]) -> [Quote] {
            var seen = quotedIds
            return (highlightQuotes ?? []).compactMap { id in
                guard seen.insert(id).inserted else { return nil }
                return quotes.first { $0.id == id }
            }
        }

        /// Every piece of text, for checks.
        var allText: [String] { [title, lead] + (executiveSummary ?? []) + sections.flatMap { [$0.heading] + $0.paragraphs } }
    }

    /// The banned phrases found in a draft (case-insensitive), each once, in list order.
    public static func styleFindings(_ d: Draft) -> [String] {
        let text = d.allText.joined(separator: "\n")
        return bannedPhrases.filter { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    /// Asks the AI to rewrite only the sentences with the flagged phrases; markers and citations stay as they are.
    public static func revisionPrompt(_ d: Draft, findings: [String]) -> (system: String, prompt: String)? {
        guard let data = try? JSONEncoder().encode(d), let json = String(data: data, encoding: .utf8) else { return nil }
        let system = "You edit report drafts for the Fulbright alumni association. \(styleRule) Answer with JSON only."
        let prompt = """
        This draft uses words the editors rejected as exaggerated or AI-sounding: \(findings.map { "“\($0)”" }.joined(separator: ", ")).
        Rewrite only the sentences that contain them, in plain and concrete words; leave everything else exactly as it is. \
        Keep every {{…}} quote marker and every [[…]] citation unchanged and in place, and do not add facts.
        Return the complete draft in the same JSON structure:
        \(json)
        """
        return (system, prompt)
    }

    private static func day(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "EEEE"
        return f.string(from: d) + ", " + date(d)
    }

    /// "1st", "2nd", "3rd", "11th", "22nd" …
    public static func ordinal(_ n: Int) -> String {
        let suffix = (11...13).contains(n % 100) ? "th" : [1: "st", 2: "nd", 3: "rd"][n % 10] ?? "th"
        return "\(n)\(suffix)"
    }

    /// A date with the day as an ordinal: "30th September 2026" (`month`/`year` false leave them out).
    public static func date(_ d: Date, month: Bool = true, year: Bool = true) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB")
        var s = ordinal(Calendar.current.component(.day, from: d))
        if month { f.dateFormat = "MMMM"; s += " " + f.string(from: d) }
        if year { f.dateFormat = "yyyy"; s += " " + f.string(from: d) }
        return s
    }

    /// The tour facts block shared by both report prompts. The tour is named by city and dates only — never by the
    /// program's database name.
    private static func factsBlock(_ facts: Facts, ids: Bool) -> String {
        func tag(_ id: String) -> String { ids ? "[\(id)] " : "- " }
        var p = (ids ? "[T] " : "") + "The tour: a European Fulbright Study Tour" + (facts.city.isEmpty ? "" : " to \(facts.city)") + "\n"
        p += (ids ? "[T] " : "") + "Dates: \(day(facts.start)) – \(day(facts.end))\n"
        if let a = facts.attendees, a > 0 { p += (ids ? "[T] " : "") + "Number of participants: \(a)\n" }
        if !facts.visits.isEmpty {
            p += "\nConfirmed visits:\n"
            for (i, v) in facts.visits.enumerated() {
                p += tag("V\(i + 1)") + "\(v.organization)" + (v.date.map { " (\(day($0)))" } ?? "")
                p += v.speakers.isEmpty ? "\n" : " — speakers: \(v.speakers.joined(separator: "; "))\n"
            }
        }
        if !facts.agenda.isEmpty {
            p += "\nPublic agenda:\n"
            for (i, a) in facts.agenda.enumerated() {
                p += tag("G\(i + 1)") + "\(day(a.date)): \(a.title)" + (a.location.isEmpty ? "" : " (\(a.location))") + "\n"
            }
        }
        if !facts.posts.isEmpty {
            p += "\nThe organizer's own LinkedIn posts about this tour — a first-hand account. Use them as the main source " +
                 "for what happened at the visits (topics, speakers, moments, atmosphere). They are not participant feedback: " +
                 "do not present them as quotes from participants, and do not name individual participants mentioned in them " +
                 "(hosts, speakers and institutions may be named). A repost only shows that the organizer shared that post; its " +
                 "content is unknown, so mention it at most as shared, never describe what it says:\n"
            for (i, post) in facts.posts.enumerated() {
                let when = post.date.map(day) ?? "undated"
                if post.isRepost {
                    p += "\n" + (ids ? "[L\(i + 1)] " : "") + "reposted \(when), without own words: \(post.sharedUrl ?? post.link ?? "")\n"
                } else {
                    p += "\n" + (ids ? "[L\(i + 1)] " : "") + "posted \(when)" + (post.sharedUrl.map { " (sharing \($0))" } ?? "") + ":\n" + post.text + "\n"
                }
            }
        }
        return p
    }

    /// Shared rule against invented content.
    private static let sourceRule = "Every detail must come from the material provided — the tour facts, the organizer's " +
        "LinkedIn posts (if any) and the participants' feedback. Never invent or embellish names, numbers, quotes, events, " +
        "places, topics or impressions; if the material does not say it, leave it out rather than filling the gap."

    /// How the reports should read — from the reviewers' comments on the first drafts: sober, concrete, no AI tone.
    static let styleRule = """
    Write plain, sober, concrete English, as an experienced journalist writes for well-informed alumni. No superlatives, \
    marketing or corporate language, clichés or dramatic metaphors; too much praise makes readers suspicious. Say what \
    happened and what was discussed, with concrete facts instead of adjectives (e.g. "the 27 member states", not "a \
    diverse union"). Avoid filler connectors ("In contrast", "Furthermore", "Moreover", "Adding a fascinating layer") — \
    simply start the next point. Never use these words or phrases: \(bannedPhrases.joined(separator: ", ")). Name EU \
    institutions precisely — the European Council (heads of state or government) and the Council of the European Union \
    (ministers) are different bodies; never write "EU summits" — and if the material does not say which body, write only \
    what it says. Introduce abbreviations at first use, e.g. "Members of the European Parliament (MEPs)". No street \
    addresses or landmarks unless they matter to the story. Money paid by participants is "the participation fee", not \
    an "investment". Write dates with ordinal days as in the material, e.g. "Wednesday, 30th September".
    """

    /// Words the reviewers marked as AI-sounding or exaggerated; the draft is checked for them (`styleFindings`).
    public static let bannedPhrases = [
        "immense", "unparalleled", "unprecedented", "profound", "demystif", "deep dive", "deep-dive", "fast-paced",
        "unique", "refreshingly", "mini-embassy", "numerous", "engine room", "heart of Europe", "resounding",
        "statecraft", "EU summits", "hardwired", "tapestry", "delve", "testament to", "invaluable", "game-changer",
        "cutting-edge", "seamless", "vibrant", "showcas", "in today's", "ever-changing", "landscape of",
    ]

    /// Speakers: all of them or none — the reviewers asked for every speaker with role and affiliation.
    static let speakerRule = """
    Name the speakers the material gives — at every visit, not only at some — each with role and affiliation as given, \
    e.g. "Jane Doe, Member of the European Parliament (EPP)" or "John Doe, Adviser in the Directorate-General for Research \
    and Innovation (DG RTD) at the European Commission". Use the party group of MEPs and the Directorate-General of \
    Commission staff when the material gives them. Never invent a name, role or affiliation; for a visit without speakers \
    in the material, name the institution only.
    """

    /// Quotes the reviewers did not want: an answer that is unkind to a speaker or host, or an aside about the respondent.
    static let quoteRule = "Quote only answers that read well in print and are fair to the speakers and hosts: never quote " +
        "an answer that is unflattering to a speaker or host or contains a personal aside (e.g. \"can't remember her name\"); " +
        "cite or summarise it instead, or leave it out. A highlighted quote must not repeat a quote already used in the text."

    private static let namingRule = "Refer to the tour only by its city and dates (e.g. “the Fulbright Study Tour to Brussels " +
        "in September 2026”); it has no other name."

    /// The rule for citing sources: the AI ends each statement with the ids of the material it rests on, e.g. [[V2]];
    /// the app turns them into endnotes (`ReportDocument`, `documentHTML`). Internal report only.
    private static let citationRule = """
    Cite your sources: every item of the material carries an id in square brackets (T = tour facts, V = confirmed \
    visits, G = agenda, L = the organizer's LinkedIn posts, F = feedback questions, Q/A = quotes and answers). End every \
    sentence that states a fact, an impression or an assessment with the ids it rests on in double square brackets, \
    placed after the full stop, e.g. "… on energy policy. [[V2, L1]]". A sentence no item supports must not be written. \
    Quotes inserted with {{…}} markers are sourced automatically and need no citation. The citations become endnotes.
    """

    /// A source the internal report may cite: `[[id]]` in the AI's text becomes an endnote with `text`.
    public struct Source: Hashable, Sendable {
        public var id: String
        public var text: String
        public init(id: String, text: String) { self.id = id; self.text = text }
    }

    /// Every source of a report, with the ids the prompts show. `answers`: the anonymous free-text answers are
    /// sources too (internal report only — the publication report can never cite them).
    public static func sources(facts: Facts, summary: Summary?, answers: Bool) -> [Source] {
        var out = [Source(id: "T", text: "Tour record in Salesforce (city, dates, participants)")]
        for (i, v) in facts.visits.enumerated() {
            out.append(Source(id: "V\(i + 1)", text: "Confirmed host visit in Salesforce: \(v.organization)" + (v.date.map { ", \(day($0))" } ?? "")
                              + (v.speakers.isEmpty ? "" : "; speakers: " + v.speakers.joined(separator: "; "))))
        }
        for (i, a) in facts.agenda.enumerated() {
            out.append(Source(id: "G\(i + 1)", text: "Tour agenda: \(a.title), \(day(a.date))"))
        }
        for (i, post) in facts.posts.enumerated() {
            out.append(Source(id: "L\(i + 1)", text: (post.isRepost ? "LinkedIn repost by the organizer" : "LinkedIn post by the organizer") + (post.date.map { ", \(day($0))" } ?? "")
                              + (post.link.map { ": \($0)" } ?? "")))
        }
        if let s = summary, s.responseCount > 0 {
            for (i, r) in s.ratings.enumerated() {
                out.append(Source(id: "F\(i + 1)", text: "Feedback form, question “\(r.question)” (\(r.count) answers)"))
            }
            for (i, c) in s.choices.enumerated() {
                out.append(Source(id: "F\(s.ratings.count + i + 1)", text: "Feedback form, question “\(c.question)” (\(c.total) answers)"))
            }
            for q in s.quotes {
                out.append(Source(id: q.id, text: "Feedback form: quote the respondent agreed to publish with their name"))
            }
            if answers {
                for a in s.answers { out.append(Source(id: a.id, text: "Feedback form: anonymous answer to “\(a.question)”")) }
            }
        }
        return out
    }

    /// Ratings and choice counts of the feedback form.
    private static func figuresBlock(_ s: Summary, attendees: Int? = nil) -> String {
        var p = "\nAttendee feedback (\(s.responseCount) responses"
        if let a = attendees, a > 0 {
            let rate = Int((Double(s.responseCount) / Double(a) * 100).rounded())
            p += " from \(a) participants, a response rate of \(rate)%"
            if rate < 50 { p += " — preliminary: few participants have answered so far" }
        }
        p += "):\n"
        for (i, r) in s.ratings.enumerated() { p += "[F\(i + 1)] \(r.question): average \(String(format: "%.1f", r.average)) on a scale of \(r.low)–\(r.high) (\(r.count) answers)\n" }
        for (i, c) in s.choices.enumerated() {
            p += "[F\(s.ratings.count + i + 1)] \(c.question): " + c.counts.map { "\($0.option) \($0.count)" }.joined(separator: ", ") + " (of \(c.total))\n"
        }
        return p
    }

    /// The general mood of the feedback, without figures: overall ratings in words and the most frequent answer per
    /// choice question — background for the article, not statistics.
    /// Only positive ratings are passed on: the publication report never reports negative feedback.
    private static func moodBlock(_ s: Summary) -> String {
        var p = "\nGeneral impression from the participants' feedback (background only):\n"
        for r in s.ratings {
            let share = (r.average - Double(r.low)) / Double(max(1, r.high - r.low))
            guard share >= 0.6 else { continue }
            p += "- \(r.question): " + (share >= 0.8 ? "very positive" : "positive") + "\n"
        }
        for c in s.choices {
            guard let top = c.counts.max(by: { $0.count < $1.count }) else { continue }
            p += "- \(c.question): most often “\(top.option)”\n"
        }
        return p
    }

    /// External report: preparation for publications such as FRANKLY — an article about the tour, its programme and
    /// the participants' general impression. Only the quotes respondents agreed to publish, with their names.
    public static func reportPrompt(facts: Facts, summary: Summary?) -> (system: String, prompt: String) {
        let system = """
        You write articles for the Fulbright alumni association about its study tours, as preparation for publications \
        such as the association's magazine FRANKLY. Engaging but factual magazine style, in English. The article is about \
        the tour — the places, institutions, speakers and conversations — and what it meant to the participants; it is \
        not a feedback evaluation. \(namingRule) \(sourceRule)
        \(styleRule)
        \(speakerRule)
        Answer with JSON only.
        """
        var p = factsBlock(facts, ids: false)
        if let s = summary, s.responseCount > 0 {
            p += moodBlock(s)
            if !s.quotes.isEmpty {
                p += "\nQuotes participants agreed to publish with their name. Use only quotes that are positive or appreciative; " +
                     "never use a quote that criticises, complains or is negative, not even in part. " +
                     "Refer to a quote ONLY by its marker, e.g. {{Q3}}, " +
                     "placed where the quote should appear; never retype, translate or paraphrase a quote, and do not add a name — " +
                     "the attribution is inserted automatically:\n"
                for q in s.quotes { p += "\(q.id): \(q.text)\n" }
            }
        }
        p += """

        Write the article (600–900 words): a title, a short lead paragraph, then 3–6 sections with headings \
        (e.g. the programme and the visits day by day, highlights and encounters, what participants took away). \
        Weave the most telling quotes into the text using their markers, and pick up to 3 further quotes to highlight \
        separately (positive ones only, none already used in the text). \(quoteRule) Reflect the general impression in a sentence or two at most — no figures, \
        averages, counts or percentages, and leave out organisational matters such as fees, transport, schedule or \
        pacing. Never quote or report negative feedback, criticism or complaints from the survey; that belongs in the \
        internal report only.
        JSON: {"title": "...", "lead": "...", "sections": [{"heading": "...", "paragraphs": ["..."]}], "highlightQuotes": ["Q1"]}
        """
        return (system, p)
    }

    /// Internal report: the extended version of the publication article — the same account of the tour (programme,
    /// visits, encounters), followed by the internal evaluation from ALL form input with figures. Free-text answers
    /// are quoted anonymously ({{A…}}); only the publishable quotes ({{Q…}}) carry the respondent's name.
    public static func internalReportPrompt(facts: Facts, summary: Summary) -> (system: String, prompt: String) {
        let system = """
        You write the internal edition of the report on a Fulbright alumni association study tour, for the organizing \
        team and the board. It is the extended version of the published article: first the same engaging, factual \
        account of the tour — the places, institutions, speakers and conversations, so a reader who was not there knows \
        what was visited — then the internal evaluation: candid, analytical and constructive, with the figures; report \
        criticism and minority views as honestly as praise. In English. \(namingRule) \(sourceRule) \
        Never name a participant — not even one mentioned inside an answer.
        \(styleRule)
        \(speakerRule)
        Answer with JSON only.
        """
        var p = factsBlock(facts, ids: true) + figuresBlock(summary, attendees: facts.attendees)
        if !summary.quotes.isEmpty {
            p += "\nQuotes participants agreed to publish (their name is inserted automatically):\n"
            for q in summary.quotes { p += "\(q.id): \(q.text)\n" }
        }
        if !summary.answers.isEmpty {
            p += "\nAll free-text answers, anonymous, grouped by question:\n"
            var current = ""
            for a in summary.answers {
                if a.question != current { current = a.question; p += "\n“\(a.question)”\n" }
                p += "\(a.id): \(a.text)\n"
            }
        }
        p += """

        Write the internal report (1500–2500 words): a title and a short lead paragraph on the tour and the overall \
        verdict. Then an executive summary for the board: 4–6 short bullet points (one or two sentences each) with the \
        key facts and the main findings — overall satisfaction with the key figures, what worked best, the main \
        criticism, and the most important recommendations for the next tour. No quote markers in the executive \
        summary; it may cite sources. Then two parts, each as sections with headings:
        1. The tour, as in the published article: the programme and the visits day by day — every confirmed visit with \
        its institution, speakers and topics — highlights and encounters, and what participants took away. Use the \
        tour facts and the organizer's LinkedIn posts here.
        2. The evaluation: overall satisfaction with the figures, programme and visits (what resonated and why), \
        organisation (schedule, transportation, site visits, pacing), engagement (alumni, institutions, young \
        professionals), value for the participation fee, topics and ideas for the next tour, willingness to help \
        organise (figures only), and a final section of concrete recommendations for the next tour as short action items.
        Start each heading of part 2 with "Evaluation: ", e.g. "Evaluation: Organisation". \
        Quote answers directly by placing their marker, e.g. {{A12}} or {{Q2}}, where the quote should appear; never \
        retype, translate or paraphrase a quoted answer, and never add a name — the attribution is inserted automatically. \
        Use the figures wherever they support a point, and state how many participants answered (e.g. "7 of 38 \
        participants"); when the feedback is marked preliminary, say that the figures are based on the answers received \
        so far and may change. Pick up to 5 further markers to highlight separately, none already quoted in the text. \
        \(quoteRule) \
        An answer can also be cited as a source without quoting it, e.g. [[A4, A9]].
        \(citationRule)
        JSON: {"title": "...", "lead": "...", "executiveSummary": ["..."], "sections": [{"heading": "...", "paragraphs": ["..."]}], "highlightQuotes": ["A1"]}
        """
        return (system, p)
    }

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    static func quoteHTML(_ q: Quote) -> String {
        "“\(esc(q.text))”" + " — " + esc(q.attribution ?? "a participant")
    }

    /// Replaces {{Qn}} / {{An}} markers with the exact quote and its attribution; markers not in `quotes` are removed
    /// (so an anonymous answer can never reach the external report). [[…]] citations are dropped.
    public static func insertQuotes(_ text: String, quotes: [Quote]) -> String {
        var notes: [String] = []
        return paragraphHTML(text, quotes: quotes, sources: [:], notes: &notes)
    }

    /// The number of an endnote: a source cited again keeps its number.
    static func endnote(_ text: String, _ notes: inout [String]) -> Int {
        if let i = notes.firstIndex(of: text) { return i + 1 }
        notes.append(text); return notes.count
    }

    /// A paragraph as HTML: quotes inserted, [[…]] citations as numbered endnote references whose texts are
    /// collected in `notes` (same rules as the Google Doc, see `ReportDocument.resolve`).
    static func paragraphHTML(_ text: String, quotes: [Quote], sources: [String: String], notes: inout [String]) -> String {
        let r = ReportDocument.resolve(text, quotes: quotes, sources: sources)
        let u = Array(r.text.utf16)
        var out = "", last = 0
        for f in r.footnotes {
            out += esc(String(decoding: u[last..<f.offset], as: UTF16.self))
            out += "<sup>\(endnote(f.text, &notes))</sup>"
            last = f.offset
        }
        return out + esc(String(decoding: u[last...], as: UTF16.self))
    }

    public static let internalBanner = "INTERNAL — NOT FOR PUBLICATION. Contains all attendee feedback (anonymised); do not forward outside the organizing team."

    /// A report document: banner, title, lead, sections, highlighted quotes and the endnotes ("Sources", internal
    /// report only). No editors' section.
    private static func documentHTML(_ d: Draft, banner: String, color: String, quotes: [Quote], sources: [Source],
                                     highlightsHeading: String) -> String {
        let src = Dictionary(sources.map { ($0.id, $0.text) }, uniquingKeysWith: { a, _ in a })
        var notes: [String] = []
        var h = "<html><head><meta charset=\"utf-8\"></head><body>"
        if !banner.isEmpty { h += "<p style=\"color:\(color)\"><b>\(esc(banner))</b></p>" }
        h += "<h1>\(esc(d.title))</h1>"
        h += "<p><i>\(paragraphHTML(d.lead, quotes: quotes, sources: src, notes: &notes))</i></p>"
        let points = (d.executiveSummary ?? []).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !points.isEmpty {
            h += "<h2>\(esc(ReportDocument.executiveSummaryHeading))</h2><ul>"
            for p in points { h += "<li>\(paragraphHTML(p, quotes: quotes, sources: src, notes: &notes))</li>" }
            h += "</ul>"
        }
        for s in d.sections {
            h += "<h2>\(esc(s.heading))</h2>"
            for p in s.paragraphs { h += "<p>\(paragraphHTML(p, quotes: quotes, sources: src, notes: &notes))</p>" }
        }
        let highlights = d.highlights(quotes)
        if !highlights.isEmpty {
            h += "<h2>\(esc(highlightsHeading))</h2>"
            for q in highlights {
                h += "<blockquote><p><i>\(quoteHTML(q))</i>"
                if let t = src[q.id] { h += "<sup>\(endnote(t, &notes))</sup>" }
                h += "</p></blockquote>"
            }
        }
        if !notes.isEmpty {
            h += "<hr><p><b>Sources</b></p><ol>" + notes.map { "<li>\(esc($0))</li>" }.joined() + "</ol>"
        }
        // the last element: where the report comes from, like the "via …" line of the emails
        let repo = ReportDocument.repository
        h += "<p style=\"font-size:9pt\">\(esc(ReportDocument.appFooter.replacingOccurrences(of: repo, with: "")))<a href=\"\(repo)\">\(repo)</a></p>"
        return h + "</body></html>"
    }

    /// The external report as HTML (uploaded and converted to a Google Doc), marked as fit for publication.
    /// It only ever contains the publishable quotes.
    public static func reportHTML(_ d: Draft, summary: Summary?, facts: Facts) -> String {
        documentHTML(d, banner: "", color: "#1b5e20", quotes: summary?.quotes ?? [],
                     sources: [], highlightsHeading: "Voices from the participants")
    }

    /// The internal report as HTML, marked as internal. Answers are quoted anonymously; only publishable quotes are named.
    /// `withSources`: the sources as endnotes (the copy for checking); the internal report itself has none.
    public static func internalReportHTML(_ d: Draft, summary: Summary, facts: Facts, withSources: Bool = false) -> String {
        documentHTML(d, banner: internalBanner, color: "#b71c1c", quotes: summary.quotes + summary.answers,
                     sources: withSources ? sources(facts: facts, summary: summary, answers: true) : [], highlightsHeading: "Selected voices")
    }
}

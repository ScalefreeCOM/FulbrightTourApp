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
            guard q.id != consent?.id, q.kind == .text else { return false }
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
                    quotes.append(Quote(id: "Q\(quotes.count + 1)", text: text, attribution: attribution, question: pq.title))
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
                        quotes.append(Quote(id: "Q\(quotes.count + 1)", text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                                            attribution: attribution, question: q.title))
                    }
                }
            }
        }
        return Summary(responseCount: responses.count, roles: roles, ratings: ratings, choices: choices,
                       quotes: quotes, consented: consented, named: named)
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
        public init(tourName: String, city: String, start: Date, end: Date, attendees: Int?,
                    visits: [(organization: String, date: Date?, speakers: [String])], agenda: [(title: String, date: Date, location: String)]) {
            self.tourName = tourName; self.city = city; self.start = start; self.end = end; self.attendees = attendees
            self.visits = visits; self.agenda = agenda
        }
    }

    public struct Draft: Codable, Hashable, Sendable {
        public struct Section: Codable, Hashable, Sendable { public var heading: String; public var paragraphs: [String] }
        public var title: String
        public var lead: String
        public var sections: [Section]
        public var highlightQuotes: [String]?
    }

    private static func day(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "EEEE, d MMMM yyyy"; return f.string(from: d)
    }

    public static func reportPrompt(facts: Facts, summary: Summary?) -> (system: String, prompt: String) {
        let system = """
        You write articles for the Fulbright alumni association: reports on study tours for the members and for \
        publication, e.g. in the association's magazine FRANKLY. Engaging but factual magazine style, in English. \
        Use only the facts provided; never invent names, numbers, quotes or events. Answer with JSON only.
        """
        var p = "Study tour: \(facts.tourName)\n"
        if !facts.city.isEmpty { p += "City/region: \(facts.city)\n" }
        p += "Dates: \(day(facts.start)) – \(day(facts.end))\n"
        if let a = facts.attendees, a > 0 { p += "Number of participants: \(a)\n" }
        if !facts.visits.isEmpty {
            p += "\nConfirmed visits:\n"
            for v in facts.visits {
                p += "- \(v.organization)" + (v.date.map { " (\(day($0)))" } ?? "")
                p += v.speakers.isEmpty ? "\n" : " — speakers: \(v.speakers.joined(separator: "; "))\n"
            }
        }
        if !facts.agenda.isEmpty {
            p += "\nPublic agenda:\n"
            for a in facts.agenda { p += "- \(day(a.date)): \(a.title)" + (a.location.isEmpty ? "" : " (\(a.location))") + "\n" }
        }
        if let s = summary, s.responseCount > 0 {
            p += "\nAttendee feedback (\(s.responseCount) responses):\n"
            for r in s.ratings { p += "- \(r.question): average \(String(format: "%.1f", r.average)) on a scale of \(r.low)–\(r.high) (\(r.count) answers)\n" }
            for c in s.choices {
                p += "- \(c.question): " + c.counts.map { "\($0.option) \($0.count)" }.joined(separator: ", ") + " (of \(c.total))\n"
            }
            if !s.quotes.isEmpty {
                p += "\nQuotes from attendees who agreed to be quoted. Refer to a quote ONLY by its marker, e.g. {{Q3}}, " +
                     "placed where the quote should appear; never retype, translate or paraphrase a quote, and do not add a name — " +
                     "the attribution is inserted automatically:\n"
                for q in s.quotes { p += "\(q.id) (answer to “\(q.question)”): \(q.text)\n" }
            }
        }
        p += """

        Write the report (600–900 words): a title, a short lead paragraph, then 3–6 sections with headings \
        (e.g. the programme and visits, highlights, what participants took away). Weave 2–4 of the most telling quotes \
        into the text using their markers, and pick up to 3 further quotes to highlight separately. \
        Mention the feedback figures only where they add something.
        JSON: {"title": "...", "lead": "...", "sections": [{"heading": "...", "paragraphs": ["..."]}], "highlightQuotes": ["Q1"]}
        """
        return (system, p)
    }

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    static func quoteHTML(_ q: Quote) -> String {
        "“\(esc(q.text))”" + " — " + esc(q.attribution ?? "a participant")
    }

    /// Replaces {{Qn}} markers with the exact quote and its attribution; unknown markers are removed.
    public static func insertQuotes(_ text: String, quotes: [Quote]) -> String {
        let byId = Dictionary(uniqueKeysWithValues: quotes.map { ($0.id, $0) })
        var out = esc(text)
        let re = try! NSRegularExpression(pattern: #"\{\{\s*(Q\d+)\s*\}\}"#)
        for m in re.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed() {
            guard let r = Range(m.range, in: out), let idR = Range(m.range(at: 1), in: out) else { continue }
            out.replaceSubrange(r, with: byId[String(out[idR])].map(quoteHTML) ?? "")
        }
        return out.replacingOccurrences(of: "  ", with: " ")
    }

    /// The report as HTML (uploaded and converted to a Google Doc). An editors' appendix lists the feedback figures
    /// and every quotable answer, to be removed before publishing.
    public static func reportHTML(_ d: Draft, summary: Summary?, facts: Facts) -> String {
        let quotes = summary?.quotes ?? []
        var h = "<html><head><meta charset=\"utf-8\"></head><body>"
        h += "<h1>\(esc(d.title))</h1>"
        h += "<p><i>\(insertQuotes(d.lead, quotes: quotes))</i></p>"
        for s in d.sections {
            h += "<h2>\(esc(s.heading))</h2>"
            for p in s.paragraphs { h += "<p>\(insertQuotes(p, quotes: quotes))</p>" }
        }
        let highlights = (d.highlightQuotes ?? []).compactMap { id in quotes.first { $0.id == id } }
        if !highlights.isEmpty {
            h += "<h2>Voices from the participants</h2>"
            for q in highlights { h += "<blockquote><p><i>\(quoteHTML(q))</i></p></blockquote>" }
        }
        h += "<hr><h2>For the editors — remove before publishing</h2>"
        h += "<p>Draft written with AI from the agenda, the confirmed visits and the feedback form. Check names, titles and facts before publishing.</p>"
        if let s = summary {
            h += "<h3>Feedback in numbers</h3><ul><li>\(s.responseCount) responses; \(s.consented) agreed to be quoted (\(s.named) with their name)</li>"
            for r in s.ratings { h += "<li>\(esc(r.question)): \(String(format: "%.1f", r.average)) / \(r.high) (\(r.count) answers)</li>" }
            for c in s.choices { h += "<li>\(esc(c.question)): " + c.counts.map { "\(esc($0.option)) \($0.count)" }.joined(separator: ", ") + "</li>" }
            h += "</ul>"
            h += "<h3>All quotable answers</h3>"
            h += "<p>Only answers from respondents who agreed to be quoted\(s.roles.consent.map { " (question “\(esc($0.title))”)" } ?? ""). "
                + "A name is shown only where the respondent agreed to be named; otherwise quote anonymously.</p><ul>"
            for q in quotes { h += "<li><b>\(q.id)</b> — \(esc(q.question)): \(quoteHTML(q))</li>" }
            h += "</ul>"
        }
        return h + "</body></html>"
    }
}

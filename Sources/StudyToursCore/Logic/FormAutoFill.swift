import Foundation

/// Fills a tour's copy of the feedback form template from the tour: text placeholders ({{city}}, {{tour}} …)
/// everywhere, and lists — one grid row or one question per visit or session.
///
/// Placeholders in the template:
/// - `{{city}}`, `{{tour}}`, `{{year}}`, `{{dates}}`, `{{start}}`, `{{end}}` — replaced in the form title and
///   description, question titles and descriptions, answer options, grid rows and columns, section headers.
/// - `{{visits}}` / `{{sessions}}` in the title of a **grid** question — its rows become the confirmed host visits /
///   the public agenda sessions (other than visits). The marker is removed from the title.
/// - `{{visit}}` / `{{session}}` in the title of any other question — the question is repeated once per visit /
///   session, with the name in place of the marker.
/// - `{{agenda}}`, `{{visits}}` or `{{sessions}}` as an **answer option** of a multiple-choice, checkbox or dropdown
///   question — the option becomes one option per entry ("Wednesday: Example Ministry"); `{{agenda}}` = confirmed
///   visits and public sessions in order of time. Other options (e.g. "Other") stay.
///
/// Lists can be refreshed while the form has no responses: generated questions are found again by comparing with
/// the template, so it works from every Mac.
public enum FormAutoFill {

    public struct Values: Sendable {
        public var text: [String: String]
        public var visits: [String]
        public var sessions: [String]
        /// Visits and sessions together, in order of time.
        public var agenda: [String]
        public init(text: [String: String], visits: [String], sessions: [String], agenda: [String]? = nil) {
            self.text = text; self.visits = visits; self.sessions = sessions; self.agenda = agenda ?? (visits + sessions)
        }
    }

    public struct Plan {
        public var requests: [[String: Any]] = []
        /// What was filled, for the confirmation message ("Grid “Rate the visits”: 6 rows").
        public var filled: [String] = []
        /// List placeholders found, but there is nothing to fill in yet (e.g. no confirmed visits).
        public var waiting: [String] = []
        public var isEmpty: Bool { requests.isEmpty }
    }

    enum ListToken: String, CaseIterable {
        case visits, sessions, agenda, visit, session
        /// Plural markers fill grid rows and answer options; singular ones repeat a question.
        var isList: Bool { self == .visits || self == .sessions || self == .agenda }
        func entries(_ v: Values) -> [String] {
            switch self {
            case .visits, .visit: return v.visits
            case .sessions, .session: return v.sessions
            case .agenda: return v.agenda
            }
        }
        var noun: String {
            switch self {
            case .visits, .visit: return "visits"
            case .sessions, .session: return "sessions"
            case .agenda: return "visits and sessions"
            }
        }
    }

    /// How a list is put into an item.
    enum Mode { case grid, repeated, options }

    // MARK: Values from a tour

    /// Text and list values for a tour: confirmed visits ("Example Ministry – 15 September") and public sessions.
    public static func values(tourName: String, city: String, start: Date, end: Date,
                              visits: [(name: String, date: Date?)], sessions: [(title: String, date: Date)]) -> Values {
        let day = DateFormatter(); day.locale = Locale(identifier: "en_GB"); day.dateFormat = "d MMMM"
        let full = DateFormatter(); full.locale = Locale(identifier: "en_GB"); full.dateFormat = "d MMMM yyyy"
        let cal = Calendar(identifier: .gregorian)
        let sameMonth = cal.component(.month, from: start) == cal.component(.month, from: end)
            && cal.component(.year, from: start) == cal.component(.year, from: end)
        let dates = cal.isDate(start, inSameDayAs: end) ? full.string(from: start)
            : sameMonth ? "\(cal.component(.day, from: start))–\(full.string(from: end))"
            : "\(day.string(from: start)) – \(full.string(from: end))"
        let text = ["city": city, "tour": tourName, "year": String(cal.component(.year, from: start)),
                    "dates": dates, "start": full.string(from: start), "end": full.string(from: end)]
        // "Wednesday: European Parliament" — the style of the template's agenda options
        let weekday = DateFormatter(); weekday.locale = Locale(identifier: "en_GB"); weekday.dateFormat = "EEEE"
        func label(_ name: String, _ date: Date?) -> String { date.map { "\(weekday.string(from: $0)): \(name)" } ?? name }
        let all = (visits.map { (label($0.name, $0.date), $0.date ?? .distantFuture) }
                   + sessions.map { (label($0.title, $0.date), $0.date) }).sorted { $0.1 < $1.1 }.map(\.0)
        return Values(text: text, visits: visits.map { label($0.name, $0.date) }, sessions: sessions.map { label($0.title, $0.date) },
                      agenda: all)
    }

    // MARK: Planning the Forms API requests

    /// `form`: the tour's copy (forms.get). `template`: the template (forms.get) — used to find questions filled
    /// earlier, whose markers are gone.
    public static func plan(form: [String: Any], template: [String: Any]?, values: Values) -> Plan {
        var plan = Plan()
        let items = form["items"] as? [[String: Any]] ?? []

        // form title and description
        let info = form["info"] as? [String: Any] ?? [:]
        var infoUpdate: [String: Any] = [:], mask: [String] = []
        for key in ["title", "description"] {
            if let s = info[key] as? String, hasText(s, values) { infoUpdate[key] = fillText(s, values); mask.append(key) }
        }

        // groups of items to replace, found by marker or by comparing with the template
        struct Op { var first: Int; var last: Int; var token: ListToken; var mode: Mode; var base: [String: Any] }
        var ops: [Op] = []
        var i = 0
        let known = templateLists(template, values)
        while i < items.count {
            let item = items[i]
            if let (t, mode) = marker(in: item) {
                ops.append(Op(first: i, last: i, token: t, mode: mode, base: item)); i += 1; continue
            }
            if let k = known.first(where: { $0.matches(item) }) {
                var last = i
                if k.mode == .repeated {
                    while last + 1 < items.count, k.matches(items[last + 1]) { last += 1 }
                }
                ops.append(Op(first: i, last: last, token: k.token, mode: k.mode, base: k.item))
                i = last + 1; continue
            }
            i += 1
        }

        // bottom-up, so the indices of items above stay valid within one batch
        var requests: [[String: Any]] = []
        var covered = Set<Int>()
        for op in ops.sorted(by: { $0.first > $1.first }) {
            (op.first...op.last).forEach { covered.insert($0) }
            let entries = op.token.entries(values)
            let label = clean(stripToken(fillText(title(op.base), values), op.token))
            guard !entries.isEmpty else {
                plan.waiting.append("“\(label)” — no \(op.token.noun) yet")
                // still fill the text placeholders of a marked item
                if op.first == op.last, hasText(items[op.first], values) {
                    requests.append(update(fillItem(items[op.first], values), at: op.first))
                }
                continue
            }
            if op.mode == .options {
                var item = fillItem(items[op.first], values)
                item["title"] = clean(item["title"] as? String ?? "")
                let source = fillItem(op.base, values)   // template options (with the marker), filled
                if var qi = item["questionItem"] as? [String: Any], var q = qi["question"] as? [String: Any],
                   var choice = q["choiceQuestion"] as? [String: Any] {
                    let templateOptions = (((source["questionItem"] as? [String: Any])?["question"] as? [String: Any])?["choiceQuestion"]
                                           as? [String: Any])?["options"] as? [[String: Any]] ?? []
                    choice["options"] = templateOptions.flatMap { o -> [[String: Any]] in
                        guard let v = o["value"] as? String, normalize(v).trimmingCharacters(in: .whitespaces) == marker(op.token) else { return [o] }
                        return entries.map { ["value": $0] }
                    }
                    q["choiceQuestion"] = choice; qi["question"] = q; item["questionItem"] = qi
                }
                requests.append(update(item, at: op.first))
                plan.filled.append("Answers of “\(label)”: \(entries.count) \(op.token.noun)")
            } else if op.mode == .grid {
                var item = fillItem(items[op.first], values)
                item["title"] = clean(stripToken(item["title"] as? String ?? "", op.token))
                if var group = item["questionGroupItem"] as? [String: Any] {
                    let required = (group["questions"] as? [[String: Any]])?.first?["required"] as? Bool ?? false
                    group["questions"] = entries.map { ["required": required, "rowQuestion": ["title": $0]] as [String: Any] }
                    item["questionGroupItem"] = group
                }
                requests.append(update(item, at: op.first))
                plan.filled.append("Grid “\(label)”: \(entries.count) \(op.token.noun)")
            } else {
                for idx in stride(from: op.last, through: op.first, by: -1) {
                    requests.append(["deleteItem": ["location": ["index": idx]]])
                }
                let base = withoutIds(fillItem(op.base, values))
                for (k, e) in entries.enumerated() {
                    var item = base
                    item["title"] = replaceToken(item["title"] as? String ?? "", op.token, with: e)
                    if let d = item["description"] as? String { item["description"] = replaceToken(d, op.token, with: e) }
                    requests.append(["createItem": ["item": item, "location": ["index": op.first + k]]])
                }
                plan.filled.append("Question “\(label)”: \(entries.count)× (one per \(op.token.noun.dropLast()))")
            }
        }

        // remaining items with text placeholders only
        var textUpdates: [[String: Any]] = []
        for (idx, item) in items.enumerated() where !covered.contains(idx) && hasText(item, values) {
            textUpdates.append(update(fillItem(item, values), at: idx))
        }
        if !textUpdates.isEmpty { plan.filled.append("\(textUpdates.count) question\(textUpdates.count == 1 ? "" : "s") with tour details") }
        // text updates keep indices, list operations change them: text first
        plan.requests = (mask.isEmpty ? [] : [["updateFormInfo": ["info": infoUpdate, "updateMask": mask.joined(separator: ",")]]])
            + textUpdates + requests
        if !mask.isEmpty { plan.filled.insert("Form " + mask.joined(separator: " and "), at: 0) }
        return plan
    }

    /// A list item of the template, described so the filled copy can be recognized.
    struct KnownList {
        let token: ListToken
        let mode: Mode
        let item: [String: Any]
        let title: String          // grid / options: expected title after filling
        let regex: Regex<AnyRegexOutput>?   // repeated question: title with ".+" for the name

        func matches(_ other: [String: Any]) -> Bool {
            let t = other["title"] as? String ?? ""
            switch mode {
            case .grid: return FormAutoFill.isGrid(other) && clean(t) == title
            case .options: return FormAutoFill.isChoice(other) && clean(t) == title
            case .repeated:
                guard !FormAutoFill.isGrid(other), let regex else { return false }
                return (try? regex.wholeMatch(in: t)) != nil
            }
        }
    }

    static func templateLists(_ template: [String: Any]?, _ values: Values) -> [KnownList] {
        guard let template else { return [] }
        return (template["items"] as? [[String: Any]] ?? []).compactMap { item in
            guard let (t, mode) = marker(in: item) else { return nil }
            let filledTitle = fillText(item["title"] as? String ?? "", values)
            if mode != .repeated { return KnownList(token: t, mode: mode, item: item, title: clean(stripToken(filledTitle, t)), regex: nil) }
            let parts = filledTitle.components(separatedBy: marker(t))
            let pattern = parts.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: ".+")
            return KnownList(token: t, mode: mode, item: item, title: "", regex: try? Regex(pattern))
        }
    }

    // MARK: Item helpers

    static func marker(_ t: ListToken) -> String { "{{\(t.rawValue)}}" }

    static func isGrid(_ item: [String: Any]) -> Bool {
        ((item["questionGroupItem"] as? [String: Any])?["grid"]) != nil
    }

    static func title(_ item: [String: Any]) -> String { item["title"] as? String ?? "" }

    static func isChoice(_ item: [String: Any]) -> Bool {
        (((item["questionItem"] as? [String: Any])?["question"] as? [String: Any])?["choiceQuestion"]) != nil
    }

    /// The list marker of an item: grid titles take {{visits}}/{{sessions}}/{{agenda}}, answer options of choice
    /// questions the same, other question titles {{visit}}/{{session}}.
    static func marker(in item: [String: Any]) -> (ListToken, Mode)? {
        let text = normalize((item["title"] as? String ?? "") + " " + (item["description"] as? String ?? ""))
        let lists: [ListToken] = [.visits, .sessions, .agenda]
        if isGrid(item) { return lists.first { text.contains(marker($0)) }.map { ($0, .grid) } }
        guard let qi = item["questionItem"] as? [String: Any] else { return nil }
        if isChoice(item) {
            let options = (((qi["question"] as? [String: Any])?["choiceQuestion"] as? [String: Any])?["options"] as? [[String: Any]] ?? [])
                .compactMap { ($0["value"] as? String).map { normalize($0).trimmingCharacters(in: .whitespaces) } }
            if let t = lists.first(where: { options.contains(marker($0)) }) { return (t, .options) }
        }
        return [ListToken.visit, .session].first { text.contains(marker($0)) }.map { ($0, .repeated) }
    }

    static func stripToken(_ s: String, _ t: ListToken) -> String { normalize(s).replacingOccurrences(of: marker(t), with: "") }
    static func replaceToken(_ s: String, _ t: ListToken, with v: String) -> String {
        normalize(s).replacingOccurrences(of: marker(t), with: v)
    }

    /// "{{ City }}" → "{{city}}" so spacing and case in the template do not matter.
    static func normalize(_ s: String) -> String {
        guard s.contains("{{") else { return s }
        var out = s
        for m in s.matches(of: try! Regex(#"\{\{\s*([A-Za-z]+)\s*\}\}"#)).reversed() {
            if let name = m.output[1].substring { out.replaceSubrange(m.range, with: "{{\(name.lowercased())}}") }
        }
        return out
    }

    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ":–-")).union(.whitespaces))
    }

    static func fillText(_ s: String, _ v: Values) -> String {
        var out = normalize(s)
        for (k, val) in v.text { out = out.replacingOccurrences(of: "{{\(k)}}", with: val) }
        return out
    }

    static func hasText(_ s: String, _ v: Values) -> Bool {
        let n = normalize(s)
        return v.text.keys.contains { n.contains("{{\($0)}}") }
    }

    static func hasText(_ item: [String: Any], _ v: Values) -> Bool { hasText(strings(item).joined(separator: " "), v) }

    /// Every user-visible text of an item.
    static func strings(_ item: [String: Any]) -> [String] {
        var out: [String] = []
        func walk(_ any: Any) {
            if let d = any as? [String: Any] {
                for (k, v) in d where ["title", "description", "value", "lowLabel", "highLabel"].contains(k) { if let s = v as? String { out.append(s) } }
                for (k, v) in d where !["title", "description", "value", "lowLabel", "highLabel"].contains(k) { walk(v) }
            } else if let a = any as? [Any] { a.forEach(walk) }
        }
        walk(item)
        return out
    }

    /// Replaces the text placeholders in every user-visible text of an item.
    static func fillItem(_ item: [String: Any], _ v: Values) -> [String: Any] {
        func walk(_ any: Any) -> Any {
            if let d = any as? [String: Any] {
                var r: [String: Any] = [:]
                for (k, val) in d {
                    if ["title", "description", "value", "lowLabel", "highLabel"].contains(k), let s = val as? String { r[k] = fillText(s, v) }
                    else { r[k] = walk(val) }
                }
                return r
            }
            if let a = any as? [Any] { return a.map(walk) }
            return any
        }
        return walk(item) as? [String: Any] ?? item
    }

    /// A template item as new item: without item and question ids.
    static func withoutIds(_ item: [String: Any]) -> [String: Any] {
        func walk(_ any: Any) -> Any {
            if let d = any as? [String: Any] {
                var r: [String: Any] = [:]
                for (k, val) in d where k != "itemId" && k != "questionId" { r[k] = walk(val) }
                return r
            }
            if let a = any as? [Any] { return a.map(walk) }
            return any
        }
        return walk(item) as? [String: Any] ?? item
    }

    static func update(_ item: [String: Any], at index: Int) -> [String: Any] {
        ["updateItem": ["item": item, "location": ["index": index], "updateMask": "*"]]
    }
}

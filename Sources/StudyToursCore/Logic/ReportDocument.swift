import Foundation

/// Fills the report template (a Google Doc copied into the tour folder) with a report draft.
///
/// Placeholders in the template:
/// - `{{body}}` — the article: sections with headings, paragraphs and highlighted quotes, inserted with real
///   Docs styles (Heading 2, normal text, italic quotes). Without it the article is appended at the end.
/// - `{{title}}`, `{{lead}}`, `{{classification}}` — the report's title, lead paragraph and its marking
///   ("FOR PUBLICATION …" / "INTERNAL …"). Any of them missing → it is put at the top of the article instead.
/// - `{{city}}`, `{{dates}}`, `{{year}}`, `{{date}}` (today) — tour facts. The program's database name is never used.
public enum ReportDocument {

    public enum Style: Equatable, Sendable { case classification, title, lead, heading, paragraph, quote }

    public struct Block: Equatable, Sendable {
        public var style: Style
        public var text: String
        /// UTF-16 ranges within `text` to set in italics (inline quotes).
        public var italic: [Range<Int>] = []
    }

    public static let placeholders = ["body", "title", "lead", "classification", "city", "dates", "year", "date"]

    /// Resolves {{Qn}} / {{An}} markers into “quote” — attribution; unknown markers are dropped first, so the
    /// italic ranges (UTF-16) of the inserted quotes stay exact.
    static func resolve(_ text: String, quotes: [Feedback.Quote]) -> (text: String, italic: [Range<Int>]) {
        let byId = Dictionary(uniqueKeysWithValues: quotes.map { ($0.id, $0) })
        let re = try! NSRegularExpression(pattern: #"\{\{\s*([QA]\d+)\s*\}\}"#)
        // 1. drop unknown markers and tidy the gaps
        var clean = text
        for m in re.matches(in: clean, range: NSRange(location: 0, length: (clean as NSString).length)).reversed() {
            let id = (clean as NSString).substring(with: m.range(at: 1))
            if byId[id] == nil { clean = (clean as NSString).replacingCharacters(in: m.range, with: "") }
        }
        while clean.contains("  ") { clean = clean.replacingOccurrences(of: "  ", with: " ") }
        clean = clean.trimmingCharacters(in: .whitespaces)
        // 2. resolve the known markers
        let ns = clean as NSString
        var out = "", italic: [Range<Int>] = [], last = 0
        for m in re.matches(in: clean, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let q = byId[ns.substring(with: m.range(at: 1))]!
            let start = out.utf16.count
            out += "“\(q.text)”"
            italic.append(start..<out.utf16.count)
            out += " — \(q.attribution ?? "a participant")"
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return (out, italic)
    }

    /// The article as blocks. Title, lead and classification are included only when the template has no
    /// placeholder for them.
    public static func blocks(_ d: Feedback.Draft, quotes: [Feedback.Quote], highlightsHeading: String,
                              classification: String, templateText: String) -> [Block] {
        var b: [Block] = []
        if !templateText.contains("{{classification}}") { b.append(Block(style: .classification, text: classification)) }
        if !templateText.contains("{{title}}") { b.append(Block(style: .title, text: d.title)) }
        if !templateText.contains("{{lead}}") {
            let r = resolve(d.lead, quotes: quotes); b.append(Block(style: .lead, text: r.text, italic: r.italic))
        }
        for s in d.sections {
            b.append(Block(style: .heading, text: s.heading))
            for p in s.paragraphs {
                let r = resolve(p, quotes: quotes)
                if !r.text.isEmpty { b.append(Block(style: .paragraph, text: r.text, italic: r.italic)) }
            }
        }
        let highlights = (d.highlightQuotes ?? []).compactMap { id in quotes.first { $0.id == id } }
        if !highlights.isEmpty {
            b.append(Block(style: .heading, text: highlightsHeading))
            for q in highlights {
                let quoted = "“\(q.text)”"
                b.append(Block(style: .quote, text: quoted + " — " + (q.attribution ?? "a participant"), italic: [0..<quoted.utf16.count]))
            }
        }
        return b
    }

    /// Where the `{{body}}` placeholder is (Docs index and length), or nil.
    static func bodyPlaceholder(in document: [String: Any]) -> (index: Int, length: Int)? {
        for run in InvitationLetter.textRuns(document) {
            if let r = run.text.range(of: "{{body}}") {
                let offset = run.text.utf16.distance(from: run.text.utf16.startIndex, to: r.lowerBound.samePosition(in: run.text.utf16)!)
                return (run.start + offset, "{{body}}".utf16.count)
            }
        }
        return nil
    }

    /// Index just before the document body's final newline (to append at the end).
    static func endIndex(of document: [String: Any]) -> Int {
        let body = (document["body"] as? [String: Any])
            ?? (((document["tabs"] as? [[String: Any]])?.first?["documentTab"] as? [String: Any])?["body"] as? [String: Any])
        let last = (body?["content"] as? [[String: Any]])?.last?["endIndex"] as? Int ?? 2
        return max(1, last - 1)
    }

    /// One Docs batchUpdate: put the article where `{{body}}` is (or at the end), style it, then replace the
    /// simple placeholders. Index-based requests come first, before any text replacement shifts the indexes.
    public static func fillRequests(document: [String: Any], blocks: [Block], values: [String: String],
                                    classificationColor: (red: Double, green: Double, blue: Double)) -> [[String: Any]] {
        var r: [[String: Any]] = []
        var at: Int, prefix = ""
        if let p = bodyPlaceholder(in: document) {
            at = p.index
            r.append(["deleteContentRange": ["range": ["startIndex": p.index, "endIndex": p.index + p.length]]])
        } else {
            at = endIndex(of: document); prefix = "\n"
        }
        let text = prefix + blocks.map(\.text).joined(separator: "\n")
        if !blocks.isEmpty {
            r.append(["insertText": ["location": ["index": at], "text": text]])
            let all = ["startIndex": at, "endIndex": at + text.utf16.count]
            r.append(["updateTextStyle": ["range": all, "textStyle": ["bold": false, "italic": false], "fields": "bold,italic"]])
            var pos = at + prefix.utf16.count
            for b in blocks {
                let len = b.text.utf16.count
                let range = ["startIndex": pos, "endIndex": pos + max(len, 1)]
                var para: [String: Any] = ["namedStyleType": namedStyle(b.style)]
                var fields = "namedStyleType"
                if b.style == .quote {
                    para["indentStart"] = ["magnitude": 36, "unit": "PT"]; para["indentFirstLine"] = ["magnitude": 36, "unit": "PT"]
                    fields += ",indentStart,indentFirstLine"
                }
                r.append(["updateParagraphStyle": ["range": range, "paragraphStyle": para, "fields": fields]])
                if b.style == .classification, len > 0 {
                    let c = classificationColor
                    r.append(["updateTextStyle": ["range": ["startIndex": pos, "endIndex": pos + len], "textStyle": [
                        "bold": true, "foregroundColor": ["color": ["rgbColor": ["red": c.red, "green": c.green, "blue": c.blue]]]],
                        "fields": "bold,foregroundColor"]])
                }
                if b.style == .lead, len > 0 {
                    r.append(["updateTextStyle": ["range": ["startIndex": pos, "endIndex": pos + len], "textStyle": ["italic": true], "fields": "italic"]])
                }
                for i in b.italic where i.upperBound <= len {
                    r.append(["updateTextStyle": ["range": ["startIndex": pos + i.lowerBound, "endIndex": pos + i.upperBound],
                                                  "textStyle": ["italic": true], "fields": "italic"]])
                }
                pos += len + 1
            }
        }
        for (k, v) in values.sorted(by: { $0.key < $1.key }) {
            r.append(["replaceAllText": ["containsText": ["text": "{{\(k)}}", "matchCase": true], "replaceText": v]])
        }
        return r
    }

    private static func namedStyle(_ s: Style) -> String {
        switch s {
        case .title: return "TITLE"
        case .heading: return "HEADING_2"
        default: return "NORMAL_TEXT"
        }
    }

    /// Values for the simple placeholders.
    public static func values(_ d: Feedback.Draft, quotes: [Feedback.Quote], classification: String, facts: Feedback.Facts,
                              today: Date = Date()) -> [String: String] {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB")
        f.dateFormat = "d MMMM yyyy"
        let end = f.string(from: facts.end)
        f.dateFormat = Calendar.current.isDate(facts.start, equalTo: facts.end, toGranularity: .month) ? "d" : "d MMMM"
        let dates = facts.start == facts.end ? end : "\(f.string(from: facts.start)) – \(end)"
        f.dateFormat = "d MMMM yyyy"
        return ["title": d.title, "lead": resolve(d.lead, quotes: quotes).text, "classification": classification,
                "city": facts.city, "dates": dates, "year": String(Calendar.current.component(.year, from: facts.start)),
                "date": f.string(from: today)]
    }
}

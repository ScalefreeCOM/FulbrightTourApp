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

    /// Comment added to every report, like the "via …" line of the app's emails: where the draft comes from. A
    /// comment, so it never appears in the published text.
    public static let repository = "https://github.com/ScalefreeCOM/FulbrightTourApp"
    /// The report's last line, like the "via …" line of the emails.
    public static let appFooter = "Drafted via the Fulbright Study Tours app: \(repository)"

    public enum Style: Equatable, Sendable { case classification, title, lead, heading, paragraph, bullet, quote, endnote }

    /// A source reference at a UTF-16 offset within a block's text (becomes an endnote number).
    public struct Footnote: Equatable, Sendable {
        public var offset: Int
        public var text: String
    }

    public struct Block: Equatable, Sendable {
        public var style: Style
        public var text: String
        /// UTF-16 ranges within `text` to set in italics (inline quotes).
        public var italic: [Range<Int>] = []
        /// Source references (from the AI's [[id]] citations and for every quote); `blocks` turns them into
        /// endnote numbers.
        public var footnotes: [Footnote] = []
        /// UTF-16 ranges set in superscript (the endnote numbers).
        public var superscript: [Range<Int>] = []
    }

    /// A citation: `[[V2]]`, `[[L1, F3]]`, with the whitespace before it.
    static let citationRE = try! NSRegularExpression(pattern: #"\s*\[\[\s*([A-Za-z]+\d*(?:\s*[,;]\s*[A-Za-z]+\d*)*)\s*\]\]"#)
    static let quoteRE = try! NSRegularExpression(pattern: #"\{\{\s*([QA]\d+)\s*\}\}"#)

    /// The footnote text for a citation's ids ("V2, L1"), or nil if none of them is a known source.
    static func citationText(_ ids: String, sources: [String: String]) -> String? {
        var seen = Set<String>()
        let texts = ids.split(whereSeparator: { $0 == "," || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
            .filter { seen.insert($0).inserted }
            .compactMap { sources[$0] }
        return texts.isEmpty ? nil : texts.joined(separator: "; ")
    }

    public static let placeholders = ["body", "title", "lead", "classification", "city", "dates", "year", "date"]

    /// Resolves {{Qn}} / {{An}} markers into “quote” — attribution and [[id]] citations into footnotes; unknown
    /// markers and ids are dropped first, so the italic ranges and footnote offsets (UTF-16) stay exact. Each quote
    /// gets a footnote with its source (if `sources` has it).
    static func resolve(_ text: String, quotes: [Feedback.Quote], sources: [String: String] = [:])
        -> (text: String, italic: [Range<Int>], footnotes: [Footnote]) {
        let byId = Dictionary(quotes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // 1. drop unknown quote markers and tidy the gaps
        var clean = text
        for m in quoteRE.matches(in: clean, range: NSRange(location: 0, length: (clean as NSString).length)).reversed() {
            let id = (clean as NSString).substring(with: m.range(at: 1))
            if byId[id] == nil { clean = (clean as NSString).replacingCharacters(in: m.range, with: "") }
        }
        while clean.contains("  ") { clean = clean.replacingOccurrences(of: "  ", with: " ") }
        clean = clean.trimmingCharacters(in: .whitespaces)
        // 2. resolve quotes and citations in text order
        let ns = clean as NSString
        let full = NSRange(location: 0, length: ns.length)
        let matches = (quoteRE.matches(in: clean, range: full) + citationRE.matches(in: clean, range: full))
            .sorted { $0.range.location < $1.range.location }
        var out = "", italic: [Range<Int>] = [], notes: [Footnote] = [], last = 0
        for m in matches where m.range.location >= last {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let id = ns.substring(with: m.range(at: 1))
            if m.regularExpression === quoteRE, let q = byId[id] {
                let start = out.utf16.count
                out += "“\(q.text)”"
                italic.append(start..<out.utf16.count)
                out += " — \(q.attribution ?? "a participant")"
                if let t = sources[q.id] { notes.append(Footnote(offset: out.utf16.count, text: t)) }
            } else if let t = citationText(id, sources: sources) {
                notes.append(Footnote(offset: out.utf16.count, text: t))
            }
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        // a citation that ended the text leaves nothing behind; keep offsets inside the text
        let trimmed = out.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
        let len = trimmed.utf16.count
        return (trimmed, italic, notes.map { Footnote(offset: min($0.offset, len), text: $0.text) })
    }

    /// The article as blocks. Title, lead and classification are included only when the template has no
    /// placeholder for them.
    public static func blocks(_ d: Feedback.Draft, quotes: [Feedback.Quote], highlightsHeading: String,
                              classification: String, templateText: String, sources: [Feedback.Source] = [],
                              photosMarker: Bool = false) -> [Block] {
        let src = Dictionary(sources.map { ($0.id, $0.text) }, uniquingKeysWith: { a, _ in a })
        var b: [Block] = []
        if !templateText.contains("{{classification}}") { b.append(Block(style: .classification, text: classification)) }
        if !templateText.contains("{{title}}") { b.append(Block(style: .title, text: d.title)) }
        if !templateText.contains("{{lead}}") {
            let r = resolve(d.lead, quotes: quotes, sources: src)
            b.append(Block(style: .lead, text: r.text, italic: r.italic, footnotes: r.footnotes))
        }
        // executive summary (internal report): key points as a bulleted list right after the lead
        let points = (d.executiveSummary ?? []).map { resolve($0, quotes: quotes, sources: src) }.filter { !$0.text.isEmpty }
        if !points.isEmpty {
            b.append(Block(style: .heading, text: executiveSummaryHeading))
            for r in points { b.append(Block(style: .bullet, text: r.text, italic: r.italic, footnotes: r.footnotes)) }
        }
        for s in d.sections {
            b.append(Block(style: .heading, text: s.heading))
            for p in s.paragraphs {
                let r = resolve(p, quotes: quotes, sources: src)
                if !r.text.isEmpty { b.append(Block(style: .paragraph, text: r.text, italic: r.italic, footnotes: r.footnotes)) }
            }
        }
        let highlights = (d.highlightQuotes ?? []).compactMap { id in quotes.first { $0.id == id } }
        if !highlights.isEmpty {
            b.append(Block(style: .heading, text: highlightsHeading))
            for q in highlights {
                let quoted = "“\(q.text)”"
                let text = quoted + " — " + (q.attribution ?? "a participant")
                b.append(Block(style: .quote, text: text, italic: [0..<quoted.utf16.count],
                               footnotes: src[q.id].map { [Footnote(offset: text.utf16.count, text: $0)] } ?? []))
            }
        }
        // where the report photos go (replaced by them afterwards, see ReportPhotos)
        if photosMarker { b.append(Block(style: .paragraph, text: ReportPhotos.marker)) }
        return endnotes(b)
    }

    public static let executiveSummaryHeading = "Executive summary"

    /// Turns the references into endnotes: a superscript number where each source is cited (a source cited again
    /// keeps its number) and a "Sources" section with the numbered list at the end. Without references: unchanged.
    static func endnotes(_ blocks: [Block], heading: String = "Sources") -> [Block] {
        var notes: [String] = []
        var out = blocks.map { b -> Block in
            guard !b.footnotes.isEmpty else { return b }
            var b = b
            var shift = 0
            let u = Array(b.text.utf16)
            var text: [UInt16] = [], last = 0
            for f in b.footnotes.sorted(by: { $0.offset < $1.offset }) {
                text += u[last..<f.offset]
                let n = Feedback.endnote(f.text, &notes)
                let mark = Array(String(n).utf16)
                let at = f.offset + shift
                b.italic = b.italic.map { $0.lowerBound >= at ? ($0.lowerBound + mark.count)..<($0.upperBound + mark.count) : $0 }
                b.superscript.append(at..<(at + mark.count))
                text += mark; shift += mark.count; last = f.offset
            }
            text += u[last...]
            b.text = String(decoding: text, as: UTF16.self)
            b.footnotes = []
            return b
        }
        guard !notes.isEmpty else { return out }
        out.append(Block(style: .heading, text: heading))
        for (i, n) in notes.enumerated() { out.append(Block(style: .endnote, text: "\(i + 1). \(n)")) }
        return out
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
    /// `footer`: a small last paragraph at the very end of the document (after anything the template has below
    /// `{{body}}`); a link in it becomes clickable.
    public static func fillRequests(document: [String: Any], blocks: [Block], values: [String: String],
                                    classificationColor: (red: Double, green: Double, blue: Double),
                                    footer: String? = nil) -> [[String: Any]] {
        var r: [[String: Any]] = []
        // the footer first: it goes to the end, so the later (lower) indexes are not shifted by it
        if let footer, !footer.isEmpty {
            let end = endIndex(of: document), start = end + 1, len = footer.utf16.count
            let range: [String: Any] = ["startIndex": start, "endIndex": start + len]
            r.append(["insertText": ["location": ["index": end], "text": "\n" + footer]])
            r.append(["updateParagraphStyle": ["range": range, "paragraphStyle": ["namedStyleType": "NORMAL_TEXT", "alignment": "START"],
                                               "fields": "namedStyleType,alignment"]])
            r.append(["updateTextStyle": ["range": range, "textStyle": ["bold": false, "italic": false,
                                                                        "fontSize": ["magnitude": 9, "unit": "PT"]],
                                          "fields": "bold,italic,fontSize"]])
            if let m = try? NSRegularExpression(pattern: #"https?://\S+"#).firstMatch(in: footer, range: NSRange(footer.startIndex..., in: footer)) {
                r.append(["updateTextStyle": ["range": ["startIndex": start + m.range.location, "endIndex": start + m.range.location + m.range.length],
                                              "textStyle": ["link": ["url": (footer as NSString).substring(with: m.range)]], "fields": "link"]])
            }
        }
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
                if b.style == .endnote {   // references left-aligned (long links break badly in justified text)
                    para["alignment"] = "START"; fields += ",alignment"
                }
                r.append(["updateParagraphStyle": ["range": range, "paragraphStyle": para, "fields": fields]])
                if b.style == .bullet {
                    r.append(["createParagraphBullets": ["range": range, "bulletPreset": "BULLET_DISC_CIRCLE_SQUARE"]])
                }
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
            // endnote numbers in superscript, endnotes themselves smaller
            pos = at + prefix.utf16.count
            for b in blocks {
                for s in b.superscript {
                    r.append(["updateTextStyle": ["range": ["startIndex": pos + s.lowerBound, "endIndex": pos + s.upperBound],
                                                  "textStyle": ["baselineOffset": "SUPERSCRIPT"], "fields": "baselineOffset"]])
                }
                if b.style == .endnote, !b.text.isEmpty {
                    r.append(["updateTextStyle": ["range": ["startIndex": pos, "endIndex": pos + b.text.utf16.count],
                                                  "textStyle": ["fontSize": ["magnitude": 9, "unit": "PT"]], "fields": "fontSize"]])
                }
                pos += b.text.utf16.count + 1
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
        // placeholder text carries no endnotes: citations in the lead are dropped there
        return ["title": d.title, "lead": resolve(d.lead, quotes: quotes).text, "classification": classification,
                "city": facts.city, "dates": dates, "year": String(Calendar.current.component(.year, from: facts.start)),
                "date": f.string(from: today)]
    }
}

import Foundation

/// Fills the agenda presentation (a copy of the Google Slides template) from the tour's public agenda entries.
///
/// Placeholders in the template:
/// - anywhere: `{{tour}}`, `{{city}}`, `{{dates}}`, `{{shortdates}}` ("9/30 – 10/2 2026"), `{{start}}`, `{{end}}`,
///   `{{year}}`, `{{daycount}}` ("three"); in capitals (`{{CITY}}` …) for the value in capitals; `{{day1}}` … `{{day7}}` for the tour's days
///   ("WEDNESDAY • 9/30 2026", empty after the last day)
/// - a one-page agenda (flyer), any number of days: the text box with the line `{{agenda.time}} {{agenda.title}}` gets
///   every tour day as a header — formatted like `{{agenda.day}}` (a small box of its own, removed afterwards) — and
///   below it one line per public entry, each part in the formatting of its placeholder (e.g. time blue, title bold)
/// - the *entry slide* — the first slide containing `{{title}}` — is duplicated once per public agenda entry
///   (in date order) and filled with `{{title}}`, `{{date}}`, `{{time}}`, `{{address}}`, `{{speakers}}`, `{{details}}`.
///   The original entry slide is removed afterwards.
public enum AgendaSlides {
    public struct Entry: Equatable, Sendable {
        public var title, date, time, address, speakers, details: String
    }

    /// Placeholder that marks the slide to repeat for every agenda entry.
    public static let entryMarker = "{{title}}"

    static func dayFormatter(_ format: String, _ tz: TimeZone) -> DateFormatter {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.timeZone = tz; f.dateFormat = format; return f
    }

    /// Public agenda entries in date order, formatted for the slides. Speakers come from "Speakers: a; b" in the details.
    public static func entries(_ items: [AgendaItem], timeZone tz: TimeZone = .current) -> [Entry] {
        let day = dayFormatter("EEEE, d MMMM yyyy", tz), hm = dayFormatter("HH:mm", tz)
        return items.filter(\.publicItem).sorted { $0.start < $1.start }.map { i in
            var speakers = "", details = i.details.trimmingCharacters(in: .whitespacesAndNewlines)
            if details.hasPrefix("Speakers:") {
                let lines = details.split(separator: "\n", maxSplits: 1).map(String.init)
                speakers = lines[0].dropFirst("Speakers:".count).split(separator: ";")
                    .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
                details = lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            }
            return Entry(title: i.title, date: day.string(from: i.start),
                         time: "\(hm.string(from: i.start)) – \(hm.string(from: i.end))",
                         address: i.location, speakers: speakers, details: details)
        }
    }

    /// Tour-wide placeholders.
    public static func globals(_ tour: Tour, timeZone tz: TimeZone = .current) -> [String: String] {
        let cal = Calendar(identifier: .gregorian)
        let sameYear = cal.component(.year, from: tour.startDate) == cal.component(.year, from: tour.endDate)
        let sameMonth = sameYear && cal.component(.month, from: tour.startDate) == cal.component(.month, from: tour.endDate)
        let from = dayFormatter(sameMonth ? "d" : sameYear ? "d MMMM" : "d MMMM yyyy", tz).string(from: tour.startDate)
        let to = dayFormatter("d MMMM yyyy", tz).string(from: tour.endDate)
        let md = dayFormatter("M/d", tz), y = dayFormatter("yyyy", tz)
        let short = sameYear ? "\(md.string(from: tour.startDate)) – \(md.string(from: tour.endDate)) \(y.string(from: tour.endDate))"
            : "\(md.string(from: tour.startDate)) \(y.string(from: tour.startDate)) – \(md.string(from: tour.endDate)) \(y.string(from: tour.endDate))"
        let full = dayFormatter("d MMMM yyyy", tz)
        var g = ["{{tour}}": tour.name, "{{city}}": tour.city, "{{dates}}": "\(from) – \(to)", "{{shortdates}}": short,
                 "{{start}}": full.string(from: tour.startDate), "{{end}}": full.string(from: tour.endDate),
                 "{{year}}": y.string(from: tour.startDate)]
        // tour days: "WEDNESDAY • 9/30 2026"
        let days = dayCount(tour, tz)
        let header = dayFormatter("EEEE", tz)
        for n in 1...maxDays {
            let d = Calendar(identifier: .gregorian).date(byAdding: .day, value: n - 1, to: tour.startDate) ?? tour.startDate
            g["{{day\(n)}}"] = n <= days ? "\(header.string(from: d).uppercased()) • \(md.string(from: d)) \(y.string(from: d))" : ""
        }
        let words = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
        g["{{daycount}}"] = days <= words.count ? words[days - 1] : String(days)
        // capitals: {{CITY}} → "BRUSSELS"
        for (k, v) in g where !k.hasPrefix("{{day") { g[k.uppercased()] = v.uppercased() }
        return g
    }

    /// `{{day1}}` … `{{day7}}` are filled.
    public static let maxDays = 7

    static func dayCount(_ tour: Tour, _ tz: TimeZone) -> Int {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
        let n = cal.dateComponents([.day], from: cal.startOfDay(for: tour.startDate), to: cal.startOfDay(for: tour.endDate)).day ?? 0
        return max(1, n + 1)
    }

    /// Public entries per tour day (1 = first day): "08:30 – 09:15" and the title.
    public static func entriesByDay(_ tour: Tour, timeZone tz: TimeZone = .current) -> [Int: [(time: String, title: String)]] {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
        let hm = dayFormatter("HH:mm", tz)
        var out: [Int: [(time: String, title: String)]] = [:]
        for i in tour.agenda.filter(\.publicItem).sorted(by: { $0.start < $1.start }) {
            let n = (cal.dateComponents([.day], from: cal.startOfDay(for: tour.startDate), to: cal.startOfDay(for: i.start)).day ?? -1) + 1
            guard n >= 1 else { continue }
            out[n, default: []].append(("\(hm.string(from: i.start)) – \(hm.string(from: i.end))", i.title))
        }
        return out
    }

    // MARK: One-page agenda (any number of days)

    public static let dayMarker = "{{agenda.day}}"
    public static let timeMarker = "{{agenda.time}}"
    public static let lineMarker = "{{agenda.title}}"

    /// The agenda text box (line `{{agenda.time}} {{agenda.title}}`) and the box whose formatting the day headers take
    /// (`{{agenda.day}}`; may be the same box).
    struct AgendaBox {
        var objectId: String
        var timeStyle: [String: Any]
        var titleStyle: [String: Any]
        var lineParagraph: [String: Any]
        var separator: String
        var dayBoxId: String?
        var dayStyle: [String: Any]
        var dayParagraph: [String: Any]
        /// The agenda box moved up to where the day-header box was (it is removed, the first day header takes its place).
        var transform: [String: Any]? = nil
    }

    static func shapes(_ presentation: [String: Any]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        func walk(_ elements: [[String: Any]]) {
            for e in elements {
                if e["shape"] != nil { out.append(e) }
                if let g = (e["elementGroup"] as? [String: Any])?["children"] as? [[String: Any]] { walk(g) }
            }
        }
        for slide in presentation["slides"] as? [[String: Any]] ?? [] { walk(slide["pageElements"] as? [[String: Any]] ?? []) }
        return out
    }

    static func textElements(_ shape: [String: Any]) -> [[String: Any]] {
        (((shape["shape"] as? [String: Any])?["text"] as? [String: Any])?["textElements"] as? [[String: Any]]) ?? []
    }

    static func text(_ elements: [[String: Any]]) -> String {
        elements.compactMap { ($0["textRun"] as? [String: Any])?["content"] as? String }.joined()
    }

    /// Style of the text run containing `marker`, and the paragraph style of its paragraph.
    static func styles(_ elements: [[String: Any]], _ marker: String) -> (run: [String: Any], paragraph: [String: Any]) {
        var paragraph: [String: Any] = [:]
        for e in elements {
            if let p = e["paragraphMarker"] as? [String: Any] { paragraph = p["style"] as? [String: Any] ?? [:] }
            if let r = e["textRun"] as? [String: Any], (r["content"] as? String ?? "").contains(marker) {
                return (r["style"] as? [String: Any] ?? [:], paragraph)
            }
        }
        return ([:], [:])
    }

    static func agendaBox(in presentation: [String: Any]) -> AgendaBox? {
        let all = shapes(presentation)
        guard let line = all.first(where: { text(textElements($0)).contains(timeMarker) && text(textElements($0)).contains(lineMarker) }),
              let id = line["objectId"] as? String else { return nil }
        let els = textElements(line), t = text(els)
        let between = t.range(of: timeMarker).flatMap { a in t.range(of: lineMarker, range: a.upperBound..<t.endIndex).map { String(t[a.upperBound..<$0.lowerBound]) } } ?? " "
        let time = styles(els, timeMarker), title = styles(els, lineMarker)
        let dayShape = all.first { text(textElements($0)).contains(dayMarker) }
        let day: (run: [String: Any], paragraph: [String: Any]) = dayShape.map { styles(textElements($0), dayMarker) } ?? (title.run, title.paragraph)
        var box = AgendaBox(objectId: id, timeStyle: time.run, titleStyle: title.run, lineParagraph: title.paragraph, separator: between,
                            dayBoxId: (dayShape?["objectId"] as? String).flatMap { $0 == id ? nil : $0 },
                            dayStyle: day.run, dayParagraph: day.paragraph)
        if box.dayBoxId != nil, var t = line["transform"] as? [String: Any],
           let dayY = ((dayShape?["transform"] as? [String: Any])?["translateY"] as? NSNumber)?.doubleValue,
           let y = (t["translateY"] as? NSNumber)?.doubleValue, dayY < y,
           (dayShape?["transform"] as? [String: Any])?["unit"] as? String == t["unit"] as? String {
            t["translateY"] = dayY
            box.transform = t
        }
        return box
    }

    /// Writes every tour day ("WEDNESDAY • 9/30 2026") and its public entries into the agenda box, each part in the
    /// formatting of its placeholder; the separate day-header box is removed.
    static func agendaRequests(_ box: AgendaBox, days: [(header: String, lines: [(time: String, title: String)])]) -> [[String: Any]] {
        var r: [[String: Any]] = [["deleteText": ["objectId": box.objectId, "textRange": ["type": "ALL"]]]]
        if let d = box.dayBoxId { r.append(["deleteObject": ["objectId": d]]) }
        if let t = box.transform {
            r.append(["updatePageElementTransform": ["objectId": box.objectId, "applyMode": "ABSOLUTE", "transform": t]])
        }
        var paragraphs: [(text: String, parts: [(Int, Int, [String: Any])], paragraph: [String: Any])] = []
        for d in days {
            paragraphs.append((d.header, [(0, d.header.utf16.count, box.dayStyle)], box.dayParagraph))
            for l in d.lines {
                let t = l.time.utf16.count, sep = box.separator.utf16.count   // Slides counts UTF-16 code units
                paragraphs.append(("\(l.time)\(box.separator)\(l.title)",
                                   [(0, t, box.timeStyle), (t + sep, l.title.utf16.count, box.titleStyle)], box.lineParagraph))
            }
        }
        guard !paragraphs.isEmpty else { return r }
        r.append(["insertText": ["objectId": box.objectId, "insertionIndex": 0, "text": paragraphs.map(\.text).joined(separator: "\n")]])
        var index = 0
        for p in paragraphs {
            let length = p.text.utf16.count
            let ps = p.paragraph.filter { ["alignment", "lineSpacing", "spaceAbove", "spaceBelow", "indentStart", "indentFirstLine", "indentEnd"].contains($0.key) }
            if !ps.isEmpty, length > 0 {
                r.append(["updateParagraphStyle": ["objectId": box.objectId,
                                                   "textRange": ["type": "FIXED_RANGE", "startIndex": index, "endIndex": index + length],
                                                   "style": ps, "fields": ps.keys.sorted().joined(separator: ",")]])
            }
            for (start, len, style) in p.parts {
                let st = style.filter { $0.key != "link" }
                guard len > 0, !st.isEmpty else { continue }
                r.append(["updateTextStyle": ["objectId": box.objectId,
                                              "textRange": ["type": "FIXED_RANGE", "startIndex": index + start, "endIndex": index + start + len],
                                              "style": st, "fields": st.keys.sorted().joined(separator: ",")]])
            }
            index += length + 1
        }
        return r
    }

    /// The tour's days with their public entries.
    public static func days(_ tour: Tour, timeZone tz: TimeZone = .current) -> [(header: String, lines: [(time: String, title: String)])] {
        let g = globals(tour, timeZone: tz), byDay = entriesByDay(tour, timeZone: tz)
        return (1...dayCount(tour, tz)).map { n in (g["{{day\(n)}}"] ?? "", byDay[n] ?? []) }
    }

    /// All requests for a copied agenda template: the entry-slide layout or the day boxes, then the tour-wide placeholders.
    /// nil if the template has neither (then only the tour-wide placeholders apply).
    public static func fillRequests(presentation: [String: Any], tour: Tour, timeZone tz: TimeZone = .current) -> (requests: [[String: Any]], layout: String) {
        let g = globals(tour, timeZone: tz)
        func replaceGlobals() -> [[String: Any]] {
            g.sorted { $0.key < $1.key }.map { ["replaceAllText": ["containsText": ["text": $0.key, "matchCase": true], "replaceText": $0.value]] }
        }
        if let slide = entrySlideId(in: presentation) {
            return (requests(entrySlideId: slide, entries: entries(tour.agenda, timeZone: tz), globals: g), "entry slide")
        }
        if let box = agendaBox(in: presentation) {
            return (agendaRequests(box, days: days(tour, timeZone: tz)) + replaceGlobals(), "agenda box")
        }
        return (replaceGlobals(), "")
    }

    /// Object id of the entry slide: the first slide whose text contains `{{title}}`.
    public static func entrySlideId(in presentation: [String: Any]) -> String? {
        for slide in presentation["slides"] as? [[String: Any]] ?? [] {
            if let data = try? JSONSerialization.data(withJSONObject: slide),
               let text = String(data: data, encoding: .utf8), text.contains(entryMarker) {
                return slide["objectId"] as? String
            }
        }
        return nil
    }

    /// One batchUpdate: duplicate the entry slide per entry (in reverse, so they end up in date order right after it),
    /// fill each copy, delete the original entry slide, then replace the tour-wide placeholders everywhere.
    public static func requests(entrySlideId tpl: String, entries: [Entry], globals: [String: String]) -> [[String: Any]] {
        var r: [[String: Any]] = []
        let ids = entries.indices.map { "agenda_entry_\($0)" }
        for n in entries.indices.reversed() {
            r.append(["duplicateObject": ["objectId": tpl, "objectIds": [tpl: ids[n]]]])
        }
        func replace(_ key: String, _ value: String, pages: [String]? = nil) -> [String: Any] {
            var req: [String: Any] = ["containsText": ["text": key, "matchCase": true], "replaceText": value]
            if let pages { req["pageObjectIds"] = pages }
            return ["replaceAllText": req]
        }
        for (n, e) in entries.enumerated() {
            for (k, v) in [("{{title}}", e.title), ("{{date}}", e.date), ("{{time}}", e.time), ("{{address}}", e.address),
                           ("{{speakers}}", e.speakers), ("{{details}}", e.details)] {
                r.append(replace(k, v, pages: [ids[n]]))
            }
        }
        r.append(["deleteObject": ["objectId": tpl]])
        for (k, v) in globals.sorted(by: { $0.key < $1.key }) { r.append(replace(k, v)) }
        return r
    }
}

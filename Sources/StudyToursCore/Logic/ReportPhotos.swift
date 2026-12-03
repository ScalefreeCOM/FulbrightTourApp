import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Photos for the reports: the AI looks at reduced previews of the WhatsApp group's photos (Drive folder
/// "<program> – WhatsApp photos") and picks 3–5; the originals, at full resolution, are inserted into the report.
public enum ReportPhotos {
    public static let heading = "Impressions from the tour"
    public static let marker = "{{photos}}"
    public static let maxCandidates = 24

    public struct Candidate: Equatable, Sendable {
        public var fileId: String
        public var name: String
        public var date: Date?
        public init(fileId: String, name: String, date: Date?) { self.fileId = fileId; self.name = name; self.date = date }
    }

    public struct Choice: Equatable, Sendable {
        public var photo: Candidate
        public var caption: String
    }

    static let nameDate: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH.mm.ss"; return f
    }()

    /// Date from a synced photo's file name ("2026-09-30 10.15.03 Jane Doe [ABC].jpg").
    public static func date(fromName name: String) -> Date? {
        guard name.count >= 19 else { return nil }
        return nameDate.date(from: String(name.prefix(19)))
    }

    /// Images in the folder; those taken from the day before the tour to two days after it (all, if none), spread
    /// evenly over time, at most `max`.
    public static func candidates(files: [JSONValue], start: Date, end: Date, max: Int = maxCandidates) -> [Candidate] {
        let all = files.compactMap { f -> Candidate? in
            guard let id = f["id"]?.string, let name = f["name"]?.string,
                  (f["mimeType"]?.string ?? "").hasPrefix("image/") else { return nil }
            return Candidate(fileId: id, name: name, date: date(fromName: name))
        }.sorted { ($0.date ?? .distantPast, $0.name) < ($1.date ?? .distantPast, $1.name) }
        let cal = Calendar.current
        let from = cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: start)) ?? start
        let to = cal.date(byAdding: .day, value: 3, to: cal.startOfDay(for: end)) ?? end
        let during = all.filter { $0.date.map { $0 >= from && $0 < to } ?? false }
        let pool = during.isEmpty ? all : during
        guard pool.count > max, max > 0 else { return pool }
        return (0..<max).map { pool[$0 * pool.count / max] }
    }

    /// Prompt for choosing; the images are sent as P1, P2 … with their date and time only (no sender names).
    public static func prompt(candidates: [Candidate], facts: Feedback.Facts, publication: Bool) -> (system: String, prompt: String, labels: [String]) {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "EEE d MMM yyyy, HH:mm"
        let labels = candidates.enumerated().map { i, c in "P\(i + 1)" + (c.date.map { " — taken \(f.string(from: $0))" } ?? "") }
        let agenda = facts.agenda.map { "- \(f.string(from: $0.date)): \($0.title)" + ($0.location.isEmpty ? "" : ", \($0.location)") }
        let system = """
        You choose photos for the report of a Fulbright study tour to \(facts.city). Pick 3 to 5 photos (all of them \
        if there are fewer than 3) that together show the tour best: the visits and venues, the group at work, the city. \
        Prefer sharp, well-lit, varied photos from different days. Never pick screenshots, photos of documents or \
        screens, blurry or dark photos, near-duplicates, or private or embarrassing moments.\(publication ? " This report will be published: prefer group and venue photos over close-ups of a single identifiable person." : "")
        For each photo write a short caption (max. 15 words) in English. Say only what the photo shows; you may name the \
        visit or place when the photo's time matches an agenda entry below. Never name people and never invent details.
        Answer as JSON: {"photos": [{"id": "P3", "caption": "…"}]} in the order they should appear.
        """
        let prompt = """
        Tour agenda (confirmed entries):
        \(agenda.isEmpty ? "(none)" : agenda.joined(separator: "\n"))

        The photos are above, each labelled with its id and the time it was taken.
        """
        return (system, prompt, labels)
    }

    struct Answer: Decodable { struct P: Decodable { var id: String; var caption: String? }; var photos: [P] }

    /// The AI's choice: known ids, no duplicates, at most 5.
    public static func choices(fromJSON text: String, candidates: [Candidate]) -> [Choice] {
        guard let a = Assistant.decode(Answer.self, from: text) else { return [] }
        var seen = Set<Int>(), out: [Choice] = []
        for p in a.photos {
            let digits = p.id.uppercased().replacingOccurrences(of: "P", with: "").trimmingCharacters(in: .whitespaces)
            guard let n = Int(digits), n >= 1, n <= candidates.count, seen.insert(n).inserted else { continue }
            let caption = (p.caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
            out.append(Choice(photo: candidates[n - 1], caption: String(caption.prefix(200))))
            if out.count == 5 { break }
        }
        return out
    }

    /// A reduced JPEG (longest side `maxPixels`) — only for the AI to look at.
    public static func preview(_ data: Data, maxPixels: Int = 768) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixels] as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    // MARK: Google Docs

    /// Removes the `{{photos}}` paragraph (no photos to add).
    public static func removeMarkerRequests(document: [String: Any]) -> [[String: Any]] {
        guard let m = InvitationLetter.textRuns(document).first(where: { $0.text.contains(marker) }),
              let range = m.text.range(of: marker) else { return [] }
        let at = m.start + m.text.utf16.distance(from: m.text.utf16.startIndex, to: range.lowerBound.samePosition(in: m.text.utf16)!)
        // the marker paragraph with its line break (it is never the document's last paragraph: endnotes or the
        // template's own text follow; if it is, only the text goes)
        let withBreak = m.text == marker + "\n" && at + marker.utf16.count + 1 < ReportDocument.endIndex(of: document) + 1
        return [["deleteContentRange": ["range": ["startIndex": at, "endIndex": at + marker.utf16.count + (withBreak ? 1 : 0)]]]]
    }

    /// Requests that put a "Impressions from the tour" section with the photos (centered, with italic captions)
    /// where the `{{photos}}` marker is, else before the "Sources" heading, else at the end of the document.
    /// `photos`: a URI Google can fetch the image from, and its caption. Indexes are UTF-16, images go in last.
    public static func insertRequests(document: [String: Any], photos: [(uri: String, caption: String)],
                                      heading: String = heading, width: Double = 420) -> [[String: Any]] {
        guard !photos.isEmpty else { return [] }
        var r: [[String: Any]] = []
        let runs = InvitationLetter.textRuns(document)
        var at: Int, lead = "", trail = ""
        if let m = runs.first(where: { $0.text.contains(marker) }),
           let range = m.text.range(of: marker) {
            at = m.start + m.text.utf16.distance(from: m.text.utf16.startIndex, to: range.lowerBound.samePosition(in: m.text.utf16)!)
            r.append(["deleteContentRange": ["range": ["startIndex": at, "endIndex": at + marker.utf16.count]]])
        } else if let s = runs.first(where: { $0.text == "Sources\n" }) {
            at = s.start; trail = "\n"
        } else {
            at = ReportDocument.endIndex(of: document); lead = "\n"
        }
        // paragraphs: heading, then per photo an empty line (the image goes there) and the caption
        var lines = [heading]
        for p in photos { lines.append(""); lines.append(p.caption) }
        let text = lead + lines.joined(separator: "\n") + trail
        r.append(["insertText": ["location": ["index": at], "text": text]])
        var starts: [Int] = [], pos = at + lead.utf16.count
        for l in lines { starts.append(pos); pos += l.utf16.count + 1 }
        let end = at + text.utf16.count
        r.append(["updateParagraphStyle": ["range": ["startIndex": at, "endIndex": end],
                                           "paragraphStyle": ["namedStyleType": "NORMAL_TEXT", "alignment": "CENTER"],
                                           "fields": "namedStyleType,alignment"]])
        r.append(["updateTextStyle": ["range": ["startIndex": at, "endIndex": end], "textStyle": ["bold": false, "italic": false],
                                      "fields": "bold,italic"]])
        r.append(["updateParagraphStyle": ["range": ["startIndex": starts[0], "endIndex": starts[0] + heading.utf16.count + 1],
                                           "paragraphStyle": ["namedStyleType": "HEADING_2", "alignment": "START"],
                                           "fields": "namedStyleType,alignment"]])
        for (k, p) in photos.enumerated() where !p.caption.isEmpty {
            let s = starts[2 + 2 * k]
            r.append(["updateTextStyle": ["range": ["startIndex": s, "endIndex": s + p.caption.utf16.count],
                                          "textStyle": ["italic": true, "fontSize": ["magnitude": 9, "unit": "PT"]],
                                          "fields": "italic,fontSize"]])
        }
        // images last, from the bottom up, so the earlier indexes stay valid
        for (k, p) in photos.enumerated().reversed() {
            r.append(["insertInlineImage": ["location": ["index": starts[1 + 2 * k]], "uri": p.uri,
                                            "objectSize": ["width": ["magnitude": width, "unit": "PT"]]]])
        }
        return r
    }
}

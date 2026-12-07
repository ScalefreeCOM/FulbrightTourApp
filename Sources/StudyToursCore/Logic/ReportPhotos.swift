import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Photos for the reports: the AI looks at reduced previews of the WhatsApp group's photos (Drive folder
/// "<program> – WhatsApp photos") and of the pictures in the organizer's LinkedIn posts about the tour (saved to
/// "<program> – LinkedIn photos") and picks 3–5; the originals, at full resolution, are inserted into the report.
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

    // MARK: LinkedIn pictures

    public static func linkedInFolderName(program: String) -> String { "\(program) – LinkedIn photos" }

    /// "2026-09-30 18.20.00 LinkedIn [1a2b3c4d5e6f].jpg": the post's date (so the photo sorts in with the others) and a
    /// tag from the picture's address without its signature, so a picture is saved once.
    public static func linkedInPhotoName(date: Date, url: String) -> String {
        "\(nameDate.string(from: date)) LinkedIn [\(tag(url))].jpg"
    }

    static func tag(_ url: String) -> String {
        let stable = url.split(separator: "?", maxSplits: 1).first.map(String.init) ?? url
        var h: UInt64 = 0xcbf2_9ce4_8422_2325   // FNV-1a
        for b in stable.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return String(String(h, radix: 16).suffix(12))
    }

    /// Pictures of the tour's posts not yet in the folder (matched by tag), oldest post first.
    public static func linkedInPlan(posts: [LinkedInPost], existingNames: [String]) -> [(url: String, name: String)] {
        let have = Set(existingNames.filter(isLinkedIn).compactMap(tag(fromName:)))
        var out: [(url: String, name: String)] = [], seen = Set<String>()
        for p in posts.sorted(by: { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }) {
            guard let d = p.date else { continue }
            for u in p.mediaUrls where !have.contains(tag(u)) && seen.insert(tag(u)).inserted {
                out.append((u, linkedInPhotoName(date: d, url: u)))
            }
        }
        return out
    }

    static func isLinkedIn(_ name: String) -> Bool { name.range(of: #" LinkedIn \[[0-9a-f]+\]"#, options: .regularExpression) != nil }

    /// MIME type and file extension of a picture ImageIO can read; nil for anything else (a web page, a video).
    public static func imageType(_ data: Data) -> (mime: String, ext: String)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 0,
              let uti = CGImageSourceGetType(src) as String?, let t = UTType(uti), t.conforms(to: .image) else { return nil }
        return (t.preferredMIMEType ?? "image/jpeg", t.preferredFilenameExtension ?? "jpg")
    }

    // MARK: Choosing

    /// Images in the folders, at most `max`. `preferred` (the pictures of the organizer's LinkedIn posts about the
    /// tour, already chosen to be shared) all go first; WhatsApp photos fill the remaining places — those taken from
    /// the day before the tour to two days after it (all, if none), spread evenly over time.
    public static func candidates(files: [JSONValue], preferred: [JSONValue] = [], start: Date, end: Date,
                                  max: Int = maxCandidates) -> [Candidate] {
        let first = Array(images(preferred).prefix(max))
        let rest = spread(files, start: start, end: end, max: max - first.count)
        return first + rest
    }

    static func images(_ files: [JSONValue]) -> [Candidate] {
        files.compactMap { f -> Candidate? in
            guard let id = f["id"]?.string, let name = f["name"]?.string,
                  (f["mimeType"]?.string ?? "").hasPrefix("image/") else { return nil }
            return Candidate(fileId: id, name: name, date: date(fromName: name))
        }.sorted { ($0.date ?? .distantPast, $0.name) < ($1.date ?? .distantPast, $1.name) }
    }

    static func spread(_ files: [JSONValue], start: Date, end: Date, max: Int) -> [Candidate] {
        let all = images(files)
        let cal = Calendar.current
        let from = cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: start)) ?? start
        let to = cal.date(byAdding: .day, value: 3, to: cal.startOfDay(for: end)) ?? end
        let during = all.filter { $0.date.map { $0 >= from && $0 < to } ?? false }
        let pool = during.isEmpty ? all : during
        guard max > 0 else { return [] }
        guard pool.count > max else { return pool }
        return (0..<max).map { pool[$0 * pool.count / max] }
    }

    /// Prompt for choosing; the images are sent as P1, P2 … with their date and time only (no sender names). A
    /// picture from a LinkedIn post comes with that post's text, for its caption.
    public static func prompt(candidates: [Candidate], facts: Feedback.Facts, publication: Bool) -> (system: String, prompt: String, labels: [String]) {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "EEE d MMM yyyy, HH:mm"
        var postOf: [String: LinkedInPost] = [:]
        for p in facts.posts { for u in p.mediaUrls { postOf[tag(u)] = postOf[tag(u)] ?? p } }
        let labels = candidates.enumerated().map { i, c -> String in
            let id = "P\(i + 1)"
            guard isLinkedIn(c.name) else { return id + (c.date.map { " — taken \(f.string(from: $0))" } ?? "") }
            var l = id + " — LinkedIn picture, posted \(c.date.map { f.string(from: $0) } ?? "")"
            if let t = tag(fromName: c.name), let post = postOf[t], !post.text.isEmpty {
                l += "\nThe post's text: \"\(post.text.prefix(1_200))\""
            }
            return l
        }
        let agenda = facts.agenda.map { "- \(f.string(from: $0.date)): \($0.title)" + ($0.location.isEmpty ? "" : ", \($0.location)") }
        let system = """
        You choose photos for the report of a Fulbright study tour to \(facts.city). Pick 3 to 5 photos (all of them \
        if there are fewer than 3) that together show the tour best: the visits and venues, the group at work, the city.
        Pictures labelled "LinkedIn picture" come from the organizer's own LinkedIn posts about the tour and were already \
        chosen for publication: pick them first (unless one is unsuitable by the rules below) and fill up with the \
        other photos only if fewer than 3 are suitable or to add a visit they don't cover. \
        Prefer sharp, well-lit, varied photos from different days. Never pick screenshots, photos of documents or \
        screens, blurry or dark photos, near-duplicates, or private or embarrassing moments.\(publication ? " This report will be published: prefer group and venue photos over close-ups of a single identifiable person." : "")
        For each photo write a short caption (max. 20 words) in English. For a LinkedIn picture, base the caption on the \
        post's text and on what the picture shows — the visit, place, topic or occasion the post describes. For the \
        other photos, say only what the photo shows; you may name the visit or place when the photo's time matches an \
        agenda entry or visit below. Name the speakers or panelists shown, with their role, when the post's text names \
        them (e.g. "Panel with Jane Doe, MEP (Renew), and John Doe, Example University") or when the photo's time matches \
        a visit whose speakers are listed below and the photo clearly shows that session; never write "a speaker" or \
        "four panelists" when the names are known. Without names, describe the session (e.g. "Panel on AI governance at \
        the Example Representation"). Plain and factual: no filler such as "poses for a photo" or "participates in a \
        discussion" — a group photo is simply "The group outside the European Commission". Never name participants and \
        never invent details.
        Answer as JSON: {"photos": [{"id": "P3", "caption": "…"}]} in the order they should appear.
        """
        let visits = facts.visits.map { v in
            "- " + (v.date.map { f.string(from: $0) + ": " } ?? "") + v.organization
                + (v.speakers.isEmpty ? "" : " — speakers: " + v.speakers.joined(separator: "; "))
        }
        let prompt = """
        Tour agenda (confirmed entries):
        \(agenda.isEmpty ? "(none)" : agenda.joined(separator: "\n"))

        Confirmed visits and their speakers ("Name, Title"):
        \(visits.isEmpty ? "(none)" : visits.joined(separator: "\n"))

        The photos are above, each labelled with its id and the time it was taken or posted.
        """
        return (system, prompt, labels)
    }

    static func tag(fromName n: String) -> String? {
        guard let r = n.range(of: #"\[[0-9a-f]+\]"#, options: .regularExpression) else { return nil }
        return String(n[r].dropFirst().dropLast())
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

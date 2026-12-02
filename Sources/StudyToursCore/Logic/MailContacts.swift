import Foundation

/// "Contacts from emails" (wrap-up): finds the people the team exchanged mails with about a tour and checks
/// which of them are missing in the database, or exist but are not yet linked to any host visit.
/// Pure logic — the app fetches the mail headers and the database records, this decides what to show.
public enum MailContacts {

    /// A host visit (Opportunity) as far as matching is concerned.
    public struct Visit: Identifiable, Hashable, Sendable {
        public var id: String
        public var name: String
        public var organization: String
        public var accountId: String?
        public var declined: Bool
        /// Mail domains of the organization: its website and the addresses of its contacts.
        public var domains: Set<String>
        /// Contacts already on the visit (contact roles and the attendee-list recipient).
        public var contactIds: Set<String>

        public init(id: String, name: String, organization: String, accountId: String?, declined: Bool = false,
                    domains: Set<String> = [], contactIds: Set<String> = []) {
            self.id = id; self.name = name; self.organization = organization; self.accountId = accountId
            self.declined = declined; self.domains = domains; self.contactIds = contactIds
        }

        public var label: String { organization.isEmpty ? name : organization }
        public var hasContacts: Bool { !contactIds.isEmpty }
    }

    /// One address seen in the tour's mails.
    public struct Sighting: Hashable, Sendable {
        public var address: String
        public var displayName: String
        public var mails: Int
        public var lastDate: Date
        public var lastSubject: String
        /// The newest mail this person sent (its signature tells name, organization and job title).
        public var sentMessageId: String?
        var sentDate = Date.distantPast
    }

    /// A row in the review list; names, organization and the chosen visit are edited by the user.
    public struct Candidate: Identifiable, Hashable, Sendable {
        public var id: String { address }
        public var address: String
        public var displayName: String
        public var mails: Int
        public var lastDate: Date
        public var lastSubject: String
        /// The Contact in the database (only for "existing contacts not on any host visit").
        public var existing: SFRecordRef?
        public var firstName: String = ""
        public var lastName: String = ""
        public var title: String = ""
        public var organization: String = ""
        /// Host visit to relate the contact to; nil = add the contact only.
        public var visitId: String?
        /// Why `visitId` was suggested ("same organization", "mail domain"); empty when chosen by hand or none.
        public var reason: String = ""
        /// Included in "Add selected".
        public var selected: Bool = false
        /// The newest mail this person sent (read for the signature).
        public var sentMessageId: String?
        /// Host visit whose organization matches (a hint for converting the lead in Salesforce).
        public var hostVisit: String = ""
        /// Set by the AI: the address belongs to a function or office, not a person (info@, reception@).
        public var isFunctionAddress = false

        public init(address: String, displayName: String, mails: Int, lastDate: Date, lastSubject: String) {
            self.address = address; self.displayName = displayName; self.mails = mails
            self.lastDate = lastDate; self.lastSubject = lastSubject
        }

        public var domain: String { MailContacts.domain(of: address) }
        /// Last name and company present, a person's work address — ticked for "Add selected".
        public var isReadyAsLead: Bool {
            !lastName.trimmingCharacters(in: .whitespaces).isEmpty && !organization.trimmingCharacters(in: .whitespaces).isEmpty
                && !isPrivateAddress && !isFunctionAddress
        }
        public var isPrivateAddress: Bool { EmailRules.freemailDomains.contains(domain) }
    }

    public struct Result: Sendable {
        public var query: String
        public var scannedMails: Int
        /// Addresses not in the database at all (no Contact, member or user).
        public var newPeople: [Candidate]
        /// Contacts in the database that are not on any of the tour's host visits.
        public var unlinked: [Candidate]
        public var visits: [Visit]
        public init(query: String, scannedMails: Int, newPeople: [Candidate], unlinked: [Candidate], visits: [Visit]) {
            self.query = query; self.scannedMails = scannedMails; self.newPeople = newPeople; self.unlinked = unlinked; self.visits = visits
        }
        public var visitsWithoutContacts: [Visit] { visits.filter { !$0.hasContacts && !$0.declined } }
    }

    // MARK: Gmail query

    /// Mails about the tour: to/from the host organizations' domains, or naming the city or the program —
    /// from ten months before the tour until three months after it.
    public static func query(tour: Tour, visits: [Visit], calendar: Calendar = .current) -> String {
        let df = DateFormatter()
        df.calendar = Calendar(identifier: .gregorian); df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyy/MM/dd"
        let after = calendar.date(byAdding: .month, value: -10, to: tour.startDate) ?? tour.startDate
        let before = calendar.date(byAdding: .month, value: 3, to: tour.endDate) ?? tour.endDate
        var terms: [String] = []
        // one bare term per domain (matches sender, recipients and copy) — every extra term adds to Gmail's
        // per-minute search cost; a sub-domain is covered by its parent
        terms += searchDomains(visits.flatMap(\.domains))
        for phrase in [tour.city, tour.campaignName.isEmpty ? tour.name : tour.campaignName] {
            let p = phrase.replacingOccurrences(of: "\"", with: "").trimmingCharacters(in: .whitespaces)
            if !p.isEmpty, !terms.contains("\"\(p)\"") { terms.append("\"\(p)\"") }
        }
        let any = terms.isEmpty ? "" : " {\(terms.joined(separator: " "))}"
        return "after:\(df.string(from: after)) before:\(df.string(from: before))\(any) -in:chats"
    }

    /// Domains for the search: no private mail services, no sub-domain whose parent is in the list, sorted.
    static func searchDomains(_ domains: [String]) -> [String] {
        let all = Set(domains.map { $0.lowercased() }.filter { !$0.isEmpty && !EmailRules.freemailDomains.contains($0) })
        return all.filter { d in !all.contains { d.hasSuffix("." + $0) } }.sorted()
    }

    // MARK: Collecting addresses

    /// Mail services, calendars and tools — never people to add.
    static let serviceDomains: Set<String> = [
        "google.com", "calendar.google.com", "docs.google.com", "salesforce.com", "pandadoc.com", "pandadoc.net",
        "docusign.net", "zoom.us", "mailchimp.com", "mcsv.net", "sendgrid.net", "amazonses.com",
    ]

    /// Every From/To/Cc address of the mails, counted, without the excluded addresses and domains,
    /// automated senders and mail services. Sorted by number of mails, then newest.
    public static func collect(_ messages: [MailMessage], excludeAddresses: Set<String>, excludeDomains: Set<String>) -> [Sighting] {
        var seen: [String: Sighting] = [:]
        let skipAddresses = Set(excludeAddresses.map { $0.lowercased() })
        let skipDomains = Set(excludeDomains.map { $0.lowercased() })
        for m in messages {
            let sender = EmailRules.address(from: m.from)
            var parts: [(String, String)] = []
            for header in [m.from, m.to, m.cc] where !header.isEmpty {
                for piece in split(header) {
                    let a = EmailRules.address(from: piece)
                    guard EmailRules.isValid(a) else { continue }
                    let n = EmailRules.displayName(from: piece)
                    parts.append((a, n == a ? "" : n))
                }
            }
            for (a, name) in parts {
                let d = domain(of: a)
                if skipAddresses.contains(a) || Assistant.isAutomated(a) { continue }
                if skipDomains.contains(where: { d == $0 || d.hasSuffix("." + $0) }) { continue }
                if serviceDomains.contains(where: { d == $0 || d.hasSuffix("." + $0) }) { continue }
                var s = seen[a] ?? Sighting(address: a, displayName: name, mails: 0, lastDate: m.date, lastSubject: m.subject)
                s.mails += 1
                if s.displayName.isEmpty || (s.displayName.contains("@") && !name.isEmpty) { s.displayName = name }
                if m.date >= s.lastDate { s.lastDate = m.date; s.lastSubject = m.subject }
                if a == sender, s.sentMessageId == nil || m.date >= s.sentDate {
                    s.sentMessageId = m.id; s.sentDate = m.date
                }
                seen[a] = s
            }
        }
        return seen.values.sorted { ($0.mails, $0.lastDate) > ($1.mails, $1.lastDate) }
    }

    /// Splits a To/Cc header at commas outside quotes.
    static func split(_ header: String) -> [String] {
        var parts: [String] = [], current = "", quoted = false
        for ch in header {
            if ch == "\"" { quoted.toggle() }
            if ch == ",", !quoted { parts.append(current); current = "" } else { current.append(ch) }
        }
        parts.append(current)
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // MARK: Classifying

    /// Splits the sightings into people missing in the database and Contacts not on any host visit, and
    /// suggests the host visit for each. `people`: database records per address (Contacts, members, users).
    /// `skipLeadIds`: leads that must not be related to a host visit — program participants (campaign members)
    /// and converted leads.
    public static func classify(_ sightings: [Sighting], people: [String: [SFRecordRef]], visits: [Visit],
                                ignored: Set<String> = [], skipLeadIds: Set<String> = [],
                                query: String = "", scannedMails: Int = 0) -> Result {
        let linked = Set(visits.flatMap(\.contactIds))
        let ignored = Set(ignored.map { $0.lowercased() })
        var new: [Candidate] = [], unlinked: [Candidate] = []
        for s in sightings where !ignored.contains(s.address) {
            let records = people[s.address] ?? []
            var c = Candidate(address: s.address, displayName: s.displayName, mails: s.mails,
                              lastDate: s.lastDate, lastSubject: s.lastSubject)
            if records.isEmpty {
                let n = splitName(displayName: s.displayName, address: s.address)
                c.firstName = n.first; c.lastName = n.last
                c.sentMessageId = s.sentMessageId
                if let (v, _) = suggestVisit(address: s.address, accountId: nil, visits: visits) {
                    c.hostVisit = v.label; c.organization = v.organization
                } else {
                    c.organization = organizationGuess(domain: c.domain)
                }
                c.selected = c.isReadyAsLead
                new.append(c)
            } else if records.contains(where: { $0.kind == .user }) {
                continue   // a colleague with a database login
            } else if let contact = records.first(where: { $0.kind == .contact }) {
                guard !records.filter({ $0.kind == .contact }).contains(where: { linked.contains($0.id) }) else { continue }
                c.existing = contact
                c.organization = contact.accountName ?? ""
                if let (v, reason) = suggestVisit(address: s.address, accountId: contact.accountId, visits: visits) {
                    c.visitId = v.id; c.reason = reason; c.selected = true
                }
                unlinked.append(c)
            } else if let lead = records.first(where: { $0.kind == .lead && !skipLeadIds.contains($0.id) }),
                      !records.contains(where: { $0.kind == .lead && skipLeadIds.contains($0.id) }) {
                // a lead that is no participant (e.g. added from these mails): converted to a contact when related
                c.existing = lead
                c.organization = lead.accountName ?? ""
                if let (v, reason) = suggestVisit(address: s.address, accountId: nil, visits: visits) {
                    c.visitId = v.id; c.reason = reason; c.selected = true
                }
                unlinked.append(c)
            }
            // participants (leads on a program) belong to the program, not to a host visit
        }
        // suggested matches first, then by number of mails
        func order(_ a: Candidate, _ b: Candidate) -> Bool {
            let am = a.visitId != nil || !a.hostVisit.isEmpty, bm = b.visitId != nil || !b.hostVisit.isEmpty
            if am != bm { return am }
            if a.isPrivateAddress != b.isPrivateAddress { return !a.isPrivateAddress }
            return (a.mails, a.lastDate) > (b.mails, b.lastDate)
        }
        return Result(query: query, scannedMails: scannedMails, newPeople: new.sorted(by: order),
                      unlinked: unlinked.sorted(by: order), visits: visits)
    }

    /// The host visit a person most likely belongs to: the Contact's organization, else the mail domain
    /// (exact domain before sub-domain; only when exactly one visit matches). Declined visits only if nothing else fits.
    public static func suggestVisit(address: String, accountId: String?, visits: [Visit]) -> (Visit, String)? {
        func unique(_ vs: [Visit]) -> Visit? {
            let open = vs.filter { !$0.declined }
            if open.count == 1 { return open[0] }
            if open.isEmpty, vs.count == 1 { return vs[0] }
            return nil
        }
        if let acc = accountId, !acc.isEmpty, let v = unique(visits.filter { $0.accountId == acc }) {
            return (v, "same organization")
        }
        let d = domain(of: address)
        guard !d.isEmpty, !EmailRules.freemailDomains.contains(d) else { return nil }
        if let v = unique(visits.filter { $0.domains.contains(d) }) { return (v, "mail domain") }
        if let v = unique(visits.filter { $0.domains.contains { d.hasSuffix("." + $0) || $0.hasSuffix("." + d) } }) {
            return (v, "mail domain")
        }
        return nil
    }

    // MARK: AI: names, organization and job title from the signature

    public struct Extracted: Codable, Sendable {
        public var email: String
        public var firstName: String?
        public var lastName: String?
        public var company: String?
        public var jobTitle: String?
        public var isPerson: Bool?
    }
    struct ExtractedList: Codable { var people: [Extracted] }

    /// The end of a mail without the quoted thread — where the signature is (at most `limit` characters).
    public static func signatureExcerpt(_ body: String, limit: Int = 900) -> String {
        let own = MailBody.stripQuoted(body).trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = own.split(separator: "\n", omittingEmptySubsequences: false).suffix(30).joined(separator: "\n")
        return String(lines.suffix(limit))
    }

    /// One request for many people: display name, address, the host organization the domain matches, and the
    /// signature of their latest mail (`excerpts` by address; redacted by the caller if configured).
    public static func extractionPrompt(_ candidates: [Candidate], excerpts: [String: String], tour: Tour) -> (system: String, prompt: String) {
        let system = """
        You extract contact details for a CRM from email headers and signatures. The emails are about the Fulbright \
        study tour "\(tour.campaignName.isEmpty ? tour.name : tour.campaignName)" to \(tour.city.isEmpty ? "a European city" : tour.city): \
        the organizers correspond with institutions, embassies, restaurants and their officials or staff.
        For every person return firstName, lastName (family name only, properly capitalized, no titles such as Dr. or \
        Ambassador), company (the full official name of their organization as written in the signature; else derived \
        from the mail domain; empty if a private address), jobTitle (as in the signature, in its language; empty if \
        unknown) and isPerson (false for function or office addresses such as info@, reception, protocol office, \
        newsletters). Use only the given information; leave a field empty rather than guess a name.
        Reply as JSON: {"people": [{"email", "firstName", "lastName", "company", "jobTitle", "isPerson"}]} with one entry per input, same email.
        """
        let items = candidates.map { c -> String in
            var s = "email: \(c.address)\ndisplay name: \(c.displayName.isEmpty ? "(none)" : c.displayName)"
            if !c.hostVisit.isEmpty { s += "\nmail domain matches host organization: \(c.organization)" }
            if let e = excerpts[c.address], !e.isEmpty { s += "\nend of their latest mail:\n\(e)" }
            return s
        }
        return (system, items.joined(separator: "\n\n---\n\n"))
    }

    /// Applies the model's answer; fields the model left empty keep what was parsed from the header.
    public static func apply(_ answer: String, to candidates: inout [Candidate]) -> Int {
        guard let list = Assistant.decode(ExtractedList.self, from: answer) else { return 0 }
        var n = 0
        for e in list.people {
            guard let i = candidates.firstIndex(where: { $0.address == e.email.lowercased() }) else { continue }
            func clean(_ v: String?) -> String? {
                let t = (v ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            var c = candidates[i]
            if let v = clean(e.firstName) { c.firstName = Names.normalize(v) }
            if let v = clean(e.lastName) { c.lastName = Names.normalize(v) }
            if let v = clean(e.company), !c.isPrivateAddress || c.organization.isEmpty { c.organization = v }
            if let v = clean(e.jobTitle) { c.title = v }
            c.isFunctionAddress = e.isPerson == false
            c.selected = c.isReadyAsLead
            candidates[i] = c
            n += 1
        }
        return n
    }

    /// The Lead for a person from the mails; converted to Contact (and related to the host visit) in Salesforce.
    /// `allowed`: the Lead fields the org lets this user create (e.g. no Description in some orgs); nil = all.
    public static func leadFields(_ c: Candidate, tourName: String, leadSource: (field: String, value: String)?,
                                  allowed: Set<String>? = nil) -> [String: Any] {
        let last = c.lastName.trimmingCharacters(in: .whitespaces)
        let company = c.organization.trimmingCharacters(in: .whitespaces)
        var f: [String: Any] = [
            "FirstName": String(c.firstName.trimmingCharacters(in: .whitespaces).prefix(40)),
            "LastName": String((last.isEmpty ? c.address : last).prefix(80)),
            "Email": c.address,
            "Company": String((company.isEmpty ? "[not provided]" : company).prefix(255)),
        ]
        let title = c.title.trimmingCharacters(in: .whitespaces)
        if !title.isEmpty { f["Title"] = String(title.prefix(128)) }
        if !c.isPrivateAddress { f["Website"] = c.domain }
        // the org needs a greeting on the Contact; on the lead it is carried over when the lead is converted
        f[SFMap["member.greeting"]] = String(Assistant.defaultGreeting(suggested: nil,
                                                                       firstName: c.firstName.trimmingCharacters(in: .whitespaces)).prefix(100))
        var note = "Found in the emails of \(tourName) (\(c.mails) mail\(c.mails == 1 ? "" : "s"), latest: \(c.lastSubject))."
        if !c.hostVisit.isEmpty { note += " Host visit: \(c.hostVisit) — convert to a contact of this organization and add as contact role." }
        f["Description"] = String(note.prefix(32000))
        if let ls = leadSource, !ls.field.isEmpty { f[ls.field] = ls.value }
        if let allowed { f = f.filter { allowed.contains($0.key) } }
        return f
    }

    // MARK: Helpers

    public static func domain(of address: String) -> String {
        address.lowercased().split(separator: "@").last.map(String.init) ?? ""
    }

    /// "https://www.curia.europa.eu/jcms" → "curia.europa.eu".
    public static func domain(fromWebsite site: String) -> String? {
        var s = site.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let r = s.range(of: "://") { s = String(s[r.upperBound...]) }
        s = String(s.split(separator: "/").first ?? "")
        s = String(s.split(separator: ":").first ?? "")
        if s.hasPrefix("www.") { s = String(s.dropFirst(4)) }
        return s.contains(".") ? s : nil
    }

    /// Mail domains for an organization's website: the host, plus its parent when that is still specific
    /// ("visiting.europarl.europa.eu" → also "europarl.europa.eu"; "ec.europa.eu" stays alone).
    public static func domains(fromWebsite site: String) -> Set<String> {
        guard let d = domain(fromWebsite: site) else { return [] }
        let labels = d.split(separator: ".")
        return labels.count >= 4 ? [d, labels.dropFirst().joined(separator: ".")] : [d]
    }

    /// First and last name from the display name ("Jane Doe", "Doe, Jane", "DOE Jane") or else the address ("jane.doe@").
    public static func splitName(displayName: String, address: String) -> (first: String, last: String) {
        var n = displayName.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        if let paren = n.firstIndex(of: "(") { n = n[..<paren].trimmingCharacters(in: .whitespaces) }
        if n.isEmpty || n.contains("@") {
            let local = address.split(separator: "@").first.map(String.init) ?? ""
            let bits = local.split(whereSeparator: { ".-_".contains($0) }).map(String.init).filter { $0.count > 1 && !$0.contains(where: \.isNumber) }
            guard bits.count >= 2 else { return ("", "") }   // "info@", "jdoe@" — let the user type the name
            return (Names.normalize(bits.dropLast().joined(separator: " ")), Names.normalize(bits.last!))
        }
        if n.contains(",") {
            let p = n.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return (Names.normalize(p.count > 1 ? p[1] : ""), Names.normalize(p[0]))
        }
        let words = n.split(separator: " ").map(String.init)
        guard words.count > 1 else { return ("", Names.normalize(n)) }
        // "DOE Jane": the surname written in capitals comes first (common in EU institutions)
        if words[0].count > 1, words[0] == words[0].uppercased(), words[0].contains(where: \.isLetter),
           words.dropFirst().contains(where: { $0 != $0.uppercased() }) {
            let lastWords = words.prefix { $0 == $0.uppercased() }
            return (Names.normalize(words.dropFirst(lastWords.count).joined(separator: " ")),
                    Names.normalize(lastWords.joined(separator: " ")))
        }
        return (Names.normalize(words.dropLast().joined(separator: " ")), Names.normalize(words.last!))
    }

    /// Organization name to start with when no host visit matches: "example-court.lu" → "Example-court".
    static func organizationGuess(domain: String) -> String {
        guard !domain.isEmpty, !EmailRules.freemailDomains.contains(domain) else { return "" }
        let parts = domain.split(separator: ".")
        guard let name = parts.dropLast().last else { return domain }
        return name.prefix(1).uppercased() + name.dropFirst()
    }
}

extension Sequence where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

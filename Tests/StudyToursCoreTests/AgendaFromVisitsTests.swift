import XCTest
@testable import StudyToursCore

final class AgendaFromVisitsTests: XCTestCase {
    private func d(_ s: String) -> Date {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; f.timeZone = TimeZone(identifier: "Europe/Luxembourg"); return f.date(from: s)!
    }
    private func visit(_ id: String, _ name: String, org: String, stage: String = "Qualification", start: String?) -> HostVisit {
        var v = HostVisit(id: id, name: name, stage: stage, accountId: nil, organization: org, visitStart: start.map(d), visitEnd: nil,
                          listDeadline: nil, recipientId: nil, recipientName: "", recipientEmail: "", recipientGreeting: "")
        v.location = "Example Street 1, Luxembourg"
        return v
    }

    func testTitlesAndKinds() {
        XCTAssertEqual(AgendaFromVisits.title(for: visit("1", "Joint dinner Amore Past Club, Luxembourg, 2027", org: "Amore Past Club", start: nil), city: "Luxembourg"),
                       "Joint dinner Amore Past Club")
        XCTAssertEqual(AgendaFromVisits.title(for: visit("2", "European Investment Bank, Luxembourg, 2027", org: "European Investment Bank", start: nil), city: "Luxembourg"),
                       "European Investment Bank")
        XCTAssertEqual(AgendaFromVisits.title(for: visit("3", "Deutsche Botschaft Brüssel 2026", org: "Deutsche Botschaft Brüssel", start: nil), city: "Brussels"),
                       "Deutsche Botschaft Brüssel")
        XCTAssertEqual(AgendaFromVisits.kind(for: "Joint dinner Amore Past Club"), .meal)
        XCTAssertEqual(AgendaFromVisits.kind(for: "Stammtisch with local US alumni Partigiano"), .meal)
        XCTAssertEqual(AgendaFromVisits.kind(for: "Guided tour"), .cityTour)
        XCTAssertEqual(AgendaFromVisits.kind(for: "Kickoff meeting"), .teamMeeting)
        XCTAssertEqual(AgendaFromVisits.kind(for: "Court of Justice"), .visit)
    }

    func testVisitsBecomeLinkedEntriesAndFollowTheDatabase() throws {
        let visits = [visit("A", "Court of Justice, Luxembourg, 2027", org: "European Court of Justice", start: "2027-04-13 07:40"),
                      visit("B", "Eurostat, Luxembourg, 2027", org: "EuroStat", stage: "Closed Won", start: "2027-04-14 10:00"),
                      visit("C", "Embassy of Hungary, Luxembourg, 2027", org: "Embassy", stage: "Closed Lost", start: "2027-04-12 17:00"),
                      visit("D", "Europa Experience, Luxembourg, 2027", org: "EP", start: nil)]
        var r = AgendaFromVisits.merge([], visits: visits, city: "Luxembourg")
        XCTAssertEqual(r.agenda.map(\.title), ["Court of Justice", "Eurostat"])      // declined and time-less left out
        XCTAssertEqual(r.agenda.map(\.tentative), [true, false])
        XCTAssertEqual(r.agenda.map(\.opportunityId), ["A", "B"])
        XCTAssertEqual(r.added, 2)

        // synced, then the database changes: A moves a day, B is declined
        var agenda = r.agenda.map { var e = $0; e.googleEventId = "g-\($0.opportunityId!)"; e.lastSynced = $0.modified; return e }
        var moved = visits
        moved[0].visitStart = d("2027-04-14 08:00")
        moved[1].stage = "Closed Lost"
        r = AgendaFromVisits.merge(agenda, visits: moved, city: "Luxembourg")
        XCTAssertEqual(r.updated, 1)
        XCTAssertEqual(r.removed.map(\.googleEventId), ["g-B"])                       // its calendar events must go
        let a = try XCTUnwrap(r.agenda.first)
        XCTAssertEqual(a.googleEventId, "g-A")                                       // same event, updated
        XCTAssertTrue(a.needsSync)
        XCTAssertEqual(a.start, d("2027-04-14 08:00"))

        // nothing changed → nothing to sync
        agenda = r.agenda.map { var e = $0; e.lastSynced = $0.modified; return e }
        r = AgendaFromVisits.merge(agenda, visits: moved, city: "Luxembourg")
        XCTAssertEqual(r.updated + r.added + r.removed.count, 0)
        XCTAssertFalse(r.agenda.contains(where: \.needsSync))
    }

    func testOlderUnlinkedEntryIsAdopted() {
        var old = AgendaItem(title: "European Court of Justice", kind: .visit, start: d("2027-04-13 08:00"), end: d("2027-04-13 09:00"))
        old.googleEventId = "g-old"
        let other = AgendaItem(title: "Team breakfast", kind: .teamMeeting, start: d("2027-04-13 07:00"), end: d("2027-04-13 07:30"))
        let r = AgendaFromVisits.merge([old, other], visits: [visit("A", "Court of Justice, Luxembourg, 2027", org: "European Court of Justice", start: "2027-04-13 07:40")],
                                       city: "Luxembourg")
        XCTAssertEqual(r.agenda.count, 2)                                            // no duplicate, own entries untouched
        XCTAssertEqual(r.agenda.first { $0.opportunityId == "A" }?.googleEventId, "g-old")
        XCTAssertTrue(r.removed.isEmpty)
    }
}

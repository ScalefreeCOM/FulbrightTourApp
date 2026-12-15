import XCTest
@testable import StudyToursCore

/// Runs the shared cleansing fixture (`test-fixtures/cleansing.json`) against the Swift implementation. The Apps Script
/// web app runs the same file against its TypeScript port (`gas/test/cleansing.test.ts`), so the two cannot drift.
/// Swift is the reference: when a case disagrees, fix the TypeScript, not the fixture.
///
/// To add cases, add inputs to the JSON file and run
///   CLEANSING_FIXTURE_WRITE=1 swift test --filter CleansingFixtureTests
/// which fills in the expected values from the Swift implementation and rewrites the file (review the diff).
final class CleansingFixtureTests: XCTestCase {
    private static let fixtureURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("test-fixtures/cleansing.json")

    private func canon(_ v: Any) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]), encoding: .utf8)!
    }

    private func nullable(_ s: String?) -> Any { s.map { $0 as Any } ?? NSNull() }

    private func problemJSON(_ p: PassportProblem) -> [String: Any] {
        switch p {
        case .missing(let f): return ["kind": "missing", "field": f.rawValue]
        case .unreadable(let f): return ["kind": "unreadable", "field": f.rawValue]
        case .expired(let d): return ["kind": "expired", "date": Dates.iso(d)]
        case .notValidLongEnough(let d): return ["kind": "notValidLongEnough", "date": Dates.iso(d)]
        }
    }

    private func participants(_ list: [[String: Any]]) -> [Participant] {
        list.map { item in
            var values: [ParticipantField: String] = [:]
            for (k, v) in item["values"] as? [String: String] ?? [:] { values[ParticipantField(rawValue: k)!] = v }
            return Participant(id: item["id"] as! String, values: values)
        }
    }

    private func cleansingOutput(_ c: [String: Any]) -> [String: Any] {
        var settings = CleansingSettings()
        settings.defaultCountryCallingCode = (c["settings"] as? [String: String])?["defaultCountryCallingCode"] ?? "+49"
        let required = Set((c["requiredFields"] as? [String] ?? []).map { ParticipantField(rawValue: $0)! })
        let cleanser = Cleanser(settings: settings, tourEnd: Dates.parse(c["tourEnd"] as! String)!, requiredFields: required,
                                today: Dates.parse(c["today"] as! String)!)
        let ps = participants(c["participants"] as! [[String: Any]])
        let report = cleanser.run(ps)
        func issue(_ i: DataIssue) -> [String: Any] {
            var d: [String: Any] = ["participantId": i.participantId, "participantName": i.participantName,
                                    "severity": ["info", "warning", "error"][i.severity.rawValue], "message": i.message]
            if let f = i.field { d["field"] = f.rawValue }
            return d
        }
        let sorted = report.issues.map(issue).sorted { canon($0) < canon($1) }
        var problems: [String: Any] = [:]
        for p in ps { problems[p.id] = cleanser.passportProblems(p).map(problemJSON) }
        return [
            "changes": report.changes.map { ["participantId": $0.participantId, "participantName": $0.participantName,
                                             "field": $0.field.rawValue, "oldValue": $0.oldValue, "newValue": $0.newValue, "reason": $0.reason] as [String: Any] },
            "issues": sorted,
            "passportProblems": problems,
            "passportValidUntil": Dates.iso(cleanser.passportValidUntil),
        ]
    }

    func testFixture() throws {
        let data = try Data(contentsOf: Self.fixtureURL)
        var fixture = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let write = ProcessInfo.processInfo.environment["CLEANSING_FIXTURE_WRITE"] == "1"

        let categories: [(String, ([String: Any]) -> [String: Any])] = [
            ("text", { c in
                let s = c["in"] as! String
                return ["clean": Text.clean(s), "fold": Text.fold(s)]
            }),
            ("names", { c in ["out": Names.normalize(c["in"] as! String)] }),
            ("phones", { c in
                ["out": self.nullable(Phone.normalize(c["in"] as! String, defaultCode: c["defaultCode"] as? String ?? "+49"))]
            }),
            ("dates", { c in
                let s = c["in"] as! String
                return ["iso": self.nullable(Dates.parse(s).map { Dates.iso($0) }), "display": Dates.display(s)]
            }),
            ("countries", { c in
                let s = c["in"] as! String
                return ["code": self.nullable(Countries.code(s)), "normalized": self.nullable(Countries.normalize(s))]
            }),
            ("emails", { c in
                let s = c["in"] as! String
                return ["valid": EmailRules.isValid(s)]
            }),
            ("emailHeaders", { c in
                let s = c["in"] as! String
                return ["address": EmailRules.address(from: s), "addresses": EmailRules.addresses(from: s), "displayName": EmailRules.displayName(from: s)]
            }),
            ("passports", { c in
                let s = c["in"] as! String
                return ["normalized": Passport.normalize(s), "plausible": Passport.isPlausible(s)]
            }),
        ]

        for (name, compute) in categories {
            var cases = fixture[name] as? [[String: Any]] ?? []
            XCTAssertFalse(cases.isEmpty, "fixture category \(name) is empty")
            for i in cases.indices {
                let actual = compute(cases[i])
                if write {
                    for (k, v) in actual { cases[i][k] = v }
                } else {
                    for (k, v) in actual {
                        XCTAssertEqual(canon(cases[i][k] ?? NSNull()), canon(v), "\(name) \(canon(cases[i]["in"] ?? "")) → \(k)")
                    }
                }
            }
            fixture[name] = cases
        }

        var scenarios = fixture["cleansing"] as? [[String: Any]] ?? []
        XCTAssertFalse(scenarios.isEmpty)
        for i in scenarios.indices {
            let actual = cleansingOutput(scenarios[i])
            let title = scenarios[i]["name"] as? String ?? "#\(i)"
            if write {
                scenarios[i]["expected"] = actual
            } else {
                let expected = scenarios[i]["expected"] as? [String: Any] ?? [:]
                for (k, v) in actual {
                    XCTAssertEqual(canon(expected[k] ?? NSNull()), canon(v), "cleansing '\(title)' → \(k)")
                }
            }
            // the report is ordered by severity, then name, both descending
            let issues = Cleanser(settings: CleansingSettings(), tourEnd: Dates.parse(scenarios[i]["tourEnd"] as! String)!, requiredFields: [])
                .run(participants(scenarios[i]["participants"] as! [[String: Any]])).issues
            XCTAssertEqual(issues.map { [$0.severity.rawValue] }, issues.map { [$0.severity.rawValue] }.sorted { $0[0] > $1[0] }, "'\(title)' issue order")
        }
        fixture["cleansing"] = scenarios

        if write {
            let out = try JSONSerialization.data(withJSONObject: fixture, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try (out + Data("\n".utf8)).write(to: Self.fixtureURL)
        }
    }
}

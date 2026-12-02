import XCTest
@testable import StudyToursCore

/// The field catalog behind "check fields on connect" and "create missing fields".
final class SchemaCatalogTests: XCTestCase {

    override func tearDown() { SFMap.reload(override: nil) }

    func testCatalogCoversEveryMappedField() {
        let catalog = Set(SFFieldCatalog.fields.map(\.id))
        for (obj, field) in SFMap.customFields { XCTAssertTrue(catalog.contains("\(obj).\(field)"), "\(obj).\(field) has no definition") }
        for s in SFFieldCatalog.specs { XCTAssertNotNil(SFMap.values[s.key], "unknown mapping key \(s.key)") }
        XCTAssertEqual(Set(SFFieldCatalog.specs.map(\.key)).count, SFFieldCatalog.specs.count, "duplicate keys")
    }

    /// The definitions must match the metadata package, so fields created in the app equal deployed ones.
    func testDefinitionsMatchTheMetadataPackage() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dirs = ["salesforce/force-app/main/default/objects", "salesforce/prerequisites/force-app/main/default/objects"]
        let byFullName = Dictionary(SFFieldCatalog.fields.map { ($0.fullName, $0) }, uniquingKeysWith: { a, _ in a })
        var checked = 0
        for d in dirs {
            let root = repo.appendingPathComponent(d)
            for obj in try FileManager.default.contentsOfDirectory(atPath: root.path) {
                let fieldsDir = root.appendingPathComponent(obj).appendingPathComponent("fields")
                for file in (try? FileManager.default.contentsOfDirectory(atPath: fieldsDir.path)) ?? [] {
                    let xml = try String(contentsOf: fieldsDir.appendingPathComponent(file), encoding: .utf8)
                    let name = String(file.dropLast(".field-meta.xml".count))
                    guard let f = byFullName["\(obj).\(name)"] else { XCTFail("\(obj).\(name) is not in the catalog"); continue }
                    let m = SFFieldCatalog.metadata(f)
                    XCTAssertEqual(m["type"] as? String, tag("type", xml), f.id)
                    XCTAssertEqual(m["label"] as? String, tag("label", xml), f.id)
                    if let len = tag("length", xml) { XCTAssertEqual(m["length"] as? Int, Int(len), f.id) }
                    if let ref = tag("referenceTo", xml) {
                        XCTAssertEqual(m["referenceTo"] as? String, ref)
                        XCTAssertEqual(m["relationshipName"] as? String, tag("relationshipName", xml))
                    }
                    let values = xml.components(separatedBy: "<value>").count - 1
                    if values > 0, case .picklist(let v) = f.kind { XCTAssertEqual(v.count, values, f.id) }
                    checked += 1
                }
            }
        }
        XCTAssertGreaterThanOrEqual(checked, 24)
    }

    func testNamesComeFromTheMapping() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("map-\(UUID()).json")
        try Data(#"{"program": {"feedbackForm": "Survey_Link__c"}, "member": {"phone": "Phone"}}"#.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        SFMap.reload(override: url)
        let f = try XCTUnwrap(SFFieldCatalog.fields.first { $0.key == "program.feedbackForm" })
        XCTAssertEqual(f.id, "Campaign.Survey_Link__c")
        XCTAssertEqual(f.fullName, "Campaign.Survey_Link__c")
        XCTAssertTrue(f.isCustom)
        let phone = try XCTUnwrap(SFFieldCatalog.fields.first { $0.key == "member.phone" })
        XCTAssertFalse(phone.isCustom)
        let phase = try XCTUnwrap(SFFieldCatalog.fields.first { $0.key == "task.phase" })
        XCTAssertEqual(phase.id, "Task.Study_Tour_Phase__c")
        XCTAssertEqual(phase.fullName, "Activity.Study_Tour_Phase__c")   // activity fields are created on Activity

        let report = SFSchemaReport(missing: [.init(field: f, problem: .notCreated), .init(field: phone, problem: .notCreated)])
        XCTAssertEqual(report.ids, ["Campaign.Survey_Link__c", "Lead.Phone"])
        XCTAssertEqual(report.fixable.map(\.id), ["Campaign.Survey_Link__c"])   // standard fields cannot be created
    }

    func testToolingMetadata() throws {
        let fields = Dictionary(SFFieldCatalog.fields.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let phase = SFFieldCatalog.metadata(try XCTUnwrap(fields["task.phase"]))
        let vs = try XCTUnwrap(phase["valueSet"] as? [String: Any])
        XCTAssertEqual(vs["restricted"] as? Bool, true)
        let values = try XCTUnwrap((vs["valueSetDefinition"] as? [String: Any])?["value"] as? [[String: Any]])
        XCTAssertEqual(values.first?["fullName"] as? String, "0 Setup")
        XCTAssertEqual(values.count, 7)
        let kb = SFFieldCatalog.metadata(try XCTUnwrap(fields["program.knowledgeBase"]), knowledgeBaseURL: "https://docs.example.com/d/1")
        XCTAssertEqual(kb["defaultValue"] as? String, "\"https://docs.example.com/d/1\"")
        let lookup = SFFieldCatalog.metadata(try XCTUnwrap(fields["hostVisit.recipient"]))
        XCTAssertEqual(lookup["deleteConstraint"] as? String, "SetNull")
        XCTAssertEqual(SFFieldCatalog.metadata(try XCTUnwrap(fields["contact.vip"]))["defaultValue"] as? String, "false")
        XCTAssertNotNil(try JSONSerialization.data(withJSONObject: phase))   // serializable as request body
    }

    private func tag(_ name: String, _ xml: String) -> String? {
        guard let a = xml.range(of: "<\(name)>"), let b = xml.range(of: "</\(name)>", range: a.upperBound..<xml.endIndex) else { return nil }
        return String(xml[a.upperBound..<b.lowerBound])
    }
}

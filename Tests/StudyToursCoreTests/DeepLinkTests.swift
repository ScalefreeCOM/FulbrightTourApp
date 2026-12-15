import XCTest
@testable import StudyToursCore

final class DeepLinkTests: XCTestCase {
    private let id = "701000000000001AAA"

    private func parse(_ s: String) -> DeepLink? { URL(string: s).flatMap(DeepLink.parse) }

    func testScreenAndProgram() {
        XCTAssertEqual(parse("fulbright-tours://open?screen=phase4&program=\(id)"), DeepLink(screen: "phase4", programId: id))
    }

    func testFifteenCharacterId() {
        XCTAssertEqual(parse("fulbright-tours://open?program=701000000000001")?.programId, "701000000000001")
    }

    func testOpenWithoutParametersJustOpensTheApp() {
        XCTAssertEqual(parse("fulbright-tours://open"), DeepLink())
    }

    func testAllScreensAreAccepted() {
        for s in ["overview", "agenda", "inbox", "phase0", "phase3", "phase6"] {
            XCTAssertEqual(parse("fulbright-tours://open?screen=\(s)")?.screen, s)
        }
    }

    func testOtherSchemesAndActionsAreRefused() {
        XCTAssertNil(parse("https://open?screen=agenda"))
        XCTAssertNil(parse("fulbright-tours://delete?screen=agenda"))
        XCTAssertNil(parse("fulbright-tours://settings"))
    }

    func testUnknownScreenOrMalformedIdIsRefused() {
        XCTAssertNil(parse("fulbright-tours://open?screen=bill"))
        XCTAssertNil(parse("fulbright-tours://open?screen=settings"))
        XCTAssertNil(parse("fulbright-tours://open?program=\(id)%27%20OR%20Id!%3Dnull"))
        XCTAssertNil(parse("fulbright-tours://open?program=003000000000001AAA"))   // a Contact, not a program
        XCTAssertNil(parse("fulbright-tours://open?program=701short"))
    }

    func testUnknownParametersAreIgnored() {
        XCTAssertEqual(parse("fulbright-tours://open?screen=inbox&future=1")?.screen, "inbox")
    }

    func testBuiltURLParsesBack() {
        let link = DeepLink(screen: "phase4", programId: id)
        XCTAssertEqual(DeepLink.parse(link.url), link)
        XCTAssertEqual(DeepLink.parse(DeepLink().url), DeepLink())
    }
}

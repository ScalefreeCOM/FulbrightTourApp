import XCTest
import Security
@testable import StudyToursCore

/// All secrets in one Keychain item (one password prompt after a rebuild instead of one per secret).
final class KeychainTests: XCTestCase {
    private let testService = "org.fulbright.studytours.tests.\(UUID().uuidString)"

    override func setUp() { Keychain.serviceOverride = testService; Keychain.resetCache() }
    override func tearDown() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: testService] as CFDictionary)
        Keychain.serviceOverride = nil; Keychain.resetCache()
    }

    private func items() -> [String] {
        var out: AnyObject?
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: testService,
                                kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return [] }
        return ((out as? [[String: Any]]) ?? []).compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }

    func testSecretsShareOneItem() {
        Keychain.set("token-1", for: Keychain.Key.sfRefresh)
        Keychain.set("https://example.my.salesforce.com", for: Keychain.Key.sfInstance)
        Keychain.set("key-2", for: Keychain.Key.geminiKey)
        XCTAssertEqual(items(), [Keychain.bundleAccount])
        Keychain.resetCache()                      // as after a restart
        XCTAssertEqual(Keychain.get(Keychain.Key.sfRefresh), "token-1")
        XCTAssertEqual(Keychain.get(Keychain.Key.geminiKey), "key-2")
        Keychain.set(nil, for: Keychain.Key.geminiKey)
        Keychain.resetCache()
        XCTAssertNil(Keychain.get(Keychain.Key.geminiKey))
        XCTAssertEqual(Keychain.get(Keychain.Key.sfInstance), "https://example.my.salesforce.com")
    }

    func testOldSingleItemsAreMovedIntoTheBundle() {
        for (k, v) in [(Keychain.Key.googleRefresh, "g-refresh"), (Keychain.Key.claudeKey, "c-key")] {
            SecItemAdd([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: testService,
                        kSecAttrAccount as String: k, kSecValueData as String: Data(v.utf8)] as CFDictionary, nil)
        }
        XCTAssertEqual(Keychain.get(Keychain.Key.googleRefresh), "g-refresh")
        XCTAssertEqual(Keychain.get(Keychain.Key.claudeKey), "c-key")
        XCTAssertEqual(items(), [Keychain.bundleAccount])   // old items deleted
        Keychain.resetCache()
        XCTAssertEqual(Keychain.get(Keychain.Key.googleRefresh), "g-refresh")
    }
}

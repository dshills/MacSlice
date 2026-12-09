import XCTest
@testable import SliceNet

/// Round-trips a dummy value through the login Keychain under a throw-away service name, then removes it.
final class KeychainStoreTests: XCTestCase {
    func testRoundTrip() throws {
        let store = KeychainStore(service: "com.macslice.tests." + UUID().uuidString)
        let account = "octoPrint@127.0.0.1:5000"
        defer { try? store.delete(account) }

        XCTAssertNil(store.get(account))
        do {
            try store.set("dummy-value-1", for: account)
        } catch let error as KeychainStore.KeychainError {
            throw XCTSkip("No usable Keychain in this environment (\(error.status))")
        }
        XCTAssertEqual(store.get(account), "dummy-value-1")
        XCTAssertNil(store.get("someone-else@127.0.0.1"), "keys are per server")

        try store.set("dummy-value-2", for: account)
        XCTAssertEqual(store.get(account), "dummy-value-2")

        try store.set("", for: account)
        XCTAssertNil(store.get(account), "an empty secret removes the entry")
        XCTAssertNoThrow(try store.delete(account), "deleting a missing entry is not an error")
    }
}

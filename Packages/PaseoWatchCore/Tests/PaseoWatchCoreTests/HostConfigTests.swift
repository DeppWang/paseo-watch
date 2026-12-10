import Foundation
import XCTest
@testable import PaseoWatchCore

final class HostConfigTests: XCTestCase {
    private let link = "relay://relay.example:443/mini?key=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA%3D&security=protected"

    func testAcceptsAndPreservesPairingLink() {
        XCTAssertEqual(HostConfig(pairingLink: " " + link + "\n")?.pairingLink, link)
    }

    func testRejectsMissingOrWrongScheme() {
        XCTAssertNil(HostConfig(pairingLink: "relay://"))
        XCTAssertNil(HostConfig(pairingLink: "https://example"))
    }

    func testRejectsEmbeddedWhitespaceInPublicKey() {
        XCTAssertNil(HostConfig(pairingLink: link.replacingOccurrences(of: "AAAA", with: "AA AA")))
    }

    func testEnvironmentOverrideParsesWithoutAccessingKeychain() throws {
        let store = HostConfigStore(environment: [HostConfigStore.environmentKey: link])
        let host = try XCTUnwrap(store.load())
        XCTAssertEqual(host.relay.serverID, "mini")
        XCTAssertEqual(host.relay.endpoint, "relay.example:443")
        XCTAssertEqual(host.pairingLink, link)
    }

    func testBlankEnvironmentOverrideFallsBackToSavedHost() throws {
        let config = try HostConfig(validating: link)
        for value in ["", " \n\t "] {
            let store = HostConfigStore(environment: [HostConfigStore.environmentKey: value])
            XCTAssertEqual(try store.load(fallback: { config }), config)
        }
    }

    @MainActor
    func testPairingStampPersistsAndRejectsOldContextAfterRelaunch() async throws {
        let suite = "PaseoWatchCoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = PairingStampStore(defaults: defaults)
        XCTAssertTrue(original.isNew(0))
        original.record(200)
        let restored = PairingStampStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertFalse(restored.isNew(0))
        XCTAssertFalse(restored.isNew(100))
        XCTAssertFalse(restored.isNew(200))
        restored.record(100)
        XCTAssertEqual(restored.latest, 200)
        XCTAssertTrue(restored.isNew(201))
    }

    func testInvalidEnvironmentOverrideFailsValidation() {
        let store = HostConfigStore(environment: [HostConfigStore.environmentKey: "relay://invalid"])
        XCTAssertThrowsError(try store.load())
    }
}

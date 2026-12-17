import XCTest
@testable import JuancodeCore

/// The pasted `juancode://pair` link and the saved host list (juancode-5gf0): what
/// decides which Mac the app drives and which token it presents there.
final class RemoteHostsTests: XCTestCase {
    private let link = "juancode://pair?server=https://mac-b.tail1.ts.net&oracle=https://mac-b.tail1.ts.net:8443&token=abc123"

    func testAPairLinkParsesServerOracleAndToken() throws {
        let p = try XCTUnwrap(Pairing(link: "  \(link)\n"))
        XCTAssertEqual(p.server.absoluteString, "https://mac-b.tail1.ts.net")
        XCTAssertEqual(p.oracle?.absoluteString, "https://mac-b.tail1.ts.net:8443")
        XCTAssertEqual(p.token, "abc123")
        XCTAssertEqual(p.name, "mac-b.tail1.ts.net")
    }

    func testLinksThatCannotBeDrivenAreRefused() {
        for bad in [
            "https://mac-b.tail1.ts.net?token=abc",                   // not a pair link
            "juancode://other?server=https://mac-b&token=abc",        // wrong action
            "juancode://pair?server=https://mac-b.tail1.ts.net",      // no token
            "juancode://pair?server=https://mac-b.tail1.ts.net&token=", // empty token
            "juancode://pair?server=file:///etc/passwd&token=abc",    // not a relay
            "juancode://pair?token=abc",                              // no server
            "",
        ] {
            XCTAssertNil(Pairing(link: bad), bad)
        }
    }

    func testAddingTheSameRelayReplacesItsTokenAndRemovingTheSelectedOneFallsBackToThisMac() throws {
        let first = try XCTUnwrap(Pairing(link: link))
        let rotated = try XCTUnwrap(Pairing(link: link.replacingOccurrences(of: "abc123", with: "new")))
        var hosts = RemoteHosts().adding(first).adding(rotated)
        XCTAssertEqual(hosts.hosts, [rotated])
        hosts.selected = rotated.server
        XCTAssertEqual(hosts.selectedHost, rotated)
        let removed = hosts.removing(rotated.server)
        XCTAssertNil(removed.selected)
        XCTAssertNil(removed.selectedHost)
    }

    func testSavedHostsRoundTripInAnOwnerOnlyFile() throws {
        let dir = NSTemporaryDirectory() + "remote-hosts-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/remote-hosts.json"
        let host = try XCTUnwrap(Pairing(link: link))
        let saved = RemoteHosts(hosts: [host], selected: host.server)
        try saved.save(at: path)
        XCTAssertEqual(RemoteHosts.load(at: path), saved)
        let perms = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(perms?.intValue, 0o600, "the file holds pairing tokens")
        // Saving again (a rename over the old file) keeps it owner-only.
        try RemoteHosts().save(at: path)
        let again = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(again?.intValue, 0o600)
    }

    func testAMissingOrBrokenFileIsThisMac() throws {
        let path = NSTemporaryDirectory() + "remote-hosts-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertNil(RemoteHosts.load(at: path).selectedHost)
        try Data("not json".utf8).write(to: URL(fileURLWithPath: path))
        XCTAssertNil(RemoteHosts.load(at: path).selectedHost)
    }

    func testARemoteHostNeverSharesThisMacsMirror() throws {
        let host = try XCTUnwrap(Pairing(link: link))
        XCTAssertNotEqual(RemoteHosts.mirrorPath(for: host), Config.mirrorDatabasePath)
        XCTAssertTrue(RemoteHosts.mirrorPath(for: host).hasSuffix("/remote-mac-b.tail1.ts.net.db"))
    }
}

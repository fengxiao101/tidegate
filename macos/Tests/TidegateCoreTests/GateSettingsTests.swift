import XCTest
@testable import TidegateCore

final class GateSettingsTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidegate-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testRoundTrip() throws {
        let path = directory.appendingPathComponent("gate.json").path
        let settings = GateSettings(enabled: true, trustedNetworks: [NetworkFingerprint(router: "80:02:9c:66:9e:ee", security: "WPA2_PSK"),
            NetworkFingerprint(router: "aa:bb:cc:00:11:22", security: "wired")])
        try settings.save(to: path)
        XCTAssertEqual(GateSettings.load(from: path), settings)
    }

    func testAFileFromBeforeStrictModeStillReadsAsSaved() throws {
        // A missing new key must not read as damage, which turns the gate on
        // and forgets every trusted network.
        let path = directory.appendingPathComponent("gate.json").path
        let older = #"{"enabled": false, "strictAway": false, "trustedRouters": ["80:02:9c:66:9e:ee"], "version": 1}"#
        try Data(older.utf8).write(to: URL(fileURLWithPath: path))
        let loaded = GateSettings.load(from: path)
        XCTAssertFalse(loaded.enabled)
        XCTAssertTrue(loaded.trustedNetworks.isEmpty,
                      "G20: a network trusted by router address alone is offered for trust again")
        XCTAssertFalse(loaded.strictWhilePresent, "strict is opt-in")
        var strict = loaded
        strict.strictWhilePresent = true
        try strict.save(to: path)
        XCTAssertTrue(GateSettings.load(from: path).strictWhilePresent)
    }

    func testNeverSetUpMeansOff() {
        XCTAssertFalse(GateSettings.load(from: directory.appendingPathComponent("none").path).enabled)
    }

    func testADamagedFileIsOnAndTrustsNothing() throws {
        // If damage read as "off", damaging the file would open the internet.
        let path = directory.appendingPathComponent("gate.json").path
        try Data("{ not json".utf8).write(to: URL(fileURLWithPath: path))
        let loaded = GateSettings.load(from: path)
        XCTAssertTrue(loaded.enabled)
        XCTAssertTrue(loaded.trustedNetworks.isEmpty)
    }

    // Real output from this Mac, 2026-12-14.
    func testTheRouterIsFoundAndNormalised() {
        let route = """
               route to: default
            destination: default
                   mask: default
                gateway: 192.168.1.1
              interface: en0
            """
        let found = NetworkIdentity.defaultGateway(fromRoute: route)
        XCTAssertEqual(found?.gateway, "192.168.1.1")
        XCTAssertEqual(found?.interface, "en0", "arp needs it: the router's entry is interface-scoped")
        XCTAssertEqual(
            NetworkIdentity.hardwareAddress(fromARP: "? (192.168.1.1) at 80:2:9c:66:9e:ee on en0 ifscope [ethernet]"),
            "80:02:9c:66:9e:ee",
            "arp drops leading zeros; the trust list must not depend on it"
        )
    }

    /// What a process without Local Network permission can still read.
    func testTheRouterIsRecoveredFromItsIPv6AddressWhenARPIsHidden() {
        let route6 = """
                route to: default
                 gateway: fe80::8202:9cff:fe66:9eee%en0
               interface: en0
            """
        let linkLocal = NetworkIdentity.linkLocalGateway(fromRoute: route6)
        XCTAssertEqual(linkLocal, "fe80::8202:9cff:fe66:9eee")
        XCTAssertEqual(NetworkIdentity.hardwareAddress(fromLinkLocal: linkLocal), "80:02:9c:66:9e:ee",
                       "the same identifier ARP gives, so a trusted network stays trusted")
        XCTAssertNil(NetworkIdentity.hardwareAddress(fromLinkLocal: "fe80::1c2b:3a4d:5e6f:7081"),
                     "a random interface ID embeds no hardware address")
    }

    /// `scutil --dns` on this Mac, 2026-12-14, plus a scoped address.
    func testTheSystemsResolversAreReadOnceEachWithoutScope() {
        let output = """
            resolver #1
              nameserver[0] : 2001:b000:168::2
              nameserver[1] : 192.168.1.1
            resolver #2
              nameserver[0] : fe80::1%en0
              nameserver[0] : 192.168.1.1
              search domain[0] : local
            """
        XCTAssertEqual(NetworkIdentity.resolvers(fromScutil: output),
                       ["2001:b000:168::2", "192.168.1.1", "fe80::1"])
    }

    func testOnlyRealAddressesBecomeResolvers() {
        let output = """
        resolver #1
          nameserver[0] : 192.168.1.1
          nameserver[1] : deadbeef
          nameserver[2] : 2001:db8::53
          nameserver[3] : 1.2.3
        """
        XCTAssertEqual(NetworkIdentity.resolvers(fromScutil: output), ["192.168.1.1", "2001:db8::53"],
                       "pfctl would look a bare name up as a host")
    }

    func testNoRouterMeansUntrusted() {
        XCTAssertNil(NetworkIdentity.defaultGateway(fromRoute: "gateway: utun4\ninterface: utun4\n"),
                     "a VPN that owns the default route is not a trusted LAN")
        XCTAssertNil(NetworkIdentity.hardwareAddress(fromARP: "? (192.168.1.1) at (incomplete) on en0"))
        XCTAssertFalse(GateSettings(trustedNetworks: [NetworkFingerprint(router: "80:02:9c:66:9e:ee", security: "WPA2_PSK")]).trusts(nil))
    }

    // MARK: G20: a copied router address is not enough

    func testATrustedNetworkNeedsItsSecurityAndNameToo() {
        let named = NetworkFingerprint(router: "80:02:9c:66:9e:ee", security: "WPA2_PSK", name: "Home")
        let settings = GateSettings(trustedNetworks: [named])
        XCTAssertTrue(settings.trusts(named))
        XCTAssertFalse(settings.trusts(NetworkFingerprint(router: "80:02:9c:66:9e:ee", security: "NONE", name: "Home")),
                       "an open hotspot copying the router's address and name")
        XCTAssertFalse(settings.trusts(NetworkFingerprint(router: "80:02:9c:66:9e:ee", security: "WPA2_PSK", name: "Cafe")),
                       "a secured network with another name: someone else's, with the router's address copied")
        XCTAssertFalse(settings.trusts(NetworkFingerprint(router: "80:02:9c:66:9e:ee", security: "WPA2_PSK")),
                       "a name recorded but unreadable now: fail closed")
        XCTAssertTrue(GateSettings(trustedNetworks: [NetworkFingerprint(router: "80:02:9c:66:9e:ee", security: "WPA2_PSK")]).trusts(named),
                      "trusted while macOS hid the name: router and security decide")
    }

    func testStoppingTrustForgetsEveryEntryForTheRouter() {
        var settings = GateSettings(trustedNetworks: [NetworkFingerprint(router: "80:02:9c:66:9e:ee", security: "WPA2_PSK")])
        settings.setTrust(false, for: NetworkFingerprint(router: "80:02:9c:66:9e:ee", security: "NONE"))
        XCTAssertTrue(settings.trustedNetworks.isEmpty)
        settings.setTrust(true, for: NetworkFingerprint(router: "80:02:9c:66:9e:ee", security: "WPA2_PSK"))
        settings.setTrust(true, for: NetworkFingerprint(router: "80:02:9c:66:9e:ee", security: "WPA2_PSK"))
        XCTAssertEqual(settings.trustedNetworks.count, 1, "trusting twice is one entry")
    }

    // Real `ipconfig getsummary en0` shapes from this Mac, 2026-12-15 (values replaced).
    func testTheFingerprintIsReadFromTheInterfaceSummary() {
        let wifi = """
        <dictionary> {
          BSSID : <redacted>
          IPv4 : <array> {
            0 : <dictionary> {
              Security : not-top-level
            }
          }
          InterfaceType : WiFi
          NetworkID : <redacted>
          SSID : <redacted>
          Security : WPA2_PSK
        }
        """
        XCTAssertEqual(NetworkIdentity.fingerprint(router: "80:02:9c:66:9e:ee", summary: wifi), NetworkFingerprint(router: "80:02:9c:66:9e:ee", security: "WPA2_PSK"))
        XCTAssertEqual(NetworkIdentity.fingerprint(router: "r", summary: wifi.replacingOccurrences(
            of: "SSID : <redacted>", with: "SSID : Home"))?.name, "Home", "the name, when macOS shows it")
        XCTAssertNil(NetworkIdentity.fingerprint(router: "r", summary: "  InterfaceType : WiFi\n"),
                     "Wi-Fi whose security cannot be read is untrusted")
        XCTAssertEqual(NetworkIdentity.fingerprint(router: "r", summary: "  InterfaceType : Ethernet\n")?.security,
                       NetworkFingerprint.wired)
    }
}

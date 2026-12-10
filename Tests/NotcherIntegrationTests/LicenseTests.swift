import XCTest
import CryptoKit
import Sesame
@testable import Notcher
import NotcherCore

/// A Sésame API in memory: real Ed25519 tokens, 2 Macs per licence, revocation and deactivation.
/// The SDK runs unchanged against it, so the gate is tested with the very checks the app relies on.
final class FakeLicenseServer: SesameTransport, @unchecked Sendable {
    static let product = "prod_TESTNOTCHER"
    static let kid = "k_test"
    let signingKey = Curve25519.Signing.PrivateKey()
    private let lock = NSLock()
    private var machines: [String: Set<String>] = [:]
    private var revoked: Set<String> = []
    private var offline = false
    private(set) var requests: [String] = []
    let validKey = "NOTCH-7K2Q-M9XD-4TPA-B3VE-H8RW"
    let testKey = "TEST-7K2Q-M9XD-4TPA-B3VE"
    let maxMachines = 2

    var verificationKeys: [String: String] { [Self.kid: Self.base64URL(signingKey.publicKey.rawRepresentation)] }
    func revoke(_ key: String) { lock.withLock { _ = revoked.insert(key) } }
    func goOffline() { lock.withLock { offline = true } }
    /// Frees a seat from elsewhere (the customer portal, or the other Mac).
    func deactivateEverywhere(_ key: String) { lock.withLock { machines[key] = [] } }
    func activeMachines(_ key: String) -> Int { lock.withLock { machines[key]?.count ?? 0 } }
    var requestCount: Int { lock.withLock { requests.count } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        let body = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]) ?? [:]
        return try lock.withLock {
            requests.append(path)
            if offline { throw URLError(.notConnectedToInternet) }
            let fingerprint = body["fingerprint"] ?? ""
            switch path {
            case "/v1/public/activate":
                let key = body["key"] ?? ""
                guard key == validKey || key == testKey else { return problem(404, "license_not_found") }
                if revoked.contains(key) { return problem(403, "license_revoked") }
                var seats = machines[key] ?? []
                if !seats.contains(fingerprint) {
                    guard seats.count < maxMachines else { return problem(409, "too_many_machines") }
                    seats.insert(fingerprint); machines[key] = seats
                }
                return token(key: key, fingerprint: fingerprint)
            case "/v1/public/validate", "/v1/public/deactivate":
                guard let key = licenseKey(of: body["token"] ?? "") else { return problem(401, "invalid_token") }
                if revoked.contains(key) { return problem(403, "license_revoked") }
                guard machines[key]?.contains(fingerprint) == true else { return problem(403, "machine_deactivated") }
                if path.hasSuffix("deactivate") {
                    machines[key]?.remove(fingerprint)
                    return (Data("{}".utf8), response(200))
                }
                return token(key: key, fingerprint: fingerprint)
            default:
                return problem(404, "not_found")
            }
        }
    }

    private func token(key: String, fingerprint: String) -> (Data, HTTPURLResponse) {
        let now = Int(Date().timeIntervalSince1970)
        let header = ["alg": "EdDSA", "typ": "sesame-license+jwt", "kid": Self.kid]
        let claims: [String: Any] = [
            "iss": "https://api.sesamekeys.dev", "sub": "lic_" + key.suffix(4), "aud": Self.product, "prd": Self.product,
            "mch": fingerprint, "mode": key.hasPrefix("TEST-") ? "test" : "live", "status": "active", "ent": [String](),
            "iat": now, "exp": now + 14 * 86400
        ]
        let input = Self.base64URL(try! JSONSerialization.data(withJSONObject: header)) + "." + Self.base64URL(try! JSONSerialization.data(withJSONObject: claims))
        let signature = try! signingKey.signature(for: Data(input.utf8))
        let jwt = input + "." + Self.base64URL(signature)
        return (try! JSONSerialization.data(withJSONObject: ["token": jwt]), response(200))
    }
    /// The licence a token was issued for (the fake keeps it in `sub`).
    private func licenseKey(of token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count == 3, let payload = Self.data(base64URL: String(parts[1])),
              let claims = try? JSONSerialization.jsonObject(with: payload) as? [String: Any], let sub = claims["sub"] as? String else { return nil }
        return [validKey, testKey].first { "lic_" + $0.suffix(4) == sub }
    }
    private func problem(_ status: Int, _ code: String) -> (Data, HTTPURLResponse) {
        (try! JSONSerialization.data(withJSONObject: ["code": code, "detail": code, "fix": "fix " + code]), response(status))
    }
    private func response(_ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://api.sesamekeys.dev")!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func data(base64URL s: String) -> Data? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b += String(repeating: "=", count: (4 - b.count % 4) % 4)
        return Data(base64Encoded: b)
    }
}

@MainActor final class LicenseGateTests: XCTestCase {
    private var server: FakeLicenseServer!
    override func setUp() async throws { server = FakeLicenseServer() }

    /// A Mac running Notcher. `release` mirrors a release build: test keys are refused there.
    private func mac(_ hardware: String = "MAC-A", release: Bool = false, refreshEveryCheck: Bool = false, store: SesameStore = MemoryStore()) -> Sesame {
        Sesame(productID: FakeLicenseServer.product, publicKey: release ? "pk_live_fake" : "pk_test_fake", verificationKeys: server.verificationKeys,
               allowTestLicenses: !release, refreshInterval: refreshEveryCheck ? 0 : 24 * 3600, store: store, transport: server, hardwareID: hardware)
    }
    private final class Events { var unlocks = 0; var locks = 0 }
    private func gate(_ sesame: Sesame) -> (LicenseGate, Events) {
        let gate = LicenseGate(sesame: sesame), events = Events()
        gate.onUnlock = { events.unlocks += 1 }
        gate.onLock = { events.locks += 1 }
        return (gate, events)
    }

    func testWithoutALicenceNotcherStaysLocked() async {
        let (gate, events) = gate(mac())
        XCTAssertEqual(gate.state, .checking)
        await gate.check()
        XCTAssertEqual(gate.state, .locked(.noLicense))
        XCTAssertEqual(events.unlocks, 0)
        XCTAssertEqual(events.locks, 1, "the locked screen is shown once")
        await gate.check()
        XCTAssertEqual(events.locks, 1, "checking again does not lock twice")
    }

    func testActivationUnlocksThenDeactivationLocksAgain() async throws {
        let sesame = mac()
        let (gate, events) = gate(sesame)
        await gate.check()
        try await sesame.activate(key: server.validKey)
        await gate.check()
        XCTAssertTrue(gate.isUnlocked)
        XCTAssertEqual(gate.license?.isTest, false)
        XCTAssertEqual(events.unlocks, 1)
        await gate.check()
        XCTAssertEqual(events.unlocks, 1, "Notcher starts once")
        try await gate.deactivate()
        XCTAssertEqual(gate.state, .locked(.noLicense))
        XCTAssertEqual(events.locks, 2)
        XCTAssertEqual(server.activeMachines(server.validKey), 0, "the seat is freed")
    }

    func testTheLicenceWindowReportUnlocksTheApp() async throws {
        let sesame = mac()
        let (gate, events) = gate(sesame)
        await gate.check()
        // What LicenseView's onChange hands over after an activation.
        let license = try await sesame.activate(key: server.validKey)
        gate.apply(.licensed(license))
        XCTAssertTrue(gate.isUnlocked)
        XCTAssertEqual(events.unlocks, 1)
    }

    func testALicenceWorksOfflineOnceActivated() async throws {
        let sesame = mac(refreshEveryCheck: true)
        let (gate, _) = gate(sesame)
        try await sesame.activate(key: server.validKey)
        server.goOffline()
        await gate.check()
        XCTAssertTrue(gate.isUnlocked)
    }

    func testAThirdMacIsRefusedWithAFrenchMessage() async throws {
        let first = mac("MAC-A")
        try await first.activate(key: server.validKey)
        try await mac("MAC-B").activate(key: server.validKey)
        let third = mac("MAC-C")
        let (gate, events) = gate(third)
        do {
            try await third.activate(key: server.validKey)
            XCTFail("a third Mac must be refused")
        } catch {
            XCTAssertEqual(error as? SesameError, .api(status: 409, code: "too_many_machines", detail: "too_many_machines", fix: "fix too_many_machines"))
            XCTAssertEqual(Licensing.texts(french: true).error(error), L("Cette licence est déjà active sur 2 Mac. Désactive-en un (dans ses Réglages ou depuis ton espace client), puis réessaie."))
            XCTAssertEqual(Licensing.texts(french: false).error(error), Licensing.texts(french: true).error(error), "one sentence, translated by L()")
        }
        await gate.check()
        XCTAssertEqual(gate.state, .locked(.noLicense))
        XCTAssertEqual(events.unlocks, 0)
        // Freeing one of the two seats lets the third Mac in.
        try await first.deactivate()
        try await third.activate(key: server.validKey)
        await gate.check()
        XCTAssertTrue(gate.isUnlocked)
    }

    func testARevokedLicenceLocksARunningNotcher() async throws {
        let sesame = mac(refreshEveryCheck: true)
        let (gate, events) = gate(sesame)
        try await sesame.activate(key: server.validKey)
        await gate.check()
        XCTAssertTrue(gate.isUnlocked)
        server.revoke(server.validKey)
        await gate.check()
        XCTAssertEqual(gate.state, .locked(.revoked))
        XCTAssertEqual(events.locks, 1)
    }

    func testDeactivatedFromElsewhereLocksAtTheNextOnlineCheck() async throws {
        let sesame = mac(refreshEveryCheck: true)
        let (gate, _) = gate(sesame)
        try await sesame.activate(key: server.validKey)
        await gate.check()
        server.deactivateEverywhere(server.validKey)
        await gate.check()
        XCTAssertEqual(gate.state, .locked(.machineDeactivated))
    }

    func testAReleaseBuildRefusesTestKeys() async throws {
        let sesame = mac(release: true)
        let (gate, events) = gate(sesame)
        do {
            try await sesame.activate(key: server.testKey)
            XCTFail("a release build must refuse TEST- keys")
        } catch {
            XCTAssertEqual(error as? SesameError, .testLicenseInRelease)
            XCTAssertTrue(Licensing.texts(french: true).error(error).contains("versions de développement"))
        }
        XCTAssertEqual(server.requestCount, 0, "refused before reaching the server")
        await gate.check()
        XCTAssertEqual(gate.state, .locked(.noLicense))
        XCTAssertEqual(events.unlocks, 0)
        // A live key goes through.
        try await sesame.activate(key: server.validKey)
        await gate.check()
        XCTAssertTrue(gate.isUnlocked)
    }

    func testADebugBuildAcceptsTestKeys() async throws {
        let sesame = mac()
        let (gate, _) = gate(sesame)
        try await sesame.activate(key: server.testKey)
        await gate.check()
        XCTAssertEqual(gate.license?.isTest, true)
    }

    func testTheTokenSurvivesARestartInTheFileStore() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("notcher-license-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await mac(store: LicenseFileStore(directory: folder)).activate(key: server.validKey)
        let (gate, _) = gate(mac(store: LicenseFileStore(directory: folder)))
        await gate.check()
        XCTAssertTrue(gate.isUnlocked)
    }

    // MARK: Configuration

    func testDebugUsesTheTestProductAndReleaseTheLiveOne() {
        XCTAssertTrue(Licensing.live.publicKey.hasPrefix("pk_live_"))
        XCTAssertTrue(Licensing.test.publicKey.hasPrefix("pk_test_"))
        for config in [Licensing.live, Licensing.test] {
            XCTAssertTrue(config.productID.hasPrefix("prod_"))
            XCTAssertFalse(config.verificationKeys.isEmpty, "keys embedded: no licence can be forged offline")
            XCTAssertEqual(config.buyURL.host, "api.sesamekeys.dev")
            XCTAssertEqual(config.buyURL.path, "/pay/notcher/notcher")
            XCTAssertFalse(config.publicKey.hasPrefix("sk_"))
        }
        // Live without ?plan=: the product's only active price, so the link survives a price change.
        // A test price is reached only by its id.
        XCTAssertNil(Licensing.live.buyURL.query)
        XCTAssertTrue(Licensing.test.buyURL.query?.contains("plan=plan_") == true)
        XCTAssertNotEqual(Licensing.live.productID, Licensing.test.productID)
        #if DEBUG
        XCTAssertEqual(Licensing.current.publicKey, Licensing.test.publicKey)
        #else
        XCTAssertEqual(Licensing.current.publicKey, Licensing.live.publicKey)
        #endif
    }

    func testTheLicenceWindowSpeaksTheAppLanguage() {
        XCTAssertEqual(Licensing.texts(french: true).activate, "Activer")
        XCTAssertEqual(Licensing.texts(french: false).activate, "Activate")
        XCTAssertFalse(Licensing.texts(french: true).unlicensed(.noLicense).isEmpty)
        XCTAssertEqual(Licensing.texts(french: true).unlicensed(.revoked), "Cette licence a été révoquée.")
    }

    // MARK: File store

    func testFileStoreWritesPrivateFilesAndForgets() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("notcher-license-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LicenseFileStore(directory: folder)
        XCTAssertNil(store.read("token"))
        store.write("token", Data("a.b.c".utf8))
        store.write("token", Data("d.e.f".utf8))
        XCTAssertEqual(store.read("token"), Data("d.e.f".utf8))
        let file = folder.appendingPathComponent("token")
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
        let folderPermissions = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
        XCTAssertEqual(folderPermissions, 0o700)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["token"], "no staged copy left behind")
        store.write("token", nil)
        XCTAssertNil(store.read("token"))
        // Names other than the SDK's own never reach the disk.
        store.write("../escape", Data("x".utf8))
        XCTAssertNil(store.read("../escape"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().appendingPathComponent("escape").path))
    }

    func testTheLicenceFolderIsPerProductAndNeverTheUsersDuringTests() {
        let live = LicenseFileStore.directory(for: Licensing.live.productID), test = LicenseFileStore.directory(for: Licensing.test.productID)
        XCTAssertNotEqual(live, test)
        XCTAssertEqual(live.lastPathComponent, Licensing.live.productID)
        XCTAssertFalse(live.path.contains("Application Support"))
    }

    // MARK: The app, locked

    func testLockedNotcherShowsOnlyTheLicenceWindowAndStillUpdates() async throws {
        let model = AppModel(preferences: Preferences(defaults: UserDefaults(suiteName: "notcher-license-tests-\(UUID().uuidString)")!))
        let (gate, _) = (LicenseGate(sesame: mac()), ())
        let delegate = AppDelegate(model: model, gate: gate)
        defer {
            delegate.licenseWindow?.close()
            if let item = delegate.lockedItem { NSStatusBar.system.removeStatusItem(item) }
            model.updates.stop()
        }
        delegate.startLicensing()
        for _ in 0..<100 where !gate.isLocked { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(gate.state, .locked(.noLicense))
        XCTAssertFalse(delegate.started, "no notch, no service, no shortcut")
        XCTAssertNotNil(delegate.licenseWindow)
        XCTAssertTrue(delegate.licenseWindow?.isVisible == true)
        let menu = try XCTUnwrap(delegate.lockedItem?.menu)
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title), ["Licence de Notcher…", "Rechercher une mise à jour", "Quitter Notcher"].map { L($0) })
        // The update check runs without a licence.
        delegate.checkForUpdateWhileLocked()
        XCTAssertTrue(model.updates.checking)
    }

    /// Notcher says « tu »: no sentence of the licence window may fall back to the SDK's « vous ».
    func testLicenceMessagesSayTu() {
        let codes = ["license_not_found", "invalid_key_format", "test_key_in_live", "too_many_machines", "license_revoked",
                     "license_suspended", "license_expired", "machine_deactivated", "rate_limited"]
        let errors: [Error] = codes.map { SesameError.api(status: 409, code: $0, detail: nil, fix: nil) }
            + [SesameError.network("offline"), SesameError.testLicenseInRelease, SesameError.noFingerprint, SesameError.noLicense]
        let reasons: [UnlicensedReason] = [.noLicense, .expired, .revoked, .suspended, .machineDeactivated, .offlineTooLong,
                                           .clockTampered, .testLicenseInRelease, .invalidToken, .noFingerprint]
        let texts = Licensing.texts(french: true)
        let sentences = errors.map { texts.error($0) } + reasons.map { texts.unlicensed($0) }
        for sentence in sentences {
            for vous in ["vous", "votre", "Saisissez", "Vérifiez", "réessayez", "Patientez", "Désactivez", "Connectez-vous"] {
                XCTAssertFalse(sentence.contains(vous), "« \(vous) » in: \(sentence)")
            }
        }
    }

    /// No menu bar in an accessory app, yet ⌘V must paste the key into the licence field.
    func testEditShortcutsWorkWithoutAMenuBar() throws {
        let bar = AppDelegate.makeMainMenu()
        let edit = try XCTUnwrap(bar.items.dropFirst().first?.submenu, "first item is the app menu")
        let shortcuts = Dictionary(uniqueKeysWithValues: edit.items.map { ($0.keyEquivalent, $0) })
        for (key, action) in [("x", #selector(NSText.cut(_:))), ("c", #selector(NSText.copy(_:))),
                              ("v", #selector(NSText.paste(_:))), ("a", #selector(NSText.selectAll(_:)))] {
            let item = try XCTUnwrap(shortcuts[key], "⌘\(key)")
            XCTAssertEqual(item.action, action)
            XCTAssertEqual(item.keyEquivalentModifierMask, .command)
            XCTAssertNil(item.target, "sent to the first responder: the focused field")
        }
    }
}

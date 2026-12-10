import AppKit
import Darwin
import NotcherCore
import Sesame
import SwiftUI

/// One Sésame product. The values are public by nature: they ship inside the app. The private signing
/// key stays with Sésame, and no secret key (`sk_`) is ever needed here.
struct LicenseConfig: Sendable {
    let productID: String
    /// Publishable key of the product, `pk_live_…` or `pk_test_…`.
    let publicKey: String
    /// `kid` → Ed25519 public key (the `x` of the product's JWKS): tokens are checked offline against them.
    let verificationKeys: [String: String]
    /// Sésame checkout of the 5 € one-time price.
    let buyURL: URL
}

/// Notcher costs 5 €, once, for 2 Macs, with every update. Without a valid licence only the licence
/// window opens. Debug builds use the test-mode product (keys `TEST-…`); release builds the live one,
/// and the SDK refuses test keys there.
enum Licensing {
    static let live = LicenseConfig(
        productID: "prod_01M9G1WY0631GGDHF377GMETA9",
        publicKey: "pk_live_iVn3oGqiWudqp53HPFZphXkFQB4upQ8C",
        verificationKeys: ["k_L-ijpwgHbw_x": "t-059dE3eWdSiQk5t6iQjpnB87owU3F6eTkNWcJ0zMM"],
        buyURL: URL(string: "https://api.sesamekeys.dev/pay/notcher/notcher")!
    )
    static let test = LicenseConfig(
        productID: "prod_01M9C5WHHR6KF10XESWEKZ48Z0",
        publicKey: "pk_test_pusvW8gSzC6q6YbSp1JRTnDvSBtzlmlO",
        verificationKeys: ["k_y11iOqDHMJ-y": "0lJBoZALYgqpXAFFSO3LPW0gf18v-AuYY22XQwmyIGE"],
        // Test checkout (card 4242 4242 4242 4242): a test price is reached only by its id.
        buyURL: URL(string: "https://api.sesamekeys.dev/pay/notcher/notcher?plan=plan_01M9G2DQXT40JJH7YMKA8A7NAY")!
    )
    #if DEBUG
    static let current = test
    #else
    static let current = live
    #endif

    static func makeSesame(_ config: LicenseConfig = current, store: SesameStore? = nil) -> Sesame {
        Sesame(productID: config.productID, publicKey: config.publicKey, verificationKeys: config.verificationKeys,
               store: store ?? LicenseFileStore(directory: LicenseFileStore.directory(for: config.productID)))
    }

    /// Wording of the SDK's licence window, in the language the app runs in.
    static func texts(french: Bool = Bundle.main.preferredLocalizations.first?.hasPrefix("fr") == true) -> LicenseView.Texts {
        let base = french ? LicenseView.Texts.french : LicenseView.Texts()
        var t = base
        t.title = L("Licence")
        t.buy = L("Acheter Notcher (5 €)")
        t.licensedTo = L("Notcher est activé sur ce Mac")
        // The SDK's French says « vous »; Notcher says « tu », in both languages through L().
        t.error = { error in errorText(error) ?? base.error(error) }
        t.unlicensed = { reason in unlicensedText(reason) }
        return t
    }

    /// Why an action failed, or nil for a refusal Notcher has no sentence for (the SDK's then).
    static func errorText(_ error: Error) -> String? {
        switch error as? SesameError {
        case .api(_, let code, _, _):
            switch code {
            case "license_not_found", "invalid_key_format", "invalid_checksum": return L("Cette clé n’existe pas. Vérifie-la dans l’e-mail reçu après l’achat.")
            case "test_key_in_live": return L("Cette clé de test ne marche pas avec cette version de Notcher.")
            case "too_many_machines": return L("Cette licence est déjà active sur 2 Mac. Désactive-en un (dans ses Réglages ou depuis ton espace client), puis réessaie.")
            case "license_revoked": return L("Cette licence a été révoquée.")
            case "license_suspended": return L("Cette licence est suspendue.")
            case "license_expired": return L("Cette licence a expiré.")
            case "machine_deactivated": return L("Ce Mac a été désactivé. Active-le de nouveau avec ta clé.")
            case "rate_limited", "too_many_failed_attempts": return L("Trop d’essais. Patiente quelques minutes, puis réessaie.")
            default: return nil
            }
        case .network: return L("Pas de connexion au serveur de licences. Vérifie ta connexion Internet, puis réessaie.")
        case .testLicenseInRelease: return L("Les licences de test ne marchent que dans les versions de développement.")
        case .noFingerprint: return L("Ce Mac n’a pas pu être identifié.")
        case .invalidToken: return L("Le serveur de licences a renvoyé une licence invalide.")
        case .noLicense: return L("Saisis ta clé de licence.")
        case .none: return nil
        }
    }

    /// Why Notcher is locked.
    static func unlicensedText(_ reason: UnlicensedReason) -> String {
        switch reason {
        case .noLicense: L("Saisis la clé reçue par e-mail après l’achat pour débloquer Notcher.")
        case .expired: L("Ta licence a expiré.")
        case .revoked: L("Cette licence a été révoquée.")
        case .suspended: L("Cette licence est suspendue.")
        case .machineDeactivated: L("Ce Mac a été désactivé. Active-le de nouveau avec ta clé.")
        case .offlineTooLong: L("Connecte-toi à Internet pour vérifier ta licence.")
        case .clockTampered: L("La date et l’heure de ton Mac semblent fausses. Corrige-les pour utiliser Notcher.")
        case .testLicenseInRelease: L("Les licences de test ne marchent que dans les versions de développement.")
        case .invalidToken: L("Ta licence n’a pas pu être vérifiée. Saisis de nouveau ta clé.")
        case .noFingerprint: L("Ce Mac n’a pas pu être identifié.")
        }
    }
}

/// Keeps the licence token in files instead of the Keychain. Notcher is signed ad hoc: every update
/// changes its signature, and macOS would then ask for the login password before letting it read its
/// own Keychain item. A file is enough: the token is signed and bound to this Mac, and the cached key
/// set is checked again against the keys built into the app, so editing these files forges nothing.
struct LicenseFileStore: SesameStore {
    let directory: URL

    /// `~/Library/Application Support/Notcher/License/<product>`. The licence belongs to the Mac, not to
    /// a data set: `NOTCHER_DATA_DIR` (demo recording) does not move it.
    static func directory(for productID: String) -> URL {
        let base: URL
        if NSClassFromString("XCTestCase") != nil {
            base = FileManager.default.temporaryDirectory.appendingPathComponent("notcher-tests-\(getpid())", isDirectory: true)
        } else {
            base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Notcher", isDirectory: true)
        }
        return base.appendingPathComponent("License", isDirectory: true).appendingPathComponent(productID, isDirectory: true)
    }

    func read(_ name: String) -> Data? {
        guard let file = file(name) else { return nil }
        return try? Data(contentsOf: file)
    }

    func write(_ name: String, _ value: Data?) {
        guard let file = file(name) else { return }
        let fm = FileManager.default
        guard let value else { try? fm.removeItem(at: file); return }
        do { try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) } catch { return }
        // Created private, then renamed over the old file: never readable by others, never half written.
        let staged = directory.appendingPathComponent(".\(name).\(UUID().uuidString)")
        guard fm.createFile(atPath: staged.path, contents: value, attributes: [.posixPermissions: 0o600]) else { return }
        if rename(staged.path, file.path) != 0 { try? fm.removeItem(at: staged) }
    }

    /// The SDK names its items `token`, `jwks`, `last_seen`; anything else is refused.
    private func file(_ name: String) -> URL? {
        guard !name.isEmpty, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else { return nil }
        return directory.appendingPathComponent(name)
    }
}

/// Whether Notcher may run. `onUnlock` fires when a licence becomes valid, `onLock` when there is none
/// (at launch, or because it was deactivated, revoked or stayed offline too long).
@MainActor final class LicenseGate: ObservableObject {
    enum State: Equatable {
        case checking
        case locked(UnlicensedReason)
        case unlocked(License)
    }
    @Published private(set) var state: State = .checking
    let sesame: Sesame
    var onUnlock: (() -> Void)?
    var onLock: (() -> Void)?

    init(sesame: Sesame) { self.sesame = sesame }

    var isUnlocked: Bool { if case .unlocked = state { return true }; return false }
    var isLocked: Bool { if case .locked = state { return true }; return false }
    var license: License? { if case .unlocked(let license) = state { return license }; return nil }

    /// Reads the licence: offline, and online once a day (the SDK's `status()`).
    func check() async { apply(await sesame.status()) }

    /// Takes a status from the SDK, such as the one the licence window reports after an activation.
    func apply(_ status: Status) {
        let next = Self.state(for: status)
        let wasUnlocked = isUnlocked, wasLocked = isLocked
        state = next
        if isUnlocked, !wasUnlocked { onUnlock?() }
        if isLocked, !wasLocked { onLock?() }
    }

    /// Frees this Mac's seat; the app locks again.
    func deactivate() async throws {
        try await sesame.deactivate()
        await check()
    }

    static func state(for status: Status) -> State {
        switch status {
        case .licensed(let license), .trial(_, let license): return .unlocked(license)
        case .unlicensed(let reason): return .locked(reason)
        }
    }
}

/// What a locked Notcher shows: the licence window of the SDK under the price, and the update when one
/// is out, so a broken version can always be replaced without a licence.
struct LicenseWindowView: View {
    @ObservedObject var updates: UpdateService
    let gate: LicenseGate
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 44, height: 44).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "Notcher").font(.title2.weight(.semibold))
                    Text(L("5 € · achat unique · 2 Mac · mises à jour comprises")).font(.callout).foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 20).padding(.top, 20)
            LicenseView(sesame: gate.sesame, buyURL: Licensing.current.buyURL, offersTrial: false, texts: Licensing.texts()) { status in
                gate.apply(status)
            }
            if let update = updates.available {
                Divider()
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Notcher %@ est disponible", update.version)).font(.callout.weight(.semibold))
                        Text(verbatim: updates.installStatus ?? L("Notcher se fermera et se rouvrira tout seul, déjà à jour."))
                            .font(.caption).foregroundStyle(updates.failed ? .orange : .secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button(L(updates.installing ? "En cours…" : "Mettre à jour")) { updates.install() }.disabled(updates.installing)
                }.padding(20)
            }
        }
        .frame(width: 460, alignment: .leading)
    }
}

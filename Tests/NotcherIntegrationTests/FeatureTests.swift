import XCTest
import AppKit
import NotcherCore
@testable import Notcher

final class FeatureTests: XCTestCase {
    // MARK: WebP

    private func decode(_ data: Data) -> (width: Int, height: Int, pixels: [UInt32])? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let pixels = straightARGB(image) else { return nil }
        return (image.width, image.height, pixels)
    }
    func testLosslessWebPIsReadBackExactlyByTheSystemDecoder() throws {
        var seed: UInt64 = 7
        func random() -> UInt32 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return UInt32(truncatingIfNeeded: seed >> 33) }
        let cases: [(Int, Int, (Int, Int) -> UInt32)] = [
            (1, 1, { _, _ in 0xff12_3456 }),
            (33, 17, { _, _ in 0xff33_66cc }),
            (120, 80, { x, y in 0xff00_0000 | UInt32(x * 2) << 16 | UInt32(y * 3) << 8 | UInt32((x + y) & 0xff) }),
            (61, 47, { _, _ in 0xff00_0000 | (random() & 0xff_ffff) }),
            (513, 9, { x, y in 0xff00_0000 | UInt32((x * 5 + y) & 0xff) << 8 })
        ]
        for (width, height, make) in cases {
            var pixels = [UInt32](repeating: 0, count: width * height)
            for y in 0..<height { for x in 0..<width { pixels[y * width + x] = make(x, y) } }
            let data = try XCTUnwrap(WebPLossless.encode(width: width, height: height, pixels: pixels))
            XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
            XCTAssertEqual(data.count % 2, 0)
            let decoded = try XCTUnwrap(decode(data), "\(width)×\(height) could not be decoded")
            XCTAssertEqual(decoded.width, width); XCTAssertEqual(decoded.height, height)
            XCTAssertEqual(decoded.pixels, pixels, "\(width)×\(height) differs")
        }
    }
    func testWebPKeepsTransparencyAndRefusesImpossibleSizes() throws {
        let pixels: [UInt32] = [0xffff_0000, 0x0000_0000, 0xff00_ff00, 0x8000_00ff]
        let decoded = try XCTUnwrap(decode(try XCTUnwrap(WebPLossless.encode(width: 2, height: 2, pixels: pixels))))
        XCTAssertEqual(decoded.pixels[0], 0xffff_0000); XCTAssertEqual(decoded.pixels[2], 0xff00_ff00)
        XCTAssertEqual(decoded.pixels[1] >> 24, 0)
        XCTAssertEqual(decoded.pixels[3] >> 24, 0x80)
        XCTAssertNil(WebPLossless.encode(width: 2, height: 2, pixels: [0]))
        XCTAssertNil(WebPLossless.encode(width: 0, height: 4, pixels: []))
        XCTAssertNil(WebPLossless.encode(width: 20_000, height: 1, pixels: [UInt32](repeating: 0, count: 20_000)))
    }

    // MARK: Apple Notes

    func testSheetBecomesASafeAppleNote() throws {
        let titled = try XCTUnwrap(NotesService.appleNote(title: "Réunion", text: "Point 1\n\n<script>alert(1)</script> & co"))
        XCTAssertEqual(titled.name, "Réunion")
        XCTAssertEqual(titled.body, "<div>Point 1</div><div><br></div><div>&lt;script&gt;alert(1)&lt;/script&gt; &amp; co</div>")
        // An untitled sheet takes its first line as title, and that line leaves the body.
        let untitled = try XCTUnwrap(NotesService.appleNote(title: "Sans titre", text: "\n  Idée du jour  \nLe détail"))
        XCTAssertEqual(untitled.name, "Idée du jour")
        XCTAssertEqual(untitled.body, "<div>Le détail</div>")
        XCTAssertNil(NotesService.appleNote(title: "Sans titre", text: "  \n \n"))
        XCTAssertNil(NotesService.appleNote(title: "", text: ""))
        XCTAssertNotNil(NotesService.appleNote(title: "Titre seul", text: ""))
    }

    // MARK: Headphones

    func testConnectedHeadphonesAreReadFromTheBluetoothReport() throws {
        let report = Data(#"""
        {"SPBluetoothDataType":[{"controller_properties":{},"device_connected":[
          {"Clavier":{"device_minorType":"Keyboard","device_batteryLevelMain":"64%"}},
          {"AirPods Pro de Léo":{"device_minorType":"Headphones","device_productID":"0x2014","device_vendorID":"0x004C",
            "device_batteryLevelLeft":"85%","device_batteryLevelRight":"78%","device_batteryLevelCase":"40%"}}],
          "device_not_connected":[{"Vieux casque":{"device_minorType":"Headphones"}}]}]}
        """#.utf8)
        let info = try XCTUnwrap(Accessory.parse(report, name: "airpods pro de leo"))
        XCTAssertEqual(info.productID, 0x2014)
        XCTAssertEqual(info.summary, 78)
        XCTAssertEqual(info.details.count, 3)
        XCTAssertEqual(Accessory.symbol(productID: info.productID, name: "x"), "airpodspro")
        // An unknown name falls back to the connected headphones, never to another kind of device.
        XCTAssertEqual(Accessory.parse(report, name: "Autre nom")?.productID, 0x2014)
        let single = Data(#"{"SPBluetoothDataType":[{"device_connected":[{"Casque":{"device_minorType":"Headphones","device_batteryLevelMain":"55%"}}]}]}"#.utf8)
        let headset = try XCTUnwrap(Accessory.parse(single, name: "Casque"))
        XCTAssertEqual(headset.summary, 55); XCTAssertTrue(headset.details.isEmpty)
        XCTAssertEqual(Accessory.symbol(productID: nil, name: "Casque"), "headphones")
        XCTAssertNil(Accessory.parse(Data("{}".utf8), name: "x"))
        XCTAssertNil(Accessory.parse(Data(#"{"SPBluetoothDataType":[{"device_not_connected":[]}]}"#.utf8), name: "x"))
    }

    // MARK: Awake timer

    @MainActor func testEachPressAddsTimeToTheAwakePeriod() async throws {
        let system = SystemService(client: .init { _ in throw CommandError.unavailable })
        defer { system.stop() }
        XCTAssertNil(system.awakeRemaining)
        system.extendAwake(minutes: 15)
        XCTAssertTrue(system.awake)
        XCTAssertEqual(try XCTUnwrap(system.awakeRemaining), 900, accuracy: 2)
        system.extendAwake(minutes: 15); system.extendAwake(minutes: 30)
        XCTAssertEqual(try XCTUnwrap(system.awakeRemaining), 3600, accuracy: 2)
        system.extendAwake(minutes: 0); system.extendAwake(minutes: -5)
        XCTAssertEqual(try XCTUnwrap(system.awakeRemaining), 3600, accuracy: 2)
        // The cup switches everything off; switched on alone it has no deadline, and "+15" then starts one from now.
        system.toggleAwake()
        XCTAssertFalse(system.awake); XCTAssertNil(system.awakeUntil)
        system.toggleAwake()
        XCTAssertTrue(system.awake); XCTAssertNil(system.awakeRemaining)
        system.extendAwake(minutes: 15)
        XCTAssertEqual(try XCTUnwrap(system.awakeRemaining), 900, accuracy: 2)
    }

    // MARK: Covers

    func testPlainHttpCoverAddressIsUpgradedNeverUsedAsIs() {
        var track = NowPlaying(title: "T", artist: "A", album: "B", application: "Spotify", bundleIdentifier: "com.spotify.client", playing: true, duration: 10, elapsed: 0, artwork: nil)
        track.artworkURL = "http://i.scdn.co/image/abc"
        XCTAssertEqual(track.remoteArtworkURL?.absoluteString, "https://i.scdn.co/image/abc")
        track.artworkURL = "ftp://i.scdn.co/image/abc"; XCTAssertNil(track.remoteArtworkURL)
        track.artworkURL = "http://"; XCTAssertNil(track.remoteArtworkURL)
    }
}

/// Discreet means a bare closed notch: a low battery or a coming meeting stays out of it.
final class DiscreetNotchTests: XCTestCase {
    override func setUp() {
        setenv("NOTCHER_DATA_DIR", FileManager.default.temporaryDirectory.appendingPathComponent("notcher-integration-support-\(getpid())").path, 1)
    }
    @MainActor func testDiscreetHidesLastingStates() throws {
        let name = "notcher-discreet-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = AppModel(preferences: Preferences(defaults: defaults))
        model.system.battery = 14; model.system.charging = false
        model.preferences.compactStyle = .info
        XCTAssertEqual(model.currentAmbient()?.trailing, "14 %")
        model.preferences.compactStyle = .minimal
        XCTAssertNil(model.currentAmbient())
    }
}

/// Everything about AI agents belongs to developer mode.
final class DeveloperModeTests: XCTestCase {
    override func setUp() {
        setenv("NOTCHER_DATA_DIR", FileManager.default.temporaryDirectory.appendingPathComponent("notcher-integration-support-\(getpid())").path, 1)
    }
    @MainActor private func model(developer: Bool) throws -> AppModel {
        let name = "notcher-developer-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        preferences.developerMode = developer
        return AppModel(preferences: preferences)
    }
    @MainActor func testAgentsOnlyExistInDeveloperMode() throws {
        let plain = try model(developer: false)
        XCTAssertFalse(plain.visibleTabs.contains(.agents))
        plain.agents.receive(ClaudeEvent(kind: .prompt, session: "s"))
        plain.agents.receive(ClaudeEvent(kind: .subagentStart, session: "s", agent: "a", agentType: "Explore"))
        XCTAssertEqual(plain.agents.claudeWorking, 0)
        XCTAssertTrue(plain.agents.subagents.isEmpty)
        let developer = try model(developer: true)
        XCTAssertTrue(developer.visibleTabs.contains(.agents))
        developer.agents.receive(ClaudeEvent(kind: .prompt, session: "s"))
        developer.agents.receive(ClaudeEvent(kind: .subagentStart, session: "s", agent: "a", agentType: "Explore"))
        XCTAssertEqual(developer.agents.claudeWorking, 1)
        XCTAssertEqual(developer.agents.subagents.map(\.type), ["Explore"])
    }
    /// The hook and the app talk over a real socket: allow, a question handed back, an app that is not there.
    @MainActor func testPermissionQuestionTravelsToTheAppAndBack() async throws {
        let path = "/tmp/notcher-test-\(getpid())-\(UInt32.random(in: 0...99999)).sock"
        let request = ClaudePermissionRequest(session: "s", tool: "Bash", summary: "ls", project: "shop")
        XCTAssertNil(PermissionChannel.ask(request, path: path), "Nobody listening: Claude Code keeps the question")
        let server = PermissionServer()
        try server.start(path: path)
        defer { server.stop() }
        var received: [ClaudePermissionRequest] = []
        for answer in [ClaudePermissionAnswer.allow, .deny, .pass] {
            server.onRequest = { id, value in received.append(value); server.reply(id, answer) }
            let reply = await Task.detached { PermissionChannel.ask(request, path: path) }.value
            XCTAssertEqual(reply, answer)
        }
        XCTAssertEqual(received, [request, request, request])
        // An app that quits with a question open hands it back.
        server.onRequest = { _, _ in server.stop() }
        let abandoned = await Task.detached { PermissionChannel.ask(request, path: path) }.value
        XCTAssertNil(abandoned)
    }
    /// Answered in the terminal, the question leaves the notch and its hook ends as soon as the tool runs.
    @MainActor func testQuestionAnsweredInTheTerminalLeavesTheNotch() async throws {
        let model = try model(developer: true)
        model.preferences.agentApprovals = true
        let path = "/tmp/notcher-test-\(getpid())-\(UInt32.random(in: 0...99999)).sock"
        model.agents.permissionPath = path
        model.agents.start()
        defer { model.agents.stop() }
        let request = ClaudePermissionRequest(session: "s", tool: "Bash", summary: "npm test", toolKey: ClaudeToolKey.make(tool: "Bash", input: ["command": "npm test"]))
        let hook = Task.detached { PermissionChannel.ask(request, path: path) }
        for _ in 0..<200 where model.agents.permissionRequests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.agents.permissionRequests.map(\.request), [request])
        // Another command finishing does not answer it.
        model.agents.receive(ClaudeEvent(kind: .tool, session: "s", toolKey: ClaudeToolKey.make(tool: "Bash", input: ["command": "ls"])))
        XCTAssertEqual(model.agents.permissionRequests.count, 1)
        // The command itself ran: it was allowed in the terminal.
        model.agents.receive(ClaudeEvent(kind: .tool, session: "s", toolKey: request.toolKey))
        XCTAssertTrue(model.agents.permissionRequests.isEmpty)
        let reply = await hook.value
        XCTAssertEqual(reply, .pass, "the hook is released and leaves the decision already made in the terminal")
    }
    /// The relay between the hook process and the app keeps the key.
    @MainActor func testRelayCarriesTheToolKey() {
        let event = ClaudeEvent(kind: .tool, session: "s", detail: "commit", toolKey: "abc123")
        var info: [AnyHashable: Any] = ["kind": event.kind.rawValue, "session": "s", "detail": "commit", "toolKey": "abc123"]
        XCTAssertEqual(ClaudeRelay.event(from: info), event)
        info["toolKey"] = nil
        XCTAssertNil(ClaudeRelay.event(from: info)?.toolKey)
    }
}

final class ClockWidgetTests: XCTestCase {
    /// The hour is two bare digits on the Mac's own clock: formatted alone, French would add its "h".
    func testClockDigitsAreBareAndFollowThe12Or24HourSetting() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Paris"))
        func date(_ hour: Int, _ minute: Int) throws -> Date { try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: hour, minute: minute))) }
        let french = Locale(identifier: "fr_FR"), american = Locale(identifier: "en_US")
        XCTAssertTrue(try HomeWidgetView.clockDigits(of: date(16, 5), calendar: calendar, locale: french) == ("16", "05"))
        XCTAssertTrue(try HomeWidgetView.clockDigits(of: date(0, 0), calendar: calendar, locale: french) == ("00", "00"))
        XCTAssertTrue(try HomeWidgetView.clockDigits(of: date(16, 5), calendar: calendar, locale: american) == ("04", "05"))
        XCTAssertTrue(try HomeWidgetView.clockDigits(of: date(0, 30), calendar: calendar, locale: american) == ("12", "30"))
        XCTAssertEqual(ClockFit.squeeze(natural: 200, available: 100), 0.5)
        XCTAssertEqual(ClockFit.squeeze(natural: 50, available: 100), 1, "Digits are never widened")
        XCTAssertEqual(ClockFit.squeeze(natural: 0, available: 100), 1)
    }
}

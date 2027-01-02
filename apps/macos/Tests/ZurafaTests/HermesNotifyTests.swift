import XCTest
@testable import Zurafa

/// Hermes' own notifications and Live Activities through the relay (variant B), opt-out: the NSE's choice (HermesNotify.swift),
/// the trust both it and the Live Activity read (HermesTrust), the Hermes-Verbindung, and the relay's content-state.
final class HermesNotifyTests: XCTestCase {
    static let push: [AnyHashable: Any] = [
        "aps": ["alert": ["title": "Hermes", "body": HermesNotify.fallback], "mutable-content": 1, "category": "hermes"],
        "hermes": ["id": "losgehen", "task": "Termine", "kind": "reminder", "title": "Jetzt losgehen", "body": "Zahnarzt um 10:00", "reply": true, "snooze": true],
    ]

    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func shown(_ info: [AnyHashable: Any] = push, muted: [String] = [], connected: Bool = true, urgent: [Date] = []) -> HermesNotify.Shown? {
        HermesNotify.shown(info, muted: muted, connected: connected, urgent: urgent, now: now)
    }

    /// Opt-out: the connection is the approval, so a new task, a new id, shows at once under "Hermes · <task>".
    func testEverythingFromTheConnectionShowsAtOnce() throws {
        XCTAssertEqual(Self.shown(), .init(title: "Hermes · Termine", subtitle: "Jetzt losgehen", body: "Zahnarzt um 10:00", category: "hermes-r-s", level: "time-sensitive", sound: true), "a reminder")
        var plain = Self.push
        plain["hermes"] = ["id": "briefing-2027-01-02", "task": "Neu", "title": "T"]
        XCTAssertEqual(Self.shown(plain)?.title, "Hermes · Neu", "never asked before: shown")
        XCTAssertEqual(Self.shown(plain)?.category, "hermes", "no reply, no snooze")
        XCTAssertNil(Self.shown(["aps": [:], "pane": "t1"]), "an agent's push passes untouched")
        XCTAssertNil(Self.shown(["hermes": ["task": "Termine", "title": "no id"]]), "a broken block keeps the relay's fallback")
    }

    /// No filtering entitlement: a muted task can't be dropped, so it turns neutral, passive and silent, without its name.
    func testMutedIsNeutralPassiveAndSilent() throws {
        for muted in [["Termine"], ["id:losgehen"]] {
            let r = try XCTUnwrap(Self.shown(muted: muted))
            XCTAssertEqual(r, .init(title: "Hermes", body: "Stummgeschaltete Aufgabe", level: "passive", sound: false), "\(muted)")
            XCTAssertFalse([r.title, r.subtitle, r.body].joined().contains("Termine"))
            XCTAssertFalse([r.title, r.subtitle, r.body].joined().contains("Zahnarzt"))
        }
        for other in [["termine"], ["Termine "], ["id:other"], ["losgehen"]] { XCTAssertEqual(Self.shown(muted: other)?.title, "Hermes · Termine", "exact: \(other)") }
    }

    /// "Verbindung trennen": nothing from the block, silent, even for a task not muted.
    func testDisconnectedShowsNothing() throws {
        let r = try XCTUnwrap(Self.shown(connected: false))
        XCTAssertEqual(r.title, "Hermes")
        XCTAssertEqual([r.level, String(r.sound)], ["passive", "false"])
        XCTAssertFalse([r.title, r.subtitle, r.body].joined().contains("Zahnarzt"))
    }

    /// Breaking through Focus at most 3 times in 24 hours; past it `active`. Other levels pass as asked.
    func testTimeSensitiveCappedAtThreeADay() {
        var urgent = Self.push
        urgent["aps"] = ["interruption-level": "time-sensitive", "mutable-content": 1]
        let hours = { (h: [Double]) in h.map { Self.now.addingTimeInterval(-$0 * 3600) } }
        XCTAssertEqual(Self.shown(urgent, urgent: hours([1, 2]))?.level, "time-sensitive")
        XCTAssertEqual(Self.shown(urgent, urgent: hours([1, 2, 3]))?.level, "active", "the fourth today")
        XCTAssertEqual(Self.shown(urgent, urgent: hours([25, 26, 27, 1]))?.level, "time-sensitive", "older than a day doesn't count")
        var passive = Self.push
        passive["hermes"] = ["id": "i", "task": "Termine", "kind": "info", "title": "T"]
        XCTAssertEqual(Self.shown(passive, urgent: hours([1, 2, 3]))?.level, "passive")
        var old = Self.push
        old["aps"] = ["interruption-level": "passive"]
        old["hermes"] = ["id": "i", "task": "Termine", "title": "T"]
        XCTAssertEqual(Self.shown(old)?.level, "passive", "a block without kind: the aps level")
        var reminder = Self.push
        reminder["aps"] = ["interruption-level": "active"]
        reminder["hermes"] = ["id": "x", "task": "Termine", "kind": "reminder", "title": "T"]
        XCTAssertEqual(Self.shown(reminder)?.level, "time-sensitive", "the relay sends `active`, the block's kind decides")
        XCTAssertEqual(Self.shown(reminder, urgent: hours([1, 2, 3]))?.level, "active")
        XCTAssertEqual(Self.shown(reminder, muted: ["Termine"])?.level, "passive")

        let store = UserDefaults(suiteName: "HermesNotifyUrgent")!
        defer { store.removePersistentDomain(forName: "HermesNotifyUrgent") }
        store.set(hours([30]), forKey: HermesNotify.urgentKey)
        HermesNotify.noteUrgent(now: Self.now, in: store)
        XCTAssertEqual(HermesNotify.urgent(in: store), [Self.now], "keeps the last 24 hours")
    }

    /// The extension and the Live Activity's view read the same App Group keys, the same way.
    func testSameTrustAsTheLiveActivity() throws {
        XCTAssertEqual(HermesNotify.group, HermesTrust.group)
        XCTAssertEqual(HermesNotify.connectedKey, HermesTrust.connectedKey)
        XCTAssertEqual(HermesNotify.mutedKey, HermesTrust.mutedKey)
        let store = try XCTUnwrap(UserDefaults(suiteName: "HermesTrustTests"))
        defer { store.removePersistentDomain(forName: "HermesTrustTests") }
        XCTAssertTrue(HermesNotify.connected(in: store), "absent: connected (a handle only exists after a copy)")
        XCTAssertTrue(HermesTrust.shows("losgehen", task: "Termine", in: store))
        store.set(["Termine"], forKey: HermesTrust.mutedKey)
        XCTAssertFalse(HermesTrust.shows("losgehen", task: "Termine", in: store))
        XCTAssertTrue(HermesTrust.shows("losgehen", task: "Andere", in: store))
        XCTAssertEqual(HermesNotify.muted(in: store), ["Termine"])
        store.set(false, forKey: HermesTrust.connectedKey)
        XCTAssertFalse(HermesNotify.connected(in: store))
        XCTAssertFalse(HermesTrust.shows("x", task: "Andere", in: store), "disconnected: nothing")
        XCTAssertFalse(HermesNotify.connected(in: nil))
        XCTAssertFalse(HermesTrust.shows("x", task: "Andere", in: nil), "no App Group: nothing")
    }

    /// The old declines stay "no": tasks as tasks, ids as "id:<id>", each once.
    func testOldDeclinesBecomeMutes() {
        XCTAssertEqual(HermesOptOut.mutes(existing: ["Werbung"], tasks: ["Mails heute", "Werbung"], ids: ["bank", "paket", "bank", ""]),
                       ["Werbung", "Mails heute", "id:bank", "id:paket"])
        XCTAssertTrue(HermesOptOut.oldGroupKeys.contains("hermesNotifyAdded") && HermesOptOut.oldGroupKeys.contains("hermesLiveAdded"))
        XCTAssertFalse(HermesOptOut.oldKeys.contains(HermesTrust.mutedKey))
        XCTAssertEqual(HermesNotify.task(Self.push), "Termine")
    }

    func testCleanDropsBidiControls() {
        XCTAssertEqual(HermesWidgets.clean("Paket \u{202E}gnudlem\u{202C} da \u{2066}x\u{2069} \u{202A}\u{202B}\u{202D}\u{2067}\u{2068}", 40), "Paket gnudlem da x",
                       "no bidi controls that turn text around (the relay's clean does the same)")
    }

    func testConnection() throws {
        let text = HermesConnectionRules.text(alert: "hermes:A", start: "hermes:S")
        XCTAssertEqual(text, #"{"alert":"hermes:A","relay":"https://zurafa-website.vercel.app/api/push/","start":"hermes:S"}"#)
        XCTAssertFalse(HermesConnectionRules.text(alert: "hermes:A", start: nil).contains("start"))
        XCTAssertEqual(HermesConnectionRules.status(current: ["t1", "s1"], copied: []), .notCopied)
        XCTAssertEqual(HermesConnectionRules.status(current: ["t1", "s1"], copied: ["t1", "s1"]), .copied)
        XCTAssertEqual(HermesConnectionRules.status(current: ["t2", "s1"], copied: ["t1", "s1"]), .recopy, "a new device token")
        XCTAssertEqual(HermesConnectionRules.status(current: ["t1", "s2"], copied: ["t1"]), .recopy, "a start token the copy lacks")
        XCTAssertEqual(HermesConnectionRules.status(current: [], copied: ["t1"]), .copied, "tokens not known yet at launch: no alarm")
    }

    /// The relay's own notify payload, as the extension receives it.
    func testRelayNotifyPayloadThroughTheExtension() throws {
        let data = try Self.node("""
        const h = require(process.argv[1] + '/website/api/_hermes.js'), fx = require(process.argv[1] + '/apps/ios/HermesLiveFixtures.json');
        process.stdout.write(JSON.stringify(h.notifyPush(h.notify(fx.notify.valid[0]).value).payload));
        """)
        let info = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [AnyHashable: Any])
        XCTAssertEqual(((info["aps"] as? [String: Any])?["alert"] as? [String: String])?["body"], HermesNotify.fallback)
        XCTAssertEqual(Self.shown(info), .init(title: "Hermes · Termine", subtitle: "Jetzt losgehen", body: "Zahnarzt um 10:00, Dr. Lenz", category: "hermes-r-s", level: "time-sensitive"))
        XCTAssertEqual(Self.shown(info, muted: ["Termine"])?.body, "Stummgeschaltete Aufgabe")
    }

    static var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../..").standardized }

    /// Runs `script` in node with the repository's root as its argument; skips without node.
    static func node(_ script: String) throws -> Data {
        guard let node = ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"].first(where: FileManager.default.isExecutableFile) else { throw XCTSkip("no node") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: node)
        p.arguments = ["-e", script, root.path]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        return data
    }

    /// The relay (website/api/_hermes.js) rebuilds each valid fixture as the ContentState; ActivityKit decodes it with
    /// JSONDecoder's defaults. It must come out as the app's own parse of the block.
    func testRelayContentStateDecodesAsTheAppParses() throws {
        let root = Self.root
        let data = try Self.node("""
        const h = require(process.argv[1] + '/website/api/_hermes.js'), fx = require(process.argv[1] + '/apps/ios/HermesLiveFixtures.json');
        process.stdout.write(JSON.stringify(fx.valid.map((b) => h.live(b, new Date('2026-12-31T07:00:00Z')).state)));
        """)
        let states = try JSONDecoder().decode([HermesLive].self, from: data)
        let fx = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("apps/ios/HermesLiveFixtures.json"))) as? [String: Any])
        let valid = try XCTUnwrap(fx["valid"] as? [Any])
        XCTAssertEqual(states.count, valid.count)
        for (state, block) in zip(states, valid) {
            let json = String(decoding: try JSONSerialization.data(withJSONObject: block), as: UTF8.self)
            guard case .live(let mine) = HermesLives.parse(json, started: HermesLiveTests.date("2026-12-31T07:00:00Z")) else { XCTFail(json); continue }
            XCTAssertEqual(state, mine, json)
        }
    }
}

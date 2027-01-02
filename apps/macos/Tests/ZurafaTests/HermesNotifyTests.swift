import XCTest
@testable import Zurafa

/// Hermes' own notifications and Live Activities through the relay (variant B): the NSE's choice (HermesNotify.swift), the
/// Hermes-Verbindung, and the relay's content-state as the app decodes it.
final class HermesNotifyTests: XCTestCase {
    static let push: [AnyHashable: Any] = [
        "aps": ["alert": ["title": "Hermes", "body": HermesNotify.fallback], "mutable-content": 1, "category": "hermes"],
        "hermes": ["id": "losgehen", "task": "Termine", "kind": "reminder", "title": "Jetzt losgehen", "body": "Zahnarzt um 10:00", "reply": true, "snooze": true],
    ]

    func testApprovedShowsTheBlockUnderHermesName() throws {
        let r = try XCTUnwrap(HermesNotify.shown(Self.push, tasks: ["Termine"]))
        XCTAssertEqual(r.shown, .init(title: "Hermes · Termine", subtitle: "Jetzt losgehen", body: "Zahnarzt um 10:00", category: "hermes-r-s"))
        XCTAssertNil(r.unasked)
        var plain = Self.push
        plain["hermes"] = ["id": "losgehen", "task": "Termine", "title": "T"]
        XCTAssertEqual(HermesNotify.shown(plain, tasks: ["Termine"])?.shown.category, "hermes", "no reply, no snooze")
        plain["hermes"] = ["id": "briefing-2027-01-02", "task": "Termine", "title": "T"]
        XCTAssertNil(HermesNotify.shown(plain, tasks: ["Termine"])?.unasked, "per task: a new id from an allowed task doesn't ask again")
    }

    func testNotApprovedShowsNothingFromTheBlock() throws {
        for tasks in [[], ["Spam"], ["termine"], ["Termine "]] {
            let r = try XCTUnwrap(HermesNotify.shown(Self.push, tasks: tasks))
            XCTAssertEqual(r.shown, .init(title: "Hermes · nicht freigegeben", body: "Tippen zum Prüfen und Erlauben"), "\(tasks)")
            XCTAssertFalse([r.shown.title, r.shown.subtitle, r.shown.body].joined().contains("losgehen"))
            XCTAssertFalse([r.shown.title, r.shown.subtitle, r.shown.body].joined().contains("Termine"), "no task name on the Lock Screen")
            XCTAssertEqual(r.unasked, ["losgehen", "Termine", "Jetzt losgehen"])
        }
        XCTAssertNil(HermesNotify.shown(["aps": [:], "pane": "t1"], tasks: []), "an agent's push passes untouched")
        XCTAssertNil(HermesNotify.shown(["hermes": ["task": "Termine", "title": "no id"]], tasks: []), "a broken block keeps the relay's fallback")
        XCTAssertNotEqual(HermesNotify.fallback, "Hermes · nicht freigegeben", "two texts: not run vs not allowed")
    }

    func testAsksKeepTheNewestPerTask() throws {
        let store = try XCTUnwrap(UserDefaults(suiteName: "HermesNotifyTests"))
        defer { store.removePersistentDomain(forName: "HermesNotifyTests") }
        HermesNotify.remember(["a", "T", "one"], in: store)
        HermesNotify.remember(["b", "U", "two"], in: store)
        HermesNotify.remember(["c", "T", "three"], in: store)
        XCTAssertEqual(HermesNotify.unasked(in: store), [["b", "U", "two"], ["c", "T", "three"]])
        for i in 0..<30 { HermesNotify.remember(["x", "T\(i)", ""], in: store) }
        XCTAssertEqual(HermesNotify.unasked(in: store).count, 20)
        XCTAssertEqual(HermesNotify.tasks(in: nil), [], "no App Group: nothing allowed")
    }

    /// The [id, task] approvals from before count as their tasks, also before the app rewrote them.
    func testOldPairsCountAsTasks() throws {
        let store = try XCTUnwrap(UserDefaults(suiteName: "HermesNotifyTasks"))
        defer { store.removePersistentDomain(forName: "HermesNotifyTasks") }
        store.set([["losgehen", "Termine"], ["mails", "Mails heute"], ["x", "Termine"]], forKey: HermesNotify.addedKey)
        XCTAssertEqual(HermesNotify.tasks(in: store), ["Termine", "Mails heute"], "each task once")
        store.set(["Briefing", "Termine"], forKey: HermesNotify.tasksKey)
        XCTAssertEqual(HermesNotify.tasks(in: store), ["Briefing", "Termine", "Mails heute"])
        store.removeObject(forKey: HermesNotify.addedKey)
        XCTAssertEqual(HermesNotify.tasks(in: store), ["Briefing", "Termine"])
    }

    /// F3: after Erlauben for A, only A's grey notifications come back (the newest 3, as the extension draws them); B
    /// stays grey, and one already shown with its text isn't shown twice.
    func testCatchUpShowsOnlyTheApprovedTask() {
        func grey(_ id: String, _ task: String, _ title: String, _ minutes: Double, ask: Bool = true) -> (id: String, date: Date, info: [AnyHashable: Any]) {
            var info: [AnyHashable: Any] = ["hermes": ["id": id, "task": task, "title": title, "body": "b"]]
            if ask { info[HermesNotify.askKey] = [id, task] }
            return (id, Date(timeIntervalSince1970: minutes * 60), info)
        }
        let delivered = [grey("1", "A", "a1", 1), grey("2", "B", "b1", 2), grey("3", "A", "a2", 3), grey("4", "A", "a3", 4), grey("5", "A", "a4", 5),
                         grey("6", "A", "shown", 6, ask: false), grey("7", "A ", "lookalike", 7), (id: "8", date: Date(), info: ["pane": "t1"])]
        let back = HermesNotify.catchUp(delivered, task: "A")
        XCTAssertEqual(back.map(\.id), ["5", "4", "3"], "exactly A, newest first, at most 3")
        XCTAssertEqual(back.first?.shown, .init(title: "Hermes · A", subtitle: "a4", body: "b"))
        XCTAssertEqual(HermesNotify.catchUp(delivered, task: "B").map(\.id), ["2"])
        XCTAssertEqual(HermesNotify.catchUp(delivered, task: "C").map(\.id), [], "a task not asked: nothing")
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
        XCTAssertEqual(HermesNotify.shown(info, tasks: ["Termine"])?.shown,
                       .init(title: "Hermes · Termine", subtitle: "Jetzt losgehen", body: "Zahnarzt um 10:00, Dr. Lenz", category: "hermes-r-s"))
        XCTAssertEqual(HermesNotify.shown(info, tasks: [])?.shown.title, "Hermes · nicht freigegeben")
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

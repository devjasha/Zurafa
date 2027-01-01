import XCTest
@testable import Zurafa

/// Hermes' Live Activities (HermesLive.swift): the `zurafa-live` block, its types, and the widgets' approval rule.
final class HermesLiveTests: XCTestCase {
    static let reminder = #"{"id":"dentist","type":"reminder","start_at":"2026-12-31T08:00:00+01:00","end_at":"2026-12-31T10:30:00+01:00","title":"Dentist","at":"2026-12-31T10:00+01:00","leave_at":"2026-12-31T09:45:00+01:00","place":"Dr. Lenz","note":"See https://evil.example/x <b>now</b>"}"#
    static let timetable = #"{"id":"home","type":"timetable","start_at":"2026-12-31T17:40:00+01:00","end_at":"2026-12-31T18:40:00+01:00","line":"S3","to":"Altona","dep":"2026-12-31T17:54:00+01:00","delay_min":7,"platform":"2","stops":["Harburg","Hbf","Altona","Elbgaustraße","Pinneberg"],"change_at":"Hbf"}"#

    static func date(_ s: String) -> Date { HermesTasks.date(s)! }
    static func live(_ json: String) -> HermesLive? { if case .live(let l) = HermesLives.parse(json) { l } else { nil } }
    static func sighting(_ session: String, _ title: String, _ started: String, _ json: String) -> HermesSighting {
        HermesSighting(session: session, title: title, started: date(started), found: .none, live: HermesLives.parse(json))
    }

    func testReminder() throws {
        let l = try XCTUnwrap(Self.live(Self.reminder))
        XCTAssertEqual(l.id, "dentist")
        XCTAssertEqual(l.start, Self.date("2026-12-31T07:00:00Z"))
        guard case .reminder(let r) = l.body else { return XCTFail() }
        XCTAssertEqual(r.at, Self.date("2026-12-31T09:00:00Z"), "an ISO time without seconds")
        XCTAssertEqual(r.leave, Self.date("2026-12-31T08:45:00Z"))
        XCTAssertEqual(r.note, "See … now", "plain text: no links, no tags")
        XCTAssertEqual(l.title, "Dentist")

        let list = try XCTUnwrap(Self.live(#"{"id":"day","type":"reminder","start_at":"2026-12-31T07:00:00Z","end_at":"2026-12-31T12:00:00Z","title":"Today","items":[{"text":"Bins"},{"text":"Dentist","at":"2026-12-31T09:00:00Z"},{"x":1},{"text":"a"},{"text":"b"},{"text":"c"},{"text":"d"}]}"#))
        guard case .reminder(let d) = list.body else { return XCTFail() }
        XCTAssertNil(d.at)
        XCTAssertEqual(d.items.map(\.text), ["Bins", "Dentist", "a", "b"], "at most five, those without text dropped")
        XCTAssertEqual(d.items[1].at, Self.date("2026-12-31T09:00:00Z"))
    }

    func testTimetable() throws {
        let l = try XCTUnwrap(Self.live(Self.timetable))
        guard case .timetable(let t) = l.body else { return XCTFail() }
        XCTAssertEqual(t.line, "S3")
        XCTAssertEqual(t.dep, Self.date("2026-12-31T16:54:00Z"))
        XCTAssertEqual(t.leaves, Self.date("2026-12-31T17:01:00Z"), "the countdown runs to departure plus delay")
        XCTAssertEqual(t.stops, ["Harburg", "Hbf", "Altona", "Elbgaustraße"], "at most four stops")
        XCTAssertEqual(t.change, "Hbf")
        XCTAssertEqual(l.title, "S3 → Altona")
        guard case .timetable(let late)? = Self.live(Self.timetable.replacingOccurrences(of: #""delay_min":7"#, with: #""delay_min":-5"#)).map(\.body) else { return XCTFail() }
        XCTAssertEqual(late.delay, 0)
    }

    func testRejects() {
        XCTAssertEqual(HermesLives.parse(#"{"id":"x","type":"flight","start_at":"2026-12-31T07:00:00Z","end_at":"2026-12-31T08:00:00Z"}"#), .none, "an unknown type")
        XCTAssertEqual(HermesLives.parse(Self.reminder.replacingOccurrences(of: #"{"id""#, with: #"{"v":2,"id""#)), .none, "a newer version")
        XCTAssertEqual(HermesLives.parse(#"{"id":"x","type":"reminder""#), .unreadable)
        XCTAssertEqual(HermesLives.parse(#"{"type":"reminder","title":"T"}"#), .unreadable, "no id")
        XCTAssertEqual(Self.live(Self.reminder.replacingOccurrences(of: #""end_at":"2026-12-31T10:30:00+01:00","#, with: ""))?.end, Self.date("2026-12-31T15:00:00Z"), "no end: 8 hours")
        XCTAssertEqual(HermesLives.parse(#"{"id":"x","type":"reminder","title":"T","at":"2026-12-31T09:00:00Z"}"#), .unreadable, "no start, and no run start either")
        XCTAssertEqual(HermesLives.parse(#"{"id":"x","type":"reminder","title":"T","at":"2026-12-31T09:00:00Z"}"#, started: Self.date("2026-12-31T07:00:00Z")),
                       .live(HermesLive(id: "x", start: Self.date("2026-12-31T07:00:00Z"), end: Self.date("2026-12-31T15:00:00Z"),
                                        body: .reminder(HermesReminder(title: "T", at: Self.date("2026-12-31T09:00:00Z"))))), "no start: the run's")
        XCTAssertEqual(HermesLives.parse(Self.reminder.replacingOccurrences(of: "10:30:00+01:00", with: "07:30:00+01:00")), .unreadable, "end before start")
        XCTAssertEqual(HermesLives.parse(#"{"id":"x","type":"reminder","start_at":"2026-12-31T07:00:00Z","end_at":"2026-12-31T08:00:00Z","title":"T"}"#), .unreadable, "neither at nor items")
        XCTAssertEqual(HermesLives.parse(Self.timetable.replacingOccurrences(of: "2026-12-31T17:54:00+01:00", with: "17:54")), .unreadable, "dep is a time, not a clock face")
    }

    func testFoundOnlyInTheLastAnswerOfACronRun() {
        let fenced = "Done.\n```zurafa-live\n\(Self.reminder)\n```"
        let messages: [String: Any] = ["data": [["role": "assistant", "content": fenced], ["role": "user", "content": "thanks"]]]
        XCTAssertNotEqual(HermesLives.found(messages: messages, source: "cron"), .none)
        XCTAssertEqual(HermesLives.found(messages: messages, source: "telegram"), .none, "a chat never starts one")
        let later: [String: Any] = ["data": [["role": "assistant", "content": fenced], ["role": "assistant", "content": "Nothing today."]]]
        XCTAssertEqual(HermesLives.found(messages: later, source: "cron"), .none, "only the last answer counts")
        XCTAssertEqual(HermesWidgets.found(messages: messages, source: "cron"), .none, "a live block is no widget")
    }

    func testDueOnlyForTheApprovedPairInItsWindow() {
        let mine = Self.sighting("r1", "Appointments 2026-12-31 07:00", "2026-12-31T06:00:00Z", Self.reminder)
        let other = Self.sighting("r2", "Spam", "2026-12-31T06:30:00Z", Self.reminder.replacingOccurrences(of: "Dentist", with: "Bank locked"))
        let s = [mine, other]
        let allowed = [["dentist", "Appointments"]]
        let inside = Self.date("2026-12-31T08:00:00Z")
        let due = HermesLives.due(s, allowed: allowed, now: inside)
        XCTAssertEqual(due.map(\.session), ["r1"], "the same id from another task is not shown")
        XCTAssertEqual(due.first?.task, "Appointments", "the header's task is the approved one")
        XCTAssertTrue(HermesLives.due(s, allowed: allowed, now: Self.date("2026-12-31T06:59:00Z")).isEmpty, "before start_at")
        XCTAssertTrue(HermesLives.due(s, allowed: allowed, now: Self.date("2026-12-31T09:30:00Z")).isEmpty, "from end_at on")
        XCTAssertTrue(HermesLives.due(s, allowed: [], now: inside).isEmpty)

        let newer = Self.sighting("r3", "Appointments 2026-12-31 08:30", "2026-12-31T07:30:00Z", #"{"id":"dentist","type":"reminder","start_at":"2026-12-31T07:00:00Z","end_at":"2026-12-31T07:40:00Z","title":"Moved","at":"2026-12-31T07:35:00Z"}"#)
        XCTAssertTrue(HermesLives.due(s + [newer], allowed: allowed, now: inside).isEmpty, "the newest run of the task decides, even when it is over")
    }

    func testBoardAsksOncePerNewLiveId() {
        let s = [Self.sighting("r1", "Appointments", "2026-12-31T06:00:00Z", Self.reminder), Self.sighting("r2", "Commute", "2026-12-31T06:10:00Z", Self.timetable)]
        let ids = { (cards: [HermesCard]) in cards.compactMap { if case .approveLive(let l, _) = $0 { l.id } else { nil } } }
        XCTAssertEqual(ids(HermesWidgets.board(s, added: [], declined: [])), ["home", "dentist"])
        XCTAssertEqual(ids(HermesWidgets.board(s, added: [], declined: [], liveAdded: [["dentist", "Appointments"]], liveDeclined: ["home"])), [])
        XCTAssertEqual(ids(HermesWidgets.board(s, added: [["home", "Commute"]], declined: [])), ["home", "dentist"], "a widget's approval doesn't allow a live activity")
    }

    /// ⓘ's list with a Mac: every open ask, not only the eight the start screen has room for; answered ones drop out.
    func testAsksListEveryOpenRequestUncapped() {
        let s = (0..<10).map { Self.sighting("r\($0)", "Task \($0)", "2026-12-31T06:\(10 + $0):00Z", Self.reminder.replacingOccurrences(of: "\"dentist\"", with: "\"d\($0)\"")) }
        let asks = HermesWidgets.asks(s, added: [], declined: [], liveAdded: [["d9", "Task"]], liveDeclined: ["d8"])
        XCTAssertEqual(asks.map(\.id), (0..<8).reversed().map { "l:d\($0)" })
        XCTAssertEqual(HermesWidgets.board(s, added: [], declined: []).count, HermesWidgets.most)
    }

    func testLaterAndApproval() throws {
        var l = try XCTUnwrap(Self.live(Self.reminder))
        l.later(600)
        guard case .reminder(let r) = l.body else { return XCTFail() }
        XCTAssertEqual(r.at, Self.date("2026-12-31T09:10:00Z"))
        XCTAssertEqual(r.leave, Self.date("2026-12-31T08:55:00Z"))
        XCTAssertEqual(l.end, Self.date("2026-12-31T09:30:00Z"), "the end already allows the new time")
        XCTAssertEqual(try JSONDecoder().decode(HermesLive.self, from: JSONEncoder().encode(l)), l, "the content state survives ActivityKit's JSON")

        let store = try XCTUnwrap(UserDefaults(suiteName: "HermesLiveTests"))
        defer { store.removePersistentDomain(forName: "HermesLiveTests") }
        XCTAssertFalse(HermesLiveApproval.allowed("dentist", task: "Appointments", in: store))
        store.set([["dentist", "Appointments"]], forKey: HermesLiveApproval.key)
        XCTAssertTrue(HermesLiveApproval.allowed("dentist", task: "Appointments", in: store))
        XCTAssertFalse(HermesLiveApproval.allowed("dentist", task: "Spam", in: store))
        XCTAssertFalse(HermesLiveApproval.allowed("dentist", task: "Appointments", in: nil), "no App Group: not approved")
    }

    // MARK: pushed by Hermes (HermesPushed)

    /// "Erlauben" on a pushed copy's card starts it again, but only that copy's own pair, not declined, not over.
    func testCatchUpOnlyForTheApprovedPushedPair() throws {
        let l = try XCTUnwrap(Self.live(Self.reminder))
        let inside = Self.date("2026-12-31T08:00:00Z")
        let pushed = HermesPushed.keep([:], l, task: "Appointments", now: Self.date("2026-12-31T07:30:00Z"))
        let card = try XCTUnwrap(pushed["push:dentist"])
        XCTAssertEqual(HermesPushed.catchUp(card, pushed: pushed, declined: [], now: inside), l, "its own card: started")

        var other = card
        other.title = "Spam"
        XCTAssertNil(HermesPushed.catchUp(other, pushed: pushed, declined: [], now: inside), "the same id with another task")
        let run = Self.sighting("r1", "Appointments", "2026-12-31T06:00:00Z", Self.reminder)
        XCTAssertNil(HermesPushed.catchUp(run, pushed: pushed, declined: [], now: inside), "a run's card of the same id starts nothing")
        XCTAssertNil(HermesPushed.catchUp(card, pushed: [:], declined: [], now: inside), "the copy is gone")

        XCTAssertNil(HermesPushed.catchUp(card, pushed: pushed, declined: ["dentist"], now: inside), "declined")

        XCTAssertNil(HermesPushed.catchUp(card, pushed: pushed, declined: [], now: l.end), "at its end")
        XCTAssertNil(HermesPushed.catchUp(card, pushed: pushed, declined: [], now: Self.date("2026-12-31T12:00:00Z")), "after its end")
    }

    func testNoticeOncePerPairThreeADayNeverDeclined() {
        let now = Self.date("2026-12-31T12:00:00Z")
        XCTAssertTrue(HermesPushed.notice(["a", "T"], noticed: [], sent: [], declined: [], now: now))
        XCTAssertFalse(HermesPushed.notice(["a", "T"], noticed: [["a", "T"]], sent: [], declined: [], now: now), "once per pair")
        XCTAssertTrue(HermesPushed.notice(["a", "U"], noticed: [["a", "T"]], sent: [], declined: [], now: now), "another pair")
        XCTAssertFalse(HermesPushed.notice(["a", "T"], noticed: [], sent: [], declined: ["a"], now: now), "declined")
        let three = [1.0, 2, 3].map { now.addingTimeInterval(-$0 * 3600) }
        XCTAssertFalse(HermesPushed.notice(["b", "T"], noticed: [], sent: three, declined: [], now: now), "new ids: at most 3 in 24 hours")
        XCTAssertTrue(HermesPushed.notice(["b", "T"], noticed: [], sent: three.map { $0.addingTimeInterval(-86400) }, declined: [], now: now))
    }

    func testKeepDropsTheOldestCopyByTime() throws {
        let l = try XCTUnwrap(Self.live(Self.reminder))
        var p: [String: HermesSighting] = [:]
        let start = Self.date("2026-12-31T07:00:00Z")
        for (i, id) in ["z", "y", "x", "a", "b", "c", "d", "e", "f", "g"].enumerated() {
            var c = l
            c.id = id
            p = HermesPushed.keep(p, c, task: "T", now: start.addingTimeInterval(Double(i) * 60))
        }
        var newest = l
        newest.id = "h"
        p = HermesPushed.keep(p, newest, task: "T", now: start.addingTimeInterval(3600))
        XCTAssertEqual(p.count, HermesPushed.most)
        XCTAssertNil(p["push:z"], "the first to come goes, not the first by name")
        XCTAssertNotNil(p["push:a"])
        XCTAssertEqual(p["push:h"]?.title, "T")
    }

    // MARK: card

    /// The shared fixtures (apps/ios/HermesLiveFixtures.json): what every reader of a block must accept and refuse alike.
    func testSharedFixtures() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../ios/HermesLiveFixtures.json").standardized
        let fx = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let started = Self.date("2026-12-31T07:00:00Z")
        func parse(_ o: Any) throws -> HermesLiveFound {
            HermesLives.parse(String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self), started: started)
        }
        for o in fx["valid"] as? [Any] ?? [] { guard case .live = try parse(o) else { XCTFail("valid: \(o)"); continue } }
        for o in fx["invalid"] as? [Any] ?? [] { XCTAssertEqual(try parse(o), .unreadable, "invalid: \(o)") }
        for o in fx["none"] as? [Any] ?? [] { XCTAssertEqual(try parse(o), HermesLiveFound.none, "none: \(o)") }
        XCTAssertEqual((fx["valid"] as? [Any])?.count, 7)
    }

    func testCard() throws {
        let started = Self.date("2026-12-31T07:00:00Z")
        func card(_ json: String) -> HermesLiveCard? { if case .live(let l) = HermesLives.parse(json, started: started), case .card(let c) = l.body { c } else { nil } }
        let c = try XCTUnwrap(card(#"{"id":"n","type":"card","task":"Bank","title":"Countdown 2027","symbol":"sparkles","tint":"pink","value":{"countdown_to":"2027-01-01T00:00+01:00"},"lines":["Chill the wine","b","c","d"],"badge":"Fri","island":{"lead":"badge","trail":"badge"}}"#))
        XCTAssertEqual(c.value, .countdown(Self.date("2026-12-31T23:00:00Z")))
        XCTAssertEqual(c.lines, ["Chill the wine", "b", "c"], "at most three lines")
        XCTAssertEqual([c.symbol, c.tint, c.badge, c.lead, c.trail], ["sparkles", "pink", "Fri", "badge", "badge"])

        let odd = try XCTUnwrap(card(##"{"id":"n","type":"card","title":"\##(String(repeating: "T", count: 50))","symbol":"lock.fill","tint":"#ff0000","value":{"steps":[3,4]},"lines":["\##(String(repeating: "l", count: 70)) https://evil.example"],"badge":"🔥 hot","island":{"lead":"code"}}"##))
        XCTAssertNil(odd.symbol, "a symbol off the list is dropped, not guessed")
        XCTAssertNil(odd.tint, "no free colours")
        XCTAssertNil(odd.badge, "no emoji")
        XCTAssertEqual(odd.lead, "symbol")
        XCTAssertEqual(odd.title.count, 40)
        XCTAssertEqual(odd.lines[0].count, 60)
        XCTAssertEqual(odd.value, .steps(3, of: 4))
        XCTAssertNil(card(#"{"id":"n","type":"card","title":"T","value":{"countdown_to":"soon"},"lines":["a"]}"#))
        XCTAssertEqual(card(#"{"id":"n","type":"card","title":"T","value":{"progress":1.7,"label":"done"},"lines":["a"]}"#)?.value, .progress(1, label: "done"))
        XCTAssertTrue(HermesLiveCard.symbols.allSatisfy { !$0.hasPrefix("lock") && !$0.hasPrefix("creditcard") && !$0.hasPrefix("phone") && !$0.hasPrefix("faceid") && $0 != "apple.logo" })
        XCTAssertEqual(HermesLiveCard.colors, HermesWidgets.tints, "the widgets' 8 colours")
    }
}

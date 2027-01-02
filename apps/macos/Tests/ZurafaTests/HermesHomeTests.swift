import XCTest
@testable import Zurafa

/// Hermes' tasks and runs (HermesTasks.swift), the start screen's widgets and which screen shows (HermesWidgets.swift,
/// linked into this target from apps/ios): fake data only, no network.
final class HermesHomeTests: XCTestCase {
    static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return c
    }()
    static let now = ISO8601DateFormatter().date(from: "2026-12-30T08:00:00Z")! // 09:00 in Berlin

    // MARK: Tasks

    static let rawJobs: [String: Any] = ["jobs": [
        ["id": "j1", "name": "Mails today", "prompt": "Sum up today's mail", "schedule": ["kind": "cron", "expr": "0 7 * * *", "display": "daily 07:00"],
         "schedule_display": "every day 07:00", "timezone": "Europe/Berlin", "enabled": true, "state": "scheduled",
         "next_run_at": "2026-12-31T06:00:00Z", "last_run_at": "2026-12-30T06:00:05Z", "last_status": "ok", "failure_streak": 0,
         "deliver": "telegram:12345", "latest_execution": ["status": "ok", "started_at": "2026-12-30T06:00:00Z"]],
        ["id": "j2", "name": "Server check", "schedule": ["expr": "0 */6 * * *"], "enabled": true, "state": "scheduled",
         "next_run_at": 1798704000, "last_run_at": 1798682400, "last_status": "error", "last_error": "backup failed", "failure_streak": 2],
        ["id": "j3", "name": "Weekly report", "schedule_display": "Mon 09:00", "enabled": false, "state": "paused", "next_run_at": "2026-12-30T08:30:00Z"],
        ["name": "no id"],
    ]]

    func testJobsReadWhatHermesGives() {
        let jobs = HermesTasks.jobs(Self.rawJobs)
        XCTAssertEqual(jobs.map(\.id), ["j1", "j2", "j3"], "a job without an id is left out")
        XCTAssertEqual(jobs[0].schedule, "every day 07:00")
        XCTAssertEqual(jobs[1].schedule, "0 */6 * * *")
        XCTAssertEqual(jobs.map(\.health), [.ok, .error, .paused])
        XCTAssertEqual(jobs[0].target, "Telegram")
        XCTAssertNil(jobs[1].target)
        XCTAssertEqual(jobs[1].next, Date(timeIntervalSince1970: 1798704000))
        XCTAssertEqual(HermesTasks.jobs(Self.rawJobs["jobs"]).count, 3, "the daemon's bare list reads the same")
    }

    func testPillCountsTasksAndNamesTheNextActiveRun() {
        let jobs = HermesTasks.jobs(Self.rawJobs)
        // The paused report's 09:30 doesn't count; the server check at 1798704000 (2026-12-31 08:00 Berlin) is after 07:00.
        XCTAssertEqual(HermesTasks.pill(jobs, now: Self.now, calendar: Self.utc), "⏰ 3 tasks · next Thu 07:00")
        XCTAssertEqual(HermesTasks.pill(Array(jobs.prefix(1)), now: Self.now.addingTimeInterval(20 * 3600), calendar: Self.utc), "⏰ 1 task · next 07:00")
        XCTAssertNil(HermesTasks.pill([], now: Self.now))
        let groups = HermesTasks.groups(jobs)
        XCTAssertEqual(groups.active.map(\.id), ["j1", "j2"])
        XCTAssertEqual(groups.paused.map(\.id), ["j3"])
    }

    func testARunIsProbablyFromATaskOnlyWithItsExactNameAndANearStart() {
        let jobs = HermesTasks.jobs(Self.rawJobs)
        let at = { (s: String) in HermesTasks.date(s) }
        let both = HermesRun(id: "r1", title: "Mails today · 30 Dec", started: at("2026-12-30T06:01:00Z"))
        XCTAssertEqual(HermesTasks.origin(of: both, in: jobs)?.id, "j1")
        XCTAssertNil(HermesTasks.origin(of: HermesRun(id: "r2", title: "Mails today", started: at("2026-12-29T06:00:00Z")), in: jobs), "name but not the time")
        XCTAssertNil(HermesTasks.origin(of: HermesRun(id: "r3", title: "mails Today", started: at("2026-12-30T06:00:00Z")), in: jobs), "not the exact name")
        XCTAssertNil(HermesTasks.origin(of: HermesRun(id: "r4", title: "Something", started: at("2026-12-30T06:00:00Z")), in: jobs), "the time but not the name")
        XCTAssertNil(HermesTasks.origin(of: HermesRun(id: "r5", title: "Mails today", started: nil), in: jobs))
        var twin = jobs[0]
        twin.id = "j9"
        XCTAssertNil(HermesTasks.origin(of: both, in: jobs + [twin]), "two tasks fit: unassigned")
    }

    func testAnOlderRunWithTheExactNameIsAnEarlierRun() {
        let jobs = HermesTasks.jobs(Self.rawJobs)
        let old = HermesRun(id: "r2", title: "Mails today", started: HermesTasks.date("2026-12-29T06:00:00Z"))
        XCTAssertNil(HermesTasks.origin(of: old, in: jobs))
        XCTAssertEqual(HermesTasks.earlier(of: old, in: jobs)?.id, "j1")
        XCTAssertEqual(HermesTasks.provenance(of: old, in: jobs), "Earlier run of Mails today")
        let now = HermesRun(id: "r1", title: "Mails today", started: HermesTasks.date("2026-12-30T06:01:00Z"))
        XCTAssertNil(HermesTasks.earlier(of: now, in: jobs), "the probable run isn't an earlier one")
        XCTAssertEqual(HermesTasks.provenance(of: now, in: jobs), "Probably from Mails today")
        XCTAssertNil(HermesTasks.earlier(of: HermesRun(id: "r3", title: "mails today", started: nil), in: jobs), "not the exact name")
        XCTAssertEqual(HermesTasks.provenance(of: HermesRun(id: "r4", title: "Other", started: nil), in: jobs), "Not assigned to a task")
    }

    func testARunChatShowsTheWidgetApartNotAsRawJSON() throws {
        let lines = [#"{"kind":"mode","mode":"full"}"#, #"{"id":"u","kind":"user","text":"go"}"#,
                     try String(decoding: JSONSerialization.data(withJSONObject: ["kind": "assistant", "id": "a", "text": Self.fenced(Self.stat)]), as: UTF8.self)]
        let (shown, widget, _) = HermesTasks.runLines(lines)
        XCTAssertEqual(widget, Self.stat)
        XCTAssertEqual(Array(shown.prefix(2)), Array(lines.prefix(2)))
        let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(shown[2].utf8)) as? [String: Any])
        XCTAssertEqual(answer["text"] as? String, "Done.")
        XCTAssertEqual(answer["id"] as? String, "a")
        XCTAssertEqual(HermesTasks.stripWidget("Hi\n```zurafa-widget\n{}").widget, nil, "unclosed stays text")
        XCTAssertEqual(HermesTasks.stripWidget("Hi\n```zurafa-widget\n{}").text, "Hi\n```zurafa-widget\n{}")
        XCTAssertNil(HermesTasks.runLines([#"{"kind":"assistant","text":"plain"}"#]).widget)
        XCTAssertNil(HermesTasks.runLines([#"{"kind":"assistant","text":"plain"}"#]).live)
    }

    func testARunChatFoldsTheLiveBlockToo() throws {
        let live = #"{"id":"dentist","type":"reminder","title":"Dentist","at":"2026-12-31T09:00:00Z"}"#
        let text = "Done.\n```zurafa-live\n\(live)\n```\n```zurafa-widget\n\(Self.stat)\n```"
        let (shown, widget, block) = HermesTasks.runLines([try String(decoding: JSONSerialization.data(withJSONObject: ["kind": "assistant", "text": text]), as: UTF8.self)])
        XCTAssertEqual(block, live)
        XCTAssertEqual(widget, Self.stat)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(shown[0].utf8)) as? [String: Any])?["text"] as? String, "Done.")
    }

    func testRunsAreCronSessionsNewestFirst() {
        let runs = HermesTasks.runs(["data": [
            ["id": "c1", "source": "cron", "title": "Mails today", "started_at": 1798610000],
            ["id": "a1", "source": "api_server", "title": "A chat", "started_at": 1798620000],
            ["id": "c2", "source": "cron", "title": NSNull(), "preview": "Server check", "started_at": "2026-12-30T07:00:00Z"],
        ]])
        XCTAssertEqual(runs.map(\.id), ["c2", "c1"])
        XCTAssertEqual(runs[0].title, "Server check")
    }

    // MARK: Widgets

    static func cron(_ messages: [[String: Any]]) -> HermesFound { HermesWidgets.found(messages: ["data": messages], source: "cron") }
    static func answer(_ text: String) -> [String: Any] { ["role": "assistant", "content": text] }
    static func fenced(_ json: String) -> String { "Done.\n```zurafa-widget\n\(json)\n```" }
    static let stat = #"{"v":1,"id":"mails","type":"stat","title":"Mails today","value":"3","caption":"3 important","tint":"orange","ask":"Show me the invoice"}"#

    func testEachTypeReads() throws {
        guard case .widget(let s) = HermesWidgets.parse(Self.stat) else { return XCTFail() }
        XCTAssertEqual([s.id, s.title, s.value, s.caption, s.tint, s.ask], ["mails", "Mails today", "3", "3 important", "orange", "Show me the invoice"])
        XCTAssertEqual(s.staleAfter, 36 * 3600, "36 h unless it says")
        guard case .widget(let l) = HermesWidgets.parse(#"{"v":1,"id":"l","type":"list","title":"T","items":[{"text":"a","state":"warn"},{"text":"b","state":"bogus"},{"x":1},{"text":"c"},{"text":"d"},{"text":"e"},{"text":"f"}],"stale_after":"2d"}"#)
        else { return XCTFail() }
        XCTAssertEqual(l.items.map(\.text), ["a", "b", "c", "d"], "at most five items, those without text left out")
        XCTAssertEqual(l.items.map(\.state), ["warn", nil, nil, nil])
        XCTAssertEqual(l.staleAfter, 2 * 86400)
        guard case .widget(let n) = HermesWidgets.parse(#"{"id":"n","type":"note","title":"Note","text":"Buy milk","unknown":{"deep":true}}"#) else { return XCTFail() }
        XCTAssertEqual(n.text, "Buy milk", "unknown fields are skipped")
        guard case .widget(let p) = HermesWidgets.parse(#"{"v":1,"id":"p","type":"progress","title":"Runs","value":1.7,"tint":"magenta"}"#) else { return XCTFail() }
        XCTAssertEqual(p.progress, 1)
        XCTAssertNil(p.tint, "only the eight avatar colours")
    }

    func testLongTextIsCappedAndUnknownTypesSkipped() {
        let long = String(repeating: "x", count: 500)
        guard case .widget(let w) = HermesWidgets.parse(#"{"v":1,"id":"n","type":"note","title":"\#(long)","text":"\#(long)","caption":"\#(long)","ask":"\#(long)"}"#) else { return XCTFail() }
        XCTAssertEqual([w.title.count, w.text?.count, w.caption?.count, w.ask?.count], [40, 280, 80, 200])
        XCTAssertEqual(HermesWidgets.parse(#"{"v":1,"id":"x","type":"chart","title":"T"}"#), HermesFound.none)
        XCTAssertEqual(HermesWidgets.parse(#"{"v":2,"id":"x","type":"stat","value":"1"}"#), HermesFound.none, "a newer version")
    }

    func testBrokenJSONIsUnreadable() {
        XCTAssertEqual(HermesWidgets.parse(#"{"v":1,"id":"x","type":"stat","#), .unreadable)
        XCTAssertEqual(HermesWidgets.parse(#"{"v":1,"type":"stat","value":"1"}"#), .unreadable, "no id")
        XCTAssertEqual(HermesWidgets.parse(#"{"v":1,"id":"x","type":"progress","value":"half"}"#), .unreadable)
        XCTAssertEqual(Self.cron([Self.answer(Self.fenced("{nope"))]), .unreadable)
    }

    func testHTMLLinksAndAddressesBecomePlainText() {
        guard case .widget(let w) = HermesWidgets.parse(#"{"v":1,"id":"n","type":"note","title":"<b>Hi</b>","text":"See [the invoice](https://evil.example/x) <script>alert(1)</script> or www.evil.example and ![img](http://x/y.png) file:///etc"}"#)
        else { return XCTFail() }
        XCTAssertEqual(w.title, "Hi")
        XCTAssertEqual(w.text, "See the invoice alert(1) or … and img …")
        XCTAssertFalse(w.text!.contains("://"))
    }

    func testOnlyTheLastBlockOfTheLastAnswerOfACronRunCounts() {
        let other = #"{"v":1,"id":"other","type":"stat","title":"O","value":"9"}"#
        // Not a cron session: a chat never makes a widget.
        XCTAssertEqual(HermesWidgets.found(messages: ["data": [Self.answer(Self.fenced(Self.stat))]], source: "api_server"), HermesFound.none)
        XCTAssertEqual(HermesWidgets.found(messages: ["data": [Self.answer(Self.fenced(Self.stat))]], source: nil), HermesFound.none)
        // A block in an earlier message, or in tool output, is ignored.
        XCTAssertEqual(Self.cron([Self.answer(Self.fenced(Self.stat)), ["role": "user", "content": "go on"], Self.answer("Nothing new.")]), HermesFound.none)
        XCTAssertEqual(Self.cron([Self.answer("Let me look."), ["role": "tool", "content": Self.fenced(other)], Self.answer("Done.")]), HermesFound.none)
        // With two blocks, the last one.
        guard case .widget(let w) = Self.cron([Self.answer(Self.fenced(other) + "\n" + Self.fenced(Self.stat))]) else { return XCTFail() }
        XCTAssertEqual(w.id, "mails")
        // A block that isn't ours, or isn't closed, is none.
        XCTAssertEqual(Self.cron([Self.answer("```json\n\(Self.stat)\n```")]), HermesFound.none)
        XCTAssertEqual(Self.cron([Self.answer("```zurafa-widget\n\(Self.stat)")]), HermesFound.none)
    }

    static func seen(_ session: String, _ json: String, hoursAgo: Double, title: String = "Mails today 30.12.2026") -> HermesSighting {
        HermesSighting(session: session, title: title, started: now.addingTimeInterval(-hoursAgo * 3600), found: HermesWidgets.parse(json))
    }

    static let mails = ["mails", "Mails today"], bank = ["bank", "Inbox digest"]

    func testAnAddedWidgetIsFilledOnlyByItsOwnTask() {
        // Another task (or a job echoing injected text) ends with the added id: it neither fills nor replaces the card.
        let spoof = #"{"v":1,"id":"mails","type":"stat","title":"Mails today","value":"Call +1 555"}"#
        let sightings = [Self.seen("s1", Self.stat, hoursAgo: 3), Self.seen("s9", spoof, hoursAgo: 1, title: "Inbox digest 30.12.2026")]
        let board = HermesWidgets.board(sightings, added: [Self.mails], declined: [], now: Self.now)
        XCTAssertEqual(board.map(\.id), ["w:mails"], "no Add? card either: the id is taken")
        guard case .widget(let w, let from, _) = board[0] else { return XCTFail() }
        XCTAssertEqual([w.value, from.session], ["3", "s1"])
        // Only the other task's runs: no card at all.
        XCTAssertEqual(HermesWidgets.board([sightings[1]], added: [Self.mails], declined: [], now: Self.now).map(\.id), [])
        // The approval holds the task's name without the run's date, so tomorrow's run still fits.
        XCTAssertEqual(HermesWidgets.name("Mails today · 30.12.2026 07:00"), "Mails today")
        XCTAssertEqual(HermesWidgets.name("Cron: Mails today 2026-12-31T07:00:00Z"), "Cron: Mails today")
        let tomorrow = Self.seen("s2", #"{"v":1,"id":"mails","type":"stat","title":"Mails today","value":"7"}"#, hoursAgo: 0.1, title: "Mails today · 31.12.2026 07:00")
        guard case .widget(let t, _, _) = HermesWidgets.board(sightings + [tomorrow], added: [Self.mails], declined: [], now: Self.now)[0] else { return XCTFail() }
        XCTAssertEqual(t.value, "7")
        XCTAssertEqual(HermesWidgets.board(sightings, added: [["mails"]], declined: [], now: Self.now).map(\.id), ["a:mails"], "an approval without a task name fills nothing: it asks again")
    }

    func testAnUnknownIdOnlyAsksAndNeverTakesAnAddedOnesPlace() {
        let fake = #"{"v":1,"id":"bank","type":"stat","title":"Bank","value":"Call +1 555"}"#
        let spoof = #"{"v":1,"id":"mails","type":"stat","title":"Mails today","value":"999"}"#
        let sightings = [Self.seen("s1", Self.stat, hoursAgo: 3), Self.seen("s2", fake, hoursAgo: 1, title: "Inbox digest"), Self.seen("s0", spoof, hoursAgo: 30)]
        // Nothing added: only "Add?" cards, never a widget.
        let fresh = HermesWidgets.board(sightings, added: [], declined: [], now: Self.now)
        XCTAssertEqual(fresh.map(\.id), ["a:bank", "a:mails"])
        // Added: the newest run of the id wins, the unknown id still only asks, after it.
        let board = HermesWidgets.board(sightings, added: [Self.mails], declined: [], now: Self.now)
        XCTAssertEqual(board.map(\.id), ["w:mails", "a:bank"])
        guard case .widget(let w, let from, let stale) = board[0] else { return XCTFail() }
        XCTAssertEqual([w.value, from.session], ["3", "s1"])
        XCTAssertFalse(stale)
        // Declined: asks no more.
        XCTAssertEqual(HermesWidgets.board(sightings, added: [Self.mails], declined: ["bank"], now: Self.now).map(\.id), ["w:mails"])
        // A newer run of the added id wins; the order of added ids holds.
        let newer = sightings + [Self.seen("s3", #"{"v":1,"id":"mails","type":"stat","title":"Mails today","value":"5"}"#, hoursAgo: 0.5)]
        guard case .widget(let n, _, _) = HermesWidgets.board(newer, added: [Self.mails, Self.bank], declined: [], now: Self.now)[0] else { return XCTFail() }
        XCTAssertEqual(n.value, "5")
        XCTAssertEqual(HermesWidgets.board(newer, added: [Self.bank, Self.mails], declined: [], now: Self.now).map(\.id), ["w:bank", "w:mails"])
    }

    func testStaleAfterItsAgeAndUnreadableOnlyForTheNewestRunOfATask() {
        let old = HermesWidgets.board([Self.seen("s1", Self.stat, hoursAgo: 40)], added: [Self.mails], declined: [], now: Self.now)
        guard case .widget(_, _, let stale) = old[0] else { return XCTFail() }
        XCTAssertTrue(stale, "older than 36 h")
        let broken = [Self.seen("s1", Self.stat, hoursAgo: 30), Self.seen("s2", "{oops", hoursAgo: 2, title: "Mails today 31.12.2026"), Self.seen("s0", "{old", hoursAgo: 50)]
        XCTAssertEqual(HermesWidgets.board(broken, added: [Self.mails], declined: [], now: Self.now).map(\.id), ["w:mails", "u:s2"])
        let fixed = broken + [Self.seen("s3", Self.stat, hoursAgo: 1, title: "Mails today 01.01.2027")]
        XCTAssertEqual(HermesWidgets.board(fixed, added: [Self.mails], declined: [], now: Self.now).map(\.id), ["w:mails"], "a newer good run")
        let many = (0..<12).map { Self.seen("s\($0)", #"{"v":1,"id":"w\#($0)","type":"stat","title":"W","value":"1"}"#, hoursAgo: Double($0), title: "Task \($0)") }
        XCTAssertEqual(HermesWidgets.board(many, added: [], declined: [], now: Self.now).count, 8, "at most eight")
    }

    // MARK: Which screen

    func testTheTable() {
        typealias S = HermesHomeSwitch
        XCTAssertEqual(S.target(mac: true, hermes: true, key: true), .normal)
        XCTAssertEqual(S.target(mac: true, hermes: false, key: true), .normal)
        XCTAssertEqual(S.target(mac: false, hermes: true, key: true), .hermes)
        XCTAssertEqual(S.target(mac: false, hermes: false, key: true), .offline)
        XCTAssertEqual(S.target(mac: false, hermes: false, key: false), .normal, "no key here: not set up, not unreachable")
        XCTAssertEqual(S.target(mac: false, hermes: true, key: false), .normal)
    }

    func testColdStartOpensWhereItWasAndSwitchesOnlyAfterTenSteadySeconds() {
        let t0 = Self.now
        var s = HermesHomeSwitch(last: .hermes, key: true)
        XCTAssertEqual(s.shown, .hermes, "no waiting for either check")
        XCTAssertEqual(HermesHomeSwitch(last: .hermes, key: false).shown, .normal)
        // Hermes doesn't answer: greyed out only after 10 s of that.
        s.update(mac: false, hermes: false, key: true, held: false, now: t0)
        s.update(mac: false, hermes: false, key: true, held: false, now: t0.addingTimeInterval(9))
        XCTAssertEqual(s.shown, .hermes)
        s.update(mac: false, hermes: true, key: true, held: false, now: t0.addingTimeInterval(9.5))
        s.update(mac: false, hermes: false, key: true, held: false, now: t0.addingTimeInterval(12))
        XCTAssertEqual(s.shown, .hermes, "a flicker starts the 10 s again")
        s.update(mac: false, hermes: false, key: true, held: false, now: t0.addingTimeInterval(22))
        XCTAssertEqual(s.shown, .offline)
    }

    func testNeverLeavesAnOpenChatAndAReturningMacOnlyRaisesABanner() {
        let t0 = Self.now
        var s = HermesHomeSwitch(last: .normal, key: true)
        s.update(mac: false, hermes: true, key: true, held: true, now: t0)
        s.update(mac: false, hermes: true, key: true, held: true, now: t0.addingTimeInterval(60))
        XCTAssertEqual(s.shown, .normal, "a chat, sheet or typing is open")
        s.update(mac: false, hermes: true, key: true, held: false, now: t0.addingTimeInterval(61))
        XCTAssertEqual(s.shown, .hermes)
        XCTAssertEqual(s.saved, .hermes)
        s.update(mac: true, hermes: true, key: true, held: false, now: t0.addingTimeInterval(200))
        XCTAssertEqual(s.shown, .hermes, "no switch back by itself")
        XCTAssertTrue(s.macBack)
        XCTAssertEqual(s.saved, .normal, "the next launch opens the normal app")
        s.openZurafa()
        XCTAssertEqual(s.shown, .normal)
        XCTAssertFalse(s.macBack)
        // The key removed: the normal app at once.
        var k = HermesHomeSwitch(last: .offline, key: true)
        k.update(mac: false, hermes: false, key: false, held: true, now: t0)
        XCTAssertEqual(k.shown, .normal)
    }

    /// The sessions' Hermes button: Hermes only when opened and the direct connection is set up; only Hermes in reach always shows it.
    func testHomeSidePicksTheStartScreen() {
        typealias S = HermesHomeSwitch
        XCTAssertFalse(S.showsHermes(.normal, side: .mac, key: true))
        XCTAssertTrue(S.showsHermes(.normal, side: .hermes, key: true), "Mac connected, Hermes picked")
        XCTAssertFalse(S.showsHermes(.normal, side: .hermes, key: false), "no key here: the start screen would stay empty")
        XCTAssertTrue(S.showsHermes(.hermes, side: .mac, key: true), "only Hermes in reach")
        XCTAssertTrue(S.showsHermes(.offline, side: .mac, key: true))
    }

    // MARK: The iPhone's sources

    /// A widget's `ask` only ever fills the draft: the grid's one callback sets the draft, and no line that reads `ask`
    /// sends anything. Nothing in Hermes is changed either: the iPhone's task and widget code only GETs.
    func testAskIsNeverSentAndTasksAreOnlyRead() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../ios/ZurafaMobile").standardized
        let home = try String(contentsOf: dir.appendingPathComponent("HermesHome.swift"), encoding: .utf8)
        XCTAssertTrue(home.contains("HermesWidgetGrid(cards: home.cards, ask: { draft = $0; composing = true })"))
        XCTAssertEqual(home.components(separatedBy: "HermesWidgetGrid(cards:").count - 1, 1)
        for line in home.split(separator: "\n") where line.range(of: #"(?<![A-Za-z])ask(?![A-Za-z])"#, options: .regularExpression) != nil {
            XCTAssertFalse(line.contains("send(") || line.contains(".send") || line.contains("HermesDirect"), String(line))
        }
        let direct = try String(contentsOf: dir.appendingPathComponent("HermesDirect.swift"), encoding: .utf8)
        let reads = direct.components(separatedBy: "// MARK: Tasks, runs and health")[1].components(separatedBy: "// MARK: Settings")[0]
        XCTAssertFalse(["\"POST\"", "\"PUT\"", "\"DELETE\"", "\"PATCH\""].contains { reads.contains($0) }, "tasks, runs and health only GET")
        let tasks = try String(contentsOf: dir.appendingPathComponent("HermesTasksView.swift"), encoding: .utf8)
        for call in ["ui.hermes.pause", "ui.hermes.resume", "ui.hermes.trigger", "ui.hermes.delete", "\"POST\"", "\"DELETE\""] {
            XCTAssertFalse(tasks.contains(call), "the task screens change nothing: \(call)")
        }
    }
}

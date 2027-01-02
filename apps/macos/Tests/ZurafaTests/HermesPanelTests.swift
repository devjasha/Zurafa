import AgentChat
import AppKit
import SwiftUI
import XCTest
@testable import Zurafa

/// The Hermes panel's header status and footer route.
@MainActor final class HermesPanelTests: XCTestCase {
    func testRouteNamesTheHostsFirstLabelAndTheVersion() {
        XCTAssertEqual(HermesChat.hostLabel("https://stuart-1.tail1234.ts.net:8642"), "stuart-1")
        XCTAssertEqual(HermesChat.hostLabel("http://127.0.0.1:8642"), "127.0.0.1")
        XCTAssertEqual(HermesChat.hostLabel("http://[fd7a:115c:a1e0::1]:8642"), "[fd7a:115c:a1e0::1]")
        XCTAssertEqual(HermesChat.hostLabel("http://localhost:8642"), "localhost")
        XCTAssertNil(HermesChat.hostLabel(""))
        XCTAssertNil(HermesChat.hostLabel(nil))
        XCTAssertEqual(HermesChat.route(host: "stuart-1", version: "0.23.1"), "Direkt · stuart-1 · Hermes 0.23.1")
        XCTAssertEqual(HermesChat.route(host: nil, version: nil), "Direkt")
    }

    func testUnreachableOnlyForWantOfHermes() {
        XCTAssertEqual(HermesChat.status(busy: false, problems: [nil, nil]), "bereit")
        XCTAssertEqual(HermesChat.status(busy: true, problems: [nil]), "antwortet")
        XCTAssertEqual(HermesChat.status(busy: true, problems: ["Hermes unter http://x nicht erreichbar. Läuft `hermes gateway` mit API_SERVER_ENABLED=true?"]), "nicht erreichbar")
        XCTAssertEqual(HermesChat.status(busy: false, problems: [nil, "Hermes ist nicht verbunden. Richte es unter Einstellungen → Hermes ein."]), "nicht erreichbar")
        XCTAssertEqual(HermesChat.status(busy: false, problems: ["Cannot reach Hermes at http://x."]), "nicht erreichbar", "an older daemon")
        XCTAssertEqual(HermesChat.status(busy: false, problems: ["daemon not connected"]), "nicht erreichbar")
        XCTAssertEqual(HermesChat.status(busy: false, problems: ["Image too large"]), "bereit")
    }

    func testDaemonJSONReachesTheSharedRules() throws {
        let reply = try JSONDecoder().decode(Msg.self, from: HermesShotTests.reply(["type": "ui.hermes.jobs", "jobs": HermesShotTests.jobs]))
        let jobs = HermesTasks.jobs(HermesChat.plain(reply.jobs))
        XCTAssertEqual(jobs.map(\.name), ["Mails today", "Server check", "Weekly report"])
        XCTAssertEqual(jobs[1].streak, 2)
        XCTAssertEqual(jobs[1].health, .error)
        XCTAssertNotNil(jobs[0].next)
        XCTAssertNil(HermesChat.plain(nil))
    }
}

/// Off-screen shots of the Hermes panel (chat, a task, a run), light and dark, when ZURAFA_SHOTS names a folder.
/// Every request goes to a fake `read`: nothing reaches the daemon or Hermes.
@MainActor final class HermesShotTests: XCTestCase {
    static let now = Date()
    static func iso(_ offset: TimeInterval) -> String { ISO8601DateFormatter().string(from: now.addingTimeInterval(offset)) }
    /// Today at `hour`, as epoch seconds.
    static func today(_ hour: Int, plus days: Int = 0) -> Double {
        let day = Calendar.current.date(byAdding: .day, value: days, to: Calendar.current.startOfDay(for: now))!
        return Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: day)!.timeIntervalSince1970
    }

    static var jobs: [[String: Any]] {
        [
            ["id": "mails", "name": "Mails today", "prompt": "Read my inbox from the last 24 hours. Summarise what needs an answer today, what has a deadline this week, and what is only news.\nLeave out newsletters, but count them.\nEnd with a zurafa-widget block of type list, id mails, with at most five items.\nKeep it short: I read this on my phone over breakfast.",
             "schedule": ["kind": "cron", "expr": "0 7 * * *", "display": "Daily at 07:00"], "schedule_display": "Daily at 07:00", "timezone": "Europe/Berlin",
             "enabled": true, "state": "scheduled", "next_run_at": today(7, plus: 1), "last_run_at": today(7), "last_status": "ok", "failure_streak": 0, "deliver": "telegram:123"],
            ["id": "server", "name": "Server check", "prompt": "Check that the backup server answers and that last night's backup finished.",
             "schedule": ["kind": "interval", "expr": "every 6h", "display": "Every 6 hours"], "timezone": "Europe/Berlin",
             "enabled": true, "state": "scheduled", "next_run_at": iso(2 * 3600), "last_run_at": iso(-4 * 3600), "last_status": "error",
             "last_error": "ssh: connect to host backup.local port 22: Connection refused", "failure_streak": 2, "deliver": "local"],
            ["id": "weekly", "name": "Weekly report", "prompt": "Write my weekly report from this week's notes.",
             "schedule_display": "Fridays at 16:00", "timezone": "Europe/Berlin", "enabled": false, "state": "paused",
             "last_run_at": today(16, plus: -5), "last_status": "ok", "failure_streak": 0],
        ]
    }
    static var runs: [[String: Any]] {
        [
            ["id": "r-mails", "source": "cron", "title": "Mails today", "started_at": today(7) + 20],
            ["id": "r-server", "source": "cron", "title": "Server check", "started_at": now.addingTimeInterval(-4 * 3600 + 30).timeIntervalSince1970],
            ["id": "r-other", "source": "cron", "title": "Tidy the downloads folder", "started_at": today(22, plus: -1)],
            ["id": "r-mails-1", "source": "cron", "title": "Mails today", "started_at": today(7, plus: -1) + 15],
        ]
    }
    static let chatLines = [
        #"{"kind":"mode","mode":"full"}"#,
        #"{"kind":"user","id":"u1","text":"It's raining all Saturday in Hamburg. What could we do with two kids, six and nine?","at":"2026-12-30T09:10:00Z"}"#,
        #"{"kind":"assistant","id":"a1","text":"A rainy Saturday in Hamburg has plenty indoors:\n\n- **Miniatur Wunderland**: book a slot, it fills up by ten.\n- **Internationales Maritimes Museum**: the ship models keep a nine-year-old busy for hours.\n- **Swimming at the Bäderland Festland**: wave pool and slides.\n\nWant me to check opening times and put the tickets on your list?","at":"2026-12-30T09:10:30Z"}"#,
        #"{"kind":"user","id":"u2","text":"Wunderland sounds good. Check the slots for the afternoon.","at":"2026-12-30T09:12:00Z"}"#,
        #"{"kind":"assistant","id":"a2","text":"There are free slots at 14:00 and 15:30. The 14:00 one leaves time for lunch at the Speicherstadt first.","at":"2026-12-30T09:12:40Z"}"#,
    ]
    static let runLines = [
        #"{"kind":"mode","mode":"full"}"#,
        #"{"kind":"user","id":"u1","text":"Read my inbox from the last 24 hours. Summarise what needs an answer today, what has a deadline this week, and what is only news.","at":"2026-12-30T06:00:20Z"}"#,
        #"{"kind":"assistant","id":"a1","text":"**Needs an answer today**\n- Your landlord asks when the plumber can come in.\n\n**Deadline this week**\n- Invoice from the electrician, due 5 Jan.\n\n**News**\n- The meeting on Thursday moved to Friday.\n\n14 newsletters, nothing urgent.\n```zurafa-widget\n{\"v\":1,\"id\":\"mails\",\"type\":\"list\",\"title\":\"Mails today\",\"items\":[{\"text\":\"Invoice due 5 Jan\",\"state\":\"warn\"}],\"tint\":\"orange\"}\n```","at":"2026-12-30T06:01:05Z"}"#,
    ]

    static func reply(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }

    static func feed() -> PaneFeed {
        let feed = PaneFeed()
        feed.read = { request in
            let type = request["type"]?.string ?? ""
            let object: [String: Any] = switch type {
            case "ui.chat.read": ["type": type, "lines": chatLines, "first": 0, "next": chatLines.count, "busy": false, "name": "Hermes",
                                  "avatar": "owl", "color": "purple", "chat": "c1",
                                  "chats": [["id": "c1", "title": "A rainy Saturday in Hamburg", "busy": false], ["id": "c2", "title": "Reply to the landlord", "busy": true]]]
            case "ui.hermes.jobs": ["type": type, "jobs": jobs, "runs": runs, "version": "0.23.1"]
            case "ui.hermes.config": ["type": type, "url": "https://stuart-1.tail1234.ts.net:8642"]
            case "ui.hermes.run": ["type": type, "lines": runLines]
            default: throw DaemonError("not in the shots")
            }
            return try JSONDecoder().decode(Msg.self, from: reply(object))
        }
        return feed
    }

    func testShots() throws {
        guard let dir = ProcessInfo.processInfo.environment["ZURAFA_SHOTS"] else { throw XCTSkip("set ZURAFA_SHOTS to render") }
        let ws = Workspace(offline: true)
        let bars = ZurBarShotTests()
        // ZURAFA_SHOT_SUFFIX=-v2 keeps an earlier round's shots.
        let suffix = ProcessInfo.processInfo.environment["ZURAFA_SHOT_SUFFIX"] ?? ""
        for dark in [false, true] {
            let s = (dark ? "dark" : "light") + suffix
            func panel(_ shown: HermesItem?, height: CGFloat = 600) -> some View {
                HermesChat(feed: Self.feed(), shown: shown)
                    .frame(width: 720, height: height)
                    .background(dark ? Color(white: 0.14) : Color(white: 0.97))
                    .environmentObject(ws)
            }
            try bars.shot(panel(nil), "hermes-chat-\(s)", dark: dark, in: dir)
            try bars.shot(panel(.job("mails"), height: 1000), "hermes-task-\(s)", dark: dark, in: dir)
            try bars.shot(panel(.run("r-mails")), "hermes-run-\(s)", dark: dark, in: dir)
            try bars.shot(panel(.job("server"), height: 1000), "hermes-task-failing-\(s)", dark: dark, in: dir)
            try bars.shot(HermesInfo(route: "Direct · stuart-1 · Hermes 0.23.1", name: "Hermes").background(dark ? Color(white: 0.2) : .white),
                          "hermes-info-\(s)", dark: dark, in: dir)
        }
    }
}

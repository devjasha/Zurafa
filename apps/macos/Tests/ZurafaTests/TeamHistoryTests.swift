import XCTest
@testable import Zurafa

final class TeamHistoryTests: XCTestCase {
    func testATeamsHistoryBecomesLanesByStateAndTurnsPerHour() throws {
        let at = { (h: Int, m: Int) in Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: h, minute: m))! }
        let ms = { (h: Int, m: Int) in at(h, m).timeIntervalSince1970 * 1000 }
        let json = """
        [{"t":\(ms(11, 20)),"pane":"t3","parent":"t1","state":"blocked","turn":null,"title":"claude","zur":"boss","is_zur":false},
         {"t":\(ms(10, 0)),"pane":"t1","parent":null,"state":"working","turn":0,"title":"Claude Code","zur":"boss","is_zur":true},
         {"t":\(ms(10, 30)),"pane":"t1","state":"done","turn":1,"title":"Claude Code","zur":"boss","is_zur":true},
         {"t":\(ms(11, 0)),"pane":"t1","state":"working","turn":1,"title":"Claude Code","zur":"boss","is_zur":true},
         {"t":\(ms(11, 15)),"pane":"t1","state":"idle","turn":2,"title":"Claude Code","zur":"boss","is_zur":true},
         {"t":\(ms(11, 30)),"pane":"t1","state":"idle","turn":2,"title":"Claude Code","zur":"boss","is_zur":true},
         {"t":\(ms(11, 0)),"pane":"t3","parent":"t1","state":"working","turn":null,"title":"claude","zur":"boss","is_zur":false},
         {"t":\(ms(12, 0)),"pane":"t3","parent":"t1","state":"closed","turn":null,"title":"claude","zur":"boss","is_zur":false},
         {"t":\(ms(11, 5)),"zur":"boss","need":1,"kind":"decision","event":"opened"}]
        """
        var lines = try JSONDecoder().decode([TeamHistory.Line].self, from: Data(json.utf8))
        var far = try JSONDecoder().decode(TeamHistory.Line.self, from: Data(#"{"t":\#(ms(12, 10)),"pane":"t3","state":"working","turn":5,"zur":"web","is_zur":true}"#.utf8))
        far.host = "pc"
        lines.append(far)
        let now = at(12, 30)
        let h = TeamHistory(lines, now: now) { $0.pane == "t3" && $0.host == nil ? "api fix" : nil }
        XCTAssertEqual(h.start, now.addingTimeInterval(-24 * 3600))
        XCTAssertEqual(h.lanes.map(\.id), ["|t1", "pc|t3", "|t3"])
        XCTAssertEqual(h.lanes.map(\.label), ["boss", "web", "api fix"])
        XCTAssertEqual(h.lanes[0].segments.map(\.state), ["working", "done", "working", "idle"], "two idle lines make one segment")
        XCTAssertEqual(h.lanes[0].segments[3], .init(from: at(11, 15), to: now, state: "idle"))
        XCTAssertEqual(h.lanes[2].segments, [.init(from: at(11, 0), to: at(11, 20), state: "working"), .init(from: at(11, 20), to: at(12, 0), state: "blocked")],
                       "a closed pane ends its lane")
        XCTAssertEqual(h.hours.count, 24)
        XCTAssertEqual(h.hours[23].start, at(12, 0))
        XCTAssertEqual(h.hours.suffix(3).map(\.turns), [1, 2, 0], "turn going up, or leaving working when there is no turn")
        XCTAssertTrue(TeamHistory([], now: now).lanes.isEmpty)
    }

    func testARowsAgeCountsFromItsPanesLastLine() throws {
        let now = Date(timeIntervalSince1970: 100_000)
        let ms = { (minutesAgo: Double) in (now.timeIntervalSince1970 - minutesAgo * 60) * 1000 }
        let json = """
        [{"t":\(ms(30)),"pane":"t1","state":"working"},
         {"t":\(ms(4)),"pane":"t1","state":"idle"},
         {"t":\(ms(12)),"pane":"t1","state":"idle"},
         {"t":\(ms(0.2)),"pane":"t2","state":"working"},
         {"t":\(ms(1)),"zur":"boss","need":1,"kind":"decision","event":"opened"}]
        """
        var lines = try JSONDecoder().decode([TeamHistory.Line].self, from: Data(json.utf8))
        var far = try JSONDecoder().decode(TeamHistory.Line.self, from: Data(#"{"t":\#(ms(180)),"pane":"t1","state":"done"}"#.utf8))
        far.host = "pc"
        lines.append(far)
        let h = TeamHistory(lines, now: now)
        XCTAssertEqual(h.age(TeamHistory.key("t1", host: nil)), "4m", "the latest line, whatever order they came in")
        XCTAssertEqual(h.age(TeamHistory.key("t2", host: nil)), "now")
        XCTAssertEqual(h.age(TeamHistory.key("t1", host: "pc")), "3h", "the same pane id on another host is another pane")
        XCTAssertNil(h.age(TeamHistory.key("t9", host: nil)), "no history, no age")
        XCTAssertEqual(h.last.count, 3, "a request's line has no pane")
    }
}

import AgentChat
import XCTest
@testable import Zurafa

final class ChatPagesTests: XCTestCase {
    func testTailFirstThenNewLinesThenOlderPages() {
        var p = ChatPages()
        XCTAssertEqual(p.query, ["from": .number(0), "tail": .number(60)])
        XCTAssertTrue(p.take(["c", "d"], first: 2, next: 4))
        XCTAssertEqual(p.query, ["from": .number(4)])
        XCTAssertTrue(p.hasEarlier)
        XCTAssertFalse(p.take(["e"], first: 4, next: 5))
        XCTAssertFalse(p.take([], first: 5, next: 5))
        XCTAssertTrue(p.prepend(["b"], first: 1))
        XCTAssertTrue(p.prepend(["a"], first: 0))
        XCTAssertEqual(p.lines, ["a", "b", "c", "d", "e"])
        XCTAssertFalse(p.hasEarlier)
    }

    func testEmptyOlderPageMeansTheTop() {
        var p = ChatPages()
        _ = p.take(["x"], first: 7, next: 8) // a new follow numbered on from an earlier agent's lines
        XCTAssertTrue(p.prepend([], first: 7))
        XCTAssertFalse(p.hasEarlier)
        XCTAssertEqual(p.lines, ["x"])
    }

    func testOlderPageThatDoesNotFitIsDropped() {
        var p = ChatPages()
        _ = p.take(["c"], first: 2, next: 3)
        XCTAssertFalse(p.prepend(["a"], first: 0)) // ends at 1, not 2
        XCTAssertFalse(p.prepend(["a", "b"], first: nil)) // an older daemon
        XCTAssertEqual(p.lines, ["c"])
        XCTAssertTrue(p.hasEarlier)
    }

    func testOlderDaemonSendsEverythingWithoutFirst() {
        var p = ChatPages()
        XCTAssertTrue(p.take(["a", "b"], first: nil, next: 2))
        XCTAssertFalse(p.hasEarlier)
        XCTAssertFalse(p.take(["c"], first: nil, next: 3))
        XCTAssertEqual(p.lines, ["a", "b", "c"])
        // It restarted and counts from 0 again: start over.
        XCTAssertTrue(p.take(["z"], first: nil, next: 1))
        XCTAssertEqual(p.lines, ["z"])
        XCTAssertFalse(p.hasEarlier)
    }

    func testRestartedDaemonOrSkippedLinesStartOver() {
        var p = ChatPages()
        _ = p.take(["a", "b", "c"], first: 0, next: 3)
        XCTAssertTrue(p.take(["y", "z"], first: 0, next: 2)) // restarted: counts from 0 again
        XCTAssertEqual(p.lines, ["y", "z"])
        XCTAssertTrue(p.take(["q"], first: 9, next: 10)) // lines 2..<9 were skipped
        XCTAssertEqual(p.lines, ["q"])
        XCTAssertTrue(p.hasEarlier)
    }
}

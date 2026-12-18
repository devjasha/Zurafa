import AgentChat
import AppKit
import SwiftUI
import XCTest
@testable import Zurafa

/// Off-screen shots of a Zur pane's header over its chat, with fake data, when ZURAFA_SHOTS names a folder.
/// The workspace is offline: nothing reaches the daemon.
@MainActor final class ZurBarShotTests: XCTestCase {
    static func captain(_ status: String, needs: Bool) throws -> Captain {
        try JSONDecoder().decode(Captain.self, from: Data(#"""
    {"name":"giratina","agent":"claude","cwd":"/app","dir":"/d","pane":"t2","session":"s1","status":"\#(status)","message":"","digest":"",
     "crew":[{"pane":"t43","label":"rs-chat-header","status":"working","message":"Building"},{"pane":"t44","label":"victini-review","status":"done","message":"OK"},
             {"pane":"t45","label":"docs","status":"blocked","message":"Write?"},{"pane":"t46","label":"win-shots","status":"idle","message":""}],
     "needs":\#(needs ? #"[{"id":1,"kind":"approval","text":"Merge rs-chat-header into main?","pane":"t43","label":"rs-chat-header"}]"# : "[]")}
    """#.utf8))
    }
    static let lines = (0..<4).flatMap { i in [
        #"{"kind":"user","id":"u\#(i)","text":"On desktop the header of the chat looks a bit too clunky. Make it feel more like a chat, and let the chat bubbles take a bit more of the width — not completely, but a bit.","at":"2026-12-18T10:0\#(i):00Z"}"#,
        #"{"kind":"assistant","id":"a\#(i)","text":"Reshiram is on it: one 44 pt header row with the face, name and status, the crew behind a pill, and a column of 880 pt instead of 760. The pane buttons join the row and show on hover or focus.","at":"2026-12-18T10:0\#(i):40Z"}"#,
    ] }

    func shot(_ view: some View, _ name: String, dark: Bool, in dir: String) throws {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("mac-\(name).png"))
    }

    func testShots() throws {
        guard let dir = ProcessInfo.processInfo.environment["ZURAFA_SHOTS"] else { throw XCTSkip("set ZURAFA_SHOTS to render") }
        let ws = Workspace(offline: true)
        let working = try Self.captain("working", needs: true), ended = try Self.captain("closed", needs: false)
        var meta = PaneMeta()
        meta.program = .claude
        meta.title = "giratina"
        let host = ChatHost(send: { _ in }, press: { _ in }, answerPermission: { _ in }, showTerminal: {}, open: { _ in })
        func pane(_ c: Captain, width: CGFloat, focused: Bool, scrolled: Bool = false, ended: Bool = false, dark: Bool) -> some View {
            var m = meta
            if ended { m.ended = "exited" }
            let feed = ChatFeed()
            feed.publish(Self.lines)
            return VStack(spacing: 0) {
                ZurBar(captain: c, pane: "t2", meta: m, focused: focused, scrolled: scrolled)
                ChatView(agent: ChatAgent(id: "claude", name: "giratina", dir: "/app", state: ended ? .idle : .working), focused: false, host: host, feed: feed)
            }
            .frame(width: width, height: 620)
            .background(dark ? Color(white: 0.14) : Color(white: 0.97), in: RoundedRectangle(cornerRadius: 10))
            .padding(10)
            .background(dark ? Color(white: 0.08) : Color(white: 0.9))
            .environmentObject(ws)
        }
        for dark in [false, true] {
            let s = dark ? "dark" : "light"
            try shot(pane(working, width: 1500, focused: true, dark: dark), "wide-focused-\(s)", dark: dark, in: dir)
            try shot(pane(working, width: 460, focused: true, dark: dark), "narrow-\(s)", dark: dark, in: dir)
        }
        try shot(pane(working, width: 1100, focused: false, dark: true), "unfocused-dark", dark: true, in: dir)
        try shot(pane(working, width: 1100, focused: true, scrolled: true, dark: true), "scrolled-dark", dark: true, in: dir)
        try shot(pane(working, width: 540, focused: true, dark: true), "medium-540-dark", dark: true, in: dir)
        try shot(pane(ended, width: 1100, focused: true, ended: true, dark: true), "ended-dark", dark: true, in: dir)
        try shot(CrewStrip(captain: working).padding(.top, 10).frame(width: 340).background(Color(white: 0.14)).environmentObject(ws), "crew-popover-content-dark", dark: true, in: dir)
    }
}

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

/// The lead's team pill in its bar and the team's popover, light and dark, with fake data, when ZURAFA_SHOTS names a folder.
@MainActor final class TeamPillShotTests: XCTestCase {
    static let team: [Captain] = {
        func zur(_ name: String, lead: String? = nil, status: String, message: String, crew: String = "[]", needs: String = "[]", pixel: String? = nil) -> Captain {
            let json = #"{"name":"\#(name)","agent":"claude","cwd":"/app","dir":"/d","pane":"p-\#(name)","status":"\#(status)","message":"\#(message)","digest":"","crew":\#(crew),"needs":\#(needs)\#(lead.map { #","lead":"\#($0)""# } ?? "")\#(pixel.map { #","pixel":\#($0)"# } ?? "")}"#
            return try! JSONDecoder().decode(Captain.self, from: Data(json.utf8))
        }
        return [
            zur("giratina", status: "done", message: "Ampharos builds the B3 draft.", crew: #"[{"pane":"t41","label":"prompt-test","status":"blocked","message":"Claude needs your permission to use Bash"}]"#,
                needs: #"[{"id":3,"kind":"approval","text":"OK to merge 3d8101a into main?","zur":"reshiram","label":"reshiram"}]"#, pixel: #"{"avatar":"frog","color":"purple"}"#),
            zur("reshiram", lead: "giratina", status: "idle", message: "Asked to merge the Island ring fix.",
                crew: #"[{"pane":"t51","label":"island-ring","status":"working","message":"Ring in the Island, last polish"},{"pane":"t52","label":"chat-width","status":"error","message":"Build failed: ChatList.swift:176"}]"#,
                pixel: #"{"avatar":"dragon","color":"green"}"#),
            zur("ampharos", lead: "giratina", status: "working", message: "Researching the team layout, mockups", pixel: #"{"avatar":"ghost","color":"yellow"}"#),
            zur("victini", lead: "giratina", status: "idle", message: "Waits for Reshiram's branch", pixel: #"{"avatar":"wyrmling","color":"red"}"#),
            zur("rayquaza", lead: "giratina", status: "done", message: "Verdict OK, 1 must, 2 shoulds", pixel: #"{"avatar":"knight","color":"teal"}"#),
            zur("latias", lead: "giratina", status: "done", message: "Release notes done", pixel: #"{"avatar":"owl","color":"blue"}"#),
        ]
    }()

    func testShots() throws {
        guard let dir = ProcessInfo.processInfo.environment["ZURAFA_SHOTS"] else { throw XCTSkip("set ZURAFA_SHOTS to render") }
        _ = NSApplication.shared // a pane's meta sets the Dock badge
        Captains.shared.preview(Self.team)
        let ws = Workspace(offline: true)
        var prompt = PaneMeta()
        prompt.program = .claude
        prompt.shown = ""
        prompt.setStatus("", ProgramStatus(state: "blocked", kind: "permission", title: "Run a command", prompt: "a1b2", detail: "npm test",
                                           options: ["Yes", "Yes, and don't ask again for npm test", "No, and tell Claude what to do differently (esc)"], seen: 1))
        ws.preview("t41", prompt)
        var meta = PaneMeta()
        meta.program = .claude
        meta.title = "giratina"
        let host = ChatHost(send: { _ in }, press: { _ in }, answerPermission: { _ in }, showTerminal: {}, open: { _ in })
        let lead = Self.team[0], bars = ZurBarShotTests()
        for dark in [false, true] {
            let s = dark ? "dark" : "light"
            func window(popover: Bool) -> some View {
                let feed = ChatFeed()
                feed.publish(ZurBarShotTests.lines)
                return VStack(spacing: 0) {
                    ZurBar(captain: lead, pane: "p-giratina", meta: meta, focused: true)
                    ChatView(agent: ChatAgent(id: "claude", name: "giratina", dir: "/app", state: .idle), focused: false, host: host, feed: feed)
                }
                .frame(width: 1100, height: 720)
                .background(dark ? Color(white: 0.14) : Color(white: 0.97), in: RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .topLeading) {
                    // Where the pill's popover opens, drawn in place: an off-screen window shows no popover.
                    if popover {
                        TeamPopover(captain: lead)
                            .background(dark ? Color(white: 0.2) : .white, in: RoundedRectangle(cornerRadius: 10))
                            .shadow(color: .black.opacity(0.3), radius: 16, y: 6)
                            .offset(x: 150, y: 46)
                    }
                }
                .padding(10)
                .background(dark ? Color(white: 0.08) : Color(white: 0.9))
                .environmentObject(ws)
            }
            try bars.shot(window(popover: false), "team-pill-\(s)", dark: dark, in: dir)
            try bars.shot(window(popover: true), "team-popover-\(s)", dark: dark, in: dir)
        }
    }
}

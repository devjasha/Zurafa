import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import Zurafa

final class ApprovalCardTests: XCTestCase {
    func testAutoModeNeedsASecondPressWithinFourSeconds() {
        let labels = ["Yes", "Yes, allow all edits during this session", "Yes, and switch to auto mode", "No"]
        var press = ApprovalPress()
        let t0 = Date(timeIntervalSince1970: 1000)
        XCTAssertNil(press.press(3, labels: labels, now: t0), "one press types nothing")
        XCTAssertTrue(press.isArmed(3, now: t0.addingTimeInterval(1)))
        XCTAssertEqual(press.press(3, labels: labels, now: t0.addingTimeInterval(2)), 3)
        XCTAssertNil(press.press(3, labels: labels, now: t0.addingTimeInterval(10)))
        XCTAssertNil(press.press(3, labels: labels, now: t0.addingTimeInterval(15)), "a second press after 4 s arms again")
        XCTAssertEqual(press.press(1, labels: labels, now: t0.addingTimeInterval(16)), 1)
        XCTAssertFalse(press.isArmed(3, now: t0.addingTimeInterval(16)), "another option unarms")
        XCTAssertEqual(press.press(4, labels: labels), 4)
        XCTAssertNil(press.press(5, labels: labels), "no such option")
    }

    func testKeysNeverApproveOnPlainReturn() {
        let labels = ["Yes", "Yes, and don’t ask again for git commands in /repo", "No"]
        let key = { (c: String, esc: Bool, ret: Bool, cmd: Bool) in
            ApprovalKey.of(characters: c, escape: esc, isReturn: ret, command: cmd, armed: true, labels: labels)
        }
        XCTAssertEqual(key("\r", false, true, false), .swallow)
        XCTAssertEqual(key("\r", false, true, true), .option(1))
        XCTAssertEqual(key("\u{1b}", true, false, false), .no)
        XCTAssertEqual(key("2", false, false, false), .option(2))
        XCTAssertNil(key("2", false, false, true), "⌘2 stays the app's")
        XCTAssertNil(ApprovalKey.of(characters: "2", escape: false, isReturn: false, command: false, otherModifiers: true, armed: true, labels: labels), "⌃2, ⌥2")
        XCTAssertNil(key("0", false, false, false))
        XCTAssertNil(key("y", false, false, false))
        // ⌘↩ says Yes only while option 1 is a plain Yes.
        XCTAssertEqual(ApprovalKey.of(characters: "\r", escape: false, isReturn: true, command: true, armed: true,
                                      labels: ["Yes, and switch to auto mode", "No"]), .swallow)
    }

    func testACardFocusedByAClickTakesNoKeys() {
        // Typing meant for a pane, after clicking the card: nothing is answered.
        for (c, esc, ret, cmd) in [("2", false, false, false), ("\u{1b}", true, false, false), ("\r", false, true, true), ("1", false, false, false)] {
            XCTAssertNil(ApprovalKey.of(characters: c, escape: esc, isReturn: ret, command: cmd, armed: false, labels: ["Yes", "No"]), c)
        }
    }

    /// Off-screen shots of the card with fake data, when ZURAFA_SHOTS names a folder.
    @MainActor func testShots() throws {
        guard let dir = ProcessInfo.processInfo.environment["ZURAFA_SHOTS"] else { throw XCTSkip("set ZURAFA_SHOTS to render") }
        let claude = ProgramStatus(state: "blocked", kind: "permission", title: "Run a command", msg: "Push the branch for review",
                                   prompt: "a1b2c3", detail: "git push origin rs-approval-ui",
                                   options: ["Yes", "Yes, and don’t ask again for git push commands in /Users/me/Projects/Zurafa",
                                             "No, and tell Claude what to do differently (esc)"], seen: 4096, cursor: 1)
        let codex = ProgramStatus(state: "blocked", kind: "permission", title: "Run a command", msg: "Run the billing tests",
                                  prompt: "d4e5f6", detail: "pnpm test --filter billing -- --reporter=dot\n  && pnpm lint",
                                  options: ["Yes, proceed (y)", "Yes, and don't ask again for commands that start with `pnpm test` (p)",
                                            "No, and tell Codex what to do differently (esc)"], seen: 2048, cursor: 1)
        let edit = ProgramStatus(state: "blocked", kind: "permission", title: "Edit notes.txt", prompt: "e7",
                                 detail: "/Users/me/Projects/site/notes.txt\n# Notes\n- first\n- second", options: nil)
        let cards: [(String, Program, ProgramStatus, ColorScheme, Bool)] = [
            ("mac-card-claude-light", .claude, claude, .light, false), ("mac-card-claude-dark-focused", .claude, claude, .dark, true),
            ("mac-card-codex-always-warning", .codex, codex, .light, false), ("mac-card-waiting-for-menu", .claude, edit, .dark, false),
        ]
        for (name, program, record, scheme, focused) in cards {
            let toast = Toast(pane: "t1", program: program, title: "", subtitle: "Zurafa · approval-ui", body: "", blocked: true,
                              permission: true, prompt: record.prompt)
            let view = ApprovalCardView(toast: toast, record: record, focused: focused)
                .background(RoundedRectangle(cornerRadius: 14).fill(scheme == .dark ? Color(white: 0.17) : Color(white: 0.97)))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(focused ? Color.accentColor : .gray.opacity(0.3), lineWidth: focused ? 2 : 0.5))
                .padding(20)
                .background(scheme == .dark ? Color(white: 0.08) : Color(white: 0.85))
                .environment(\.colorScheme, scheme)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            let size = host.fittingSize
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    /// The Windows/Linux card (apps/windows/approval.js with its style.css), drawn off-screen with fake data.
    @MainActor func testWindowsShots() throws {
        guard let dir = ProcessInfo.processInfo.environment["ZURAFA_SHOTS"] else { throw XCTSkip("set ZURAFA_SHOTS to render") }
        let apps = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../..").standardizedFileURL
        let win = apps.appendingPathComponent("windows"), brands = apps.appendingPathComponent("macos/Sources/Zurafa/Resources/brands")
        let svg = { (name: String) in (try? String(contentsOf: brands.appendingPathComponent("\(name).svg"), encoding: .utf8)) ?? "" }
        let brandJSON = String(data: try JSONSerialization.data(withJSONObject: ["claude": svg("claude"), "openai": svg("openai")]), encoding: .utf8)!
        let page = FileManager.default.temporaryDirectory.appendingPathComponent("zurafa-card-shot.html")
        try """
        <!doctype html><html><head><meta charset="utf-8"><link rel="stylesheet" href="\(win.appendingPathComponent("style.css").absoluteString)">
        <style>* { animation: none !important; }</style></head>
        <body style="margin:0"><div id="toasts" style="position:static;display:grid;gap:16px;padding:20px;width:max-content"></div>
        <script>window.zurafa = { chrome() {}, copy() {} };</script>
        <script src="\(win.appendingPathComponent("model.js").absoluteString)"></script>
        <script src="\(win.appendingPathComponent("look.js").absoluteString)"></script>
        <script src="\(win.appendingPathComponent("approval.js").absoluteString)"></script>
        <script>
        function render(scheme, brands, cards) {
          Look.get = (k, f) => (k === 'appearance' ? scheme : f);
          Look.brands = brands;
          Look.apply();
          document.body.style.background = scheme === 'dark' ? '#141414' : '#d9d9d9';
          const none = () => {};
          document.getElementById('toasts').replaceChildren(...cards.map((c) => approvalCard(c.t, { focused: c.focused, armed: c.armed, press: none, open: none, dismiss: none, copy: none })));
          const r = document.getElementById('toasts').getBoundingClientRect();
          return [Math.ceil(r.width), Math.ceil(r.height)];
        }
        </script></body></html>
        """.write(to: page, atomically: true, encoding: .utf8)
        let claude: [String: Any] = ["prompt": "a1b2c3", "title": "Run a command", "msg": "Push the branch for review", "detail": "git push origin rs-approval-ui",
                                     "options": ["Yes", "Yes, and don’t ask again for git push commands in /Users/me/Projects/Zurafa", "No, and tell Claude what to do differently (esc)"]]
        let codex: [String: Any] = ["prompt": "d4e5f6", "title": "Run a command", "msg": "Run the billing tests", "detail": "pnpm test --filter billing -- --reporter=dot\n  && pnpm lint",
                                    "options": ["Yes, proceed (y)", "Yes, and don't ask again for commands that start with `pnpm test` (p)", "No, and tell Codex what to do differently (esc)"]]
        let auto: [String: Any] = ["prompt": "e7", "title": "Edit notes.txt", "detail": "/Users/me/Projects/site/notes.txt\n# Notes\n- first",
                                   "options": ["Yes", "Yes, allow all edits during this session (shift+tab)", "Yes, and switch to auto mode", "No"]]
        func card(_ program: String, _ record: [String: Any], focused: Bool = false, armed: Int? = nil) -> [String: Any] {
            var c: [String: Any] = ["t": ["id": "t1", "prompt": record["prompt"]!, "sub": "Zurafa · approval-ui", "since": "since 14:05",
                                          "m": ["program": program, "permission": true, "record": record]], "focused": focused]
            if let armed { c["armed"] = ["option": armed, "until": 0] }
            return c
        }
        let shots: [(String, String, [[String: Any]])] = [
            ("windows-card-claude-dark-focused", "dark", [card("claude", claude, focused: true)]),
            ("windows-card-codex-always-warning", "light", [card("codex", codex)]),
            ("windows-card-auto-mode-armed", "dark", [card("claude", auto, armed: 3)]),
        ]
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 900))
        let window = NSWindow(contentRect: web.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = web
        web.loadFileURL(page, allowingReadAccessTo: URL(fileURLWithPath: "/"))
        let until = Date().addingTimeInterval(10)
        while web.isLoading, Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        for (name, scheme, cards) in shots {
            let args = String(data: try JSONSerialization.data(withJSONObject: [scheme, try JSONSerialization.jsonObject(with: brandJSON.data(using: .utf8)!), cards]), encoding: .utf8)!
            var size: [Any]?, image: NSImage?, failure: Error?
            web.evaluateJavaScript("render(...\(args))") { result, error in size = result as? [Any]; failure = error }
            while size == nil, failure == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            if let failure { throw failure }
            let config = WKSnapshotConfiguration()
            config.rect = NSRect(x: 0, y: 0, width: size![0] as! Double, height: size![1] as! Double)
            RunLoop.main.run(until: Date().addingTimeInterval(0.4)) // past the toast's slide-in
            web.takeSnapshot(with: config) { i, e in image = i; failure = e }
            while image == nil, failure == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            if let failure { throw failure }
            let rep = try XCTUnwrap(image?.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    /// apps/windows/approval.js in a real DOM: the keyboard goes to a card only on Ctrl+Shift+Y. A new card or a
    /// redraw while a pane has it leaves it in the pane, and digits typed there never answer.
    @MainActor func testWindowsCardsNeverTakeThePanesKeyboard() throws {
        let win = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../windows").standardizedFileURL
        let page = FileManager.default.temporaryDirectory.appendingPathComponent("zurafa-card-focus.html")
        try """
        <!doctype html><html><body><textarea id="pane"></textarea><div id="toasts"></div>
        <script src="\(win.appendingPathComponent("model.js").absoluteString)"></script>
        <script src="\(win.appendingPathComponent("look.js").absoluteString)"></script>
        <script src="\(win.appendingPathComponent("approval.js").absoluteString)"></script>
        <script>
        function run() {
          const pane = document.getElementById('pane'), box = document.getElementById('toasts'), answers = [], log = [];
          const cards = approvalKeyboard(box), shown = [];
          const record = (p) => ({ state: 'blocked', kind: 'permission', prompt: p, title: 'Run a command', options: ['Yes', 'Yes, and don\\u2019t ask again', 'No'] });
          const draw = (claim = false) => {
            cards.settle(claim);
            cards.draw(shown.map((p) => approvalCard({ id: p, prompt: p, sub: 'W · T', m: { program: 'claude', permission: true, record: record(p) } },
              { focused: cards.focus === p, press: (n) => answers.push([p, n]), no: () => answers.push([p, 'no']), leave() {}, open() {}, dismiss() {}, copy() {} })));
          };
          cards.onLeave = () => draw();
          const type = (key) => document.activeElement.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true }));
          const where = () => (document.activeElement === pane ? 'pane' : document.activeElement?.dataset?.pane || document.activeElement?.tagName);
          pane.focus();
          shown.push('t1'); draw();                    // a new card while the pane has the keyboard
          log.push(where()); type('2');
          draw(); log.push(where()); type('1');       // a redraw (a status update)
          cards.focus = 't1'; draw(true);              // Ctrl+Shift+Y
          log.push(where());
          pane.focus(); log.push(cards.focus);         // back into the pane
          shown.push('t2'); draw(); log.push(where()); type('2');
          draw(); log.push(where()); type('Escape');
          cards.focus = 't1'; draw(true); type('2');   // Ctrl+Shift+Y, then 2: the card answers
          return JSON.stringify({ log, answers });
        }
        </script></body></html>
        """.write(to: page, atomically: true, encoding: .utf8)
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 600))
        let window = NSWindow(contentRect: web.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = web
        web.loadFileURL(page, allowingReadAccessTo: URL(fileURLWithPath: "/"))
        let until = Date().addingTimeInterval(10)
        while web.isLoading, Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        var result: String?, failure: Error?
        web.evaluateJavaScript("run()") { r, e in result = r as? String; failure = e }
        while result == nil, failure == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        if let failure { throw failure }
        let out = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result!.utf8)) as? [String: Any])
        XCTAssertEqual(out["log"] as? [String?], ["pane", "pane", "t1", nil, "pane", "pane"], "\(out)")
        XCTAssertEqual(out["answers"] as? [[AnyHashable]], [["t1", 2]], "only the Ctrl+Shift+Y card's 2 answered: \(out)")
    }
}

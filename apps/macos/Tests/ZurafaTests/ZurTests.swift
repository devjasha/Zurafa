import CoreGraphics
import XCTest
import AgentChat
@testable import Zurafa

final class ZurTests: XCTestCase {
    func testANarrowZurBarDropsItsStatusText() {
        XCTAssertTrue(ZurBar.showsStatus(width: 900))
        XCTAssertFalse(ZurBar.showsStatus(width: 540))
    }

    @MainActor func testAPaneShowsCloseAndPutsTheRestInItsMenu() {
        let ws = Workspace(offline: true)
        let docked = ws.paneActions("t1", floating: false), floating = ws.paneActions("t1", floating: true)
        XCTAssertEqual(docked.map(\.title), ["Split Right", "Split Down", "Zoom", "Float Pane", "Hide Pane", "Close Pane"])
        XCTAssertEqual(floating.map(\.title), ["Dock Pane", "Hide Pane", "Close Pane"], "floating: no splits, no zoom")
        XCTAssertEqual(docked.last?.label, "Close Pane (⌘W)")
    }

    func testAnyNameBecomesAZurName() {
        XCTAssertEqual(Captain.slug("Mobile"), "mobile")
        XCTAssertEqual(Captain.slug("  Bob the Builder! "), "bob-the-builder")
        XCTAssertEqual(Captain.slug("Zür 2"), "zur-2")
        XCTAssertEqual(Captain.slug("__web_ui"), "web_ui")
        XCTAssertEqual(Captain.slug("!!!"), "")
        XCTAssertEqual(Captain.slug(String(repeating: "a", count: 60)).count, 40)
    }

    func testAPictureShrinksToASmallSquareJPEG() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 3000, height: 2000, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000))
        let base64 = try XCTUnwrap(zurPicture(try XCTUnwrap(ctx.makeImage())))
        XCTAssertLessThan(base64.count, 30_000) // what zurafa-orch takes
        let data = try XCTUnwrap(Data(base64Encoded: base64))
        let image = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        XCTAssertEqual([image.width, image.height], [128, 128])
    }

    func testARemoteZursIdNamesItsHost() throws {
        let json = #"[{"name":"web","agent":"claude","cwd":"/a","dir":"/d","pane":"t3","session":"s1","status":"idle","message":"","digest":"","crew":[]}]"#
        var here = try JSONDecoder().decode([Captain].self, from: Data(json.utf8))[0]
        XCTAssertNil(here.avatar)
        XCTAssertEqual(here.id, "web")
        here.host = ZurHost(id: "h1", name: "box", session: "ws2")
        XCTAssertEqual(here.id, "web@h1")
    }

    func testACrewMemberNamesItsChatOnceKnown() throws {
        let json = #"[{"pane":"t43","label":"prompt-test","status":"blocked","message":"","agent":"claude","session":"abc"},{"pane":"t44","label":"","status":"working","message":""}]"#
        let crew = try JSONDecoder().decode([CaptainCrew].self, from: Data(json.utf8))
        XCTAssertEqual(crew[0].session, "abc")
        XCTAssertEqual(crew[0].agent, "claude")
        XCTAssertNil(crew[1].session, "an older zurafa-orch sends neither")
    }

    @MainActor func testATeamIsATreeAcrossDevices() throws {
        func zur(_ name: String, lead: String? = nil, remote: [String]? = nil, host: ZurHost? = nil) throws -> Captain {
            var fields: [String: Any] = ["name": name, "agent": "claude", "cwd": "/", "dir": "/", "status": "idle", "message": "", "digest": "", "crew": [] as [Any]]
            if let lead { fields["lead"] = lead }
            if let remote { fields["remote_members"] = remote }
            var c = try JSONDecoder().decode(Captain.self, from: JSONSerialization.data(withJSONObject: fields))
            c.host = host
            return c
        }
        let box = ZurHost(id: "h1", name: "stuart", session: "ws2")
        let list = [try zur("api", lead: "boss"), try zur("boss", remote: ["web@stuart", "gone@stuart"]), try zur("solo"),
                    try zur("web", host: box), try zur("ops", lead: "web", host: box), try zur("x", lead: "y"), try zur("y", lead: "x")]
        let tree = Captains.tree(list).map { "\(String(repeating: ">", count: $0.depth))\($0.captain.name)" }
        XCTAssertEqual(tree, ["boss", ">api", ">web", ">>ops", "solo", "x", ">y"])
        let team = Captains.members(of: list[1], in: list)
        XCTAssertEqual(team.listed.map(\.name), ["api", "web"])
        XCTAssertEqual(team.unlisted, ["gone@stuart"])
        XCTAssertNil(Captains.lead(of: list[2], in: list))
        XCTAssertEqual(Captains.dashboardLead(shown: "ops@h1", in: list)?.name, "boss", "the top of the shown Zur's team")
        XCTAssertEqual(Captains.dashboardLead(shown: nil, in: list)?.name, "boss", "else the first Zur no one leads")
        XCTAssertNotNil(Captains.dashboardLead(shown: "x", in: list), "a loop of leads still ends")
        XCTAssertNil(Captains.dashboardLead(shown: nil, in: []))
    }

    func testCrewChipsWrapToTwoLinesThenPlusN() {
        let plus: (Int) -> CGFloat = { _ in 30 }
        XCTAssertEqual(CrewStrip.rows([40, 40], more: plus, width: 100).rows, [[0, 1]])
        let three = CrewStrip.rows([40, 40, 40], more: plus, width: 100)
        XCTAssertEqual(three.rows, [[0, 1], [2]])
        XCTAssertEqual(three.more, 0)
        let many = CrewStrip.rows(Array(repeating: 40, count: 7), more: plus, width: 100)
        XCTAssertEqual(many.rows, [[0, 1], [2]], "the +N chip takes the last place on the second line")
        XCTAssertEqual(many.more, 4)
        XCTAssertEqual(CrewStrip.rows([500], more: plus, width: 100).rows, [[0]], "a long label still gets its line")
    }

    @MainActor func testPixelAvatarAndTheBarsFaces() throws {
        func zur(_ name: String, status: String = "idle", lead: String? = nil, pixel: [String: String]? = nil) throws -> Captain {
            var fields: [String: Any] = ["name": name, "agent": "claude", "cwd": "/", "dir": "/", "status": status, "message": "", "digest": "", "crew": [] as [Any]]
            if let lead { fields["lead"] = lead }
            if let pixel { fields["pixel"] = pixel }
            return try JSONDecoder().decode(Captain.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let picked = try zur("boss", pixel: ["avatar": "fox", "color": "teal"])
        XCTAssertEqual(picked.pixel.avatar, "fox")
        XCTAssertEqual(picked.pixel.color, "teal")
        XCTAssertEqual(try zur("api").pixel.avatar, Captain.pixel("api").avatar, "none picked: the one its name gives")
        // A look saved before fox and wizard were redrawn shows their replacements.
        XCTAssertEqual(PixelAvatar.of(picked.pixel.avatar).id, "penguin")
        XCTAssertEqual(PixelAvatar.of(try zur("x", pixel: ["avatar": "wizard", "color": "red"]).pixel.avatar).id, "bear")
        let team = [picked, try zur("api", lead: "boss"), try zur("solo")]
        XCTAssertEqual(Captains.barFaces(team).zurs.map(\.name), ["boss", "solo"], "nobody working: the leads")
        XCTAssertFalse(Captains.barFaces(team).working)
        let busy = [picked, try zur("api", status: "working", lead: "boss"), try zur("solo")]
        XCTAssertEqual(Captains.barFaces(busy).zurs.map(\.name), ["api"])
        XCTAssertTrue(Captains.barFaces(busy).working)
    }

    func testANameKeepsItsPixelAvatarAsDrawingsAreAdded() {
        // What each name gave over the first 10 drawings; fox and wizard are now penguin and bear. Windows' test.js checks the same.
        let before = ["giratina": ("frog", "teal"), "reshiram": ("ghost", "orange"), "victini": ("fox", "red"), "ampharos": ("ghost", "yellow"),
                      "entei": ("ghost", "purple"), "latias": ("owl", "teal"), "rayquaza": ("knight", "teal"), "boss": ("wizard", "purple")]
        for (name, (avatar, color)) in before {
            let now = Captain.pixel(name)
            XCTAssertEqual(now.avatar, PixelAvatar.of(avatar).id, name)
            XCTAssertEqual(now.color, color, name)
        }
    }

    @MainActor func testATeamDashboardCountsTheWholeTeam() throws {
        func zur(_ name: String, lead: String? = nil, status: String, pane: String? = nil, crew: [[String: String]] = [], needs: Int = 0, host: ZurHost? = nil) throws -> Captain {
            var fields: [String: Any] = ["name": name, "agent": "claude", "cwd": "/", "dir": "/", "status": status, "message": "", "digest": "",
                                         "crew": crew.map { $0.merging(["label": "", "message": ""]) { a, _ in a } },
                                         "needs": (0..<needs).map { ["id": $0, "kind": "question", "text": "?"] }]
            if let lead { fields["lead"] = lead }
            if let pane { fields["pane"] = pane }
            var c = try JSONDecoder().decode(Captain.self, from: JSONSerialization.data(withJSONObject: fields))
            c.host = host
            return c
        }
        let box = ZurHost(id: "h1", name: "stuart", session: "ws2")
        let boss = try zur("boss", status: "idle", pane: "t1", needs: 1)
        let list = [try zur("other", status: "working", pane: "t9"), try zur("ui", lead: "api", status: "blocked", needs: 2), boss,
                    try zur("api", lead: "boss", status: "working", pane: "t2", crew: [["pane": "t3", "status": "error"], ["pane": "t4", "status": "working"]]),
                    try zur("far", lead: "boss", status: "idle", pane: "t2", host: box)]
        let team = Captains.team(of: boss, in: list)
        XCTAssertEqual(team.zurs.map(\.name), ["boss", "api", "ui"], "far's lead is a Zur on its own host")
        XCTAssertEqual([team.working, team.needs], [2, 3])
    }

    /// The Zur bar sits on a Zur's own pane, the lead's too, and on no other agent pane.
    @MainActor func testTheZurBarIsForAZursPaneOnly() throws {
        func zur(_ name: String, pane: String, session: String, lead: String? = nil, host: ZurHost? = nil) throws -> Captain {
            var fields: [String: Any] = ["name": name, "agent": "claude", "cwd": "/", "dir": "/", "status": "idle", "message": "", "digest": "",
                                         "crew": [] as [Any], "pane": pane, "session": session]
            if let lead { fields["lead"] = lead }
            var c = try JSONDecoder().decode(Captain.self, from: JSONSerialization.data(withJSONObject: fields))
            c.host = host
            return c
        }
        let box = ZurHost(id: "h1", name: "stuart", session: "ws2")
        let list = [try zur("giratina", pane: "t1", session: "s1"), try zur("reshiram", pane: "t2", session: "s2", lead: "giratina"),
                    try zur("web", pane: "t1", session: "s3", host: box)]
        XCTAssertEqual(Captains.zur(pane: "t1", thread: "s1", host: nil, in: list)?.name, "giratina", "the lead's pane")
        XCTAssertEqual(Captains.zur(pane: "t2", thread: nil, host: nil, in: list)?.name, "reshiram", "a member's, by its pane here")
        XCTAssertNil(Captains.zur(pane: "t5", thread: "s9", host: nil, in: list), "a plain agent pane")
        XCTAssertEqual(Captains.zur(pane: "t7", thread: "s3", host: "h1", in: list)?.name, "web", "a remote Zur's tab here, by its chat")
        XCTAssertNil(Captains.zur(pane: "t1", thread: "s1", host: "h1", in: list), "another host's pane with the same id")
    }

    /// A tab shows the Zur of its pane, looked up on the host of the workspace that holds the pane.
    @MainActor func testATabFindsItsZurByTheWorkspaceThatHoldsThePane() throws {
        func zur(_ name: String, pane: String, session: String, host: ZurHost? = nil) throws -> Captain {
            let fields: [String: Any] = ["name": name, "agent": "claude", "cwd": "/", "dir": "/", "status": "idle", "message": "", "digest": "",
                                         "crew": [] as [Any], "pane": pane, "session": session]
            var c = try JSONDecoder().decode(Captain.self, from: JSONSerialization.data(withJSONObject: fields))
            c.host = host
            return c
        }
        func workspace(_ id: String, panes: [String], remote: RemoteHost? = nil) throws -> SessionSnapshot {
            let blocks = Dictionary(uniqueKeysWithValues: panes.map { ($0, ["block_id": $0, "running": true, "statuses": ["records": [:] as [String: Any]]] as [String: Any]) })
            let fields: [String: Any] = ["session_id": id, "label": id, "revision": 1, "windows": [] as [Any], "blocks": blocks]
            var s = try JSONDecoder().decode(SessionSnapshot.self, from: JSONSerialization.data(withJSONObject: fields))
            s.remote = remote
            return s
        }
        let box = ZurHost(id: "h1", name: "stuart", session: "ws2")
        let list = [try zur("giratina", pane: "t1", session: "s1"), try zur("web", pane: "t1", session: "s3", host: box)]
        let sessions = [try workspace("default", panes: ["t1", "t2"]),
                        try workspace("ws2", panes: ["t7"], remote: RemoteHost(id: "h1", label: "box", hostname: "box", user: nil, port: 22))]
        XCTAssertEqual(Captains.zur(pane: "t1", thread: "s1", sessions: sessions, in: list)?.name, "giratina", "moved into a user workspace")
        XCTAssertNil(Captains.zur(pane: "t2", thread: "s9", sessions: sessions, in: list), "a plain Claude pane")
        XCTAssertEqual(Captains.zur(pane: "t7", thread: "s3", sessions: sessions, in: list)?.id, "web@h1", "a remote Zur's tab, by its chat")
    }

    /// Closing a Zur's pane sends it home, and asks before it stops in its home; Open in Pane moves it here, but only
    /// on this Mac and not into another Zur's workspace. A lead gets the same as a member.
    @MainActor func testAZursPaneGoesHomeRatherThanEnds() throws {
        func zur(_ name: String, lead: String? = nil) throws -> Captain {
            var fields: [String: Any] = ["name": name, "agent": "claude", "cwd": "/", "dir": "/", "status": "idle", "message": "", "digest": "", "crew": [] as [Any]]
            if let lead { fields["lead"] = lead }
            return try JSONDecoder().decode(Captain.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let lead = try zur("giratina"), member = try zur("reshiram", lead: "giratina")
        XCTAssertEqual(Captains.members(of: lead, in: [lead, member]).listed.map(\.name), ["reshiram"])
        XCTAssertEqual(Captains.closing(isZur: false, inOwnWorkspace: false, remote: false), .close, "any other pane closes")
        XCTAssertEqual(Captains.closing(isZur: true, inOwnWorkspace: false, remote: true), .close, "a remote Zur's tab here only attaches")
        for c in [lead, member] {
            let home = Captains.home(c)
            XCTAssertEqual(home, "zur-\(c.name)")
            XCTAssertEqual(Captains.closing(isZur: true, inOwnWorkspace: false, remote: false), .sendBack, c.name)
            XCTAssertEqual(Captains.closing(isZur: true, inOwnWorkspace: true, remote: false), .confirmStop, c.name)
            XCTAssertEqual(Captains.opening(remote: false, home: home, current: "default", here: false), .move, "into a user workspace")
            XCTAssertEqual(Captains.opening(remote: false, home: home, current: "3f2a-uuid", here: true), .focus, "already here")
            XCTAssertEqual(Captains.opening(remote: false, home: home, current: "zur-victini", here: false), .jumpOnly, "not into another Zur's workspace")
            XCTAssertEqual(Captains.opening(remote: false, home: home, current: home, here: false), .move, "back into its own")
            XCTAssertEqual(Captains.opening(remote: true, home: home, current: "default", here: false), .jumpOnly, "a pane moves only on this Mac")
        }
        // Its pane in the tab in view shows its chat and requests: the panel shows "open in the tab" and no requests.
        XCTAssertEqual(Captains.inView("t7", tab: ["t1", "t7"]), "t7")
        XCTAssertNil(Captains.inView("t7", tab: ["t1"]), "in another tab: the panel shows its chat and requests")
        XCTAssertNil(Captains.inView(nil, tab: ["t1"]), "not running")
    }

    func testStatusWordsAreTheWidgets() {
        let words = ["working", "blocked", "error", "done", "idle", "starting", "closed", "exited", "paused"].map(ZurStatus.word)
        XCTAssertEqual(words, ["Working", "Needs you", "Error", "Done", "Idle", "Starting", "Not running", "Not running", "Paused"])
    }

    func testATeamSummaryCountsEachMemberOnce() {
        let s = TeamSummary([("blocked", 1), ("idle", 2), ("working", 0), ("done", 0), ("working", 1)])
        XCTAssertEqual([s.total, s.needsYou, s.working], [5, 3, 2], "blocked and asking counts once")
        let none = TeamSummary([])
        XCTAssertEqual([none.total, none.needsYou, none.working], [0, 0, 0])
    }

    func testTheTeamPillGroupsEachMemberOnce() throws {
        let groups = [("blocked", 0), ("idle", 1), ("error", 0), ("working", 0), ("starting", 0), ("idle", 0), ("done", 0), ("closed", 0), ("exited", 0)]
            .map { TeamGroup(status: $0.0, asks: $0.1) }
        XCTAssertEqual(groups, [.needsYou, .needsYou, .failed, .working, .working, .waiting, .done, .done, .done], "asking beats idle")
        XCTAssertEqual(TeamGroup.pill(groups).map(\.text), ["2 needs you", "1 failed", "2 working"])
        XCTAssertEqual(TeamGroup.pill([.done, .waiting]).map(\.text), [], "the pill says all quiet")
        XCTAssertEqual(TeamGroup.allCases.map(\.title), ["Needs you", "Failed", "Working", "Waiting", "Done"])

        func zur(_ name: String, status: String, crew: [[String: String]] = []) throws -> Captain {
            let fields: [String: Any] = ["name": name, "agent": "claude", "cwd": "/", "dir": "/", "status": status, "message": "m-\(name)", "digest": "",
                                         "crew": crew.map { $0.merging(["label": "", "message": ""]) { a, _ in a } }]
            return try JSONDecoder().decode(Captain.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let lead = try zur("boss", status: "blocked", crew: [["pane": "t1", "status": "working"]])
        let team = [try zur("api", status: "idle", crew: [["pane": "t3", "status": "error", "label": "fix"]]), try zur("ui", status: "done")]
        let rows = TeamRow.rows(lead: lead, team: team) { $0.name == "api" ? 1 : 0 }
        XCTAssertEqual(rows.map(\.name), ["t1", "api", "fix", "ui"], "the lead's crew, then each member and its crew; never the lead")
        XCTAssertEqual(rows.map(\.group), [.working, .needsYou, .failed, .done])
        XCTAssertEqual(rows.map(\.pane), ["t1", nil, "t3", nil])
        XCTAssertEqual(Set(rows.map(\.id)).count, 4)
    }

    func testThePillsWordsReadInLightMode() throws {
        func luminance(_ c: NSColor) -> Double {
            let c = c.usingColorSpace(.sRGB)!
            func lin(_ v: CGFloat) -> Double { let v = Double(v); return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin(c.redComponent) + 0.7152 * lin(c.greenComponent) + 0.0722 * lin(c.blueComponent)
        }
        let fill = luminance(NSColor(srgbRed: 0xE9 / 255, green: 0xE9 / 255, blue: 0xEB / 255, alpha: 1)) // the iPhone pill's grey, the darkest
        for status in ["working", "blocked", "error"] {
            var light = 0.0
            NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance { light = luminance(NSColor(ZurStatus.textColor(status))) }
            XCTAssertGreaterThanOrEqual((fill + 0.05) / (light + 0.05), 4.5, status)
        }
    }

    func testEachRequestIsResolvedOnceToWhoAsked() throws {
        func zur(_ name: String, lead: String? = nil, needs: [[String: Any]] = [], host: ZurHost? = nil) throws -> Captain {
            var fields: [String: Any] = ["name": name, "agent": "claude", "cwd": "/", "dir": "/", "status": "idle", "message": "", "digest": "", "crew": [] as [Any],
                                         "needs": needs.enumerated().map { i, n in n.merging(["id": i + 1, "kind": "question"]) { a, _ in a } }]
            if let lead { fields["lead"] = lead }
            var c = try JSONDecoder().decode(Captain.self, from: JSONSerialization.data(withJSONObject: fields))
            c.host = host
            return c
        }
        let box = ZurHost(id: "h1", name: "stuart", session: "ws2"), far = ZurHost(id: "h2", name: "far", session: "ws3")
        // boss > mid > deep: deep's request waits with boss, the top lead.
        let boss = try zur("boss", needs: [["text": "deep?", "zur": "deep"], ["text": "mine?"],
                                           ["text": "web?", "zur": "web@stuart", "remote_id": 4], ["text": "gone?", "zur": "gone@far", "remote_id": 2]])
        let web = try zur("web", needs: [["text": "web?", "zur": "web"]], host: box)
        let list = [boss, try zur("mid", lead: "boss"), try zur("deep", lead: "mid"), web, try zur("deep", host: far)]
        let reqs = Captain.requests(in: list).map { "\($0.need.text) \($0.asker.id) on \($0.holder.id)" }
        XCTAssertEqual(reqs, ["deep? deep on boss", "mine? boss on boss", "gone? boss on boss", "web? web@h1 on web@h1"],
                       "a mirror of a listed member is skipped; one whose host isn't read stays, with its holder")
    }
}

import XCTest
@testable import Zurafa

@MainActor final class ZurWorkspaceTests: XCTestCase {
    func zur(_ name: String, pane: String? = nil, host: ZurHost? = nil) throws -> Captain {
        var fields: [String: Any] = ["name": name, "agent": "claude", "cwd": "/", "dir": "/", "status": "idle", "message": "", "digest": "", "crew": [] as [Any]]
        if let pane { fields["pane"] = pane }
        var c = try JSONDecoder().decode(Captain.self, from: JSONSerialization.data(withJSONObject: fields))
        c.host = host
        return c
    }
    func session(_ id: String, _ label: String, tabs: [[String]] = [], hidden: [String]? = nil, remote: RemoteHost? = nil) -> SessionSnapshot {
        let windows = tabs.enumerated().map { i, panes in
            WindowSnapshot(windowID: "w\(i)", label: "", layout: panes.dropFirst().reduce(.pane(panes[0])) { .split(axis: .horizontal, ratio: 0.5, first: $0, second: .pane($1)) },
                           selectedBlock: panes[0], zoomedBlock: nil)
        }
        return SessionSnapshot(sessionID: id, label: label, remote: remote, revision: 1, activeWindow: nil, windows: windows, blocks: [:], hidden: hidden)
    }

    func testOnlyALocalZursOwnWorkspaceFolds() throws {
        let box = ZurHost(id: "h1", name: "box", session: "ws2")
        let list = [try zur("reshiram", pane: "t1"), try zur("web", host: box)]
        XCTAssertTrue(session("zur-reshiram", "zur: reshiram").isZurWorkspace(in: list), "a Zur on this Mac")
        XCTAssertTrue(session("zur-reshiram", "renamed").isZurWorkspace(in: list), "by its id, whatever its label")
        XCTAssertFalse(session("zur-old", "zur: old").isZurWorkspace(in: list), "an archived Zur's stays a workspace")
        XCTAssertFalse(session("zur-web", "zur: web").isZurWorkspace(in: list), "a remote Zur has no workspace here")
        let remote = RemoteHost(id: "h1", label: "box", hostname: "box", user: nil, port: 22)
        XCTAssertFalse(session("zur-reshiram", "zur: reshiram", remote: remote).isZurWorkspace(in: list), "a remote workspace")
        XCTAssertFalse(session("default", "Zurafa").isZurWorkspace(in: list))
    }

    func testBeforeTheListIsReadItsLabelDecides() {
        XCTAssertTrue(session("zur-reshiram", "zur: reshiram").isZurWorkspace(in: nil))
        XCTAssertFalse(session("zur-reshiram", "Reshiram's").isZurWorkspace(in: nil))
        XCTAssertFalse(session("default", "zur: default").isZurWorkspace(in: nil))
        XCTAssertFalse(session("zur-old", "zur: old").isZurWorkspace(in: []), "read, and no such Zur")
    }

    func testTheRowListsTheWorkspacesPanesButTheZursOwn() throws {
        let c = try zur("reshiram", pane: "t1")
        XCTAssertEqual(Captains.workspacePanes(of: c, in: session("zur-reshiram", "zur: reshiram", tabs: [["t1"], ["t2", "t3"]], hidden: ["t4"])),
                       ["t2", "t3", "t4"])
        XCTAssertEqual(Captains.workspacePanes(of: c, in: session("zur-reshiram", "zur: reshiram", tabs: [["t1"]])), [], "only the Zur: no ▸")
        // Its pane opened in a user workspace (Open in Pane): the crew left behind still show.
        XCTAssertEqual(Captains.workspacePanes(of: c, in: session("zur-reshiram", "zur: reshiram", tabs: [["t2"]])), ["t2"])
        XCTAssertEqual(Captains.workspacePanes(of: c, in: session("zur-reshiram", "zur: reshiram")), [], "no tabs at all")
        XCTAssertEqual(Captains.workspacePanes(of: try zur("closed"), in: session("zur-closed", "zur: closed", tabs: [["t9"]])), ["t9"], "a closed Zur has no pane")
    }

    func testTheSwitchIsOffUnlessTheConfigSaysShow() {
        XCTAssertFalse(ZurafaConfigLoader.parse("").style.showZurWorkspaces)
        XCTAssertTrue(ZurafaConfigLoader.parse("zur-workspaces = Show").style.showZurWorkspaces)
        XCTAssertFalse(ZurafaConfigLoader.parse("zur-workspaces = hide").style.showZurWorkspaces)
        XCTAssertFalse(ZurafaConfigLoader.parse("zur-workspaces = maybe").style.showZurWorkspaces)
    }
}

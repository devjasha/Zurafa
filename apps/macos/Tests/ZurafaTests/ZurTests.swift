import CoreGraphics
import XCTest
@testable import Zurafa

final class ZurTests: XCTestCase {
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
    }
}

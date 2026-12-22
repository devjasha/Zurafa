import AppKit
import SwiftUI
import XCTest
@testable import Zurafa

@MainActor final class AppIconsTests: XCTestCase {
    func testOriginalStaysTheShippedIcon() {
        XCTAssertTrue(AppIcons.image(nil) === appIcon)
        XCTAssertTrue(AppIcons.image("original") === appIcon)
        XCTAssertTrue(AppIcons.image("neon") === appIcon)
        XCTAssertTrue(AppIcons.image("../brands/claude") === appIcon)
    }

    func testEveryAlternateShips() {
        for (id, _) in AppIcons.all where id != "original" {
            let image = AppIcons.image(id)
            XCTAssertFalse(image === appIcon, id)
            XCTAssertEqual(image.size.width, 512, id)
        }
    }

    /// Off-screen shot of the Interface pane's App Icon box when ZURAFA_SHOTS names a folder.
    func testShots() throws {
        guard let dir = ProcessInfo.processInfo.environment["ZURAFA_SHOTS"] else { throw XCTSkip("set ZURAFA_SHOTS to render") }
        let defaults = UserDefaults.standard, before = defaults.string(forKey: AppIcons.key)
        defer { defaults.set(before, forKey: AppIcons.key) }
        for (choice, dark) in [("original", false), ("christmas", true)] {
            defaults.set(choice, forKey: AppIcons.key)
            let host = NSHostingView(rootView: Form { AppIconSection() }.formStyle(.grouped).frame(width: 520, height: 330)
                .environment(\.colorScheme, dark ? .dark : .light))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 330), styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.8))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("mac-app-icon-\(choice)-\(dark ? "dark" : "light").png"))
        }
    }
}

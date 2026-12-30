import XCTest

/// The iPhone's own Hermes client (apps/ios/ZurafaMobile/HermesRules.swift, linked into this target), and how the
/// iPhone's sources handle the key: no real key, no network.
final class HermesRulesTests: XCTestCase {
    func testOnlyHttpsToTailscaleDevices() {
        XCTAssertNil(HermesRules.refusal("https://stuart-1.tail1234.ts.net:8642"))
        XCTAssertNil(HermesRules.refusal("https://100.101.102.103:8642"))
        XCTAssertNil(HermesRules.refusal("https://[fd7a:115c:a1e0::1]:8642"))
        XCTAssertNotNil(HermesRules.refusal("http://stuart-1.tail1234.ts.net:8642"), "plain http")
        XCTAssertNotNil(HermesRules.refusal("https://hermes.example.com"), "outside the tailnet")
        XCTAssertNotNil(HermesRules.refusal("https://100.64.evil.com"), "a name, not an address")
        XCTAssertNotNil(HermesRules.refusal("https://100.128.0.1"), "outside 100.64.0.0/10")
        XCTAssertNotNil(HermesRules.refusal("https://ts.net.evil.com"))
        XCTAssertNotNil(HermesRules.refusal("https://me@stuart-1.tail1234.ts.net"))
        XCTAssertNotNil(HermesRules.refusal(""))
    }

    func testTabsLeaveOutCronHiddenArchivedChildrenAndClosedOnes() {
        let sessions: [[String: Any]] = [
            ["id": "old", "source": "api_server", "title": "Old one", "last_active": 10],
            ["id": "a1", "source": "api_server", "title": "Plan the trip", "last_active": 90, "parent_session_id": NSNull()],
            ["id": "cr1", "source": "cron", "title": "Nightly", "last_active": 89],
            ["id": "h1", "source": "api_server", "title": "Hidden", "hidden": true, "last_active": 88],
            ["id": "ar1", "source": "api_server", "title": "Archived", "archived": true, "last_active": 87],
            ["id": "k1", "source": "api_server", "title": "Child", "is_internal_child": true, "last_active": 86],
            ["id": "k2", "source": "api_server", "title": "Child", "parent_session_id": "a1", "last_active": 86],
            ["id": "p1", "source": "api_server", "title": NSNull(), "preview": "What is the weather like tomorrow in Hamburg and in Berlin?", "last_active": 85],
            ["id": "x1", "source": "api_server", "title": "Closed on the Mac", "last_active": 84],
        ]
        XCTAssertEqual(HermesRules.visible(sessions, hidden: ["x1"]), [
            HermesListed(session: "a1", title: "Plan the trip"),
            HermesListed(session: "p1", title: "What is the weather like tomorrow in…"),
            HermesListed(session: "old", title: "Old one"),
        ])
    }

    func testPagesThroughHasMore() async throws {
        var asked: [Int] = []
        let rows = (0..<5).map { ["id": "s\($0)"] }
        let all = try await HermesRules.pages { offset in
            asked.append(offset)
            let page = Array(rows[offset..<min(offset + 2, rows.count)])
            return ["object": "list", "data": page, "has_more": offset + 2 < rows.count] as [String: Any]
        }
        XCTAssertEqual(asked, [0, 2, 4])
        XCTAssertEqual(all.compactMap { $0["id"] as? String }, ["s0", "s1", "s2", "s3", "s4"])
        // A Hermes without the list answers something else: no tabs from it, no endless asking.
        let none = try await HermesRules.pages { _ in ["detail": "Not Found"] as [String: Any] }
        XCTAssertTrue(none.isEmpty)
    }

    func testUnreachableHermesIsABannerNotAnError() {
        for code in [URLError.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .timedOut, .networkConnectionLost] {
            XCTAssertTrue(HermesRules.isUnreachable(URLError(code)))
            XCTAssertEqual(HermesRules.describe(URLError(code)), "Hermes isn't reachable. Is Tailscale on?")
        }
        XCTAssertFalse(HermesRules.isUnreachable(HermesFailure("Hermes refused the API key (bad key)")))
        XCTAssertFalse(HermesRules.isUnreachable(URLError(.serverCertificateUntrusted)), "a wrong certificate is no outage")
    }

    private func decode(_ lines: [String]) -> [[String: Any]] {
        lines.map { try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
    }

    func testAStreamBecomesTheDaemonsLines() {
        // Events as Hermes sends them; URLSession's `lines` drops the blank lines between them.
        let stream = [
            ": keepalive",
            "event: assistant.delta", #"data: {"delta": "Let me "}"#,
            "event: assistant.delta", #"data: {"delta": "look."}"#,
            "event: assistant.commentary", #"data: {"message_id": "m1", "text": "Let me look.", "already_streamed": true}"#,
            "event: tool.started", #"data: {"tool_call_id": "t1", "tool": "terminal", "preview": "ls"}"#,
            "event: tool.completed", #"data: {"tool_call_id": "t1", "preview": "a.txt"}"#,
            "data: [DONE]",
            "event: assistant.delta", #"data: {"delta": "One file."}"#,
            "event: run.completed", "data: {}",
        ]
        var sse = HermesSSE(), turn = HermesTurn()
        var lines: [String] = []
        for l in stream { if let (name, v) = sse.line(l) { lines += turn.event(name, v) } }
        lines += turn.flush()
        let v = decode(lines)
        XCTAssertEqual(v.map { $0["kind"] as? String }, ["assistant", "tool", "result", "assistant"])
        XCTAssertEqual(v[0]["text"] as? String, "Let me look.")
        XCTAssertEqual(v[1]["tool"] as? String, "terminal")
        XCTAssertEqual(v[2]["for"] as? String, v[1]["id"] as? String)
        XCTAssertEqual(v[2]["ok"] as? Bool, true)
        XCTAssertEqual(v[3]["text"] as? String, "One file.")
        XCTAssertTrue(turn.ended)
        var failing = HermesTurn()
        XCTAssertEqual(decode(failing.event("run.failed", ["error": "out of tokens"]))[0]["text"] as? String, "Hermes failed: out of tokens")
    }

    func testHistoryBecomesTheDaemonsLines() {
        let history: [String: Any] = ["messages": [
            ["role": "user", "content": "hi"],
            ["role": "assistant", "content": "", "tool_calls": [["id": "c1", "function": ["name": "ls", "arguments": "{}"]]]],
            ["role": "tool", "tool_call_id": "c1", "content": "a.txt"],
            ["role": "assistant", "content": [["type": "text", "text": "One file."]]],
        ]]
        let v = decode(HermesRules.history(history))
        XCTAssertEqual(v.map { $0["kind"] as? String }, ["user", "tool", "result", "assistant"])
        XCTAssertEqual(v[2]["for"] as? String, v[1]["id"] as? String)
        XCTAssertEqual(v[3]["text"] as? String, "One file.")
        XCTAssertEqual(HermesRules.mode, #"{"kind":"mode","mode":"full"}"#, "the chat screen starts a chat at this line")
    }

    func testImagesGoAsDataURLsAndOtherFilesAreRefused() throws {
        XCTAssertEqual(try HermesRules.input(text: "hi", images: []) as? String, "hi")
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2])
        let parts = try XCTUnwrap(try HermesRules.input(text: "look", images: [png]) as? [[String: Any]])
        XCTAssertEqual(parts.first?["text"] as? String, "look")
        XCTAssertTrue(((parts.last?["image_url"] as? [String: Any])?["url"] as? String)?.hasPrefix("data:image/png;base64,") == true)
        XCTAssertThrowsError(try HermesRules.input(text: "", images: [Data("hello".utf8)]))
        XCTAssertThrowsError(try HermesRules.input(text: "", images: [Data([0xFF, 0xD8, 0xFF]) + Data(count: 8 << 20)]), "over 7 MB")
        XCTAssertEqual(HermesRules.shown("look", images: 2), "look\n🖼 image\n🖼 image")
    }

    // MARK: The key in the iPhone's sources

    private func source(_ name: String) throws -> String {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../ios/ZurafaMobile").standardized
        return try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }

    private func iosSources() throws -> [String: String] {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../ios/ZurafaMobile").standardized
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") }
        return try Dictionary(uniqueKeysWithValues: names.map { ($0, try source($0)) })
    }

    /// Victini's should: the export of the Mac's key is never asked for without the user's tap.
    func testTheMacsKeyIsAskedForOnlyFromTheButtonsTap() throws {
        let all = try iosSources()
        let asking = all.filter { $0.value.contains("ui.hermes.export") }
        XCTAssertEqual(Array(asking.keys), ["HermesDirect.swift"], "one place asks the Mac for the key")
        let text = try XCTUnwrap(asking["HermesDirect.swift"])
        XCTAssertEqual(text.components(separatedBy: "ui.hermes.export").count, 2, "and asks once")
        // That place is takeKeyFromMac, and its one caller is a Button's action.
        let fn = try XCTUnwrap(text.range(of: "private func takeKeyFromMac()"))
        let export = try XCTUnwrap(text.range(of: "ui.hermes.export"))
        let next = text.range(of: "private func ", range: fn.upperBound..<text.endIndex)?.lowerBound ?? text.endIndex
        XCTAssertTrue(fn.upperBound < export.lowerBound && export.upperBound < next, "inside takeKeyFromMac")
        let calls = all.values.flatMap { $0.components(separatedBy: "\n") }.filter { $0.contains("takeKeyFromMac()") && !$0.contains("func takeKeyFromMac") }
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(calls.first?.contains("Button(") == true, calls.first ?? "")
        // The key it gets goes straight to the Keychain, through configure.
        XCTAssertTrue(text.contains("try direct.configure(url: url, key: key)"))
    }

    /// The daemon's Keychain hint (allow Zurafa in the Keychain) shows wherever Hermes' state does: Mac and iPhone Settings.
    func testBothSettingsShowTheDaemonsKeychainHint() throws {
        XCTAssertTrue(try source("HermesDirect.swift").contains("if let keychain = mac.hermes?.keychain"))
        let mac = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/Zurafa/Hermes.swift").standardized
        XCTAssertTrue(try String(contentsOf: mac, encoding: .utf8).contains("if let failed = status?.keychain"))
    }

    func testTheKeyStaysInTheKeychainAndNothingLogs() throws {
        let direct = try source("HermesDirect.swift")
        XCTAssertTrue(direct.contains("kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly"))
        XCTAssertTrue(direct.contains("kSecAttrSynchronizable as String: false"), "never synced to iCloud")
        for name in ["HermesDirect.swift", "HermesRules.swift", "HermesScreen.swift"] {
            let text = try source(name)
            for logger in ["print(", "NSLog(", "os_log(", "Logger(", "debugPrint(", "dump("] {
                XCTAssertFalse(text.contains(logger), "\(name) logs with \(logger)")
            }
            // Only the Keychain holds it: no AppStorage or UserDefaults entry named like a key.
            XCTAssertFalse(text.range(of: #"(AppStorage|forKey:)\s*\(?"[^"]*[Kk]ey""#, options: .regularExpression) != nil, name)
        }
    }
}

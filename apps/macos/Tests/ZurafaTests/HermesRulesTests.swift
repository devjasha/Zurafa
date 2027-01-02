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
            XCTAssertEqual(HermesRules.describe(URLError(code)), "Hermes ist nicht erreichbar. Ist Tailscale an?")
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
        XCTAssertEqual(decode(failing.event("run.failed", ["error": "out of tokens"]))[0]["text"] as? String, "Hermes ist fehlgeschlagen: out of tokens")
    }

    /// A run's events as `/v1/runs/{id}/events` sends them (Hermes v0.23.1): `id:` lines, the name inside `data`,
    /// keepalives; a background download hands the whole stream over as one file.
    func testTheEndOfARunComesFromItsEventFile() {
        let file = """
        : open

        id: 0
        data: {"event": "tool.started", "run_id": "run_1", "tool": "web_search", "preview": "weather", "tool_call_id": "t1", "seq": 0}

        : keepalive

        id: 1
        data: {"event": "tool.completed", "run_id": "run_1", "tool": "web_search", "error": true, "tool_call_id": "t1", "preview": "offline", "seq": 1}

        id: 2
        data: {"event": "message.delta", "run_id": "run_1", "delta": "Rain, ", "seq": 2}

        id: 3
        data: {"event": "run.queued", "run_id": "run_1", "seq": 3}

        id: 4
        data: {"event": "message.delta", "run_id": "run_1", "delta": "9 °C.", "seq": 4}

        id: 5
        data: {"event": "run.completed", "run_id": "run_1", "output": "Rain, 9 °C.", "completed": true, "seq": 5}

        : stream closed
        """
        let events = HermesRules.events(file)
        XCTAssertEqual(events.map(\.name), ["tool.started", "tool.completed", "message.delta", "run.queued", "message.delta", "run.completed"])
        XCTAssertEqual(events.last?.data["seq"] as? Int, 5)
        var turn = HermesTurn()
        var lines: [String] = []
        for (i, e) in events.enumerated() {
            lines += turn.event(e.name, e.data)
            XCTAssertEqual(turn.ended, i == events.count - 1, "only the run's end ends it, not \(e.name)")
        }
        let v = decode(lines)
        XCTAssertEqual(v.map { $0["kind"] as? String }, ["tool", "result", "assistant"])
        XCTAssertEqual(v[1]["ok"] as? Bool, false, "error: true is a failed tool")
        XCTAssertEqual(v[2]["text"] as? String, "Rain, 9 °C.")
        XCTAssertEqual(events.compactMap { HermesRules.runEnd($0.data) }, [.completed("Rain, 9 °C.")])
        // A download cut off before the end has none: HermesDirect asks GET /v1/runs/{id} then.
        XCTAssertTrue(HermesRules.events(String(file.prefix(300))).allSatisfy { HermesRules.runEnd($0.data) == nil })
        XCTAssertTrue(HermesRules.events("").isEmpty)
    }

    func testARunStandsAsGetRunSaysIt() {
        XCTAssertNil(HermesRules.runEnd(["status": "running"]))
        XCTAssertNil(HermesRules.runEnd(["status": "queued"]))
        XCTAssertNil(HermesRules.runEnd(["status": "waiting_for_approval"]))
        XCTAssertEqual(HermesRules.runEnd(["status": "completed", "output": "Done."]), .completed("Done."))
        XCTAssertEqual(HermesRules.runEnd(["status": "failed", "error": "out of tokens"]), .failed("out of tokens"))
        XCTAssertEqual(HermesRules.runEnd(["status": "interrupted", "error": "The gateway restarted before this run settled."]), .interrupted)
        XCTAssertEqual(HermesRules.runEnd(["event": "run.cancelled"]), .interrupted)
        XCTAssertEqual(HermesRules.runEnd(["event": "run.failed"]), .failed("unknown error"))
        XCTAssertNil(HermesRules.runEnd(["event": "message.delta"]))
    }

    /// The outbox: every prompt goes out once on its own (same id, so Hermes replays instead of running it twice);
    /// after that, or once Hermes' 24 h for the key may be over, the user decides.
    func testTheOutboxSendsAgainOnceUnderTheSameID() {
        let now = Date()
        let sending = HermesOutgoing(id: "a", chat: "s1", state: .sending, at: now.addingTimeInterval(-60))
        XCTAssertEqual(HermesRules.next(sending, now: now), .resend)
        var again = sending
        again.retried = true
        XCTAssertEqual(HermesRules.next(again, now: now), .unclear, "a second time: Status unklar · erneut senden?")
        XCTAssertEqual(HermesRules.next(HermesOutgoing(id: "b", chat: "s1", state: .sending, at: now.addingTimeInterval(-21 * 3600)), now: now), .unclear,
                       "older than Hermes keeps the key: never on its own")
        let failed = HermesOutgoing(id: "c", chat: "s1", state: .failed, at: now)
        XCTAssertEqual(HermesRules.next(failed, now: now), .resend)
        var failedTwice = failed
        failedTwice.retried = true
        XCTAssertEqual(HermesRules.next(failedTwice, now: now), .none, "its line's link sends it")
        XCTAssertEqual(HermesRules.next(HermesOutgoing(id: "d", chat: "s1", state: .sent, at: now, run: "run_1"), now: now), .check)
        // Kept on disk as JSON and read back the same.
        var full = HermesOutgoing(id: "e", chat: "s1", state: .sent, at: Date(timeIntervalSince1970: 1_800_000_000), run: "run_2", seq: 7)
        full.restarts = 2
        XCTAssertEqual(try JSONDecoder().decode(HermesOutgoing.self, from: JSONEncoder().encode(full)), full)
        // An entry written before `shown` existed still reads: an outbox is never dropped for a new field.
        let old = #"{"id":"f","chat":"s1","state":"failed","at":0,"retried":true,"restarts":0}"#
        XCTAssertNil(try JSONDecoder().decode(HermesOutgoing.self, from: Data(old.utf8)).shown)
    }

    /// `/v1/runs` takes a message list whose last item's content it uses as is: images go as one user message.
    func testARunsBodyBindsTheSessionAndKeepsImages() throws {
        let text = HermesRules.runBody(input: "Hallo", session: "s1")
        XCTAssertEqual(text["input"] as? String, "Hallo")
        XCTAssertEqual(text["session_id"] as? String, "s1")
        let parts = try HermesRules.input(text: "What is this?", images: [Data([0x89, 0x50, 0x4E, 0x47, 0, 0, 0, 0, 0, 0, 0, 0])])
        let body = HermesRules.runBody(input: parts, session: "s2")
        let messages = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0]["role"] as? String, "user")
        let content = try XCTUnwrap(messages[0]["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["text", "image_url"])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(body))
    }

    func testARetryLineLinksItsPrompt() {
        let v = decode([HermesRules.retry("Nicht gesendet", link: "tippen zum Wiederholen", id: "A-1")])[0]
        XCTAssertEqual(v["kind"] as? String, "assistant")
        XCTAssertEqual(v["text"] as? String, "Nicht gesendet · [tippen zum Wiederholen](zurafa://hermes/retry?id=A-1)")
        XCTAssertEqual(HermesRules.notice(.completed(String(repeating: "x", count: 300)), name: "Hermes").body.count, 181)
        XCTAssertEqual(HermesRules.notice(.completed(""), name: "Hermes").body, "Fertig.")
        XCTAssertEqual(HermesRules.notice(.failed("out of tokens"), name: "Hermes").title, "Hermes · fehlgeschlagen")
        XCTAssertEqual(HermesRules.notice(.interrupted, name: "Hermes").body, "Hermes wurde unterbrochen.")
    }

    /// Victini's shoulds on the key: never in a URL, the background downloads stop when it goes, runs go with an
    /// Idempotency-Key, and /chat/stream (which Hermes interrupts when the app leaves) is gone.
    func testRunsKeepTheKeyInTheHeaderAndStopWithIt() throws {
        let direct = try source("HermesDirect.swift"), runs = try source("HermesRuns.swift")
        XCTAssertFalse(direct.contains("/chat/stream"))
        XCTAssertTrue(direct.contains(#"r.setValue(id, forHTTPHeaderField: "Idempotency-Key")"#))
        XCTAssertTrue(direct.contains("r.httpBody = try Data(contentsOf: Self.body(id))"), "a resend sends the same body")
        XCTAssertEqual(direct.components(separatedBy: #"forHTTPHeaderField: "Authorization""#).count, 2, "the key goes in one place")
        XCTAssertFalse((direct + runs).contains("api_key="), "never as a query")
        let reset = try XCTUnwrap(direct.range(of: "private func reset()"))
        XCTAssertTrue(direct[reset.upperBound...].prefix(600).contains("HermesRuns.shared.stopAll()"), "forget and configure stop the downloads")
        XCTAssertTrue(runs.contains("completionHandler(nil)"), "no redirects in the background either")
        XCTAssertTrue(runs.contains("try? FileManager.default.removeItem(at: location)"), "the events file goes at once")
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

    func testTheZurafaCommentIsTakenOutAndChecked() throws {
        let a = HermesRules.answer("Passt das?\n<!-- zurafa: {\"replies\":[\"Ja\"]} -->\n<!-- zurafa: {\"replies\":[\"Ja \u{202E}bitte\",\"zwei\\nZeilen\",\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\",\"vier\"],\"draft\":true,\"run\":\"rm\"} -->")
        XCTAssertEqual(a["text"] as? String, "Passt das?", "every comment goes")
        XCTAssertEqual(a["replies"] as? [String], ["Ja bitte"], "the last one counts: 3 at most, one line, ≤ 40, bidi out")
        XCTAssertEqual(a["draft"] as? Bool, true)
        let broken = HermesRules.answer("Hi <!-- zurafa: {nope -->")
        XCTAssertEqual(broken["text"] as? String, "Hi")
        XCTAssertNil(broken["replies"]); XCTAssertNil(broken["draft"])
        XCTAssertNil(HermesRules.answer("x <!-- zurafa: {\"draft\":1} -->")["draft"], "only draft: true")
        XCTAssertEqual(HermesRules.answer("a <!-- note --> b")["text"] as? String, "a <!-- note --> b")
        // Never in the notification, the run's stream or the history; a user's pasted comment counts for nothing.
        XCTAssertEqual(HermesRules.notice(.completed("Fertig! <!-- zurafa: {\"replies\":[\"Danke\"]} -->"), name: "Hermes").body, "Fertig!")
        var turn = HermesTurn()
        _ = turn.event("message.delta", ["delta": "So? <!-- zurafa: {\"replies\":[\"Ja\"]} -->"])
        let line = try XCTUnwrap(turn.event("run.completed", [:]).first)
        XCTAssertFalse(line.contains("zurafa:"))
        XCTAssertTrue(line.contains(#""replies":["Ja"]"#))
        let h = HermesRules.history(["messages": [["role": "user", "content": "x <!-- zurafa: {\"replies\":[\"y\"]} -->"],
                                                  ["role": "assistant", "content": "<!-- zurafa: {\"replies\":[\"y\"]} -->"]]])
        XCTAssertEqual(h.count, 1, "an answer that is only a comment is no line")
        XCTAssertFalse(h[0].contains("\"replies\""))
    }

    func testHermesImagesAreKeptPerSessionAndComeBackAfterAReload() throws {
        let tags = { (t: String) in HermesMedia.tags(t).map { (String(t[$0.range]), $0.path) } }
        XCTAssertEqual(tags("a MEDIA:/x/a.png. b `MEDIA:/x/b.png` MEDIA:'/x/c.png' MEDIA: \"/x/d.png\"").map { "\($0.0)|\($0.1)" },
                       ["MEDIA:/x/a.png|/x/a.png", "`MEDIA:/x/b.png`|/x/b.png", "MEDIA:'/x/c.png'|/x/c.png", "MEDIA: \"/x/d.png\"|/x/d.png"])
        XCTAssertTrue(HermesMedia.tags("MEDIA: `open").isEmpty)
        let (a, b) = ("data:image/png;base64,QUFB", "data:image/png;base64,QkJC")
        // /big.png stayed a tag (too large for Hermes to inline): the rest line up.
        let learned = try XCTUnwrap(HermesMedia.learn(streamed: "Look MEDIA:/a.png MEDIA:/big.png  MEDIA:/b.png", finished: "Look ![image](\(a)) MEDIA:/big.png ![image](\(b))"))
        XCTAssertEqual(learned.images.map(\.path), ["/a.png", "/b.png"])
        XCTAssertEqual(learned.images.map(\.url), [a, b])
        XCTAssertEqual(learned.key, HermesMedia.key("Look MEDIA:/a.png\nMEDIA:/big.png MEDIA:/b.png"), "the stored answer has the same key")
        XCTAssertNil(HermesMedia.learn(streamed: "MEDIA:/a.png", finished: "![image](data:image/svg+xml;base64,PHN2Zz4=)"), "images only")
        XCTAssertNil(HermesMedia.learn(streamed: "MEDIA:/a.bmp", finished: "![image](data:image/bmp;base64,Qk0=)"), "no chat shows BMP")
        // A run whose output came inlined: the line shows the image, the turn hands it to the cache.
        var turn = HermesTurn()
        _ = turn.event("message.delta", ["delta": "Chart: MEDIA:/tmp/c.png"])
        let line = try XCTUnwrap(turn.event("run.completed", ["output": "Chart: ![image](\(a))"]).first)
        XCTAssertTrue(line.contains(a))
        XCTAssertEqual(turn.learned?.images.map(\.path), ["/tmp/c.png"])
        // Per session and answer, on disk: Hermes overwrites /shot.png daily; only monday's answer came inlined.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hermes-media-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let monday = try XCTUnwrap(HermesMedia.learn(streamed: "Monday: MEDIA:/shot.png", finished: "Monday: ![image](\(a))"))
        HermesMedia.remember("s1", key: monday.key, monday.images, in: dir)
        let twice = try XCTUnwrap(HermesMedia.learn(streamed: "Twice: MEDIA:/shot.png MEDIA:/shot.png", finished: "Twice: ![image](\(a)) ![image](\(b))"))
        HermesMedia.remember("s1", key: twice.key, twice.images, in: dir)
        HermesMedia.remember("s2", key: HermesMedia.key("Other"), [("/other.png", b)], in: dir)
        let kept = HermesMedia.remembered("s1", in: dir)
        XCTAssertEqual(kept.count, 2, "per session, per answer")
        let h = decode(HermesRules.history(["messages": [["role": "user", "content": "Monday: MEDIA:/shot.png"],
                                                         ["role": "assistant", "content": "Monday: MEDIA:/shot.png"],
                                                         ["role": "assistant", "content": "Tuesday: MEDIA:/shot.png"],
                                                         ["role": "assistant", "content": "Twice: MEDIA:/shot.png `MEDIA:/shot.png`"]]], images: kept))
        XCTAssertEqual(h.map { $0["text"] as? String }, ["Monday: MEDIA:/shot.png", "Monday: ![image](\(a))", "Tuesday: MEDIA:/shot.png",
                                                         "Twice: ![image](\(a)) ![image](\(b))"],
                       "a user's line stays; tuesday never gets monday's image; in order within an answer")
        XCTAssertEqual(HermesMedia.inline("Monday: MEDIA:/shot.png MEDIA:/shot.png", kept), "Monday: ![image](\(a)) MEDIA:/shot.png", "past its images: the note")
    }

    func testTheImageCacheKeepsToItsSize() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hermes-cap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let big = "data:image/png;base64," + String(repeating: "A", count: 5 << 20)
        for n in 0..<14 {
            HermesMedia.remember("s\(n)", key: "k", [("/p.png", big)], in: dir)
            Thread.sleep(forTimeInterval: 0.01)
        }
        let total = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .compactMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }.reduce(0, +)
        XCTAssertLessThanOrEqual(total, HermesMedia.cap)
        XCTAssertFalse(HermesMedia.remembered("s13", in: dir).isEmpty, "the newest stays")
        XCTAssertTrue(HermesMedia.remembered("s0", in: dir).isEmpty, "the oldest went")
    }

    func testImagesGoAsDataURLsAndOtherFilesAreRefused() throws {
        XCTAssertEqual(try HermesRules.input(text: "hi", images: []) as? String, "hi")
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2])
        let parts = try XCTUnwrap(try HermesRules.input(text: "look", images: [png]) as? [[String: Any]])
        XCTAssertEqual(parts.first?["text"] as? String, "look")
        XCTAssertTrue(((parts.last?["image_url"] as? [String: Any])?["url"] as? String)?.hasPrefix("data:image/png;base64,") == true)
        XCTAssertThrowsError(try HermesRules.input(text: "", images: [Data("hello".utf8)]))
        XCTAssertThrowsError(try HermesRules.input(text: "", images: [Data([0xFF, 0xD8, 0xFF]) + Data(count: 8 << 20)]), "over 7 MB")
        // The user's line shows the images, as Hermes' history of the message reads (B3); over 5 MB a line.
        let url = "data:image/png;base64," + png.base64EncodedString()
        XCTAssertEqual(HermesRules.shown("look", images: [png, png]), "look\n![image](\(url))\n\n![image](\(url))")
        XCTAssertEqual(HermesRules.shown("", images: [png]), "![image](\(url))")
        XCTAssertEqual(HermesRules.shown("big", images: [Data([0xFF, 0xD8, 0xFF]) + Data(count: 6 << 20)]), "big\n🖼 Bild")
        let stored = ["role": "user", "content": [["type": "text", "text": "look"], ["type": "image_url", "image_url": ["url": url]]]] as [String: Any]
        XCTAssertEqual(HermesRules.text(stored), HermesRules.shown("look", images: [png]))
        XCTAssertEqual(HermesRules.text(["content": [["type": "image_url", "image_url": ["url": "https://x.org/a.png"]]]]), "🖼 Bild", "only data URLs are kept")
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
        for name in ["HermesDirect.swift", "HermesRules.swift", "HermesScreen.swift", "HermesRuns.swift"] {
            let text = try source(name)
            for logger in ["print(", "NSLog(", "os_log(", "Logger(", "debugPrint(", "dump("] {
                XCTAssertFalse(text.contains(logger), "\(name) logs with \(logger)")
            }
            // Only the Keychain holds it: no AppStorage or UserDefaults entry named like a key.
            XCTAssertFalse(text.range(of: #"(AppStorage|forKey:)\s*\(?"[^"]*[Kk]ey""#, options: .regularExpression) != nil, name)
        }
    }
}

import CryptoKit
import Foundation

/// The iPhone's own Hermes client, apart from the network and the Keychain: which addresses it talks to, which
/// sessions are tabs, and Hermes' answers as the same chat lines the Mac's daemon serves (hermes.rs), so the chat
/// screen reads both alike. Linked into the Mac's tests (apps/macos/Tests/ZurafaTests/HermesRules.swift).
enum HermesRules {
    enum Target: Equatable { case fresh, chat(String), closed, newest }

    /// Where a message (or a read) goes, so it never lands in another chat than the one meant. `new`: a chat of its
    /// own. A chat asked for: exactly that one while this iPhone knows it (listed, the pending one, or with lines or a
    /// run here though Hermes' list doesn't have it yet), `closed` once it was hidden or is unknown. Nothing asked: the newest.
    static func target(asked: String?, new: Bool, pending: String?, shown: [String], known: Set<String>, hidden: Set<String>) -> Target {
        if new { return .fresh }
        guard let asked else { return .newest }
        if asked == pending || shown.contains(asked) || (known.contains(asked) && !hidden.contains(asked)) { return .chat(asked) }
        return .closed
    }

    /// What a chat closed here or elsewhere shows instead of another chat's lines (one fixed id: read again, no second line).
    static let closed = line(["kind": "assistant", "id": "hermes-closed", "text": "Dieser Chat wurde geschlossen. Unter ☰ findest du die anderen."])

    /// A chat's first line, as `zurafa-orch follow` starts one.
    static let mode = #"{"kind":"mode","mode":"full"}"#
    static let unreachableText = "Hermes ist nicht erreichbar. Ist Tailscale an?"

    /// Errors that mean Hermes can't be reached (Tailscale off, no network, the server down): the chat says so in
    /// a banner over the last history it kept, instead of an error.
    static func isUnreachable(_ error: Error) -> Bool {
        guard let e = error as? URLError else { return false }
        return [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .timedOut, .networkConnectionLost,
                .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff].contains(e.code)
    }

    static func describe(_ error: Error) -> String { isUnreachable(error) ? unreachableText : error.localizedDescription }

    /// Every session of Zurafa's kind, page by page (`fetch` asks from an offset) while Hermes says there is more.
    /// A reply without `data`, from a Hermes without the list, ends it.
    static func pages(_ fetch: (_ offset: Int) async throws -> Any) async throws -> [[String: Any]] {
        var all: [[String: Any]] = []
        // shortcut: at most 20 pages of 50, as the daemon reads; page on demand if someone has more.
        for _ in 0..<20 {
            let page = try await fetch(all.count) as? [String: Any]
            guard let data = page?["data"] as? [[String: Any]] else { break }
            all += data
            if data.isEmpty || page?["has_more"] as? Bool != true { break }
        }
        return all
    }

    /// Why `address` is refused, or nil: only https to a Tailscale device (*.ts.net, 100.64.0.0/10, fd7a:115c:a1e0::/48),
    /// as MacClient allows, so the key never travels outside the tailnet.
    static func refusal(_ address: String) -> String? {
        guard let parts = URLComponents(string: address.trimmingCharacters(in: .whitespaces)),
              let host = parts.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")), !host.isEmpty
        else { return "Enter Hermes' address, like https://my-server.tail1234.ts.net:8642." }
        guard parts.scheme?.lowercased() == "https" else { return "Hermes' address must start with https://." }
        guard parts.user == nil, parts.password == nil, isTailnet(host) else {
            return "\(host) is not a Tailscale address. Use Hermes' name in your tailnet (….ts.net)."
        }
        return nil
    }

    static func isTailnet(_ host: String) -> Bool {
        if host.hasSuffix(".ts.net") || host.hasPrefix("fd7a:115c:a1e0:") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let bytes = parts.compactMap { UInt8($0) }
        // Only a literal address counts: 100.64.evil.com is a name.
        return parts.count == 4 && bytes.count == 4 && bytes[0] == 100 && bytes[1] & 0xC0 == 64
    }

    /// The sessions a tab strip shows, newest first: Zurafa's kind (`api_server`; the rest are cron runs and
    /// other channels), not hidden or archived in Hermes, not a run Hermes started inside another, not hidden
    /// here or on the Mac. Titled by Hermes, else by their first words.
    static func visible(_ sessions: [[String: Any]], hidden: Set<String>) -> [HermesListed] {
        let shown = sessions.filter { s in
            (s["source"] as? String).map { $0 == "api_server" } ?? true
                && s["hidden"] as? Bool != true && s["archived"] as? Bool != true && s["is_internal_child"] as? Bool != true
                && (s["parent_session_id"] == nil || s["parent_session_id"] is NSNull)
        }
        let listed: [(Double, String, HermesListed)] = shown.compactMap { s in
            guard let id = (s["id"] as? String) ?? (s["id"] as? Int).map(String.init), !hidden.contains(id) else { return nil }
            let title = [s["title"], s["preview"]].compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
            let active = s["last_active"]
            return ((active as? Double) ?? (active as? Int).map(Double.init) ?? 0, active as? String ?? "", HermesListed(session: id, title: title.map(short) ?? ""))
        }
        // Hermes sorts so already; numbers or ISO dates both sort right.
        return listed.sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 > $1.1 }.map(\.2)
    }

    /// A message's first line, cut at a word to about 40 characters, as a tab's title.
    static func short(_ text: String) -> String {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard line.count > 40 else { return line }
        let cut = String(line.prefix(40))
        let word = cut.range(of: " ", options: .backwards).map { String(cut[..<$0.lowerBound]) } ?? cut
        return word.trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The body of one message: text alone as a string, with images as `image_url` parts with data URLs, as the
    /// daemon sends them. Hermes takes images only, and at most 10 MB per request: 7 MiB of images in base64.
    static func input(text: String, images: [Data]) throws -> Any {
        guard !images.isEmpty else { return text }
        var total = 0
        let parts: [[String: Any]] = try images.map { data in
            guard let url = dataURL(data) else { throw HermesFailure("Hermes nimmt nur Bilder (PNG, JPEG, GIF oder WebP).") }
            total += data.count
            guard total <= 7 << 20 else { throw HermesFailure("Die Bilder sind zu groß für Hermes: höchstens 7 MB Bilder pro Nachricht.") }
            return ["type": "image_url", "image_url": ["url": url]]
        }
        return (text.isEmpty ? [] : [["type": "text", "text": text]]) + parts
    }

    /// A PNG, JPEG, GIF or WebP (by its first bytes) as a data URL.
    static func dataURL(_ data: Data) -> String? {
        let mime: String
        switch [UInt8](data.prefix(12)) {
        case let b where b.starts(with: [0x89, 0x50, 0x4E, 0x47]): mime = "image/png"
        case let b where b.starts(with: [0xFF, 0xD8, 0xFF]): mime = "image/jpeg"
        case let b where b.starts(with: [0x47, 0x49, 0x46, 0x38]): mime = "image/gif"
        case let b where b.count == 12 && b.starts(with: [0x52, 0x49, 0x46, 0x46]) && Array(b[8...]) == [0x57, 0x45, 0x42, 0x50]: mime = "image/webp"
        default: return nil
        }
        return "data:\(mime);base64,\(data.base64EncodedString())"
    }

    /// The user's line as the chat shows it: an image as its own block, as `text` reads Hermes' history of it.
    static func shown(_ text: String, images: [Data]) -> String {
        (text + images.map { image(dataURL($0)) }.joined()).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// An `image_url` part in the chat: a data URL as a Markdown image (the chat checks its bytes and shows at most 5 MB,
    /// AgentChat's ChatImageSource), anything larger or else as a line.
    static func image(_ url: String?) -> String {
        guard let url, url.hasPrefix("data:image/"), url.utf8.count <= (5 << 20) / 3 * 4 + 200 else { return "\n🖼 Bild\n" }
        return "\n![image](\(url))\n"
    }

    /// A session's stored messages (`GET /api/sessions/{id}/messages`) as chat lines.
    static func history(_ reply: Any, images: [String: [String: [String]]] = [:]) -> [String] {
        let object = reply as? [String: Any]
        let messages = reply as? [[String: Any]] ?? object?["messages"] as? [[String: Any]] ?? object?["data"] as? [[String: Any]] ?? []
        var tools: [String: String] = [:]
        var out: [String] = []
        for m in messages {
            switch m["role"] as? String {
            case "user": out.append(line(["kind": "user", "id": id(), "text": text(m)]))
            case "assistant":
                let a = answer(HermesMedia.inline(text(m), images))
                if !(a["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.append(line(a)) }
                for call in m["tool_calls"] as? [[String: Any]] ?? [] {
                    let mine = id()
                    if let theirs = call["id"] as? String { tools[theirs] = mine }
                    let function = call["function"] as? [String: Any] ?? [:]
                    let tool = function["name"] as? String ?? call["name"] as? String ?? "tool"
                    out.append(line(["kind": "tool", "id": mine, "tool": tool, "input": preview(function, ["arguments"])]))
                }
            case "tool":
                if let call = m["tool_call_id"] as? String, let mine = tools[call] {
                    out.append(line(["kind": "result", "for": mine, "text": preview(["t": text(m)], ["t"]), "ok": true]))
                }
            default: break
            }
        }
        return out
    }

    static func user(_ text: String) -> String { line(["kind": "user", "id": id(), "text": text, "at": now()]) }
    static func failed(_ why: String) -> String { line(["kind": "assistant", "id": id(), "text": "Hermes ist fehlgeschlagen: \(why)", "at": now()]) }

    // MARK: Runs (POST /v1/runs): the prompt outlives the app in front

    /// `/v1/runs`' body for one message in `session`. Images go as one user message, whose content Hermes takes as is.
    static func runBody(input: Any, session: String) -> [String: Any] {
        ["input": input is String ? input : [["role": "user", "content": input]], "session_id": session]
    }

    /// A chat line whose link (`zurafa://hermes/retry?id=`) sends the outgoing prompt `id` again; HermesScreen catches the tap.
    static func retry(_ text: String, link: String, id: String) -> String {
        line(["kind": "assistant", "id": self.id(), "text": "\(text) · [\(link)](\(retryURL)\(id))", "at": now()])
    }
    static let retryURL = "zurafa://hermes/retry?id="

    /// What opening the app does with a prompt of the outbox. Hermes keeps an Idempotency-Key 24 h (durably, in
    /// `runs_idempotency.db`): within 20 h a resend under the same key cannot start a second run, so it goes once on
    /// its own. Older, or resent once already, the user decides.
    static func next(_ o: HermesOutgoing, now: Date) -> HermesNext {
        switch o.state {
        case .sent: return .check
        case .sending, .failed:
            if !o.retried, now.timeIntervalSince(o.at) < 20 * 3600 { return .resend }
            return o.state == .sending ? .unclear : .none
        }
    }

    /// How a run stands, from `GET /v1/runs/{id}` (`status`) or from its last event (`event`: run.*); nil while it runs.
    static func runEnd(_ v: [String: Any]) -> HermesRunEnd? {
        let event = (v["event"] as? String).map { $0.hasPrefix("run.") ? String($0.dropFirst(4)) : "" }
        switch v["status"] as? String ?? event ?? "" {
        case "completed": return .completed(v["output"] as? String ?? "")
        case "failed": let e = preview(v, ["error"]); return .failed(e.isEmpty ? "unknown error" : e)
        case "cancelled", "interrupted": return .interrupted
        default: return nil
        }
    }

    /// A finished download of `/v1/runs/{id}/events`: the events, in order.
    static func events(_ text: String) -> [(name: String, data: [String: Any])] {
        var sse = HermesSSE()
        return text.split(whereSeparator: \.isNewline).compactMap { sse.line(String($0)) }
    }

    /// The local notification for a run that ended while the app was away: title and text.
    /// An answer's line, as the daemon's `answer` makes it: the text without Hermes' `<!-- zurafa: {...} -->` comments,
    /// which only this reads. The last comment, checked, gives the reply suggestions (at most 3, each one line of at most 40
    /// characters without bidi or control characters) and `draft: true`; anything else in it is ignored.
    static func answer(_ text: String) -> [String: Any] {
        let pattern = try! NSRegularExpression(pattern: #"<!--\s*zurafa:([\s\S]*?)-->"#)
        let ns = text as NSString
        let matches = pattern.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var out: [String: Any] = ["kind": "assistant", "id": id(), "text": text]
        guard let last = matches.last else { return out }
        out["text"] = pattern.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
            .replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
        let v = (try? JSONSerialization.jsonObject(with: Data(ns.substring(with: last.range(at: 1)).utf8))) as? [String: Any]
        let bidi: Set<UInt32> = [0x200E, 0x200F, 0x061C, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069]
        let replies = (v?["replies"] as? [Any] ?? []).prefix(3).compactMap { $0 as? String }
            .filter { !$0.contains(where: \.isNewline) }
            .map { String(String.UnicodeScalarView($0.unicodeScalars.filter { !bidi.contains($0.value) && !CharacterSet.controlCharacters.contains($0) })).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.count <= 40 }
        if !replies.isEmpty { out["replies"] = replies }
        if v?["draft"] as? Bool == true, (v?["draft"] as? NSNumber).map({ CFGetTypeID($0) == CFBooleanGetTypeID() }) == true { out["draft"] = true }
        return out
    }

    static func notice(_ end: HermesRunEnd, name: String) -> (title: String, body: String) {
        switch end {
        case .completed(let output):
            let t = (answer(output)["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (name, t.isEmpty ? "Fertig." : t.count > 180 ? String(t.prefix(180)) + "…" : t)
        case .failed(let why): return ("\(name) · fehlgeschlagen", why)
        case .interrupted: return (name, "Hermes wurde unterbrochen.")
        }
    }

    /// Text in `delta`, `text` or `content`, which may be OpenAI-style parts.
    static func text(_ v: [String: Any]) -> String {
        for k in ["delta", "text", "content"] {
            if let s = v[k] as? String { return s }
            if let parts = v[k] as? [Any] {
                return parts.compactMap { p in
                    let part = p as? [String: Any]
                    guard let image = part?["image_url"] else { return part?["text"] as? String ?? p as? String }
                    return Self.image((image as? [String: Any])?["url"] as? String ?? image as? String)
                }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return ""
    }

    /// The first of `keys` present, as text, cut short.
    static func preview(_ v: [String: Any], _ keys: [String]) -> String {
        guard let x = keys.lazy.compactMap({ v[$0] }).first(where: { !($0 is NSNull) }) else { return "" }
        let s = x as? String ?? (JSONSerialization.isValidJSONObject(x) ? (try? JSONSerialization.data(withJSONObject: x)).map { String(decoding: $0, as: UTF8.self) } : nil) ?? "\(x)"
        return String(s.prefix(2000))
    }

    static func line(_ object: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    static func id() -> String { "hermes-" + UUID().uuidString.prefix(13).lowercased() }

    /// Now in ISO 8601 UTC with milliseconds, as ChatLog parses it.
    static func now() -> String { iso(Date()) }
    static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }
}

/// One session of Hermes' list.
struct HermesListed: Equatable, Codable {
    let session: String
    let title: String
}

/// A prompt on its way to Hermes, on disk from before the first byte goes out (HermesDirect's outbox). Its body
/// lies beside it in a file of its own: a resend under the same `id` (Hermes' Idempotency-Key) must be the same request.
struct HermesOutgoing: Codable, Equatable {
    enum State: String, Codable { case sending, sent, failed }
    var id: String
    var chat: String
    var state: State
    var at: Date
    /// The user's line as shown; nil for a prompt whose run Hermes started (its line is in Hermes' history).
    var text: String?
    /// Hermes' run, once it took the prompt.
    var run: String?
    /// The last event shown, for `Last-Event-ID`.
    var seq: Int?
    /// Sent again once on its own already.
    var retried = false
    /// Its retry line is in the chat: one per prompt, however often sending fails. Optional, so outboxes written
    /// before it still read.
    var shown: Bool?
    /// Background downloads of the run started again after they broke off.
    var restarts = 0
}

enum HermesNext: Equatable { case resend, check, unclear, none }

enum HermesRunEnd: Equatable {
    case completed(String), failed(String), interrupted
}

struct HermesFailure: LocalizedError, Equatable {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// One run of Hermes' answer, from its stream's events to complete chat lines (clients never update a line).
struct HermesTurn {
    private var text = ""
    private var tools: [String: String] = [:]
    private var lastTool: String?
    /// A `run.*` event came: the answer finished, failed or was cancelled.
    private(set) var ended = false
    /// This answer's key and the images Hermes inlined for its MEDIA: paths, for the session's image cache (`HermesMedia`).
    var learned: (key: String, images: [(path: String, url: String)])?

    mutating func event(_ name: String, _ v: [String: Any]) -> [String] {
        // run.started and run.queued say it goes on.
        if name.hasPrefix("run."), !["run.started", "run.queued"].contains(name) { ended = true }
        switch name {
        // /v1/runs names them message.*, /chat/stream assistant.*.
        case "message.delta": return event("assistant.delta", v)
        case "message.interim": return event("assistant.commentary", v)
        case "assistant.delta":
            text += HermesRules.text(v)
            return []
        case "assistant.commentary":
            // A finished piece of the answer; its deltas, if any, came before it.
            let t = HermesRules.text(v)
            if !t.isEmpty { text = t }
            return flush()
        case "tool.started":
            var out = flush()
            let mine = HermesRules.id()
            if let theirs = Self.theirs(v) { tools[theirs] = mine }
            lastTool = mine
            let tool = ["tool", "name", "tool_name"].lazy.compactMap { v[$0] as? String }.first ?? "tool"
            out.append(HermesRules.line(["kind": "tool", "id": mine, "tool": tool, "input": HermesRules.preview(v, ["preview", "input", "args", "arguments"]), "at": HermesRules.now()]))
            return out
        case "tool.completed", "tool.failed":
            guard let mine = Self.theirs(v).flatMap({ tools[$0] }) ?? lastTool else { return [] }
            return [HermesRules.line(["kind": "result", "for": mine, "text": HermesRules.preview(v, ["preview", "result", "output", "error"]),
                                      "ok": name == "tool.completed" && v["error"] as? Bool != true, "at": HermesRules.now()])]
        case "run.completed", "run.cancelled", "run.interrupted":
            let output = ["output", "text", "content"].lazy.compactMap { v[$0] as? String }.first ?? ""
            // A Hermes that inlines MEDIA: images in a run's output too: the streamed text named only paths on its machine.
            if output.contains("](data:image/") {
                learned = HermesMedia.learn(streamed: text, finished: output)
                text = output
            }
            if text.isEmpty { text = output }
            return flush()
        case "run.failed":
            let e = HermesRules.preview(v, ["error", "message", "detail"])
            return flush() + [HermesRules.failed(e.isEmpty ? "unknown error" : e)]
        default:
            return []
        }
    }

    /// The text so far as one complete assistant line.
    mutating func flush() -> [String] {
        defer { text = "" }
        var a = HermesRules.answer(text)
        guard !(a["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        a["at"] = HermesRules.now()
        return [HermesRules.line(a)]
    }

    private static func theirs(_ v: [String: Any]) -> String? {
        ["id", "tool_call_id", "call_id"].lazy.compactMap { v[$0] as? String }.first
    }
}

/// Server-sent events line by line. URLSession's `lines` drops blank lines, so an event goes out once its
/// `data` is whole JSON rather than at the blank line that ends it.
struct HermesSSE {
    private var name = ""
    private var data = ""

    mutating func line(_ line: String) -> (name: String, data: [String: Any])? {
        if line.hasPrefix("event:") {
            name = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            data = ""
            return nil
        }
        guard line.hasPrefix("data:") else { return nil }
        let d = line.dropFirst(5)
        data += d.hasPrefix(" ") ? String(d.dropFirst()) : String(d)
        guard let v = (try? JSONSerialization.jsonObject(with: Data(data.utf8))) as? [String: Any] else {
            // Not JSON that more lines could finish (a `[DONE]`): dropped.
            if !data.hasPrefix("{") { data = "" }
            return nil
        }
        let event = name.isEmpty ? (v["type"] as? String ?? v["event"] as? String ?? "") : name
        (name, data) = ("", "")
        return (event, v)
    }
}

/// The images Hermes sent: a session's history names only the MEDIA: paths on its machine, which nobody here may read,
/// while a finished answer may have come with them inlined. Kept per session and per answer (`key`: a path Hermes reuses
/// can't show another answer's image) like the chat cache (Caches, file protection
/// until first unlock), at most `cap` bytes in all, the least recently written sessions going first. The daemon keeps its
/// own the same way (hermes.rs `remember`).
enum HermesMedia {
    static let cap = 64 << 20
    static var dir: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("hermes-images") }

    /// `MEDIA:` tags: each one's range and path. A path in backticks or quotes is taken whole, backticks around a whole
    /// tag go with it, trailing punctuation is not part of a bare path.
    static func tags(_ text: String) -> [(range: Range<String.Index>, path: String)] {
        var out: [(Range<String.Index>, String)] = []
        var from = text.startIndex
        while let hit = text.range(of: "MEDIA:", range: from..<text.endIndex) {
            var at = hit.upperBound
            while at < text.endIndex, text[at] == " " || text[at] == "\t" { at = text.index(after: at) }
            var end: String.Index
            var path: String
            if at < text.endIndex, let q = "`\"'".first(where: { $0 == text[at] }) {
                let open = text.index(after: at)
                guard let close = text[open...].firstIndex(where: { $0 == q || $0 == "\n" }), text[close] == q else { from = hit.upperBound; continue }
                (path, end) = (String(text[open..<close]), text.index(after: close))
            } else {
                let bare = text[at...].prefix { !$0.isWhitespace }
                let trimmed = bare.reversed().drop { ".,;:!?)]}'\"`".contains($0) }
                path = String(trimmed.reversed())
                end = text.index(at, offsetBy: path.count)
            }
            from = max(end, hit.upperBound)
            guard !path.isEmpty else { continue }
            var start = hit.lowerBound
            if start > text.startIndex, text[text.index(before: start)] == "`", end < text.endIndex, text[end] == "`" {
                (start, end) = (text.index(before: start), text.index(after: end))
                from = end
            }
            out.append((start..<end, path))
        }
        return out
    }

    /// An answer's key: its text without images or MEDIA: tags, whitespace collapsed, hashed (as the daemon's
    /// `answer_key`). The finished answer (images inlined) and its stored copy (bare tags) come out the same.
    static func key(_ text: String) -> String {
        var bare = text
        while let img = bare.range(of: "](data:image/"), let open = bare[..<img.lowerBound].range(of: "![", options: .backwards),
              let close = bare[img.upperBound...].firstIndex(of: ")") {
            bare.removeSubrange(open.lowerBound...close)
        }
        var plain = ""
        var at = bare.startIndex
        for t in tags(bare) {
            plain += bare[at..<t.range.lowerBound]
            at = t.range.upperBound
        }
        plain += bare[at...]
        let words = plain.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return SHA256.hash(data: Data(words.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// The answer's key and the paths Hermes inlined in it, each with its image: the streamed text's tags the finished one
    /// no longer has, in order, against its data images. Nil when they don't add up; only the types the chats show
    /// (not BMP), base64, at most 5 MB.
    static func learn(streamed: String, finished: String) -> (key: String, images: [(path: String, url: String)])? {
        var left = tags(finished).map(\.path)
        let resolved = tags(streamed).map(\.path).filter { p in
            guard let k = left.firstIndex(of: p) else { return true }
            left.remove(at: k)
            return false
        }
        let urls = finished.components(separatedBy: "](data:image/").dropFirst().compactMap { $0.split(separator: ")", maxSplits: 1, omittingEmptySubsequences: false).first.map { "data:image/" + $0 } }
        guard !resolved.isEmpty, resolved.count == urls.count else { return nil }
        let ok = { (u: String) in
            ["png", "jpeg", "gif", "webp"].contains { u.hasPrefix("data:image/\($0);base64,") } && u.utf8.count <= (5 << 20) / 3 * 4 + 200
                && !u.contains { $0.isWhitespace || $0 == "\"" || $0 == "<" }
        }
        let pairs: [(path: String, url: String)] = zip(resolved, urls).filter { ok($0.1) }.map { (path: $0.0, url: $0.1) }
        if pairs.isEmpty { return nil }
        return (key: key(finished), images: pairs)
    }

    /// A stored answer with each MEDIA: tag whose image this answer came with shown as that image: the n-th time a path
    /// comes in it, the n-th image it had for that path. Any other tag stays, and shows as the note, never an old image.
    static func inline(_ text: String, _ kept: [String: [String: [String]]]) -> String {
        guard !kept.isEmpty, let images = kept[key(text)] else { return text }
        var seen: [String: Int] = [:]
        var out = ""
        var at = text.startIndex
        for t in tags(text) {
            let n = seen[t.path, default: 0]
            guard let list = images[t.path], n < list.count else { continue }
            seen[t.path] = n + 1
            out += text[at..<t.range.lowerBound] + "![image](\(list[n]))"
            at = t.range.upperBound
        }
        return out + text[at...]
    }

    private static func file(_ session: String, in dir: URL) -> URL {
        dir.appendingPathComponent(SHA256.hash(data: Data(session.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined() + ".json")
    }

    /// A session's kept images: by answer key, then by path in the order they came in that answer.
    static func remembered(_ session: String, in dir: URL = dir) -> [String: [String: [String]]] {
        Dictionary(answers(session, in: dir).compactMap { a in (a["key"] as? String).map { ($0, a["images"] as? [String: [String]] ?? [:]) } }) { _, new in new }
    }

    private static func answers(_ session: String, in dir: URL) -> [[String: Any]] {
        guard let data = try? Data(contentsOf: file(session, in: dir)),
              let v = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], v["session"] as? String == session else { return [] }
        return v["answers"] as? [[String: Any]] ?? []
    }

    /// Keeps one answer's images for `session`; a failure only loses them after a reload.
    static func remember(_ session: String, key: String, _ learned: [(path: String, url: String)], in dir: URL = dir) {
        var images: [String: [String]] = [:]
        for (path, url) in learned { images[path, default: []].append(url) }
        var all = answers(session, in: dir).filter { $0["key"] as? String != key } + [["key": key, "images": images]]
        // shortcut: the last 200 answers with images per session; older ones show their note again.
        all = Array(all.suffix(200))
        guard let body = try? JSONSerialization.data(withJSONObject: ["session": session, "answers": all]), body.count <= cap,
              (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return }
        let mine = file(session, in: dir)
        guard (try? body.write(to: mine, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil else { return }
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? []).compactMap { u -> (Date, Int, URL)? in
            guard let r = try? u.resourceValues(forKeys: Set(keys)) else { return nil }
            return (r.contentModificationDate ?? .distantPast, r.fileSize ?? 0, u)
        }.sorted { $0.0 > $1.0 }
        var total = 0
        for (_, size, u) in files {
            total += size
            if total > cap, u.lastPathComponent != mine.lastPathComponent { try? FileManager.default.removeItem(at: u) }
        }
    }
}

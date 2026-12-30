import Foundation

/// The iPhone's own Hermes client, apart from the network and the Keychain: which addresses it talks to, which
/// sessions are tabs, and Hermes' answers as the same chat lines the Mac's daemon serves (hermes.rs), so the chat
/// screen reads both alike. Linked into the Mac's tests (apps/macos/Tests/ZurafaTests/HermesRules.swift).
enum HermesRules {
    /// A chat's first line, as `zurafa-orch follow` starts one.
    static let mode = #"{"kind":"mode","mode":"full"}"#
    static let unreachableText = "Hermes isn't reachable. Is Tailscale on?"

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
            let mime: String
            switch [UInt8](data.prefix(12)) {
            case let b where b.starts(with: [0x89, 0x50, 0x4E, 0x47]): mime = "image/png"
            case let b where b.starts(with: [0xFF, 0xD8, 0xFF]): mime = "image/jpeg"
            case let b where b.starts(with: [0x47, 0x49, 0x46, 0x38]): mime = "image/gif"
            case let b where b.count == 12 && b.starts(with: [0x52, 0x49, 0x46, 0x46]) && Array(b[8...]) == [0x57, 0x45, 0x42, 0x50]: mime = "image/webp"
            default: throw HermesFailure("Hermes takes images only (PNG, JPEG, GIF or WebP).")
            }
            total += data.count
            guard total <= 7 << 20 else { throw HermesFailure("The images are too large for Hermes, which takes up to 7 MB of images per message.") }
            return ["type": "image_url", "image_url": ["url": "data:\(mime);base64,\(data.base64EncodedString())"]]
        }
        return (text.isEmpty ? [] : [["type": "text", "text": text]]) + parts
    }

    /// The user's line as the chat shows it: an image as its own line.
    static func shown(_ text: String, images: Int) -> String {
        (0..<images).reduce(text) { t, _ in t.isEmpty ? "🖼 image" : t + "\n🖼 image" }
    }

    /// A session's stored messages (`GET /api/sessions/{id}/messages`) as chat lines.
    static func history(_ reply: Any) -> [String] {
        let object = reply as? [String: Any]
        let messages = reply as? [[String: Any]] ?? object?["messages"] as? [[String: Any]] ?? object?["data"] as? [[String: Any]] ?? []
        var tools: [String: String] = [:]
        var out: [String] = []
        for m in messages {
            switch m["role"] as? String {
            case "user": out.append(line(["kind": "user", "id": id(), "text": text(m)]))
            case "assistant":
                let t = text(m)
                if !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.append(line(["kind": "assistant", "id": id(), "text": t])) }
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
    static func failed(_ why: String) -> String { line(["kind": "assistant", "id": id(), "text": "Hermes failed: \(why)", "at": now()]) }

    /// Text in `delta`, `text` or `content`, which may be OpenAI-style parts.
    static func text(_ v: [String: Any]) -> String {
        for k in ["delta", "text", "content"] {
            if let s = v[k] as? String { return s }
            if let parts = v[k] as? [Any] {
                return parts.compactMap { p in
                    let part = p as? [String: Any]
                    return part?["text"] as? String ?? p as? String ?? (part?["image_url"] != nil ? "\n🖼 image\n" : nil)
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
    static func now() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date())
    }
}

/// One session of Hermes' list.
struct HermesListed: Equatable, Codable {
    let session: String
    let title: String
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

    mutating func event(_ name: String, _ v: [String: Any]) -> [String] {
        if name.hasPrefix("run.") { ended = true }
        switch name {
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
                                      "ok": name == "tool.completed", "at": HermesRules.now()])]
        case "run.completed", "run.cancelled":
            if text.isEmpty { text = ["output", "text", "content"].lazy.compactMap { v[$0] as? String }.first ?? "" }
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
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return [HermesRules.line(["kind": "assistant", "id": HermesRules.id(), "text": text, "at": HermesRules.now()])]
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

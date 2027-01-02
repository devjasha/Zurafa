import AgentChat
import Foundation
import UIKit
import Network
import UserNotifications

/// The phone's one connection to the Mac's zurafa-daemon, over HTTPS to Zurafa's own Tailscale
/// device (port 443). The Mac admits only devices signed in to its own Tailscale account.
@MainActor final class MacClient: ObservableObject {
    static let shared = MacClient()
    static let defaultPort: UInt16 = 443

    enum State: Equatable { case idle, connecting, connected, failed(String) }

    @Published private(set) var state = State.idle
    @Published private(set) var snapshot: EventSnapshot?
    @Published private(set) var hosts: [RemoteHost] = []
    /// Goes up on every successful connect, so open terminals know to attach again.
    @Published private(set) var generation = 0
    /// The Mac's look; kept across launches so the app opens in it before connecting. Nil until a Mac has sent one.
    @Published private(set) var appearance: MacAppearance? = UserDefaults.standard.data(forKey: "macAppearance")
        .flatMap { try? JSONDecoder().decode(MacAppearance.self, from: $0) } {
        didSet {
            UserDefaults.standard.set(appearance.flatMap { try? JSONEncoder().encode($0) }, forKey: "macAppearance")
            UserDefaults.standard.set(appearance?.animation.map(Int.init) ?? -1, forKey: Iris.key)
        }
    }
    var onOutput: (String, Data, UInt64?) -> Void = { _, _, _ in }
    /// A terminal's real grid, and whether this phone is the one sizing it.
    var onSize: (String, Int, Int, Bool) -> Void = { _, _, _, _ in }
    /// A pane a tapped notification asked to show.
    @Published var openPane: String?
    /// Hermes' state from the Mac (`working`, `name`, `avatar`, `color`, `hasKey`); nil until known.
    @Published private(set) var hermes: Msg?
    /// Asks for the Hermes chat, from any screen: the sessions or start screen pushes it. `hermesChat` is the chat it shows.
    @Published var hermesOpen = false
    @Published var hermesChat: String?
    /// The Hermes chat is on screen, so a run ending in it raises no banner.
    @Published var hermesShown = false
    /// Each pane's last `terminal.preview_requested`, which its chat offers as a chip.
    @Published private(set) var previews: [String: PreviewRequest] = [:]
    /// This phone's APNs token, handed to the Mac so its notifications reach the phone.
    var pushToken: String? {
        didSet { registerPush() }
    }
    /// The Live Activity's push-to-start token and the running activity's token ("" once it ended).
    var startToken: String? {
        didSet { registerPush() }
    }
    var activityToken: String? {
        didSet { registerPush() }
    }

    private(set) var address = ""
    private var conn: NWConnection?
    private var upgraded = false
    private var head = Data()
    private var decoder = FrameDecoder()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<Msg, Error>] = [:]
    /// Requests answered with the raw frame, for replies `Msg` has no fields for (`preview.bundle`).
    private var raw: [Int: CheckedContinuation<Data, Error>] = [:]
    private var refreshing = false
    /// When the Mac last sent anything; tells a live socket from one iOS killed while the app was suspended.
    private var heard = ContinuousClock.now

    /// `my-mac-zurafa.tail1234.ts.net`, optionally as `https://…` or with `:port`.
    /// Port 443 is TLS; any other port (a Linux host's 7297) is plain TCP, allowed only inside the tailnet.
    static func endpoint(_ address: String) -> (host: String, port: UInt16) {
        var trimmed = address.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased().hasPrefix("https://") { trimmed.removeFirst(8) }
        if trimmed.hasSuffix("/") { trimmed.removeLast() }
        if let colon = trimmed.lastIndex(of: ":"), let port = UInt16(trimmed[trimmed.index(after: colon)...]) {
            return (String(trimmed[..<colon]), port)
        }
        return (trimmed, defaultPort)
    }

    /// Tailscale's own ranges, 100.64.0.0/10 and fd7a:115c:a1e0::/48, and this device (the simulator).
    nonisolated static func isTailnet(_ endpoint: NWEndpoint?) -> Bool {
        guard case .hostPort(let host, _)? = endpoint else { return false }
        switch host {
        case .ipv4(let a):
            let b = [UInt8](a.rawValue)
            return b[0] == 127 || (b[0] == 100 && b[1] & 0xC0 == 64)
        case .ipv6(let a): return a.isLoopback || [UInt8](a.rawValue.prefix(6)) == [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0]
        default: return false
        }
    }

    func connect(to address: String) {
        self.address = address
        drop(conn, reason: nil)
        let (host, port) = Self.endpoint(address)
        guard !host.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else { return state = .failed("Enter your Mac's Tailscale name.") }
        // Keystrokes go out at once: with Nagle each one waits a round trip for the last, which stutters over mobile data.
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let c = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: NWParameters(tls: port == 443 ? NWProtocolTLS.Options() : nil, tcp: tcp))
        (conn, upgraded, head, decoder, state) = (c, false, Data(), FrameDecoder(), .connecting)
        c.stateUpdateHandler = { [weak self] s in
            MainActor.assumeIsolated {
                guard let self, self.conn === c else { return }
                switch s {
                case .ready:
                    // Checked on the address really reached, before anything is sent: only Tailscale encrypts plain TCP.
                    guard port == 443 || Self.isTailnet(c.currentPath?.remoteEndpoint) else {
                        return self.drop(c, reason: "\(host) is not a Tailscale address, so nothing would encrypt this connection. Use its Tailscale name or 100.x address.")
                    }
                    self.upgrade(c, host: host)
                case .waiting(let e), .failed(let e):
                    self.drop(c, reason: "Can't reach \(host) (\(e.localizedDescription)). Is Tailscale on here and on the Mac?")
                default: break
                }
            }
        }
        c.start(queue: .main)
        // A handshake cut off by suspension never answers; fail it so the retry loop takes over.
        Task {
            try? await Task.sleep(for: .seconds(10))
            if conn === c, state == .connecting { drop(c, reason: "Your Mac didn't answer in time.") }
        }
    }

    /// Reconnects after the app comes back, unless the user never connected.
    /// A suspended app's socket can die without a callback, so a "connected" one must answer within 2 s.
    func resume() {
        guard !address.isEmpty else { return }
        guard state == .connected, let c = conn else { return state == .connecting ? () : connect(to: address) }
        let asked = ContinuousClock.now
        refreshHosts()
        Task {
            try? await Task.sleep(for: .seconds(2))
            if conn === c, heard < asked { connect(to: address) }
        }
    }

    func disconnect() {
        drop(conn, reason: nil)
        (address, snapshot, hosts) = ("", nil, [])
    }

    func request(_ object: [String: JSONValue]) async throws -> Msg {
        guard state == .connected, let c = conn else { throw DaemonError("Not connected to your Mac") }
        return try await call(JSONEncoder().encode(object), on: c)
    }

    func request(_ m: Msg) async throws -> Msg {
        guard state == .connected, let c = conn else { throw DaemonError("Not connected to your Mac") }
        return try await call(JSONEncoder().encode(m), on: c)
    }

    /// Fire-and-forget; dropped while disconnected.
    func send(_ m: Msg) {
        // Msg only holds strings, numbers and Data, so encoding cannot fail
        if state == .connected, let c = conn { c.send(content: FrameDecoder.frame(try! JSONEncoder().encode(m)), completion: .idempotent) }
    }

    /// The page `preview` names and the files it uses, as the Mac's `preview.bundle` sends them for `pane`.
    func bundle(_ preview: PreviewRequest, pane: String) async throws -> PreviewBundle {
        guard state == .connected, let c = conn else { throw DaemonError("Not connected to your Mac") }
        let id = nextID
        nextID += 1
        let data = try JSONSerialization.data(withJSONObject: ["id": id, "type": "preview.bundle", "session": preview.session, "block": pane, "path": preview.path])
        let reply = try await withCheckedThrowingContinuation { k in
            raw[id] = k
            c.send(content: FrameDecoder.frame(data), completion: .idempotent)
        }
        do { return try JSONDecoder().decode(PreviewBundle.self, from: reply) } catch { throw DaemonError("The Mac's Zurafa is too old to send previews; update it.") }
    }

    func refreshHosts() {
        Task { hosts = (try? await request(["type": .string("hosts.list")]).hosts) ?? hosts }
    }

    private func upgrade(_ c: NWConnection, host: String) {
        let get = "GET /zurafa HTTP/1.1\r\nHost: \(host)\r\nConnection: Upgrade\r\nUpgrade: zurafa\r\n\r\n"
        c.send(content: Data(get.utf8), completion: .idempotent)
        receive(c)
    }

    /// After the 101, the stream carries the same frames as the Mac's Unix socket.
    private func handshake(_ c: NWConnection) {
        Task {
            do {
                let hello = try await call(JSONEncoder().encode(Msg(type: "hello", protocol: 2)), on: c)
                guard hello.type == "hello_ok", hello.protocol == 2 else { throw DaemonError("The Mac's Zurafa is too old; update it.") }
                let sub = try await call(JSONEncoder().encode(["type": JSONValue.string("events.subscribe_all"), "subscription": .string("phone")]), on: c)
                guard conn === c else { return }
                snapshot = sub.snapshot
                state = .connected
                generation += 1
                refreshHosts()
                registerPush()
                if UIApplication.shared.applicationState == .active { Task { await present() } }
                // An older Mac app never sends one; keep what we have.
                if let look = try? await request(["type": .string("ui.appearance")]).appearance { appearance = look }
                // An older Mac answers an error; the Hermes light stays hidden.
                if let state = try? await request(["type": .string("ui.hermes.state")]) { hermesChanged(state) }
            } catch {
                drop(c, reason: error.localizedDescription)
            }
        }
    }

    private func call(_ body: Data, on c: NWConnection) async throws -> Msg {
        guard conn === c else { throw DaemonError("Not connected to your Mac") }
        let id = nextID
        nextID += 1
        guard var object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw DaemonError("invalid request") }
        object["id"] = id
        let data = try JSONSerialization.data(withJSONObject: object)
        return try await withCheckedThrowingContinuation { k in
            pending[id] = k
            c.send(content: FrameDecoder.frame(data), completion: .idempotent)
        }
    }

    private func receive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, err in
            MainActor.assumeIsolated {
                guard let self, self.conn === c else { return }
                self.heard = .now
                do {
                    var bytes = data ?? Data()
                    if !self.upgraded {
                        self.head.append(bytes)
                        guard let end = self.head.range(of: Data("\r\n\r\n".utf8)) else {
                            if self.head.count > 8192 { throw DaemonError("Unexpected reply from the Mac") }
                            return done ? self.drop(c, reason: "The Mac closed the connection") : self.receive(c)
                        }
                        let status = String(decoding: self.head[..<end.lowerBound], as: UTF8.self).split(separator: " ").dropFirst().first ?? ""
                        guard status == "101" else { throw DaemonError(Self.explain(String(status))) }
                        guard String(decoding: self.head[..<end.lowerBound], as: UTF8.self).lowercased().components(separatedBy: "\r\n").contains("upgrade: zurafa") else {
                            throw DaemonError("Unexpected reply from the Mac")
                        }
                        bytes = self.head[end.upperBound...]
                        self.upgraded = true
                        self.handshake(c)
                    }
                    for f in try self.decoder.push(bytes) {
                        let m = try JSONDecoder().decode(Msg.self, from: f)
                        if let id = m.id, let k = self.raw.removeValue(forKey: id) {
                            m.type == "error" ? k.resume(throwing: DaemonError(m.message ?? "daemon error")) : k.resume(returning: f)
                        } else {
                            self.dispatch(m)
                        }
                    }
                } catch {
                    return self.drop(c, reason: error.localizedDescription)
                }
                if done || err != nil { self.drop(c, reason: "Lost the connection to your Mac") } else { self.receive(c) }
            }
        }
    }

    private static func explain(_ status: String) -> String {
        switch status {
        case "403": "The Mac only lets in devices signed in to its own Tailscale account."
        default: "The Mac answered HTTP \(status) instead of Zurafa."
        }
    }

    private func dispatch(_ m: Msg) {
        if let id = m.id, let k = pending.removeValue(forKey: id) {
            m.type == "error" ? k.resume(throwing: DaemonError(m.message ?? "daemon error")) : k.resume(returning: m)
        } else if m.type == "output", let t = m.terminal, let data = m.data {
            onOutput(t, data, m.end)
        } else if m.type == "size", let t = m.terminal, let cols = m.cols, let rows = m.rows {
            onSize(t, cols, rows, m.mine ?? true)
        } else if m.type == "appearance" {
            if let look = m.appearance { appearance = look }
        } else if m.type == "hermes" {
            hermesChanged(m)
        } else if m.type == "events.event" {
            // Every short `zurafa`/`zurafa-orch` run joins and leaves; that changes nothing the phone shows.
            guard !["client_joined", "client_left", "client_changed"].contains(m.event?.type ?? "") else { return }
            if let e = m.event, e.eventName == "terminal.preview_requested", let pane = e.blockID, let session = e.sessionID,
               let path = e.payload.object?["path"]?.string {
                previews[pane] = PreviewRequest(session: session, path: path, host: e.payload.object?["host"]?.string)
            }
            refresh()
        } else if m.type == "events.gap" {
            refresh(resync: true)
        }
    }

    /// shortcut: any event reloads the whole snapshot (coalesced); apply events one by one if the phone ever shows lag.
    func refresh(resync: Bool = false) {
        guard !refreshing || resync else { return }
        refreshing = true
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            refreshing = false
            let body: [String: JSONValue] = resync ? ["type": .string("events.resync"), "subscription": .string("phone")] : ["type": .string("events.snapshot")]
            if let s = try? await request(body).snapshot { snapshot = s }
        }
    }

    private func drop(_ c: NWConnection?, reason: String?) {
        guard let c, conn === c else { return }
        conn = nil
        c.cancel()
        let p = pending
        pending = [:]
        p.values.forEach { $0.resume(throwing: DaemonError("Lost the connection to your Mac")) }
        let r = raw
        raw = [:]
        r.values.forEach { $0.resume(throwing: DaemonError("Lost the connection to your Mac")) }
        state = reason.map(State.failed) ?? .idle
    }
}

struct PreviewRequest: Equatable, Identifiable {
    var id: String { path }
    let session: String
    /// The page on the Mac (for a remote tab, the Mac's own cached copy).
    let path: String
    /// The remote host the pane shows, if it is a remote tab.
    let host: String?
}

/// `preview.bundle`'s reply; `data` is base64 on the wire, JSONDecoder's default for Data.
struct PreviewBundle: Decodable {
    struct File: Decodable { let path: String; let data: Data }
    let page: String
    let files: [File]
    let skipped: [String]?
}

extension MacClient {
    /// Tells the Mac the app is open (every 30 s while active) or, with `away`, that it just left. While it is open
    /// the Mac sends this phone no notifications but permission prompts. An older daemon answers an error: ignored.
    func present(away: Bool = false) async {
        guard state == .connected else { return }
        _ = try? await request(["type": .string("ui.present"), "away": .bool(away)])
    }

    func registerPush() {
        guard let pushToken, state == .connected else { return }
        #if DEBUG
        let sandbox = true // Xcode builds get Apple's development push service
        #else
        let sandbox = false
        #endif
        // The vendor id names this phone, so a reinstall replaces its old token on the Mac.
        let name = UIDevice.current.identifierForVendor?.uuidString ?? ""
        var device: [String: JSONValue] = ["token": .string(pushToken), "sandbox": .bool(sandbox), "name": .string(name)]
        // Absent fields keep what the Mac already has.
        if let startToken { device["start_token"] = .string(startToken) }
        if let activityToken { device["activity_token"] = .string(activityToken) }
        Task { _ = try? await request(["type": .string("push.register"), "device": .object(device)]) }
    }

    #if DEBUG
    /// `-sampleHermes root-mac`: the Mac says Hermes is set up there, no direct connection here.
    func previewHermes() { hermes = Msg(type: "hermes", hasKey: true) }
    #endif

    /// Opens the Hermes chat, on `chat` when given.
    func openHermes(chat: String?) {
        if let chat { hermesChat = chat }
        hermesOpen = true
    }

    /// Takes Hermes' state; a run that ended in a chat not on screen shows a banner while the app is open.
    /// In the background the Mac's push says it instead.
    private func hermesChanged(_ m: Msg) {
        hermes = m
        // Chats closed on the Mac stay closed when this iPhone talks to Hermes itself.
        if let hidden = m.hidden, !hidden.isEmpty { HermesDirect.shared.learnHidden(hidden) }
        // Kept for the Hermes buttons, as HermesFeed does.
        for (key, value) in [(HermesButton.nameKey, m.name), (HermesButton.avatarKey, m.avatar), (HermesButton.colorKey, m.color)] {
            if let value, value != UserDefaults.standard.string(forKey: key) { UserDefaults.standard.set(value, forKey: key) }
        }
        guard let done = m.done else { return }
        let onScreen = hermesShown && hermesChat == done.chat
        HermesHome.shared.ended(done.chat, failed: done.failed, onScreen: onScreen)
        guard UIApplication.shared.applicationState == .active, !onScreen else { return }
        // The Hermes start screen says it itself, with "Öffnen".
        if HermesHome.shared.dashboard { return HermesHome.shared.toast(HermesFinished(chat: done.chat, title: done.title, text: done.text, failed: done.failed)) }
        let content = UNMutableNotificationContent()
        content.title = m.name ?? "Hermes"
        content.subtitle = done.failed ? "Failed · \(done.title)" : done.title
        content.body = done.text
        content.userInfo = ["pane": "hermes:\(done.chat)"]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "hermes:\(done.chat)", content: content, trigger: nil))
    }

    /// Answers a permission prompt with `key` (an option's number, "yes" or "no"), for the prompt
    /// and menu the push, Live Activity or card showed (`prompt`; `hash` from the record only while
    /// it is that prompt's). The Mac's daemon types only if the pane still shows that menu; otherwise this opens
    /// the pane, as with a Mac too old to check. It never types blind.
    func answerPermission(_ pane: String, key: String, prompt: String?, hash: String?) async {
        if state != .connected {
            if address.isEmpty, let saved = UserDefaults.standard.string(forKey: "macAddress"), !saved.isEmpty { connect(to: saved) } else { resume() }
        }
        for _ in 0..<40 where state != .connected { try? await Task.sleep(for: .milliseconds(250)) }
        let record = snapshot?.sessions.values.lazy.compactMap { $0.blocks[pane] }.first?.statuses.shownRecord
        // Only the prompt it was drawn for: a hash from the record only while that is still the prompt's.
        guard let (prompt, hash) = ProgramStatus.answering(record, prompt: prompt, hash: hash) else { return openPane = pane }
        // Once more after a moment: the watcher may be confirming the menu again after a redraw.
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(300)) }
            let reply = try? await request(["type": .string("permission.answer"), "terminal": .string(pane),
                                            "prompt": .string(prompt), "options_hash": .string(hash), "key": .string(key)])
            if reply?.type == "ok" { return }
        }
        openPane = pane
    }

    var sessions: [SessionSnapshot] {
        (snapshot?.sessions.values).map { $0.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending } } ?? []
    }

    /// The Mac spawns it at 80×24; the terminal screen resizes it to the phone once open. Returns the new pane.
    func openTab(in session: SessionSnapshot) async throws -> String? {
        try await openTab(in: session.sessionID, label: session.remote == nil ? "Shell" : "Remote terminal")
    }

    /// A new workspace with one tab, on the Mac or over SSH to `remote`; returns its pane.
    func newSession(remote: RemoteHost?) async throws -> String? {
        let id = UUID().uuidString.lowercased()
        var body: [String: JSONValue] = ["op": .string("create_session"), "session": .string(id), "label": .string(remote?.label ?? "iPhone")]
        if let remote { body["remote"] = remote.wire }
        _ = try await request(["type": .string("layout.command"), "command": .object(body)])
        return try await openTab(in: id, label: remote == nil ? "Shell" : "Remote terminal")
    }

    func openTab(in session: String, label: String) async throws -> String? {
        try await request(["type": .string("layout.tab"), "session": .string(session), "label": .string(label), "cols": .number(80), "rows": .number(24)]).terminal
    }

    /// Splits `pane` side by side (`horizontal`, the Mac's Split Right) or stacked (`vertical`); returns the new pane.
    func split(_ pane: String, in session: String, axis: String = "horizontal") async throws -> String? {
        try await request(["type": .string("layout.split"), "session": .string(session), "block": .string(pane),
                           "axis": .string(axis), "cols": .number(80), "rows": .number(24)]).terminal
    }

    /// A new tab in `cwd`, as the Mac's Go to Directory does for a pane not at a shell prompt.
    func openTab(in session: String, cwd: String) async throws -> String? {
        try await request(["type": .string("layout.tab"), "session": .string(session), "label": .string("Shell"), "cwd": .string(cwd),
                           "cols": .number(80), "rows": .number(24)]).terminal
    }

    /// Any `layout.command` (zoom, swap, dock, hide, label, …), as the Mac's Workspace sends it.
    func command(_ body: [String: JSONValue]) async throws {
        _ = try await request(["type": .string("layout.command"), "command": .object(body)])
    }

    func close(_ pane: String, in session: String) async throws {
        _ = try await request(["type": .string("layout.command"), "command": .object(["op": .string("close"), "session": .string(session), "block": .string(pane)])])
    }

    /// Floats a hidden pane over the Mac's tab in view, as the Mac's sidebar does.
    func float(_ pane: String, in session: String) async throws {
        _ = try await request(["type": .string("layout.command"), "command": .object(["op": .string("float"), "session": .string(session), "block": .string(pane)])])
    }

    /// Deletes a whole session and its terminals, as the Mac's Delete Workspace does.
    func deleteSession(_ session: String) async throws {
        _ = try await request(["type": .string("layout.command"), "command": .object(["op": .string("destroy_session"), "session": .string(session)])])
    }
}

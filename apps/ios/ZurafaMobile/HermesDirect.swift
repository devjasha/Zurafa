import AgentChat
import Security
import SwiftUI
import UserNotifications

/// Hermes' key in this iPhone's Keychain: this device only, readable after its first unlock, never synced to iCloud.
/// Nothing else holds it: not UserDefaults, not a log, not the cache.
enum HermesKeychain {
    private static let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Zurafa Hermes",
                                              kSecAttrAccount as String: "hermes"]

    static func read() -> String? {
        var out: CFTypeRef?
        let query = item.merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { $1 }
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String) throws {
        SecItemDelete(item as CFDictionary)
        let add = item.merging([kSecValueData as String: Data(key.utf8), kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                                kSecAttrSynchronizable as String: false]) { $1 }
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw HermesFailure("This iPhone's Keychain did not take the key (error \(status)).") }
    }

    static func remove() { SecItemDelete(item as CFDictionary) }
}

/// Hermes without the Mac (experimental). With a key in this iPhone's Keychain the app always talks to Hermes itself,
/// over Tailscale, and hands the chat screen the same lines the Mac's daemon would; without one, everything goes
/// through the Mac as before. There is no switching per request.
@MainActor final class HermesDirect: ObservableObject {
    static let shared = HermesDirect()
    /// The pane Upload.save keeps picks on the phone for: they go to Hermes as data, not to the Mac.
    static let pane = "hermes-direct"
    static let urlKey = "hermesDirectURL"
    /// Sessions closed on this iPhone or on the Mac (`hidden` of the Mac's `hermes` state): never deleted from Hermes.
    static let hiddenKey = "hermesHidden"

    @Published private(set) var configured = false
    /// The chats Hermes is answering in, for the toolbar's light: those with a run in the outbox.
    @Published private(set) var working: Set<String> = []
    /// Prompts on their way and the runs Hermes works on, on disk so leaving or restarting the app loses none.
    private var outbox: [HermesOutgoing] = [] { didSet { working = Set(outbox.filter { $0.state == .sent }.map(\.chat)) } }
    /// Each run's answer so far, while this process follows it; gone after a restart, when the chat reloads at the end.
    private var live: [String: HermesTurn] = [:]
    private var following: [String: Task<Void, Never>] = [:]
    /// Chats whose lines no longer match what Hermes stored: reloaded when the run ends.
    private var stale: Set<String> = []
    /// Chats reloaded: their next read starts from the beginning.
    private var fresh: Set<String> = []
    /// The app is in the background: the system follows runs (HermesRuns), not this process.
    private var away = false
    /// Set while Hermes can't be reached; the chat shows it over the last history this iPhone kept.
    @Published private(set) var unreachable: String?

    var url: String {
        #if DEBUG
        if let port = Self.fake { return "http://127.0.0.1:\(port)" }
        #endif
        return sample ? "https://hermes.example.ts.net:8642" : UserDefaults.standard.string(forKey: Self.urlKey) ?? ""
    }

    #if DEBUG
    /// `-hermesFake PORT`: the simulator talks to a fake Hermes on this Mac (plain http to 127.0.0.1, a made-up key),
    /// to try a run through leaving the app without a real Hermes. Debug builds only.
    static let fake = UserDefaults.standard.string(forKey: "hermesFake").flatMap(Int.init)
    #endif

    /// Hermes' list, without hidden sessions; a new chat without a session yet is `pending`.
    private var tabs: [HermesChatTab] = []
    private var pending: String?
    /// Each chat's lines, starting with the `mode` line.
    private var logs: [String: [String]] = [:]
    private var loaded: Set<String> = []
    private var listedAt: Date?
    private var tried: [String: Date] = [:]
    private var sample = false
    /// No redirects: the key goes only to the address checked, and nothing is cached on disk.
    private let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)

    init() {
        configured = HermesKeychain.read() != nil && !url.isEmpty
        #if DEBUG
        if Self.fake != nil { configured = true }
        #endif
        if configured { restore() }
    }

    // MARK: The chat screen's requests, answered like the daemon's

    /// `ui.chat.read` of block "hermes": the chat's lines from `from` on, the newest chat's when `chat` is gone.
    func read(chat asked: String?, from: Int) async throws -> Msg {
        await refresh()
        // A chat closed here or elsewhere (a notification, the toast) says so; it never shows another chat.
        if let asked, target(asked, new: false) == .closed {
            let lines = [HermesRules.mode, HermesRules.closed]
            return Msg(type: "ui.chat", lines: Array(lines[min(max(from, 0), lines.count)...]), next: lines.count, busy: false, chat: asked, chats: shown)
        }
        let chat = pick(asked)
        do { try await load(chat) } catch { throw HermesFailure(Self.describe(error)) }
        let lines = logs[chat] ?? [HermesRules.mode]
        let start = chat == asked && fresh.remove(chat) == nil && (0...lines.count).contains(from) ? from : 0
        return Msg(type: "ui.chat", lines: Array(lines[start...]), next: lines.count, busy: working.contains(chat), chat: chat, chats: shown)
    }

    /// Adds the user's line and hands Hermes the prompt as a run, which goes on when the app leaves; returns the chat,
    /// a new chat's session once it has one. Throws only before the prompt is in the outbox (the draft stays).
    /// `new`: a session of its own, made now, for the start screen: never the newest chat, and never the `pending` one
    /// another send may be making a session for, so two quick sends make two chats.
    func send(chat asked: String?, new: Bool = false, text: String, images: [Data]) async throws -> String {
        var chat: String
        switch target(asked, new: new) {
        case .fresh: chat = "new-" + UUID().uuidString.prefix(8).lowercased()
        case .chat(let c): chat = c
        case .closed: throw HermesFailure("Dieser Chat wurde geschlossen")
        case .newest: chat = pick(nil)
        }
        guard !working.contains(chat) else { throw HermesFailure("Hermes antwortet noch") }
        let input = try HermesRules.input(text: text, images: images)
        let shownText = HermesRules.shown(text, images: images)
        // Leaving the app now still creates the session and hands Hermes the prompt (about 30 s).
        let done = Self.keepAlive()
        defer { done() }
        do {
            if !new { try await load(chat) }
            if new || (chat == pending && !sample) {
                let made = sample ? "s-" + chat : Self.sessionID(try await call("POST", "/api/sessions", body: [String: Any]()))
                guard let made else { throw HermesFailure("Hermes hat eine Sitzung ohne ID angelegt") }
                logs[made] = logs.removeValue(forKey: chat) ?? [HermesRules.mode]
                loaded.insert(made)
                if chat == pending { pending = nil }
                tabs.insert(HermesChatTab(id: made, title: HermesRules.short(text.isEmpty ? "🖼 Bild" : text), busy: false), at: 0)
                chat = made
            }
        } catch {
            failed(error)
            throw HermesFailure(Self.describe(error))
        }
        logs[chat, default: [HermesRules.mode]].append(HermesRules.user(shownText))
        if sample {
            logs[chat]?.append(HermesRules.line(["kind": "assistant", "id": HermesRules.id(), "text": "On it.", "at": HermesRules.now()]))
            return chat
        }
        // Without a Mac nothing else asks: the notification when Hermes is done needs it.
        Notifications.enable()
        let out = HermesOutgoing(id: UUID().uuidString, chat: chat, state: .sending, at: Date(), text: shownText)
        do {
            try FileManager.default.createDirectory(at: Self.outboxURL, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: HermesRules.runBody(input: input, session: chat))
                .write(to: Self.body(out.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            logs[chat]?.removeLast()
            throw HermesFailure("Dieses iPhone konnte die Nachricht nicht behalten: \(error.localizedDescription)")
        }
        outbox.append(out)
        save()
        await post(out.id)
        return chat
    }

    /// The retry link of a line (`HermesRules.retry`): sends that prompt again. False for any other link.
    func retry(_ url: URL) -> Bool {
        guard url.absoluteString.hasPrefix(HermesRules.retryURL) else { return false }
        let id = String(url.absoluteString.dropFirst(HermesRules.retryURL.count))
        if let o = outbox.first(where: { $0.id == id }), o.state != .sent, !working.contains(o.chat) { Task { await post(id) } }
        return true
    }

    // MARK: Runs: sent once, followed here in front, by the system while away

    /// Leaving the app: each run goes on in Hermes, and a background download of its events wakes the app when it ends.
    func leave() {
        away = true
        guard configured, !sample else { return }
        following.values.forEach { $0.cancel() }
        following = [:]
        for o in outbox where o.state == .sent { watch(o) }
        save()
    }

    /// Back in front: the downloads stop, runs are followed here again or their answers loaded, and prompts that didn't
    /// go out are sent again, once.
    func resume() async {
        away = false
        guard configured, !sample else { return }
        HermesRuns.shared.stopAll()
        for o in outbox {
            switch HermesRules.next(o, now: Date()) {
            case .resend:
                update(o.id) { $0.retried = true }
                await post(o.id)
            case .check:
                if let run = o.run, following[run] == nil { await check(run) }
            case .unclear:
                update(o.id) { $0.state = .failed; $0.retried = true; $0.shown = true }
                logs[o.chat, default: [HermesRules.mode]].append(HermesRules.retry("Status unklar", link: "erneut senden?", id: o.id))
            case .none: break
            }
        }
        save()
    }

    /// A background download of `run`'s events ended (HermesRuns): the events it got, none when it broke off.
    func woke(_ run: String, events: [(name: String, data: [String: Any])]) async {
        guard let o = outbox.first(where: { $0.run == run }) else { return }
        // The system may hand the download to the app before suspending it, without a wake of its own to wait for.
        let done = Self.keepAlive()
        defer { done() }
        if let end = apply(run, events) { return await ended(o, end) }
        // No end in it: an idle timeout, the tailnet gone or Hermes restarted. Hermes says how the run stands.
        switch await status(run) {
        case .some(nil), nil:
            // Still running, or Hermes out of reach: follow it again, a few times.
            guard o.restarts < 5 else { return }
            update(o.id) { $0.restarts += 1 }
            if let again = outbox.first(where: { $0.id == o.id }) { watch(again) }
            save()
        case .some(.some(let end)):
            await ended(o, await settle(run, end))
        }
    }

    /// Hands Hermes the prompt `id` of the outbox (POST /v1/runs), with the id as Idempotency-Key: sending again never
    /// starts a second run. Out of reach, it stays in the outbox for the next opening or the line's link.
    private func post(_ id: String) async {
        guard let o = outbox.first(where: { $0.id == id }) else { return }
        let done = Self.keepAlive()
        defer { done() }
        update(id) { $0.state = .sending }
        do {
            var r = try request("POST", "/v1/runs")
            r.httpBody = try Data(contentsOf: Self.body(id))
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.setValue(id, forHTTPHeaderField: "Idempotency-Key")
            let (data, response) = try await session.data(for: r)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            // Busy or down for a moment: worth sending again.
            if code == 429 || code >= 500 { throw URLError(.badServerResponse) }
            do {
                try await checked(response) { data }
                guard let run = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["run_id"] as? String else {
                    throw HermesFailure("Hermes hat einen Lauf ohne ID gestartet")
                }
                update(id) { $0.state = .sent; $0.run = run; $0.text = nil }
                reached()
                if let sent = outbox.first(where: { $0.id == id }) { away ? watch(sent) : follow(run) }
            } catch {
                // Hermes said no: the same request again won't help.
                drop(id)
                logs[o.chat]?.append(HermesRules.failed(Self.describe(error)))
            }
        } catch {
            failed(error)
            update(id) { $0.state = .failed }
            // Away, the next opening sends it again on its own; a line only when that doesn't help, and only one.
            if !away, o.shown != true {
                update(id) { $0.shown = true }
                logs[o.chat, default: [HermesRules.mode]].append(HermesRules.retry("Nicht gesendet", link: "tippen zum Wiederholen", id: id))
            }
        }
        save()
    }

    /// Follows `run` here, from the last event shown; a break while the app is in front asks Hermes how it stands.
    private func follow(_ run: String) {
        guard following[run] == nil, let o = outbox.first(where: { $0.run == run }) else { return }
        following[run] = Task {
            var sse = HermesSSE()
            do {
                var r = try request("GET", "/v1/runs/\(Self.path(run))/events", stream: true)
                if let seq = o.seq { r.setValue(String(seq), forHTTPHeaderField: "Last-Event-ID") }
                let (bytes, response) = try await session.bytes(for: r)
                try await checked(response) { Data() }
                for try await line in bytes.lines {
                    guard let (name, v) = sse.line(line) else { continue }
                    if let end = apply(run, [(name, v)]) { following[run] = nil; return await ended(o, end) }
                }
            } catch {
                // Cancelled by leave(): the system follows on. Not an error.
                if Task.isCancelled || away { return }
                // Out of reach, or the events are gone while the run goes on: ask again at most every 3 s.
                try? await Task.sleep(for: .seconds(3))
                if Task.isCancelled || away { return }
            }
            following[run] = nil
            await check(run)
        }
    }

    /// The run's events into the chat's lines; the run's end when one of them says it.
    private func apply(_ run: String, _ events: [(name: String, data: [String: Any])]) -> HermesRunEnd? {
        guard let i = outbox.firstIndex(where: { $0.run == run }) else { return nil }
        let chat = outbox[i].chat
        // Events shown by a process that is gone: their half of the answer is lost here, so the chat reloads at the end.
        if live[run] == nil, outbox[i].seq != nil { stale.insert(chat) }
        var turn = live[run] ?? HermesTurn()
        var end: HermesRunEnd?
        for (name, v) in events {
            if let seq = v["seq"] as? Int {
                guard seq > outbox[i].seq ?? -1 else { continue }
                outbox[i].seq = seq
            }
            if name == "replay.truncated" { stale.insert(chat) }
            logs[chat, default: [HermesRules.mode]] += turn.event(name, v)
            end = end ?? (name.hasPrefix("run.") ? HermesRules.runEnd(v) : nil)
        }
        if let learned = turn.learned {
            HermesMedia.remember(chat, key: learned.key, learned.images)
            turn.learned = nil
        }
        live[run] = turn
        return end
    }

    /// `GET /v1/runs/{id}`: nil when Hermes can't be reached, `.some(nil)` while the run goes on, else its end. A run
    /// Hermes no longer knows (404, restarted without its store) reads as interrupted.
    private func status(_ run: String) async -> HermesRunEnd?? {
        do {
            let (data, response) = try await session.data(for: request("GET", "/v1/runs/\(Self.path(run))"))
            if (response as? HTTPURLResponse)?.statusCode == 404 { return .some(.interrupted) }
            try await checked(response) { data }
            reached()
            return .some(HermesRules.runEnd(((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]))
        } catch {
            failed(error)
            return nil
        }
    }

    /// Opening the app, or a broken stream in front: follow the run on, or load what it left.
    private func check(_ run: String) async {
        guard !away, let o = outbox.first(where: { $0.run == run }) else { return }
        switch await status(run) {
        case nil: break
        case .some(nil): follow(run)
        case .some(.some(let end)):
            await ended(o, await settle(run, end))
        }
    }

    /// A run that ended without its events here: the chat loads what Hermes stored. An interrupted run (or one Hermes
    /// forgot) whose answer is stored counts as done.
    private func settle(_ run: String, _ end: HermesRunEnd) async -> HermesRunEnd {
        guard let o = outbox.first(where: { $0.run == run }) else { return end }
        stale.remove(o.chat)
        await reload(o.chat)
        if case .failed(let why) = end { logs[o.chat]?.append(HermesRules.failed(why)) }
        let answered = (logs[o.chat]?.last).map { $0.contains(#""kind":"assistant""#) } ?? false
        return end == .interrupted && answered ? .completed("") : end
    }

    /// After the run's lines: done runs leave the outbox; an interrupted one stays as a new prompt to send again.
    /// Away, a local notification says it, under one identifier per run.
    private func ended(_ o: HermesOutgoing, _ end: HermesRunEnd) async {
        let run = o.run ?? ""
        live[run] = nil
        following.removeValue(forKey: run)?.cancel()
        if stale.remove(o.chat) != nil { await reload(o.chat) }
        var end = end
        // Stopped before it finished (Hermes restarted or someone stopped it): the prompt can go again.
        if end == .interrupted {
            let again = UUID().uuidString
            try? FileManager.default.moveItem(at: Self.body(o.id), to: Self.body(again))
            update(o.id) { $0 = HermesOutgoing(id: again, chat: o.chat, state: .failed, at: Date(), retried: true) }
            logs[o.chat, default: [HermesRules.mode]].append(HermesRules.retry("Hermes wurde unterbrochen", link: "erneut senden", id: again))
        } else {
            drop(o.id)
        }
        if case .completed(let t) = end, t.isEmpty { end = .completed(Self.lastAnswer(logs[o.chat] ?? [])) }
        listedAt = nil // Hermes may have titled it by now
        save()
        let said = HermesRules.notice(end, name: UserDefaults.standard.string(forKey: HermesButton.nameKey) ?? "Hermes")
        let title = tabs.first { $0.id == o.chat }?.title ?? ""
        let onScreen = MacClient.shared.hermesShown && MacClient.shared.hermesChat == o.chat
        var failed = true
        if case .completed = end { failed = false }
        HermesHome.shared.ended(o.chat, failed: failed, onScreen: onScreen)
        switch HermesRecent.notice(active: !away && UIApplication.shared.applicationState == .active, onScreen: onScreen) {
        case .none: return
        // In front, the start screen says it; anywhere else, nothing, as before.
        case .toast: return HermesHome.shared.toast(HermesFinished(chat: o.chat, title: title, text: said.body, failed: failed))
        case .notification: break
        }
        let c = UNMutableNotificationContent()
        (c.title, c.body, c.sound) = (said.title, said.body, .default)
        c.subtitle = title
        // Opens the chat as the Mac's notifications do.
        c.userInfo = ["pane": "hermes:\(o.chat)"]
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "hermes:\(o.chat):\(run)", content: c, trigger: nil))
    }

    private static func lastAnswer(_ lines: [String]) -> String {
        for l in lines.reversed() {
            guard let v = (try? JSONSerialization.jsonObject(with: Data(l.utf8))) as? [String: Any] else { continue }
            if v["kind"] as? String == "user" { break }
            if v["kind"] as? String == "assistant", let t = v["text"] as? String { return t }
        }
        return ""
    }

    private func watch(_ o: HermesOutgoing) {
        guard let run = o.run, var r = try? request("GET", "/v1/runs/\(Self.path(run))/events", stream: true) else { return }
        if let seq = o.seq { r.setValue(String(seq), forHTTPHeaderField: "Last-Event-ID") }
        HermesRuns.shared.watch(r, run: run)
    }

    /// Loads the chat afresh from Hermes; its next read starts over.
    private func reload(_ chat: String) async {
        loaded.remove(chat)
        tried[chat] = nil
        try? await load(chat)
        fresh.insert(chat)
    }

    /// The chat's prompts Hermes doesn't have: their lines stay when the chat loads from Hermes (`history`). One that
    /// is Hermes' last user turn already did arrive, its answer lost: no second line.
    private func unsent(_ chat: String, after history: [String]) -> [String] {
        let last = history.last { $0.contains(#""kind":"user""#) }.flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }?["text"] as? String
        return outbox.filter { $0.chat == chat && $0.state != .sent }.flatMap { o -> [String] in
            guard let text = o.text else { return [HermesRules.retry("Hermes wurde unterbrochen", link: "erneut senden", id: o.id)] }
            let line = text == last ? [] : [HermesRules.user(text)]
            return line + (o.shown == true ? [HermesRules.retry("Nicht gesendet", link: "tippen zum Wiederholen", id: o.id)] : [])
        }
    }

    private func update(_ id: String, _ change: (inout HermesOutgoing) -> Void) {
        guard let i = outbox.firstIndex(where: { $0.id == id }) else { return }
        change(&outbox[i])
    }

    private func drop(_ id: String) {
        outbox.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: Self.body(id))
    }

    /// Up to ~30 s more when the app leaves; ended, not the app killed, when they run out.
    private static func keepAlive() -> () -> Void {
        let app = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        let end = { if task != .invalid { app.endBackgroundTask(task); task = .invalid } }
        task = app.beginBackgroundTask(withName: "Hermes", expirationHandler: end)
        return end
    }

    /// An empty chat; the first message makes it a session.
    func newChat() -> String {
        if let pending { return pending }
        let id = "new-" + UUID().uuidString.prefix(8).lowercased()
        pending = id
        logs[id] = [HermesRules.mode]
        loaded.insert(id)
        return id
    }

    /// Hides a chat here and, when the Mac can be reached, on the Mac too. Its session stays in Hermes.
    func close(_ chat: String) {
        if chat == pending {
            (pending, logs[chat]) = (nil, nil)
            return
        }
        learnHidden([chat])
        if MacClient.shared.state == .connected {
            Task { _ = try? await MacClient.shared.request(["type": .string("ui.hermes.close"), "chat": .string(chat)]) }
        }
    }

    /// Takes sessions hidden elsewhere (the Mac's list, whenever the Mac says it): hidden stays hidden.
    func learnHidden(_ sessions: [String]) {
        var all = hidden
        for s in sessions where !all.contains(s) { all.append(s) }
        // shortcut: the oldest 500 are forgotten, as on the Mac.
        UserDefaults.standard.set(Array(all.suffix(500)), forKey: Self.hiddenKey)
        objectWillChange.send()
    }

    /// The chat list on its own, for the start screen's ☰ and its "Letzte Chats".
    func chatList() async -> [HermesChatTab] {
        await refresh()
        return shown
    }

    /// Loads the histories "Letzte Chats" shows the last answer of (GET, once each, as a read would).
    func preload(_ chats: [String]) async {
        guard chats.contains(where: { !loaded.contains($0) }) else { return }
        for chat in chats { try? await load(chat) }
        objectWillChange.send()
    }

    /// The chat's last answer this iPhone has, for "Letzte Chats"; nil before its history loaded or while it answers.
    func lastAnswer(in chat: String) -> String? { logs[chat].map(Self.lastAnswer).flatMap { $0.isEmpty ? nil : $0 } }

    /// Since when Hermes works on the chat's run, for "arbeitet · 0:08".
    func started(_ chat: String) -> Date? { outbox.first { $0.chat == chat && $0.state == .sent }?.at }

    // MARK: Tasks, runs and health: GET only, nothing in Hermes changes

    /// Hermes' version from `/health`, nil when it doesn't answer within 5 s: the start screen's check.
    func health() async -> String? {
        #if DEBUG
        if sample { return unreachable == nil ? "0.23.1" : nil }
        #endif
        guard configured else { return nil }
        do {
            var r = try request("GET", "/health")
            r.timeoutInterval = 5
            let (data, response) = try await session.data(for: r)
            try await checked(response) { data }
            reached()
            return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["version"] as? String ?? ""
        } catch {
            failed(error)
            return nil
        }
    }

    /// What the daemon's `ui.hermes.jobs` answers: the tasks (paused ones too), the latest runs and the version.
    func tasks() async throws -> (jobs: Any, runs: Any, version: String?) {
        #if DEBUG
        if sample { return (HermesSamples.jobs, HermesSamples.runs, "0.23.1") }
        #endif
        do {
            let jobs = try await call("GET", "/api/jobs?include_disabled=true")
            // A Hermes without either still shows its tasks.
            let runs = (try? await call("GET", "/api/sessions?source=cron&limit=50")) ?? [:]
            let health = (try? await call("GET", "/health")) as? [String: Any]
            reached()
            return (jobs, runs, health?["version"] as? String)
        } catch {
            failed(error)
            throw HermesFailure(Self.describe(error))
        }
    }

    /// One session's stored messages: a run, to read or for its widget.
    func messages(_ session: String) async throws -> Any {
        #if DEBUG
        if sample { return HermesSamples.messages[session] ?? [:] }
        #endif
        return try await call("GET", "/api/sessions/\(Self.path(session))/messages")
    }

    // MARK: Settings

    /// Saves the address and the key (into the Keychain only), after the same checks as every request.
    func configure(url raw: String, key raw2: String) throws {
        var url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while url.hasSuffix("/") { url.removeLast() }
        if let why = HermesRules.refusal(url) { throw HermesFailure(why) }
        let key = raw2.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !key.contains(where: { $0.isNewline || $0.asciiValue.map { $0 < 32 } == true }) else { throw HermesFailure("Enter Hermes' API key.") }
        try HermesKeychain.save(key)
        UserDefaults.standard.set(url, forKey: Self.urlKey)
        reset()
        configured = true
    }

    /// Removes the key and this iPhone's copy of the chats; Hermes goes through the Mac again.
    func forget() {
        HermesKeychain.remove()
        UserDefaults.standard.removeObject(forKey: Self.urlKey)
        try? FileManager.default.removeItem(at: Self.cacheURL)
        try? FileManager.default.removeItem(at: HermesMedia.dir)
        reset()
        configured = false
    }

    /// "Connected", or why not.
    func check() async -> String {
        guard !sample else { return unreachable == nil ? "Connected" : HermesRules.unreachableText }
        do {
            _ = try await call("GET", "/v1/models")
            reached()
            return "Connected"
        } catch {
            failed(error)
            return Self.describe(error)
        }
    }

    // MARK: Inside

    private var hidden: [String] { UserDefaults.standard.stringArray(forKey: Self.hiddenKey) ?? [] }

    private var shown: [HermesChatTab] {
        let hidden = Set(hidden)
        let fresh = pending.map { [HermesChatTab(id: $0, title: "New Chat", busy: false)] } ?? []
        return fresh + tabs.filter { !hidden.contains($0.id) }.map { HermesChatTab(id: $0.id, title: $0.title, busy: working.contains($0.id)) }
    }

    /// The chat asked for (HermesRules.target), else the newest: a read or send without a chat.
    private func pick(_ asked: String?) -> String {
        if case .chat(let c) = target(asked, new: false) { return c }
        return shown.first?.id ?? newChat()
    }

    private func target(_ asked: String?, new: Bool) -> HermesRules.Target {
        HermesRules.target(asked: asked, new: new, pending: pending, shown: shown.map(\.id),
                           known: Set(logs.keys).union(outbox.map(\.chat)), hidden: Set(hidden))
    }

    /// A new key or none: the runs of the old one are no longer this iPhone's to follow, and their downloads stop.
    private func reset() {
        (tabs, pending, logs, loaded, listedAt, tried, unreachable) = ([], nil, [:], [], nil, [:], nil)
        following.values.forEach { $0.cancel() }
        (outbox, live, following, stale, fresh) = ([], [:], [:], [], [])
        HermesRuns.shared.stopAll()
        try? FileManager.default.removeItem(at: Self.outboxURL)
    }

    /// Hermes' list of sessions, at most every 10 s; a failure keeps the list there was.
    private func refresh() async {
        guard !sample, listedAt.map({ Date().timeIntervalSince($0) > 10 }) ?? true else { return }
        listedAt = Date()
        do {
            let all = try await HermesRules.pages { try await call("GET", "/api/sessions?source=api_server&limit=50&offset=\($0)") }
            let listed = HermesRules.visible(all, hidden: Set(hidden)).map { HermesChatTab(id: $0.session, title: $0.title.isEmpty ? "New Chat" : $0.title, busy: false) }
            // A session made here whose run Hermes doesn't list yet stays, first: it is where that message went.
            let ids = Set(listed.map(\.id))
            tabs = tabs.filter { t in !ids.contains(t.id) && outbox.contains { $0.chat == t.id } } + listed
            reached()
            save()
        } catch {
            failed(error)
        }
    }

    /// A chat's history, once; offline, the copy this iPhone kept, asking again every 10 s.
    private func load(_ chat: String) async throws {
        guard !sample, !loaded.contains(chat) else { return }
        if logs[chat] != nil, let last = tried[chat], Date().timeIntervalSince(last) < 10 { return }
        tried[chat] = Date()
        do {
            let history = try await call("GET", "/api/sessions/\(Self.path(chat))/messages")
            guard !loaded.contains(chat) else { return }
            let lines = HermesRules.history(history, images: HermesMedia.remembered(chat))
            logs[chat] = [HermesRules.mode] + lines + unsent(chat, after: lines)
            loaded.insert(chat)
            reached()
            save()
        } catch {
            failed(error)
            if logs[chat] == nil { throw error }
        }
    }

    private func request(_ method: String, _ path: String, body: Any? = nil, stream: Bool = false) throws -> URLRequest {
        var key = HermesKeychain.read(), fake = false
        #if DEBUG
        if Self.fake != nil { (key, fake) = ("fake-key", true) }
        #endif
        // The same check on every request, not only when saved.
        if !fake, let why = HermesRules.refusal(url) { throw HermesFailure(why) }
        guard let key, let target = URL(string: url + path) else { throw HermesFailure("Hermes ist auf diesem iPhone nicht eingerichtet.") }
        var r = URLRequest(url: target, timeoutInterval: stream ? 1800 : 20)
        r.httpMethod = method
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let body {
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if stream { r.setValue("text/event-stream", forHTTPHeaderField: "Accept") }
        return r
    }

    private func call(_ method: String, _ path: String, body: Any? = nil) async throws -> Any {
        let (data, response) = try await session.data(for: request(method, path, body: body))
        try await checked(response) { data }
        guard let v = try? JSONSerialization.jsonObject(with: data) else { throw HermesFailure("Hermes hat nicht mit JSON geantwortet") }
        return v
    }

    /// Throws what Hermes said for an answer that isn't 2xx. A server may echo the request: never the key.
    private func checked(_ response: URLResponse, body: () async throws -> Data) async throws {
        guard let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else { return }
        let v = (try? JSONSerialization.jsonObject(with: (try? await body()) ?? Data())) as? [String: Any]
        let said = [(v?["error"] as? [String: Any])?["message"], v?["error"], v?["detail"], v?["message"]].lazy.compactMap { $0 as? String }.first ?? "HTTP \(http.statusCode)"
        let safe = HermesKeychain.read().map { said.replacingOccurrences(of: $0, with: "•••") } ?? said
        throw HermesFailure([401, 403].contains(http.statusCode) ? "Hermes refused the API key (\(safe))" : safe)
    }

    private static func describe(_ error: Error) -> String { HermesRules.describe(error) }

    private func failed(_ error: Error) {
        if HermesRules.isUnreachable(error) { unreachable = HermesRules.unreachableText }
    }

    private func reached() { unreachable = nil }

    private static func path(_ id: String) -> String { id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id }

    private static func sessionID(_ v: Any) -> String? {
        let o = v as? [String: Any]
        return [o?["id"], o?["session_id"], (o?["session"] as? [String: Any])?["id"]].lazy.compactMap { ($0 as? String) ?? ($0 as? Int).map(String.init) }.first
    }

    // MARK: The last tabs and histories, for when Hermes can't be reached

    private struct Cache: Codable {
        var tabs: [HermesChatTab]
        var logs: [String: [String]]
    }

    private static var cacheURL: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("hermes-direct.json") }

    /// The outbox and the prompts' bodies: not in Caches, which iOS may empty.
    private static var outboxURL: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("hermes-outbox") }
    private static func body(_ id: String) -> URL { outboxURL.appendingPathComponent(id + ".json") }

    private func save() {
        guard !sample else { return }
        let keep = Set(tabs.prefix(30).map(\.id)).union(outbox.map(\.chat))
        let cache = Cache(tabs: tabs, logs: logs.filter { keep.contains($0.key) })
        try? JSONEncoder().encode(cache).write(to: Self.cacheURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        if outbox.isEmpty, !FileManager.default.fileExists(atPath: Self.outboxURL.path) { return }
        try? FileManager.default.createDirectory(at: Self.outboxURL, withIntermediateDirectories: true)
        try? JSONEncoder().encode(outbox).write(to: Self.outboxURL.appendingPathComponent("outbox.json"),
                                                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Not marked loaded: a read loads afresh when Hermes can be reached.
    private func restore() {
        if let data = try? Data(contentsOf: Self.outboxURL.appendingPathComponent("outbox.json")),
           let kept = try? JSONDecoder().decode([HermesOutgoing].self, from: data) { outbox = kept }
        guard let data = try? Data(contentsOf: Self.cacheURL), let cache = try? JSONDecoder().decode(Cache.self, from: data) else { return }
        (tabs, logs) = (cache.tabs, cache.logs)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest: URLRequest) async -> URLRequest? { nil }
    }

    #if DEBUG
    var isSample: Bool { sample }

    /// Made-up chats for screenshots without Hermes or a Mac: `-sampleHermes chat|offline|settings|setup`.
    func preview(_ mode: String) {
        sample = true
        configured = !["setup", "root-mac"].contains(mode)
        unreachable = mode.hasSuffix("offline") ? HermesRules.unreachableText : nil
        let line = { (o: [String: Any]) in HermesRules.line(o.merging(["id": HermesRules.id()]) { a, _ in a }) }
        tabs = [HermesChatTab(id: "s-rain", title: "A rainy Saturday in Hamburg", busy: false),
                HermesChatTab(id: "s-mail", title: "Reply to the landlord", busy: false),
                HermesChatTab(id: "s-backup", title: "Why did the backup fail?", busy: false)]
        logs["s-rain"] = [HermesRules.mode,
                          line(["kind": "user", "text": "What's a good plan for Saturday in Hamburg if it rains all day?"]),
                          line(["kind": "assistant", "text": "Let me check the forecast first."]),
                          line(["kind": "tool", "id": "t1", "tool": "web_search", "input": "Hamburg weather Saturday"]),
                          line(["kind": "result", "for": "t1", "text": "Rain all day, 9 °C, wind from the west", "ok": true]),
                          line(["kind": "assistant", "text": "Rain all day, so stay indoors:\n\n1. **Miniatur Wunderland** in the morning, before the queues.\n2. Lunch at the **Fischmarkt halls**.\n3. **Kunsthalle** in the afternoon.\n4. A concert at the **Elbphilharmonie** to finish."])]
        loaded = ["s-rain", "s-mail", "s-backup"]
        if mode.hasPrefix("v2") {
            // A morning with Hermes (round 2): marked dates and places, boxes, "2 Schritte", suggestions and a draft.
            let t = { (s: Double) in HermesRules.iso(Date().addingTimeInterval(s - 600)) }
            logs["s-rain"] = [HermesRules.mode,
                              line(["kind": "user", "text": "Was steht diese Woche noch an?", "at": t(0)]),
                              line(["kind": "assistant", "text": "Vier Dinge:\n\n- [ ] Steuer-Unterlagen\n- [x] Rechnung bezahlen\n- [ ] Auto TÜV am Dienstag, 5. Januar 2027 um 8:30\n- [ ] Geschenk für Mama", "at": t(4)]),
                              line(["kind": "user", "text": "Schreib der Vermieterin wegen der Heizung", "at": t(60)]),
                              line(["kind": "tool", "id": "t1", "tool": "email_search", "input": "Berger Heizung", "at": t(62)]),
                              line(["kind": "result", "for": "t1", "text": "3 Mails", "ok": true, "at": t(64)]),
                              line(["kind": "tool", "id": "t2", "tool": "calendar", "input": "Montag", "at": t(65)]),
                              line(["kind": "result", "for": "t2", "text": "frei", "ok": true, "at": t(66)]),
                              line(["kind": "assistant", "text": "Hier der Entwurf an Frau Berger, Hauptstraße 5, 20095 Hamburg:\n\n> Hallo Frau Berger, die Heizung im Bad ist seit Montag kalt. Könnte diese Woche jemand vorbeikommen? Danke!\n\nPasst das so?",
                                    "replies": ["Freundlicher", "Kürzer"], "draft": true, "at": t(80)])]
            if mode == "v2-live" {
                logs["s-rain"]?.append(contentsOf: [line(["kind": "user", "text": "Such Flüge nach Lissabon im März", "at": t(300)]),
                                                    line(["kind": "tool", "id": "t3", "tool": "web_search", "input": "Lissabon Flüge März", "at": t(302)]),
                                                    line(["kind": "result", "for": "t3", "text": "14 Flüge", "ok": true, "at": t(310)]),
                                                    line(["kind": "tool", "id": "t4", "tool": "browser", "input": "Gepäckpreise", "at": t(312)])])
                working = ["s-rain"]
            }
        }
        if mode == "v3" {
            // After a reload: Hermes' history names only paths; the one it had sent inlined comes back from the cache.
            let chart = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 400)).pngData { c in
                UIColor(red: 0.96, green: 0.95, blue: 1, alpha: 1).setFill(); c.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
                for (i, h) in [120, 210, 160, 300, 250].enumerated() {
                    UIColor(red: 0.45, green: 0.35, blue: 0.85, alpha: 1).setFill()
                    c.fill(CGRect(x: 60 + i * 110, y: 360 - h, width: 70, height: h))
                }
            }
            let stored: [String: Any] = ["messages": [
                ["role": "user", "content": "Wie war meine Woche?"],
                ["role": "assistant", "content": "", "tool_calls": [["id": "c1", "function": ["name": "web_search", "arguments": "{}"]]]],
                ["role": "tool", "tool_call_id": "c1", "content": "ok"],
                ["role": "assistant", "content": "Hier deine Woche:\n\nMEDIA:/home/hermes/.hermes/shots/steps.png\n\nDonnerstag war dein bester Tag. Den von gestern habe ich nicht mehr: MEDIA:/home/hermes/.hermes/shots/alt.png"],
            ]]
            let answer = (stored["messages"] as! [[String: Any]]).last!["content"] as! String
            let kept = [HermesMedia.key(answer): ["/home/hermes/.hermes/shots/steps.png": ["data:image/png;base64," + chart.base64EncodedString()]]]
            logs["s-rain"] = [HermesRules.mode] + HermesRules.history(stored, images: kept)
        }
        if mode == "images" {
            // A chart as Hermes inlines a MEDIA: image, a tag it did not, a web image and a broken one.
            let chart = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 400)).pngData { c in
                UIColor(red: 0.96, green: 0.95, blue: 1, alpha: 1).setFill(); c.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
                for (i, h) in [120, 210, 160, 300, 250].enumerated() {
                    UIColor(red: 0.45, green: 0.35, blue: 0.85, alpha: 1).setFill()
                    c.fill(CGRect(x: 60 + i * 110, y: 360 - h, width: 70, height: h))
                }
            }
            logs["s-rain"] = [HermesRules.mode,
                              line(["kind": "user", "text": "Show me this week's steps as a chart"]),
                              line(["kind": "assistant", "text": "Here is your week:\n\n![Steps this week](data:image/png;base64,\(chart.base64EncodedString()))\n\nThursday was your best day. I also saved a screenshot: MEDIA:/home/hermes/.hermes/shots/steps.png\n\n![Map](https://example.org/route.png)"])]
        }
    }
    #endif
}

/// Settings → Hermes on the iPhone: the way to Hermes (direct or through the Mac), the address, the key and how it stands.
struct HermesSettings: View {
    @ObservedObject private var mac = MacClient.shared
    @ObservedObject private var direct = HermesDirect.shared
    @AppStorage(HermesButton.nameKey) private var name = "Hermes"
    @AppStorage(HermesButton.avatarKey) private var avatar = ""
    @AppStorage(HermesButton.colorKey) private var color = ""
    @State private var address = ""
    @State private var key = ""
    @State private var status: String?
    @State private var problem: String?
    @State private var busy = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Name") {
                    HStack(spacing: 6) {
                        PixelAvatarView(avatar: avatar, color: color).frame(width: 20, height: 20)
                        Text(name)
                    }
                }
                LabeledContent("Route", value: direct.configured ? "Direct" : "Through Mac")
                if direct.configured {
                    LabeledContent("Address", value: direct.url)
                    LabeledContent("Key", value: "In the Keychain")
                    LabeledContent("Status", value: status ?? "Checking…")
                    Button("Remove Key", systemImage: "key.slash", role: .destructive) {
                        direct.forget()
                        status = nil
                    }
                }
            } footer: {
                Text(direct.configured
                     ? "This iPhone talks to Hermes over Tailscale itself, also while your Mac is off. Remove the key to go through the Mac again."
                     : "Hermes goes through Zurafa on your Mac. Use it on this iPhone to reach Hermes without the Mac. The name and avatar come from the Mac.")
            }
            // The Mac's daemon can't read its key (often after an update): the way out, as the Mac shows it.
            if let keychain = mac.hermes?.keychain {
                Section("On Your Mac") { Label(keychain, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            }
            if !direct.configured {
                Section {
                    Button("Use on This iPhone", systemImage: "iphone.and.arrow.forward") { takeKeyFromMac() }
                        .disabled(busy || mac.state != .connected || mac.hermes?.hasKey != true)
                } footer: {
                    Text(mac.state != .connected ? "Connect to your Mac to take Hermes' address and key from it."
                         : mac.hermes?.hasKey == true ? "Takes Hermes' address and key from your Mac, once, into this iPhone's Keychain."
                         : "Set up Hermes in Zurafa's Settings on your Mac first.")
                }
                Section {
                    TextField("https://my-server.tail1234.ts.net:8642", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("API Key", text: $key)
                    Button("Connect") { connect() }
                        .disabled(busy || address.isEmpty || key.isEmpty)
                } header: {
                    Text("Or Enter Them")
                } footer: {
                    Text("Hermes' Tailscale address (https) and its API_SERVER_KEY. Tailscale must be on.")
                }
            }
            if let problem {
                Section { Text(problem).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Hermes")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: direct.configured) { if direct.configured { status = await direct.check() } }
    }

    /// The only place the iPhone asks the Mac for Hermes' key, and only from the button's tap (HermesRulesTests checks this).
    private func takeKeyFromMac() {
        busy = true
        Task {
            defer { busy = false }
            do {
                let export = try await mac.request(["type": .string("ui.hermes.export")])
                guard let url = export.url, let key = export.key else { throw HermesFailure("The Mac's Zurafa is too old to hand over Hermes; update it.") }
                try direct.configure(url: url, key: key)
                for (k, value) in [(HermesButton.nameKey, export.name), (HermesButton.avatarKey, export.avatar), (HermesButton.colorKey, export.color)] {
                    if let value { UserDefaults.standard.set(value, forKey: k) }
                }
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func connect() {
        do {
            try direct.configure(url: address, key: key)
            (key, problem) = ("", nil)
        } catch {
            problem = error.localizedDescription
        }
    }
}

#if DEBUG
/// `-sampleHermes chat|offline` shows the chat as it goes direct, `settings|setup` Settings → Hermes, `home|home-offline|home-macback`
/// the start screen, `tasks|job|run|chats|info|allow-job` the rest, without Hermes or a Mac; the app's init fills HermesDirect before anything reads it.
struct SampleHermes: View {
    let mode: String
    @ObservedObject private var tasks = HermesTasksFeed.shared
    var body: some View {
        Group {
            switch mode {
            case "settings", "setup": NavigationStack { HermesSettings() }
            case "home", "home-offline", "home-macback": HermesHomeScreen()
            // The app's own root, no Mac connection made: the sessions' Hermes button, "‹ Mac" and a notification tap's sheet.
            case "root", "root-mac": RootView()
            case "tasks": NavigationStack { HermesTasksView() }
            case "job": NavigationStack { if let job = tasks.jobs.first(where: { $0.id == "j1" }) { HermesJobDetail(job: job) } }
            case "run": NavigationStack { if let run = tasks.runs.first { HermesRunScreen(run: run) } }
            case "chats": NavigationStack { HermesChatList(chats: [HermesChatTab(id: "s-rain", title: "A rainy Saturday in Hamburg", busy: false),
                                                                  HermesChatTab(id: "s-mail", title: "Reply to the landlord", busy: true),
                                                                  HermesChatTab(id: "s-backup", title: "Why did the backup fail?", busy: false)],
                                                           current: "s-rain", pick: { _ in }, close: { _ in }) }
            case "info": HermesInfo()
            default: NavigationStack { HermesScreen() }
            }
        }
        .task { await tasks.load() }
        .onAppear {
            UserDefaults.standard.set("Hermes", forKey: HermesButton.nameKey)
            if mode.hasPrefix("home") { HermesHome.shared.preview(mode == "home-offline" ? .offline : .hermes, macBack: mode == "home-macback") }
            if mode == "root-mac" { MacClient.shared.previewHermes() }
            if mode.hasPrefix("root") { HermesHome.shared.previewCards() }
            if let c = UserDefaults.standard.string(forKey: "sampleConnection") { HermesConnection.shared.preview(c) }
            if UserDefaults.standard.bool(forKey: "sampleMuted") { HermesHome.shared.previewMuted() }
            // `-sampleNotifyMute FILE`: a push's JSON, "Aufgabe stummschalten" on it as Notifications does it.
            if let file = UserDefaults.standard.string(forKey: "sampleNotifyMute"), let data = FileManager.default.contents(atPath: file),
               let info = (try? JSONSerialization.jsonObject(with: data)) as? [AnyHashable: Any] { Task { await Notifications.mute(info) } }
            // `-sampleNotifyTap FILE`: a push's JSON (the relay's notifyPush), tapped as Notifications does it.
            if let file = UserDefaults.standard.string(forKey: "sampleNotifyTap"), let data = FileManager.default.contents(atPath: file),
               let info = (try? JSONSerialization.jsonObject(with: data)) as? [AnyHashable: Any] { Notifications.openHermes(info) }
        }
    }
}
#endif

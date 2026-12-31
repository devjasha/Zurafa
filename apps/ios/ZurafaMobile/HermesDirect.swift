import AgentChat
import Security
import SwiftUI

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
    /// The chats Hermes is answering in, for the toolbar's light.
    @Published private(set) var working: Set<String> = []
    /// Set while Hermes can't be reached; the chat shows it over the last history this iPhone kept.
    @Published private(set) var unreachable: String?

    var url: String { sample ? "https://hermes.example.ts.net:8642" : UserDefaults.standard.string(forKey: Self.urlKey) ?? "" }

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
        if configured { restore() }
    }

    // MARK: The chat screen's requests, answered like the daemon's

    /// `ui.chat.read` of block "hermes": the chat's lines from `from` on, the newest chat's when `chat` is gone.
    func read(chat asked: String?, from: Int) async throws -> Msg {
        await refresh()
        let chat = pick(asked)
        do { try await load(chat) } catch { throw HermesFailure(Self.describe(error)) }
        let lines = logs[chat] ?? [HermesRules.mode]
        let start = chat == asked && (0...lines.count).contains(from) ? from : 0
        return Msg(type: "ui.chat", lines: Array(lines[start...]), next: lines.count, busy: working.contains(chat), chat: chat, chats: shown)
    }

    /// Adds the user's line and streams Hermes' answer; returns the chat, a new chat's session once it has one.
    func send(chat asked: String?, text: String, images: [Data]) async throws -> String {
        var chat = pick(asked)
        if let asked, chat != asked { throw HermesFailure("This chat was closed") }
        guard !working.contains(chat) else { throw HermesFailure("Hermes is still answering") }
        let input = try HermesRules.input(text: text, images: images)
        let shownText = HermesRules.shown(text, images: images.count)
        do {
            try await load(chat)
            if chat == pending, !sample {
                guard let made = Self.sessionID(try await call("POST", "/api/sessions", body: [String: Any]())) else {
                    throw HermesFailure("Hermes created a session without an id")
                }
                logs[made] = logs.removeValue(forKey: chat) ?? [HermesRules.mode]
                loaded.insert(made)
                pending = nil
                tabs.insert(HermesChatTab(id: made, title: HermesRules.short(shownText), busy: false), at: 0)
                chat = made
            }
        } catch {
            failed(error)
            throw HermesFailure(Self.describe(error))
        }
        logs[chat, default: [HermesRules.mode]].append(HermesRules.user(shownText))
        working.insert(chat)
        let session = chat
        if sample {
            logs[session]?.append(HermesRules.line(["kind": "assistant", "id": HermesRules.id(), "text": "On it.", "at": HermesRules.now()]))
            working.remove(session)
        } else {
            Task { await stream(session, input: input) }
        }
        return chat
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

    /// The chat list on its own, for the start screen's ☰.
    func chatList() async -> [HermesChatTab] {
        await refresh()
        return shown
    }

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

    private func pick(_ asked: String?) -> String {
        if let asked, asked == pending || shown.contains(where: { $0.id == asked }) { return asked }
        return shown.first?.id ?? newChat()
    }

    private func reset() {
        (tabs, pending, logs, loaded, listedAt, tried, unreachable) = ([], nil, [:], [], nil, [:], nil)
    }

    /// Hermes' list of sessions, at most every 10 s; a failure keeps the list there was.
    private func refresh() async {
        guard !sample, listedAt.map({ Date().timeIntervalSince($0) > 10 }) ?? true else { return }
        listedAt = Date()
        do {
            let all = try await HermesRules.pages { try await call("GET", "/api/sessions?source=api_server&limit=50&offset=\($0)") }
            tabs = HermesRules.visible(all, hidden: Set(hidden)).map { HermesChatTab(id: $0.session, title: $0.title.isEmpty ? "New Chat" : $0.title, busy: false) }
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
            logs[chat] = [HermesRules.mode] + HermesRules.history(history)
            loaded.insert(chat)
            reached()
            save()
        } catch {
            failed(error)
            if logs[chat] == nil { throw error }
        }
    }

    /// One turn's stream of events into lines; a failure ends it with a line that says so.
    private func stream(_ chat: String, input: Any) async {
        var turn = HermesTurn(), sse = HermesSSE()
        do {
            let (bytes, response) = try await session.bytes(for: request("POST", "/api/sessions/\(Self.path(chat))/chat/stream", body: ["input": input], stream: true))
            try await checked(response) {
                var data = Data()
                for try await b in bytes where data.count < 65536 { data.append(b) }
                return data
            }
            for try await line in bytes.lines {
                guard let (name, v) = sse.line(line) else { continue }
                logs[chat, default: [HermesRules.mode]] += turn.event(name, v)
            }
            logs[chat]? += turn.flush()
            if !turn.ended { throw HermesFailure("the answer stopped before it finished") }
            reached()
        } catch {
            logs[chat]? += turn.flush() + [HermesRules.failed(Self.describe(error))]
            failed(error)
        }
        working.remove(chat)
        listedAt = nil // Hermes may have titled it by now
        save()
    }

    private func request(_ method: String, _ path: String, body: Any? = nil, stream: Bool = false) throws -> URLRequest {
        // The same check on every request, not only when saved.
        if let why = HermesRules.refusal(url) { throw HermesFailure(why) }
        guard let key = HermesKeychain.read(), let target = URL(string: url + path) else { throw HermesFailure("Hermes is not set up on this iPhone.") }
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
        guard let v = try? JSONSerialization.jsonObject(with: data) else { throw HermesFailure("Hermes answered with something other than JSON") }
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

    private func save() {
        guard !sample else { return }
        let keep = Set(tabs.prefix(30).map(\.id))
        let cache = Cache(tabs: tabs, logs: logs.filter { keep.contains($0.key) })
        try? JSONEncoder().encode(cache).write(to: Self.cacheURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Not marked loaded: a read loads afresh when Hermes can be reached.
    private func restore() {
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
        configured = mode != "setup"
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
/// the start screen, `tasks|job|run|chats|info` the rest, without Hermes or a Mac; the app's init fills HermesDirect before anything reads it.
struct SampleHermes: View {
    let mode: String
    @ObservedObject private var tasks = HermesTasksFeed.shared
    var body: some View {
        Group {
            switch mode {
            case "settings", "setup": NavigationStack { HermesSettings() }
            case "home", "home-offline", "home-macback": HermesHomeScreen()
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
            if let c = UserDefaults.standard.string(forKey: "sampleConnection") { HermesConnection.shared.preview(c) }
            if UserDefaults.standard.bool(forKey: "sampleHermesAsks") { HermesHome.shared.previewAsks() }
        }
    }
}
#endif

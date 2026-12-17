import AgentChat
import SwiftUI

/// A pane's chat: from `zurafa-orch follow`, or through the daemon for a remote pane or Hermes.
@MainActor final class PaneFeed: ChatFeed {
    /// Hermes only: a run is streaming its answer.
    @Published private(set) var busy = false
    /// What the user calls their Hermes, from the daemon's chat reads.
    @Published private(set) var name: String?
    /// Its pixel avatar and color ids, read with the name.
    @Published private(set) var avatar: String?
    @Published private(set) var color: String?
    /// Hermes only: the chat read, chosen by `show`; nil reads the newest, which the first read names.
    @Published private(set) var chat: String?
    /// Hermes only: every chat, newest first, for the tabs.
    @Published var chats: [HermesChatTab] = []
    private var poll: Task<Void, Never>?
    /// What the daemon sent so far: the chat's last lines first, then older pages.
    private var pages = ChatPages()
    /// The remote pane or Hermes block read, for older pages; nil for a local pane.
    private var remote: String?
    /// An older page is being read.
    private var reading = false
    /// Sends a daemon request; tests replace it.
    var read: ([String: JSONValue]) async throws -> Msg = { try await DaemonClient.shared.request($0) }

    /// One feed per pane and agent session, kept while the chat is hidden: switching back (⌥⌘C, a tab)
    /// shows it at once instead of starting zurafa-orch and laying the whole chat out again.
    private static var feeds: [String: PaneFeed] = [:]
    static func of(_ key: String) -> PaneFeed {
        if let feed = feeds[key] { return feed }
        let feed = PaneFeed()
        feeds[key] = feed
        return feed
    }
    /// Stops the feeds of panes that are gone, or whose pane moved on to another session.
    static func keep(_ keys: Set<String>) {
        for (key, feed) in feeds where !keys.contains(key) {
            feed.stop()
            feeds[key] = nil
        }
    }
    static func key(_ pane: String, _ m: PaneMeta) -> String { "\(pane) \(m.thread?.session ?? m.program.title)" }

    /// zurafa-orch: ZURAFA_ORCH, else the one the app ships, else one installed beside the shell's tools
    /// (a `swift run` build has no bundle).
    static func orch() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [ProcessInfo.processInfo.environment["ZURAFA_ORCH"], Bundle.main.url(forResource: "zurafa-orch", withExtension: nil)?.path].compactMap { $0 }
            + ["\(home)/.local/bin", "\(home)/.cargo/bin", "/opt/homebrew/bin", "/usr/local/bin"].map { "\($0)/zurafa-orch" }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// A remote pane's agent writes its transcript on its host: the daemon follows it there, and
    /// this reads its lines, as the phone does.
    func start(remotePane pane: String) {
        guard poll == nil else { return }
        remote = pane
        poll = Task { [weak self] in
            while !Task.isCancelled {
                guard var request = self?.pages.query else { return }
                (request["type"], request["block"]) = (.string("ui.chat.read"), .string(pane))
                let asked = self?.chat
                if let asked { request["chat"] = .string(asked) }
                do {
                    guard let read = self?.read else { return }
                    let reply = try await read(request)
                    guard let self, !Task.isCancelled else { return }
                    self.problem = nil
                    if let chats = reply.chats, chats != self.chats { self.chats = chats }
                    if let shown = reply.chat, shown != asked {
                        // The chat asked for was closed: show the one the daemon read instead, from its start.
                        if asked == nil { self.chat = shown } else {
                            self.show(chat: shown, pane: pane)
                            return
                        }
                    }
                    if let lines = reply.lines {
                        if self.pages.take(lines, first: reply.first, next: reply.next) { self.restart() } else if !lines.isEmpty { self.publish(lines) }
                    }
                    if let busy = reply.busy, busy != self.busy { self.busy = busy }
                    if let name = reply.name, name != self.name { self.name = name }
                    if reply.avatar != self.avatar { self.avatar = reply.avatar }
                    if reply.color != self.color { self.color = reply.color }
                } catch {
                    self?.problem = error.localizedDescription
                }
                // shortcut: polls each second while the chat shows; have the daemon push lines as events if this lags.
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    override var hasEarlier: Bool { pages.hasEarlier }

    /// Reads the page of lines before those shown, as the chat's "earlier" button asks, and lays the chat out again with them.
    override func earlier() async {
        guard let remote, pages.hasEarlier, !reading else { return }
        reading = true
        defer { reading = false }
        var request: [String: JSONValue] = ["type": .string("ui.chat.read"), "block": .string(remote), "before": .number(Double(pages.first))]
        if let chat { request["chat"] = .string(chat) }
        do {
            let reply = try await read(request)
            guard let lines = reply.lines else { return }
            objectWillChange.send() // `hasEarlier` may change with no new lines
            // A page that no longer fits (the chat started over or switched meanwhile) is dropped.
            if pages.prepend(lines, first: reply.first), !lines.isEmpty { restart() }
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Hermes only: reads another chat from its start.
    func show(chat: String?, pane: String) {
        poll?.cancel()
        poll = nil
        self.chat = chat
        clear()
        pages = ChatPages()
        busy = false
        start(remotePane: pane)
    }

    /// Lays the chat out again from all lines read.
    private func restart() {
        var log = ChatLog()
        log.add(pages.lines.map { Data($0.utf8) })
        self.log = log
    }

    func start(pane: String) {
        guard let orch = Self.orch() else {
            problem = "Chat needs zurafa-orch, which this build of Zurafa lacks (set ZURAFA_ORCH to one)."
            return
        }
        start(orch, ["--socket", DaemonClient.socket, "follow", "--pane", pane])
    }

    override func stop() {
        super.stop()
        poll?.cancel()
        poll = nil
    }
}

extension ChatAgent {
    /// A pane as the chat sees it.
    init(_ m: PaneMeta) {
        let id = m.thread?.agent ?? { switch m.program { case .claude: "claude"; case .codex: "codex"; case .pi: "pi"; default: "" } }()
        let state: ChatAgent.State = switch m.record?.state { case "working": .working; case "blocked": .blocked; default: .idle }
        self.init(id: id, name: m.agentName, icon: ChatIcon(image: AgentIcon.brandGlyph(m.program), symbol: m.program.icon, color: m.program.badge.color),
                  dir: m.pwd, folder: m.cwd, state: state, message: m.statusMessage, asksPermission: m.waitingForPermission,
                  permission: Self.permission(m, agent: id))
    }

    /// The permission prompt the chat's card shows: what it wants, the command, and its menu once confirmed,
    /// with Codex's warning under its "always".
    static func permission(_ m: PaneMeta, agent: String) -> ChatPermission? {
        guard m.waitingForPermission, let r = m.record, let prompt = r.prompt else { return nil }
        let options = r.options ?? []
        let warnings = Dictionary(uniqueKeysWithValues: options.indices.compactMap { i in r.alwaysWarning(i + 1, agent: agent).map { (i + 1, $0) } })
        return ChatPermission(prompt: prompt, title: r.title, detail: r.detail, options: options, warnings: warnings)
    }
}

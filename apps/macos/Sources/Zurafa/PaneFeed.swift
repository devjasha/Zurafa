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
        poll = Task { [weak self] in
            while !Task.isCancelled {
                guard var request = self?.pages.query else { return }
                (request["type"], request["block"]) = (.string("ui.chat.read"), .string(pane))
                let asked = self?.chat
                if let asked { request["chat"] = .string(asked) }
                do {
                    let reply = try await DaemonClient.shared.request(request)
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
                    // shortcut: reads all older pages at once, as ChatView can't ask for them; read them as its "earlier" button shows (zurafa-chat) instead.
                    while self.pages.hasEarlier, !Task.isCancelled {
                        var older: [String: JSONValue] = ["type": .string("ui.chat.read"), "block": .string(pane), "before": .number(Double(self.pages.first))]
                        if let asked { older["chat"] = .string(asked) }
                        let page = try await DaemonClient.shared.request(older)
                        guard !Task.isCancelled, self.pages.prepend(page.lines ?? [], first: page.first) else { break }
                        if page.lines?.isEmpty == false { self.restart() }
                    }
                } catch {
                    self?.problem = error.localizedDescription
                }
                // shortcut: polls each second while the chat shows; have the daemon push lines as events if this lags.
                try? await Task.sleep(for: .seconds(1))
            }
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
                  dir: m.pwd, folder: m.cwd, state: state, message: m.statusMessage, asksPermission: m.waitingForPermission)
    }
}

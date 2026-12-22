import AgentChat
import SwiftUI
import UniformTypeIdentifiers

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var colorScheme: ColorScheme? {
        switch self { case .system: nil; case .light: .light; case .dark: .dark }
    }
    /// Flips what is on screen, so one press always switches; `.system` resolves through the OS appearance.
    func toggled(systemDark: Bool) -> AppearanceMode {
        self == .dark || (self == .system && systemDark) ? .light : .dark
    }
}

enum TabStripLayout: String {
    case horizontal, vertical
}

struct Toast: Identifiable, Equatable {
    let id = UUID()
    let pane: String
    let program: Program
    let title, subtitle, body: String
    let blocked, permission: Bool
    let at = Date()
    /// The permission prompt it was drawn for, and its menu's hash once confirmed: its buttons answer only that.
    var prompt: String? = nil
    var hash: String? = nil
}

extension PaneMeta {
    var statusItems: [StatusItem] {
        statuses.map { StatusItem(id: $0.key, record: $0.value) }
            .sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }
}

struct StatusItem: Identifiable {
    let id: String
    let record: ProgramStatus

    var program: Program? { AgentIcon.program(for: record.app) }

    func label(default fallback: String) -> String {
        if let title = record.title, !title.isEmpty { return title }
        if !id.isEmpty { return id }
        if let app = record.app, !app.isEmpty { return app }
        return fallback
    }

    var stateLabel: String {
        let state = record.state == "done" ? "Done" : record.state.capitalized
        if let progress = record.progress { return "\(state) \(progress)%" }
        return state
    }
}

enum EditorKind: String, Identifiable {
    case renameSession, renameTab, addHost, editHost, newSession, goDirectory
    var id: String { rawValue }
}

/// UI projection of Rust's authoritative snapshot and event stream.
@MainActor final class Workspace: ObservableObject {
    @Published private(set) var tabs: [Tab] = []
    @Published private(set) var selected = 0 { didSet { markDoneSeen() } }
    @Published private(set) var metas: [String: PaneMeta] = [:] {
        didSet {
            Attention.shared.setBadge(metas.values.filter { $0.status == "blocked" }.count)
            publishActivity()
            markDoneSeen()
        }
    }
    /// Panes whose "done" was on screen; their tab drops the done dot until they finish again.
    private(set) var seenDone = Set<String>()

    private func markDoneSeen() {
        let done = Set(metas.filter { $0.value.statuses.values.contains { $0.state == "done" } }.keys)
        seenDone.formIntersection(done)
        if tabs.indices.contains(selected) { seenDone.formUnion(done.intersection(tabs[selected].panes)) }
    }
    @Published private(set) var sessionID = "default"
    @Published private(set) var hosts: [RemoteHost] = []
    /// Online tailnet machines not saved yet, offered by Add Host.
    @Published private(set) var tailnetHosts: [RemoteHost] = []
    /// VMs on this Mac's shared network not saved yet, offered by Add Host.
    @Published private(set) var vmHosts: [RemoteHost] = []
    @Published var paletteOpen = false
    @Published var sidebarHidden = false
    @Published var fileTreeOpen = false
    @Published var hermesOpen = false
    /// The agent list under the top bar's counters, open while the pointer is on the counters or the list.
    @Published var activityOpen = false
    /// Where the counters sit in the window, so the list opens right under them.
    @Published var activityAnchor = CGRect.zero
    var activityHover = (counters: false, list: false)
    /// The Hermes chat the panel shows; set it to show another.
    @Published var hermesChat: String?
    /// Hermes' state from the daemon (`working`, `name`, `avatar`, `color`, `hasKey`); nil until known.
    @Published private(set) var hermes: Msg?
    @Published var sessionPickerOpen = false
    @Published var editor: EditorKind?
    @Published private(set) var editingHost: RemoteHost?
    @Published var confirmCloseSession = false
    /// The Zur pane whose Stop waits for its confirmation.
    @Published var confirmStopZur: String?
    @Published var appearance = AppearanceMode(rawValue: UserDefaults.standard.string(forKey: "appearance") ?? "system") ?? .system
    @Published private(set) var tabStripLayout = TabStripLayout(rawValue: UserDefaults.standard.string(forKey: "tabStripLayout") ?? "horizontal") ?? .horizontal
    @Published private(set) var commandError: String?
    @Published private(set) var notice: String?
    /// In-app banners for panes that need you or finished while Zurafa is in front, newest first.
    @Published private(set) var toasts: [Toast] = []
    /// The approval card the keyboard answers (its pane), from ⌘⇧Y.
    @Published var approvalFocus: String?
    @Published private(set) var workspaceBackground: Color?
    @Published private(set) var style = ZurafaStyle()
    /// Measured by `WindowConfig`; the defaults are the compact title bar's, used until the first layout.
    @Published var windowControls = CGSize(width: 90, height: 40)
    /// `theme =` from config.zurafa.
    @Published private(set) var themeName: String?
    @Published private(set) var config = ZurafaConfig()
    /// Shown while the theme picker's selection moves; config.zurafa is untouched until one is chosen.
    private var previewedTheme: String?
    /// Open preview per workspace, so it stays behind when switching workspaces.
    @Published private var previews: [String: FilePreview] = [:]
    var preview: FilePreview? { previews[sessionID] }
    /// A spawned agent's pane shown beside the tab, per workspace, instead of switching to its own tab.
    @Published private var peeks: [String: String] = [:]
    /// The agent pane has the keyboard; clicking it must not switch to the agent's own tab.
    @Published var peekFocused = false
    /// Nil once the pane is gone, or while its own tab is in view: a terminal shows in one place at a time.
    var peek: String? {
        guard let pane = peeks[sessionID], tabs.contains(where: { $0.panes.contains(pane) }),
              !tab.panes.contains(pane) else { return nil }
        return pane
    }
    @Published private(set) var backgroundImage = BackgroundImageStore.load()
    @Published private(set) var backgroundImageEnabled = UserDefaults.standard.object(forKey: "backgroundImageEnabled") as? Bool ?? true
    private(set) var backgroundFilter = BackgroundFilter.none
    /// The unfiltered image and the original it came from; filters render from the original.
    private var backgroundPlain = BackgroundImageStore.load()
    private var backgroundSource = (BackgroundImageStore.loadSource() ?? BackgroundImageStore.load())?
        .cgImage(forProposedRect: nil, context: nil, hints: nil)
    private var backgroundRender: Task<Void, Never>?
    private var backgroundPath: String?

    private let daemon = DaemonClient.shared
    private var snapshot: EventSnapshot?
    private var refreshTask: Task<Void, Never>?
    private var creatingInitialTab = false
    private var requiredRevision: UInt64 = 0
    private var configModified: Date?
    private var latestEventSequence: UInt64 = 0
    var sessions: [SessionSnapshot] { (snapshot?.sessions.values ?? Dictionary<String, SessionSnapshot>().values).sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending } }
    /// Workspace picker order: this Mac first, then remote sessions grouped by host, then the Zurs' own when they are
    /// folded into the Zurs list. ⌘1–9 follow it while the picker is open.
    var orderedSessions: [SessionSnapshot] {
        let all = sessions.filter { $0.remote == nil }
            + sessions.filter { $0.remote != nil }.sorted { ($0.remote?.hostname ?? "", $0.label) < ($1.remote?.hostname ?? "", $1.label) }
        return all.filter { !folded($0) } + all.filter(folded)
    }
    /// A Zur's own workspace while Show Zur Workspaces is off: it leaves the sidebar for its Zur's row.
    func folded(_ s: SessionSnapshot) -> Bool { !style.showZurWorkspaces && s.isZurWorkspace(in: Captains.shared.known) }
    var currentSession: SessionSnapshot? { snapshot?.sessions[sessionID] }
    var name: String { currentSession?.label ?? "Workspace" }
    var hostLabel: String { currentSession?.remote?.hostname ?? "This Mac" }
    var tab: Tab { tabs.indices.contains(selected) ? tabs[selected] : Tab(id: "", label: "", layout: .pane(""), focus: "", zoomed: false) }
    /// Live metas cover every workspace, so the sidebar and session switches show current icons and statuses.
    func meta(_ id: String) -> PaneMeta { metas[id] ?? PaneMeta() }
    func tabs(in session: SessionSnapshot) -> [Tab] {
        session.windows.map { w in Tab(id: w.windowID, label: w.label, layout: w.layout, focus: w.selectedBlock, zoomed: w.zoomedBlock != nil, floating: w.floating ?? []) }
    }

    /// `offline`: no daemon, config or Zurs, for views rendered off-screen in tests.
    init(offline: Bool = false) {
        if offline { return }
        TerminalStore.shared.onFocus = { [weak self] id in
            guard let self else { return }
            if id == peek { peekFocused = true } else { focus(id) }
        }
        TerminalStore.shared.onOpenLink = { [weak self] id, link in self?.openPreview(link, from: id) ?? false }
        Attention.shared.start(onOpen: { [weak self] pane in
                                   if pane.hasPrefix("hermes:") { self?.openHermes(chat: String(pane.dropFirst(7))) }
                                   else if pane.hasPrefix("captain:") { self?.openCaptain(pane.dropFirst(8).split(separator: ":").first.map(String.init)) }
                                   else { self?.jump(to: pane) }
                               },
                               onAnswer: { [weak self] pane, key, prompt, hash in self?.answerPermission(pane, key: key, prompt: prompt, hash: hash) })
        loadZurafaConfig()
        syncTerminalAppearance()
        Captains.shared.start()
        // shortcut: polls the config's modification date once a second; catches every editor's save style. Switch to FSEvents if it ever shows up in profiles.
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadConfigIfChanged() }
        }
        daemon.onSnapshot = { [weak self] snapshot in
            self?.apply(snapshot)
            self?.publishAppearance() // a restarted daemon has forgotten it
            self?.registerActions() // and every connection's actions
            Task { [weak self] in if let m = try? await DaemonClient.shared.request(["type": .string("ui.hermes.state")]) { self?.hermes = m } }
            // A restarted daemon starts with its tailnet listener off; turn it back on if Settings has it on.
            if UserDefaults.standard.bool(forKey: ServerPane.listenKey) {
                Task { _ = try? await DaemonClient.shared.request(ServerPane.listenRequest(true)) }
            }
        }
        daemon.onEvent = { [weak self] event in self?.apply(event) }
        daemon.onAction = { [weak self] m in self?.answer(m) }
        daemon.onTheme = { [weak self] name in
            // Only a listed name: it ends up in the config file.
            guard let self, name.isEmpty || self.themes().contains(where: { $0.name == name }) else { return }
            self.setTheme(name)
        }
        daemon.onHermes = { [weak self] m in self?.hermesChanged(m) }
        daemon.onDisconnect = { [weak self] in self?.commandError = "Reconnecting to daemon…" }
        daemon.start()
        refreshHosts()
    }

    private func displayPath(_ pwd: String?) -> String {
        guard let pwd else { return "~" }
        let path = URL(string: pwd)?.isFileURL == true ? URL(string: pwd)!.path : pwd
        return (path as NSString).abbreviatingWithTildeInPath
    }

    private func apply(_ value: EventSnapshot) {
        let previousInstance = snapshot?.instance
        if let previousInstance, previousInstance != value.instance {
            TerminalStore.shared.reset()
            metas = [:]
            requiredRevision = 0
            latestEventSequence = 0
        }
        guard previousInstance != value.instance || value.sequence >= max(snapshot?.sequence ?? 0, latestEventSequence) else { return }
        snapshot = value
        latestEventSequence = max(latestEventSequence, value.sequence)
        commandError = nil
        var next: [String: PaneMeta] = [:]
        for session in value.sessions.values {
            for (id, block) in session.blocks { next[id] = paneMeta(block, in: session, base: metas[id] ?? PaneMeta()) }
        }
        metas = next
        PaneFeed.keep(Set(next.map { PaneFeed.key($0.key, $0.value) }))
        if value.sessions[sessionID] == nil {
            sessionID = value.sessions["default"] != nil ? "default" : value.sessions.keys.sorted().first ?? "default"
        }
        project(value)
    }

    private func project(_ value: EventSnapshot) {
        let session = value.sessions[sessionID]
        tabs = session.map(tabs(in:)) ?? []
        selected = max(0, tabs.firstIndex(where: { $0.id == session?.activeWindow }) ?? 0)
        let allBlocks = value.sessions.values.flatMap { $0.blocks.values }
        TerminalStore.shared.sync(blocks: Set(allBlocks.map(\.blockID)), running: Set(allBlocks.filter(\.running).map(\.blockID)))
        if !tabs.isEmpty { creatingInitialTab = false }
        if tabs.isEmpty && !creatingInitialTab {
            creatingInitialTab = true
            if session != nil {
                let target = sessionID
                Task { if !(await createTab(in: target)) { creatingInitialTab = false } }
            }
        }
    }

    private func paneMeta(_ block: BlockSnapshot, in session: SessionSnapshot, base: PaneMeta = PaneMeta()) -> PaneMeta {
        var m = base
        m.title = block.title ?? m.title
        // An agent started in a pane never shows a shell prompt, so no OSC 7; its process's folder stands in.
        let pwd = block.pwd ?? block.foreground?.cwd
        m.cwd = displayPath(pwd)
        m.pwd = URL(string: pwd ?? "")?.isFileURL == true ? URL(string: pwd!)!.path : pwd
        m.ended = block.running ? nil : "exited"
        m.statuses = [:]
        m.subagents = [:]
        for (key, record) in block.statuses.records { m.setStatus(key, record) }
        m.shown = block.statuses.shown
        m.turn = block.statuses.turn ?? 0
        m.parent = block.parent
        m.started = block.started.map { Date(timeIntervalSince1970: $0 / 1000) }
        m.program = Program.detect(block.foreground?.name, executable: block.foreground?.executable,
                                   argv: block.foreground?.argv, remote: session.remote != nil,
                                   remoteShell: session.remote?.shellProgram ?? .ssh)
        // `resume` outlives the agent: once a plain shell is back in front, the pane no longer runs the thread.
        // A shell still running `-c` is the one `zurafa-orch spawn` started the agent with (zurafa-orch's agent_left).
        let fg = block.foreground
        let shellBack = ["zsh", "bash", "fish", "sh", "dash", "ksh"].contains(fg?.name ?? "") && !(fg?.argv ?? []).contains("-c")
        m.thread = block.running && !shellBack ? block.resume : nil
        return m
    }

    private func apply(_ event: EventEnvelope) {
        latestEventSequence = max(latestEventSequence, event.sequence)
        if event.eventName == "hosts_changed" { refreshHosts(); refresh() }
        switch event.eventName {
        case "session_view_changed":
            if event.sessionID == sessionID, let revision = event.payload.object?["revision"]?.int { requiredRevision = max(requiredRevision, UInt64(max(0, revision))) }
            refresh()
        case "session_created", "session_destroyed", "window_created", "window_closed", "active_window_changed": refresh()
        case "terminal.title_changed":
            if let title = event.payload.object?["title"]?.string { edit(event.blockID) { $0.title = title } }
        case "terminal.pwd_changed":
            if let pwd = event.payload.object?["pwd"]?.string {
                let cwd = displayPath(pwd), path = URL(string: pwd)?.isFileURL == true ? URL(string: pwd)!.path : pwd
                edit(event.blockID) { $0.cwd = cwd; $0.pwd = path }
            }
        case "terminal.process_changed":
            if event.blockID != nil {
                let remote = event.sessionID.flatMap { snapshot?.sessions[$0]?.remote }
                let name = event.payload.object?["foreground"]?.object?["name"]?.string
                let executable = event.payload.object?["foreground"]?.object?["executable"]?.string
                let argv = event.payload.object?["foreground"]?.object?["argv"]?.array?.compactMap(\.string)
                let program = Program.detect(name, executable: executable, argv: argv, remote: remote != nil, remoteShell: remote?.shellProgram ?? .ssh)
                let cwd = event.payload.object?["foreground"]?.object?["cwd"]?.string
                edit(event.blockID) {
                    $0.program = program
                    if $0.pwd == nil, let cwd { $0.cwd = self.displayPath(cwd); $0.pwd = cwd }
                }
            }
        case "terminal.child_exited":
            if let id = event.blockID { metas[id]?.ended = "exited"; TerminalStore.shared.exited(id, code: event.payload.object?["exit_code"]?.int) }
        case "terminal.program_status_changed":
            if let id = event.blockID, let key = event.payload.object?["id"]?.string,
               let value = event.payload.object?["record"],
               let data = try? JSONEncoder().encode(value),
               let record = try? JSONDecoder().decode(ProgramStatus.self, from: data) {
                let before = metas[id]?.status
                let shown = event.payload.object?["shown"]?.string
                let turn = event.payload.object?["turn"]?.int
                edit(id) { $0.setStatus(key, record); $0.shown = shown; if let turn { $0.turn = turn } }
                let after = metas[id]?.status
                if let after, after != before, after == "blocked" || after == "completed" { notify(id) }
                // The watcher confirmed the menu: now the phone's push can carry what answers it.
                else if metas[id]?.waitingForPermission == true, let r = metas[id]?.record, r.options != nil {
                    pushPrompt(id)
                    noteMenu(id)
                    // A toast drawn before the menu was confirmed takes its hash, for its own prompt only.
                    for i in toasts.indices where toasts[i].pane == id && toasts[i].prompt == r.prompt && toasts[i].hash == nil { toasts[i].hash = r.optionsHash }
                }
                // A pane that went back to work, or was answered in place, no longer needs its banner.
                else if after != "blocked", after != "completed" { dismissToast(id) }
                // An approval card goes once its prompt is replaced, or its menu has left the screen.
                if let card = toasts.first(where: { $0.pane == id && $0.permission }), let m = metas[id],
                   !m.waitingForPermission || m.record?.prompt != card.prompt || (card.hash != nil && m.record?.options == nil) {
                    dismissToast(id)
                }
            }
        case "terminal.program_status_removed":
            if let id = event.blockID, case .array(let keys)? = event.payload.object?["ids"] {
                for key in keys.compactMap(\.string) { metas[id]?.setStatus(key, nil) }
                metas[id]?.shown = event.payload.object?["shown"]?.string
                if let turn = event.payload.object?["turn"]?.int { metas[id]?.turn = turn }
            }
        case "terminal.clipboard_written":
            if let text = event.payload.object?["text"]?.string {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        case "terminal.preview_requested":
            if event.sessionID == sessionID, let id = event.blockID, let path = event.payload.object?["path"]?.string {
                _ = openPreview(path, from: id)
            }
        default: break // Future event names are intentionally ignored.
        }
    }

    /// Changes one pane's meta, publishing only when something differs: agents resend the same title and status constantly.
    private func edit(_ id: String?, _ change: (inout PaneMeta) -> Void) {
        guard let id, var meta = metas[id] else { return }
        change(&meta)
        if meta != metas[id] { metas[id] = meta }
    }

    private func refresh() {
        guard refreshTask == nil else { return }
        refreshTask = Task {
            defer { refreshTask = nil }
            do {
                repeat {
                    apply(try await daemon.snapshot())
                } while snapshot?.sessions[sessionID].map({ $0.revision < requiredRevision }) == true
            } catch { commandError = error.localizedDescription }
        }
    }

    private func perform(_ fields: [String: JSONValue]) {
        Task {
            do { _ = try await daemon.request(fields) }
            catch { commandError = error.localizedDescription }
        }
    }

    @discardableResult private func createTab(in target: String? = nil, cwd: String? = nil) async -> Bool {
        do {
            let id = target ?? sessionID
            var fields: [String: JSONValue] = ["type": .string("layout.tab"), "session": .string(id), "label": .string(snapshot?.sessions[id]?.remote == nil ? "Shell" : "Remote terminal"), "cols": .number(80), "rows": .number(24)]
            if let cwd { fields["cwd"] = .string(cwd) }
            _ = try await daemon.request(fields)
            refresh()
            return true
        } catch { commandError = error.localizedDescription; return false }
    }

    func newTab() { Task { await createTab() } }
    func split(_ axis: Axis) {
        guard !tab.focus.isEmpty else { return }
        perform(["type": .string("layout.split"), "session": .string(sessionID), "block": .string(tab.focus), "axis": .string(axis.rawValue), "cols": .number(80), "rows": .number(24)])
    }
    private func command(_ body: [String: JSONValue]) {
        perform(["type": .string("layout.command"), "command": .object(body)])
    }
    /// Closes a pane; a Zur's goes home instead, or asks before it stops in its own workspace.
    func close(_ id: String) {
        switch closing(id) {
        case .sendBack: sendZurBack(id)
        case .confirmStop: confirmStopZur = id
        default: command(["op": .string("close"), "session": .string(sessionID), "block": .string(id)])
        }
    }
    func swap(_ id: String, with other: String) {
        guard id != other else { return }
        command(["op": .string("swap"), "session": .string(sessionID), "block": .string(id), "with": .string(other)])
    }
    /// Moves the focused pane one place along the tab's pane order, wrapping around.
    func swapStep(_ step: Int) {
        let panes = tab.layout.panes
        guard let i = panes.firstIndex(of: tab.focus), panes.count > 1 else { return }
        swap(tab.focus, with: panes[(i + step + panes.count) % panes.count])
    }
    func closeFocused() {
        if peekFocused && peek != nil { return closePeek() }
        if !tab.focus.isEmpty { close(tab.focus) }
    }
    func openPreview(_ link: String, from pane: String) -> Bool {
        guard var file = FilePreview.load(link: link, currentDirectory: metas[pane]?.pwd) else { return false }
        file.pane = pane
        previews[snapshot?.sessions.first(where: { $0.value.blocks[pane] != nil })?.key ?? sessionID] = file
        return true
    }
    func closePreview() { previews[sessionID] = nil }
    /// Types `path` at the focused pane's prompt, relative to its directory when inside it.
    func insertPath(_ path: String) {
        let pwd = meta(tab.focus).pwd.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        let shown = pwd.map { path.hasPrefix($0) ? String(path.dropFirst($0.count)) : path } ?? path
        daemon.send(Msg(type: "input", terminal: tab.focus, data: Data((Self.shellQuotedPath(shown) + " ").utf8)))
    }
    func openPeek(_ pane: String) { peeks[sessionID] = pane }
    func closePeek() { peeks[sessionID] = nil; peekFocused = false }
    func float(_ id: String, frame: [Double]? = nil, in session: String? = nil) {
        var body: [String: JSONValue] = ["op": .string("float"), "session": .string(session ?? sessionID), "block": .string(id)]
        if let frame { body["frame"] = .array(frame.map(JSONValue.number)) }
        command(body)
    }
    func dock(_ id: String, beside target: String, axis: Axis = .horizontal) {
        command(["op": .string("dock"), "session": .string(sessionID), "block": .string(id), "target": .string(target), "axis": .string(axis.rawValue)])
    }
    /// The New Chat composer over the window.
    @Published var newChatOpen = false
    /// The Zurs panel beside the panes, the Zur it shows (its id), and the New Zur sheet.
    @Published var captainsOpen = false
    @Published var captainShown: String?
    @Published var newCaptainOpen = false
    /// The lead Zur (its id) whose Team dashboard stands in for the panes; nil shows the panes.
    @Published var dashboard: String?
    /// Agent panes show what the agent-chat setting says; these were switched (⌥⌘C) to the other view.
    @Published var switchedPanes: Set<String> = []
    func toggleChat(_ id: String) {
        withAnimation(.easeOut(duration: 0.15)) {
            if switchedPanes.remove(id) == nil { switchedPanes.insert(id) }
        }
    }
    func toggleChatFocused() { if metas[tab.focus]?.hasChat == true { toggleChat(tab.focus) } }
    /// Whether the pane shows its agent's chat rather than its terminal.
    func showsChat(_ id: String) -> Bool { meta(id).hasChat && style.agentChat != switchedPanes.contains(id) }
    /// What the chat of `pane` asks of Zurafa.
    /// `showTerminal`: what Show Terminal does when the chat is not in the pane itself (the Zurs panel).
    func chatHost(_ pane: String, showTerminal: (() -> Void)? = nil) -> ChatHost {
        // A remote workspace's agent reads files on its host: they're copied there.
        let home = snapshot?.sessions.values.first { $0.blocks[pane] != nil }
        let upload = home.flatMap { home in home.remote.map { r -> (URL) async throws -> String in
            { try await Self.upload($0, session: home.sessionID, host: r.label.isEmpty ? r.hostname : r.label) }
        } }
        return ChatHost(send: { self.sendChat(pane, $0) }, press: { self.press(pane, $0) }, answerPermission: { self.answerPermission(pane, key: $0 ? "yes" : "no", prompt: self.meta(pane).record?.prompt) },
                        showTerminal: showTerminal ?? { self.toggleChat(pane) }, open: { _ = self.openPreview($0, from: pane) }, change: { s in
            var args = ["set", pane]
            // The values come from what the agent reported, so only plain words go back as flags.
            for (flag, value) in [("--model", s.model), ("--effort", s.effort), ("--mode", s.mode)] {
                guard let value else { continue }
                guard value.range(of: #"^[\w.:/\[\]-]{1,80}$"#, options: .regularExpression) != nil else { return false }
                args += [flag, value]
            }
            return await runOrch(args) != nil
        }, joinZur: { name in
            let remote = self.snapshot?.sessions.values.first { $0.blocks[pane] != nil }?.remote?.id
            Task { await Captains.shared.adopt(pane: pane, thread: self.meta(pane).thread?.session, host: remote, into: name) }
        }, answerOption: { key, prompt in
            // The chat card's own prompt: typed only while the pane still shows its menu (P4).
            self.answerPermission(pane, key: key, prompt: prompt)
        }, upload: upload)
    }
    /// Copies a file to a remote workspace's host (`ui.paste_image` with its session) and gives the host's path to it.
    static func upload(_ url: URL, session: String, host: String) async throws -> String {
        let name = url.lastPathComponent
        // Checked before reading: base64 of more doesn't fit one daemon message.
        let file = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard file.isRegularFile == true else { throw DaemonError("\(name) is not a file") }
        guard (file.fileSize ?? 0) <= 11 << 20 else { throw DaemonError("\(name) is over 11 MB, too large to send to \(host)") }
        let data = try await Task.detached { try Data(contentsOf: url) }.value
        let reply = try await DaemonClient.shared.request(["type": .string("ui.paste_image"), "data": .string(data.base64EncodedString()), "name": .string(name), "session": .string(session)])
        guard let path = reply.path else { throw DaemonError("\(host) saved no copy of \(name)") }
        return path
    }
    /// Types `text` into the pane's agent the way `zurafa send` does: a paste (bracketed when the
    /// program asks, so a multi-line message arrives whole), then Enter on its own.
    func sendChat(_ pane: String, _ text: String) {
        let clean = text.replacingOccurrences(of: "\u{1b}", with: "")
        if TerminalStore.shared.existingView(pane) != nil {
            TerminalStore.shared.paste(clean, into: pane)
        } else {
            // Never shown in this app (the Chats window, or another workspace): no terminal knows the
            // program's paste mode, so bracket it as `zurafa send` does; every agent here takes that.
            daemon.send(Msg(type: "input", terminal: pane, data: Data("\u{1b}[200~\(clean)\u{1b}[201~".utf8)))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [daemon] in
            daemon.send(Msg(type: "input", terminal: pane, data: Data("\r".utf8)))
        }
    }

    func hide(_ id: String) { command(["op": .string("hide"), "session": .string(sessionID), "block": .string(id)]) }
    /// Floats the focused pane, or docks a floating one beside the tab's last docked pane.
    func toggleFloating() {
        guard !tab.focus.isEmpty else { return }
        if tab.isFloating(tab.focus) { dock(tab.focus, beside: tab.layout.panes.last ?? "") } else { float(tab.focus) }
    }
    func hideFocused() { if !tab.focus.isEmpty { hide(tab.focus) } }
    /// Running panes in no tab, most recently hidden last.
    func hidden(in session: SessionSnapshot?) -> [String] { session?.hidden ?? [] }
    /// Floats the most recently hidden pane over the tab in view.
    func showHidden() { if let pane = hidden(in: currentSession).last { float(pane) } }
    func toggleZoom() {
        guard !tab.focus.isEmpty else { return }
        zoom(tab.focus, in: sessionID, enabled: !tab.zoomed)
    }
    func zoom(_ pane: String, in session: String, enabled: Bool) {
        command(["op": .string("zoom"), "session": .string(session), "block": .string(pane), "enabled": .bool(enabled)])
    }
    func focus(_ id: String) {
        peekFocused = false
        let owner = snapshot?.sessions.first(where: { $0.value.blocks[id] != nil })?.key ?? sessionID
        // Show the switch now; the daemon's snapshot confirms or corrects it.
        if owner == sessionID, let i = tabs.firstIndex(where: { $0.panes.contains(id) }) { selected = i; tabs[i].focus = id }
        command(["op": .string("focus"), "session": .string(owner), "block": .string(id)])
    }
    /// Shows a pane in whichever workspace holds it; a hidden one comes back floating.
    func jump(to pane: String) {
        dismissToast(pane)
        dashboard = nil // the pane, not the Team dashboard over it
        guard let owner = snapshot?.sessions.first(where: { $0.value.blocks[pane] != nil })?.key else { return }
        if owner != sessionID { selectSession(owner) }
        if hidden(in: snapshot?.sessions[owner]).contains(pane) { float(pane, in: owner) } else { focus(pane) }
    }

    /// A newly spawned chat may arrive before its creation event updates the UI.
    func revealChat(_ pane: String) async {
        do {
            apply(try await daemon.snapshot())
            jump(to: pane)
        } catch { commandError = error.localizedDescription }
    }

    /// Panes waiting on you, or else finished ones, in workspace, tab and pane order.
    var panesNeedingYou: [String] {
        let all = orderedSessions.flatMap { tabs(in: $0).flatMap(\.panes) + hidden(in: $0) }
        let waiting = all.filter { meta($0).status == "blocked" }
        return waiting.isEmpty ? all.filter { meta($0).status == "completed" } : waiting
    }

    /// Each press goes to the next pane needing you, after the one in view.
    func jumpToAttention() {
        let panes = panesNeedingYou
        guard !panes.isEmpty else { return }
        jump(to: panes.firstIndex(of: tab.focus).map { panes[($0 + 1) % panes.count] } ?? panes[0])
    }

    /// Opens the Zurs panel, on Zur `id` when given (its name, `name@host` for a remote one).
    func openCaptain(_ id: String?) {
        if let id { captainShown = id }
        captainsOpen = true
    }

    /// Opens the Hermes panel, on `chat` when given.
    func openHermes(chat: String?) {
        if let chat { hermesChat = chat }
        hermesOpen = true
    }

    /// Takes Hermes' state, and tells you when a run ended in a chat you aren't looking at, as for panes.
    private func hermesChanged(_ m: Msg) {
        hermes = m
        guard let done = m.done, !(NSApp.isActive && hermesOpen && hermesChat == done.chat) else { return }
        let (pane, name) = ("hermes:\(done.chat)", m.name ?? "Hermes")
        let subtitle = done.failed ? "Failed · \(done.title)" : done.title
        PhonePush.send(pane: pane, thread: "hermes", title: name, subtitle: subtitle, body: PhonePush.pushBody(done.text), answerable: false)
        Attention.shared.notify(pane: pane, title: name, subtitle: subtitle, body: done.text)
    }

    /// Notifies you of a pane that came to need you or finished, unless it is in front of you.
    private func notify(_ pane: String) {
        guard let session = snapshot?.sessions.first(where: { $0.value.blocks[pane] != nil })?.value else { return }
        let m = meta(pane), note = note(pane, in: session)
        let (title, subtitle, body) = (note.title, note.subtitle, note.body)
        // The phone hears from the lead only (PhonePush.pushes), and nothing while its app is open (PhonePush.goesOut).
        if m.waitingForPermission, m.record?.prompt != nil {
            pushPrompt(pane)
        } else if let push = phoneNote(pane, in: session) {
            PhonePush.send(pane: pane, thread: push.thread, title: push.title, subtitle: push.subtitle, body: PhonePush.pushBody(body), answerable: false)
        }
        guard NSApp.isActive else {
            if m.waitingForPermission, let record = m.record, record.prompt != nil { return notePrompt(pane, record, note: note) }
            return Attention.shared.notify(pane: pane, title: title, subtitle: subtitle, body: body)
        }
        // In front of you already: nothing to tell.
        if session.sessionID == sessionID && tab.panes.contains(pane) { return }
        let toast = Toast(pane: pane, program: m.program, title: title, subtitle: subtitle, body: body,
                          blocked: m.status == "blocked", permission: m.waitingForPermission,
                          prompt: m.waitingForPermission ? m.record?.prompt : nil, hash: m.waitingForPermission ? m.record?.optionsHash : nil)
        toasts = Array(([toast] + toasts.filter { $0.pane != pane }).prefix(4))
        // Finished panes fade on their own; one waiting on you stays until it is answered or opened.
        if !toast.blocked {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(8))
                toasts.removeAll { $0.id == toast.id }
            }
        }
    }

    /// A pane notification's words (`Attention.paneNote`), from where the pane lives now.
    private func note(_ pane: String, in session: SessionSnapshot) -> Attention.PaneNote {
        Attention.paneNote(meta(pane), zur: zur(pane)?.name, tab: tabs(in: session).first { $0.panes.contains(pane) },
                           host: session.remote.map { $0.label.isEmpty ? $0.hostname : $0.label }, session: session.label)
    }

    /// The Zur `pane` works for: its own pane, or a crew pane in its zur-NAME workspace on this Mac.
    private func paneZur(_ pane: String, in session: SessionSnapshot) -> (zur: Captain, own: Bool)? {
        if let z = zur(pane) { return (z, true) }
        guard session.remote == nil else { return nil }
        return Captains.shared.list.first { $0.host == nil && Captains.home($0) == session.sessionID }.map { ($0, false) }
    }

    /// A pane's iPhone push as its lead sends it, grouped under the lead; nil when the pane doesn't push (PhonePush.pushes).
    private func phoneNote(_ pane: String, in session: SessionSnapshot) -> (thread: String, title: String, subtitle: String)? {
        let m = meta(pane), list = Captains.shared.list, z = paneZur(pane, in: session)
        guard PhonePush.pushes(m, zur: z?.zur, own: z?.own ?? false, in: list) else { return nil }
        let note = note(pane, in: session), lead = Captains.pushLead(of: z?.zur, in: list)
        let title = m.waitingForPermission ? PhonePush.promptTitle(lead: lead?.name, agent: z?.zur.name ?? note.name) : PhonePush.titled(note.title)
        let subtitle = PhonePush.subtitle(host: session.remote.map { $0.label.isEmpty ? $0.hostname : $0.label }, session: session.label,
                                          tab: tabs(in: session).first { $0.panes.contains(pane) }?.name, zur: z?.zur.name)
        return (lead.map { "zur:\($0.id)" } ?? session.sessionID, title, subtitle)
    }

    /// Mac notifications of permission prompts posted before their menu was confirmed, by pane: the prompt and its words.
    private var notedPrompts: [String: (prompt: String, note: Attention.PaneNote)] = [:]

    /// A permission prompt's Mac notification: what it wants and the command, with Yes / No / Show (and
    /// "Yes, always allow this" where it is safe) once the menu is confirmed; before, it only opens.
    private func notePrompt(_ pane: String, _ record: ProgramStatus, note: Attention.PaneNote) {
        guard let prompt = record.prompt else { return }
        let program = meta(pane).program
        let hash = record.optionsHash
        notedPrompts[pane] = hash == nil ? (prompt, note) : nil
        Attention.shared.notify(pane: pane, title: "\(note.name) · \(record.title ?? "needs your permission")", subtitle: note.subtitle,
                                body: Attention.text(record), prompt: prompt, hash: hash,
                                always: record.options.flatMap { PhonePush.alwaysOption($0, program: program) })
    }

    /// The menu of a prompt notified without one is now confirmed: the notification gets its buttons.
    private func noteMenu(_ pane: String) {
        guard let noted = notedPrompts[pane], let record = meta(pane).record, record.prompt == noted.prompt, !NSApp.isActive else { return }
        notePrompt(pane, record, note: noted.note)
    }

    func dismissToast(_ pane: String) {
        toasts.removeAll { $0.pane == pane }
        if approvalFocus == pane { leaveApproval() }
    }

    /// The pane's record while it still shows the card's prompt: what the card draws.
    func cardRecord(_ toast: Toast) -> ProgramStatus? {
        metas[toast.pane]?.record.flatMap { $0.prompt == toast.prompt ? $0 : nil }
    }

    /// ⌘⇧Y, "Answer Next Approval": the keyboard goes to the oldest waiting card, then on to the next.
    func answerNextApproval() {
        let cards = toasts.filter(\.permission).map(\.pane).reversed() as [String] // newest first in `toasts`
        guard !cards.isEmpty else { return NSSound.beep() }
        approvalFocus = approvalFocus.flatMap { cards.firstIndex(of: $0) }.map { cards[($0 + 1) % cards.count] } ?? cards.first
    }

    /// The keyboard back to the focused pane after a card.
    func leaveApproval() {
        approvalFocus = nil
        if !tab.focus.isEmpty { focus(tab.focus) }
    }

    /// The prompt each pane last pushed to the phone: a prompt is pushed once.
    private var pushedPrompts: [String: String] = [:]

    /// Tells the phone of a permission prompt: what it asks, secrets masked, and the prompt and menu
    /// hash its buttons answer. It waits for the watcher to confirm the menu; without one after 1.5 s
    /// (a remote tab it can't read, an older agent) the push only opens the pane.
    private func pushPrompt(_ pane: String, waited: Bool = false) {
        let m = meta(pane)
        guard m.waitingForPermission, let record = m.record, let prompt = record.prompt, pushedPrompts[pane] != prompt,
              let session = snapshot?.sessions.first(where: { $0.value.blocks[pane] != nil })?.value else { return }
        let approval = record.options.flatMap { labels in record.optionsHash.map {
            PhonePush.Approval(prompt: prompt, hash: $0, always: PhonePush.alwaysOption(labels, program: m.program)) } }
        if approval == nil, !waited {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                pushPrompt(pane, waited: true)
            }
            return
        }
        // Every prompt pushes, sent as the lead; `pane` stays the asking one, so its buttons answer it.
        guard let push = phoneNote(pane, in: session) else { return }
        pushedPrompts[pane] = prompt
        PhonePush.send(pane: pane, thread: push.thread, title: push.title, subtitle: push.subtitle, body: PhonePush.approvalBody(record),
                       answerable: approval != nil, permission: true, approval: approval)
    }

    /// Each pane's status on the Live Activity and since when, for its elapsed time.
    private var activitySince: [String: (state: String, at: Double)] = [:]

    /// Agents for the phone's Live Activity (agents report their status through hooks or OSC 7501): the lead Zurs, with their
    /// team's working panes as a count, and any pane that needs you, shown under its lead. Done rows leave after 10 minutes.
    private func publishActivity() {
        guard let snapshot else { return }
        let list = Captains.shared.list, now = Date().timeIntervalSince1970
        var agents: [PhonePush.Agent] = []
        var live = Set<String>(), crew: [String: Int] = [:], leadRow: [String: String] = [:] // crew working by lead id; lead id by row
        for session in snapshot.sessions.values {
            for tab in tabs(in: session) {
                for pane in tab.panes {
                    let m = meta(pane)
                    guard m.ended == nil, let state = m.record?.state, state != "idle" else { continue }
                    live.insert(pane)
                    if activitySince[pane]?.state != state { activitySince[pane] = (state, now) }
                    let z = paneZur(pane, in: session), lead = Captains.pushLead(of: z?.zur, in: list)
                    let speaks = PhonePush.speaks(zur: z?.zur, own: z?.own ?? false, in: list)
                    guard speaks || state == "blocked" else {
                        if state == "working", let lead { crew[lead.id, default: 0] += 1 }
                        continue
                    }
                    if state == "done", now - (activitySince[pane]?.at ?? now) > 600 { continue }
                    // A prompt answers with its prompt and menu.
                    let asking = m.waitingForPermission ? m.record : nil
                    let activity = PhonePush.activityText(state: state, text: m.statusMessage ?? m.title, record: m.record)
                    var task = [session.label, z.map { "zur: \($0.zur.name)" }].contains(tab.label) ? nil : String(tab.label.prefix(120))
                    // Someone else's prompt shows under its lead: "giratina · reshiram needs approval".
                    let under = lead.flatMap { $0.id == z?.zur.id ? nil : $0 }
                    if under != nil { task = String("\(z?.zur.name ?? m.program.title) \(asking != nil ? "needs approval" : "needs you")".prefix(120)) }
                    let face = under ?? z?.zur
                    if speaks, let z { leadRow[pane] = z.zur.id }
                    agents.append(PhonePush.Agent(
                        pane: pane, name: m.program.title, glyph: m.program.badge.glyph, symbol: m.program.icon, color: m.program.badge.color,
                        place: [face?.name, task].compactMap { $0 }.joined(separator: " · "), status: state == "done" ? "completed" : state,
                        message: activity, permission: asking?.optionsHash != nil,
                        prompt: asking?.optionsHash == nil ? nil : asking?.prompt, hash: asking?.optionsHash,
                        zur: face.map { String($0.name.prefix(60)) }, avatar: face?.pixel.avatar, tint: face?.pixel.color, task: task,
                        activity: activity, question: state == "blocked" ? activity : nil, since: activitySince[pane]?.at))
                }
            }
        }
        activitySince = activitySince.filter { live.contains($0.key) }
        // "giratina · 2 crew working": its team's work rides in the lead row's task.
        for i in agents.indices {
            guard let n = leadRow[agents[i].pane].flatMap({ crew[$0] }) else { continue }
            agents[i].task = [agents[i].task, "\(n) crew working"].compactMap { $0 }.joined(separator: " · ")
            agents[i].place = [agents[i].zur, agents[i].task].compactMap { $0 }.joined(separator: " · ")
        }
        let rank = ["blocked": 0, "working": 1]
        agents.sort { (rank[$0.status] ?? 2, $0.place, $0.pane) < (rank[$1.status] ?? 2, $1.place, $1.pane) }
        PhonePush.activity(.init(agents: Array(agents.prefix(6)), working: agents.filter { $0.status == "working" }.count,
                                 blocked: agents.filter { $0.status == "blocked" }.count))
    }

    /// Answers a permission prompt from its notification, if the pane is still asking.
    /// Presses `keys` in a pane one after another, a moment apart, so a full-screen prompt keeps up.
    func press(_ pane: String, _ keys: [String]) {
        Task {
            for key in keys {
                daemon.send(Msg(type: "input", terminal: pane, data: Data(key.utf8)))
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// From an approval card: `key` is an option's number or "no", for the card's own prompt.
    func answerPermission(_ toast: Toast, key: String) {
        if approvalFocus == toast.pane { leaveApproval() }
        answerPermission(toast.pane, key: key, prompt: toast.prompt, hash: toast.hash)
    }

    /// Answers permission prompt `prompt` (the one the toast, notification or chat showed) with `key`
    /// (an option's number, "yes" or "no"). The daemon types only if the pane still shows that
    /// prompt's menu; otherwise, or with a daemon too old to check, this opens the pane. It never
    /// types blind.
    func answerPermission(_ pane: String, key: String, prompt: String?, hash: String? = nil) {
        dismissToast(pane)
        guard let (prompt, hash) = ProgramStatus.answering(metas[pane]?.record, prompt: prompt, hash: hash) else { return jump(to: pane) }
        Task {
            // Once more after a moment: the watcher may be confirming the menu again after a redraw.
            for attempt in 0..<2 {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(300)) }
                let reply = try? await daemon.request(["type": .string("permission.answer"), "terminal": .string(pane),
                                                       "prompt": .string(prompt), "options_hash": .string(hash), "key": .string(key)])
                if reply?.type == "ok" { return }
            }
            jump(to: pane)
        }
    }

    func selectTab(_ i: Int) { if tabs.indices.contains(i) { focus(tabs[i].focus) } }
    func resize(_ path: [Int], _ ratio: Double) {
        guard !tab.id.isEmpty else { return }
        tabs[selected].layout = tabs[selected].layout.setting(ratio: min(0.95, max(0.05, ratio)), at: path)
        command(["op": .string("resize"), "session": .string(sessionID), "window": .string(tab.id), "path": .array(path.map { .number(Double($0)) }), "ratio": .number(min(0.95, max(0.05, ratio)))])
    }
    /// Cycles the tab's panes, then the agent pane beside them when one is open.
    func focusStep(_ step: Int) {
        let panes = tab.panes + (peek.map { [$0] } ?? [])
        let current = peekFocused && peek != nil ? peek : tab.focus
        guard let i = panes.firstIndex(where: { $0 == current }) else { return }
        let next = panes[(i + step + panes.count) % panes.count]
        if next == peek { peekFocused = true } else { focus(next) }
    }

    func workspaceStep(_ step: Int) {
        let ids = orderedSessions.map(\.sessionID)
        guard let i = ids.firstIndex(of: sessionID) else { return }
        selectSession(ids[(i + step + ids.count) % ids.count])
    }

    func selectSession(_ id: String) {
        guard let snapshot, snapshot.sessions[id] != nil else { return }
        sessionID = id
        requiredRevision = 0
        creatingInitialTab = false
        project(snapshot)
        sessionPickerOpen = false
    }

    func refreshSessions() { refresh(); refreshHosts() }

    func setAppearance(_ mode: AppearanceMode) {
        appearance = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "appearance")
        syncTerminalAppearance()
    }

    func toggleAppearance() {
        let systemDark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        setAppearance(appearance.toggled(systemDark: systemDark))
    }

    func setTabStripLayout(_ layout: TabStripLayout) {
        tabStripLayout = layout
        UserDefaults.standard.set(layout.rawValue, forKey: "tabStripLayout")
    }

    func toggleTabStripLayout() {
        setTabStripLayout(tabStripLayout == .horizontal ? .vertical : .horizontal)
    }

    func syncTerminalAppearance() {
        let systemDark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        TerminalStore.shared.setDark(appearance == .dark || (appearance == .system && systemDark))
        refreshTheme()
    }

    /// Publishing the background re-renders the views that read `Theme`.
    private func refreshTheme() {
        let colors = TerminalStore.shared.currentColors
        Theme.imported = colors.background == nil && colors.foreground == nil ? nil : colors
        withAnimation(.easeOut(duration: 0.15)) {
            workspaceBackground = colors.background.map { Color(nsColor: TerminalStore.ns($0)) }
        }
        publishAppearance()
    }

    /// Tells the daemon this look, so the iOS app draws the same.
    private func publishAppearance() {
        let store = TerminalStore.shared
        let look = MacAppearance(mode: appearance.rawValue,
                                 light: store.resolvedColors(dark: false, accent: Theme.customAccent),
                                 dark: store.resolvedColors(dark: true, accent: Theme.customAccent),
                                 animation: style.animationColor,
                                 theme: themeName, themes: themes().map(\.name))
        Task { _ = try? await daemon.request(Msg(type: "ui.appearance", appearance: look)) }
    }

    func themes() -> [ThemeListing] { GhosttyConfigLoader().themes() }

    func previewTheme(_ name: String) {
        previewedTheme = name
        applyTerminalConfig()
    }

    func endThemePreview() {
        guard previewedTheme != nil else { return }
        previewedTheme = nil
        applyTerminalConfig()
    }

    func setTheme(_ name: String) { writeConfig("theme", name) }

    func toggleSidebarPosition() { writeConfig("sidebar-position", style.sidebarOnRight ? "left" : "right") }
    func toggleZurWorkspaces() { writeConfig("zur-workspaces", style.showZurWorkspaces ? "hide" : "show") }

    /// Writes `key = value` into config.zurafa, creating it from the template if needed.
    func writeConfig(_ key: String, _ value: String) {
        let loader = ZurafaConfigLoader()
        let url = loader.fileURL
        do {
            let content = FileManager.default.fileExists(atPath: url.path)
                ? try String(contentsOf: url, encoding: .utf8) : ZurafaConfigLoader.template
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try ZurafaConfigLoader.setting(key, to: value, in: content).write(to: url, atomically: true, encoding: .utf8)
        } catch { commandError = error.localizedDescription; return }
        previewedTheme = nil
        loadZurafaConfig()
    }

    private func applyTerminalConfig() {
        var terminal = config.terminal
        do {
            if let theme = previewedTheme ?? config.theme {
                let colors = try GhosttyConfigLoader().themeColors(theme)
                var themed = GhosttyTerminalSettings()
                themed.light = colors.light
                themed.dark = colors.dark
                terminal = themed.applying(terminal)
                if !colors.unresolved.isEmpty { showNotice("Theme not found: \(colors.unresolved.joined(separator: ", "))") }
            }
        } catch { commandError = error.localizedDescription }
        TerminalStore.shared.applyZurafaConfig(terminal.count > 0 ? terminal : nil)
        refreshTheme()
    }

    private func loadZurafaConfig() {
        let loader = ZurafaConfigLoader()
        configModified = Self.modified(loader.fileURL)
        do {
            // A missing file resets to defaults, so deleting a setting undoes it.
            config = try loader.load() ?? ZurafaConfig()
            themeName = config.theme
            applyTerminalConfig()
            style = config.style
            Theme.customAccent = config.style.accent
            UserDefaults.standard.set(config.style.animationColor.map(Int.init) ?? -1, forKey: Iris.key)
            // Only re-render when the image or filter changes; every settings slider step reloads the config.
            let filter = config.backgroundImageFilter ?? .none
            if config.backgroundImage != backgroundPath || filter != backgroundFilter {
                if let path = config.backgroundImage, let image = NSImage(contentsOfFile: path) {
                    backgroundPlain = image
                    backgroundSource = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
                }
                backgroundPath = config.backgroundImage
                backgroundFilter = filter
                renderBackground()
            }
            if let enabled = config.backgroundImageEnabled { backgroundImageEnabled = enabled }
            refreshTheme()
        } catch { commandError = error.localizedDescription }
    }

    private static func modified(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    private func reloadConfigIfChanged() {
        guard Self.modified(ZurafaConfigLoader().fileURL) != configModified else { return }
        commandError = nil
        loadZurafaConfig()
    }

    /// ⌘, opens the config in the user's text editor, writing the commented template first.
    func openConfig() {
        let url = ZurafaConfigLoader().fileURL
        do {
            if !FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try ZurafaConfigLoader.template.write(to: url, atomically: true, encoding: .utf8)
            }
        } catch { commandError = error.localizedDescription; return }
        // .zurafa has no registered app, so hand it to the default plain-text editor.
        guard let editor = NSWorkspace.shared.urlForApplication(toOpen: .plainText) else { NSWorkspace.shared.open(url); return }
        NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
    }

    func importGhosttySettings() {
        Task {
            do {
                let imported = try await Task.detached(priority: .userInitiated) {
                    try GhosttyConfigLoader().load()
                }.value
                guard imported.settings.count > 0 else {
                    showNotice("Ghostty config has no supported terminal settings")
                    return
                }
                TerminalStore.shared.applyGhostty(imported.settings)
                refreshTheme()
                let suffix = imported.unresolvedThemes.isEmpty ? "" : " · Theme not found: \(imported.unresolvedThemes.joined(separator: ", "))"
                showNotice("Imported \(imported.settings.count) Ghostty terminal settings\(suffix)")
            } catch { commandError = error.localizedDescription }
        }
    }

    func clearGhosttySettings() {
        TerminalStore.shared.clearGhostty()
        refreshTheme()
        showNotice("Using Zurafa terminal defaults")
    }

    func chooseBackgroundImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Set Background"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            backgroundPlain = try BackgroundImageStore.saveDithered(from: url)
            backgroundSource = (BackgroundImageStore.loadSource() ?? backgroundPlain)?
                .cgImage(forProposedRect: nil, context: nil, hints: nil)
            renderBackground()
            backgroundImageEnabled = true
            UserDefaults.standard.set(true, forKey: "backgroundImageEnabled")
            showNotice("Dithered background image set")
        } catch { commandError = error.localizedDescription }
    }

    /// Dithers off the main thread; a newer filter choice cancels the older render.
    private func renderBackground() {
        backgroundRender?.cancel()
        let filter = backgroundFilter
        guard filter != .none, let source = backgroundSource else { backgroundImage = backgroundPlain; return }
        backgroundRender = Task {
            let filtered = await Task.detached(priority: .userInitiated) {
                filter.isTexture ? BackgroundImageStore.textured(source, effect: filter)
                    : BackgroundImageStore.dithered(source, filter: filter)
            }.value
            guard !Task.isCancelled else { return }
            backgroundImage = filtered.map { NSImage(cgImage: $0, size: .zero) } ?? backgroundPlain
        }
    }

    func toggleBackgroundImage() {
        guard backgroundImage != nil else { chooseBackgroundImage(); return }
        backgroundImageEnabled.toggle()
        UserDefaults.standard.set(backgroundImageEnabled, forKey: "backgroundImageEnabled")
    }

    private func showNotice(_ text: String) {
        notice = text
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            if notice == text { notice = nil }
        }
    }

    func refreshHosts() {
        Task {
            do { hosts = try await daemon.request(["type": .string("hosts.list")]).hosts ?? [] }
            catch { commandError = error.localizedDescription }
        }
    }

    func refreshFoundHosts() {
        Task {
            // An older daemon rejects the request; offering no machines is the right fallback.
            let found = (try? await daemon.request(["type": .string("hosts.tailnet")]).hosts) ?? []
            tailnetHosts = found.filter { machine in !hosts.contains { $0.hostname == machine.hostname } }
        }
        Task {
            let found = (try? await daemon.request(["type": .string("hosts.vms")]).hosts) ?? []
            vmHosts = found.filter { machine in !hosts.contains { $0.hostname == machine.hostname } }
        }
    }

    func createSession(label: String, remote: RemoteHost? = nil) {
        Task {
            do {
                let id = UUID().uuidString.lowercased()
                var body: [String: JSONValue] = ["op": .string("create_session"), "session": .string(id), "label": .string(label)]
                if let remote { body["remote"] = remote.wire }
                _ = try await daemon.request(["type": .string("layout.command"), "command": .object(body)])
                apply(try await daemon.snapshot())
                selectSession(id)
            } catch { commandError = error.localizedDescription }
        }
    }

    func addRemoteHost(label: String, hostname: String, user: String?, port: Int) {
        let host = RemoteHost(id: UUID().uuidString.lowercased(), label: label, hostname: hostname,
                              user: user.flatMap { $0.isEmpty ? nil : $0 }, port: port)
        Task {
            do {
                _ = try await daemon.request(["type": .string("hosts.add"), "host": host.wire])
                refreshHosts()
                createSession(label: label, remote: host)
            } catch { commandError = error.localizedDescription }
        }
    }

    func beginEditingHost(_ host: RemoteHost) {
        editingHost = hosts.first(where: { $0.id == host.id }) ?? host
        sessionPickerOpen = false
        editor = .editHost
    }

    func updateRemoteHost(_ host: RemoteHost) async throws {
        _ = try await daemon.request(["type": .string("hosts.update"), "host": host.wire])
        hosts = try await daemon.request(["type": .string("hosts.list")]).hosts ?? []
        apply(try await daemon.snapshot())
    }

    func removeRemoteHost(_ host: RemoteHost) {
        Task {
            do {
                _ = try await daemon.request(["type": .string("hosts.remove"), "host_id": .string(host.id)])
                refreshHosts()
            } catch { commandError = error.localizedDescription }
        }
    }

    /// Installs (or removes) the Zurafa service on the host over SSH, so its tabs skip SSH.
    func setDirectConnection(_ host: RemoteHost, enabled: Bool) {
        notice = enabled ? "Setting up direct connection to \(host.label)…" : "Turning off direct connection to \(host.label)…"
        Task {
            do {
                let reply = try await daemon.request(["type": .string("hosts.service"), "host_id": .string(host.id), "enable": .bool(enabled)])
                showNotice("\(host.label): \(reply.message ?? "done")")
            } catch {
                notice = nil
                commandError = error.localizedDescription
            }
        }
    }

    func openHost(_ host: RemoteHost) {
        if let existing = sessions.first(where: { $0.remote?.id == host.id }) {
            selectSession(existing.sessionID)
        } else {
            createSession(label: host.label, remote: host)
        }
    }

    func renameSession(_ label: String) {
        command(["op": .string("label"), "session": .string(sessionID), "label": .string(label)])
    }

    func renameTab(_ label: String) {
        guard !tab.id.isEmpty else { return }
        command(["op": .string("label"), "session": .string(sessionID), "window": .string(tab.id), "label": .string(label)])
    }

    func closeTab(_ target: Tab? = nil) {
        // Floating panes first, so none is docked in place of a closed one.
        var ids = (target ?? tab).floating.map(\.blockID) + (target ?? tab).layout.panes
        // A Zur's pane goes home, or asks before it stops, as when it closes alone.
        let zurs = ids.filter { closing($0) != .close }
        zurs.forEach(close)
        ids.removeAll(where: zurs.contains)
        let target = sessionID
        Task {
            do {
                for id in ids {
                    _ = try await daemon.request(["type": .string("layout.command"), "command": .object(["op": .string("close"), "session": .string(target), "block": .string(id)])])
                }
                refresh()
            } catch { commandError = error.localizedDescription }
        }
    }

    func closeSession(_ id: String? = nil) {
        let target = id ?? sessionID
        Task {
            do {
                try await sendZursHome(from: target)
                _ = try await daemon.request(["type": .string("layout.command"), "command": .object(["op": .string("destroy_session"), "session": .string(target)])])
                apply(try await daemon.snapshot())
                if sessions.isEmpty { createSession(label: "Workspace") }
            } catch { commandError = error.localizedDescription }
        }
    }

    /// Changes directory in the focused shell, or opens a tab there when the pane runs something else.
    func openDirectory(_ path: String) {
        let target = sessionID
        let pane = tab.focus
        var cwd = path
        // A remote path is checked on its host: the remote daemon falls back to $HOME if it is missing.
        if currentSession?.remote == nil {
            cwd = (path as NSString).expandingTildeInPath
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory), isDirectory.boolValue else {
                commandError = "Choose an existing local directory"
                return
            }
        }
        guard metas[pane]?.program == .shell else { Task { await createTab(in: target, cwd: cwd) }; return }
        // Ctrl-E Ctrl-U clears whatever was half-typed at the prompt first.
        daemon.send(Msg(type: "input", terminal: pane, data: Data("\u{5}\u{15}cd \(Self.shellQuotedPath(currentSession?.remote == nil ? (cwd as NSString).abbreviatingWithTildeInPath : path))\r".utf8)))
    }

    /// POSIX single-quotes `path` (also valid in fish), leaving a leading `~` or `~/` for the shell to expand.
    /// shortcut: fish still reads `\\` inside single quotes, so a path with backslashes may cd wrong; rare enough for now.
    nonisolated static func shellQuotedPath(_ path: String) -> String {
        let home = path.hasPrefix("~/") ? "~/" : path == "~" ? "~" : ""
        let rest = path.dropFirst(home.count)
        // Plain paths go in bare so the prompt reads like something the user typed.
        let plain = rest.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "/._-+@%,:=".unicodeScalars.contains($0) }
        return rest.isEmpty || plain ? home + rest : home + "'" + rest.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}

struct Command: Identifiable {
    let title: String
    let key: KeyEquivalent
    var mods: EventModifiers = .command
    let run: @MainActor (Workspace) -> Void
    var id: String { title }
    var shortcut: String {
        (mods.contains(.control) ? "⌃" : "")
            + (mods.contains(.option) ? "⌥" : "")
            + (mods.contains(.shift) ? "⇧" : "")
            + (mods.contains(.command) ? "⌘" : "")
            + (key == .return ? "↩" : String(key.character).uppercased())
    }
    static let all: [Command] = [
        Command(title: "Toggle Light/Dark", key: "a", mods: [.command, .shift]) { $0.toggleAppearance() },
        Command(title: "Answer Next Approval", key: "y", mods: [.command, .shift]) { $0.answerNextApproval() },
        Command(title: "New Session", key: "n", mods: [.command, .shift]) { $0.editor = .newSession },
        Command(title: "Rename Session", key: "e", mods: [.command, .shift]) { $0.editor = .renameSession },
        Command(title: "Delete Workspace", key: "w", mods: [.command, .option, .shift]) { $0.confirmCloseSession = true },
        Command(title: "New Tab", key: "t") { $0.newTab() },
        Command(title: "Close Tab", key: "w", mods: [.command, .option]) { $0.closeTab() },
        Command(title: "Toggle Tab Layout", key: "t", mods: [.command, .option]) { $0.toggleTabStripLayout() },
        Command(title: "Toggle Sidebar", key: "b") { $0.sidebarHidden.toggle() },
        Command(title: "Toggle File Tree", key: "b", mods: [.command, .option]) { $0.fileTreeOpen.toggle() },
        Command(title: "Go to Directory", key: "g", mods: [.command, .shift]) { $0.editor = .goDirectory },
        Command(title: "Refresh Sessions", key: "r") { $0.refreshSessions() },
        Command(title: "Split Right", key: "d") { $0.split(.horizontal) },
        Command(title: "Split Down", key: "d", mods: [.command, .shift]) { $0.split(.vertical) },
        Command(title: "Close Pane", key: "w") { $0.closeFocused() },
        Command(title: "Toggle Zoom", key: .return, mods: [.command, .shift]) { $0.toggleZoom() },
        Command(title: "Float or Dock Pane", key: "f", mods: [.command, .option]) { $0.toggleFloating() },
        Command(title: "Chat or Terminal", key: "c", mods: [.command, .option]) { $0.toggleChatFocused() },
        Command(title: "New Chat", key: "o", mods: [.command, .shift]) { $0.newChatOpen = true },
        Command(title: "Hermes Chat", key: "h", mods: [.command, .shift]) { $0.hermesOpen.toggle() },
        Command(title: "Zurs", key: "u", mods: [.command, .shift]) { $0.captainsOpen.toggle() },
        Command(title: "New Zur", key: "u", mods: [.command, .shift, .option]) { $0.newCaptainOpen = true },
        Command(title: "Team Dashboard", key: "s", mods: [.command, .shift]) { $0.toggleDashboard() },
        Command(title: "Open Zur in Pane", key: "i", mods: [.command, .shift]) { $0.toggleZurPane() },
        Command(title: "Hide Pane", key: "h", mods: [.command, .control]) { $0.hideFocused() },
        Command(title: "Show Hidden Pane", key: "h", mods: [.command, .control, .shift]) { $0.showHidden() },
        Command(title: "Next Pane", key: "]") { $0.focusStep(1) },
        Command(title: "Previous Pane", key: "[") { $0.focusStep(-1) },
        Command(title: "Move Pane Forward", key: "]", mods: [.command, .option]) { $0.swapStep(1) },
        Command(title: "Move Pane Back", key: "[", mods: [.command, .option]) { $0.swapStep(-1) },
        // Shift turns ] into } before menus match, so a "]" + Shift item never fires.
        Command(title: "Next Workspace", key: "}", mods: [.command, .shift]) { $0.workspaceStep(1) },
        Command(title: "Previous Workspace", key: "{", mods: [.command, .shift]) { $0.workspaceStep(-1) },
        Command(title: "Command Palette", key: "p", mods: [.command, .shift]) { $0.sessionPickerOpen = false; $0.paletteOpen = true },
        Command(title: "Change Session", key: "k") { $0.paletteOpen = false; $0.sessionPickerOpen = true },
        Command(title: "Jump to Pane Needing You", key: "j") { $0.jumpToAttention() },
    ] + (1...9).map { n in
        Command(title: "Select Tab \(n)", key: KeyEquivalent(Character("\(n)"))) { ws in
            if ws.sessionPickerOpen {
                if ws.orderedSessions.indices.contains(n - 1) { ws.selectSession(ws.orderedSessions[n - 1].sessionID) }
            } else {
                ws.selectTab(n - 1)
            }
        }
    }
}

/// A Zur's pane opened here and sent home: the daemon's `move` between this Mac's workspaces.
extension Workspace {
    /// Open in Pane (⤢, ⇧⌘I, the palette, a Dashboard double-click), for any Zur, a lead too: its own pane moves
    /// into this workspace, beside the focused pane (`split`) or into a new tab. A remote Zur, or one asked for
    /// from another Zur's workspace, is shown where it is.
    func openZur(_ c: Captain, split: Axis? = .horizontal) {
        guard let pane = Captains.shared.localPane(c, in: self), let from = owner(of: pane) else { return }
        let action = Captains.opening(remote: c.host != nil || currentSession?.remote != nil, home: Captains.home(c), current: sessionID, here: from == sessionID)
        switch action {
        case .focus: jump(to: pane)
        case .move:
            var body: [String: JSONValue] = ["op": .string("move"), "session": .string(from), "block": .string(pane), "to": .string(sessionID)]
            // Beside the focused pane when it's docked, else the tab's last docked one; a tab with none gets a new tab.
            let target = tab.layout.panes.contains(tab.focus) ? tab.focus : tab.layout.panes.last
            if let split, let target {
                body["target"] = .string(target)
                body["axis"] = .string(split.rawValue)
            } else {
                body["label"] = .string("zur: \(c.name)")
            }
            dashboard = nil
            Task {
                do {
                    try await layoutCommand(body)
                    apply(try await daemon.snapshot())
                    focus(pane)
                } catch { commandError = error.localizedDescription }
            }
        default: jump(to: pane)
        }
    }

    /// The workspace that holds `pane` now.
    func owner(of pane: String) -> String? { snapshot?.sessions.first { $0.value.blocks[pane] != nil }?.key }

    /// The Zur whose pane this is, here or on the remote host of the workspace that holds it.
    func zur(_ pane: String) -> Captain? {
        Captains.zur(pane: pane, thread: meta(pane).thread?.session, sessions: snapshot?.sessions.values ?? [:].values, in: Captains.shared.list)
    }

    /// The Zur on this Mac whose own pane this is; nil for any other pane, a remote Zur's tab here included.
    func localZur(_ pane: String) -> Captain? {
        guard let s = owner(of: pane).flatMap({ snapshot?.sessions[$0] }), s.remote == nil else { return nil }
        return Captains.shared.zur(pane: pane, thread: meta(pane).thread?.session, host: nil)
    }

    /// What closing `pane` does: see `Captains.closing`.
    func closing(_ pane: String) -> ZurPaneAction {
        let c = localZur(pane)
        return Captains.closing(isZur: c != nil, inOwnWorkspace: c.map { owner(of: pane) == Captains.home($0) } ?? false, remote: false)
    }

    /// ⤺ Send Back: the Zur's pane goes home to its own workspace, made again if it was deleted.
    func sendZurBack(_ pane: String) {
        guard let c = localZur(pane) else { return }
        Task {
            do {
                try await moveHome(pane, of: c)
                apply(try await daemon.snapshot())
            } catch { commandError = error.localizedDescription }
        }
    }

    private func moveHome(_ pane: String, of c: Captain) async throws {
        let home = Captains.home(c)
        guard let from = owner(of: pane), from != home else { return }
        if snapshot?.sessions[home] == nil {
            try await layoutCommand(["op": .string("create_session"), "session": .string(home), "label": .string("zur: \(c.name)")])
        }
        try await layoutCommand(["op": .string("move"), "session": .string(from), "block": .string(pane), "to": .string(home), "label": .string("zur: \(c.name)")])
    }

    private func layoutCommand(_ body: [String: JSONValue]) async throws {
        _ = try await daemon.request(["type": .string("layout.command"), "command": .object(body)])
    }

    /// ⤡ Back to Panel: sends the Zur home and shows its chat in the Zurs panel again.
    func backToPanel(_ pane: String) {
        guard let c = localZur(pane) else { return }
        sendZurBack(pane)
        captainShown = c.id
        captainsOpen = true
    }

    /// ⇧⌘I: a focused Zur pane opened here goes back to the panel; else the panel's Zur opens split right.
    func toggleZurPane() {
        if closing(tab.focus) == .sendBack { backToPanel(tab.focus) } else if let c = shownZur { openZur(c) }
    }

    /// Before Delete Workspace: every Zur opened in it from elsewhere goes home first, so only what lives there ends.
    func sendZursHome(from session: String) async throws {
        for pane in snapshot?.sessions[session]?.blocks.keys.sorted() ?? [] {
            if let c = localZur(pane), Captains.home(c) != session { try await moveHome(pane, of: c) }
        }
    }

    /// Stop, after its confirmation: ends the Zur's agent by closing its pane.
    func stopZur(_ pane: String) {
        Task {
            do { try await layoutCommand(["op": .string("close"), "session": .string(owner(of: pane) ?? sessionID), "block": .string(pane)]) }
            catch { commandError = error.localizedDescription }
        }
    }
}

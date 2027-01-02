import AgentChat
import SwiftUI

extension BlockSnapshot {
    /// An agent runs here that reports its status or its session: the pane opens as a chat, as on the Mac.
    var hasChat: Bool { running && (resume != nil || statuses.records.keys.contains { !$0.hasPrefix("agent/") }) }

    /// claude, codex or pi, as zurafa-orch names them; "" for any other agent.
    func agent(remote: RemoteHost?) -> String {
        if let agent = resume?.agent { return agent }
        switch program(remote: remote) { case .claude: return "claude"; case .codex: return "codex"; case .pi: return "pi"; default: return "" }
    }
}

/// zurafa-orch on the Mac, through the daemon (`ui.orch`).
@MainActor enum MacOrch {
    static func run(_ args: [String]) async throws -> String {
        try await MacClient.shared.request(["type": .string("ui.orch"), "args": .array(args.map { .string($0) })]).out ?? ""
    }
}

/// The models each agent offers, as the Mac lists them; loaded once per agent.
@MainActor final class PhoneModels: ObservableObject {
    static let shared = PhoneModels()
    @Published private(set) var lists: [String: [AgentModel]] = [:]
    private var loading: Set<String> = []

    func models(_ agent: String) -> [AgentModel] {
        if lists[agent] == nil, !agent.isEmpty, !loading.contains(agent) {
            loading.insert(agent)
            Task {
                let out = (try? await MacOrch.run(["models", agent])) ?? ""
                lists[agent] = (try? JSONDecoder().decode([AgentModel].self, from: Data(out.utf8))) ?? []
                loading.remove(agent)
            }
        }
        return lists[agent] ?? []
    }

    func name(_ agent: String, _ id: String) -> String {
        models(agent).first { $0.id == id }?.name ?? id.split(separator: "/").last.map(String.init) ?? id
    }

    func efforts(_ agent: String, model: String?) -> [String] {
        if let m = models(agent).first(where: { $0.id == model }), !m.efforts.isEmpty { return m.efforts }
        return models(agent).first?.efforts ?? []
    }
}

/// A pane's chat lines, read from the Mac's daemon, which follows the pane with zurafa-orch.
@MainActor final class PhoneChatFeed: ObservableObject {
    @Published var log = ChatLog()
    /// The lines read: the chat's last ones first, older pages as "Earlier messages" asks.
    private var pages = ChatPages()
    private var reading = false
    /// Bumped by each `run`, so a cancelled run still awaiting its read ends instead of reading beside the new one.
    private var runs = 0

    /// One feed per pane and agent session, kept while the chat is hidden, as on the Mac: reopening it shows
    /// its lines at once and reads only what came since.
    private static var feeds: [String: PhoneChatFeed] = [:]
    /// Keys by when they were last shown, the newest last.
    private static var recent: [String] = []
    static func of(pane: String, session: String?) -> PhoneChatFeed {
        let key = "\(pane) \(session ?? "")"
        recent.removeAll { $0 == key }
        recent.append(key)
        if let feed = feeds[key] { return feed }
        // The pane's earlier agent session is done with; past 12 chats, the one shown longest ago goes.
        for old in feeds.keys where old.hasPrefix(pane + " ") { forget(old) }
        if recent.count > 12 { forget(recent[0]) }
        let feed = PhoneChatFeed()
        feeds[key] = feed
        return feed
    }
    /// Forgets the feeds of panes gone from the Mac.
    static func keep(panes: Set<String>) {
        for key in feeds.keys where !panes.contains(String(key.prefix { $0 != " " })) { forget(key) }
    }
    private static func forget(_ key: String) {
        feeds[key] = nil
        recent.removeAll { $0 == key }
    }

    /// Reads the pane's chat until the calling view's task is cancelled. `fast`: the agent is on it and the app in front,
    /// so it reads every 300 ms, back to each second once 2 minutes passed without new lines.
    func run(_ pane: String, fast: Bool = false) async {
        runs += 1
        let mine = runs
        var wait = 150 // ms; while the chat is still empty, read again soon, backing off to the 1 s poll
        var lastNew = Date()
        while !Task.isCancelled, runs == mine {
            let request = pages.query.merging(["type": .string("ui.chat.read"), "block": .string(pane)]) { $1 }
            if let reply = try? await MacClient.shared.request(request), let lines = reply.lines, !Task.isCancelled, runs == mine {
                // The first read, or a restarted daemon counting from 0 again: start over instead of doubling it.
                let over = pages.take(lines, first: reply.first, next: reply.next)
                if !lines.isEmpty { lastNew = Date() }
                if !lines.isEmpty || over {
                    var log = over ? ChatLog() : self.log
                    log.add((over ? pages.lines : lines).map { Data($0.utf8) })
                    // New lines fade in once the chat has loaded; its history lands at once, and a read that only changed
                    // lines already shown (a result, the last step in place) moves nothing.
                    if over || self.log.items.isEmpty || UIAccessibility.isReduceMotionEnabled || log.items.last?.id == self.log.items.last?.id { self.log = log }
                    else { withAnimation(ChatMotion.ease(ChatMotion.step)) { self.log = log } }
                }
            }
            // shortcut: polls while the chat shows; have the daemon push lines as events if this lags.
            let empty = self.log.items.isEmpty
            try? await Task.sleep(for: .milliseconds(empty ? wait : fast && Date().timeIntervalSince(lastNew) < 120 ? 300 : 1000))
            if empty { wait = min(wait * 2, 1000) }
        }
    }

    /// Older lines are left to read.
    var hasEarlier: Bool { pages.hasEarlier }

    /// Reads the page of lines before those shown, and lays the chat out again with them.
    func earlier(_ pane: String) async {
        guard pages.hasEarlier, !reading else { return }
        reading = true
        defer { reading = false }
        let request: [String: JSONValue] = ["type": .string("ui.chat.read"), "block": .string(pane), "before": .number(Double(pages.first))]
        guard let reply = try? await MacClient.shared.request(request), let lines = reply.lines else { return }
        objectWillChange.send() // `hasEarlier` may change with no new lines
        guard pages.prepend(lines, first: reply.first), !lines.isEmpty else { return }
        var log = ChatLog()
        log.add(pages.lines.map { Data($0.utf8) })
        self.log = log
    }
}

/// An agent pane as a chat, as on the Mac: the user's messages on the right, the work folded into
/// "Claude worked for 1m 56s", the answer as text, and Monocode's composer at the bottom.
struct PhoneChat: View {
    let pane: String
    let block: BlockSnapshot?
    let remote: RemoteHost?
    /// Reported to the screen, which ends the pane bar above the composer.
    @Binding var composerHeight: CGFloat
    /// In a terminal screen, whose pane bar the composer reaches into; false on a Zur's screen.
    var besideBar = true
    @ObservedObject private var feed: PhoneChatFeed
    @ObservedObject private var models = PhoneModels.shared
    @ObservedObject private var zurs = PhoneCaptains.shared
    /// Kept per pane, so it waits through leaving, flipping and relaunching; SessionsView drops gone panes'.
    @AppStorage private var draft: String
    @State private var changed = AgentSettings()
    @State private var problem: String?
    /// Questions answered here, hidden until the agent's transcript shows the answer.
    @State private var answered: Set<String> = []
    @FocusState private var composing: Bool
    /// How many of the newest turns are laid out.
    @State private var shown = 30
    @State private var previewing: PreviewRequest?
    /// When the agent last stopped: its turn stays live until the answer is read, or `ChatLog.hold` passed.
    @State private var endedAt: Date?
    /// When the last turn stopped being live, so its work folds after the answer came in.
    @State private var answeredAt: Date?
    /// Counts sends, so the chat goes to its end with each.
    @State private var sends = 0
    /// The composer's middle, from the top of the area below the chat: the backdrop starts there.
    @State private var composerMiddle: CGFloat = 0
    /// The answer the next message replies to: its quote shows above the composer and goes ahead of the message.
    @State private var replyTo: ChatItem?
    /// Whether the reader follows the chat (at its bottom, the app in front), for answers being uncovered.
    @StateObject private var following = ChatFollowing()
    @Environment(\.scenePhase) private var phase

    init(pane: String, block: BlockSnapshot?, remote: RemoteHost?, composerHeight: Binding<CGFloat>, besideBar: Bool = true) {
        self.pane = pane
        self.block = block
        self.remote = remote
        self.besideBar = besideBar
        _composerHeight = composerHeight
        _draft = AppStorage(wrappedValue: "", PhoneChat.draftKey + pane)
        feed = PhoneChatFeed.of(pane: pane, session: block?.resume?.session)
    }
    static let draftKey = "draft."

    private var program: Program { block?.program(remote: remote) ?? .shell }
    private var agent: String { block?.agent(remote: remote) ?? "" }
    /// The Zur this pane is, if it is one.
    private var zur: Captain? { zurs.zur(pane: pane, thread: block?.resume?.session, host: remote?.id) }
    private var name: String {
        if let zur { return zur.name }
        return switch agent { case "claude": "Claude"; case "codex": "Codex"; case "pi": "Pi"
        default: block?.statuses.shownRecord?.app.map { $0.capitalized } ?? "The agent" }
    }

    var body: some View {
        let record = block?.statuses.shownRecord
        let live = record?.state == "working" || record?.state == "blocked"
        let held = feed.log.liveForChat(state: live, endedAt: endedAt)
        let turns = feed.log.turns(live: held)
        // Read every 300 ms while the agent is on it and the app in front; a change of this reads at once.
        let fast = held && phase == .active
        ScrollViewReader { proxy in
            ScrollView {
                // Not lazy: lazy rows guess their heights and settle while the chat grows, so it jumped as it streamed.
                // The newest turns only, as on the Mac, so a long chat stays cheap.
                VStack(alignment: .leading, spacing: 18) {
                    if turns.count > shown || feed.hasEarlier {
                        Button("Earlier messages") {
                            if turns.count > shown { shown += 30; return }
                            let had = turns.count
                            Task { await feed.earlier(pane); shown = max(shown, had) + 30 }
                        }.font(.subheadline).frame(maxWidth: .infinity)
                    }
                    ForEach(Array(turns.enumerated()).suffix(shown), id: \.element.id) { i, turn in
                        PhoneTurn(turn: turn, name: name, program: program, live: held && i == turns.count - 1, record: record,
                                  dir: block?.foreground?.cwd ?? block?.folder, pane: pane, answered: i == turns.count - 1 ? answeredAt : nil)
                    }
                    if live && turns.isEmpty {
                        Label("\(name) working…", systemImage: "circle.dotted").foregroundStyle(.secondary).font(.subheadline)
                    } else if turns.isEmpty, feed.log.statusOnly {
                        ContentUnavailableView("No Messages to Show", systemImage: "bubble.left.and.bubble.right", description: Text(ChatLog.statusOnlyNote))
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .environment(\.chatJump) { snippet in
                // The quoted answer, found by its first line.
                if let t = turns.last(where: { $0.answer.map { ReplyQuote.snippet($0.text) == snippet } ?? false }) {
                    withAnimation { proxy.scrollTo(t.id, anchor: .top) }
                }
            }
            .modifier(StaysAtBottom(proxy: proxy, count: feed.log.items.count, result: feed.log.items.last?.result, sends: sends, following: following))
            // Another pane in the same place starts fresh: pinned, at its last message.
            .id(pane)
            // The composer grew (a line, the keyboard, a question card): the last message stays above it.
            .onChange(of: composerHeight) { proxy.scrollTo("end", anchor: .bottom) }
        }
        .environment(\.zurPhoto, zur.flatMap { zurs.photos[$0.id] })
        .environment(\.chatFollowing, following)
        .environment(\.chatReply) { replyTo = $0; composing = true }
        .onChange(of: phase) { if phase != .active { following.on = false } }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                if live, let asked = feed.log.items.last(where: { !$0.questions.isEmpty && $0.result == nil }), !answered.contains(asked.id) {
                    PhoneQuestionCard(questions: asked.questions) { answers in
                        answered.insert(asked.id)
                        press(AgentQuestion.keys(for: asked.questions, answers: answers))
                    } skip: {
                        answered.insert(asked.id)
                        press(["\u{1b}"])
                    }
                    .id(asked.id)
                } else if record?.state == "blocked" {
                    Label(record?.msg ?? "Waiting for you — answer in the terminal", systemImage: "hand.raised.fill")
                        .font(.footnote).padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                PreviewChip(pane: pane) { previewing = $0 }
                // Above the composer's top left, not squeezed between it and the keyboard.
                HStack(spacing: 12) {
                    // Not for "/" (a Zur's own folder) or a home folder: those say nothing.
                    if let cwd = block?.foreground?.cwd, cwd != "/", cwd.wholeMatch(of: /\/(?:Users|home)\/[^\/]+\/?|\/root\/?/) == nil {
                        Label(URL(fileURLWithPath: cwd).lastPathComponent, systemImage: "folder")
                    }
                    if let problem { Text(problem).foregroundStyle(.red).lineLimit(1) }
                    Spacer(minLength: 0)
                    if live { ProgressView().controlSize(.small) }
                }
                .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 10)
                composer
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(ComposerBackdrop.space)).midY } action: { composerMiddle = $0 }
            }
            .padding(.horizontal, 12).padding(.bottom, 8)
            // Full width: into the pane bar's column, which ends above the composer.
            .padding(TerminalScreen.barEdge, besideBar ? -TerminalScreen.barWidth : 0)
            .coordinateSpace(.named(ComposerBackdrop.space))
            .composerBackdrop(from: composerMiddle)
            // All of it, the question card and folder row too: the last message stays above them.
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
        }
        .sheet(item: $previewing) { preview in
            PreviewSheet(pane: pane, request: preview) { draft = $0; composing = true }
        }
        // Ends with the view or when the pane's agent session changes, which swaps the feed; starts again, reading at once,
        // when the agent starts or stops.
        .task(id: "\(ObjectIdentifier(feed)) \(fast)") { await feed.run(pane, fast: fast) }
        .onChange(of: live) { was, now in endedAt = was && !now ? Date() : nil }
        .onChange(of: held) { was, now in answeredAt = was && !now ? Date() : nil }
        // Ends the hold of a turn that stopped without an answer (Esc, an error, a last tool call) even if nothing else redraws.
        .task(id: endedAt) {
            guard endedAt != nil else { return }
            try? await Task.sleep(for: .seconds(ChatLog.hold))
            if !Task.isCancelled { endedAt = nil }
        }
        // Knows the Zurs before their screen was opened, for this chat's name and picture.
        .task { if zurs.list.isEmpty { await zurs.refresh() } }
    }

    private var settings: AgentSettings {
        var s = feed.log.settings
        s.merge(changed)
        return s
    }

    private var composer: some View {
        PhoneComposer(draft: $draft, focus: $composing, agent: agent, dir: block?.foreground?.cwd ?? block?.folder, zurs: taggable,
                      keys: { MacClient.shared.send(Msg(type: "input", terminal: pane, data: Data([$0]))) },
                      quick: { action in
                          // One that runs is sent as a message; one that doesn't is left in the composer to finish.
                          if action.enter { send(action.text) } else { draft = action.text; composing = true }
                      },
                      pane: pane,
                      fullAccess: settings.mode == "bypassPermissions",
                      caption: AgentMenuItems.caption(agent: agent, settings: settings),
                      quote: replyTo.map { a in PhoneQuoteChip(title: "\(name) \(ReplyQuote.time(a.at))", snippet: ReplyQuote.snippet(a.text), color: threadColor) { replyTo = nil } },
                      send: { send(draft) }) {
            AgentMenuItems(agent: agent, program: program, settings: settings, change: agent == "claude" ? apply : nil)
        }
    }

    /// The thread's color, as the turns draw it.
    private var threadColor: Color { threadTint(pixel: zur?.pixel, program: program) }

    /// The Zurs this chat may tag ("@NAME"): those on its machine. A Zur's own chat leads, so it tags none.
    private var taggable: [ChatZur] { zur == nil ? zurs.list.filter { $0.host?.id == remote?.id }.map(\.chatZur) : [] }

    private func send(_ message: String) {
        var text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // "@NAME" of a Zur puts this chat in its crew; the rest goes to the agent.
        if let dir = block?.foreground?.cwd ?? block?.folder,
           let tag = Completion.zurTag(text, zurs: taggable.map(\.name), files: CompletionCatalog.shared.files(in: dir)) {
            join(tag.zur)
            text = tag.text
            if message == draft { draft = "" }
            guard !text.isEmpty else { return }
        }
        // A reply goes with the answer's quote ahead of it; a quick action replies to nothing.
        if message == draft, let a = replyTo { text = ReplyQuote.message(text, replyingTo: a.text, at: a.at); replyTo = nil }
        // A paste, bracketed as `zurafa send` does, so a multi-line message arrives whole; then Enter.
        MacClient.shared.send(Msg(type: "input", terminal: pane, data: Data("\u{1b}[200~\(text.replacingOccurrences(of: "\u{1b}", with: ""))\u{1b}[201~".utf8)))
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            MacClient.shared.send(Msg(type: "input", terminal: pane, data: Data("\r".utf8)))
        }
        feed.log.sent(text)
        sends += 1
        if message == draft { draft = "" } // a quick action leaves what is being typed alone
    }

    /// Puts this chat in Zur `name`'s crew: on the Mac by its pane, on a remote host by its chat, as
    /// pane ids there are the host's own.
    private func join(_ name: String) {
        Task {
            guard let remote else { await zurs.run(["adopt", name, pane]); return }
            guard let host = zurs.hosts.first(where: { $0.id == remote.id }), let thread = block?.resume?.session else {
                problem = "This chat can't join a Zur there: its session isn't known yet"
                return
            }
            await zurs.run(["adopt", name, thread], on: host)
        }
    }

    /// Keys for the agent's prompt, spaced as the Mac's Workspace.press spaces them so each step lands.
    private func press(_ keys: [String]) {
        Task {
            for key in keys {
                MacClient.shared.send(Msg(type: "input", terminal: pane, data: Data(key.utf8)))
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// Only a running Claude Code changes these; zurafa-orch types its commands on the Mac.
    private func apply(_ s: AgentSettings) {
        let before = changed
        changed.merge(s)
        problem = nil
        var args = ["set", pane]
        for (flag, value) in [("--model", s.model), ("--effort", s.effort), ("--mode", s.mode)] {
            if let value { args += [flag, value] }
        }
        Task {
            do { _ = try await MacOrch.run(args) } catch {
                changed = before
                problem = "Could not change that"
            }
        }
    }
}

extension View {
    /// From `top` (the composer's middle, in `ComposerBackdrop.space`) down to the screen's bottom: the chat's own colour,
    /// so messages scrolled under the composer's lower half and under it don't show through. Above, the chat runs on under
    /// the glass, with no band: the folder row and the composer's top half sit over it.
    func composerBackdrop(from top: CGFloat) -> some View { modifier(ComposerBackdrop(top: top)) }
}

struct ComposerBackdrop: ViewModifier {
    static let space = "composerArea"
    /// The soft edge above the fill, inside the composer's glass.
    static let ramp: CGFloat = 10
    let top: CGFloat
    func body(content: Content) -> some View {
        // What the chat itself draws: the Mac theme's background read as a band over the black chat.
        let fill = Color(uiColor: .systemBackground)
        content.background(alignment: .top) {
            VStack(spacing: 0) {
                LinearGradient(colors: [fill.opacity(0), fill], startPoint: .top, endPoint: .bottom).frame(height: Self.ramp)
                fill
            }
            .padding(.top, top - Self.ramp)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }
}

/// Opens at the newest message and keeps it in view as the chat grows and as the keyboard comes up.
/// iOS 18 keeps the bottom anchored itself while the reader is there (pinned): no jump per new line, nor when an
/// answer's work folds above it. A reader scrolled up to read is anchored at the top instead, so nothing moves under them.
struct StaysAtBottom: ViewModifier {
    let proxy: ScrollViewProxy
    let count: Int
    let result: String?
    /// Counts the user's sends: each goes to the end and pins the chat there.
    let sends: Int
    /// Told whether the reader is at the bottom, for answers being uncovered.
    var following: ChatFollowing? = nil
    @State private var pinned = true
    /// A send waits for its message to come in through the feed, then goes to the end once more.
    @State private var sent = false

    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.defaultScrollAnchor(.bottom).defaultScrollAnchor(pinned ? .bottom : .top, for: .sizeChanges)
                // Only the reader scrolling moves the pin: a geometry change fires for the chat growing too, and a message
                // taller than 40 pt unpinned the chat as it came in, so it grew down out of view.
                .onScrollPhaseChange { _, phase, context in
                    let g = context.geometry, bottom = g.visibleRect.maxY >= g.contentSize.height - 40
                    if phase == .interacting || phase == .decelerating { pinned = bottom } else if phase == .idle, bottom { pinned = true }
                }
                .onChange(of: sends) { pinned = true; sent = true; proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: pinned) { following?.on = pinned }
                .onChange(of: count) { if sent { sent = false; proxy.scrollTo("end", anchor: .bottom) } }
        } else {
            content.defaultScrollAnchor(.bottom)
                .onChange(of: count) { proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: result) { proxy.scrollTo("end", anchor: .bottom) }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in proxy.scrollTo("end", anchor: .bottom) }
        }
    }
}

/// One capsule: + (attach, the agent's settings, the terminal's commands), the text, and one round button that
/// dictates or sends. Dictating, the capsule itself changes: with the keyboard down it grows into a card of pixels
/// (a tap anywhere puts the words in the field, a swipe down throws them away); with it up only the text field
/// turns into a strip of pixels, the round button turns blue, and the keyboard stays for typing on.
struct PhoneComposer<Menus: View>: View {
    @Environment(\.chatLanguage) private var lang
    @Binding var draft: String
    var focus: FocusState<Bool>.Binding
    var placeholder = "Ask, build, / for commands, @ for references…"
    /// The agent and Mac folder whose commands, skills and files the composer suggests.
    var agent = ""
    var dir: String?
    /// The Zurs it may tag: listed first under "@"; the sender takes the tag out.
    var zurs: [ChatZur] = []
    /// The pane's keys: non-nil puts the command palette and quick actions in +.
    var keys: ((UInt8) -> Void)?
    var quick: ((QuickAction) -> Void)?
    /// The pane its picks are for: a remote workspace's are copied on to its host.
    var pane: String? = nil
    /// Full access: + carries a warning mark, not a colour alone.
    var fullAccess = false
    /// "Model · Effort · Access" under the capsule while the keyboard is down; a tap opens the same menu as +.
    var caption: String? = nil
    /// The answer the message replies to, above the capsule.
    var quote: PhoneQuoteChip? = nil
    let send: () -> Void
    /// The caller's picks, which it sends itself (Hermes, as images); nil folds them into the draft as @-mentions.
    var images: Binding<[Attached]>? = nil
    /// The caller's items in +, after Attach (AgentMenuItems).
    @ViewBuilder let menus: () -> Menus
    @ObservedObject private var catalog = CompletionCatalog.shared
    @StateObject private var dictation = Dictation()
    @State private var photos = false
    @State private var files = false
    /// Picks going with the next message, as thumbnails above the text, as on the Mac.
    @State private var own: [Attached] = []
    private var attached: [Attached] {
        get { images?.wrappedValue ?? own }
        nonmutating set { if let images { images.wrappedValue = newValue } else { own = newValue } }
    }
    @State private var sent = 0
    @State private var height: CGFloat = 52
    @AppStorage(QuickActions.key) private var quickRaw = ""
    @ScaledMetric(relativeTo: .body) private var scaled: CGFloat = 36
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var still
    /// The round buttons grow with the text, up to a point.
    private var size: CGFloat { min(scaled, 50) }

    private var suggestions: [Suggestion] {
        guard let word = Completion.token(draft), let dir else { return [] }
        let files = word.first == "@" ? catalog.files(in: dir) : []
        let commands = word.first == "@" || agent.isEmpty ? [] : catalog.commands(agent, in: dir)
        return Completion.suggestions(draft, commands: commands, files: files, zurs: word.first == "@" ? zurs.map(\.name) : [])
    }

    /// The Zur the draft tags, which perches on the composer.
    private var tagged: ChatZur? {
        guard !zurs.isEmpty, let tag = Completion.zurTag(draft, zurs: zurs.map(\.name), files: dir.map { catalog.files(in: $0) } ?? []) else { return nil }
        return zurs.first { $0.name == tag.zur }
    }

    var body: some View {
        let ready = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attached.isEmpty
        let button = ComposerButton.of(listening: dictation.listening, ready: ready, canDictate: dictation.available)
        let shown = suggestions
        // The text field stays, hidden, while it dictates: removing it would take the keyboard down.
        let mode: DictationMode? = dictation.listening ? .of(keyboardShown: focus.wrappedValue) : nil
        VStack(alignment: .leading, spacing: 6) {
            if let quote { quote.transition(.opacity) }
            if !attached.isEmpty { AttachedStrip(attached: images ?? $own) }
            HStack(alignment: .bottom, spacing: 8) {
                Menu { items } label: { round("plus", fill: 0.08) { warning }.foregroundStyle(Color.primary) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(fullAccess ? lang.pick("More, full access on", "Mehr, voller Zugriff an") : lang.pick("More", "Mehr"))
                    .opacity(mode == nil ? 1 : mode == .compact ? 0.3 : 0)
                    .disabled(mode != nil)
                TextField(placeholder, text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .frame(minHeight: size)
                    .focused(focus)
                    .opacity(mode == nil ? 1 : 0)
                    .overlay {
                        if mode == .compact {
                            listening(PixelField(meter: dictation.meter))
                                .transition(.opacity)
                        }
                    }
                Button { act(button) } label: {
                    round(Self.icon(button), fill: button == .send ? 0.22 : 0.08) { EmptyView() }
                        .foregroundStyle(button == .sendDisabled ? Color.secondary : button == .done ? Color.white : Color.primary)
                        .background(.tint.opacity(button == .done ? 1 : 0), in: Circle())
                        .symbolEffect(.bounce.up, value: sent)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .disabled(button == .sendDisabled)
                .accessibilityLabel(button == .done ? lang.pick("Done", "Fertig") : button == .mic ? lang.pick("Dictate", "Diktieren") : lang.pick("Send", "Senden"))
                .opacity(mode == .full ? 0 : 1)
            }
            .padding(8)
            .frame(minHeight: mode == .full ? 112 : 52)
            .overlay {
                if mode == .full {
                    listening(VStack(spacing: 6) {
                        PixelField(meter: dictation.meter).frame(height: 71) // 24 rows
                        Text(dictation.downloading.map { lang.pick("Tap to finish · speech model \(Int($0 * 100)) %", "Tippen zum Beenden · Sprachmodell \(Int($0 * 100)) %") } ?? lang.pick("Tap to finish", "Tippen zum Beenden"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 8))
                    .transition(.opacity.animation(still ? nil : .easeOut(duration: 0.3).delay(0.15)))
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            // Round ends while it's one line; a rounded rectangle once it grows.
            .glass(in: RoundedRectangle(cornerRadius: min(height / 2, 26), style: .continuous), interactive: false)
            // Lifted off the chat that runs on under it by a soft shadow, no border.
            .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.12), radius: 6, y: 2)
            .overlay(alignment: .topLeading) {
                ZurPerch(zur: tagged, size: 24).padding(.leading, size + 24).alignmentGuide(.top) { $0[.bottom] - 1 }
            }
            .animation(still ? .easeInOut(duration: 0.2) : .spring(duration: 0.45, bounce: 0.2), value: mode)
            if ComposerCaption.shown, let caption, !focus.wrappedValue, mode != .full {
                Menu { items } label: {
                    Text(caption).font(.caption2).foregroundStyle(Color.secondary).lineLimit(2)
                        .padding(.horizontal, 18).frame(minHeight: 22)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings: " + caption.replacingOccurrences(of: " · ", with: ", "))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.snappy(duration: 0.16), value: attached)
        .animation(.snappy(duration: 0.2), value: button)
        // A key typed while it dictates ends it: the words go in first, the key after them. So does leaving the app.
        .onChange(of: draft) { _, now in if dictation.listening { dictation.stop(typed: now) } }
        // Back from Settings, a permission may have changed.
        .onChange(of: phase) { _, now in if now == .background { dictation.stop() } else if now == .active { dictation.refresh() } }
        // The picks are already on the Mac: kept as the @-mentions they are sent as, so the saved draft holds them.
        .onDisappear {
            dictation.stop()
            if images == nil, !attached.isEmpty { draft = (attached.map { "@" + $0.path } + [draft]).joined(separator: "\n"); attached = [] }
        }
        .attachments(photos: $photos, files: $files, pane: pane) { attached += $0 }
        // Above the composer in the layout, so the keyboard lifts it too; the composer stays at the bottom.
        .safeAreaInset(edge: .top, spacing: 6) {
            if !shown.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(shown) { s in
                            Button { draft = Completion.accept(s, in: draft) } label: {
                                // One line a row: the name, then its description as room allows.
                                HStack(spacing: 8) {
                                    Image(systemName: s.icon).font(.footnote).foregroundStyle(.secondary).frame(width: 16)
                                    Text(s.title).font(.subheadline.weight(.medium)).lineLimit(1).layoutPriority(1)
                                    if !s.detail.isEmpty { Text(s.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 12).frame(height: 34)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .scrollIndicators(.never)
                .frame(height: min(CGFloat(shown.count) * 34 + 8, 152))
                .glass(in: RoundedRectangle(cornerRadius: 14, style: .continuous), interactive: false)
                .transition(.opacity.combined(with: .offset(y: 8)))
            }
        }
        .animation(.snappy(duration: 0.18), value: shown.isEmpty)
        .zIndex(1)
        #if DEBUG
        // Screenshots: `-sampleDictate YES` taps the mic once it shows.
        .task {
            guard UserDefaults.standard.bool(forKey: "sampleDictate") else { return }
            try? await Task.sleep(for: .seconds(2))
            act(.mic)
        }
        #endif
        // Loaded while the chat opens, so the first "/" or "@" lists at once.
        .task(id: "\(agent) \(dir ?? "")") {
            guard let dir else { return }
            if !agent.isEmpty { _ = catalog.commands(agent, in: dir) }
            _ = catalog.files(in: dir)
        }
    }
}

extension PhoneComposer {
    /// What + holds: Attach, the caller's agent settings, then the terminal's command palette and quick actions.
    @ViewBuilder var items: some View {
        Section(lang.pick("Attach", "Anhängen")) {
            Button(lang.pick("Photo Library", "Fotomediathek"), systemImage: "photo.on.rectangle") { photos = true }
            Button(lang.pick("Files", "Dateien"), systemImage: "folder") { files = true }
        }
        DictationLanguageItems(language: dictation.language, offDevice: dictation.offDevice) { dictation.use($0) }
        menus()
        if keys != nil {
            Section("Terminal") {
                // The pane screen around the chat shows the palette.
                Button("Command Palette", systemImage: "command") { NotificationCenter.default.post(name: .openCommandPalette, object: nil) }
                Menu("Quick Actions", systemImage: "bolt") {
                    let actions = QuickActions.decode(quickRaw)
                    if actions.isEmpty { Text("Add quick actions in Settings") }
                    ForEach(actions) { action in Button(action.title) { quick?(action) } }
                }
            }
        }
    }

    /// Full access on: a black "!" in a yellow triangle on +, a shape as well as a colour.
    @ViewBuilder var warning: some View {
        if fullAccess {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: size * 0.3, weight: .bold))
                .symbolRenderingMode(.palette).foregroundStyle(.black, .yellow)
                .offset(x: 3, y: -3)
        }
    }

    /// A round button inside the capsule, with a 44 pt target.
    func round(_ symbol: String, fill: Double, @ViewBuilder badge: () -> some View) -> some View {
        Image(systemName: symbol).font(.system(size: size * 0.44, weight: .semibold))
            .frame(width: size, height: size)
            .background(Color.primary.opacity(fill), in: Circle())
            .overlay(alignment: .topTrailing, content: badge)
            .contentShape(Rectangle().inset(by: -4))
    }

    /// The listening card or strip: one button, "Done", whose tap puts the words in the field; a swipe down cancels.
    func listening(_ field: some View) -> some View {
        field
            .contentShape(Rectangle())
            .onTapGesture { dictation.stop() }
            .gesture(DragGesture(minimumDistance: 16).onEnded { if $0.translation.height > 30 { dictation.stop(commit: false) } })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(lang.pick("Done", "Fertig"))
            .accessibilityValue(lang.pick("Listening", "Hört zu"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { dictation.stop() }
            .accessibilityAction(named: lang.pick("Cancel", "Abbrechen")) { dictation.stop(commit: false) }
    }

    static func icon(_ button: ComposerButton) -> String {
        switch button {
        case .mic, .done: "mic"
        case .send, .sendDisabled: "arrow.up"
        }
    }

    func act(_ button: ComposerButton) {
        switch button {
        case .done: dictation.stop()
        case .send: submit()
        case .sendDisabled: break
        case .mic: Task { await dictation.start(after: draft) { draft = $0 } }
        }
    }

    /// Sends the picks as @-mentions ahead of the text, as the Mac does. Dictation ends first, its words going too.
    func submit() {
        dictation.stop()
        sent += 1
        if images == nil, !attached.isEmpty {
            // Shown in the sent bubble at once, from the phone's own copy.
            for pick in attached { if let image = pick.image { PhoneShots.remember(pick.path, image) } }
            draft = (attached.map { "@" + $0.path } + [draft]).joined(separator: "\n")
            attached = []
        }
        send()
    }
}

/// The mic's language in +: Deutsch or English, one tap each. A language this iPhone can't hear on its own says so
/// (the mic hides then), as the audio never goes to a server.
struct DictationLanguageItems: View {
    let language: DictationLanguage
    let offDevice: Bool
    let change: (DictationLanguage) -> Void
    @Environment(\.chatLanguage) private var lang

    var body: some View {
        Section(lang.pick("Dictation", "Diktat")) {
            Picker(lang.pick("Dictation language", "Diktiersprache"), selection: Binding(get: { language }, set: change)) {
                ForEach(DictationLanguage.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline).labelsHidden()
            if offDevice { Text(lang.pick("\(language.title) isn't on this iPhone yet: turn on Enable Dictation and add \(language.title) in Settings › General › Keyboard › Dictation Languages.",
                                          "\(language.title) ist noch nicht auf diesem iPhone: Schalte „Diktierfunktion“ ein und füge \(language.title) unter Einstellungen › Allgemein › Tastatur › Diktiersprachen hinzu.")) }
        }
    }
}

/// The picks going with the next message: thumbnails for images, the name for other files.
private struct AttachedStrip: View {
    @Environment(\.chatLanguage) private var lang
    @Binding var attached: [Attached]
    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 10) {
                ForEach(attached, id: \.self) { pick in
                    Group {
                        if let image = pick.image {
                            Image(uiImage: image).resizable().scaledToFill()
                        } else {
                            VStack(spacing: 4) {
                                Image(systemName: "doc").foregroundStyle(.secondary)
                                Text(URL(fileURLWithPath: pick.path).lastPathComponent).font(.caption2).lineLimit(2).multilineTextAlignment(.center)
                            }
                            .padding(4)
                        }
                    }
                    .frame(width: 64, height: 64)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
                    .overlay(alignment: .topTrailing) {
                        Button { attached.removeAll { $0 == pick } } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 18))
                                .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.65))
                        }
                        .buttonStyle(.plain).offset(x: 6, y: -6)
                        .accessibilityLabel(lang.pick("Remove", "Entfernen") + " \(URL(fileURLWithPath: pick.path).lastPathComponent)")
                    }
                }
            }
            .padding(.top, 6).padding(.trailing, 6) // room for the remove badge
        }
        .scrollIndicators(.never)
    }
}

/// A chat's model, reasoning, access and plan mode, as items of the composer's + menu; each submenu shows its
/// current value. `change` nil shows them without letting them change (an agent that takes them only when it starts).
struct AgentMenuItems: View {
    let agent: String
    let program: Program
    let settings: AgentSettings
    let change: ((AgentSettings) -> Void)?
    @ObservedObject private var models = PhoneModels.shared

    var body: some View {
        if ["claude", "codex", "pi"].contains(agent) {
            Section(program.title) {
                Picker(selection: Binding(get: { settings.model ?? "" }, set: { change?(AgentSettings(model: $0)) })) {
                    ForEach(models.models(agent)) { Text($0.name).tag($0.id) }
                } label: { Label("Model", systemImage: "cpu") }
                .pickerStyle(.menu)
                Picker(selection: Binding(get: { settings.effort ?? "" }, set: { change?(AgentSettings(effort: $0)) })) {
                    ForEach(models.efforts(agent, model: settings.model), id: \.self) { Text($0.capitalized).tag($0) }
                } label: { Label("Reasoning", systemImage: "brain") }
                .pickerStyle(.menu)
                if agent == "claude" || agent == "codex" {
                    Picker(selection: Binding(get: { settings.mode ?? "" }, set: { change?(AgentSettings(mode: $0)) })) {
                        ForEach(AccessMode.all, id: \.id) { m in
                            Button { } label: { Label(AccessMode.title(m.id) ?? m.title, systemImage: m.icon); Text(m.detail) }.tag(m.id)
                        }
                    } label: { Label("Access", systemImage: AccessMode.of(settings.mode)?.icon ?? "lock") }
                    .pickerStyle(.menu)
                }
                if agent == "claude" {
                    Toggle("Plan mode", systemImage: "lightbulb", isOn: Binding(get: { settings.mode == "plan" }, set: { change?(AgentSettings(mode: $0 ? "plan" : "manual")) }))
                }
            }
            .disabled(change == nil)
            if change == nil { Text("\(program.title) takes these when it starts: pick them in a new chat.") }
        }
    }

    /// The line under the composer for these settings.
    static func caption(agent: String, settings: AgentSettings) -> String? {
        guard ["claude", "codex", "pi"].contains(agent) else { return nil }
        let access = agent == "claude" || agent == "codex" ? AccessMode.title(settings.mode) : nil
        return ComposerCaption.text(model: settings.model.map { PhoneModels.shared.name(agent, $0) }, effort: settings.effort, access: access)
    }
}

extension AccessMode {
    /// The mode's name, with a warning mark for full access, so it never rests on colour alone.
    static func title(_ mode: String?) -> String? {
        guard let m = of(mode) else { return nil }
        return mode == "bypassPermissions" ? m.title + " ⚠︎" : m.title
    }
}

/// New Chat's chips above its composer: "+" (plan mode), the model with its reasoning effort, and the permission mode.
/// `change` nil shows them without letting them change (an agent that takes them only when it starts).
struct AgentMenus: View {
    let agent: String
    let program: Program
    let settings: AgentSettings
    let change: ((AgentSettings) -> Void)?
    /// Narrow chips: access as its icon alone, no chevrons.
    var compact = false
    /// New Chat: the agents to choose from.
    var pickAgent: ((String) -> Void)? = nil
    @ObservedObject private var models = PhoneModels.shared

    var body: some View {
        if agent == "claude" {
            Menu {
                Section("Add to message") {
                    Toggle("Plan mode", systemImage: "lightbulb", isOn: Binding(get: { settings.mode == "plan" }, set: { change?(AgentSettings(mode: $0 ? "plan" : "manual")) }))
                }
            } label: { chip { Image(systemName: "plus") } }
                .disabled(change == nil)
        }
        if ["claude", "codex", "pi"].contains(agent) {
            Menu {
                if let pickAgent {
                    Picker("Agent", selection: Binding(get: { agent }, set: pickAgent)) {
                        Text("Claude Code").tag("claude")
                        Text("Codex").tag("codex")
                        Text("Pi").tag("pi")
                    }
                }
                Menu("Reasoning") {
                    Picker("Reasoning", selection: Binding(get: { settings.effort ?? "" }, set: { change?(AgentSettings(effort: $0)) })) {
                        ForEach(models.efforts(agent, model: settings.model), id: \.self) { Text($0.capitalized).tag($0) }
                    }
                }
                Menu("Model") {
                    Picker("Model", selection: Binding(get: { settings.model ?? "" }, set: { change?(AgentSettings(model: $0)) })) {
                        ForEach(models.models(agent)) { Text($0.name).tag($0.id) }
                    }
                }
                if change == nil { Text("\(program.title) takes these when it starts: pick them in a new chat.") }
            } label: {
                chip {
                    ProgramGlyph(program: program).frame(width: 15, height: 15)
                        .foregroundStyle(program.badge.color.map { Color(hex: $0) } ?? .primary)
                    Text(settings.model.map { models.name(agent, $0) } ?? "Default model")
                    if let effort = settings.effort { Text(effort.capitalized).foregroundStyle(.secondary) }
                    if !compact { Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary) }
                }
            }
        }
        if agent == "claude" || agent == "codex" {
            let mode = AccessMode.of(settings.mode)
            Menu {
                Picker("Access", selection: Binding(get: { settings.mode ?? "" }, set: { change?(AgentSettings(mode: $0)) })) {
                    ForEach(AccessMode.all, id: \.id) { m in
                        Button { } label: { Label(m.title, systemImage: m.icon); Text(m.detail) }.tag(m.id)
                    }
                }
                .disabled(change == nil)
            } label: {
                chip {
                    Image(systemName: mode?.icon ?? "lock").foregroundStyle(settings.mode == "bypassPermissions" ? Color.yellow : .primary)
                    if !compact {
                        Text(mode?.title ?? "Default access")
                        Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityLabel(mode?.title ?? "Default access")
        }
    }

    private func chip<Label: View>(@ViewBuilder _ label: () -> Label) -> some View {
        HStack(spacing: 5) { label() }
            .font(.subheadline)
            .foregroundStyle(.primary)
            .padding(.horizontal, 10).frame(minWidth: 34, minHeight: 34)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

/// A note another Zur or a crew agent sent: how a turn went as one line, words as a bubble with the sender's face
/// (NoteEvent, NoteBubble). "NAME@HOST" is the Zur on that host, else any of that name, this machine's first. Review
/// opens the pane, where its own approval card answers.
private struct PhoneNoteRow: View {
    let note: UserNote
    let at: Date?
    @ObservedObject private var captains = PhoneCaptains.shared

    var body: some View {
        let s = noteSender(note.from), zur = captains.zur(note.from)
        if let status = noteStatus(note.text) {
            NoteEvent(name: s.name, status: status, pixel: zur?.pixel, at: at, size: 15,
                      review: status.pane.map { pane in { MacClient.shared.openPane = pane } })
        } else {
            NoteBubble(name: s.name, text: note.text, pixel: zur?.pixel, size: 15)
        }
    }
}

/// A note in the lead's work fold (`NoteStep`), with the sender's face as `PhoneNoteRow` finds it.
private struct PhoneFoldNote: View {
    let step: ChatStep
    @ObservedObject private var captains = PhoneCaptains.shared

    var body: some View {
        if let note = step.note {
            NoteStep(note: note, repeats: step.repeats, pixel: captains.zur(note.from)?.pixel, size: 15) { MacClient.shared.openPane = $0 }
        }
    }
}

extension PhoneCaptains {
    /// A note's sender: "NAME@HOST" is the Zur on that host, else any of that name, this machine's first.
    func zur(_ from: String) -> Captain? {
        let s = noteSender(from)
        return list.first { $0.name == s.name && $0.host?.name == s.host } ?? list.first { $0.name == s.name }
    }
}

/// The summary a compacted conversation starts with: a divider that opens on it.
private struct PhoneSummaryLine: View {
    @Environment(\.chatLanguage) private var lang
    let text: String
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(.snappy) { open.toggle() } } label: {
                HStack(spacing: 8) {
                    Rectangle().fill(.separator).frame(height: 1)
                    Text(lang.pick("Earlier conversation summarized", "Früheres Gespräch zusammengefasst")).fixedSize()
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2.weight(.semibold))
                    Rectangle().fill(.separator).frame(height: 1)
                }
                .font(.caption).foregroundStyle(.tertiary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open { PhoneMarkdown(text: text, ink: .secondary).textSelection(.enabled) }
        }
    }
}

/// One exchange: the user's bubble, the folded work, and the answer.
struct PhoneTurn: View {
    let turn: ChatTurn
    let name: String
    let program: Program
    let live: Bool
    let record: ProgramStatus?
    /// The pane's folder, which the changed files are shown under.
    let dir: String?
    /// The pane, whose workspace's host holds its screenshots.
    var pane: String? = nil
    /// When the turn stopped being live: its work folds only after the answer came in (`FoldAfter`).
    var answered: Date?
    /// Open from the start (the samples); nil folds as usual.
    var opened: Bool?
    @State private var open: Bool?
    @ObservedObject private var captains = PhoneCaptains.shared
    @State private var viewing: PhoneShot?
    @State private var finished = 0
    /// Redraws when the fold after the answer starts and ends.
    @State private var tick = 0
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.pixelAvatar) private var avatar
    @Environment(\.zurPhoto) private var photo
    @Environment(\.chatJump) private var jump
    @Environment(\.chatReply) private var reply
    @ObservedObject private var reactions = ChatReactions.shared
    @State private var selecting: String?
    @Environment(\.thinksAlong) private var along
    @Environment(\.chatLanguage) private var lang

    var body: some View {
        let _ = tick
        let status = along == nil ? nil : ThinksAlong.status(turn.work, live: live)
        let after = live ? .none : FoldAfter.phase(answered, still: still)
        let shown = open ?? opened ?? (live || after == .held)
        let steps = turn.steps, title = turn.foldTitle(name, german: lang.german)
        // Hermes' "Nicht gesendet · tippen zum Wiederholen" and the like: no run, so no "worked for" header over it.
        let unsent = steps.isEmpty && turn.answer?.text.contains(HermesRules.retryURL) == true
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(turn.notes.enumerated()), id: \.offset) { _, note in
                switch note.kind {
                case .note: if !note.inFold { PhoneNoteRow(note: note, at: turn.start) }
                case .summary: PhoneSummaryLine(text: note.text)
                case .user:
                    HStack {
                        Spacer(minLength: 48)
                        VStack(alignment: .leading, spacing: 6) {
                            if !note.images.isEmpty {
                                SentShots(paths: note.images, width: 220, load: { await PhoneShots.thumb($0, pane: pane) }) { viewing = PhoneShot(path: $0) }
                                    .padding(.horizontal, -8).padding(.top, -4)
                            }
                            let quote = ReplyQuote.parse(note.text)
                            if let quote {
                                Button { jump?(quote.snippet) } label: {
                                    Text(quote.snippet).font(.footnote).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                                        .padding(.leading, 8)
                                        .overlay(alignment: .leading) { Capsule().fill(Color.primary.opacity(0.35)).frame(width: 2) }
                                }
                                .buttonStyle(.plain)
                                .accessibilityHint(lang.pick("Shows the answer", "Zeigt die Antwort"))
                            }
                            let text = quote?.rest ?? note.text
                            if !text.isEmpty { Text(text).textSelection(.enabled) }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                    .transition(.rise.animation(ChatMotion.ease(ChatMotion.user)))
                }
            }
            // With an avatar (Hermes) or a picture (a Zur) every answer shows it, work or not.
            if live || !steps.isEmpty || ((avatar != nil || photo != nil) && turn.answer != nil && !unsent) {
                // The work hangs under its line, spacing included, so a fold leaves nothing behind.
                VStack(alignment: .leading, spacing: 0) {
                    Button { withAnimation(.snappy) { open = !shown } } label: {
                        HStack(spacing: 6) {
                            Image(systemName: shown ? "chevron.down" : "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.secondary).frame(width: 14)
                            // While the agent works its star turns in place of the glyph; when it answers, it bursts back.
                            ZStack {
                                if let photo {
                                    ZurPhoto(image: photo, working: live)
                                } else if live {
                                    WorkingStar(waiting: record?.state == "blocked").transition(.scale(scale: 0.3).combined(with: .opacity))
                                } else {
                                    Group {
                                        if let avatar { PixelAvatarView(avatar: avatar.avatar, color: avatar.color) }
                                        else { ProgramGlyph(program: program).foregroundStyle(program.badge.color.map { Color(hex: $0) } ?? .primary) }
                                    }
                                    .transition(.scale(scale: 0.3).combined(with: .opacity))
                                }
                                SparkleBurst(trigger: finished)
                            }
                            .frame(width: photo == nil ? 14 : 22, height: photo == nil ? 14 : 22)
                            .animation(.spring(duration: 0.4, bounce: 0.15), value: live)
                            if live, let status, record?.state != "blocked" {
                                Text(status).shimmer()
                            } else if live {
                                TimelineView(.periodic(from: .now, by: 1)) { ctx in Text(liveTitle(ctx.date)).contentTransition(.numericText()) }
                                    .shimmer()
                            } else if let status {
                                Text(status)
                            } else {
                                // The duration always shows in full; where "+1 report" doesn't fit, the badge says "+1".
                                ViewThatFits(in: .horizontal) {
                                    foldLine(title, badge: turn.joinedLabel)
                                    foldLine(title, badge: turn.joined == 0 ? nil : "+\(turn.joined)")
                                }
                            }
                        }
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .disabled(steps.isEmpty)
                    if shown || (open == nil && after == .folding) {
                        // Folded frame by frame, so the chat's bottom anchor follows it.
                        Collapse(shown: shown ? 1 : 0) {
                            VStack(alignment: .leading, spacing: 14) {
                                ForEach(steps) { PhoneWorkStep(step: $0, live: live).transition($0.isTools ? .opacity.animation(ChatMotion.ease(ChatMotion.step)) : .identity) }
                            }
                            .padding(.leading, 10)
                            .overlay(alignment: .leading) { Rectangle().fill(Color.primary.opacity(0.15)).frame(width: 1) }
                            .padding(.leading, 6)
                            .padding(.top, 8)
                        }
                        .clipped()
                        .opacity(shown ? 1 : 0)
                    }
                }
            }
            let color = threadTint(pixel: avatar.map { ($0.avatar, $0.color) }, program: program)
            if let answer = turn.answer {
                // No box: the answer hangs off the fold line's thread, which ends in a dot at its actions (B3); a new one
                // is uncovered block by block as the line grows with it (A1). A long press reacts, replies, copies.
                AnswerThread(id: answer.id, since: shownSince(answer.arrived, answered), color: color, indent: 18, lineHeight: 22, top: shown || !(live || !steps.isEmpty || ((avatar != nil || photo != nil) && turn.answer != nil && !unsent)) ? 0 : 4) {
                    PhoneMarkdown(text: answer.text, thread: true, answer: along == nil ? nil : answer.id).equatable()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .environment(\.chatAgentName, name)
                } bar: {
                    PhoneAnswerBar(answer: answer, tokens: turn.tokens, color: color, reaction: reactions[answer.id]) { reply?(answer) }
                }
                .contentShape(Rectangle())
                .contextMenu {
                    // Hermes: copy, again, edit, remind, dashboard, 👍/👎; only Nochmal sends, a message the user sees.
                    if let along {
                        ThinksAlongMenu(answer: answer, asked: turn.user?.text, along: along)
                        Button { selecting = answer.text } label: { Label("Text auswählen", systemImage: "character.cursor.ibeam") }
                    } else {
                    ControlGroup {
                        ForEach(ChatReactions.kinds, id: \.self) { kind in
                            Button(kind) { reactions.toggle(kind, on: answer.id) }
                        }
                    }
                    .controlGroupStyle(.compactMenu)
                    if let reply { Button { reply(answer) } label: { Label(lang.pick("Reply", "Antworten"), systemImage: "arrowshape.turn.up.left") } }
                    Button { UIPasteboard.general.string = answer.text } label: { Label(lang.pick("Copy", "Kopieren"), systemImage: "doc.on.doc") }
                    Button { selecting = answer.text } label: { Label(lang.pick("Select Text", "Text auswählen"), systemImage: "character.cursor.ibeam") }
                    if let tokens = turn.tokens {
                        Section(tokens.detail(took: turn.took)) {}
                    }
                    }
                }
                .transition(.identity)
            }
            else if live {
                // Where the answer will be, so the chat doesn't jump when it comes: the dot breathes while the agent works,
                // and turns to a hollow yellow ring while it waits on the user.
                ThreadPending(color: color, waiting: record?.state == "blocked", top: shown || !(live || !steps.isEmpty || ((avatar != nil || photo != nil) && turn.answer != nil && !unsent)) ? 0 : 4)
                    .transition(.opacity.animation(ChatMotion.ease(ChatMotion.step)))
            }
            let changed = turn.changedFiles
            if !changed.isEmpty { PhoneChangedFiles(files: changed, edits: turn.work.filter(\.ok).flatMap(\.edits), dir: dir) }
        }
        // The answer takes the dots' place, also when only the agent's state changed; the work folds after it.
        .animation(still ? nil : ChatMotion.ease(ChatMotion.morph), value: live)
        .task(id: answered) { await FoldAfter.run(answered, still: still) { tick += 1 } }
        .onChange(of: live) { was, now in if was && !now { finished += 1 } }
        .sheet(item: $viewing) { PhoneShotSheet(path: $0.path, pane: pane) }
        .sheet(item: Binding(get: { selecting.map(SelectText.init) }, set: { selecting = $0?.text })) { SelectTextSheet(text: $0.text) }
    }

    private func liveTitle(_ now: Date) -> String {
        if record?.state == "blocked" { return record?.msg ?? lang.pick("Waiting for you", "Wartet auf dich") }
        guard let start = turn.start else { return lang.pick("\(name) working…", "\(name) arbeitet…") }
        let d = duration(now.timeIntervalSince(start), german: lang.german)
        return lang.pick("\(name) working for \(d)", "\(name) arbeitet seit \(d)")
    }
}

/// A sent screenshot opened full screen.
struct PhoneShot: Identifiable {
    let path: String
    var id: String { path }
}

/// Screenshots the user sent, as the chat shows them: from the Mac's daemon (`ui.paste_thumb`; a remote workspace's from
/// its host), kept by path for the app's life. What this phone sent itself shows at once from its own copy.
@MainActor enum PhoneShots {
    private static let cache = NSCache<NSString, UIImage>()

    static func remember(_ path: String, _ image: UIImage) { cache.setObject(image, forKey: path as NSString) }

    /// A thumbnail at most 512 px a side; nil when the Mac no longer has it (or can't be asked).
    static func thumb(_ path: String, pane: String?) async -> CGImage? {
        if let image = cache.object(forKey: path as NSString) { return image.cgImage }
        guard let image = await fetch(path, max: 512, pane: pane) else { return nil }
        cache.setObject(image, forKey: path as NSString)
        return image.cgImage
    }

    /// The whole image (`max` 0), for the full-screen view; the thumbnail when that fails.
    static func full(_ path: String, pane: String?) async -> UIImage? {
        if let image = await fetch(path, max: 0, pane: pane) { return image }
        return cache.object(forKey: path as NSString)
    }

    private static func fetch(_ path: String, max: Int, pane: String?) async -> UIImage? {
        var request: [String: JSONValue] = ["type": .string("ui.paste_thumb"), "path": .string(path), "max": .number(Double(max))]
        if let pane, let home = MacClient.shared.sessions.first(where: { $0.blocks[pane] != nil }), home.remote != nil { request["session"] = .string(home.sessionID) }
        return (try? await MacClient.shared.request(request).data).flatMap(UIImage.init(data:))
    }
}

/// A sent screenshot full screen: pinch or double-tap to zoom, drag when zoomed, share.
private struct PhoneShotSheet: View {
    let path: String
    let pane: String?
    @State private var image: UIImage?
    @State private var loading = true
    @State private var zoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @GestureState private var pinch: CGFloat = 1
    @GestureState private var drag: CGSize = .zero
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                        .scaleEffect(zoom * pinch)
                        .offset(x: offset.width + drag.width, y: offset.height + drag.height)
                        .gesture(MagnifyGesture().updating($pinch) { v, state, _ in state = v.magnification }
                            .onEnded { v in
                                zoom = min(max(zoom * v.magnification, 1), 6)
                                if zoom == 1 { offset = .zero }
                            })
                        .simultaneousGesture(DragGesture().updating($drag) { v, state, _ in if zoom > 1 { state = v.translation } }
                            .onEnded { v in if zoom > 1 { offset.width += v.translation.width; offset.height += v.translation.height } })
                        .onTapGesture(count: 2) { withAnimation(.snappy) { zoom = zoom > 1 ? 1 : 2.5; offset = .zero } }
                        .accessibilityLabel("Screenshot")
                } else if loading {
                    ProgressView()
                } else {
                    ContentUnavailableView("Screenshot no longer on the Mac", systemImage: "photo")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if let image {
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: Image(uiImage: image), preview: SharePreview("Screenshot", image: Image(uiImage: image)))
                    }
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
        .task {
            image = await PhoneShots.full(path, pane: pane)
            loading = false
        }
    }
}

/// A Zur's picture, round; it bobs gently while the Zur works.
struct ZurPhoto: View {
    let image: UIImage
    let working: Bool
    var body: some View {
        let face = Image(uiImage: image).resizable().scaledToFill().clipShape(Circle())
        if working {
            PhaseAnimator([0.0, -2.0]) { y in face.offset(y: y) } animation: { _ in .easeInOut(duration: 0.5) }
        } else {
            face
        }
    }
}

extension EnvironmentValues {
    /// Set on a Zur's chat: its turns show this picture in place of the agent's glyph, also while it works.
    @Entry var zurPhoto: UIImage?
}

/// As the Mac's WorkStep: a message at full strength, or a run of calls folded into one line.
private struct PhoneWorkStep: View {
    @Environment(\.chatLanguage) private var lang
    let step: ChatStep
    let live: Bool
    @State private var open = false

    var body: some View {
        if step.note != nil {
            PhoneFoldNote(step: step)
        } else if step.isTools {
            VStack(alignment: .leading, spacing: 8) {
                Button { withAnimation(.snappy) { open.toggle() } } label: {
                    HStack(spacing: 6) {
                        Text(step.summary(german: lang.german)).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                        if step.failed > 0 { Text(lang.pick("· \(step.failed) failed", "· \(step.failed) fehlgeschlagen")).foregroundStyle(.orange).fixedSize() }
                        Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .font(.footnote)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(open ? lang.pick("Hides the steps", "Blendet die Schritte aus") : lang.pick("Shows the steps", "Zeigt die Schritte"))
                ForEach(open ? step.items : live ? step.running : []) { PhoneWorkRow(item: $0) }
            }
        } else {
            PhoneWorkRow(item: step.items[0])
        }
    }
}

private struct PhoneWorkRow: View {
    let item: ChatItem
    @State private var open = false

    var body: some View {
        if item.kind == .tool {
            VStack(alignment: .leading, spacing: 4) {
                Button { open.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: Self.icon(item.tool)).frame(width: 16)
                        if item.title.isEmpty {
                            Text(item.tool)
                            Text(item.input.hasPrefix("/") && !item.input.contains(" ") ? URL(fileURLWithPath: item.input).lastPathComponent : item.input)
                                .font(.footnote.monospaced()).lineLimit(1)
                        } else {
                            Text(item.title).lineLimit(1)
                        }
                        if !item.edits.isEmpty {
                            let lines = item.edits.flatMap(\.lines)
                            Text("+\(lines.filter { $0.mark == .added }.count)").foregroundStyle(.green).font(.caption.monospaced())
                            Text("−\(lines.filter { $0.mark == .removed }.count)").foregroundStyle(.red).font(.caption.monospaced())
                        }
                        if item.result == nil { HopDots() }
                        else if !item.ok { Image(systemName: "xmark").font(.caption2.weight(.bold)).foregroundStyle(.orange) }
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if open, !item.title.isEmpty {
                    Text(item.input).font(.caption2.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if open {
                    ForEach(Array(item.edits.enumerated()), id: \.offset) { _, edit in PhoneEditDiff(edit: edit) }
                }
                // An edit's result only says it worked; its diff is the news, unless it failed.
                if open, let result = item.result, !result.isEmpty, item.edits.isEmpty || !item.ok {
                    Text(result).font(.caption2.monospaced()).foregroundStyle(item.ok ? Color.secondary : .red)
                        .lineLimit(30).textSelection(.enabled)
                }
            }
        } else {
            // What the agent says between its steps: its own words, so as readable as its answer.
            PhoneMarkdown(text: item.text).equatable()
                .fadeIn(item.arrived)
        }
    }

    /// Work reads as activity, not conversation: each tool by its kind.
    static func icon(_ tool: String) -> String {
        switch tool.lowercased() {
        case "bash", "shell", "exec", "exec_command", "local_shell", "bashoutput": "terminal"
        case "read", "view", "notebookread": "doc.text"
        case "edit", "write", "multiedit", "notebookedit", "apply_patch", "patch": "pencil"
        case "grep", "glob", "search", "find", "ls": "magnifyingglass"
        case "webfetch", "websearch", "web_search", "fetch": "globe"
        case "task", "agent": "person.2"
        case "todowrite", "update_plan": "checklist"
        default: "wrench.and.screwdriver"
        }
    }
}

/// The agent's questions, one at a time, with its options to pick: answered in its terminal for you, as on the Mac.
private struct PhoneQuestionCard: View {
    let questions: [AgentQuestion]
    let answer: ([AgentQuestion.Answer]) -> Void
    let skip: () -> Void
    @State private var answers: [AgentQuestion.Answer] = []
    @State private var picks: Set<Int> = []
    @State private var typing = false
    @State private var other = ""

    var body: some View {
        let q = questions[answers.count]
        let last = answers.count == questions.count - 1
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label(q.header.isEmpty ? "Question" : q.header, systemImage: "bubble.left.and.text.bubble.right")
                if questions.count > 1 { Text("\(answers.count + 1) of \(questions.count)").foregroundStyle(.tertiary) }
                Spacer(minLength: 0)
                Button("Skip", action: skip).accessibilityHint("Dismisses the question, as Escape does in the terminal")
            }
            .font(.footnote).foregroundStyle(.secondary)
            Text(q.question).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(q.options.indices, id: \.self) { i in
                        option(q.options[i].label, detail: q.options[i].detail, on: picks.contains(i), multiple: q.multiple) {
                            if q.multiple {
                                if picks.remove(i) == nil { picks.insert(i) }
                            } else {
                                picks = [i]
                                typing = false
                            }
                        }
                    }
                    if !q.multiple {
                        option("Other", detail: "", on: typing, multiple: false) { typing = true; picks = [] }
                        if typing { TextField("Your answer", text: $other).textFieldStyle(.roundedBorder).onSubmit { next(q) } }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 300)
            HStack {
                Spacer()
                Button(last ? "Submit" : "Continue") { next(q) }
                    .buttonStyle(.borderedProminent)
                    .disabled(typing ? other.trimmingCharacters(in: .whitespaces).isEmpty : picks.isEmpty)
            }
        }
        .padding(12)
        .glass(in: RoundedRectangle(cornerRadius: 20, style: .continuous), interactive: false)
    }

    private func option(_ title: String, detail: String, on: Bool, multiple: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: multiple ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle"))
                    .foregroundStyle(on ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                }
                Spacer(minLength: 0)
            }
            .font(.subheadline)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .contentShape(Rectangle())
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(on ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func next(_ q: AgentQuestion) {
        let given: AgentQuestion.Answer = typing ? .other(other) : .picks(picks.sorted())
        // The last answer isn't kept: the card still draws until it goes, and reads questions[answers.count].
        if answers.count + 1 == questions.count { return answer(answers + [given]) }
        answers.append(given)
        picks = []
        typing = false
        other = ""
    }
}

/// The files a turn changed, with their line counts; a tap shows that file's diffs (the Mac opens its preview).
private struct PhoneChangedFiles: View {
    let files: [ChatTurn.FileChange]
    let edits: [FileEdit]
    let dir: String?
    @State private var open: String?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(files.count == 1 ? "1 file changed" : "\(files.count) files changed").foregroundStyle(.secondary)
                counts(files.map(\.added).reduce(0, +), files.map(\.removed).reduce(0, +))
            }
            .font(.footnote)
            .padding(.horizontal, 10).padding(.vertical, 8)
            ForEach(files, id: \.path) { file in
                Divider()
                Button { withAnimation(.snappy) { open = open == file.path ? nil : file.path } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc").foregroundStyle(.secondary)
                        Text(shown(file.path)).lineLimit(1).truncationMode(.head)
                        Spacer(minLength: 8)
                        counts(file.added, file.removed)
                    }
                    .font(.footnote)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if open == file.path {
                    ForEach(Array(edits.filter { $0.path == file.path }.enumerated()), id: \.offset) { _, edit in
                        PhoneEditDiff(edit: edit).padding(.horizontal, 6).padding(.bottom, 6)
                    }
                }
            }
        }
        .overlay(shape.strokeBorder(Color.primary.opacity(0.15), lineWidth: 1))
        .clipShape(shape)
    }

    /// The path under the pane's folder, case-blind as on the Mac (macOS folders are).
    private func shown(_ path: String) -> String {
        guard let dir, let under = path.range(of: dir + "/", options: [.anchored, .caseInsensitive]) else { return path }
        return String(path[under.upperBound...])
    }

    private func counts(_ added: Int, _ removed: Int) -> some View {
        HStack(spacing: 4) {
            Text("+\(added)").foregroundStyle(.green)
            Text("−\(removed)").foregroundStyle(.red)
        }
        .font(.caption.monospaced().weight(.medium))
    }
}

/// An edit as a diff, as on the Mac: removed lines on red, added lines on green.
// shortcut: no syntax colors (the Mac's Highlightr isn't in the phone app); add it if diffs get hard to read.
private struct PhoneEditDiff: View {
    let edit: FileEdit
    var body: some View {
        let lines = edit.lines
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.prefix(200).enumerated()), id: \.offset) { _, line in
                    Text((line.mark == .added ? "+ " : line.mark == .removed ? "− " : "  ") + line.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6)
                        .background(line.mark == .added ? Color.green.opacity(0.15) : line.mark == .removed ? Color.red.opacity(0.15) : .clear)
                }
                if lines.count > 200 { Text("\(lines.count - 200) more lines").foregroundStyle(.secondary).padding(6) }
            }
            .font(.caption2.monospaced())
            .textSelection(.enabled)
            .padding(.vertical, 4)
        }
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// The agent's Markdown laid out as on the Mac (`ChatMarkdown`): headings, lists, quotes, code and tables,
/// at the phone's body size so it follows the Text Size setting.
struct PhoneMarkdown: View, Equatable {
    let text: String
    var ink = Color.primary
    /// An answer in an `AnswerThread`: its blocks report where they lie, to be uncovered one after another; its text is
    /// selected from the long-press menu, which inline selection would take over.
    var thread = false
    /// The answer's id in a chat that thinks along (Hermes): its boxes tick, its dates and places are marked.
    var answer: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(MarkdownBlock.parse(text).enumerated()), id: \.offset) { i, block in
                Group {
                    switch block {
                    case .heading(let level, let t):
                        Text(marked(t)).font(level == 1 ? .title3.weight(.semibold) : level == 2 ? .headline : .body.weight(.semibold))
                            .padding(.top, level <= 2 ? 4 : 0)
                    case .paragraph(let t):
                        Text(marked(t))
                    case .list(let items):
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    if let task = item.task { TaskBox(answer: answer, item: item.text, ticked: task) }
                                    else { Text(item.marker).foregroundStyle(ink.opacity(0.7)).monospacedDigit() }
                                    Text(marked(item.text))
                                }
                                .padding(.leading, CGFloat(item.depth) * 16)
                            }
                        }
                    case .quote(let t):
                        Text(markdown(t)).foregroundStyle(ink.opacity(0.7))
                            .padding(.leading, 12)
                            .overlay(alignment: .leading) { Rectangle().fill(ink.opacity(0.2)).frame(width: 3) }
                    case .code(_, let code):
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(code).font(.footnote.monospaced()).fixedSize().padding(10)
                        }
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    case .table(let rows):
                        ScrollView(.horizontal, showsIndicators: false) {
                            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                                ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                                    GridRow { ForEach(Array(row.enumerated()), id: \.offset) { _, cell in Text(markdown(cell)).fontWeight(i == 0 ? .semibold : nil) } }
                                    if i == 0 { Divider() }
                                }
                            }
                            .font(.subheadline)
                            .padding(10)
                        }
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    case .rule:
                        Divider()
                    case .image(let src, let alt):
                        ChatImage(src: src, alt: alt)
                    }
                }
                .revealBlock(thread ? i : nil)
            }
        }
        .font(.body)
        .foregroundStyle(ink)
        .modifier(Selectable(on: !thread))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func marked(_ t: String) -> AttributedString { answer == nil ? markdown(t) : ThinksAlong.marked(markdown(t)) }
}

private struct Selectable: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on { content.textSelection(.enabled) } else { content }
    }
}

/// The thread's color: a Zur's or Hermes' pixel color, else the agent's badge color, else the ink.
func threadTint(pixel: (avatar: String, color: String)?, program: Program) -> Color {
    if let pixel { return Color(hex: UInt32(PixelAvatar.rgb(pixel.color))) }
    return program.badge.color.map { Color(hex: $0) } ?? .primary
}

/// Under an answer on the phone: icons only (copy, thumbs up, reply), a reaction from the long-press menu, and the tokens.
struct PhoneAnswerBar: View {
    @Environment(\.chatLanguage) private var lang
    let answer: ChatItem
    let tokens: TurnTokens?
    let color: Color
    let reaction: String?
    let reply: () -> Void
    @Environment(\.chatReply) private var canReply
    @State private var copied = false

    var body: some View {
        HStack(spacing: 6) {
            Button {
                UIPasteboard.general.string = answer.text
                copied = true
            } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: 30, height: 30) }
                .accessibilityLabel(copied ? lang.pick("Copied", "Kopiert") : lang.pick("Copy the answer", "Antwort kopieren"))
                .task(id: copied) { if copied { try? await Task.sleep(for: .seconds(1.2)); copied = false } }
            Button { ChatReactions.shared.toggle("👍", on: answer.id) } label: {
                Image(systemName: reaction == "👍" ? "hand.thumbsup.fill" : "hand.thumbsup").foregroundStyle(reaction == "👍" ? color : .secondary)
                    .frame(width: 30, height: 30)
            }
                .accessibilityLabel(lang.pick("Thumbs up", "Daumen hoch"))
                .accessibilityAddTraits(reaction == "👍" ? .isSelected : [])
            if canReply != nil {
                Button(action: reply) { Image(systemName: "arrowshape.turn.up.left").frame(width: 30, height: 30) }
                    .accessibilityLabel(lang.pick("Reply", "Antworten"))
            }
            if let reaction, reaction != "👍" {
                Text(reaction).font(.callout).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                    .accessibilityLabel(lang.pick("Your reaction \(reaction)", "Deine Reaktion \(reaction)"))
            }
            Spacer(minLength: 8)
            if let tokens { Text(tokens.label).font(.caption.monospaced()) }
        }
        .buttonStyle(.plain)
        .font(.system(size: 17))
        .foregroundStyle(.secondary)
        .frame(height: 34)
    }
}

/// The answer a message replies to, above the composer: a bar in the agent's color, who wrote it when, its first line, ✕.
struct PhoneQuoteChip: View {
    @Environment(\.chatLanguage) private var lang
    let title: String
    let snippet: String
    let color: Color
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Capsule().fill(color).frame(width: 2)
            Text(title).fontWeight(.semibold)
            Text(snippet).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            Button(action: remove) { Image(systemName: "xmark").font(.caption.weight(.semibold)).frame(width: 28, height: 28) }
                .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel(lang.pick("Don't reply", "Nicht antworten"))
        }
        .font(.footnote)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, 10).padding(.vertical, 4)
        .glass(in: RoundedRectangle(cornerRadius: 14, style: .continuous), interactive: false)
    }
}

private struct SelectText: Identifiable {
    let text: String
    var id: String { text }
}

/// An answer's text to select from, as the long-press menu's Select Text opens it.
private struct SelectTextSheet: View {
    @Environment(\.chatLanguage) private var lang
    let text: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView { Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding() }
                .navigationTitle(lang.pick("Select Text", "Text auswählen")).navigationBarTitleDisplayMode(.inline)
                .toolbar { Button(lang.pick("Done", "Fertig")) { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Bold, italics, code and links within a line.
private func markdown(_ text: String) -> AttributedString {
    (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
}

extension Captain {
    /// The Zur as a composer may tag it, with the pixel avatar that perches there.
    var chatZur: ChatZur { ChatZur(name: name, avatar: pixel.avatar, color: pixel.color) }
}

/// Starts Claude Code, Codex or Pi on the Mac in a new tab, with the picked model, effort and access.
struct PhoneNewChat: View {
    let session: String
    let started: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var zurs = PhoneCaptains.shared
    @AppStorage("newChatDraft") private var draft = ""
    /// The folder was picked from the menu, not just the one offered first.
    @State private var chosen = false
    @State private var agent = "claude"
    @State private var settings = AgentSettings()
    @State private var folders: [String] = []
    @State private var folder: String?
    @State private var problem: String?
    @State private var starting = false
    @FocusState private var composing: Bool

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                // The chips above the composer, whose + holds Attach only.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { chips(false) }
                    HStack(spacing: 6) { chips(true) }
                    ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 6) { chips(true) } }
                }
                PhoneComposer(draft: $draft, focus: $composing, agent: agent, dir: folder, zurs: macZurs.map(\.chatZur), send: start) { EmptyView() }
                Menu {
                    ForEach(folders.prefix(12), id: \.self) { f in Button(f.replacing(/^\/Users\/[^\/]+/, with: "~")) { folder = f; chosen = true } }
                } label: {
                    Label(dir.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Folder", systemImage: "folder").font(.subheadline)
                }
                if starting { ProgressView() }
                if let problem { Text(problem).font(.footnote).foregroundStyle(.red) }
                Spacer()
            }
            .padding(16)
            .navigationTitle("What should we work on?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .onAppear { composing = true }
        .task { if zurs.list.isEmpty { await zurs.refresh() } }
        .task {
            struct Row: Decodable { let cwd: String }
            let out = (try? await MacOrch.run(["threads", "--json", "--all", "-n", "60"])) ?? ""
            var seen = Set<String>()
            folders = ((try? JSONDecoder().decode([Row].self, from: Data(out.utf8))) ?? []).map(\.cwd).filter { seen.insert($0).inserted }
            if folder == nil { folder = folders.first }
        }
    }

    /// Full chips, else narrow ones, else narrow ones that scroll.
    private func chips(_ compact: Bool) -> some View {
        AgentMenus(agent: agent, program: ["claude": Program.claude, "codex": .codex, "pi": .pi][agent] ?? .shell, settings: settings, change: { settings.merge($0) }, compact: compact,
                   pickAgent: { agent = $0; settings = AgentSettings() })
    }

    /// The Mac's Zurs, which a new chat there may join ("@NAME").
    private var macZurs: [Captain] { zurs.list.filter { $0.host == nil } }
    private var tag: (zur: String, text: String)? {
        Completion.zurTag(draft, zurs: macZurs.map(\.name), files: folder.map { CompletionCatalog.shared.files(in: $0) } ?? [])
    }
    /// A chat for a Zur works in its folder unless you picked one.
    private var dir: String? {
        chosen ? folder : tag.flatMap { t in macZurs.first { $0.name == t.zur }?.cwd } ?? folder
    }

    private func start() {
        let zur = tag?.zur
        let text = (tag?.text ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !starting, let dir else {
            if dir == nil { problem = "Pick a folder first" }
            return
        }
        starting = true
        problem = nil
        let flags = settings.startFlags(agent)
        Task {
            do {
                let pane = try await MacOrch.run(["spawn", agent, text, "--cwd", dir, "--no-parent", "-s", session, "-l", "\(agent): \(text.prefix(24))"]
                                                 + (zur.map { ["--zur", $0] } ?? []) + (flags.isEmpty ? [] : ["--"] + flags))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                starting = false
                guard !pane.isEmpty else { problem = "Could not start \(agent)"; return }
                draft = ""
                started(pane)
                dismiss()
            } catch {
                starting = false
                problem = error.localizedDescription
            }
        }
    }
}

#if DEBUG
/// The composer over a chat, for screenshots without a Mac: launched with `-sampleComposer empty|typing|access`;
/// `-sampleKeyboard YES` focuses it, `-sampleDictation YES -sampleDictate YES` dictates (`-sampleDictateHold YES`: on and
/// on, for stills). `-sampleComposer language`
/// shows +'s dictation items as a list (a menu can't open by itself), `-sampleOffDevice YES` as if German were missing.
/// `-sampleComposer stream`: a message is sent after 2 s and a tall answer comes in 2 s later. `-sampleComposer under`:
/// scrolled to the top, so the chat runs on under the composer. `-sampleComposer layout`: answers on their thread with
/// tokens, a thumbs up, a reply quote and a reply started; `layout-live` with the last turn still working.
struct SampleComposer: View {
    private let state = UserDefaults.standard.string(forKey: "sampleComposer") ?? "empty"
    @State private var language = DictationLanguage.pick(saved: UserDefaults.standard.string(forKey: DictationLanguage.key), languages: [])
    @State private var draft = UserDefaults.standard.string(forKey: "sampleComposer") == "typing" ? "Fix the failing composer tests" : ""
    @FocusState private var composing: Bool
    @State private var log: ChatLog = {
        var log = ChatLog()
        let state = UserDefaults.standard.string(forKey: "sampleComposer") ?? ""
        log.add((state.hasPrefix("layout") ? SampleComposer.layout : SampleNotes.lines).map { Data($0.utf8) })
        return log
    }()
    @State private var sends = 0
    @State private var middle: CGFloat = 0
    @State private var replyTo: ChatItem?
    @StateObject private var following = ChatFollowing()

    static let layout = [
        #"{"kind":"user","id":"u1","text":"Is the fade fix in yet?","at":"2026-12-24T14:50:00Z"}"#,
        #"{"kind":"tokens","output":86,"input":2100,"cache":41000,"model":"claude-opus-5-5"}"#,
        #"{"kind":"assistant","id":"a1","text":"Yes, it's merged. Build 63 is running on your Mac.","at":"2026-12-24T14:50:04Z"}"#,
        #"{"kind":"user","id":"u2","text":"Where is the width limited today?","at":"2026-12-24T15:03:00Z"}"#,
        #"{"kind":"tool","id":"t1","tool":"Grep","input":"ChatView.width","at":"2026-12-24T15:03:02Z"}"#,
        #"{"kind":"result","for":"t1","text":"3 matches","ok":true,"at":"2026-12-24T15:03:04Z"}"#,
        #"{"kind":"tokens","output":1412,"input":12400,"cache":186000,"model":"claude-opus-5-5"}"#,
        #"{"kind":"assistant","id":"a2","text":"Three places use `ChatView.width` and with it the same 880 px column:\n\n- `ChatView.swift:59` – header and notes\n- `ChatList.swift:176` – the history\n- `ChatView.swift:95` – composer\n\nProposal: two values instead of one.","at":"2026-12-24T15:04:00Z"}"#,
        #"{"kind":"user","id":"u3","text":"> [Reply 15:04] Three places use ChatView.width and with it the same 880 px column:\n\nCheck Reshiram's branch with the new widths, please.","at":"2026-12-24T15:06:00Z"}"#,
        #"{"kind":"tool","id":"t2","tool":"Bash","input":"git log --oneline -3","at":"2026-12-24T15:06:04Z"}"#,
        #"{"kind":"result","for":"t2","text":"ok","ok":true,"at":"2026-12-24T15:06:06Z"}"#,
    ]

    var body: some View {
        let settings = AgentSettings(model: "Opus 5.5", effort: "high", mode: state == "access" ? "bypassPermissions" : "auto")
        return NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Color.clear.frame(height: 1).id("top")
                        let live = state == "layout-live", turns = log.turns(live: live)
                        ForEach(Array(turns.enumerated()), id: \.element.id) { i, turn in
                            PhoneTurn(turn: turn, name: "giratina", program: .claude, live: live && i == turns.count - 1, record: nil, dir: nil)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding()
                }
                .environment(\.chatFollowing, following)
                .environment(\.chatReply) { replyTo = $0 }
                .modifier(StaysAtBottom(proxy: proxy, count: log.items.count, result: log.items.last?.result, sends: sends, following: following))
                .task {
                    guard state == "under" else { return }
                    try? await Task.sleep(for: .seconds(1))
                    proxy.scrollTo("top", anchor: .top)
                }
            }
            .safeAreaInset(edge: .bottom) {
                PhoneComposer(draft: $draft, focus: $composing, agent: "claude", keys: { _ in }, fullAccess: settings.mode == "bypassPermissions",
                              caption: AgentMenuItems.caption(agent: "claude", settings: settings),
                              quote: replyTo.map { a in PhoneQuoteChip(title: "giratina \(ReplyQuote.time(a.at))", snippet: ReplyQuote.snippet(a.text), color: threadTint(pixel: nil, program: .claude)) { replyTo = nil } },
                              send: { draft = "" }) {
                    AgentMenuItems(agent: "claude", program: .claude, settings: settings, change: { _ in })
                }
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(ComposerBackdrop.space)).midY } action: { middle = $0 }
                .padding(.horizontal, 12).padding(.bottom, 8)
                .coordinateSpace(.named(ComposerBackdrop.space))
                .composerBackdrop(from: middle)
            }
            .task {
                guard state == "layout" else { return }
                // The long answer comes in a moment after the chat opened, so it is uncovered; a reply to the one before.
                if !ChatReactions.shared.all.keys.contains("a2") { ChatReactions.shared.toggle("👍", on: "a2") }
                replyTo = log.items.first { $0.id == "a2" }
                try? await Task.sleep(for: .seconds(UserDefaults.standard.double(forKey: "sampleDelay")))
                log.add([Data(#"{"kind":"tokens","output":2930,"input":18800,"cache":204000,"model":"claude-opus-5-5"}"#.utf8),
                         Data(#"{"kind":"assistant","id":"a3","text":"I checked Reshiram's branch. The widths are separate now, and the reading measure only applies to running text.\n\n```swift\nlogWidth = 1120\ncomposerWidth = 760\nmeasure = 660\n```\n\n| Check | Mac | Win |\n|---|---|---|\n| Widths | ✓ | ✓ |\n| Measure | ✓ | – |\n\nShall I give Reshiram the two fixes?","at":"2026-12-24T15:07:40Z"}"#.utf8)])
            }
            .task {
                guard state == "stream" else { return }
                // As the feed brings them: live, one read at a time.
                func add(_ line: String) { log.add([Data(line.utf8)]) }
                try? await Task.sleep(for: .seconds(2))
                add(#"{"kind":"user","id":"s1","text":"Can you sum up what changed today?"}"#)
                sends += 1
                for n in 1...3 {
                    try? await Task.sleep(for: .milliseconds(400))
                    add(#"{"kind":"tool","id":"t\#(n)","tool":"Bash","input":"git log --since=today \#(n)"}"#)
                    add(#"{"kind":"result","for":"t\#(n)","text":"ok","ok":true}"#)
                }
                try? await Task.sleep(for: .milliseconds(400))
                let answer = (1...14).map { "\($0). A change of today, described in a line long enough to wrap on a phone." }.joined(separator: "\\n")
                add(#"{"kind":"assistant","id":"s2","text":"Here is today, in order:\n\#(answer)\nThat is all of it: the end of the answer."}"#)
            }
            .overlay(alignment: .bottomLeading) {
                if state == "language" {
                    List { DictationLanguageItems(language: language, offDevice: UserDefaults.standard.bool(forKey: "sampleOffDevice")) { language = $0 } }
                        .scrollContentBackground(.hidden).scrollDisabled(true)
                        .frame(width: 300, height: UserDefaults.standard.bool(forKey: "sampleOffDevice") ? 300 : 170)
                        .glass(in: RoundedRectangle(cornerRadius: 22, style: .continuous), interactive: false)
                        .padding(.leading, 12).padding(.bottom, 80)
                }
            }
            .navigationTitle("giratina").navigationBarTitleDisplayMode(.inline)
        }
        .modifier(MacLook())
        .onAppear { composing = UserDefaults.standard.bool(forKey: "sampleKeyboard") }
    }
}

/// Notes in a Zur's chat, for screenshots without a Mac: launched with `-sampleNotes YES`, and `-samplePhotos DIR`
/// for NAME.jpg pictures; `-sampleOpen YES` opens every turn's work. Nothing connects to a Mac.
struct SampleNotes: View {
    static let lines = [
        // A crew report and the finished note that repeats it: one round (variant C), "+1 report".
        #"{"kind":"user","id":"c0","text":"How far is the dictation?","at":"2026-12-17T13:58:00Z"}"#,
        #"{"kind":"assistant","id":"c0a","text":"Live Activity C3 is in review; the dictation starts next.","at":"2026-12-17T13:58:20Z"}"#,
        #"{"kind":"user","id":"c1","text":"<zurafa from=\"captain reshiram\">Dictation redesign started: t32 on dictation-redesign (B2-1 pixel animation exactly, one button no icons, card when keyboard closed, K1 when open, recognition fixes).</zurafa>","at":"2026-12-17T14:00:00Z"}"#,
        #"{"kind":"tool","id":"c1t","tool":"Read","input":"handoffs/2026-12-17-dictation.md","title":"Read handoffs/2026-12-17-dictation.md","at":"2026-12-17T14:00:01Z"}"#,
        #"{"kind":"result","for":"c1t","text":"ok","ok":true,"at":"2026-12-17T14:00:01Z"}"#,
        #"{"kind":"assistant","id":"c1a","text":"Reshiram started the dictation. It is built in pane t32: the B2-1 pixel animation, one button without icons, the card while the keyboard is closed and K1 while it is open.","at":"2026-12-17T14:00:02Z"}"#,
        #"{"kind":"user","id":"c2","text":"<zurafa from=\"t33 zur: reshiram\">finished its turn: Dictation redesign started: t32 on dictation-redesign (B2-1 pixel animation exactly…; see zurafa read t33</zurafa>","at":"2026-12-17T14:00:30Z"}"#,
        #"{"kind":"assistant","id":"c2a","text":"That is Reshiram's start again; nothing new.","at":"2026-12-17T14:00:32Z"}"#,
        #"{"kind":"user","id":"u1","text":"Is the approval card fix through review?","at":"2026-12-17T14:05:00Z"}"#,
        #"{"kind":"assistant","id":"a1","text":"Reshiram is on the second fix; Victini rechecks it next.","at":"2026-12-17T14:05:40Z"}"#,
        #"{"kind":"user","id":"u2","text":"<zurafa from=\"captain reshiram\">P8 fix 2 is in: 0d9ba01 on rs-approval-chat, not pushed. The keyboard now belongs to one specific prompt; if it changes, the card lets go and focus returns to the message box.</zurafa>\n<zurafa from=\"t6 zur: reshiram\">finished its turn: The second chat card fix is in…</zurafa>\n<zurafa from=\"captain victini\">Recheck of 0d9ba01: OK. The chat card's keyboard is now tied to one prompt on both the Mac and the web.</zurafa>\n<zurafa from=\"t45 fix-paste\">48 tests pass</zurafa>\n<zurafa from=\"t7 zur: reshiram\">is blocked (permission); see zurafa read t7</zurafa>\n<zurafa from=\"t9 zur: latias\">hit an error: xcodebuild failed (exit 65); see zurafa read t9</zurafa>","at":"2026-12-17T14:09:00Z"}"#,
        #"{"kind":"assistant","id":"a2","text":"Both are done: the fix is in and Victini says OK. Want me to merge it?","at":"2026-12-17T14:09:20Z"}"#,
        #"{"kind":"user","id":"u3","text":"@/var/folders/tk/T/zurafa-paste-1797929543616962000.png Ich würde gerne das Design der Agenten Nachrichten bearbeiten.","at":"2026-12-17T14:10:00Z"}"#,
        #"{"kind":"user","id":"u4","text":"@/var/folders/tk/T/zurafa-paste-0-gone.png\nUnd das hier von letzter Woche","at":"2026-12-17T14:11:00Z"}"#,
        #"{"kind":"user","id":"u5","text":"@/var/folders/tk/T/zurafa-paste-2-logo.png\nDas Logo, freigestellt","at":"2026-12-17T14:12:00Z"}"#,
    ]

    var body: some View {
        var log = ChatLog()
        log.add(Self.lines.map { Data($0.utf8) })
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(log.turns(live: false)) {
                        PhoneTurn(turn: $0, name: "giratina", program: .claude, live: false, record: nil, dir: nil,
                                  opened: UserDefaults.standard.bool(forKey: "sampleOpen") ? true : nil)
                    }
                }
                .padding()
            }
            // `-sampleBottom YES`: the newest messages, as a chat opens.
            .defaultScrollAnchor(UserDefaults.standard.bool(forKey: "sampleBottom") ? .bottom : .top)
            .navigationTitle("giratina").navigationBarTitleDisplayMode(.inline)
        }
        .modifier(MacLook())
        .onAppear {
            // The screenshot sent in u3, as the phone keeps its own copy; u4's is gone.
            PhoneShots.remember("/var/folders/tk/T/zurafa-paste-1797929543616962000.png", UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400)).image { c in
                UIColor(red: 0.13, green: 0.16, blue: 0.24, alpha: 1).setFill(); c.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
                UIColor(white: 1, alpha: 0.18).setFill(); UIBezierPath(roundedRect: CGRect(x: 40, y: 36, width: 520, height: 44), cornerRadius: 12).fill()
                let card = UIBezierPath(roundedRect: CGRect(x: 40, y: 120, width: 400, height: 150), cornerRadius: 20)
                UIColor(red: 0.95, green: 0.52, blue: 0.23, alpha: 0.18).setFill(); card.fill()
                UIColor(red: 0.95, green: 0.52, blue: 0.23, alpha: 1).setStroke(); card.lineWidth = 4; card.stroke()
            })
            // u5's: a transparent PNG, which shows on the bubble.
            let clear = UIGraphicsImageRendererFormat()
            clear.opaque = false
            PhoneShots.remember("/var/folders/tk/T/zurafa-paste-2-logo.png", UIGraphicsImageRenderer(size: CGSize(width: 400, height: 280), format: clear).image { _ in
                UIColor(red: 0.95, green: 0.52, blue: 0.23, alpha: 1).setFill(); UIBezierPath(ovalIn: CGRect(x: 60, y: 40, width: 200, height: 200)).fill()
                UIColor(red: 0.27, green: 0.65, blue: 0.35, alpha: 1).setFill(); UIBezierPath(roundedRect: CGRect(x: 180, y: 90, width: 170, height: 120), cornerRadius: 24).fill()
            })
            let dir = UserDefaults.standard.string(forKey: "samplePhotos")
            PhoneCaptains.shared.preview([("giratina", "owl", "purple"), ("reshiram", "penguin", "orange"), ("victini", "cat", "red"), ("latias", "slime", "green")].map { name, avatar, color in
                var fields: [String: Any] = ["name": name, "pane": "t1", "status": "done", "message": "", "agent": "claude", "cwd": "/", "dir": "/", "digest": "", "crew": [] as [Any],
                                             "pixel": ["avatar": avatar, "color": color]]
                if let data = dir.flatMap({ FileManager.default.contents(atPath: "\($0)/\(name).jpg") }) { fields["avatar"] = data.base64EncodedString() }
                return try! JSONDecoder().decode(Captain.self, from: JSONSerialization.data(withJSONObject: fields))
            })
        }
    }
}
#endif

extension PhoneTurn {
    /// "giratina · Report from 🐧 reshiram · 2s +1 report": the face of the agent whose note started the turn. The sender's
    /// name gives way first, then the head; the tail (duration) and the badge never shrink.
    func foldLine(_ title: (head: String, from: String?, tail: String), badge: String?) -> some View {
        HStack(spacing: 6) {
            Text(title.head).layoutPriority(1)
            if let from = title.from {
                HStack(spacing: 0) {
                    NoteFace(name: from, pixel: captains.zur(from)?.pixel).frame(width: 16, height: 16).padding(.trailing, 6)
                    Text(from)
                    Text(title.tail).fixedSize()
                }
            }
            if let badge {
                Text(badge).font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Color.primary.opacity(0.1), in: Capsule()).fixedSize()
            }
        }
    }
}

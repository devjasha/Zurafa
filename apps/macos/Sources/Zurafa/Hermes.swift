import AgentChat
import Network
import SwiftUI
import UniformTypeIdentifiers

// Experimental: a chat with the user's Hermes Agent (Nous Research). The daemon talks to Hermes and keeps
// the API key; this file is the whole Mac side, so removing the feature starts here.

/// What the Hermes panel's main area shows: a chat, a scheduled task, or one of the tasks' runs.
enum HermesItem: Hashable { case chat(String), job(String), run(String) }

/// ⇧⌘H: the Hermes chat beside the panes, read from the daemon like a remote pane's chat, laid out like a Zur's:
/// a header with its status, a sidebar of chats and scheduled tasks, and the route under the composer.
/// Tasks are read only: Zurafa shows them, Hermes makes them when asked in the chat.
struct HermesChat: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.openWindow) private var openWindow
    /// Its own feed, not `PaneFeed.of`: `PaneFeed.keep` stops feeds whose pane is gone, and Hermes has no pane.
    @StateObject private var feed: PaneFeed
    @State private var draft = ""
    /// Image files going with the next message; the daemon reads them, so they stay paths on this Mac.
    @State private var images: [URL] = []
    @State private var problem: String?
    @State private var pinned = true
    /// A task or a run instead of the chat; nil shows the chat.
    @State private var shown: HermesItem?
    @State private var jobs: [HermesJob] = []
    @State private var runs: [HermesRun] = []
    @State private var version: String?
    @State private var host: String?
    /// Why the last task read failed; its list stays.
    @State private var jobsProblem: String?
    @State private var info = false
    /// A marked date or place clicked in an answer (`ThinksAlong.marked`).
    @State private var mark: (kind: String, text: String, at: Date?)?
    @AppStorage("hermesSidebar") private var sidebar = true
    @FocusState private var composing: Bool

    /// The shots pass a feed whose `read` answers with fake data: every request goes through it.
    @MainActor init(feed: PaneFeed? = nil, shown: HermesItem? = nil) {
        _feed = StateObject(wrappedValue: feed ?? PaneFeed())
        _shown = State(initialValue: shown)
    }

    var body: some View {
        let name = feed.name ?? "Hermes"
        let route = Self.route(host: host, version: version)
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    IconButton(symbol: "sidebar.left", help: sidebar ? "Seitenleiste ausblenden" : "Seitenleiste einblenden") {
                        withAnimation(.easeOut(duration: 0.15)) { sidebar.toggle() }
                    }
                    PixelAvatarView(avatar: feed.avatar, color: feed.color).frame(width: 22, height: 22)
                    (Text(name).font(.system(size: 13, weight: .semibold))
                        + Text(" · \(Self.status(busy: feed.busy, problems: [feed.problem, problem, jobsProblem]))").font(.system(size: 13)).foregroundStyle(.secondary))
                        .lineLimit(1).truncationMode(.tail)
                    if let pill = HermesTasks.pill(jobs, german: true) {
                        Button {
                            withAnimation(.easeOut(duration: 0.15)) { sidebar = true }
                            let first = HermesTasks.groups(jobs).active.first ?? HermesTasks.groups(jobs).paused.first
                            Task { @MainActor in withAnimation { proxy.scrollTo(first.map { HermesItem.job($0.id) }, anchor: .top) } }
                        } label: {
                            Text(pill).font(.caption).lineLimit(1)
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .background(.quaternary.opacity(0.6), in: Capsule()).contentShape(Capsule())
                        }
                        .buttonStyle(.plain).fixedSize()
                        .help("Geplante Aufgaben von \(name)")
                    }
                    Spacer(minLength: 0)
                    IconButton(symbol: "info.circle", help: "Über diesen Chat") { info.toggle() }
                        .popover(isPresented: $info, arrowEdge: .bottom) { HermesInfo(route: route, name: name) }
                    IconButton(symbol: "xmark", help: "\(name) schließen (⇧⌘H)") { ws.hermesOpen = false }
                }
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 8).frame(height: 44)
                Divider().opacity(0.35)
                HStack(spacing: 0) {
                    if sidebar {
                        sidebarList.frame(width: 220)
                        Divider().opacity(0.35)
                    }
                    main(name, route: route).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let dropped = urls.filter { NSImage(contentsOf: $0) != nil }
            images += dropped
            return !dropped.isEmpty
        }
        .onAppear {
            if let chat = ws.hermesChat { feed.show(chat: chat, pane: "hermes") } else { feed.start(remotePane: "hermes") }
            composing = true
        }
        // The busy light and notifications open a chat through `ws.hermesChat`, and read it to know which one shows.
        .onChange(of: feed.chat) { _, chat in ws.hermesChat = chat }
        .onChange(of: ws.hermesChat) { _, chat in
            if let chat, chat != feed.chat { feed.show(chat: chat, pane: "hermes") }
            if chat != nil { shown = nil }
        }
        .onDisappear { feed.stop() }
        .task {
            // Without url or key this only reads the config: the footer names Hermes' host.
            if let reply = try? await feed.read(["type": .string("ui.hermes.config")]) { host = Self.hostLabel(reply.url) }
            while !Task.isCancelled {
                await readJobs()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// "New Chat", then the chats, the scheduled tasks (active, then paused) and the runs no task claims.
    private var sidebarList: some View {
        let groups = HermesTasks.groups(jobs)
        let loose = runs.filter { HermesTasks.origin(of: $0, in: jobs) == nil && HermesTasks.earlier(of: $0, in: jobs) == nil }
        return VStack(alignment: .leading, spacing: 0) {
            Button(action: newChat) {
                Label("New Chat", systemImage: "square.and.pencil").frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(Theme.ink)
            .padding(.horizontal, 18).padding(.top, 10).padding(.bottom, 4)
            List {
                Section("Chats") {
                    ForEach(feed.chats) { chat in
                        row(.chat(chat.id)) { HermesChatRow(chat: chat) { close(chat.id) } }
                    }
                }
                Section("Scheduled") {
                    ForEach(groups.active + groups.paused) { job in
                        row(.job(job.id)) { HermesJobRow(job: job) }.id(HermesItem.job(job.id))
                    }
                    if jobs.isEmpty {
                        Text("Ask Hermes in the chat to schedule a task.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !loose.isEmpty {
                    Section("Unassigned runs") {
                        ForEach(loose) { run in
                            row(.run(run.id)) { HermesRunRow(run: run) }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
    }

    /// A sidebar row that shows its chat, task or run, highlighted while shown (a task also while one of its runs is).
    private func row(_ item: HermesItem, @ViewBuilder _ label: () -> some View) -> some View {
        var current = shown ?? feed.chat.map(HermesItem.chat)
        if case .run(let id)? = shown, let run = runs.first(where: { $0.id == id }), let job = HermesTasks.origin(of: run, in: jobs) ?? HermesTasks.earlier(of: run, in: jobs) { current = .job(job.id) }
        let on = item == current
        return label()
            .contentShape(Rectangle())
            .onTapGesture {
                if case .chat(let chat) = item {
                    shown = nil
                    if chat != feed.chat { feed.show(chat: chat, pane: "hermes") }
                } else {
                    shown = item
                }
            }
            .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            .listRowBackground(on ? RoundedRectangle(cornerRadius: 6).fill(Theme.ink.opacity(0.08)).padding(.horizontal, 8) : nil)
    }

    @ViewBuilder private func main(_ name: String, route: String) -> some View {
        let meta = ChatAgent(PaneMeta(title: name, thread: AgentThread(agent: "hermes", session: ""), customName: name))
        if case .job(let id)? = shown, let job = jobs.first(where: { $0.id == id }) {
            HermesTaskDetail(job: job, runs: runs.filter { HermesTasks.origin(of: $0, in: jobs) == job },
                             earlier: runs.filter { HermesTasks.earlier(of: $0, in: jobs) == job }, agent: name,
                             open: { shown = .run($0.id) }, back: { shown = nil })
        } else if case .run(let id)? = shown, let run = runs.first(where: { $0.id == id }) {
            let job = HermesTasks.origin(of: run, in: jobs) ?? HermesTasks.earlier(of: run, in: jobs)
            HermesRunView(run: run, job: job, provenance: HermesTasks.provenance(of: run, in: jobs), agent: meta, read: feed.read, open: { _ = ws.openPreview($0, from: "hermes") },
                          back: { shown = job.map { .job($0.id) } })
                .id(run.id)
                .environment(\.pixelAvatar, (feed.avatar ?? "", feed.color ?? ""))
        } else {
            chat(name, meta: meta, route: route)
        }
    }

    private func chat(_ name: String, meta: ChatAgent, route: String) -> some View {
        let turns = feed.turns(live: feed.busy)
        return VStack(spacing: 0) {
            if let problem = feed.problem ?? problem {
                VStack(alignment: .leading, spacing: 8) {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).font(.callout)
                    Button("Hermes-Einstellungen öffnen…") {
                        UserDefaults.standard.set(SettingsPane.hermes.rawValue, forKey: SettingsView.paneKey)
                        openWindow(id: "settings")
                    }
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }
            ChatList(turns: turns.indices.map { i in
                         TurnView(turn: turns[i], agent: meta, live: feed.busy && i == turns.count - 1, last: i == turns.count - 1)
                     },
                     earlier: nil, feed: feed, open: { _ = ws.openPreview($0, from: "hermes") }, pinned: $pinned)
                .environment(\.pixelAvatar, (feed.avatar ?? "", feed.color ?? ""))
                .environment(\.chatLanguage, .german)
                // Boxes tick, the right click offers more, dates and places are marked: every message it sends shows in the chat.
                .environment(\.thinksAlong, ThinksAlong(send: { await say($0) }, compose: { draft = $0; composing = true }))
                .environment(\.openURL, OpenURLAction { url in
                    if let m = ThinksAlong.mark(url) { mark = m; return .handled }
                    return .systemAction
                })
                .confirmationDialog(mark?.text ?? "", isPresented: Binding(get: { mark != nil }, set: { if !$0 { mark = nil } }), titleVisibility: .visible) {
                    if let m = mark {
                        if m.kind == "date", let at = m.at { Button("Im Kalender eintragen…") { Self.addToCalendar(m.text, at: at) } }
                        if m.kind == "place", let url = URL(string: "https://maps.apple.com/?q=" + (m.text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")) {
                            Button("In Karten öffnen") { NSWorkspace.shared.open(url) }
                        }
                        Button("Hermes fragen") { draft = "Erzähl mir mehr zu „\(m.text)“"; composing = true }
                        Button("Kopieren") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(m.text, forType: .string) }
                    }
                }
            VStack(spacing: 0) {
                // Hermes' suggestions for its last answer: gone while the user types or once anything newer came.
                if !feed.busy, draft.isEmpty, let answer = turns.last?.answer, answer.id == feed.log.items.last?.id,
                   !answer.replies.isEmpty || answer.draft {
                    ReplyBar(replies: answer.replies, draft: answer.draft ? ThinksAlong.draft(in: answer.text) : nil) { text in Task { await say(text) } }
                        .padding(.bottom, 6)
                }
                Composer(draft: $draft, placeholder: "Nachricht an \(name)…", focus: $composing, attached: $images, send: send) {
                    IconButton(symbol: "photo.badge.plus", help: "Bilder anhängen") { pickImages() }
                }
                HStack {
                    Text(route).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    if feed.busy { ProgressView().controlSize(.small) }
                }
                .padding(.horizontal, 4).frame(height: 24)
            }
            .padding(.horizontal, 12).padding(.top, 4).padding(.bottom, 6)
        }
    }

    /// "Direct · stuart-1 · Hermes 0.23.1": the daemon on this Mac talks to Hermes itself.
    static func route(host: String?, version: String?) -> String {
        ["Direkt", host, version.map { "Hermes \($0)" }].compactMap { $0 }.joined(separator: " · ")
    }

    /// The first label of the server's name, "stuart-1" for https://stuart-1.tail1234.ts.net:8642; an address stays whole.
    static func hostLabel(_ url: String?) -> String? {
        guard let host = url.flatMap({ URLComponents(string: $0.trimmingCharacters(in: .whitespaces))?.host }), !host.isEmpty else { return nil }
        if host.contains(":") || host.allSatisfy({ $0.isNumber || $0 == "." }) { return host }
        return host.split(separator: ".").first.map(String.init)
    }

    /// "nicht erreichbar" when the chat or the task list failed for want of Hermes (the daemon's "Hermes unter … nicht
    /// erreichbar", "Hermes ist nicht verbunden…", an older daemon's English, or no daemon), else whether Hermes is answering.
    static func status(busy: Bool, problems: [String?]) -> String {
        let away = ["nicht erreichbar", "nicht verbunden", "Cannot reach", "not connected"]
        if problems.contains(where: { p in away.contains { p?.localizedCaseInsensitiveContains($0) == true } }) {
            return "nicht erreichbar"
        }
        return busy ? "antwortet" : "bereit"
    }

    /// The tasks, their runs and Hermes' version; a failure keeps the last list.
    private func readJobs() async {
        do {
            let reply = try await feed.read(["type": .string("ui.hermes.jobs")])
            jobs = HermesTasks.jobs(Self.plain(reply.jobs))
            runs = HermesTasks.runs(Self.plain(reply.runs))
            if let v = reply.version { version = v }
            jobsProblem = nil
        } catch {
            jobsProblem = error.localizedDescription
        }
    }

    /// The daemon's JSON as Foundation objects, which the shared task rules read.
    static func plain(_ values: [JSONValue]?) -> Any? {
        values.flatMap { try? JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = images
        guard !text.isEmpty || !files.isEmpty, !feed.busy else { return }
        draft = ""
        images = []
        pinned = true
        var request: [String: JSONValue] = ["type": .string("ui.hermes.send"), "text": .string(text)]
        if let chat = feed.chat { request["chat"] = .string(chat) }
        if !files.isEmpty { request["images"] = .array(files.map { .string($0.path) }) }
        Task {
            do {
                _ = try await feed.read(request)
                problem = nil
            } catch {
                problem = error.localizedDescription
                if draft.isEmpty { draft = text }
                if images.isEmpty { images = files }
            }
        }
    }

    /// A message from a suggestion, a ticked box or Nochmal: sent as if typed, so it shows in the chat.
    private func say(_ text: String) async -> Bool {
        guard !feed.busy else { problem = "Hermes antwortet noch"; return false }
        pinned = true
        var request: [String: JSONValue] = ["type": .string("ui.hermes.send"), "text": .string(text)]
        if let chat = feed.chat { request["chat"] = .string(chat) }
        do { _ = try await feed.read(request); problem = nil; return true } catch { problem = error.localizedDescription; return false }
    }

    /// A marked date to the calendar: an .ics file Calendar opens and asks about (the Mac has no event sheet for apps);
    /// nothing is saved unless the user adds it there.
    static func addToCalendar(_ title: String, at: Date) {
        let f = DateFormatter()
        (f.dateFormat, f.timeZone, f.locale) = ("yyyyMMdd'T'HHmmss'Z'", TimeZone(identifier: "UTC"), Locale(identifier: "en_US_POSIX"))
        let clean = ThinksAlong.clean(title, max: 200).replacingOccurrences(of: ",", with: "\\,").replacingOccurrences(of: ";", with: "\\;")
        let ics = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Zurafa//Hermes//DE", "BEGIN:VEVENT", "UID:\(UUID().uuidString)", "DTSTAMP:\(f.string(from: .now))",
                   "DTSTART:\(f.string(from: at))", "DTEND:\(f.string(from: at.addingTimeInterval(3600)))", "SUMMARY:\(clean)", "END:VEVENT", "END:VCALENDAR"].joined(separator: "\r\n")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("zurafa-hermes-\(UUID().uuidString.prefix(8)).ics")
        guard (try? ics.write(to: url, atomically: true, encoding: .utf8)) != nil else { return }
        NSWorkspace.shared.open(url)
    }

    /// Only the image types Hermes takes; the daemon still checks them and their size.
    private func pickImages() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.png, .jpeg, .gif, .webP]
        if panel.runModal() == .OK { images += panel.urls }
    }

    private func newChat() {
        Task {
            do {
                let reply = try await feed.read(["type": .string("ui.hermes.new")])
                shown = nil
                feed.show(chat: reply.chat, pane: "hermes")
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    /// Forgets the chat, showing its neighbour when it was the one shown.
    private func close(_ chat: String) {
        Task {
            do {
                _ = try await feed.read(["type": .string("ui.hermes.close"), "chat": .string(chat)])
                let i = feed.chats.firstIndex { $0.id == chat }
                feed.chats.removeAll { $0.id == chat }
                if chat == feed.chat {
                    let next = i.flatMap { feed.chats.indices.contains($0) ? feed.chats[$0] : feed.chats.last }
                    feed.show(chat: next?.id, pane: "hermes")
                }
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

extension HermesJob.Health {
    var color: Color {
        switch self { case .ok: .green; case .error: .red; case .paused: .gray; case .waiting: .secondary }
    }
    var text: String {
        switch self { case .ok: "OK"; case .error: "Failing"; case .paused: "Paused"; case .waiting: "Not run yet" }
    }
}

/// A chat in the sidebar: its title, a spinner while Hermes answers, close on hover (which only hides it in Zurafa).
private struct HermesChatRow: View {
    let chat: HermesChatTab
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Text(chat.title).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            if chat.busy { Spinner().frame(width: 11, height: 11) }
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .medium)).frame(width: 14, height: 14).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(.secondary).help("Close Chat")
            .opacity(hovering ? 1 : 0)
        }
        .onHover { hovering = $0 }
        .help(chat.title)
    }
}

/// A task in the sidebar: its health as a dot, its name, and when it runs next (or that it is paused).
private struct HermesJobRow: View {
    let job: HermesJob
    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(job.health.color).frame(width: 7, height: 7)
            Text(job.name).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            Text(job.paused ? "Paused" : job.next.map { HermesTasks.clock($0) } ?? job.schedule)
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .opacity(job.paused ? 0.6 : 1)
        .help("\(job.name): \(job.health.text)")
        .accessibilityLabel("\(job.name), \(job.health.text)")
    }
}

private struct HermesRunRow: View {
    let run: HermesRun
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "clock").font(.caption).foregroundStyle(.secondary)
            Text(run.title).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            if let started = run.started { Text(HermesTasks.clock(started)).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
        }
        .help(run.title)
    }
}

/// A scheduled task, read only: when, what, where its answer goes, how it fares, and the runs probably its own.
struct HermesTaskDetail: View {
    let job: HermesJob, runs: [HermesRun]
    /// Older runs whose title holds the task's exact name (HermesTasks.earlier).
    var earlier: [HermesRun] = []
    /// What the user calls their Hermes.
    let agent: String
    let open: (HermesRun) -> Void, back: () -> Void
    @State private var more = false

    var body: some View {
        let long = job.prompt.count > 240 || job.prompt.filter { $0 == "\n" }.count >= 4
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: back) { Label("Chat", systemImage: "chevron.left") }.buttonStyle(.borderless)
                Text(job.name).font(.headline).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).frame(height: 36)
            Form {
                Section("When") {
                    Text([job.schedule.isEmpty ? "No schedule" : job.schedule, job.timezone].compactMap { $0 }.joined(separator: " · "))
                }
                Section("What") {
                    Text(job.prompt.isEmpty ? "No prompt" : job.prompt).lineLimit(more ? nil : 4).textSelection(.enabled)
                    if long { Button(more ? "Less" : "More") { more.toggle() }.buttonStyle(.link) }
                }
                Section("Target") { Text(job.target ?? "Kept in Hermes") }
                Section("Status") {
                    LabeledContent("State", value: job.health.text)
                    LabeledContent("Last run", value: job.last.map { HermesTasks.clock($0) } ?? "Never")
                    if !job.paused, let next = job.next { LabeledContent("Next run", value: HermesTasks.clock(next)) }
                    if job.streak > 0 { LabeledContent("Failed in a row", value: job.streak == 1 ? "Once" : "\(job.streak) times") }
                    if let error = job.error, !error.isEmpty {
                        LabeledContent("Last error") { Text(error).textSelection(.enabled) }
                    }
                }
                Section {
                    if runs.isEmpty { Text("No runs found.").foregroundStyle(.secondary) }
                    ForEach(runs) { runRow($0, note: "probably from \(job.name)") }
                } header: {
                    Text("Recent runs")
                } footer: {
                    Text("Read only. To change, pause or remove this task, ask \(agent) in the chat.")
                }
                if !earlier.isEmpty {
                    Section("Earlier runs") { ForEach(earlier.prefix(20)) { runRow($0, note: "earlier run of \(job.name)") } }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
    }
}

extension HermesTaskDetail {
    fileprivate func runRow(_ run: HermesRun, note: String) -> some View {
        Button { open(run) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(run.title).lineLimit(1)
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if let started = run.started { Text(HermesTasks.clock(started)).foregroundStyle(.secondary) }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A run of a task as a chat that can't be answered, marked as such, with the task it probably came from.
struct HermesRunView: View {
    let run: HermesRun, job: HermesJob?
    /// "Wohl von X", "Früherer Lauf von X" or "Keiner Aufgabe zugeordnet".
    let provenance: String
    let agent: ChatAgent
    let read: ([String: JSONValue]) async throws -> Msg
    let open: (String) -> Void, back: () -> Void
    @StateObject private var feed = ChatFeed()
    @State private var pinned = true
    /// The answer's zurafa-widget block, folded under "Widget data" instead of raw JSON in the chat.
    @State private var widget: String?
    /// Its zurafa-live block, folded under "Daten der Live-Aktivität" the same way.
    @State private var live: String?

    var body: some View {
        let turns = feed.turns(live: false)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: back) { Label(job?.name ?? "Chat", systemImage: "chevron.left") }.buttonStyle(.borderless)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).frame(height: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text("⏰ Geplanter Lauf · nur lesen").font(.callout.weight(.semibold))
                Text([provenance, run.started.map { HermesTasks.clock($0) }]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 14).padding(.bottom, 6)
            if let problem = feed.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).font(.callout)
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach([("Widget data", widget), ("Daten der Live-Aktivität", live)], id: \.0) { title, block in
                if let block {
                    DisclosureGroup(title) {
                        ScrollView { Text(block).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            .frame(maxHeight: 120)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 16).padding(.bottom, 6)
                }
            }
            ChatList(turns: turns.indices.map { i in TurnView(turn: turns[i], agent: agent, live: false, last: i == turns.count - 1) },
                     earlier: nil, feed: feed, open: open, pinned: $pinned)
        }
        .task {
            do {
                let (lines, widget, live) = HermesTasks.runLines(try await read(["type": .string("ui.hermes.run"), "session": .string(run.id)]).lines ?? [])
                feed.publish(lines)
                (self.widget, self.live) = (widget, live)
            } catch {
                feed.problem = error.localizedDescription
            }
        }
    }
}

/// ⓘ: how this chat reaches Hermes, that tasks are Hermes' own, and the block that makes a task's answer a card on the iPhone.
struct HermesInfo: View {
    let route: String, name: String
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(route).font(.headline)
            Text("Scheduled tasks are read only here. To create, change or remove one, ask \(name) in the chat.")
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            Text(LocalizedStringKey(HermesTasks.widgetHelp)).fixedSize(horizontal: false, vertical: true)
            Text(HermesTasks.widgetExample).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            Button("Copy Example") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(HermesTasks.widgetExample, forType: .string)
            }
        }
        .font(.callout)
        .padding(14).frame(width: 380)
    }
}

/// The top bar's light for Hermes: its avatar, bobbing while it answers; opens the chat it answers in.
/// Hidden until Hermes is set up.
struct HermesIndicator: View {
    @EnvironmentObject var ws: Workspace
    var body: some View {
        if let hermes = ws.hermes, hermes.hasKey == true {
            let name = hermes.name ?? "Hermes", busy = hermes.working?.first
            Button {
                if let busy { ws.openHermes(chat: busy) } else { ws.hermesOpen.toggle() }
            } label: {
                WorkingAvatar(avatar: hermes.avatar, color: hermes.color, working: busy != nil)
                    .frame(width: 18, height: 18).frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(busy == nil ? "\(name) (⇧⌘H)" : "\(name) is working")
            .accessibilityLabel(busy == nil ? name : "\(name) is working")
        }
    }
}

/// Settings → Hermes: where the daemon finds Hermes' API server and the key it signs in with.
struct HermesPane: View {
    @State private var url = "http://127.0.0.1:8642"
    @State private var key = ""
    @State private var name = ""
    @State private var avatar = ""
    @State private var color = ""
    @State private var status: Msg?
    @State private var error: String?
    @State private var connecting = false
    @State private var control: Msg?

    var body: some View {
        let agent = status?.name ?? "Hermes"
        Form {
            Section {
                TextField("Name", text: $name, prompt: Text("Hermes"))
                LabeledContent("Avatar") {
                    // A pick saves at once, without Connect.
                    PixelAvatarPicker(avatar: Binding(get: { avatar }, set: { avatar = $0; look() }),
                                      color: Binding(get: { color }, set: { color = $0; look() }))
                }
                TextField("Server URL", text: $url)
                if Self.unencrypted(url) {
                    Label("This address is not encrypted: others on the network could read your API key and messages. Use https, or Hermes' Tailscale address.", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary)
                }
                SecureField("API Key", text: $key, prompt: Text(status?.hasKey == true ? "In the Keychain" : "API_SERVER_KEY"))
                if let failed = status?.keychain {
                    // The daemon's text says what to do: allow Zurafa in the Keychain, or that the file still holds the key.
                    Label(failed, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary)
                }
                LabeledContent {
                    Button("Connect") { Task { await config(save: true) } }
                        .disabled(connecting || url.trimmingCharacters(in: .whitespaces).isEmpty)
                } label: {
                    Group {
                        if connecting { Text("Connecting…") }
                        else if let error { Text(error) }
                        else if status?.connected == true { Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                        else if let failed = status?.error { Text(failed) }
                        else if status != nil { Text("Not connected") }
                    }
                    .font(.callout).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Enable Hermes' API server (API_SERVER_ENABLED=true and API_SERVER_KEY in ~/.hermes/.env), then run `hermes gateway`. Open the chat with ⇧⌘H. The key stays in this Mac's Keychain; your iPhone can take it in its Settings → Hermes to talk to Hermes without this Mac. The name and avatar are how Zurafa shows your agent, on this Mac and your iPhone. Experimental.")
            }
            Section {
                Toggle("Let \(agent) see and control Zurafa", isOn: Binding(get: { control?.enabled == true }, set: { on in Task { await setControl(["enabled": .bool(on)]) } }))
                if control?.enabled == true, let token = control?.token {
                    let url = control?.url ?? "https://YOUR-ZURAFA-ADDRESS/mcp"
                    LabeledContent {
                        copyButton(url, help: "Copy URL").disabled(control?.url == nil)
                    } label: {
                        Text("Endpoint")
                        Text(control?.url ?? "Turn on Serve over Tailscale to get an address.").textSelection(.enabled)
                    }
                    LabeledContent {
                        copyButton(token, help: "Copy Token")
                        Button("New Token") { Task { await setControl(["new_token": .bool(true)]) } }
                    } label: {
                        Text("Token")
                        Text(token).monospaced().textSelection(.enabled)
                    }
                    let yaml = "mcp_servers:\n  zurafa:\n    url: \"\(url)\"\n    headers:\n      Authorization: \"Bearer \(token)\""
                    LabeledContent {
                        copyButton(yaml, help: "Copy Config")
                    } label: {
                        Text("Add to ~/.hermes/config.yaml")
                        Text(yaml).monospaced().textSelection(.enabled)
                    }
                }
            } footer: {
                Text("\(agent) can list your terminals, read them, type into them, and open, rename and close tabs and panes, without asking each time. It reaches this Mac over Tailscale, so Settings → Server → Serve over Tailscale must be on. A new token locks out the old one.")
            }
        }
        .task {
            await config(save: false)
            await setControl([:])
        }
    }

    private func copyButton(_ text: String, help: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        } label: { Image(systemName: "doc.on.doc") }
            .help(help)
    }

    /// Changes Hermes' control of Zurafa (nothing, to only read it): `enabled`, `new_token`.
    private func setControl(_ change: [String: JSONValue]) async {
        do {
            control = try await DaemonClient.shared.request(change.merging(["type": .string("ui.hermes.control")]) { $1 })
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Plain http to anything but this Mac or a Tailscale device (100.64.0.0/10, *.ts.net).
    static func unencrypted(_ url: String) -> Bool {
        guard let parts = URLComponents(string: url.trimmingCharacters(in: .whitespaces)), parts.scheme?.lowercased() == "http",
              let host = parts.host?.lowercased(), !host.isEmpty else { return false }
        if host == "localhost" || host == "[::1]" || host.hasSuffix(".ts.net") || host.hasPrefix("[fd7a:115c:a1e0:") { return false }
        // Only a literal address counts: 127.evil.com is a name.
        guard let ip = IPv4Address(host), host.split(separator: ".").count == 4 else { return true }
        let b = [UInt8](ip.rawValue)
        return !(b[0] == 127 || (b[0] == 100 && b[1] & 0xC0 == 64))
    }

    /// Without `save` only asks how things stand; with it saves the URL, and the key when one was typed.
    private func config(save: Bool) async {
        var request: [String: JSONValue] = ["type": .string("ui.hermes.config")]
        if save {
            request["url"] = .string(url.trimmingCharacters(in: .whitespaces))
            if !key.isEmpty { request["key"] = .string(key) }
            request["name"] = .string(name.trimmingCharacters(in: .whitespaces))
        }
        connecting = true
        defer { connecting = false }
        do {
            let reply = try await DaemonClient.shared.request(request)
            status = reply
            error = nil
            if let saved = reply.url, !saved.isEmpty { url = saved }
            if let saved = reply.name { name = saved == "Hermes" ? "" : saved }
            if !save { avatar = PixelAvatar.of(reply.avatar).id; color = reply.color ?? "" }
            if save { key = "" }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func look() {
        let request: [String: JSONValue] = ["type": .string("ui.hermes.config"), "avatar": .string(avatar), "color": .string(color)]
        Task {
            do { _ = try await DaemonClient.shared.request(request) } catch { self.error = error.localizedDescription }
        }
    }
}

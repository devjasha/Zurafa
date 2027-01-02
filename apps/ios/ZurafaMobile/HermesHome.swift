import ActivityKit
import AgentChat
import Network
import SwiftUI
import UserNotifications

/// Which screen the app shows (HermesHomeSwitch) and the start screen's widgets. With a Hermes key on this iPhone and no
/// Mac in reach, the app becomes a Hermes app: its start screen, its chats, its tasks and the cards its tasks leave.
@MainActor final class HermesHome: ObservableObject {
    static let shared = HermesHome()
    static let lastKey = "hermesHomeLast"
    /// "id\ttask\tsession" of each live block started once: a dismissed or changed activity isn't started again by the same run.
    static let liveStartedKey = "hermesLiveStarted"
    /// Set by the opt-out migration for a user who had Hermes set up: "Hermes zeigt jetzt alles", once.
    static let noticeKey = "hermesOptOutNotice"

    @Published private(set) var change: HermesHomeSwitch
    /// Hermes answered its last `/health`.
    @Published private(set) var hermesUp = false
    /// The sessions screen has something open over its list (a pane, a Zur, a sheet): no switching away from it.
    var held = false
    @Published private(set) var sightings: [String: HermesSighting] = [:]
    /// Muted tasks (and migrated "id:<id>"), in the App Group where the notification service extension and the Live
    /// Activity's view check them too (HermesTrust).
    @Published private(set) var muted: [String] = HermesTrust.muted()
    /// false after "Push-Verbindung trennen" (HermesTrust.connected).
    @Published private(set) var connected = HermesTrust.connected()
    @Published private(set) var notice = UserDefaults.standard.bool(forKey: noticeKey)
    /// "Letzte Chats": chat → HermesRecent.Mark, until the chat is opened; and the chats taken off the bar. This iPhone only.
    static let marksKey = "hermesMarks"
    static let barHiddenKey = "hermesBarHidden"
    @Published private(set) var marks = UserDefaults.standard.dictionary(forKey: marksKey) as? [String: String] ?? [:]
    @Published private(set) var barHidden = UserDefaults.standard.stringArray(forKey: barHiddenKey) ?? []
    /// The run that just ended, while the start screen or a chat pushed over it shows (its toast).
    @Published var finished: HermesFinished?
    /// The start screen is up: a run's end in front is its toast, not a banner.
    var dashboard = false
    private var keyboard = false
    private var pathChanged = true

    var mode: HermesHomeMode { change.shown }
    var cards: [HermesCard] { HermesWidgets.board(Array(sightings.values), muted: muted) }
    /// The tasks Hermes' cached runs came from, for ⓘ's "Aufgabe stummschalten…".
    var sightingTasks: [String] { HermesWidgets.sorted(Array(sightings.values)).map { HermesWidgets.name($0.title) } }

    private static var cacheURL: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("hermes-widgets.json") }

    init() {
        let last = HermesHomeMode(rawValue: UserDefaults.standard.string(forKey: Self.lastKey) ?? "") ?? .normal
        change = HermesHomeSwitch(last: last, key: HermesDirect.shared.configured)
        if let data = try? Data(contentsOf: Self.cacheURL), let s = try? JSONDecoder().decode([String: HermesSighting].self, from: data) { sightings = s }
        migrate()
        let center = NotificationCenter.default
        center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { HermesHome.shared.keyboard = true } }
        center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { HermesHome.shared.keyboard = false } }
    }

    /// Once, from approvals to opt-out: declines become mutes, the approval lists go, and a user who had Hermes set up is
    /// told once what changed.
    private func migrate() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: HermesOptOut.doneKey) else { return }
        let ids = ["hermesWidgetsDeclined", "hermesLiveDeclined", "hermesNotifyDeclined"].flatMap { d.stringArray(forKey: $0) ?? [] }
        setMuted(HermesOptOut.mutes(existing: muted, tasks: d.stringArray(forKey: "hermesNotifyDeclinedTasks") ?? [], ids: ids))
        let hadHermes = HermesDirect.shared.configured || !(d.stringArray(forKey: "hermesConnectionCopied") ?? []).isEmpty
        for k in HermesOptOut.oldKeys { d.removeObject(forKey: k) }
        for k in HermesOptOut.oldGroupKeys { HermesTrust.store?.removeObject(forKey: k) }
        if hadHermes { d.set(true, forKey: Self.noticeKey); notice = true }
        d.set(true, forKey: HermesOptOut.doneKey)
    }

    func dismissNotice() {
        notice = false
        UserDefaults.standard.set(false, forKey: Self.noticeKey)
    }

    /// While the app is in front: Hermes' health at once, then every 30 s and on network changes; the switch each second.
    /// The Mac is tried again too, as the sessions screen does, so its return can raise the banner.
    func run() async {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { _ in Task { @MainActor in HermesHome.shared.pathChanged = true } }
        monitor.start(queue: .main)
        defer { monitor.cancel() }
        var checked = Date.distantPast
        pathChanged = true
        while !Task.isCancelled {
            if pathChanged || Date().timeIntervalSince(checked) >= 30 {
                (pathChanged, checked) = (false, Date())
                if HermesDirect.shared.configured { hermesUp = await HermesDirect.shared.health() != nil }
                if mode != .normal, MacClient.shared.state != .connected, MacClient.shared.state != .connecting { MacClient.shared.resume() }
            }
            evaluate()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func evaluate() {
        var next = change
        next.update(mac: MacClient.shared.state == .connected, hermes: hermesUp, key: HermesDirect.shared.configured, held: held || keyboard, now: Date())
        if next != change { change = next }
        UserDefaults.standard.set(next.saved.rawValue, forKey: Self.lastKey)
    }

    func openZurafa() {
        change.openZurafa()
        UserDefaults.standard.set(HomeSide.mac.rawValue, forKey: HomeSide.key)
        UserDefaults.standard.set(change.saved.rawValue, forKey: Self.lastKey)
    }

    // MARK: Widgets

    /// Reads each run not read yet, once: its widget, if any (only the newest 20, newest first).
    func refreshWidgets(_ runs: [HermesRun]) async {
        #if DEBUG
        if HermesDirect.shared.isSample { return }
        #endif
        guard HermesDirect.shared.configured else { return }
        for run in runs.prefix(20) where sightings[run.id]?.live == nil {
            guard let messages = try? await HermesDirect.shared.messages(run.id) else { continue }
            // HermesTasks.runs keeps only sessions that say source=cron.
            sightings[run.id] = HermesSighting(session: run.id, title: run.title, started: run.started, found: HermesWidgets.found(messages: messages, source: "cron"),
                                               live: HermesLives.found(messages: messages, source: "cron", started: run.started))
        }
        // shortcut: keeps the runs Hermes still lists, or the last 60 offline; enough for eight cards.
        let listed = Set(runs.map(\.id))
        if !listed.isEmpty { sightings = sightings.filter { listed.contains($0.key) } }
        try? JSONEncoder().encode(sightings).write(to: Self.cacheURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        await syncLive()
    }

    // MARK: Opt-out: mute and disconnect

    /// Mutes a task (or an "id:<id>"): its notifications turn neutral and silent, its Live Activities end, its widgets leave.
    /// Also from a notification's "Aufgabe stummschalten" with the app in the background: removes that task's delivered ones.
    func mute(_ entry: String) async {
        guard !entry.isEmpty, !muted.contains(entry) else { return }
        setMuted(muted + [entry])
        let center = UNUserNotificationCenter.current()
        let theirs = await center.deliveredNotifications().filter { HermesNotify.task($0.request.content.userInfo) == entry }.map(\.request.identifier)
        center.removeDeliveredNotifications(withIdentifiers: theirs)
        await syncLive()
    }

    func unmute(_ entry: String) {
        setMuted(muted.filter { $0 != entry })
        Task { await syncLive() }
    }

    private func setMuted(_ list: [String]) {
        muted = list
        HermesTrust.store?.set(list, forKey: HermesTrust.mutedKey)
    }

    /// "Push-Verbindung trennen": nothing from Hermes' pushes shows any more (the extension and the Live Activity's view check it;
    /// the handles themselves can't be revoked), running Hermes Live Activities end. Copying the connection again reconnects.
    func disconnect() async {
        setConnected(false)
        HermesConnection.shared.forget()
        for a in Activity<HermesLiveAttributes>.activities { await a.end(nil, dismissalPolicy: .immediate) }
    }

    func setConnected(_ on: Bool) {
        connected = on
        HermesTrust.store?.set(on, forKey: HermesTrust.connectedKey)
    }

    /// A Hermes Live Activity on this iPhone (started by Hermes through the relay) that doesn't show: muted, or the
    /// connection cut. Its view already shows nothing from the block; here it ends.
    func checkPushed(_ a: Activity<HermesLiveAttributes>) async {
        guard !connected || HermesTrust.isMuted(task: a.attributes.task, id: a.attributes.id, in: muted) else { return }
        await a.end(nil, dismissalPolicy: .immediate)
    }

    /// A tap on a Hermes notification: the Hermes start screen from now on, when it can show anything (a key here).
    func showHermes() {
        if HermesDirect.shared.configured { UserDefaults.standard.set(HomeSide.hermes.rawValue, forKey: HomeSide.key) }
    }

    /// While the app is open (iOS starts a Live Activity only then): starts each block not muted once per run between its
    /// start and end, moves a running one to a newer run's block, and ends what is muted, cut off or over.
    func syncLive(now: Date = Date()) async {
        let due = connected ? HermesLives.due(Array(sightings.values), muted: muted, now: now) : []
        var started = UserDefaults.standard.stringArray(forKey: Self.liveStartedKey) ?? []
        for a in Activity<HermesLiveAttributes>.activities {
            let pair = [a.attributes.id, a.attributes.task]
            if !connected || HermesTrust.isMuted(task: pair[1], id: pair[0], in: muted) {
                await a.end(nil, dismissalPolicy: .immediate)
            } else if a.content.state.end <= now, !due.contains(where: { [$0.live.id, $0.task] == pair }) {
                // Over: its ended look stays five minutes.
                await a.end(ActivityContent(state: a.content.state, staleDate: a.content.state.end), dismissalPolicy: .after(max(now, a.content.state.end).addingTimeInterval(300)))
            }
        }
        for d in due {
            let key = [d.live.id, d.task, d.session].joined(separator: "\t")
            guard !started.contains(key) else { continue }
            let content = ActivityContent(state: d.live, staleDate: d.live.end)
            if let running = Activity<HermesLiveAttributes>.activities.first(where: { $0.attributes.id == d.live.id && $0.attributes.task == d.task }) {
                await running.update(content)
            } else if (try? Activity.request(attributes: HermesLiveAttributes(id: d.live.id, task: d.task), content: content, pushType: nil)) == nil {
                continue
            }
            started.append(key)
        }
        UserDefaults.standard.set(Array(started.suffix(100)), forKey: Self.liveStartedKey)
    }

    // MARK: "Letzte Chats"

    /// A run ended in `chat`: marked until opened, unless it is on screen; back on the bar if it was taken off.
    func ended(_ chat: String, failed: Bool, onScreen: Bool) {
        guard !onScreen else { return seen(chat) }
        marks[chat] = (failed ? HermesRecent.Mark.failed : .new).rawValue
        barHidden.removeAll { $0 == chat }
        saveRecent()
    }

    func toast(_ f: HermesFinished) { if dashboard { finished = f } }

    /// Texts sent from the start screen whose send hasn't returned ("id\ttext"): a killed app puts them back in the field.
    static let unsentKey = "hermesDashboardUnsent"
    private var unsentChecked = false

    func sending(_ id: String, _ text: String?) {
        var all = (UserDefaults.standard.stringArray(forKey: Self.unsentKey) ?? []).filter { !$0.hasPrefix(id + "\t") }
        if let text { all.append(id + "\t" + text) }
        UserDefaults.standard.set(all, forKey: Self.unsentKey)
    }

    /// Once per launch: what a killed app left unsent, in order. Later calls see this launch's own sends, still going.
    func leftover() -> String? {
        guard !unsentChecked else { return nil }
        unsentChecked = true
        let all = UserDefaults.standard.stringArray(forKey: Self.unsentKey) ?? []
        UserDefaults.standard.removeObject(forKey: Self.unsentKey)
        let texts = all.compactMap { $0.split(separator: "\t", maxSplits: 1).dropFirst().first.map(String.init) }
        return texts.isEmpty ? nil : texts.joined(separator: "\n\n")
    }

    /// Opened, or "Als gelesen".
    func seen(_ chat: String?) {
        guard let chat, marks[chat] != nil else { return }
        marks[chat] = nil
        saveRecent()
    }

    func hideFromBar(_ chat: String) {
        barHidden = Array((barHidden + [chat]).suffix(100))
        saveRecent()
    }

    func mark(_ chat: String) -> HermesRecent.Mark? { marks[chat].flatMap(HermesRecent.Mark.init) }

    private func saveRecent() {
        // shortcut: marks of chats closed elsewhere stay; a few bytes each, cut at 200.
        if marks.count > 200 { marks = Dictionary(uniqueKeysWithValues: marks.prefix(200).map { ($0.key, $0.value) }) }
        UserDefaults.standard.set(marks, forKey: Self.marksKey)
        UserDefaults.standard.set(barHidden, forKey: Self.barHiddenKey)
    }

    #if DEBUG
    /// For screenshots without Hermes: `-sampleLive FILE`, a JSON list of {"task", "block", "allowed"?}, starts each block as
    /// a Live Activity here and mutes the tasks with "allowed": false.
    static func sampleLive(_ file: String) async {
        guard let data = FileManager.default.contents(atPath: file), let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return print("sampleLive: unreadable") }
        for a in Activity<HermesLiveAttributes>.activities { await a.end(nil, dismissalPolicy: .immediate) }
        var muted: [String] = []
        for item in list {
            guard let task = item["task"] as? String, let block = item["block"], let json = try? JSONSerialization.data(withJSONObject: block),
                  case .live(let l) = HermesLives.parse(String(decoding: json, as: UTF8.self)) else { print("sampleLive: skipped \(item)"); continue }
            if item["allowed"] as? Bool == false { muted.append(task) }
            do { _ = try Activity.request(attributes: HermesLiveAttributes(id: l.id, task: task), content: ActivityContent(state: l, staleDate: l.end), pushType: nil) }
            catch { print("sampleLive: \(error)") }
        }
        HermesTrust.store?.set(muted, forKey: HermesTrust.mutedKey)
    }

    /// `-sampleMuted YES`: two muted tasks, one migrated id.
    func previewMuted() { setMuted(["Sendungsverfolgung", "Werbung prüfen", "id:bank"]) }

    /// `-sampleHermes root…`: the sample cards, with the Mac's way of choosing the screen left as it is.
    func previewCards() { sightings = HermesSamples.sightings }

    func preview(_ mode: HermesHomeMode, macBack: Bool) {
        var s = HermesHomeSwitch(last: mode, key: true)
        if macBack { s.update(mac: true, hermes: true, key: true, held: false, now: Date()) }
        (change, hermesUp, sightings) = (s, mode == .hermes, HermesSamples.sightings)
    }
    #endif
}

/// A run that ended, for the start screen's toast.
struct HermesFinished: Equatable {
    let chat: String
    let title: String
    let text: String
    let failed: Bool
    var id = UUID()
}

/// The Hermes start screen: the app when only Hermes answers (greyed out from the cache when nothing does). Title, the
/// two connections, the task pill, Hermes' widgets and a composer; Zurs, panes and the team are left out, not listed as errors.
struct HermesHomeScreen: View {
    enum Route: Hashable { case chat(String?), chats, tasks }
    @ObservedObject private var home = HermesHome.shared
    @ObservedObject private var tasks = HermesTasksFeed.shared
    @ObservedObject private var mac = MacClient.shared
    @ObservedObject private var connection = HermesConnection.shared
    @ObservedObject private var direct = HermesDirect.shared
    @AppStorage(HermesButton.nameKey) private var name = "Hermes"
    @AppStorage(HermesButton.avatarKey) private var avatar = ""
    @AppStorage(HermesButton.colorKey) private var color = ""
    @AppStorage("draft.hermes") private var draft = ""
    @AppStorage(HomeSide.key) private var side = HomeSide.mac
    @FocusState private var composing: Bool
    @State private var path: [Route] = []
    @State private var chats: [HermesChatTab] = []
    @State private var info = false
    @State private var settings = false
    /// "Senden an": the chat picked and when (HermesRecent.target); none is a chat of its own.
    @State private var pickedChat: String?
    @State private var pickedAt: Date?
    /// The last background send: the next waits for it.
    @State private var sending: Task<Void, Never>?
    /// The chat last sent to, outlined in the bar.
    @State private var hot: String?
    @State private var problem: String?
    @Environment(\.scenePhase) private var phase

    private var offline: Bool { home.mode == .offline }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        PixelAvatarView(avatar: avatar, color: color).frame(width: 44, height: 44)
                        Text(name).font(.largeTitle.bold()).lineLimit(1)
                        Spacer(minLength: 0)
                        Button("Chats", systemImage: "line.3.horizontal") { path.append(.chats) }
                            .labelStyle(.iconOnly).font(.title2).buttonStyle(.plain)
                    }
                    HStack(spacing: 8) {
                        chip(name, on: !offline && home.hermesUp)
                        chip("Mac", on: mac.state == .connected)
                        Spacer(minLength: 0)
                    }
                    HermesTaskPill { path.append(.tasks) }
                    recent
                    if connection.status == .recopy {
                        Button { info = true } label: {
                            Label("Token geändert · Hermes-Verbindung neu kopieren", systemImage: "exclamationmark.arrow.circlepath").font(.footnote)
                        }
                        .tint(.orange)
                    }
                    HermesWidgetGrid(cards: home.cards, ask: { draft = $0; composing = true })
                    if home.cards.isEmpty {
                        Text("Cards from Hermes' scheduled tasks show here. Tap ⓘ to see how to ask Hermes for one.")
                            .font(.footnote).foregroundStyle(.secondary).padding(.top, 8)
                    }
                }
                .padding(.horizontal, 16).padding(.top, 8)
                // Room under the last card: its Erlauben stays clear of the composer and "Senden an".
                .padding(.bottom, bar.isEmpty ? 80 : 120)
                .saturation(offline ? 0 : 1).opacity(offline ? 0.55 : 1)
            }
            // `-sampleBottom YES`: shots of the last cards.
            .defaultScrollAnchor(UserDefaults.standard.bool(forKey: "sampleBottom") ? .bottom : .top)
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await reload() }
            .safeAreaInset(edge: .top) { banner }
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    if let problem { Text(problem).font(.footnote).foregroundStyle(.red).padding(.horizontal, 10) }
                    if !bar.isEmpty { targets }
                    // Sends in the background: no chat opens (send()).
                    PhoneComposer(draft: $draft, focus: $composing, placeholder: "Nachricht an \(name)…", pane: HermesDirect.pane, caption: tasks.route,
                                  send: send) { EmptyView() }
                }
                .disabled(offline)
                .padding(.horizontal, 12).padding(.bottom, 8)
            }
            .toolbar {
                // Opened from the sessions' Hermes button (the Mac in reach): the way back to them.
                if home.mode == .normal {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { side = .mac } label: { HStack(spacing: 4) { Image(systemName: "chevron.backward"); Text(verbatim: "Mac") } }
                            .accessibilityLabel("Back to Mac sessions")
                    }
                    if #available(iOS 26, *) { ToolbarSpacer(.fixed, placement: .topBarLeading) }
                }
                ToolbarItem(placement: .topBarLeading) { Button("Settings", systemImage: "gearshape") { settings = true } }
                ToolbarItem(placement: .topBarTrailing) { Button("About Hermes", systemImage: "info.circle") { info = true } }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .chat(let chat): HermesScreen(chat: chat)
                case .chats: HermesChatList(chats: chats, current: nil, pick: { path.append(.chat($0)) }, close: nil)
                    .task { chats = await HermesDirect.shared.chatList() }
                case .tasks: HermesTasksView()
                }
            }
            .sheet(isPresented: $info) { HermesInfo() }
            .sheet(isPresented: $settings) { SettingsView() }
        }
        .overlay(alignment: .top) {
            if let f = home.finished { toast(f).transition(.move(edge: .top).combined(with: .opacity)) }
        }
        .animation(.snappy, value: home.finished)
        // Gone after 4 s (longer with VoiceOver, which reads it out); the bar keeps the mark.
        .task(id: home.finished?.id) {
            guard let f = home.finished else { return }
            AccessibilityNotification.Announcement("\(f.title.isEmpty ? name : f.title): \(f.text)").post()
            try? await Task.sleep(for: .seconds(UIAccessibility.isVoiceOverRunning ? 10 : 4))
            if home.finished?.id == f.id { home.finished = nil }
        }
        #if DEBUG
        // `-hermesFakeSend "a|chat>b"`: types and sends each right after the other, as quick taps would (shots against
        // `-hermesFake`); "chat>" picks that chat first, as its chip or "Hier antworten" does.
        .task {
            guard let all = UserDefaults.standard.string(forKey: "hermesFakeSend") else { return }
            try? await Task.sleep(for: .seconds(3))
            for item in all.split(separator: "|").map(String.init) {
                let parts = item.split(separator: ">", maxSplits: 1).map(String.init)
                if parts.count == 2 { pick(parts[0]) }
                draft = parts.last ?? ""
                send()
            }
            // `-hermesFakeOpen YES`: then opens the chat the last one went to, as a tap on the bar does.
            await sending?.value
            if UserDefaults.standard.bool(forKey: "hermesFakeOpen"), let hot { open(hot) }
        }
        #endif
        .onAppear { home.dashboard = true }
        .onDisappear { home.dashboard = false; home.finished = nil }
        .task(id: phase) { if phase == .active { await reload() } }
        // The app was killed while sends from here were going: their text is back, and may have gone already.
        .task {
            guard let text = home.leftover() else { return }
            draft = draft.isEmpty ? text : text + "\n\n" + draft
            problem = "Vielleicht nicht gesendet, wieder im Feld: sieh im Chat nach, bevor du es nochmal schickst."
        }
        // A run started or ended: the bar's status, and the title Hermes may have given it.
        .task(id: direct.working) { chats = await direct.chatList() }
        // From the "wartet auf Freigabe" notification: ⓘ at the Live Activities, right here.
        // A notification or the busy light opens a chat here too.
        .task(id: mac.hermesOpen) {
            guard mac.hermesOpen else { return }
            mac.hermesOpen = false
            path = [.chat(mac.hermesChat)]
        }
    }

    private func reload() async {
        chats = await direct.chatList()
        await direct.preload(bar.map(\.id))
        await tasks.load()
        await home.refreshWidgets(tasks.runs)
    }

    // MARK: Sent in the background, and "Letzte Chats"

    private var bar: [HermesChatTab] { HermesRecent.bar(chats, hidden: Set(home.barHidden)) }
    private var target: String? { HermesRecent.target(pickedChat, at: pickedAt, now: .now, chats: chats) }
    private func busy(_ c: HermesChatTab) -> Bool { c.busy || direct.working.contains(c.id) || mac.hermes?.working?.contains(c.id) == true }

    private func open(_ chat: String) {
        if hot == chat { hot = nil }
        path.append(.chat(chat))
    }

    /// The field empties and no chat opens: Hermes answers in the background, the bar shows it. Sends go one after the
    /// other (two quick "Neuer Chat" make two chats); one that fails puts its text back, with the line why.
    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let to = target
        draft = ""
        (pickedChat, pickedAt) = (nil, nil)
        // Kept on disk until its send returns: a kill meanwhile loses no text (HermesHome.leftover).
        let id = UUID().uuidString
        home.sending(id, text)
        let before = sending
        sending = Task {
            await before?.value
            defer { home.sending(id, nil) }
            do {
                (hot, problem) = (try await HermesFeed.post(text, to: to), nil)
            } catch {
                problem = error.localizedDescription
                // Typed on meanwhile: that stays, after the text that didn't go.
                draft = draft.isEmpty ? text : text + "\n\n" + draft
                if let to { (pickedChat, pickedAt) = (to, .now) }
            }
            chats = await direct.chatList()
        }
    }

    private func pick(_ chat: String?) { (pickedChat, pickedAt) = (chat, chat == nil ? nil : .now) }

    /// "Senden an": Neuer Chat or one of the newest; a chat Hermes still answers in can't take another message yet.
    private var targets: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text("Senden an").font(.caption).foregroundStyle(.secondary)
                targetChip("Neuer Chat", id: nil, busy: false)
                ForEach(HermesRecent.chips(bar, target: target)) { targetChip($0.title, id: $0.id, busy: busy($0)) }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
        }
        // Cards scroll under it, as under the composer.
        .background(.regularMaterial, in: Capsule())
    }

    private func targetChip(_ title: String, id: String?, busy: Bool) -> some View {
        let on = target == id
        return Button { pick(id) } label: {
            HStack(spacing: 4) {
                if on { Image(systemName: "checkmark") } else if busy { ProgressView().controlSize(.mini) }
                Text(verbatim: title).lineLimit(1)
            }
            .font(.caption).frame(maxWidth: 150)
        }
        .buttonStyle(.bordered).controlSize(.mini).buttonBorderShape(.capsule)
        .tint(on ? .accentColor : .secondary)
        .disabled(busy)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityHint(busy ? "Hermes antwortet dort noch" : "")
    }

    @ViewBuilder private var recent: some View {
        let bar = bar
        if !bar.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Letzte Chats").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("Alle") { path.append(.chats) }.font(.subheadline)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) { ForEach(bar) { recentCard($0) } }
                }
                .scrollClipDisabled()
            }
        }
    }

    private func recentCard(_ c: HermesChatTab) -> some View {
        let busy = busy(c), mark = home.mark(c.id)
        let said = direct.lastAnswer(in: c.id)?.split(whereSeparator: \.isNewline).first.map(String.init)
        return Button { open(c.id) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: c.title).font(.footnote.weight(.semibold)).lineLimit(1)
                Text(verbatim: said ?? " ").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                status(HermesRecent.status(busy: busy, mark: mark), chat: c.id).font(.caption2)
            }
            .frame(width: 132, alignment: .leading).padding(10)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay { if c.id == hot { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.tint, lineWidth: 1.5) } }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Öffnen", systemImage: "bubble.left") { open(c.id) }
            Button("Hier antworten", systemImage: "arrowshape.turn.up.left") { pick(c.id); composing = true }.disabled(busy)
            if mark != nil { Button("Als gelesen", systemImage: "checkmark") { home.seen(c.id) } }
            Button("Aus Leiste entfernen", systemImage: "xmark") { home.hideFromBar(c.id) }
        }
        .accessibilityHint("Öffnet den Chat")
    }

    @ViewBuilder private func status(_ s: HermesRecent.Status, chat: String) -> some View {
        switch s {
        case .working:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("arbeitet")
                if let at = direct.started(chat) { Text(at, style: .timer).monospacedDigit() }
            }
            .foregroundStyle(.tint)
        case .new: Label("Neu", systemImage: "circle.fill").foregroundStyle(.green)
        case .failed: Label("Fehler", systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
        case .none: Text(verbatim: " ")
        }
    }

    private func toast(_ f: HermesFinished) -> some View {
        HStack(spacing: 10) {
            PixelAvatarView(avatar: avatar, color: color).frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: f.title.isEmpty ? name : f.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(verbatim: f.text).font(.caption).foregroundStyle(f.failed ? Color.red : .secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            Button("Öffnen") { home.finished = nil; path = [.chat(f.chat)] }.font(.subheadline.weight(.semibold))
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.2), radius: 10, y: 4)
        .padding(.horizontal, 12).padding(.top, 4)
    }

    @ViewBuilder private var banner: some View {
        if home.change.macBack {
            HStack {
                Label("Your Mac is back", systemImage: "laptopcomputer")
                Spacer()
                Button("Open Zurafa") { home.openZurafa() }.buttonStyle(.borderedProminent).controlSize(.small)
            }
            .font(.footnote).padding(.horizontal, 16).padding(.vertical, 8).background(.tint.opacity(0.12))
        } else if offline {
            VStack(spacing: 2) {
                Label(HermesRules.unreachableText, systemImage: "wifi.exclamationmark")
                if let at = tasks.at { Text("As of \(HermesTasks.clock(at))").foregroundStyle(.secondary) }
            }
            .font(.footnote).frame(maxWidth: .infinity).padding(.vertical, 8).background(.yellow.opacity(0.18))
        }
    }

    private func chip(_ title: String, on: Bool) -> some View {
        HStack(spacing: 5) {
            Circle().fill(on ? Color.green : Color.clear).overlay(Circle().strokeBorder(on ? Color.green : Color.secondary, lineWidth: 1.5)).frame(width: 8, height: 8)
            Text(title).font(.subheadline)
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(Color(uiColor: .secondarySystemFill), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(on ? "reachable" : "not reachable")")
    }
}

/// The cards: numbers and progress two to a row, lists, notes and questions across.
struct HermesWidgetGrid: View {
    let cards: [HermesCard]
    let ask: (String) -> Void
    var body: some View {
        VStack(spacing: 10) {
            ForEach(Self.rows(cards), id: \.first!.id) { row in
                HStack(alignment: .top, spacing: 10) { ForEach(row) { HermesCardView(card: $0, ask: ask) } }
            }
        }
    }

    static func rows(_ cards: [HermesCard]) -> [[HermesCard]] {
        var rows: [[HermesCard]] = []
        for c in cards {
            if Self.small(c), let last = rows.last, last.count == 1, Self.small(last[0]) { rows[rows.count - 1].append(c) } else { rows.append([c]) }
        }
        return rows
    }

    private static func small(_ c: HermesCard) -> Bool {
        if case .widget(let w, _, _) = c { return w.kind == .stat || w.kind == .progress }
        return false
    }
}

/// One card. A widget's text is plain (`verbatim`): nothing in it is a link or Markdown. A tap puts its `ask` into the
/// composer, shown whole; it is never sent by itself.
struct HermesCardView: View {
    let card: HermesCard
    let ask: (String) -> Void
    /// In a run chat: shown, not tapped, not removed.
    var preview = false
    @ObservedObject private var home = HermesHome.shared

    var body: some View {
        switch card {
        case .widget(let w, let s, let stale):
            let tint = w.tint.map { Color(hex: UInt32(PixelAvatar.rgb($0))) } ?? .accentColor
            Button { if let a = w.ask { ask(a) } } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(verbatim: w.title).font(.caption.weight(.semibold)).foregroundStyle(tint).lineLimit(1)
                        Spacer(minLength: 0)
                        if stale { Text("stale").font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 5).background(Color(uiColor: .tertiarySystemFill), in: Capsule()) }
                        else if let at = s.started { Text(HermesTasks.clock(at)).font(.caption2).foregroundStyle(.secondary) }
                    }
                    content(w, tint: tint)
                    if let c = w.caption { Text(verbatim: c).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(alignment: .leading) { Capsule().fill(tint).frame(width: 3).padding(.vertical, 10) }
                .opacity(stale ? 0.7 : 1)
            }
            .buttonStyle(.plain)
            .disabled(preview)
            .contextMenu {
                if !preview {
                    if let a = w.ask { Button("Ask: \(a)", systemImage: "text.bubble") { ask(a) } }
                    Button { Task { await home.mute(HermesWidgets.name(s.title)) } } label: { Label { Text(verbatim: "Aufgabe stummschalten") } icon: { Image(systemName: "bell.slash") } }
                }
            }
            .accessibilityHint(w.ask.map { "Puts “\($0)” into the message box" } ?? "")
        case .unreadable(let s):
            Label { VStack(alignment: .leading) { Text("Widget couldn't be read"); Text(verbatim: s.title).font(.caption).foregroundStyle(.secondary) } } icon: { Image(systemName: "exclamationmark.triangle") }
                .font(.footnote).frame(maxWidth: .infinity, alignment: .leading).padding(12)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    @ViewBuilder private func content(_ w: HermesWidget, tint: Color) -> some View {
        switch w.kind {
        case .stat: Text(verbatim: w.value ?? "").font(.title.bold()).foregroundStyle(Self.color(w.state) ?? .primary).lineLimit(1).minimumScaleFactor(0.6)
        case .progress:
            ProgressView(value: w.progress ?? 0).tint(tint)
            Text("\(Int(((w.progress ?? 0) * 100).rounded())) %").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        case .note: Text(verbatim: w.text ?? "").font(.callout)
        case .list:
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(w.items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Circle().fill(Self.color(item.state) ?? .secondary.opacity(0.5)).frame(width: 6, height: 6)
                        Text(verbatim: item.text).font(.callout).lineLimit(2)
                    }
                }
            }
        }
    }

    static func color(_ state: String?) -> Color? { ["ok": Color.green, "warn": .orange, "error": .red][state ?? ""] }
}

/// ⓘ: how Hermes is reached, and how to ask it for a card on the start screen.
struct HermesInfo: View {
    @ObservedObject private var tasks = HermesTasksFeed.shared
    @ObservedObject private var home = HermesHome.shared
    @ObservedObject private var direct = HermesDirect.shared
    @AppStorage(HermesButton.nameKey) private var name = "Hermes"
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack { ScrollViewReader { scroll in
            Form {
                Section {
                    LabeledContent("Route", value: tasks.route)
                    if direct.configured { LabeledContent("Status", value: direct.unreachable == nil && home.hermesUp ? "Reachable" : "Not reachable") }
                    NavigationLink("Hermes Settings") { HermesSettings() }
                } footer: {
                    Text("\(name)'s memory and tasks live in Hermes. Zurafa reads its tasks and runs; to change a task, ask \(name) in the chat.")
                }
                HermesConnectionSection()
                Section {
                    ForEach(home.muted, id: \.self) { entry in
                        Label { Text(verbatim: entry.hasPrefix("id:") ? "„\(entry.dropFirst(3))“ (id)" : entry) } icon: { Image(systemName: "bell.slash") }
                            .swipeActions { Button { home.unmute(entry) } label: { Text(verbatim: "Einschalten") }.tint(.green) }
                    }
                    if home.muted.isEmpty { Text(verbatim: "Nichts stummgeschaltet.").foregroundStyle(.secondary) }
                    let more = unmutedTasks
                    if !more.isEmpty {
                        Menu {
                            ForEach(more, id: \.self) { t in Button(t) { Task { await home.mute(t) } } }
                        } label: { Label { Text(verbatim: "Aufgabe stummschalten…") } icon: { Image(systemName: "bell.slash") } }
                    }
                } header: { Text(verbatim: "Stummgeschaltet").id("muted") } footer: {
                    Text(verbatim: "Was \(name) über die Hermes-Verbindung schickt, zeigt das iPhone sofort: Mitteilungen, Live-Aktivitäten, Widgets. Stummschalten: lange auf eine Mitteilung drücken → „Aufgabe stummschalten“, oder hier; wieder einschalten: wischen. Wird \(name) manipuliert (etwa durch eine Mail oder Webseite), kann es dir beliebige Texte unter „Hermes · <Aufgabe>“ schicken, höchstens 10 pro Stunde und 30 am Tag, Fokus durchbrechend höchstens 3 am Tag. Dann: Push-Verbindung trennen.")
                }
                Section {
                    Text(HermesTasks.widgetHelp)
                    Text(verbatim: HermesTasks.widgetExample).font(.caption.monospaced()).textSelection(.enabled)
                    Button { UIPasteboard.general.string = HermesTasks.widgetExample } label: { Label { Text(verbatim: "Beispiel kopieren") } icon: { Image(systemName: "doc.on.doc") } }
                } header: { Text(verbatim: "Widgets für den Startscreen").id("widgets") } footer: {
                    Text(verbatim: "Typen: stat, list, note, progress. Ein neues Widget erscheint sofort; ein Tipp darauf setzt seine Frage ins Eingabefeld, senden tust du selbst.")
                }
                Section {
                    Text(HermesLives.help)
                    Text(verbatim: HermesLives.example).font(.caption.monospaced()).textSelection(.enabled)
                    Button { UIPasteboard.general.string = HermesLives.example } label: { Label { Text(verbatim: "Beispiel kopieren") } icon: { Image(systemName: "doc.on.doc") } }
                } header: { Text(verbatim: "Live-Aktivitäten").id("live") } footer: {
                    Text(verbatim: "Typen: reminder, timetable, card. Eine neue erscheint sofort, auch per Push von Hermes.")
                }
            }
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                #if DEBUG
                // `-sampleInfoScroll muted|widgets|live`: shots further down.
                if let to = UserDefaults.standard.string(forKey: "sampleInfoScroll") { try? await Task.sleep(for: .seconds(1)); scroll.scrollTo(to, anchor: UnitPoint(x: 0.5, y: 0.12)) }
                #endif
            }
        } }
    }

    /// Tasks to mute from here: Hermes' jobs and the tasks its runs came from, not muted yet.
    private var unmutedTasks: [String] {
        var out: [String] = []
        for t in tasks.jobs.map({ HermesWidgets.name($0.name) }) + home.sightingTasks where !t.isEmpty && !home.muted.contains(t) && !out.contains(t) { out.append(t) }
        return out
    }
}

struct HermesChatList: View {
    let chats: [HermesChatTab]
    let current: String?
    /// nil: a new chat.
    let pick: (String?) -> Void
    /// Hides a chat (its session stays in Hermes); nil offers no closing.
    let close: ((String) -> Void)?
    var body: some View {
        List {
            Button("New Chat", systemImage: "square.and.pencil") { pick(nil) }
            Section("Chats") {
                ForEach(chats) { chat in
                    Button { pick(chat.id) } label: {
                        HStack {
                            Label(chat.title, systemImage: chat.busy ? "ellipsis.bubble" : "bubble.left").foregroundStyle(Color.primary)
                            Spacer()
                            if chat.id == current { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                    }
                    .swipeActions { if let close { Button("Close", role: .destructive) { close(chat.id) } } }
                }
            }
        }
        .navigationTitle("Chats")
        .navigationBarTitleDisplayMode(.inline)
    }
}

#if DEBUG
/// Made-up tasks, runs and cards for the samples and shots: no Hermes, no Mac.
enum HermesSamples {
    static let now = Date()
    static func iso(_ hoursFromNow: Double) -> String { ISO8601DateFormatter().string(from: now.addingTimeInterval(hoursFromNow * 3600)) }
    static var jobs: Any {
        ["jobs": [
            ["id": "j1", "name": "Mails today", "prompt": "Sum up today's mail: what is important, what can wait. End with a zurafa-widget list block.", "schedule_display": "daily 07:00",
             "timezone": "Europe/Berlin", "enabled": true, "state": "scheduled", "next_run_at": iso(20), "last_run_at": iso(-4), "last_status": "ok", "deliver": "telegram:1",
             "latest_execution": ["status": "ok", "started_at": iso(-4)]],
            ["id": "j2", "name": "Server check", "prompt": "Check the backup and the disks.", "schedule_display": "every 6 h", "enabled": true, "state": "scheduled",
             "next_run_at": iso(2), "last_run_at": iso(-4.1), "last_status": "error", "last_error": "Backup failed: disk full", "failure_streak": 2],
            ["id": "j3", "name": "Running plan", "schedule_display": "Mon 09:00", "enabled": true, "state": "scheduled", "next_run_at": iso(100), "last_run_at": iso(-70), "last_status": "ok"],
            ["id": "j4", "name": "Weekly report", "schedule_display": "Fri 17:00", "enabled": false, "state": "paused"],
        ]]
    }
    static var runs: Any {
        ["data": [
            ["id": "r1", "source": "cron", "title": "Mails today", "started_at": iso(-4)],
            ["id": "r2", "source": "cron", "title": "Server check", "started_at": iso(-4.1)],
            ["id": "r3", "source": "cron", "title": "Inbox digest", "started_at": iso(-6)],
            ["id": "r4", "source": "cron", "title": "Mails today", "started_at": iso(-28)],
        ]]
    }
    static let messages: [String: Any] = ["r1": ["data": [
        ["role": "user", "content": "Sum up today's mail."],
        ["role": "assistant", "content": "3 important mails: an invoice due 5 Jan, a meeting moved to Friday, a parcel tomorrow. The rest are 14 newsletters.\n```zurafa-widget\n{\"v\":1,\"id\":\"mails\",\"type\":\"list\",\"title\":\"Mails today\",\"items\":[{\"text\":\"Invoice due 5 Jan\",\"state\":\"warn\"},{\"text\":\"Meeting moved to Friday\",\"state\":\"ok\"},{\"text\":\"Parcel arrives tomorrow\"}],\"caption\":\"14 newsletters, nothing urgent\",\"tint\":\"orange\",\"ask\":\"Show me the invoice\"}\n```"],
    ]]]
    static var sightings: [String: HermesSighting] {
        let w = { (session: String, title: String, hours: Double, json: String) in
            (session, HermesSighting(session: session, title: title, started: now.addingTimeInterval(-hours * 3600), found: HermesWidgets.parse(json)))
        }
        return Dictionary(uniqueKeysWithValues: [
            w("r1", "Mails today", 4, #"{"v":1,"id":"mails","type":"list","title":"Mails today","items":[{"text":"Invoice due 5 Jan","state":"warn"},{"text":"Meeting moved to Friday","state":"ok"},{"text":"Parcel arrives tomorrow"}],"caption":"14 newsletters, nothing urgent","tint":"orange","ask":"Show me the invoice"}"#),
            w("r2", "Server check", 4.1, #"{"v":1,"id":"server","type":"stat","title":"Server","value":"1 error","state":"error","caption":"Backup failed","tint":"red","ask":"Why did the backup fail?"}"#),
            w("r5", "Running plan", 70, #"{"v":1,"id":"runs","type":"progress","title":"Running · week","value":0.6,"caption":"3 of 5 runs","tint":"green"}"#),
            w("r6", "Note", 50, #"{"v":1,"id":"note","type":"note","title":"Reminder","text":"Renew the passport before March.","tint":"blue"}"#),
            w("r3", "Inbox digest", 6, #"{"v":1,"id":"digest","type":"stat","title":"Inbox digest","value":"12"}"#),
        ])
    }
}
#endif

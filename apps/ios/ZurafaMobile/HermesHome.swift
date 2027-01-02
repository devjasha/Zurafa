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
    static let addedKey = "hermesWidgetsAdded"
    static let declinedKey = "hermesWidgetsDeclined"
    static let liveDeclinedKey = "hermesLiveDeclined"
    /// "id\ttask\tsession" of each live block started once: a dismissed or changed activity isn't started again by the same run.
    static let liveStartedKey = "hermesLiveStarted"
    /// Live Activities Hermes started through the relay for a pair not allowed (ended at once): their "Allow?" cards.
    static let pushedKey = "hermesLivePushed"
    /// Tasks declined. The ids declined before approvals were per task (`hermesNotifyDeclined`) expire: they name no task,
    /// and asking again shows nothing until allowed.
    static let notifyDeclinedKey = "hermesNotifyDeclinedTasks"
    /// Pairs whose ending said so in a notification, and when (HermesPushed.notice).
    static let noticedKey = "hermesLiveNoticed"
    static let noticeTimesKey = "hermesLiveNoticeTimes"

    @Published private(set) var change: HermesHomeSwitch
    /// Hermes answered its last `/health`.
    @Published private(set) var hermesUp = false
    /// The sessions screen has something open over its list (a pane, a Zur, a sheet): no switching away from it.
    var held = false
    @Published private(set) var sightings: [String: HermesSighting] = [:]
    /// Ids the user added, in the order added, with the task's name then (no secrets: UserDefaults).
    @Published private(set) var added: [[String]] = UserDefaults.standard.array(forKey: addedKey) as? [[String]] ?? []
    @Published private(set) var declined: [String] = UserDefaults.standard.stringArray(forKey: declinedKey) ?? []
    /// Live activities allowed, as [id, task]: in the App Group, where the Lock Screen's view checks them too.
    @Published private(set) var liveAdded: [[String]] = HermesLiveApproval.store?.array(forKey: HermesLiveApproval.key) as? [[String]] ?? []
    @Published private(set) var liveDeclined: [String] = UserDefaults.standard.stringArray(forKey: liveDeclinedKey) ?? []
    @Published private(set) var pushed: [String: HermesSighting] =
        (UserDefaults.standard.data(forKey: pushedKey)).flatMap { try? JSONDecoder().decode([String: HermesSighting].self, from: $0) } ?? [:]
    /// Tasks whose notifications are allowed: in the App Group, where the notification service extension checks them.
    @Published private(set) var notifyTasks: [String] = HermesNotify.tasks()
    @Published private(set) var notifyDeclined: [String] = UserDefaults.standard.stringArray(forKey: notifyDeclinedKey) ?? []
    /// [id, task, title] the extension met without an approval; read again whenever the start screen shows.
    @Published private(set) var notifyUnasked: [[String]] = HermesNotify.unasked()
    /// The "wartet auf Freigabe" notification was tapped: the Hermes screen opens ⓘ at the Live Activities.
    @Published var liveAsksOpen = false
    /// A "nicht freigegeben" notification was tapped: its [id, task, title], asked in a sheet over whatever shows.
    @Published var notifyAsk: [String]?
    private var keyboard = false
    private var pathChanged = true

    var mode: HermesHomeMode { change.shown }
    var cards: [HermesCard] {
        notifyAsks.map { .approveNotify(task: $0[1], title: $0[2]) }
            + HermesWidgets.board(Array(sightings.values) + pushed.values, added: added, declined: Set(declined), liveAdded: liveAdded, liveDeclined: Set(liveDeclined))
    }

    /// The widget and Live Activity asks still open, all of them: ⓘ shows them, since the start screen isn't shown with a Mac.
    var asks: [HermesCard] {
        HermesWidgets.asks(Array(sightings.values) + pushed.values, added: added, declined: Set(declined), liveAdded: liveAdded, liveDeclined: Set(liveDeclined))
    }

    /// The notification asks still open, newest first, one per task.
    var notifyAsks: [[String]] {
        let asked = Set(notifyTasks).union(notifyDeclined)
        return notifyUnasked.reversed().filter { $0.count == 3 && !asked.contains($0[1]) }
    }

    private static var cacheURL: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("hermes-widgets.json") }

    init() {
        let last = HermesHomeMode(rawValue: UserDefaults.standard.string(forKey: Self.lastKey) ?? "") ?? .normal
        change = HermesHomeSwitch(last: last, key: HermesDirect.shared.configured)
        // Once: the [id, task] approvals become tasks (HermesNotify.tasks already reads both), the old id declines expire.
        if HermesNotify.store?.object(forKey: HermesNotify.addedKey) != nil {
            HermesNotify.store?.set(notifyTasks, forKey: HermesNotify.tasksKey)
            HermesNotify.store?.removeObject(forKey: HermesNotify.addedKey)
        }
        UserDefaults.standard.removeObject(forKey: "hermesNotifyDeclined")
        if let data = try? Data(contentsOf: Self.cacheURL), let s = try? JSONDecoder().decode([String: HermesSighting].self, from: data) { sightings = s }
        let center = NotificationCenter.default
        center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { HermesHome.shared.keyboard = true } }
        center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { HermesHome.shared.keyboard = false } }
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

    /// Adds a widget (or with `live`, a live activity) for this id from this run's task.
    func add(_ id: String, from s: HermesSighting, live: Bool = false) {
        var list = live ? liveAdded : added
        list.removeAll { $0.first == id }
        // A pushed one names its task exactly (the relay's attributes); a run's title carries dates.
        list.append([id, s.session.hasPrefix("push:") ? s.title : HermesWidgets.name(s.title)])
        // A pushed one ended at once for want of this approval: back now, if it isn't over.
        let again = live ? HermesPushed.catchUp(s, pushed: pushed, declined: Set(liveDeclined), now: Date()) : nil
        if live { forgetPushed(id) }
        save(added: list, declined: live ? liveDeclined : declined, live: live)
        if let again { _ = try? Activity.request(attributes: HermesLiveAttributes(id: id, task: s.title), content: ActivityContent(state: again, staleDate: again.end), pushType: nil) }
        if live { Task { await syncLive() } }
    }

    /// ⓘ's "Job freigeben": allows a Live Activity id from a job before its first push, under the name a run's approval
    /// uses and, when it differs, the job's name as written (a push names its task as the block has it).
    func allowLive(_ id: String, job: String) {
        let id = HermesWidgets.clean(id, 40), task = HermesWidgets.name(job)  // the id as a block's is read
        guard !id.isEmpty, !task.isEmpty else { return }
        forgetPushed(id)
        let pairs = Set([task, job.trimmingCharacters(in: .whitespaces)]).sorted().map { [id, $0] }
        save(added: liveAdded.filter { $0.first != id } + pairs, declined: liveDeclined.filter { $0 != id }, live: true)
    }

    /// Not now, and remove: both take the approval away and ask no more, until ⓘ asks again.
    func decline(_ id: String, live: Bool = false) {
        var declined = live ? liveDeclined : self.declined
        if !declined.contains(id) { declined.append(id) }
        save(added: (live ? liveAdded : added).filter { $0.first != id }, declined: declined, live: live)
        if live { forgetPushed(id); Task { await syncLive() } }
    }

    func askAgain() {
        save(added: added, declined: [], live: false)
        save(added: liveAdded, declined: [], live: true)
        notifyDeclined = []
        UserDefaults.standard.set(notifyDeclined, forKey: Self.notifyDeclinedKey)
    }

    // MARK: Hermes' own pushes (relay kinds hermes-live and hermes-notify)

    /// A Hermes Live Activity on this iPhone that its pair doesn't allow (started by Hermes through the relay): its view
    /// already shows only "nicht freigegeben"; here it ends, and asks once on the start screen.
    func checkPushed(_ a: Activity<HermesLiveAttributes>) async {
        let (id, task) = (a.attributes.id, a.attributes.task)
        guard !liveAdded.contains([id, task]) else { return }
        if !liveDeclined.contains(id) {
            pushed = HermesPushed.keep(pushed, a.content.state, task: task, now: Date())
            savePushed()
        }
        await a.end(nil, dismissalPolicy: .immediate)
        await noticePushed([id, task])
    }

    /// "Wartet auf Freigabe", in the app's own words only: id, task and title come from whoever holds the handle.
    private func noticePushed(_ pair: [String]) async {
        let d = UserDefaults.standard, now = Date()
        let noticed = d.array(forKey: Self.noticedKey) as? [[String]] ?? [], sent = d.array(forKey: Self.noticeTimesKey) as? [Date] ?? []
        guard HermesPushed.notice(pair, noticed: noticed, sent: sent, declined: Set(liveDeclined), now: now) else { return }
        d.set(Array((noticed + [pair]).suffix(50)), forKey: Self.noticedKey)
        d.set(sent.filter { now.timeIntervalSince($0) < 86400 } + [now], forKey: Self.noticeTimesKey)
        let note = UNMutableNotificationContent()
        note.title = "Neue Live-Aktivität von Hermes wartet auf Freigabe"
        note.body = "Tippen, um sie zu erlauben."
        note.categoryIdentifier = "live-ask"
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "hermes-live-ask", content: note, trigger: nil))
    }

    private func forgetPushed(_ id: String) {
        guard pushed.removeValue(forKey: "push:" + id) != nil else { return }
        savePushed()
    }

    private func savePushed() { UserDefaults.standard.set(try? JSONEncoder().encode(pushed), forKey: Self.pushedKey) }

    func readNotifyAsks() { notifyUnasked = HermesNotify.unasked() }

    /// Allows (or with `allow` false, declines) Hermes' notifications from this task.
    func notify(_ task: String, allow: Bool) {
        notifyTasks.removeAll { $0 == task }
        notifyDeclined.removeAll { $0 == task }
        if allow { notifyTasks.append(task) } else { notifyDeclined.append(task) }
        HermesNotify.store?.set(notifyTasks, forKey: HermesNotify.tasksKey)
        UserDefaults.standard.set(notifyDeclined, forKey: Self.notifyDeclinedKey)
    }

    /// Erlauben in the sheet of a tapped "nicht freigegeben": allows the task, and shows again what its grey notifications
    /// held (the newest 3, exactly this task, as the extension draws them now) in place of the grey ones.
    func allowAsked(_ task: String) async {
        notify(task, allow: true)
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications().map { (id: $0.request.identifier, date: $0.date, info: $0.request.content.userInfo) }
        for (id, shown) in HermesNotify.catchUp(delivered, task: task) {
            guard let old = delivered.first(where: { $0.id == id }) else { continue }
            let note = UNMutableNotificationContent()
            (note.title, note.subtitle, note.body, note.categoryIdentifier) = (shown.title, shown.subtitle, shown.body, shown.category)
            note.userInfo = old.info.filter { $0.key as? String != HermesNotify.askKey }
            center.removeDeliveredNotifications(withIdentifiers: [id])
            try? await center.add(UNNotificationRequest(identifier: id + "-allowed", content: note, trigger: nil))
        }
    }

    /// A tap on a Hermes notification: the Hermes start screen from now on, when it can show anything (a key here).
    func showHermes() {
        if HermesDirect.shared.configured { UserDefaults.standard.set(HomeSide.hermes.rawValue, forKey: HomeSide.key) }
    }

    private func save(added: [[String]], declined: [String], live: Bool) {
        if live {
            (liveAdded, liveDeclined) = (added, declined)
            HermesLiveApproval.store?.set(added, forKey: HermesLiveApproval.key)
            UserDefaults.standard.set(declined, forKey: Self.liveDeclinedKey)
        } else {
            (self.added, self.declined) = (added, declined)
            UserDefaults.standard.set(added, forKey: Self.addedKey)
            UserDefaults.standard.set(declined, forKey: Self.declinedKey)
        }
    }

    /// While the app is open (iOS starts a Live Activity only then): starts each allowed block once per run between its
    /// start and end, moves a running one to a newer run's block, and ends what is no longer allowed or is over.
    func syncLive(now: Date = Date()) async {
        let due = HermesLives.due(Array(sightings.values), allowed: liveAdded, now: now)
        var started = UserDefaults.standard.stringArray(forKey: Self.liveStartedKey) ?? []
        for a in Activity<HermesLiveAttributes>.activities {
            let pair = [a.attributes.id, a.attributes.task]
            if !liveAdded.contains(pair) {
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

    #if DEBUG
    /// For screenshots without Hermes: `-sampleLive FILE`, a JSON list of {"task", "block", "allowed"?}, starts each block as
    /// a Live Activity here and sets the App Group's approvals to the allowed ones.
    static func sampleLive(_ file: String) async {
        guard let data = FileManager.default.contents(atPath: file), let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return print("sampleLive: unreadable") }
        for a in Activity<HermesLiveAttributes>.activities { await a.end(nil, dismissalPolicy: .immediate) }
        var allowed: [[String]] = []
        for item in list {
            guard let task = item["task"] as? String, let block = item["block"], let json = try? JSONSerialization.data(withJSONObject: block),
                  case .live(let l) = HermesLives.parse(String(decoding: json, as: UTF8.self)) else { print("sampleLive: skipped \(item)"); continue }
            if item["allowed"] as? Bool ?? true { allowed.append([l.id, task]) }
            do { _ = try Activity.request(attributes: HermesLiveAttributes(id: l.id, task: task), content: ActivityContent(state: l, staleDate: l.end), pushType: nil) }
            catch { print("sampleLive: \(error)") }
        }
        HermesLiveApproval.store?.set(allowed, forKey: HermesLiveApproval.key)
    }

    /// `-sampleHermesAsks YES`: a notification, a widget and a pushed Live Activity waiting for approval, one notification allowed.
    func previewAsks() {
        if sightings.isEmpty { (sightings, added) = (HermesSamples.sightings, HermesSamples.added) }
        HermesNotify.remember(["mails", "Mails heute", "3 wichtige Mails"])
        notifyUnasked = HermesNotify.unasked()
        notify("Termine", allow: true)
        let l = HermesLive(id: "paket", start: Date(), end: Date().addingTimeInterval(3600),
                           body: .card(HermesLiveCard(title: "Paket kommt", symbol: "shippingbox.fill", tint: "orange", lines: ["Zustellung 14–16 Uhr"], value: .steps(3, of: 4))))
        pushed = ["push:paket": HermesSighting(session: "push:paket", title: "Sendungsverfolgung", started: nil, found: .none, live: .live(l))]
    }

    func preview(_ mode: HermesHomeMode, macBack: Bool) {
        var s = HermesHomeSwitch(last: mode, key: true)
        if macBack { s.update(mac: true, hermes: true, key: true, held: false, now: Date()) }
        (change, hermesUp, sightings, added, declined) = (s, mode == .hermes, HermesSamples.sightings, HermesSamples.added, [])
    }
    #endif
}

/// The Hermes start screen: the app when only Hermes answers (greyed out from the cache when nothing does). Title, the
/// two connections, the task pill, Hermes' widgets and a composer; Zurs, panes and the team are left out, not listed as errors.
struct HermesHomeScreen: View {
    enum Route: Hashable { case chat(String?, send: Bool), chats, tasks }
    @ObservedObject private var home = HermesHome.shared
    @ObservedObject private var tasks = HermesTasksFeed.shared
    @ObservedObject private var mac = MacClient.shared
    @ObservedObject private var connection = HermesConnection.shared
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
                // Room under the last card: its Erlauben stays clear of the composer.
                .padding(.bottom, 80)
                .saturation(offline ? 0 : 1).opacity(offline ? 0.55 : 1)
            }
            // `-sampleBottom YES`: shots of the last cards.
            .defaultScrollAnchor(UserDefaults.standard.bool(forKey: "sampleBottom") ? .bottom : .top)
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await reload() }
            .safeAreaInset(edge: .top) { banner }
            .safeAreaInset(edge: .bottom) {
                PhoneComposer(draft: $draft, focus: $composing, placeholder: "Message \(name)…", pane: HermesDirect.pane, caption: tasks.route,
                              send: { path.append(.chat(nil, send: true)) }) { EmptyView() }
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
                case .chat(let chat, let send): HermesScreen(chat: chat, sendDraft: send)
                case .chats: HermesChatList(chats: chats, current: nil, pick: { path.append(.chat($0, send: false)) }, close: nil)
                    .task { chats = await HermesDirect.shared.chatList() }
                case .tasks: HermesTasksView()
                }
            }
            .sheet(isPresented: $info) { HermesInfo() }
            .sheet(isPresented: $settings) { SettingsView() }
        }
        .task(id: phase) { if phase == .active { await reload() } }
        // From the "wartet auf Freigabe" notification: ⓘ at the Live Activities, right here.
        .task(id: home.liveAsksOpen) { if home.liveAsksOpen { info = true } }
        // A notification or the busy light opens a chat here too.
        .task(id: mac.hermesOpen) {
            guard mac.hermesOpen else { return }
            mac.hermesOpen = false
            path = [.chat(mac.hermesChat, send: false)]
        }
    }

    private func reload() async {
        home.readNotifyAsks()
        await tasks.load()
        await home.refreshWidgets(tasks.runs)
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
                    Button("Remove from Start Screen", systemImage: "minus.circle", role: .destructive) { home.decline(w.id) }
                }
            }
            .accessibilityHint(w.ask.map { "Puts “\($0)” into the message box" } ?? "")
        case .approve(let w, let s):
            VStack(alignment: .leading, spacing: 8) {
                (Text(verbatim: "Neues Widget ") + Text(verbatim: "„\(w.title)“").foregroundStyle(.secondary) + Text(verbatim: " von \(s.title)")).font(.subheadline)
                Text(verbatim: "Zum Startscreen hinzufügen?").font(.footnote).foregroundStyle(.secondary)
                HStack {
                    Button("Hinzufügen") { home.add(w.id, from: s) }.buttonStyle(.borderedProminent)
                    Button("Nicht jetzt") { home.decline(w.id) }.buttonStyle(.bordered)
                }
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
        case .approveLive(let l, let s):
            VStack(alignment: .leading, spacing: 8) {
                Label { Text(verbatim: "Neue Live-Aktivität ") + Text(verbatim: "„\(l.title)“").foregroundStyle(.secondary) + Text(verbatim: " von \(s.title)") } icon: { Image(systemName: "platter.filled.bottom.iphone") }.font(.subheadline)
                Text(verbatim: "Auf dem Sperrbildschirm zeigen, solange Zurafa offen ist?").font(.footnote).foregroundStyle(.secondary)
                // Word for word, so a task that differs from the approved job's name shows.
                Text(verbatim: "id „\(l.id)“ · Task „\(s.session.hasPrefix("push:") ? s.title : HermesWidgets.name(s.title))“").font(.caption.monospaced()).foregroundStyle(.secondary)
                HStack {
                    Button { home.add(l.id, from: s, live: true) } label: { Text(verbatim: "Erlauben") }.buttonStyle(.borderedProminent)
                    Button { home.decline(l.id, live: true) } label: { Text(verbatim: "Nicht jetzt") }.buttonStyle(.bordered)
                }
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
        case .approveNotify(let task, let title):
            VStack(alignment: .leading, spacing: 8) {
                // The title comes from the push: quoted and grey, never as the app's own words.
                Label { Text(verbatim: "Neue Mitteilung ") + Text(verbatim: "„\(title)“").foregroundStyle(.secondary) + Text(verbatim: " von \(task)") } icon: { Image(systemName: "bell.badge") }.font(.subheadline)
                Text(verbatim: "Mitteilungen dieser Aufgabe von Hermes zeigen?").font(.footnote).foregroundStyle(.secondary)
                HStack {
                    Button("Erlauben") { home.notify(task, allow: true) }.buttonStyle(.borderedProminent)
                    Button("Nicht jetzt") { home.notify(task, allow: false) }.buttonStyle(.bordered)
                }
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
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
                    ForEach(home.notifyAsks, id: \.self) { ask in
                        VStack(alignment: .leading, spacing: 6) {
                            (Text(verbatim: "„\(ask[2])“").foregroundStyle(.secondary) + Text(verbatim: " von \(ask[1])")).font(.subheadline)
                            HStack {
                                Button("Erlauben") { home.notify(ask[1], allow: true) }.buttonStyle(.borderedProminent)
                                Button("Nicht jetzt") { home.notify(ask[1], allow: false) }.buttonStyle(.bordered)
                            }
                            .controlSize(.small)
                        }
                    }
                    ForEach(home.notifyTasks, id: \.self) { task in
                        Label { Text(verbatim: task) } icon: { Image(systemName: "bell") }
                            .swipeActions { Button("Entfernen", role: .destructive) { home.notify(task, allow: false) } }
                    }
                } header: { Text("Mitteilungen von Hermes") } footer: {
                    Text("Eine Aufgabe schickt sie mit `zurafa-live-send notify`. Eine neue fragt erst; bis dahin zeigt das iPhone nur „Hermes · nicht freigegeben“. Die Freigabe gilt für die ganze Aufgabe: Erlaubte Aufgaben dürfen dir beliebige Texte schicken. Erlaubte stehen hier; zum Entfernen wischen.")
                }
                .onAppear { home.readNotifyAsks() }
                Section {
                    ForEach(home.asks.filter { if case .approve = $0 { true } else { false } }) { HermesCardView(card: $0, ask: { _ in }) }
                    Text(HermesTasks.widgetHelp)
                    Text(verbatim: HermesTasks.widgetExample).font(.caption.monospaced()).textSelection(.enabled)
                    Button { UIPasteboard.general.string = HermesTasks.widgetExample } label: { Label { Text(verbatim: "Beispiel kopieren") } icon: { Image(systemName: "doc.on.doc") } }
                } header: { Text(verbatim: "Widgets für den Startscreen").id("widgets") } footer: {
                    Text(verbatim: "Typen: stat, list, note, progress. Ein neues Widget fragt, bevor es erscheint; ein Tipp darauf setzt seine Frage ins Eingabefeld, senden tust du selbst.")
                }
                Section {
                    ForEach(home.asks.filter { if case .approveLive = $0 { true } else { false } }) { HermesCardView(card: $0, ask: { _ in }) }
                    Text(HermesLives.help)
                    Text(verbatim: HermesLives.example).font(.caption.monospaced()).textSelection(.enabled)
                    Button { UIPasteboard.general.string = HermesLives.example } label: { Label { Text(verbatim: "Beispiel kopieren") } icon: { Image(systemName: "doc.on.doc") } }
                    ForEach(home.liveAdded, id: \.self) { pair in
                        LabeledContent(pair.first ?? "", value: pair.last ?? "")
                            .swipeActions { Button(role: .destructive) { home.decline(pair[0], live: true) } label: { Text(verbatim: "Entfernen") } }
                    }
                    NavigationLink { HermesAllowJob() } label: { Label { Text(verbatim: "Job freigeben") } icon: { Image(systemName: "checkmark.circle") } }
                } header: { Text(verbatim: "Live-Aktivitäten").id("live") } footer: {
                    Text(verbatim: "Typen: reminder, timetable, card. Eine neue fragt, bevor sie erscheint; mit „Job freigeben“ erscheint schon der erste Push. Erlaubte stehen hier; zum Entfernen wischen.")
                }
                if !home.declined.isEmpty || !home.liveDeclined.isEmpty || !home.notifyDeclined.isEmpty {
                    Section { Button("Ask Again About Declined Widgets") { home.askAgain() } }
                }
            }
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            // From the "wartet auf Freigabe" notification: at the Live Activities.
            .task {
                var to: String? = home.liveAsksOpen ? "live" : nil
                home.liveAsksOpen = false
                #if DEBUG
                // `-sampleInfoScroll widgets|live`: shots of the asks further down.
                to = to ?? UserDefaults.standard.string(forKey: "sampleInfoScroll")
                #endif
                if let to { try? await Task.sleep(for: .seconds(1)); scroll.scrollTo(to, anchor: .top) }
            }
        } }
    }
}

/// The sheet a tap on "Hermes · nicht freigegeben" opens, over whatever shows: the task and the first title, in the app
/// only (quoted and grey: both come from the push), Erlauben or Nicht jetzt.
struct HermesNotifyAsk: View {
    let ask: [String]
    @ObservedObject private var home = HermesHome.shared
    @Environment(\.dismiss) private var dismiss
    @State private var declined = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Label { Text(verbatim: "Neue Mitteilungen von der Aufgabe ") + Text(verbatim: "„\(ask[1])“").foregroundStyle(.secondary) } icon: { Image(systemName: "bell.badge") }
                    .font(.headline)
                if !ask[2].isEmpty { Text(verbatim: "Erste: „\(ask[2])“").foregroundStyle(.secondary) }
                Text(verbatim: "Mitteilungen dieser Aufgabe von Hermes zeigen? Die Freigabe gilt für die ganze Aufgabe: Sie darf dir dann beliebige Texte schicken.")
                    .font(.footnote).foregroundStyle(.secondary)
                if declined {
                    Label { Text(verbatim: "Nicht erlaubt. In ⓘ wieder erlaubbar.") } icon: { Image(systemName: "info.circle") }.font(.footnote)
                } else {
                    HStack {
                        Button { Task { await home.allowAsked(ask[1]); dismiss() } } label: { Text(verbatim: "Erlauben") }.buttonStyle(.borderedProminent)
                        Button { home.notify(ask[1], allow: false); declined = true } label: { Text(verbatim: "Nicht jetzt") }.buttonStyle(.bordered)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(20)
            .navigationTitle(Text(verbatim: "Hermes · nicht freigegeben"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium])
    }
}

/// ⓘ → Live-Aktivitäten → "Job freigeben": allows an id from a job before Hermes pushes it the first time.
struct HermesAllowJob: View {
    @ObservedObject private var tasks = HermesTasksFeed.shared
    @Environment(\.dismiss) private var dismiss
    @State private var job = ""
    @State private var id = ""
    private var trimmed: String { id.trimmingCharacters(in: .whitespaces) }
    var body: some View {
        Form {
            Section {
                Picker(selection: $job) { ForEach(tasks.jobs) { Text(verbatim: $0.name).tag($0.name) } } label: { Text(verbatim: "Job") }
                TextField(text: $id) { Text(verbatim: "id aus dem Block, z. B. zahnarzt") }
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            } footer: {
                Text(verbatim: "Hermes sendet sie mit `zurafa-live-send live`, \"id\": „\(trimmed)“ und \"task\": „\(HermesWidgets.name(job))“. Stimmen beide, erscheint schon der erste Push.")
            }
            Button { HermesHome.shared.allowLive(trimmed, job: job); dismiss() } label: { Text(verbatim: "Freigeben") }
                .disabled(job.isEmpty || trimmed.isEmpty)
        }
        .navigationTitle(Text(verbatim: "Job freigeben"))
        .task {
            if tasks.jobs.isEmpty { await tasks.load() }
            if job.isEmpty { job = tasks.jobs.first?.name ?? "" }
        }
    }
}

/// Hermes' chats on their own screen, newest first; New Chat on top.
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
    static let added = [["mails", "Mails today"], ["server", "Server check"], ["runs", "Running plan"], ["note", "Note"]]
}
#endif

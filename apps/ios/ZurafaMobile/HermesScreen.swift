import AgentChat
import EventKit
import EventKitUI
import SwiftUI

/// The Hermes chat (experimental): the daemon talks to the user's Hermes Agent and serves its chat as block `hermes`;
/// with a key on this iPhone, HermesDirect talks to Hermes itself and serves the same lines.
@MainActor final class HermesFeed: ObservableObject {
    @Published var log = ChatLog()
    @Published var busy = false
    /// The daemon's error, e.g. Hermes not set up on the Mac.
    @Published var error: String?
    /// The chat shown; nil shows the newest, which the first read names. The Mac may show another.
    @Published private(set) var chat: String?
    /// Every chat, newest first.
    @Published var chats: [HermesChatTab] = []
    private var next = 0
    private var task: Task<Void, Never>?

    /// A key on this iPhone: Hermes without the Mac.
    var direct: Bool { HermesDirect.shared.configured }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    var request: [String: JSONValue] = ["type": .string("ui.chat.read"), "block": .string("hermes"), "from": .number(Double(next))]
                    let asked = chat
                    if let asked { request["chat"] = .string(asked) }
                    let reply = try await direct ? HermesDirect.shared.read(chat: asked, from: next) : MacClient.shared.request(request)
                    // Another chat was picked meanwhile: this read is of the old one.
                    guard asked == chat else { continue }
                    // A chat asked for that was closed: direct, it says so; the Mac's daemon reads the newest, from its start.
                    chat = reply.chat ?? chat
                    if let chats = reply.chats, chats != self.chats { self.chats = chats }
                    let lines = reply.lines ?? []
                    // A `mode` line opens a follow: another chat starts over.
                    var log = lines.contains { $0.contains("\"kind\":\"mode\"") } ? ChatLog() : self.log
                    log.add(lines.map { Data($0.utf8) })
                    if !lines.isEmpty { withAnimation(.snappy(duration: 0.3)) { self.log = log } }
                    next = reply.next ?? next
                    busy = reply.busy ?? false
                    // Kept for the Hermes buttons, which show it before the chat opens.
                    for (key, value) in [(HermesButton.nameKey, reply.name), (HermesButton.avatarKey, reply.avatar), (HermesButton.colorKey, reply.color)] {
                        if let value, value != UserDefaults.standard.string(forKey: key) { UserDefaults.standard.set(value, forKey: key) }
                    }
                    error = nil
                } catch {
                    self.error = error.localizedDescription
                }
                // shortcut: polls each second while the chat shows, as PhoneChatFeed does.
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    func send(_ text: String, images: [String], data: [Data]) async throws {
        if direct {
            let id = try await HermesDirect.shared.send(chat: chat, text: text, images: data)
            // A new chat's first message makes it a session: the same lines, under the session's id.
            if id != chat { chat = id }
            busy = true
            return
        }
        var request: [String: JSONValue] = ["type": .string("ui.hermes.send"), "text": .string(text)]
        if let chat { request["chat"] = .string(chat) }
        if !images.isEmpty { request["images"] = .array(images.map { .string($0) }) }
        _ = try await MacClient.shared.request(request)
        busy = true
    }

    /// The start screen's send, in the background: into `chat`, or a chat of its own when nil (never the newest one).
    /// Returns the chat. Throws before anything went, so the caller puts the text back.
    static func post(_ text: String, to chat: String?) async throws -> String {
        if HermesDirect.shared.configured { return try await HermesDirect.shared.send(chat: chat, new: chat == nil, text: text, images: []) }
        var id = chat
        if id == nil { id = try await MacClient.shared.request(["type": .string("ui.hermes.new")]).chat }
        guard let id else { throw HermesFailure("Der Mac hat keinen neuen Chat angelegt") }
        _ = try await MacClient.shared.request(["type": .string("ui.hermes.send"), "chat": .string(id), "text": .string(text)])
        return id
    }

    func newChat() async throws {
        if direct { return show(HermesDirect.shared.newChat()) }
        let reply = try await MacClient.shared.request(["type": .string("ui.hermes.new")])
        show(reply.chat)
    }

    /// Reads another chat from its start; the next read brings its lines.
    func show(_ chat: String?) {
        self.chat = chat
        log = ChatLog()
        next = 0
        busy = false
    }

    /// Forgets the chat shown and shows its neighbour.
    func close() async throws {
        guard let chat else { return }
        if direct { HermesDirect.shared.close(chat) } else { _ = try await MacClient.shared.request(["type": .string("ui.hermes.close"), "chat": .string(chat)]) }
        let i = chats.firstIndex { $0.id == chat }
        chats.removeAll { $0.id == chat }
        show(i.flatMap { chats.indices.contains($0) ? chats[$0] : chats.last }?.id)
    }
}

/// A chat with Hermes, pushed like a Zur's: avatar, name and status on top with ⓘ, the task pill under it, the chats on a
/// screen of their own, and the way to Hermes under the composer.
struct HermesScreen: View {
    /// The chat to open; nil opens the one a notification named, else the newest.
    var chat: String? = nil
    /// The start screen's composer: sends the draft in a new chat at once.
    var sendDraft = false
    @StateObject private var feed = HermesFeed()
    @ObservedObject private var mac = MacClient.shared
    @ObservedObject private var direct = HermesDirect.shared
    @ObservedObject private var tasks = HermesTasksFeed.shared
    @ObservedObject private var home = HermesHome.shared
    @AppStorage(HermesButton.nameKey) private var name = "Hermes"
    @AppStorage(HermesButton.avatarKey) private var avatar = ""
    @AppStorage(HermesButton.colorKey) private var color = ""
    @AppStorage("draft.hermes") private var draft = ""
    @FocusState private var composing: Bool
    @State private var problem: String?
    /// Photos and image files already on the Mac, sent as `images` with the next message.
    @State private var images: [Attached] = []
    @State private var started = false
    @State private var listOpen = false
    @State private var tasksOpen = false
    @State private var info = false
    /// A marked date or place the user tapped (`ThinksAlong.marked`), and the date going to the calendar's sheet.
    @State private var mark: Mark?
    @State private var event: Mark?

    struct Mark: Identifiable { let kind: String, text: String, at: Date?; var id: String { kind + text } }

    /// ready, answering or unreachable, as a Zur's header says its state.
    private var status: String {
        feed.busy ? "answering" : (direct.configured ? direct.unreachable : feed.error) != nil ? "unreachable" : "ready"
    }

    var body: some View {
        let turns = feed.log.turns(live: feed.busy)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let error = feed.error, turns.isEmpty {
                    ContentUnavailableView {
                        Label { Text(name) } icon: { PixelAvatarView(avatar: avatar, color: color).frame(width: 48, height: 48) }
                    } description: {
                        Text(error + "\n" + (direct.configured ? "Prüfe Einstellungen → Hermes auf diesem iPhone."
                                                               : "Hermes läuft hier über deinen Mac. Unter Einstellungen → Hermes kannst du dieses iPhone direkt mit Hermes verbinden."))
                    }
                }
                ForEach(Array(turns.enumerated()), id: \.element.id) { i, turn in
                    PhoneTurn(turn: turn, name: name, program: .tool("Hermes"), live: feed.busy && i == turns.count - 1, record: nil, dir: nil)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .environment(\.pixelAvatar, (avatar, color))
            .environment(\.chatLanguage, .german)
            // Boxes tick, the long press offers more, dates and places are marked: every message it sends shows in the chat.
            .environment(\.thinksAlong, ThinksAlong(send: { await say($0) }, compose: { draft = $0; composing = true }))
            // "Nicht gesendet · tippen zum Wiederholen" and the like: their link sends the prompt again. A marked word asks what to do.
            .environment(\.openURL, OpenURLAction { url in
                if let m = ThinksAlong.mark(url) { mark = Mark(kind: m.kind, text: m.text, at: m.at); return .handled }
                return HermesDirect.shared.retry(url) ? .handled : .systemAction
            })
        }
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        // A bar, not a bare inset: messages scrolling under the pill fade out (iOS 26's scroll edge) instead of showing through it.
        .modifier(TopBar {
            VStack(spacing: 6) {
                HermesTaskPill { tasksOpen = true }
                // Direct and Hermes out of reach: the last history stays, the draft stays in the composer, nothing is queued.
                if direct.configured, let banner = direct.unreachable, !turns.isEmpty {
                    Label(banner, systemImage: "wifi.exclamationmark")
                        .font(.footnote).frame(maxWidth: .infinity).padding(.vertical, 8)
                        .background(.yellow.opacity(0.18))
                }
            }
            .padding(.top, 4)
        })
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                if let problem { Text(problem).font(.footnote).foregroundStyle(.red).padding(.horizontal, 10) }
                // Hermes' suggestions for its last answer: gone while the user types or once anything newer came.
                if !feed.busy, draft.isEmpty, let answer = turns.last?.answer, answer.id == feed.log.items.last?.id,
                   !answer.replies.isEmpty || answer.draft {
                    ReplyBar(replies: answer.replies, draft: answer.draft ? ThinksAlong.draft(in: answer.text) : nil) { text in Task { await say(text) } }
                        .padding(.horizontal, 4)
                }
                PhoneComposer(draft: $draft, focus: $composing, placeholder: "Nachricht an \(name)…", pane: direct.configured ? HermesDirect.pane : nil,
                              caption: tasks.route, send: send, images: $images) { EmptyView() }
                    .disabled(feed.busy)
                // Without the guard on the server nothing follows the run once the app is swiped away: said openly.
                if feed.busy, direct.configured {
                    Text("Du kannst die App verlassen: Hermes arbeitet weiter und meldet sich, wenn er fertig ist. Wischst du Zurafa weg, siehst du die Antwort erst beim nächsten Öffnen.")
                        .font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 10)
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 8)
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 8) {
                    WorkingAvatar(avatar: avatar, color: color, working: feed.busy).frame(width: 26, height: 26)
                        .overlay(alignment: .bottomTrailing) {
                            Circle().fill(status == "unreachable" ? Color.orange : status == "answering" ? .blue : .green).frame(width: 8, height: 8)
                        }
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 6) {
                            Text(name).font(.headline)
                            if direct.configured {
                                Text("Direkt").font(.caption2.weight(.semibold)).foregroundStyle(.tint)
                                    .padding(.horizontal, 6).padding(.vertical, 1).background(.tint.opacity(0.15), in: Capsule())
                                    .accessibilityLabel("Spricht direkt mit Hermes, ohne den Mac")
                            }
                        }
                        Text(["answering": "antwortet", "unreachable": "nicht erreichbar"][status] ?? "bereit").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Chats", systemImage: "line.3.horizontal") { listOpen = true }
                Button("Über Hermes", systemImage: "info.circle") { info = true }
            }
        }
        .navigationDestination(isPresented: $listOpen) {
            HermesChatList(chats: feed.chats, current: feed.chat, pick: { id in
                listOpen = false
                Task {
                    do { if let id { feed.show(id) } else { try await feed.newChat() }; problem = nil } catch { problem = error.localizedDescription }
                }
            }, close: { id in
                Task {
                    if id != feed.chat { feed.show(id) }
                    do { try await feed.close(); problem = nil } catch { problem = error.localizedDescription }
                }
            })
        }
        .navigationDestination(isPresented: $tasksOpen) { HermesTasksView() }
        .confirmationDialog(mark?.text ?? "", isPresented: Binding(get: { mark != nil }, set: { if !$0 { mark = nil } }), titleVisibility: .visible, presenting: mark) { m in
            if m.kind == "date", m.at != nil { Button("Im Kalender eintragen…") { event = m } }
            if m.kind == "place", let url = URL(string: "https://maps.apple.com/?q=" + (m.text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")) {
                Button("In Karten öffnen") { UIApplication.shared.open(url) }
            }
            Button("Hermes fragen") { draft = "Erzähl mir mehr zu „\(m.text)“"; composing = true }
            Button("Kopieren") { UIPasteboard.general.string = m.text }
        }
        // The system's own sheet: nothing goes in the calendar unless the user adds it there.
        .sheet(item: $event) { m in EventSheet(title: m.text, start: m.at ?? .now).ignoresSafeArea() }
        .sheet(isPresented: $info) { HermesInfo() }
        .task {
            mac.hermesShown = true
            guard !started else { return feed.start() }
            started = true
            if let chat = chat ?? mac.hermesChat { feed.show(chat) }
            feed.start()
            if sendDraft {
                do { try await feed.newChat() } catch { problem = error.localizedDescription }
                send()
            }
            await tasks.load()
            await home.refreshWidgets(tasks.runs)
        }
        .onDisappear { feed.stop(); mac.hermesShown = false }
        // The busy light and notifications open a chat through `mac.hermesChat`, and read it to know which one shows.
        .onChange(of: feed.chat) { _, chat in mac.hermesChat = chat; home.seen(chat) }
        .onChange(of: mac.hermesChat) { _, chat in if let chat, chat != feed.chat { feed.show(chat) } }
    }

    /// A message from a suggestion, a ticked box or Nochmal: sent as if typed, so it shows in the chat.
    private func say(_ text: String) async -> Bool {
        do { try await feed.send(text, images: [], data: []); problem = nil; return true } catch { problem = error.localizedDescription; return false }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let picks = images
        guard !text.isEmpty || !picks.isEmpty else { return }
        draft = ""
        images = []
        Task {
            // Kept on failure, so the user can send again.
            do {
                // Direct, the photos go to Hermes from this iPhone: images only.
                let data = direct.configured ? try picks.map { try $0.image.flatMap(Upload.data) ?? { throw HermesFailure("Hermes nimmt nur Bilder.") }() } : []
                try await feed.send(text, images: picks.map(\.path), data: data)
                problem = nil
            } catch { problem = error.localizedDescription; draft = text; images = picks }
        }
    }
}

/// Opens Hermes: the button on the sessions screen and in a pane's toolbar, with ⌘⇧H on a hardware keyboard.
struct HermesButton: View {
    static let nameKey = "hermesName"
    static let avatarKey = "hermesAvatar"
    static let colorKey = "hermesColor"
    @AppStorage(nameKey) private var name = "Hermes"
    @AppStorage(avatarKey) private var avatar = ""
    @AppStorage(colorKey) private var color = ""
    @ObservedObject private var mac = MacClient.shared
    @ObservedObject private var direct = HermesDirect.shared
    @ObservedObject private var home = HermesHome.shared
    var body: some View {
        // Mac only (Hermes not set up, or out of reach with a key here): no button.
        if direct.configured ? home.hermesUp : mac.hermes?.hasKey == true {
            Button { MacClient.shared.openHermes(chat: nil) } label: {
                Label { Text(name) } icon: { PixelAvatarView(avatar: avatar, color: color).frame(width: 20, height: 20) }
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
        }
    }
}

/// Hermes in the sessions' bottom bar: its avatar, bobbing while it answers. Opens the Hermes start screen with the direct
/// connection here, the chat it answers in on the Mac without.
/// Hidden until the Mac says Hermes is set up, or this iPhone has its own key.
struct HermesIndicator: View {
    @ObservedObject private var mac = MacClient.shared
    @ObservedObject private var direct = HermesDirect.shared
    @AppStorage(HermesButton.nameKey) private var name = "Hermes"
    @AppStorage(HermesButton.avatarKey) private var avatar = ""
    @AppStorage(HermesButton.colorKey) private var color = ""
    @AppStorage(HomeSide.key) private var side = HomeSide.mac
    /// Whether there is a Hermes to open: the Mac's, or this iPhone's own direct connection.
    static func shown(mac: MacClient, direct: HermesDirect) -> Bool { mac.hermes?.hasKey == true || direct.configured }
    var body: some View {
        if Self.shown(mac: mac, direct: direct) {
            let busy = direct.configured ? direct.working.first : mac.hermes?.working?.first
            // With the direct connection the Hermes start screen (its chats from there); without, the Mac's Hermes chat.
            Button { if direct.configured { side = .hermes } else { mac.openHermes(chat: busy) } } label: {
                WorkingAvatar(avatar: avatar, color: color, working: busy != nil).frame(width: 22, height: 22)
            }
            .accessibilityLabel((direct.configured ? "Open \(name) dashboard" : "Open \(name) chat") + (busy == nil ? "" : ", \(name) is working"))
        }
    }
}

/// The calendar's own sheet for a new event at a marked date: EventKitUI, which needs no calendar access; only the user's
/// Add saves anything.
private struct EventSheet: UIViewControllerRepresentable {
    let title: String
    let start: Date
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> EKEventEditViewController {
        let store = EKEventStore()
        let event = EKEvent(eventStore: store)
        (event.title, event.startDate, event.endDate) = (title, start, start.addingTimeInterval(3600))
        let c = EKEventEditViewController()
        (c.eventStore, c.event, c.editViewDelegate) = (store, event, context.coordinator)
        return c
    }
    func updateUIViewController(_: EKEventEditViewController, context _: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator { dismiss() } }

    final class Coordinator: NSObject, EKEventEditViewDelegate {
        let done: () -> Void
        init(_ done: @escaping () -> Void) { self.done = done }
        func eventEditViewController(_: EKEventEditViewController, didCompleteWith _: EKEventEditViewAction) { done() }
    }
}

/// `bar` on top of a scroll view: a safe-area bar with the system's scroll edge on iOS 26, a plain inset before.
private struct TopBar<Bar: View>: ViewModifier {
    @ViewBuilder let bar: () -> Bar
    func body(content: Content) -> some View {
        if #available(iOS 26, *) { content.safeAreaBar(edge: .top, content: bar) } else { content.safeAreaInset(edge: .top, content: bar) }
    }
}

import AgentChat
import AppKit
import MarkdownUI
import SwiftUI
import UniformTypeIdentifiers

// Zurs (they were called Captains): long-lived agents that lead a crew of agent panes (zurafa-orch's
// `captain`). Their folders, requests and wake-ups live in zurafa-orch, on this Mac or on the host of a
// remote workspace, whose daemon this Mac's daemon asks (`ui.orch` with a session); this is the Mac's view.

/// What closing or opening a Zur's pane does.
enum ZurPaneAction: Equatable { case close, sendBack, confirmStop, move, focus, jumpOnly }

/// Every Zur, here and on the remote hosts, read every few seconds; tells you of each new request.
@MainActor final class Captains: ObservableObject {
    static let shared = Captains()
    @Published private(set) var list: [Captain] = []
    /// The remote hosts of this Mac's workspaces, which a new Zur can run on.
    @Published private(set) var hosts: [ZurHost] = []
    /// What the last action said went wrong.
    @Published var problem: String?
    /// The first read of the list has ended, answered or not.
    @Published private(set) var read = false
    /// Each Zur's picture by its id, decoded once per change.
    private(set) var photos: [String: NSImage] = [:]
    /// The last list read from each host, "" being this Mac, so a slow host keeps its Zurs between reads.
    private var byHost: [String: [Captain]] = [:]
    /// Hosts read at least once: their old requests don't notify.
    private var readHosts: Set<String> = []
    private var seen: Set<String> = []
    private var reading: Set<String> = []
    private var tick = 0
    private var timer: Timer?

    var needCount: Int { list.reduce(0) { $0 + $1.openNeeds.count } }

    func start() {
        guard timer == nil else { return }
        Task { await refresh() }
        // shortcut: polls every 5 s (remote hosts every 15 s); push from zurafa-orch if Zurs ever need to feel instant.
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            Task { @MainActor in await Captains.shared.refresh() }
        }
    }

    func refresh() async {
        tick += 1
        if tick % 3 == 1 { readRemotes() }
        if let data = await runOrch(["captain", "list", "--json"]), let fresh = try? JSONDecoder().decode([Captain].self, from: data) {
            byHost[""] = fresh
            publish()
        }
        if !read { read = true }
    }

    /// The list once it has been read; nil before.
    var known: [Captain]? { read ? list : nil }

    /// Reads each remote host's Zurs in the background: one that doesn't answer holds up no other.
    private func readRemotes() {
        Task {
            guard let snapshot = try? await DaemonClient.shared.snapshot() else { return }
            var found: [String: ZurHost] = [:]
            for s in snapshot.sessions.values.sorted(by: { $0.sessionID < $1.sessionID }) {
                guard let r = s.remote, found[r.id] == nil else { continue }
                found[r.id] = ZurHost(id: r.id, name: r.label.isEmpty ? r.hostname : r.label, session: s.sessionID)
            }
            let sorted = found.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            if sorted != hosts { hosts = sorted }
            for gone in byHost.keys where !gone.isEmpty && found[gone] == nil { byHost[gone] = nil }
            for host in sorted where !reading.contains(host.id) {
                reading.insert(host.id)
                Task {
                    defer { reading.remove(host.id) }
                    guard let out = try? await DaemonClient.shared.request(Self.request(["captain", "list", "--json"], on: host)).out,
                          var fresh = try? JSONDecoder().decode([Captain].self, from: Data(out.utf8)) else { return }
                    for i in fresh.indices { fresh[i].host = host }
                    byHost[host.id] = fresh
                    publish()
                }
            }
            publish()
        }
    }

    private func publish() {
        let fresh = (byHost[""] ?? []) + byHost.filter { !$0.key.isEmpty }.sorted { $0.key < $1.key }.flatMap(\.value)
        if fresh != list {
            photos = Dictionary(fresh.compactMap { c in c.picture.flatMap(NSImage.init(data:)).map { (c.id, $0) } }) { a, _ in a }
            list = fresh
        }
        for c in fresh where readHosts.contains(c.host?.id ?? "") {
            for need in c.openNeeds where !seen.contains("\(c.id):\(need.id)") { notify(c, need) }
        }
        seen = Set(fresh.flatMap { c in c.openNeeds.map { "\(c.id):\($0.id)" } })
        readHosts.formUnion(byHost.keys)
    }

    #if DEBUG
    /// Shows `list` as if read, for off-screen shots; nothing is asked.
    func preview(_ list: [Captain]) {
        byHost = ["": list]
        publish()
        read = true
    }
    #endif

    private func notify(_ c: Captain, _ need: CaptainNeed) {
        let title = "Zur \(c.name) needs you" + (c.host.map { " (\($0.name))" } ?? "")
        let subtitle = "\(need.kind.capitalized) · from \(need.label?.isEmpty == false ? need.label! : need.pane ?? c.name)"
        PhonePush.send(pane: c.host == nil ? need.pane ?? "" : "", thread: "", title: title, subtitle: subtitle, body: need.text, answerable: false)
        Attention.shared.notify(pane: "captain:\(c.id):\(need.id)", title: title, subtitle: subtitle, body: need.text)
    }

    static func request(_ args: [String], on host: ZurHost) -> [String: JSONValue] {
        ["type": .string("ui.orch"), "args": .array(args.map(JSONValue.string)), "session": .string(host.session)]
    }

    /// Runs `zurafa-orch captain ARGS` here, or on `host`, then reads the Zurs again. Returns its output, nil on failure.
    @discardableResult func run(_ args: [String], on host: ZurHost? = nil) async -> String? {
        let result: Result<String, OrchError>
        if let host {
            do { result = .success(try await DaemonClient.shared.request(Self.request(["captain"] + args, on: host)).out ?? "") }
            catch { result = .failure(OrchError(message: error.localizedDescription)) }
            tick = 0 // the next read asks the hosts again, so the change shows
        } else {
            result = await runOrchResult(["captain"] + args).map { String(decoding: $0, as: UTF8.self) }
        }
        await refresh()
        switch result {
        case .success(let out):
            problem = nil
            return out.trimmingCharacters(in: .whitespacesAndNewlines)
        case .failure(let e):
            problem = e.message.isEmpty ? "zurafa-orch captain \(args.first ?? "") failed" : e.message
            return nil
        }
    }

    /// The Zur whose pane this is: here by its pane, on a remote host by its chat (`host`: the pane's remote host id).
    func zur(pane: String, thread: String?, host: String?) -> Captain? { Self.zur(pane: pane, thread: thread, host: host, in: list) }

    /// The Zur whose pane this is in `list`; nil for any other pane, which then gets no Zur bar.
    static func zur(pane: String, thread: String?, host: String?, in list: [Captain]) -> Captain? {
        list.first { c in
            guard c.host?.id == host else { return false }
            return host == nil ? c.pane == pane : c.session != nil && c.session == thread
        }
    }

    /// The Zur a tab's pane shows, by the remote of the workspace that holds the pane: a tab may be in the sidebar for
    /// another workspace than the current one.
    static func zur(pane: String, thread: String?, sessions: some Sequence<SessionSnapshot>, in list: [Captain]) -> Captain? {
        zur(pane: pane, thread: thread, host: sessions.first { $0.blocks[pane] != nil }?.remote?.id, in: list)
    }

    /// The workspace a Zur on this Mac lives in when it isn't opened elsewhere, as zurafa-orch makes it.
    static func home(_ c: Captain) -> String { "zur-\(c.name)" }

    /// The panes of the Zur's own workspace besides its own, which may be there, opened in another workspace, or gone.
    static func workspacePanes(of c: Captain, in s: SessionSnapshot) -> [String] {
        (s.windows.flatMap(\.panes) + (s.hidden ?? [])).filter { $0 != c.pane }
    }

    /// Whether a Zur row shows its pink dot: a pane in its workspace is blocked or failed, as on Windows.
    static func needsYou(_ states: [String]) -> Bool { states.contains { $0 == "blocked" || $0 == "error" } }

    /// What a Zur row's menu goes to: its `zur-NAME` workspace when there is one, else its pane on this Mac, which
    /// Open in Pane may have moved into a user workspace (`Show Its Pane`). A remote Zur's tab here is its workspace.
    static func goTo(_ c: Captain, pane: String?, sessions: [SessionSnapshot]) -> (label: String, workspace: String?, pane: String?)? {
        if c.host == nil, sessions.contains(where: { $0.remote == nil && $0.sessionID == home(c) }) { return ("Go to Its Workspace", home(c), nil) }
        guard let pane else { return nil }
        return (c.host == nil ? "Show Its Pane" : "Go to Its Workspace", nil, pane)
    }

    /// What closing a pane does: a Zur on this Mac goes home rather than end, and asks before it ends in its home.
    /// A remote Zur's tab here only attaches to it, so closing it ends nothing.
    static func closing(isZur: Bool, inOwnWorkspace: Bool, remote: Bool) -> ZurPaneAction {
        guard isZur, !remote else { return .close }
        return inOwnWorkspace ? .confirmStop : .sendBack
    }

    /// The Zur's pane when it is in the tab in view (`tab`), where its Zur bar shows its chat and requests: the panel
    /// then shows neither a second time.
    static func inView(_ pane: String?, tab: [String]) -> String? { pane.flatMap { tab.contains($0) ? $0 : nil } }

    /// What Open in Pane does from workspace `current`: a pane moves only on this Mac (`remote`: the Zur or the
    /// workspace isn't), and not into another Zur's workspace, which restore would bring back after its crew.
    static func opening(remote: Bool, home: String, current: String, here: Bool) -> ZurPaneAction {
        if here { return .focus }
        if remote || (current.hasPrefix("zur-") && current != home) { return .jumpOnly }
        return .move
    }

    /// The pane on this Mac that shows the Zur's chat: its own, or for a remote Zur the tab here attached to it.
    func localPane(_ c: Captain, in ws: Workspace) -> String? {
        guard let host = c.host else { return c.pane.flatMap { ws.metas[$0] == nil ? nil : $0 } }
        guard c.pane != nil else { return nil }
        return remoteTab(host, session: c.session, in: ws)
    }

    /// The tab here attached to a pane of remote `host` whose agent reported chat `session`.
    func remoteTab(_ host: ZurHost, session: String?, in ws: Workspace) -> String? {
        guard let session else { return nil }
        return ws.orderedSessions.filter { $0.remote?.id == host.id }.flatMap { $0.blocks.keys }.first { ws.meta($0).thread?.session == session }
    }

    /// A tab here attached to pane `remote` of `host` (a Zur's or its crew's: pane ids there are the host's), the one
    /// open for its chat `session` if any; `background` opens it behind the tab in view. Answers its pane here.
    func attach(_ remote: String, on host: ZurHost, label: String, session: String?, agent: String?, background: Bool, in ws: Workspace) async -> String? {
        if let open = remoteTab(host, session: session, in: ws) { return open }
        do {
            let tab = try await DaemonClient.shared.request(["type": .string("layout.tab"), "session": .string(host.session), "label": .string(label),
                                                              "cols": .number(80), "rows": .number(24), "attach": .string(remote), "background": .bool(background)])
            guard let pane = tab.terminal else { return nil }
            // Tells the tab which chat it shows, so it's found again and its chat view and picture show at once.
            if let session, let agent {
                _ = try? await DaemonClient.shared.request(["type": .string("layout.resume"), "block": .string(pane),
                                                            "agent": .string((agent as NSString).lastPathComponent), "session": .string(session)])
            }
            return pane
        } catch { problem = error.localizedDescription; return nil }
    }

    /// Starts the Zur if closed, in a tab behind the one in view, so its chat shows in the panel; a
    /// remote one also gets a tab of its host's workspace here, attached to it.
    func start(_ name: String, on host: ZurHost?, in ws: Workspace) async {
        guard let host else {
            await run(["start", name, "-s", ws.sessionID])
            return
        }
        guard let remote = await run(["start", name], on: host), !remote.isEmpty else { return }
        guard let c = list.first(where: { $0.name == name && $0.host == host }) else { return }
        _ = await attach(remote, on: host, label: "zur: \(name)", session: c.session, agent: c.agent, background: true, in: ws)
    }

    /// Puts a pane's chat in Zur `name`'s crew: here by its pane, on a remote host by its chat
    /// (`host`: the pane's remote host id), as the pane ids there are the host's own.
    func adopt(pane: String, thread: String?, host: String?, into name: String) async {
        guard let host else { await run(["adopt", name, pane]); return }
        guard let zurHost = hosts.first(where: { $0.id == host }), let thread else {
            problem = "This chat can't join a Zur there: its session isn't known yet"
            return
        }
        await run(["adopt", name, thread], on: zurHost)
    }

    /// Asks for a picture and gives it to the Zur.
    func choosePicture(for c: Captain) {
        guard let picture = pickPicture() else { return }
        Task { await run(["avatar", c.name, picture], on: c.host) }
    }
}

/// An image file the user picks, as a Zur keeps its picture.
@MainActor func pickPicture() -> String? {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.image]
    panel.message = "Choose a picture for the Zur"
    guard panel.runModal() == .OK, let url = panel.url,
          let image = NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    return zurPicture(image)
}

/// A Zur's picture, round, or its initial when it has none; a status dot when asked.
struct ZurFace: View {
    let photo: NSImage?
    let name: String
    var size: CGFloat = 20
    var status: String?
    /// A Zur's pixel avatar, worn when it has no picture; crew members show their initial.
    var pixel: (avatar: String, color: String)?
    /// Beside a picture, the pixel avatar sits small at its top corner.
    var badge = true
    var body: some View {
        Group {
            if let photo {
                Image(nsImage: photo).resizable().scaledToFill()
            } else if let pixel {
                PixelAvatarView(avatar: pixel.avatar, color: pixel.color).padding(size * 0.16).background(.quaternary)
            } else {
                Text(name.prefix(1).uppercased()).font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(.quaternary)
            }
        }
        .frame(width: size, height: size).clipShape(Circle())
        .overlay(alignment: .topTrailing) {
            if badge, photo != nil, let pixel {
                PixelAvatarView(avatar: pixel.avatar, color: pixel.color).frame(width: max(9, size * 0.42), height: max(9, size * 0.42))
                    .offset(x: size * 0.14, y: -size * 0.1)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let status {
                Circle().fill(ZurStatus.color(status)).frame(width: size * 0.36, height: size * 0.36)
                    .overlay(Circle().strokeBorder(Theme.background, lineWidth: 1.5))
            }
        }
        .accessibilityHidden(true)
    }
}

extension Captains {
    func face(_ c: Captain, size: CGFloat = 20, status: Bool = false, badge: Bool = true) -> ZurFace {
        ZurFace(photo: photos[c.id], name: c.name, size: size, status: status ? c.status : nil, pixel: c.pixel, badge: badge)
    }

    /// A Zur as a chat's composer may tag it, with the pixel avatar that perches there.
    static func chatZur(_ c: Captain) -> ChatZur { ChatZur(name: c.name, avatar: c.pixel.avatar, color: c.pixel.color) }

    /// A Zur as its notes in a chat show it: with its picture, and its host for a note from "NAME@HOST".
    func chatFace(_ c: Captain) -> ChatZur {
        var z = Self.chatZur(c)
        (z.photo, z.host) = (photos[c.id], c.host?.name)
        return z
    }

    /// Who the top bar shows: the Zurs at work, else the leads (Zurs no one leads).
    static func barFaces(_ list: [Captain]) -> (zurs: [Captain], working: Bool) {
        let working = list.filter { $0.status == "working" }
        return working.isEmpty ? (list.filter { lead(of: $0, in: list) == nil }, false) : (working, true)
    }

    /// The Zur that leads `c`: on its machine by `lead`; a Zur on another device is led from this Mac
    /// when a Zur here lists it in `remoteMembers` (as `NAME@HOST`, HOST as the app names the host).
    static func lead(of c: Captain, in list: [Captain]) -> Captain? {
        if let host = c.host, let here = list.first(where: { $0.host == nil && ($0.remoteMembers ?? []).contains("\(c.name)@\(host.name)") }) { return here }
        return c.lead.flatMap { l in list.first { $0.host == c.host && $0.name == l && $0.id != c.id } }
    }

    /// The Zurs as a tree: each lead followed by its members, one level deeper each.
    static func tree(_ list: [Captain]) -> [(captain: Captain, depth: Int)] {
        var out: [(captain: Captain, depth: Int)] = []
        func add(_ c: Captain, _ depth: Int) {
            guard depth < 8, !out.contains(where: { $0.captain.id == c.id }) else { return }
            out.append((c, depth))
            for m in list where lead(of: m, in: list)?.id == c.id { add(m, depth + 1) }
        }
        for c in list where lead(of: c, in: list) == nil { add(c, 0) }
        for c in list { add(c, 0) } // leads in a loop, shown anyway
        return out
    }

    /// Who `c` leads: Zurs in the list, and members on other devices this Mac doesn't read (by `NAME@HOST`).
    static func members(of c: Captain, in list: [Captain]) -> (listed: [Captain], unlisted: [String]) {
        let listed = list.filter { lead(of: $0, in: list)?.id == c.id }
        let shown = Set(listed.compactMap { m in m.host.map { "\(m.name)@\($0.name)" } })
        return (listed, (c.remoteMembers ?? []).filter { !shown.contains($0) })
    }

    /// The Zur at the top of `c`'s team: its lead's lead, and so on (`c` when no one leads it).
    static func top(of c: Captain, in list: [Captain]) -> Captain {
        var c = c
        for _ in 0..<8 { guard let l = lead(of: c, in: list) else { break }; c = l } // leads in a loop stop somewhere
        return c
    }

    /// Who a pane's iPhone push comes from: the top of its Zur's team; for a pane with no Zur, the only lead there is.
    static func pushLead(of zur: Captain?, in list: [Captain]) -> Captain? {
        if let zur { return top(of: zur, in: list) }
        let leads = list.filter { lead(of: $0, in: list) == nil }
        return leads.count == 1 ? leads[0] : nil
    }

    /// Whose Team dashboard ⇧⌘S opens: the top of the shown Zur's team, else the first Zur no one leads.
    static func dashboardLead(shown: String?, in list: [Captain]) -> Captain? {
        if let c = list.first(where: { $0.id == shown }) { return top(of: c, in: list) }
        return list.first { lead(of: $0, in: list) == nil }
    }

    /// What a lead's Team dashboard counts: the lead and every Zur under it in tree order, and over them and
    /// their crews who works and the requests waiting on you. As the Windows app's Model.zurDashboard.
    struct Team { var zurs: [Captain], working = 0, needs = 0 }
    static func team(of top: Captain, in list: [Captain]) -> Team {
        var ids: Set<String> = [top.id]
        let order = tree(list).map(\.captain) // a lead before its members
        for c in order where lead(of: c, in: list).map({ ids.contains($0.id) }) == true { ids.insert(c.id) }
        var t = Team(zurs: order.filter { ids.contains($0.id) })
        for c in t.zurs {
            t.needs += c.openNeeds.count
            t.working += ([c.status] + c.crew.map(\.status)).filter { $0 == "working" }.count
        }
        return t
    }

    /// Puts `c` in `lead`'s team (a Zur on this Mac), or takes it out with nil.
    func setLead(_ c: Captain, to lead: String?) async {
        let name = c.host.map { "\(c.name)@\($0.name)" } ?? c.name
        await run(["lead", name] + (lead.map { [$0] } ?? ["--clear"]))
    }
}

/// A pane's chat; a Zur's shows its name and picture on its turns.
struct PaneChat: View {
    @ObservedObject private var zurs = Captains.shared
    @EnvironmentObject private var ws: Workspace
    let pane: String
    let meta: PaneMeta
    let host: String?
    let focused: Bool
    let chatHost: ChatHost
    let feed: PaneFeed

    var body: some View {
        let zur = zurs.zur(pane: pane, thread: meta.thread?.session, host: host)
        var m = meta
        if let zur { m.customName = zur.name }
        return ChatView(agent: ChatAgent(m), focused: focused, host: chatHost, feed: feed)
            .environment(\.chatPhoto, zur.flatMap { zurs.photos[$0.id] })
            // "@NAME" puts the chat in a Zur's crew on its machine; a Zur's own chat leads, so it tags none.
            .environment(\.chatZurs, zur == nil ? zurs.list.filter { $0.host?.id == host }.map(Captains.chatZur) : [])
            // Notes from other Zurs show their faces, in a Zur's own chat too.
            .environment(\.chatFaces, zurs.list.map(zurs.chatFace))
            // An approval note's Review shows that pane, where its own card answers; a remote chat's panes are on its host.
            .environment(\.chatOpenPane, host == nil ? { ws.jump(to: $0) } : nil)
    }
}

/// The bar's button for the Zurs panel, with the number of requests waiting on you.
struct CaptainsIndicator: View {
    @EnvironmentObject var ws: Workspace
    @ObservedObject private var captains = Captains.shared
    var body: some View {
        if !captains.list.isEmpty {
            let count = captains.needCount
            let (shown, working) = Captains.barFaces(captains.list)
            let who = shown.map(\.name).joined(separator: ", ") + (working ? " working" : "")
            Button { ws.captainsOpen.toggle() } label: {
                // The Zurs at work, else the leads: overlapping faces, three at most.
                HStack(spacing: -6) {
                    ForEach(shown.prefix(3)) { c in
                        captains.face(c, size: 18, badge: false)
                            .overlay(Circle().strokeBorder(Theme.background, lineWidth: 1.5))
                    }
                    if shown.count > 3 {
                        Text("+\(shown.count - 3)").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.inkSoft).padding(.leading, 8)
                    }
                }
                .padding(.horizontal, 5).frame(height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Zurs: \(who)" + (count > 0 ? ", \(count) waiting on you" : "") + " (⇧⌘U)")
            .accessibilityLabel("Zurs: \(who)")
                .overlay(alignment: .topTrailing) {
                    if count > 0 {
                        Text("\(count)").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 4).background(Color.red, in: Capsule()).offset(x: 2, y: 2)
                            .allowsHitTesting(false)
                    }
                }
        }
    }
}

/// The vertical sidebar's Zurs, above the workspaces. With Show Zur Workspaces off, each Zur's own workspace
/// folds into its row: ▸ opens a line per pane there (not the Zur's own, wherever that is).
struct CaptainsSidebarSection: View {
    @EnvironmentObject var ws: Workspace
    @ObservedObject private var captains = Captains.shared
    /// The names of the rows opened with ▸, comma-separated.
    @AppStorage("zurRowsOpen") private var opened = ""

    var body: some View {
        if !captains.list.isEmpty {
            let tree = Captains.tree(captains.list)
            let compact = !ws.style.showZurWorkspaces
            HStack {
                Text("Zurs")
                Spacer(minLength: 0)
                Text("\(captains.list.count)").fontWeight(.regular)
            }
            .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.inkSoft)
            .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 4)
            .contentShape(Rectangle())
            .contextMenu {
                Toggle("Show Zur Workspaces", isOn: Binding(get: { ws.style.showZurWorkspaces }, set: { _ in ws.toggleZurWorkspaces() }))
                Divider()
                Button("Open All") { opened = tree.map(\.captain.name).joined(separator: ",") }.disabled(!compact)
                Button("Close All") { opened = "" }.disabled(!compact)
                Divider()
                Button("New Zur…") { ws.newCaptainOpen = true }
            }
            ForEach(tree, id: \.captain.id) { c, depth in
                let home = compact && c.host == nil ? ws.sessions.first { $0.sessionID == Captains.home(c) && ws.folded($0) } : nil
                let panes = home.map { Captains.workspacePanes(of: c, in: $0) } ?? []
                let here = home?.sessionID == ws.sessionID
                let open = !panes.isEmpty && (here || opened.split(separator: ",").contains { $0 == c.name })
                row(c, depth: depth, compact: compact, panes: panes, open: open, here: here)
                if open, let home { ForEach(panes, id: \.self) { line($0, in: home, here: here, depth: depth) } }
            }
        }
    }

    private func row(_ c: Captain, depth: Int, compact: Bool, panes: [String], open: Bool, here: Bool) -> some View {
        let on = here || (ws.captainsOpen && ws.captainShown == c.id)
        let states = panes.map { ws.meta($0).status }
        return HStack(spacing: 6) {
            if compact {
                Button { toggle(c.name, open: open) } label: {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.inkSoft)
                        .frame(width: 10, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(panes.isEmpty ? 0 : 1).disabled(panes.isEmpty)
                .help(open ? "Hide the panes in its workspace" : "Show the panes in its workspace")
            }
            Button { ws.openCaptain(c.id) } label: {
                HStack(spacing: 8) {
                    captains.face(c, size: 18, status: true)
                    Text(c.name).lineLimit(1)
                    if let host = c.host { Text(host.name).foregroundStyle(Theme.inkSoft).lineLimit(1) }
                    if states.contains("working") { Spinner().frame(width: 12, height: 12).help("Working in its workspace") }
                    if Captains.needsYou(states.compactMap { $0 }) {
                        Circle().fill(ZurStatus.color("blocked")).frame(width: 7, height: 7).help("A pane in its workspace needs you")
                    }
                    Spacer(minLength: 0)
                    if !c.crew.isEmpty { Text("\(c.crew.count)").foregroundStyle(Theme.inkSoft).help("\(c.crew.count) in the crew") }
                    if !c.openNeeds.isEmpty {
                        Text("\(c.openNeeds.count)").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 5).background(Color.red, in: Capsule())
                            .help("\(c.openNeeds.count) waiting on you")
                    }
                }
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .font(.system(size: 12))
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 12).padding(.leading, CGFloat(depth) * 16 - (compact ? 6 : 0)).frame(height: 28)
        .background(on ? Theme.activeTab.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contextMenu {
            GoToZur(captain: c, pane: captains.localPane(c, in: ws))
        }
    }

    /// One pane of a Zur's workspace: its tile, its tab's name or title, and how it is doing.
    private func line(_ pane: String, in home: SessionSnapshot, here: Bool, depth: Int) -> some View {
        let meta = ws.meta(pane)
        let name = ws.tabs(in: home).first { $0.panes.contains(pane) }?.name ?? meta.title
        let focused = here && pane == ws.tab.focus
        return Button { ws.jump(to: pane) } label: {
            HStack(spacing: 7) {
                Tile(program: meta.program, size: 14)
                Text(name).foregroundStyle(Theme.ink).lineLimit(1)
                Spacer(minLength: 4)
                if meta.status == "working" { Spinner().frame(width: 10, height: 10) }
                else { Circle().fill(AgentRow.state(meta).1).frame(width: 6, height: 6) }
            }
            .font(.system(size: 12))
            .padding(.leading, 36 + CGFloat(depth) * 16).padding(.trailing, 12).frame(height: 22)
            .background(focused ? Theme.activeTab.opacity(0.55) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(meta.statusMessage.map { "\(name): \($0)" } ?? name)
    }

    private func toggle(_ name: String, open: Bool) {
        var names = opened.split(separator: ",").map(String.init).filter { $0 != name }
        if !open { names.append(name) }
        opened = names.joined(separator: ",")
    }
}

/// ⇧⌘U: a Zur beside the panes: its chat, with what it needs from you and its crew above it.
struct CaptainsPanel: View {
    @EnvironmentObject var ws: Workspace
    @ObservedObject private var captains = Captains.shared
    @State private var starting = false

    private var shown: Captain? { ws.shownZur }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if let c = shown { rail(c) }
                Spacer(minLength: 0)
                if let c = shown {
                    // Every Zur's, the lead's included: its chat full size.
                    let running = captains.localPane(c, in: ws) != nil
                    IconButton(symbol: "arrow.up.left.and.arrow.down.right", help: running ? "Open in Pane (⇧⌘I)" : "Start \(c.name) first") { ws.openZur(c, split: .horizontal) }
                        .disabled(!running)
                }
                if let c = shown, hasTeam(c) {
                    IconButton(symbol: "rectangle.3.group", help: "Team Dashboard (⇧⌘S)") { ws.toggleDashboard() }
                }
                IconButton(symbol: "plus", help: "New Zur (⌥⇧⌘U)") { ws.newCaptainOpen = true }
                IconButton(symbol: "xmark", help: "Close Zurs (⇧⌘U)") { ws.captainsOpen = false }
            }
            .padding(.leading, 12).padding(.trailing, 8).frame(height: 44)
            Divider().opacity(0.35)
            if let problem = captains.problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .onTapGesture { captains.problem = nil }
            }
            if let c = shown {
                header(c)
                if Captains.inView(captains.localPane(c, in: ws), tab: ws.tab.panes) == nil { NeedList(captain: c) }
                CrewStrip(captain: c)
                Divider().opacity(0.35)
                chat(c)
            } else {
                VStack(spacing: 10) {
                    Text("A Zur is an agent that leads a crew of agents, keeps its plan in files, and only asks you what needs you.")
                        .multilineTextAlignment(.center).foregroundStyle(.secondary)
                    Button("New Zur…") { ws.newCaptainOpen = true }
                }
                .padding(24).frame(maxHeight: .infinity)
            }
        }
        .background(Theme.background.opacity(0.12))
        .task { await captains.refresh() }
    }

    /// The shown Zur's team as faces: its top lead, then the Zurs under it in tree order, then members on devices
    /// this Mac doesn't read (greyed). With two or more Zurs no one leads, a menu before it switches team.
    private func rail(_ c: Captain) -> some View {
        let list = captains.list
        let roots = list.filter { Captains.lead(of: $0, in: list) == nil }
        let team = Captains.team(of: Captains.top(of: c, in: list), in: list).zurs
        return HStack(spacing: 8) {
            if roots.count > 1 {
                Menu {
                    let leads = roots.filter { !Captains.members(of: $0, in: list).listed.isEmpty || $0.remoteMembers?.isEmpty == false }
                    ForEach(leads) { l in Button("\(l.name)'s Team") { ws.captainShown = l.id } }
                    let solo = roots.filter { l in !leads.contains { $0.id == l.id } }
                    if !leads.isEmpty && !solo.isEmpty { Divider() }
                    ForEach(solo) { z in Button(z.host.map { "\(z.name) · \($0.name)" } ?? z.name) { ws.captainShown = z.id } }
                } label: { Image(systemName: "chevron.down") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Other Teams")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(team.enumerated()), id: \.element.id) { i, m in
                        Button { ws.captainShown = m.id } label: { railFace(m, shown: m.id == c.id) }
                            .buttonStyle(.plain)
                            .help(([m.host.map { "\(m.name) · \($0.name)" } ?? m.name, Self.status(m.status), m.message].filter { !$0.isEmpty }).joined(separator: " · "))
                        if i == 0 && team.count > 1 { Divider().frame(height: 20) }
                    }
                    // On a device this Mac doesn't read: as its lead's machine last saw it.
                    ForEach(team.flatMap { l in Captains.members(of: l, in: list).unlisted.map { (l, $0) } }, id: \.1) { l, spec in
                        unlistedFace(spec, seen: l.remoteSeen?[spec])
                    }
                }
                .padding(.vertical, 4).padding(.horizontal, 2) // room for the ring the scroll view would clip
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    // Split out, with typed parts: inline, Swift on the CI's Xcode gives up type-checking it.
    private func unlistedFace(_ spec: String, seen: RemoteMemberSeen?) -> some View {
        let away = seen?.reachable == false
        let status: String = away ? "Out of reach" : seen?.status.map(Self.status) ?? "Not looked at yet"
        let help: [String] = [spec, status, seen?.message ?? "", seen?.error ?? ""]
        return ZurFace(photo: nil, name: spec, size: 26, status: away ? "closed" : seen?.status).opacity(0.5)
            .help(help.filter { !$0.isEmpty }.joined(separator: " · "))
    }

    /// A team worth a dashboard: more than its lead, or anyone with a crew.
    private func hasTeam(_ c: Captain) -> Bool {
        let team = Captains.team(of: Captains.top(of: c, in: captains.list), in: captains.list).zurs
        return team.count > 1 || team.contains { !$0.crew.isEmpty || $0.remoteMembers?.isEmpty == false }
    }

    private func railFace(_ m: Captain, shown: Bool) -> some View {
        HStack(spacing: 7) {
            captains.face(m, size: 26, status: true, badge: false)
                .overlay(alignment: .topTrailing) {
                    if !m.openNeeds.isEmpty {
                        Text("\(m.openNeeds.count)").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 4).background(Color.red, in: Capsule()).offset(x: 4, y: -3)
                    }
                }
            if shown { Text(m.name).font(.system(size: 13, weight: .semibold)).lineLimit(1).padding(.trailing, 6) }
        }
        .padding(shown ? 2 : 0)
        .background {
            if shown { Capsule().fill(Color.accentColor.opacity(0.14)).overlay(Capsule().strokeBorder(Color.accentColor, lineWidth: 1.5)) }
        }
        .contentShape(Rectangle())
    }

    static func status(_ s: String) -> String { s == "closed" ? "Not running" : s.capitalized }

    private func header(_ c: Captain) -> some View {
        HStack(spacing: 6) {
            Text(c.name).font(.headline).lineLimit(1).layoutPriority(1)
            Text([Self.status(c.status), (c.agent as NSString).lastPathComponent,
                  c.host.map { "\($0.name): \(c.cwd)" } ?? (c.cwd as NSString).abbreviatingWithTildeInPath].joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            ZurMenu(captain: c)
        }
        .padding(.horizontal, 12).frame(height: 40)
    }

    /// The Zur's own chat, answered here: a terminal of its own sits in a tab behind, for when you want it.
    @ViewBuilder private func chat(_ c: Captain) -> some View {
        if let pane = Captains.inView(captains.localPane(c, in: ws), tab: ws.tab.panes) {
            // Its pane is in view: one chat on screen, not two.
            VStack(spacing: 12) {
                captains.face(c, size: 56)
                Text("\(c.name)'s chat is open in the tab \(ws.tab.name ?? ws.meta(pane).title) of this workspace.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                HStack {
                    Button("Show") { ws.focus(pane) }.buttonStyle(.borderedProminent)
                    if ws.closing(pane) == .sendBack { Button("Send Back") { ws.backToPanel(pane) } }
                }
            }
            .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let pane = captains.localPane(c, in: ws) {
            let m = ws.meta(pane)
            let feed = PaneFeed.of(PaneFeed.key(pane, m))
            PaneChat(pane: pane, meta: m, host: c.host?.id, focused: false,
                     chatHost: ws.chatHost(pane) { ws.jump(to: pane) }, feed: feed)
                .onAppear { if c.host != nil { feed.start(remotePane: pane) } else { feed.start(pane: pane) } }
                .id(PaneFeed.key(pane, m))
        } else {
            VStack(spacing: 12) {
                captains.face(c, size: 56)
                Text(c.pane == nil ? "\(c.name) is not running." : "Opening \(c.name)…").foregroundStyle(.secondary)
                if c.pane == nil {
                    Button(starting ? "Starting…" : "Start \(c.name)") {
                        starting = true
                        Task { await captains.start(c.name, on: c.host, in: ws); starting = false }
                    }
                    .buttonStyle(.borderedProminent).disabled(starting)
                    Text("It picks up its plan and crew where it left off.").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
            // A remote Zur that runs needs a tab here to show its chat.
            .task(id: c.id) { if c.pane != nil && c.host != nil { await captains.start(c.name, on: c.host, in: ws) } }
        }
    }
}

/// A Zur's Go to Its Workspace, or Show Its Pane when its pane is in a user workspace and it has no workspace of its own.
struct GoToZur: View {
    @EnvironmentObject var ws: Workspace
    let captain: Captain
    let pane: String?

    var body: some View {
        if let go = Captains.goTo(captain, pane: pane, sessions: ws.sessions) {
            Button(go.label) { if let id = go.workspace { ws.selectSession(id) } else if let p = go.pane { ws.jump(to: p) } }
        }
    }
}

/// A Zur's ⓘ and ⋯, with their sheets: in the panel's header and in the Zur bar (`inBar`).
struct ZurMenu: View {
    @EnvironmentObject var ws: Workspace
    @ObservedObject private var captains = Captains.shared
    let captain: Captain
    var inBar = false
    /// In the bar: its "lead of …" line, and the pane's actions but Close or Send Back, under "Pane".
    var role: String? = nil
    var paneActions: [PaneAction] = []
    @State private var infoOpen = false
    @State private var confirmArchive = false
    @State private var pixelOpen = false

    var body: some View {
        let c = captain
        // In the bar only ⋯ shows (beside Close): its info is a menu row there.
        if !inBar { IconButton(symbol: "info.circle", help: "Digest, Wake-ups and Rules") { infoOpen = true } }
        Menu {
            if let role { Text(role); Divider() }
            if inBar { Button("Digest, Wake-ups and Rules…", systemImage: "info.circle") { infoOpen = true } }
            if let pane = captains.localPane(c, in: ws) {
                if !inBar {
                    Button("Open Split Right (⇧⌘I)") { ws.openZur(c, split: .horizontal) }
                    Button("Open Split Down") { ws.openZur(c, split: .vertical) }
                    Button("Open in New Tab") { ws.openZur(c, split: nil) }
                    Divider()
                }
                GoToZur(captain: c, pane: pane)
                Button("Show Terminal") { ws.showTerminal(pane) }
                Divider()
            }
            Button("Change Picture…") { captains.choosePicture(for: c) }
            Button("Pixel Avatar…") { pixelOpen = true }
            if c.host == nil && c.pane != nil {
                let candidates = ws.crewCandidates(for: c)
                Menu("Add Open Agent to Crew") {
                    ForEach(candidates, id: \.pane) { a in
                        Button(a.label) { Task { await captains.run(["adopt", c.name, a.pane]) } }
                    }
                }
                .disabled(candidates.isEmpty)
            }
            let lead = Captains.lead(of: c, in: captains.list)
            let leads = captains.list.filter { $0.host == nil && $0.id != c.id }
            if !leads.isEmpty {
                Picker("Team Lead", selection: Binding(get: { lead?.host == nil ? lead?.name ?? "" : "" },
                                                       set: { l in Task { await captains.setLead(c, to: l.isEmpty ? nil : l) } })) {
                    Text("None").tag("")
                    ForEach(leads) { Text($0.name).tag($0.name) }
                }
            }
            if c.avatar != nil { Button("Remove Picture") { Task { await captains.run(["avatar", c.name, "--clear"], on: c.host) } } }
            Divider()
            if c.host == nil, let pane = captains.localPane(c, in: ws) { Button("Stop \(c.name)…", role: .destructive) { ws.confirmStopZur = pane } }
            Button("Archive Zur…", role: .destructive) { confirmArchive = true }
            if !paneActions.isEmpty {
                Divider()
                Section("Pane") { PaneMenuItems(actions: paneActions) }
            }
        } label: { Image(systemName: "ellipsis.circle") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(paneActions.isEmpty ? "More" : "More Actions for \(c.name) and Its Pane").accessibilityLabel(paneActions.isEmpty ? "More Actions for \(c.name)" : "More Actions for \(c.name) and Its Pane")
        .sheet(isPresented: $infoOpen) { ZurInfo(captain: c) }
        .sheet(isPresented: $pixelOpen) { ZurPixelSheet(captain: c) }
        .confirmationDialog("Archive Zur \(c.name)?", isPresented: $confirmArchive) {
            Button("Archive", role: .destructive) { Task { await captains.run(["remove", c.name], on: c.host) } }
        } message: { Text("Its folder moves to captains/.archive. Its pane and crew keep running.") }
    }
}

/// The requests waiting on you from a Zur, as cards.
struct NeedList: View {
    let captain: Captain
    var body: some View {
        if !captain.openNeeds.isEmpty {
            ScrollView {
                VStack(spacing: 8) { ForEach(captain.openNeeds) { NeedCard(captain: captain, need: $0) } }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 260).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.bottom, 10)
        }
    }
}

/// The header of a pane that shows a Zur's chat, in place of the pane's title row: one messenger-like row (face,
/// name · status, crew, what waits on you, ⋯ and the pane's buttons), the requests folding out under it.
/// Like the title row it focuses the pane on a click, drags it, and shows its status icons and exit.
struct ZurBar: View {
    @EnvironmentObject var ws: Workspace
    @ObservedObject private var captains = Captains.shared
    let captain: Captain
    let pane: String
    let meta: PaneMeta
    var focused = false, peek = false
    var move: ((CGSize, Bool) -> Void)?
    /// The chat has scrolled under the bar: its bottom line shows.
    var scrolled = false
    @State private var needsOpen = true
    @State private var hovering = false
    @State private var width: CGFloat = 800
    @FocusState private var toolsFocused: Bool

    /// A narrow bar drops its status text under 560 pt; the name truncates before.
    static func showsStatus(width: CGFloat) -> Bool { width >= 560 }

    static func role(of c: Captain, in list: [Captain]) -> String? {
        let members = Captains.members(of: c, in: list).listed.map(\.name)
        return Captains.lead(of: c, in: list).map { "led by \($0.name)" } ?? (members.isEmpty ? nil : "lead of \(members.joined(separator: ", "))")
    }

    var body: some View {
        let c = captain, role = Self.role(of: c, in: captains.list), status = CaptainsPanel.status(c.status)
        let actions = ws.paneActions(pane, floating: move != nil)
        // Close or Send Back fades but stays in the view tree, so Tab and VoiceOver still reach it.
        let showTools = !peek && (focused || hovering || toolsFocused)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                captains.face(c, size: 28, status: true)
                (Text(c.name).font(.system(size: 13, weight: .semibold))
                    + Text(Self.showsStatus(width: width) ? " · \(status)" : "").font(.system(size: 13)).foregroundStyle(.secondary))
                    .lineLimit(1).truncationMode(.tail)
                    .help(role.map { "\(c.name), \($0)" } ?? c.name)
                    .accessibilityLabel([c.name, status, role].compactMap { $0 }.joined(separator: ", "))
                PaneState(meta: meta)
                TeamPill(captain: c) { withAnimation(.easeOut(duration: 0.15)) { needsOpen = true } }
                if !c.openNeeds.isEmpty {
                    Button { withAnimation(.easeOut(duration: 0.15)) { needsOpen.toggle() } } label: {
                        Label("\(c.openNeeds.count) waiting on you", systemImage: needsOpen ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold)).foregroundStyle(.orange).lineLimit(1)
                    }
                    .buttonStyle(.plain).fixedSize()
                    .help(needsOpen ? "Hide the requests" : "Show the requests")
                }
                Spacer(minLength: 0)
                ZurMenu(captain: c, inBar: true, role: role, paneActions: actions.dropLast())
                if ws.closing(pane) == .sendBack {
                    IconButton(symbol: "arrow.down.right.and.arrow.up.left", help: "Back to Panel (⇧⌘I)") { ws.backToPanel(pane) }
                }
                if let last = actions.last {
                    IconButton(symbol: last.symbol, help: last.label, action: last.run)
                        .focused($toolsFocused)
                        .opacity(showTools ? 1 : 0)
                        .allowsHitTesting(showTools)
                        .animation(.easeOut(duration: 0.12), value: showTools)
                }
            }
            .foregroundStyle(focused ? Theme.ink : Theme.inkSoft)
            .padding(.horizontal, 12).frame(height: 44)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .onTapGesture { if peek { ws.peekFocused = true } else { ws.focus(pane) } }
            .modifier(ZoomOnDoubleClick(id: pane, enabled: move == nil && !peek))
            // As on the title row: dragging onto another pane swaps the two; a floating pane's bar moves it.
            .modifier(HeaderDrag(id: pane, title: c.name, move: move))
            if needsOpen { NeedList(captain: c) }
        }
        .overlay(alignment: .bottom) { Divider().opacity(scrolled ? 1 : 0) }
    }
}

extension Captains {
    /// `c`'s team as its pill and popover show it: its crew, then every Zur under it with its crew.
    func teamRows(of c: Captain) -> [TeamRow] {
        let asked = Dictionary(grouping: Captain.requests(in: list), by: \.asker.id)
        return TeamRow.rows(lead: c, team: Array(Self.team(of: c, in: list).zurs.dropFirst())) { asked[$0.id]?.count ?? 0 }
    }
}

/// A lead's team in its bar: up to four faces, whoever needs you first, and "1 needs you · 2 working" (else "all
/// quiet"); a click shows the whole team. Nothing in it moves: the chat under it keeps the eye.
struct TeamPill: View {
    let captain: Captain
    /// Unfolds the requests under the bar, where their cards answer them.
    var showRequests: () -> Void = {}
    @ObservedObject private var captains = Captains.shared
    @State private var open = false

    var body: some View {
        let rows = captains.teamRows(of: captain), parts = TeamGroup.pill(rows.map(\.group))
        if !rows.isEmpty {
            Button { open.toggle() } label: {
                HStack(spacing: 6) {
                    HStack(spacing: -5) {
                        ForEach(rows.sorted { $0.group.rawValue < $1.group.rawValue }.prefix(4)) { r in
                            TeamRowFace(row: r, size: 18).overlay(Circle().strokeBorder(Theme.background, lineWidth: 1.5))
                        }
                    }
                    Group {
                        if parts.isEmpty {
                            Text("all quiet").foregroundStyle(.secondary)
                        } else {
                            parts.enumerated().reduce(Text("")) { line, p in
                                line + Text(p.offset == 0 ? "" : " · ").foregroundStyle(.secondary)
                                    + Text(p.element.text).foregroundStyle(TeamRowFace.tint(p.element.group)).fontWeight(p.element.group == .needsYou ? .semibold : .medium)
                            }
                        }
                    }
                    .font(.caption).lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary)
                }
                .padding(.leading, 3).padding(.trailing, 8).padding(.vertical, 2)
                .background(.quaternary.opacity(0.6), in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain).fixedSize()
            .help("\(captain.name)'s team: who needs you, who works, who waits")
            .accessibilityLabel("Team of \(captain.name): " + (parts.isEmpty ? "all quiet" : parts.map(\.text).joined(separator: ", ")))
            .popover(isPresented: $open, arrowEdge: .bottom) { TeamPopover(captain: captain, close: { open = false }, showRequests: showRequests) }
        }
    }
}

/// A team row's face: a Zur's picture or pixel avatar, a crew member's initial.
struct TeamRowFace: View {
    let row: TeamRow
    let size: CGFloat
    @ObservedObject private var captains = Captains.shared
    var body: some View {
        if row.crew == nil { captains.face(row.zur, size: size, badge: false) } else { ZurFace(photo: nil, name: row.name, size: size).background(Theme.background, in: Circle()) }
    }

    static func tint(_ g: TeamGroup) -> Color {
        g.rawValue <= TeamGroup.working.rawValue ? ZurStatus.textColor(g.status) : .secondary
    }
}

/// The lead's team, grouped: Needs you (its requests, answered as on their card, and its members' and crew's
/// permission prompts, Allow and Deny as on the approval card), Failed, Working, Waiting, Done. A row opens that
/// one: a Zur in the Zurs panel, a crew agent's pane.
struct TeamPopover: View {
    @EnvironmentObject var ws: Workspace
    @ObservedObject private var captains = Captains.shared
    let captain: Captain
    var close: () -> Void = {}
    var showRequests: () -> Void = {}

    var body: some View {
        let c = captains.list.first { $0.id == captain.id } ?? captain
        let rows = captains.teamRows(of: c)
        let ids = Set([c.id] + rows.map(\.zur.id))
        let requests = Captain.requests(in: captains.list).filter { ids.contains($0.asker.id) }
        VStack(alignment: .leading, spacing: 0) {
            Text("Team of \(c.name)").font(.headline).padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 4)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(TeamGroup.allCases, id: \.self) { g in
                        let shown = rows.filter { $0.group == g }
                        if !shown.isEmpty || (g == .needsYou && !requests.isEmpty) {
                            Text(g.title.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                                .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 2)
                            if g == .needsYou {
                                // One this lead holds has its card under the bar already: here only a line that leads to it.
                                ForEach(requests) { r in
                                    if r.holder.id == c.id { askLine(r) } else { NeedCard(captain: r.holder, need: r.need).padding(.horizontal, 10).padding(.bottom, 4) }
                                }
                            }
                            // One that only asks is its request's line above: no second row for it.
                            ForEach(g == .needsYou ? shown.filter { $0.status == "blocked" } : shown) { row($0) }
                        }
                    }
                }
                .padding(.bottom, 10)
            }
            .frame(maxHeight: 480).fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 360)
    }

    private func askLine(_ r: ZurRequest) -> some View {
        Button { close(); showRequests() } label: {
            HStack(spacing: 9) {
                Image(systemName: "questionmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white).frame(width: 26, height: 26).background(.orange, in: Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(r.asker.name) asks: \(r.need.text)").font(.system(size: 13)).lineLimit(1)
                    Text("Answer on its card above the chat").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 5)
        .help(r.need.text)
    }

    private func open(_ r: TeamRow) {
        close()
        if let m = r.crew { ws.showCrew(m, of: r.zur) } else { ws.captainShown = r.zur.id; ws.captainsOpen = true }
    }

    private func row(_ r: TeamRow) -> some View {
        HStack(spacing: 9) {
            Button { open(r) } label: {
                HStack(spacing: 9) {
                    TeamRowFace(row: r, size: 26)
                        .overlay(alignment: .bottomTrailing) {
                            Circle().fill(ZurStatus.color(r.status)).frame(width: 9, height: 9).overlay(Circle().strokeBorder(Theme.background, lineWidth: 1.5))
                        }
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(r.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                            if let tag = r.crew == nil ? r.zur.host?.name : "crew of \(r.zur.name)" { Text(tag).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                        }
                        Text(r.message.isEmpty ? CaptainsPanel.status(r.status) : r.message.split(whereSeparator: \.isNewline).joined(separator: " "))
                            .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help([r.name, CaptainsPanel.status(r.status), r.message].filter { !$0.isEmpty }.joined(separator: " · "))
            if r.group == .needsYou, r.status == "blocked", let pane = r.pane { promptButtons(r, pane: pane) }
        }
        .padding(.horizontal, 14).padding(.vertical, 5)
    }

    /// A blocked pane's prompt, as its approval card answers it: Allow (a plain Yes only) and Deny while its menu
    /// is confirmed on this Mac; else, or for a remote pane, Open shows it.
    @ViewBuilder private func promptButtons(_ r: TeamRow, pane: String) -> some View {
        let record = r.zur.host == nil ? ws.metas[pane]?.record.flatMap { $0.answerable ? $0 : nil } : nil
        let labels = record?.options ?? []
        if let record, let no = ProgramStatus.noOption(labels) {
            Button("Deny") { ws.answerPermission(pane, key: String(no), prompt: record.prompt, hash: record.optionsHash) }
                .tint(.red).controlSize(.small)
            if ProgramStatus.plainYes(labels) {
                Button("Allow") { ws.answerPermission(pane, key: "1", prompt: record.prompt, hash: record.optionsHash) }
                    .buttonStyle(.borderedProminent).controlSize(.small)
            } else {
                Button("Review") { open(r) }.controlSize(.small).help("Its options need a look: \"always\" or auto mode")
            }
        } else {
            Button("Open") { open(r) }.controlSize(.small)
        }
    }
}

/// Picks the Zur's pixel avatar: beside its picture, in place of a missing one, and on a prompt that tags it.
private struct ZurPixelSheet: View {
    let captain: Captain
    @Environment(\.dismiss) private var dismiss
    @State private var avatar = ""
    @State private var color = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                PixelAvatarView(avatar: avatar, color: color).frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(captain.name)'s Pixel Avatar").font(.headline)
                    Text("It sits beside its picture, and hops onto a prompt that tags it.").font(.caption).foregroundStyle(.secondary)
                }
            }
            PixelAvatarPicker(avatar: $avatar, color: $color)
            HStack {
                if captain.pixelPick != nil {
                    Button("Use Default") { save(["--clear"]) }.help("The one its name gives")
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Done") { save([avatar, color]) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 320)
        .onAppear { (avatar, color) = captain.pixel }
    }

    private func save(_ args: [String]) {
        Task { await Captains.shared.run(["pixel", captain.name] + args, on: captain.host) }
        dismiss()
    }
}

/// A request to you: answer it (typed to the agent that asked) or dismiss it.
struct NeedCard: View {
    let captain: Captain, need: CaptainNeed
    @State private var answer = ""
    @State private var sending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(need.kind.capitalized, systemImage: symbol).font(.caption.weight(.semibold)).foregroundStyle(.orange)
                Spacer(minLength: 0)
                Text("from \(need.label?.isEmpty == false ? need.label! : need.pane ?? captain.name)\(need.zur.flatMap { $0 == captain.name || (need.label ?? "").contains($0) ? nil : " · \($0)" } ?? "")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(need.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                TextField("Answer", text: $answer, axis: .vertical).textFieldStyle(.roundedBorder).onSubmit(reply)
                if need.kind == "approval" {
                    Button("Deny") { answer = "Denied."; reply() }
                    Button("Approve") { answer = "Approved."; reply() }.buttonStyle(.borderedProminent)
                }
                Button("Send", action: reply).disabled(answer.trimmingCharacters(in: .whitespaces).isEmpty)
                Button { dismiss() } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).help("Dismiss without answering")
            }
            .disabled(sending)
            .labelsHidden()
        }
        .padding(10)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var symbol: String {
        switch need.kind { case "approval": "checkmark.seal"; case "access": "key"; default: "questionmark.bubble" }
    }

    private func reply() {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        sending = true
        Task {
            if await Captains.shared.run(["answer", captain.name, "\(need.id)", "--", text], on: captain.host) != nil { answer = "" }
            sending = false
        }
    }

    private func dismiss() {
        Task { await Captains.shared.run(["answer", captain.name, "\(need.id)", "--drop"], on: captain.host) }
    }
}

/// The Zur's crew, when it has one: a chip each (status dot and label), wrapping to two lines, then "+N".
/// A chip opens the agent beside the panel.
struct CrewStrip: View {
    @EnvironmentObject var ws: Workspace
    let captain: Captain
    @State private var width: CGFloat = 300

    private static let font = NSFont.systemFont(ofSize: 12)
    /// A chip's width: its label plus the dot, gap and padding drawn in `chip`.
    static func chipWidth(_ text: String) -> CGFloat { ceil((text as NSString).size(withAttributes: [.font: font]).width) + 31 }

    var body: some View {
        if !captain.crew.isEmpty {
            let names = captain.crew.map { $0.label.isEmpty ? $0.pane : $0.label }
            let fit = Self.rows(names.map(Self.chipWidth), more: { Self.chipWidth("+\($0)") }, width: width)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Crew").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .help("Agents \(captain.name) started for its current tasks. They come and go.")
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(fit.rows.indices, id: \.self) { r in
                        HStack(spacing: 6) {
                            ForEach(fit.rows[r], id: \.self) { chip(captain.crew[$0], name: names[$0]) }
                            if r == fit.rows.count - 1 && fit.more > 0 {
                                Text("+\(fit.more)").font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 9).padding(.vertical, 3)
                                    .help(names.suffix(fit.more).joined(separator: ", "))
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            }
            .padding(.horizontal, 12).padding(.bottom, 10)
        }
    }

    /// Lays chips of `widths` into lines of `width`, at most `lines` of them; when they don't all fit, as many as fit
    /// beside a "+N" chip (`more(N)` wide) for the rest. Gives each line's chip indexes and N.
    static func rows(_ widths: [CGFloat], more: (Int) -> CGFloat, width: CGFloat, lines: Int = 2, gap: CGFloat = 6) -> (rows: [[Int]], more: Int) {
        func lay(_ ws: [CGFloat]) -> [[Int]] {
            var rows: [[Int]] = [], x = CGFloat.infinity
            for (i, w) in ws.enumerated() {
                let w = min(w, width)
                if x + gap + w > width { rows.append([]); x = -gap }
                rows[rows.count - 1].append(i); x += gap + w
            }
            return rows
        }
        for k in stride(from: widths.count, through: 0, by: -1) {
            let rest = widths.count - k
            let laid = lay(Array(widths.prefix(k)) + (rest > 0 ? [more(rest)] : []))
            if laid.count <= lines { return (laid.map { $0.filter { $0 < k } }, rest) }
        }
        return ([], widths.count)
    }

    private func chip(_ m: CaptainCrew, name: String) -> some View {
        Button { ws.showCrew(m, of: captain) } label: {
            HStack(spacing: 6) {
                Circle().fill(ZurStatus.color(m.status)).frame(width: 7, height: 7)
                Text(name).font(.system(size: 12)).lineLimit(1)
            }
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background(.quaternary.opacity(0.6), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help([name, CaptainsPanel.status(m.status), m.message].filter { !$0.isEmpty }.joined(separator: " · "))
        .contextMenu {
            Button("Go to Its Tab") { if captain.host == nil { ws.jump(to: m.pane) } else { ws.showCrew(m, of: captain) } }
            Button("Release from Crew") { Task { await Captains.shared.run(["release", m.pane], on: captain.host) } }
        }
    }

}

extension Workspace {
    /// Agent panes that could join `captain`'s crew: not in it and not the Zur. Only for a Zur on this Mac.
    func crewCandidates(for captain: Captain) -> [(pane: String, label: String)] {
        let crew = Set(captain.crew.map(\.pane))
        return orderedSessions.filter { $0.remote == nil }.flatMap { s in tabs(in: s).flatMap { tab in tab.panes.map { ($0, tab.label) } } }
            .filter { pane, _ in meta(pane).thread != nil && !crew.contains(pane) && pane != captain.pane }
            .map { pane, label in (pane, label.isEmpty ? meta(pane).title : label) }
    }

    /// A crew member's pane, over the Team dashboard: beside the panel when it is in this workspace, else in its own tab.
    func showCrew(_ pane: String) {
        dashboard = nil
        if tabs.contains(where: { $0.panes.contains(pane) }) && !tab.panes.contains(pane) { openPeek(pane) } else { jump(to: pane) }
    }

    /// Shows crew member `m` of Zur `c`: its pane here, or for a remote Zur a tab here attached to it.
    func showCrew(_ m: CaptainCrew, of c: Captain) {
        guard let host = c.host else { return showCrew(m.pane) }
        dashboard = nil
        Task {
            let label = m.label.isEmpty ? m.pane : m.label
            if let pane = await Captains.shared.attach(m.pane, on: host, label: label, session: m.session, agent: m.agent, background: false, in: self) { await revealChat(pane) }
        }
    }

    /// The Zur the panel shows: the one picked, else the first (a lead, as the list starts with this Mac's).
    var shownZur: Captain? { Captains.shared.list.first { $0.id == captainShown } ?? Captains.shared.list.first }

    /// Shows the pane as its terminal, not its chat.
    func showTerminal(_ pane: String) {
        jump(to: pane)
        if showsChat(pane) { toggleChat(pane) }
    }

    /// ⇧⌘S: closes the Team dashboard, or opens the shown Zur's team's. Nothing without Zurs.
    func toggleDashboard() {
        dashboard = dashboard == nil ? Captains.dashboardLead(shown: captainShown, in: Captains.shared.list)?.id : nil
    }
}

/// An agent's latest word as it wrote it, with its **bold** and `code` drawn rather than shown.
func inlineMarkdown(_ text: String) -> AttributedString {
    (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
}

/// What the Zur keeps besides its chat: its digest, wake-ups and rule files.
private struct ZurInfo: View {
    @Environment(\.dismiss) private var dismiss
    let captain: Captain

    var body: some View {
        Form {
            Section("Digest") {
                Markdown(captain.digest.isEmpty ? "_Nothing yet._" : captain.digest)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                WakeList(captain: captain)
            } header: {
                Text("Wake-ups")
            } footer: {
                Text("\(captain.name) is started, if it isn't running, and told this at these times.").font(.caption).foregroundStyle(.secondary)
            }
            // A remote Zur's folder is on its host.
            if captain.host == nil {
                Section("Files") {
                    file("Rules", "AGENTS.md")
                    file("Crew Rules", "CREW.md")
                    file("Plan", "NOTES.md")
                    Button("Show Folder in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: captain.dir)]) }
                }
                Section {
                    PlaceList()
                } header: {
                    Text("Places")
                } footer: {
                    Text("Folders every Zur on this Mac may send its crew to.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 560)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }

    private func file(_ title: String, _ name: String) -> some View {
        LabeledContent(title) {
            Button("Edit \(name)") { NSWorkspace.shared.open(URL(fileURLWithPath: captain.dir).appendingPathComponent(name)) }
        }
    }
}

/// When the Zur wakes up by itself, and what it is told then.
private struct WakeList: View {
    let captain: Captain
    @State private var when = "weekdays 09:00"
    @State private var text = ""

    var body: some View {
        Group {
            ForEach(Array((captain.wake ?? []).enumerated()), id: \.offset) { i, w in
                HStack(alignment: .firstTextBaseline) {
                    Text(w.when).monospacedDigit().frame(width: 110, alignment: .leading)
                    Text(w.text).lineLimit(2)
                    Spacer(minLength: 0)
                    Button { Task { await Captains.shared.run(["wake", captain.name, "remove", "\(i + 1)"], on: captain.host) } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Remove")
                }
            }
            HStack(spacing: 6) {
                TextField("When", text: $when).textFieldStyle(.roundedBorder).frame(width: 120)
                    .help("weekdays 09:00, daily 18:00, mon,thu 14:00, every 2h")
                TextField("What to do", text: $text).textFieldStyle(.roundedBorder).onSubmit(add)
                Button("Add", action: add).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .labelsHidden()
        }
    }

    private func add() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        Task { if await Captains.shared.run(["wake", captain.name, "add", when, "--", t], on: captain.host) != nil { text = "" } }
    }
}

/// ⌥⇧⌘U: a new Zur, on this Mac or a remote workspace's host, from scratch or from the focused agent's chat.
struct NewCaptain: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var captains = Captains.shared
    @State private var name = ""
    /// The host it runs on: "" for this Mac, else a ZurHost id.
    @State private var hostID = ""
    @State private var agent = "claude"
    @State private var folder = ""
    @State private var goal = ""
    /// The Zur on this Mac that leads it, "" for none.
    @State private var lead = ""
    @State private var picture: String?
    @State private var promote = false
    @State private var working = false
    @State private var problem: String?

    private var slug: String { Captain.slug(name) }
    private var host: ZurHost? { captains.hosts.first { $0.id == hostID } }
    private var focusedThread: AgentThread? {
        guard host == nil, ws.currentSession?.remote == nil else { return nil }
        return ws.meta(ws.tab.focus).thread.flatMap { $0.session.isEmpty || $0.agent == "hermes" ? nil : $0 }
    }
    private var promoting: Bool { promote && focusedThread != nil }
    /// The folders the host's panes are in, to pick from.
    private var hostFolders: [String] {
        Array(Set(ws.orderedSessions.filter { $0.remote?.id == hostID }.flatMap { $0.blocks.values.compactMap(\.folder) })).sorted()
    }
    /// Why Create is off, said under the form rather than left to a button that does nothing.
    private var missing: String? {
        if slug.isEmpty { return "Give the Zur a name." }
        if captains.list.contains(where: { $0.name == slug && $0.host?.id == host?.id }) { return "There is a Zur called \(slug) there already." }
        return nil
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    ZurFace(photo: picture.flatMap { Data(base64Encoded: $0) }.flatMap(NSImage.init(data:)), name: slug.isEmpty ? "?" : slug, size: 56, pixel: slug.isEmpty ? nil : Captain.pixel(slug))
                    VStack(alignment: .leading, spacing: 6) {
                        Button(picture == nil ? "Choose Picture…" : "Change Picture…") { if let p = pickPicture() { picture = p } }
                        if picture != nil { Button("Remove Picture") { picture = nil } }
                    }
                }
                TextField("Name", text: $name, prompt: Text("Mobile"))
                if !slug.isEmpty && slug != name { LabeledContent("Saved as", value: slug) }
                if !captains.hosts.isEmpty {
                    Picker("Runs on", selection: $hostID) {
                        Text("This Mac").tag("")
                        ForEach(captains.hosts, id: \.id) { Text($0.name).tag($0.id) }
                    }
                }
            }
            Section {
                if let thread = focusedThread {
                    Toggle("Make the focused \(ws.meta(ws.tab.focus).agentName) chat the Zur", isOn: $promote)
                        .help("Its conversation, folder and agent carry over (\(thread.agent))")
                }
                if !promoting {
                    Picker("Agent", selection: $agent) {
                        Text("Claude Code").tag("claude")
                        Text("Codex").tag("codex")
                        Text("Pi").tag("pi")
                    }
                    if let host {
                        LabeledContent("Folder") {
                            HStack {
                                TextField("Folder", text: $folder, prompt: Text("Any of its places")).labelsHidden()
                                Menu {
                                    ForEach(hostFolders, id: \.self) { f in Button(f) { folder = f } }
                                } label: { Image(systemName: "folder") }
                                .menuStyle(.borderlessButton).fixedSize().disabled(hostFolders.isEmpty)
                                .help("Where \(host.name)'s panes are")
                            }
                        }
                    } else {
                        LabeledContent("Folder") {
                            HStack {
                                Text(folder.isEmpty ? "Any of your places" : folder).lineLimit(1).truncationMode(.middle).foregroundStyle(folder.isEmpty ? .secondary : .primary)
                                if !folder.isEmpty { Button("Clear") { folder = "" } }
                                Button("Choose…") { choose() }
                            }
                        }
                    }
                }
                TextField("Goal", text: $goal, prompt: Text("Ship the iPhone app's offline mode"), axis: .vertical).lineLimit(3...6)
                let leads = captains.list.filter { $0.host == nil }
                if !leads.isEmpty {
                    Picker("Team Lead", selection: $lead) {
                        Text("None").tag("")
                        ForEach(leads) { Text($0.name).tag($0.name) }
                    }
                    .help("A lead hands its members work, hears when they finish, and sees their requests first")
                }
            }
            if let text = problem ?? missing {
                Text(text).foregroundStyle(problem == nil ? Color.secondary : Color.red).font(.callout)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create") { create() }.disabled(missing != nil || working)
            }
        }
        .onChange(of: hostID) { folder = ""; problem = nil }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if !folder.isEmpty { panel.directoryURL = URL(fileURLWithPath: folder) }
        if panel.runModal() == .OK, let url = panel.url { folder = url.path }
    }

    private func create() {
        working = true
        problem = nil
        let name = slug, host = host
        var args = ["new", name]
        let folder = folder.trimmingCharacters(in: .whitespaces)
        if promoting, let thread = focusedThread { args += ["--from", thread.session] } else { args += ["--agent", agent] + (folder.isEmpty ? [] : ["--cwd", folder]) }
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        if !goal.isEmpty { args += ["--goal", goal] }
        // A lead on this Mac: a Zur here joins at once; one on a host, from here once it exists.
        let lead = lead
        if !lead.isEmpty && host == nil { args += ["--lead", lead] }
        Task {
            defer { working = false }
            let captains = Captains.shared
            guard await captains.run(args, on: host) != nil else { problem = captains.problem; return }
            if let picture { await captains.run(["avatar", name, picture], on: host) }
            if let host, !lead.isEmpty { await captains.run(["lead", "\(name)@\(host.name)", lead]) }
            ws.openCaptain(host.map { "\(name)@\($0.id)" } ?? name)
            dismiss()
            await captains.start(name, on: host, in: ws)
        }
    }
}

/// The places every Zur on this Mac may send its crew to (`captain places`).
private struct PlaceList: View {
    @State private var places: [String] = []

    var body: some View {
        Group {
            if places.isEmpty { Text("None yet: a Zur asks you which folder a task is in.").foregroundStyle(.secondary) }
            ForEach(places, id: \.self) { p in
                HStack {
                    Text((p as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Button { change(["remove", p]) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).help("Remove")
                }
            }
            Button("Add Folder…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = true
                guard panel.runModal() == .OK else { return }
                Task { for url in panel.urls { await Captains.shared.run(["places", "add", url.path]) }; await load() }
            }
        }
        .task { await load() }
    }

    private func load() async {
        if let data = await runOrch(["captain", "places", "--json"]), let list = try? JSONDecoder().decode([String].self, from: data) { places = list }
    }

    private func change(_ args: [String]) {
        Task { await Captains.shared.run(["places"] + args); await load() }
    }
}

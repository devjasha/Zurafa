import AgentChat
import Combine
import PhotosUI
import SwiftUI

// Zurs (they were called Captains) on the phone: zurafa-orch `captain` commands, run through the Mac's
// daemon (`ui.orch`), on the Mac or, with a remote workspace's session, on that workspace's host.
// The Mac's push tells you of a new request; this is where you answer it.

/// Every Zur, on the Mac and its remote hosts, read every few seconds while one of these screens is open.
@MainActor final class PhoneCaptains: ObservableObject {
    static let shared = PhoneCaptains()
    @Published private(set) var list: [Captain] = []
    /// Every open request once, with the Zur that asked it (`Captain.requests`).
    @Published private(set) var requests: [ZurRequest] = []
    @Published var open = false
    @Published var problem: String?
    /// The Mac's Zurs have been read at least once.
    @Published private(set) var read = false
    /// The list once the Mac's Zurs are in; nil before, when a workspace's label tells whether it is a Zur's.
    var known: [Captain]? { read ? list : nil }
    /// Each Zur's picture by its id, decoded once per change.
    private(set) var photos: [String: UIImage] = [:]
    /// The last list read from each host ("" is the Mac), so a slow host keeps its Zurs between reads.
    private var byHost: [String: [Captain]] = [:]
    var needCount: Int { requests.count }

    /// The remote hosts of the Mac's workspaces, which have Zurs of their own.
    var hosts: [ZurHost] {
        var found: [String: ZurHost] = [:]
        for s in MacClient.shared.sessions.sorted(by: { $0.sessionID < $1.sessionID }) {
            guard let r = s.remote, found[r.id] == nil else { continue }
            found[r.id] = ZurHost(id: r.id, name: r.label.isEmpty ? r.hostname : r.label, session: s.sessionID)
        }
        return found.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var reconnected: AnyCancellable?

    private init() {
        // A read that failed while the phone was away shouldn't wait for the next 5 s tick.
        reconnected = MacClient.shared.$generation.dropFirst().sink { _ in Task { @MainActor in await PhoneCaptains.shared.refresh() } }
    }

    /// Reads every host at once and shows each one's Zurs as soon as they arrive, so a slow host holds back nobody.
    func refresh() async {
        let hosts = hosts
        byHost = byHost.filter { entry in entry.key.isEmpty || hosts.contains { $0.id == entry.key } }
        await withTaskGroup(of: (String, [Captain]?).self) { group in
            group.addTask { ("", await Self.read(nil)) }
            for host in hosts { group.addTask { (host.id, await Self.read(host)) } }
            for await (id, fresh) in group {
                guard let fresh else { continue }
                byHost[id] = fresh
                publish()
                if id.isEmpty && !read { read = true }
            }
        }
        publish()
    }

    private func publish() {
        let fresh = (byHost[""] ?? []) + byHost.filter { !$0.key.isEmpty }.sorted { $0.key < $1.key }.flatMap(\.value)
        guard fresh != list else { return }
        photos = Dictionary(fresh.compactMap { c in c.picture.flatMap(UIImage.init(data:)).map { (c.id, $0) } }) { a, _ in a }
        requests = Captain.requests(in: fresh)
        list = fresh
    }

    #if DEBUG
    /// Shows `list` as if read from the Mac, which isn't asked: for screenshots.
    /// Permission prompts shown in place of the Mac's, by pane, for screenshots.
    var previewPrompts: [String: ProgramStatus] = [:]

    func preview(_ list: [Captain], prompts: [String: ProgramStatus] = [:]) {
        previewPrompts = prompts
        byHost = ["": list]
        publish()
        read = true
    }
    #endif

    private static func read(_ host: ZurHost?) async -> [Captain]? {
        guard let out = try? await orch(["captain", "list", "--json"], on: host),
              var fresh = try? JSONDecoder().decode([Captain].self, from: Data(out.utf8)) else { return nil }
        for i in fresh.indices { fresh[i].host = host }
        return fresh
    }

    /// The Zur in the list that leads `c`: for a remote Zur, the Mac's Zur that names it among its remote members,
    /// else the one its own host names.
    func lead(of c: Captain) -> Captain? {
        if let host = c.host, let mine = list.first(where: { $0.host == nil && $0.remoteMembers?.contains("\(c.name)@\(host.name)") == true }) {
            return mine
        }
        guard let name = c.lead else { return nil }
        return list.first { $0.host == c.host && $0.name == name }
    }

    func members(of c: Captain) -> [Captain] { list.filter { lead(of: $0)?.id == c.id } }

    /// Whether `c` leads anyone: members here or on hosts not read here, or crew.
    func leads(_ c: Captain) -> Bool { !members(of: c).isEmpty || !unreadMembers(of: c).isEmpty || !c.crew.isEmpty }

    /// Everyone under `c` in `tree`, on every level.
    func team(of c: Captain) -> [Captain] {
        let t = tree
        guard let i = t.firstIndex(where: { $0.captain.id == c.id }) else { return [] }
        return t[(i + 1)...].prefix { $0.depth > t[i].depth }.map(\.captain)
    }

    /// What `c` itself asks of you, wherever its top lead keeps it.
    func asks(of c: Captain) -> [ZurRequest] { requests.filter { $0.asker.id == c.id } }

    /// Its badge: what it and everyone under it ask.
    func waiting(on c: Captain) -> Int {
        let ids = Set(([c] + team(of: c)).map(\.id))
        return requests.filter { ids.contains($0.asker.id) }.count
    }

    /// Its whole team at a glance: everyone under it, their crews and its own, and members on hosts not read here.
    func summary(of c: Captain) -> TeamSummary {
        let all = [c] + team(of: c)
        let members = all.dropFirst().map { (status: $0.status, asks: asks(of: $0).count) }
        let crew = all.flatMap(\.crew).map { (status: $0.status, asks: 0) }
        let away = all.flatMap { z in unreadMembers(of: z).map { (status: z.remoteSeen?[$0]?.status ?? "closed", asks: 0) } }
        return TeamSummary(members + crew + away)
    }

    /// Opens crew member `m` of `c`: its pane on the Mac, or for a remote Zur the Mac's tab attached to it.
    func openCrew(_ m: CaptainCrew, of c: Captain) {
        let mac = MacClient.shared
        guard let host = c.host else { mac.openPane = m.pane; open = false; return }
        Task {
            guard let pane = await attach(m.pane, on: host, label: m.label.isEmpty ? m.pane : m.label, session: m.session, agent: m.agent, background: false) else { return }
            mac.openPane = pane
            open = false
        }
    }

    /// The permission prompt pane `pane` of `c` shows, with its menu, when its card can answer it: a
    /// pane on this Mac, whose record the phone reads.
    func prompt(_ pane: String, of c: Captain) -> ProgramStatus? {
        guard c.host == nil else { return nil }
        #if DEBUG
        if let r = previewPrompts[pane] { return r }
        #endif
        let r = MacClient.shared.snapshot?.sessions.values.lazy.compactMap { $0.blocks[pane] }.first?.statuses.shownRecord
        return r?.state == "blocked" && r?.kind == "permission" && r?.options != nil ? r : nil
    }

    /// Panes whose row just answered, so a second tap can't answer again.
    @Published private(set) var sending: Set<String> = []

    /// A row's Yes or No (option `n`): the prompt and menu it shows, so the Mac types only while the pane still shows them.
    func answer(_ pane: String, _ n: Int, _ record: ProgramStatus?) {
        guard let prompt = record?.prompt, let hash = record?.optionsHash, !sending.contains(pane) else { return }
        sending.insert(pane)
        Task { @MainActor in
            await MacClient.shared.answerPermission(pane, key: String(n), prompt: prompt, hash: hash)
            sending.remove(pane)
        }
    }

    /// Remote members of `c` ("NAME@HOST") whose host isn't read here, so only `remoteSeen` tells of them.
    func unreadMembers(of c: Captain) -> [String] {
        (c.remoteMembers ?? []).filter { key in !list.contains { z in z.host.map { "\(z.name)@\($0.name)" } == key } }
    }

    /// The list as a tree: each Zur with its depth, its members right under it. A loop or a lead not in the list
    /// leaves a Zur at the top; deeper than 8 levels it is shown at the top too.
    var tree: [(captain: Captain, depth: Int)] {
        var out: [(captain: Captain, depth: Int)] = []
        var placed = Set<String>()
        func add(_ c: Captain, _ depth: Int) {
            guard depth < 8, placed.insert(c.id).inserted else { return }
            out.append((c, depth))
            for m in members(of: c) { add(m, depth + 1) }
        }
        for c in list where lead(of: c) == nil { add(c, 0) }
        for c in list where !placed.contains(c.id) { add(c, 0) }
        return out
    }

    private static func orch(_ args: [String], on host: ZurHost?) async throws -> String {
        var request: [String: JSONValue] = ["type": .string("ui.orch"), "args": .array(args.map { .string($0) })]
        if let host { request["session"] = .string(host.session) }
        return try await MacClient.shared.request(request).out ?? ""
    }

    /// Reads the Zurs every 5 s until the calling view goes away.
    func poll() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(5))
        }
    }

    /// Runs `zurafa-orch captain ARGS` on the Mac, or on `host`; its output, nil on failure (said in `problem`).
    @discardableResult func run(_ args: [String], on host: ZurHost? = nil) async -> String? {
        defer { Task { await refresh() } }
        do {
            let out = try await Self.orch(["captain"] + args, on: host)
            problem = nil
            return out.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            problem = error.localizedDescription
            return nil
        }
    }

    /// The Zur whose pane this is: on the Mac by its pane, on a remote host by its chat (`host`: the pane's remote host id).
    func zur(pane: String, thread: String?, host: String?) -> Captain? {
        list.first { c in
            guard c.host?.id == host else { return false }
            return host == nil ? c.pane == pane : c.session != nil && c.session == thread
        }
    }

    /// The pane on the Mac that shows the Zur's chat: its own, or for a remote Zur the Mac's tab attached to it.
    func localPane(_ c: Captain) -> (pane: String, block: BlockSnapshot, remote: RemoteHost?)? {
        guard c.pane != nil else { return nil }
        for s in MacClient.shared.sessions where s.remote?.id == c.host?.id {
            for (id, b) in s.blocks where c.host == nil ? id == c.pane : c.session != nil && b.resume?.session == c.session {
                return (id, b, s.remote)
            }
        }
        return nil
    }

    /// Starts the Zur if closed, in a tab behind the Mac's, so its chat shows on its screen here; a remote
    /// one also gets a tab of its host's workspace on the Mac, attached to it.
    func start(_ name: String, on host: ZurHost?) async {
        let mac = MacClient.shared
        guard let host else {
            let ws = mac.sessions.first { $0.remote == nil }?.sessionID
            await run(["start", name] + (ws.map { ["-s", $0] } ?? []))
            return
        }
        guard let remote = await run(["start", name], on: host), !remote.isEmpty else { return }
        guard let c = list.first(where: { $0.name == name && $0.host == host }), localPane(c) == nil else { return }
        _ = await attach(remote, on: host, label: "zur: \(name)", session: c.session, agent: c.agent, background: true)
    }

    /// A tab on the Mac attached to pane `remote` of `host` (a Zur's or its crew's: pane ids there are the host's), the
    /// one open for its chat `session` if any; `background` opens it behind the Mac's tab in view. Answers its pane.
    func attach(_ remote: String, on host: ZurHost, label: String, session: String?, agent: String?, background: Bool) async -> String? {
        let mac = MacClient.shared
        if let session, let open = mac.sessions.filter({ $0.remote?.id == host.id }).flatMap(\.blocks).first(where: { $0.value.resume?.session == session }) { return open.key }
        do {
            let tab = try await mac.request(["type": .string("layout.tab"), "session": .string(host.session), "label": .string(label),
                                             "cols": .number(80), "rows": .number(24), "attach": .string(remote), "background": .bool(background)])
            guard let pane = tab.terminal else { return nil }
            // Tells the tab which chat it shows, so it's found again and its chat and picture show at once.
            if let session, let agent {
                _ = try? await mac.request(["type": .string("layout.resume"), "block": .string(pane),
                                            "agent": .string((agent as NSString).lastPathComponent), "session": .string(session)])
            }
            return pane
        } catch { problem = error.localizedDescription; return nil }
    }
}

/// A status message as one plain line: its markdown dropped, its lines joined.
private func plainLine(_ message: String) -> String {
    let said = (try? AttributedString(markdown: message, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
        .map { String($0.characters) } ?? message
    return said.split(whereSeparator: \.isNewline).joined(separator: " ")
}

/// "Word · what it's doing", the word in its status colour (Done and Idle muted); or what it asks of you, in orange.
private func statusLine(_ status: String, _ message: String, asks: String? = nil) -> Text {
    if let asks { return Text("Asks: \(asks)").foregroundStyle(.orange) }
    let word = Text(ZurStatus.word(status)).bold().foregroundStyle(ZurStatus.muted(status) ? Color.secondary : ZurStatus.color(status))
    return message.isEmpty ? word : word + Text(" · \(message)")
}

private extension View {
    /// A face's status: a dot at its corner, and a ring while it works.
    func statusMark(_ status: String, size: CGFloat) -> some View {
        overlay(alignment: .bottomTrailing) {
            Circle().fill(ZurStatus.color(status)).frame(width: max(8, size * 0.28), height: max(8, size * 0.28))
                .overlay(Circle().strokeBorder(Color(uiColor: .systemBackground), lineWidth: 2))
        }
        .padding(2)
        .overlay { if status == "working" { Circle().strokeBorder(ZurStatus.color(status), lineWidth: 2) } }
    }
}

/// How many requests wait on you, in red like the Zurs button and iOS badges.
private struct CountBadge: View {
    let count: Int
    var body: some View {
        Text("\(count)").font(.caption.bold()).foregroundStyle(.white)
            .padding(.horizontal, 7).padding(.vertical, 2).background(.red, in: Capsule())
    }
}

/// A team in one line of chips: its size, who needs you, who works; else "all quiet".
private struct TeamChips: View {
    let summary: TeamSummary
    var total = true
    var body: some View {
        HStack(spacing: 6) {
            if total { chip("Team \(summary.total)") }
            if summary.needsYou > 0 { chip("\(summary.needsYou) needs you", dot: "blocked") }
            if summary.working > 0 { chip("\(summary.working) working", dot: "working") }
            if summary.needsYou == 0 && summary.working == 0 { chip("all quiet") }
        }
        .lineLimit(1)
        // One line: past the width it is cut, never wider than the row (VoiceOver still reads it whole).
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).clipped()
    }

    private func chip(_ text: String, dot: String? = nil) -> some View {
        let needs = dot == "blocked"
        return HStack(spacing: 4) {
            if let dot { Circle().fill(ZurStatus.color(dot)).frame(width: 7, height: 7) }
            Text(text)
        }
        .font(.caption.weight(needs ? .semibold : .regular)).foregroundStyle(needs ? Color.orange : Color.secondary)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(needs ? Color.orange.opacity(0.14) : Color(uiColor: .secondarySystemFill), in: Capsule())
        .fixedSize()
    }
}

extension TeamSummary {
    /// For VoiceOver: "team 5, 2 need you, 1 working".
    var spoken: String { "team \(total), \(needsYou) need you, \(working) working" }
}

/// A Zur's picture, round, with its pixel avatar small at the top corner; else the pixel avatar alone
/// (bobbing while it works); the initial for a name with no Zur yet.
struct PhoneZurFace: View {
    let photo: UIImage?
    let name: String
    var size: CGFloat = 36
    var working = false
    /// Its pixel avatar (`Captain.pixel`): the one picked for it; by default the one its name gives.
    var pixel: (avatar: String, color: String)?
    var body: some View {
        let pixel = pixel ?? Captain.pixel(name)
        Group {
            if let photo {
                Image(uiImage: photo).resizable().scaledToFill().clipShape(Circle())
            } else if name != "?" {
                WorkingAvatar(avatar: pixel.avatar, color: pixel.color, working: working)
            } else {
                Text("?").font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(.quaternary).clipShape(Circle())
            }
        }
        .frame(width: size, height: size)
        .overlay(alignment: .topTrailing) {
            if photo != nil {
                PixelAvatarView(avatar: pixel.avatar, color: pixel.color).frame(width: max(10, size * 0.42), height: max(10, size * 0.42))
                    .offset(x: size * 0.14, y: -size * 0.1)
            }
        }
        .accessibilityHidden(true)
    }
}

/// A photo as a Zur keeps it, upright: shrunk first, so a camera photo isn't drawn at full size.
private func zurPicture(_ image: UIImage) -> String? {
    let scale = min(1, 512 / max(1, min(image.size.width, image.size.height)))
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let upright = UIGraphicsImageRenderer(size: CGSize(width: image.size.width * scale, height: image.size.height * scale), format: format).image { ctx in
        image.draw(in: ctx.format.bounds)
    }
    return upright.cgImage.flatMap(zurPicture)
}

/// Picks a photo for a Zur: `picked` gets it in base64.
private struct ZurPhotoPicker: View {
    let title: String
    let picked: (String) -> Void
    @State private var item: PhotosPickerItem?
    var body: some View {
        PhotosPicker(title, selection: $item, matching: .images)
            .onChange(of: item) {
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data), let picture = zurPicture(image) { picked(picture) }
                    self.item = nil
                }
            }
    }
}

/// The sessions screen's row for the Zurs, with the number of requests waiting on you.
struct CaptainsButton: View {
    @ObservedObject private var captains = PhoneCaptains.shared
    var body: some View {
        Button { captains.open = true } label: {
            HStack {
                Label("Zurs", systemImage: "person.3.sequence")
                Spacer()
                if captains.needCount > 0 {
                    Text("\(captains.needCount)").font(.caption.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 2).background(.red, in: Capsule())
                        .accessibilityLabel("\(captains.needCount) waiting on you")
                }
            }
        }
        .task { await captains.refresh() }
    }
}

/// The Zurs sheet, opened from the sessions screen's row and from a Zur's notification.
struct CaptainsScreen: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZursList()
                .navigationTitle("Zurs")
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(for: String.self) { CaptainDetail(id: String($0.dropFirst(4))) }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .modifier(MacLook())
    }
}

/// Every Zur as a conversation: its face, name, status and latest word, a red count of what waits on you; a team's
/// members under their lead, or only the leads. Above them, everything waiting on you. A row pushes "zur:ID".
struct ZursList: View {
    @ObservedObject private var captains = PhoneCaptains.shared
    @ObservedObject private var mac = MacClient.shared
    @State private var query = ""
    @State private var creating = false
    /// The prompt whose sheet is open: its full command and every option.
    @State private var sheet: PromptSheet?
    /// Team members hidden, leads kept; remembered on this phone. A search shows every match anyway.
    @AppStorage("zursLeadsOnly") private var leadsOnly = false

    var body: some View {
        let tree = captains.tree
        let shown = tree.filter { e in
            query.isEmpty ? !leadsOnly || e.depth == 0 : e.captain.name.localizedCaseInsensitiveContains(query) || e.captain.message.localizedCaseInsensitiveContains(query)
        }
        // Crew members, and Zurs whose own pane waits on a permission prompt.
        let blocked = captains.list.flatMap { c in
            c.crew.filter { $0.status == "blocked" }.map { (zur: c, crew: Optional($0), pane: $0.pane) }
                + (c.status == "blocked" ? c.pane.flatMap { p in captains.prompt(p, of: c).map { _ in [(zur: c, crew: nil, pane: p)] } } ?? [] : [])
        }
        List {
            if captains.list.isEmpty {
                Text("A Zur is an agent on your Mac, or on one of its remote hosts, that leads a crew of agents, keeps its plan in files, and only asks you what needs you.")
                    .foregroundStyle(.secondary).listRowSeparator(.hidden)
            }
            // Never filtered: hiding members or searching never hides what waits on you.
            if !captains.requests.isEmpty || !blocked.isEmpty {
                Section {
                    ForEach(captains.requests) { r in
                        NavigationLink(value: "zur:\(r.holder.id)") {
                            WaitingLabel(symbol: "questionmark", name: r.asker.name, text: r.need.text,
                                         detail: r.need.kind.capitalized + (r.asker.id == r.holder.id ? "" : " · \(r.holder.name)'s team"))
                        }
                    }
                    ForEach(blocked, id: \.pane) { e in
                        let asking = captains.prompt(e.pane, of: e.zur)
                        let name = e.crew.map { $0.label.isEmpty ? $0.pane : $0.label } ?? e.zur.name
                        let said = e.crew.map { $0.message.isEmpty ? ZurStatus.word("blocked") : plainLine($0.message) } ?? ""
                        PromptRow(name: name, place: e.crew == nil ? "Zur" : "\(e.zur.name)'s crew", asking: asking, said: said,
                                  since: asking?.prompt.map(Self.since), sending: captains.sending.contains(e.pane),
                                  open: { open(e) }, more: { sheet = PromptSheet(pane: e.pane, prompt: asking?.prompt ?? "", name: name) },
                                  answer: { captains.answer(e.pane, $0, asking) })
                    }
                } header: {
                    Text("Waiting on you · \(captains.requests.count + blocked.count)")
                }
                .listRowBackground(Color.orange.opacity(0.12))
            }
            Section {
                if tree.contains(where: { $0.depth > 0 }) {
                    Picker("Show", selection: $leadsOnly) {
                        Text("Everyone").tag(false)
                        Text("Leads only").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().listRowSeparator(.hidden)
                }
                ForEach(shown, id: \.captain.id) { e in
                    // A chat list, not a settings list: the link without its chevron.
                    ZurRow(captain: e.captain).background { NavigationLink(value: "zur:\(e.captain.id)") { EmptyView() }.opacity(0) }
                        .padding(.leading, CGFloat(e.depth) * 28)
                        .listRowSeparator(.hidden)
                }
            }
        }
        .listStyle(.plain)
        .searchable(text: $query, prompt: "Search")
        .toolbar { ToolbarItem(placement: .primaryAction) { Button("New Zur", systemImage: "plus") { creating = true } } }
        .sheet(isPresented: $creating) { NewCaptainScreen() }
        .sheet(item: $sheet) { s in
            let e = blocked.first { $0.pane == s.pane }
            // Tied to one prompt: when the pane moves on, its options are never swapped under a finger.
            let record = e.flatMap { captains.prompt($0.pane, of: $0.zur) }.flatMap { $0.prompt == s.prompt ? $0 : nil }
            NavigationStack {
                ScrollView {
                    if let e, let record {
                        ApprovalCard(pane: s.pane, record: record, agent: e.crew?.agent ?? (e.crew == nil ? e.zur.agent : nil), openChat: { sheet = nil; open(e) },
                                     done: { sheet = nil })
                            .padding(.horizontal)
                    } else {
                        ContentUnavailableView("Answered elsewhere", systemImage: "checkmark.circle", description: Text("This prompt isn't waiting any more."))
                    }
                }
                .navigationTitle(s.name).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { sheet = nil } } }
            }
            .presentationDetents([.medium, .large])
        }
        .refreshable { await captains.refresh() }
        .task { await captains.poll() }
        #if DEBUG
        .onAppear {
            if let pane = UserDefaults.standard.string(forKey: "sampleExpand"), let p = captains.previewPrompts[pane]?.prompt { sheet = PromptSheet(pane: pane, prompt: p, name: pane) }
        }
        #endif
    }
}

extension ZursList {
    /// When this phone first saw prompt `prompt`: how long it has waited, as far as the phone knows.
    private static var seen: [String: Date] = [:]
    static func since(_ prompt: String) -> Date {
        if let d = seen[prompt] { return d }
        seen[prompt] = Date()
        return seen[prompt]!
    }

    private func open(_ e: (zur: Captain, crew: CaptainCrew?, pane: String)) {
        if let crew = e.crew { captains.openCrew(crew, of: e.zur) } else { mac.openPane = e.pane; captains.open = false }
    }
}

/// The prompt a sheet shows: one pane's one prompt.
struct PromptSheet: Identifiable {
    let pane: String, prompt: String, name: String
    var id: String { pane + "\u{0}" + prompt }
}

/// A permission prompt in "Waiting on you", in one compact row: who, where and how long, and the command on one
/// line, masked. Inline only No and a plain Yes; a tap elsewhere opens the sheet with everything ("always" and auto
/// mode only there). Before the menu is confirmed, only Open.
private struct PromptRow: View {
    let name: String, place: String
    let asking: ProgramStatus?
    let said: String
    let since: Date?
    let sending: Bool
    let open: () -> Void, more: () -> Void
    let answer: (Int) -> Void
    @ScaledMetric(relativeTo: .subheadline) private var side: CGFloat = 22

    var body: some View {
        let labels = asking?.answerable == true ? asking?.options ?? [] : []
        let yes = ProgramStatus.plainYes(labels), no = ProgramStatus.noOption(labels)
        HStack(spacing: 10) {
            Button(action: labels.isEmpty ? open : more) {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark").font(.caption.bold()).foregroundStyle(.white).frame(width: side, height: side).background(.orange, in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 0) {
                            Text(name).bold().lineLimit(1).layoutPriority(1)
                            Group {
                                Text(" · \(place)").lineLimit(1)
                                if let since { Text(" · " + Self.age(since)) }
                            }
                            .foregroundStyle(.secondary)
                        }
                        .font(.subheadline)
                        Text(asking?.oneLine ?? said).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .foregroundStyle(.primary)
            .accessibilityElement(children: .combine)
            .accessibilityHint(labels.isEmpty ? "Opens its chat" : "Shows the command and every option")
            if labels.isEmpty {
                capsule("Open", tint: .accentColor, action: open)
            } else {
                if let no { capsule("No", tint: .red) { answer(no) }.accessibilityLabel("No, option \(no)") }
                if yes { capsule("Yes", tint: .accentColor, prominent: true) { answer(1) }.accessibilityLabel("Yes, option 1") }
            }
        }
        .buttonStyle(.borderless) // in a List row, each button keeps its own tap
        .disabled(sending)
    }

    /// How long it has waited, short: "now", "3m", "2h".
    static func age(_ since: Date, now: Date = Date()) -> String {
        let s = Int(now.timeIntervalSince(since))
        return s < 60 ? "now" : s < 3600 ? "\(s / 60)m" : "\(s / 3600)h"
    }

    /// A 34-pt capsule with a 44-pt hit area.
    private func capsule(_ title: String, tint: Color, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.semibold)).padding(.horizontal, 14).frame(height: 34)
                .foregroundStyle(prominent ? .white : tint)
                .background(prominent ? AnyShapeStyle(tint) : AnyShapeStyle(tint.opacity(0.15)), in: Capsule())
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
    }
}

/// A row of "Waiting on you": who, what, and where it waits.
private struct WaitingLabel: View {
    let symbol: String, name: String, text: String, detail: String
    @ScaledMetric(relativeTo: .subheadline) private var side: CGFloat = 22

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.caption.bold()).foregroundStyle(.white).frame(width: side, height: side).background(.orange, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                (Text(name).bold() + Text(" · \(text)")).font(.subheadline).foregroundStyle(.primary).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ZurRow: View {
    let captain: Captain
    @ObservedObject private var captains = PhoneCaptains.shared

    var body: some View {
        let c = captain, asks = captains.asks(of: c), waiting = captains.waiting(on: c)
        let team = captains.leads(c) ? captains.summary(of: c) : nil
        HStack(spacing: 14) {
            PhoneZurFace(photo: captains.photos[c.id], name: c.name, size: 44, working: c.status == "working", pixel: c.pixel)
                .statusMark(c.status, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(c.name).font(.headline).lineLimit(1)
                    if let host = c.host { Text(host.name).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                statusLine(c.status, said, asks: asks.first?.need.text).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                if let team { TeamChips(summary: team).padding(.top, 2) }
            }
            Spacer(minLength: 0)
            if waiting > 0 { CountBadge(count: waiting) }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel([c.name, c.host?.name, ZurStatus.word(c.status), waiting > 0 ? "\(waiting) waiting on you" : nil,
                             asks.first.map { "asks: \($0.need.text)" } ?? said, team?.spoken].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
    }

    /// Its latest word as plain text; "No messages yet" for one that runs (the word says "Not running" otherwise).
    private var said: String {
        let line = plainLine(captain.message)
        return line.isEmpty && !["closed", "exited"].contains(captain.status) ? "No messages yet" : line
    }
}

/// One Zur: its chat, with what it needs from you and its team and crew above it.
struct CaptainDetail: View {
    let id: String
    @ObservedObject private var captains = PhoneCaptains.shared
    @ObservedObject private var mac = MacClient.shared
    @State private var infoOpen = false
    @State private var starting = false
    @State private var composerHeight: CGFloat = 0

    var body: some View {
        let c = captains.list.first { $0.id == id }
        VStack(spacing: 0) {
            if let problem = captains.problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.vertical, 8)
            }
            if let c {
                if !c.openNeeds.isEmpty {
                    ScrollView {
                        VStack(spacing: 8) { ForEach(c.openNeeds) { PhoneNeedCard(captain: c, need: $0) } }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: 300).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal).padding(.top, 8)
                }
                if captains.leads(c) { PhoneTeamPill(captain: c) }
                Divider()
                if let here = captains.localPane(c) {
                    PhoneChat(pane: here.pane, block: here.block, remote: here.remote, composerHeight: $composerHeight, besideBar: false)
                        .id(here.pane)
                } else {
                    VStack(spacing: 14) {
                        PhoneZurFace(photo: captains.photos[c.id], name: c.name, size: 72, pixel: c.pixel)
                        Text(c.pane == nil ? "\(c.name) is not running." : "Opening \(c.name)…").foregroundStyle(.secondary)
                        if c.pane == nil {
                            Button(starting ? "Starting…" : "Start \(c.name)") {
                                starting = true
                                Task { await captains.start(c.name, on: c.host); starting = false }
                            }
                            .buttonStyle(.borderedProminent).disabled(starting)
                            Text("It picks up its plan and crew where it left off.").font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
                    // A remote Zur that runs needs a tab on the Mac to show its chat.
                    .task(id: c.id) { if c.pane != nil && c.host != nil { await captains.start(c.name, on: c.host) } }
                }
            } else {
                Text("This Zur is gone.").foregroundStyle(.secondary).frame(maxHeight: .infinity)
            }
        }
        .navigationTitle(c?.name ?? "Zur")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let c {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 8) {
                        PhoneZurFace(photo: captains.photos[c.id], name: c.name, size: 26, working: c.status == "working", pixel: c.pixel)
                            .overlay(alignment: .bottomTrailing) { Circle().fill(ZurStatus.color(c.status)).frame(width: 8, height: 8) }
                        VStack(alignment: .leading, spacing: 0) {
                            Text(c.name).font(.headline)
                            Text(ZurStatus.word(c.status)).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                ToolbarItem(placement: .primaryAction) { Button("Digest and Wake-ups", systemImage: "info.circle") { infoOpen = true } }
            }
        }
        .sheet(isPresented: $infoOpen) { if let c { PhoneZurInfo(captain: c) } }
    }
}

extension PhoneCaptains {
    /// `c`'s team as its pill and sheet show it: its crew, then everyone under it with their crews.
    func teamRows(of c: Captain) -> [TeamRow] { TeamRow.rows(lead: c, team: team(of: c)) { self.asks(of: $0).count } }
}

/// The Zur's team on its page, in one pill under its title: up to four faces, whoever needs you first, and
/// "1 needs you · 2 working" (else "all quiet"). A tap opens the team's sheet. Nothing in it moves: the chat
/// under it keeps the eye.
private struct PhoneTeamPill: View {
    let captain: Captain
    @ObservedObject private var captains = PhoneCaptains.shared
    @State private var open = false
    @ScaledMetric(relativeTo: .subheadline) private var face: CGFloat = 22

    var body: some View {
        let rows = captains.teamRows(of: captain), parts = TeamGroup.pill(rows.map(\.group))
        Button { open = true } label: {
            HStack(spacing: 8) {
                HStack(spacing: -7) {
                    ForEach(rows.sorted { $0.group.rawValue < $1.group.rawValue }.prefix(4)) { r in
                        TeamFace(row: r, size: face).overlay(Circle().strokeBorder(Color(uiColor: .systemBackground), lineWidth: 2))
                    }
                }
                Group {
                    if parts.isEmpty {
                        Text("all quiet").foregroundStyle(.secondary)
                    } else {
                        parts.enumerated().reduce(Text("")) { line, p in
                            line + Text(p.offset == 0 ? "" : " · ").foregroundStyle(.secondary)
                                + Text(p.element.text).foregroundStyle(TeamFace.tint(p.element.group)).fontWeight(p.element.group == .needsYou ? .semibold : .regular)
                        }
                    }
                }
                .font(.subheadline).lineLimit(1)
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.leading, rows.isEmpty ? 12 : 4).padding(.trailing, 12).padding(.vertical, 3)
            .background(Color(uiColor: .secondarySystemFill), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .padding(.bottom, 6)
        .accessibilityLabel("Team of \(captain.name): " + (parts.isEmpty ? "all quiet" : parts.map(\.text).joined(separator: ", ")))
        .accessibilityHint("Shows who works, who waits and what needs you")
        .sheet(isPresented: $open) { PhoneTeamSheet(captain: captain) }
        #if DEBUG
        .onAppear { if ["YES", "large"].contains(UserDefaults.standard.string(forKey: "sampleTeamSheet")) { open = true } }
        #endif
    }
}

/// A team row's face: a Zur's picture or pixel avatar, still; a crew member's initial.
private struct TeamFace: View {
    let row: TeamRow
    let size: CGFloat
    @ObservedObject private var captains = PhoneCaptains.shared
    var body: some View {
        if let crew = row.crew {
            let name = crew.label.isEmpty ? crew.pane : crew.label
            Text(name.first.map { String($0).uppercased() } ?? "?").font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(.secondary)
                .frame(width: size, height: size).background(Color(uiColor: .tertiarySystemFill), in: Circle()).background(Color(uiColor: .systemBackground), in: Circle())
        } else {
            PhoneZurFace(photo: captains.photos[row.zur.id], name: row.zur.name, size: size, pixel: row.zur.pixel)
        }
    }

    /// The colour a group's words wear in the pill.
    static func tint(_ g: TeamGroup) -> Color {
        g.rawValue <= TeamGroup.working.rawValue ? ZurStatus.textColor(g.status) : .secondary
    }
}

/// The lead's team, grouped: Needs you (its requests, answered as on its card, and the permission prompts of its
/// members and crew, Yes and No as in "Waiting on you"), Failed, Working, Waiting, Done; then members on hosts not
/// read here, greyed. A member opens its page here; a crew agent its pane on the Mac.
private struct PhoneTeamSheet: View {
    let captain: Captain
    @ObservedObject private var captains = PhoneCaptains.shared
    @Environment(\.dismiss) private var dismiss
    @State private var path: [String] = []
    @State private var detent = PresentationDetent.medium

    var body: some View {
        let c = captains.list.first { $0.id == captain.id } ?? captain
        let rows = captains.teamRows(of: c), team = captains.team(of: c)
        let ids = Set(([c] + team).map(\.id))
        let requests = captains.requests.filter { ids.contains($0.asker.id) }
        NavigationStack(path: $path) {
            List {
                ForEach(TeamGroup.allCases, id: \.self) { g in
                    let shown = rows.filter { $0.group == g }
                    if !shown.isEmpty || (g == .needsYou && !requests.isEmpty) {
                        Section(g.title) {
                            if g == .needsYou {
                                // One this lead holds has its card above the chat already: here only a line that leads to it.
                                ForEach(requests) { r in
                                    if r.holder.id == c.id { askLine(r) } else { PhoneNeedCard(captain: r.holder, need: r.need).listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)) }
                                }
                            }
                            // One that only asks is its request's line above: no second row for it.
                            ForEach(g == .needsYou ? shown.filter { $0.status == "blocked" } : shown) { r in
                                if g == .needsYou && r.status == "blocked", let pane = r.pane { prompt(r, pane: pane) } else { row(r) }
                            }
                        }
                    }
                }
                let away = ([c] + team).flatMap { z in captains.unreadMembers(of: z).map { (lead: z, key: $0) } }
                if !away.isEmpty {
                    Section("On other devices") {
                        ForEach(away, id: \.key) { lead, key in
                            let seen = lead.remoteSeen?[key], name = String(key[..<(key.lastIndex(of: "@") ?? key.endIndex)])
                            line(name: key, status: seen?.status ?? "closed", message: seen?.reachable == false ? "Out of reach" : seen?.message ?? "") {
                                PhoneZurFace(photo: nil, name: name, size: 26)
                            }
                            .opacity(0.5)
                        }
                    }
                }
            }
            .navigationTitle("Team of \(c.name)").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .navigationDestination(for: String.self) { value in
                if value.hasPrefix("zur:") {
                    CaptainDetail(id: String(value.dropFirst(4)))
                } else if let r = rows.first(where: { "prompt:\($0.id)" == value }), let pane = r.pane {
                    ScrollView {
                        if let record = captains.prompt(pane, of: r.zur) {
                            ApprovalCard(pane: pane, record: record, agent: r.crew?.agent ?? r.zur.agent, openChat: { open(r) }, done: { path.removeAll() })
                                .padding(.horizontal)
                        } else {
                            ContentUnavailableView("Answered elsewhere", systemImage: "checkmark.circle", description: Text("This prompt isn't waiting any more."))
                        }
                    }
                    .navigationTitle(r.name).navigationBarTitleDisplayMode(.inline)
                }
            }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .onChange(of: path) { if !path.isEmpty { detent = .large } }
        #if DEBUG
        .onAppear { if UserDefaults.standard.string(forKey: "sampleTeamSheet") == "large" { detent = .large } }
        #endif
        .modifier(MacLook())
    }

    /// A request whose card is above the chat: who asks what; a tap closes the sheet, onto the card.
    private func askLine(_ r: ZurRequest) -> some View {
        Button { dismiss() } label: {
            HStack(spacing: 10) {
                Image(systemName: "questionmark").font(.caption.bold()).foregroundStyle(.white).frame(width: 26, height: 26).background(.orange, in: Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(r.asker.name) asks: \(r.need.text)").font(.subheadline).lineLimit(1)
                    Text("Answer on its card above the chat").font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .foregroundStyle(.primary)
        .accessibilityHint("Closes the team, onto the card")
    }

    /// A member's page, here in the sheet; a crew agent's pane on the Mac.
    private func open(_ r: TeamRow) {
        if let crew = r.crew { dismiss(); captains.openCrew(crew, of: r.zur) } else { path.append("zur:\(r.zur.id)") }
    }

    /// A permission prompt, as in "Waiting on you": Yes and No while its menu is confirmed, else Open.
    private func prompt(_ r: TeamRow, pane: String) -> some View {
        let asking = captains.prompt(pane, of: r.zur)
        return PromptRow(name: r.name, place: r.crew == nil ? "Zur" : "\(r.zur.name)'s crew", asking: asking,
                         said: r.message.isEmpty ? ZurStatus.word("blocked") : plainLine(r.message),
                         since: asking?.prompt.map(ZursList.since), sending: captains.sending.contains(pane),
                         open: { open(r) }, more: { path.append("prompt:\(r.id)") }, answer: { captains.answer(pane, $0, asking) })
    }

    private func row(_ r: TeamRow) -> some View {
        Button { open(r) } label: {
            line(name: r.name, tag: r.crew == nil ? r.zur.host?.name : "crew of \(r.zur.name)", status: r.status, message: r.message) {
                TeamFace(row: r, size: 26)
            }
        }
        .foregroundStyle(.primary)
        .contextMenu {
            if !r.message.isEmpty { Button("Copy Latest Message", systemImage: "doc.on.doc") { UIPasteboard.general.string = r.message } }
            if let crew = r.crew {
                Button("Release from Crew", systemImage: "person.badge.minus") { Task { await captains.run(["release", crew.pane], on: r.zur.host) } }
            }
        }
    }

    /// One line of the sheet: face with its status, name and tag, and what it's doing on one line.
    private func line(name: String, tag: String? = nil, status: String, message: String, @ViewBuilder face: () -> some View) -> some View {
        let said = plainLine(message)
        return HStack(spacing: 10) {
            face().statusMark(status, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if let tag { Text(tag).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Text(said.isEmpty ? ZurStatus.word(status) : said).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel([name, tag, ZurStatus.word(status), said].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
    }
}

/// What the Zur keeps besides its chat: its picture, team lead, digest and wake-ups; for the Mac's Zurs, their places.
private struct PhoneZurInfo: View {
    let captain: Captain
    @ObservedObject private var captains = PhoneCaptains.shared
    @Environment(\.dismiss) private var dismiss
    @State private var when = "weekdays 09:00"
    @State private var wakeText = ""
    @State private var places: [String] = []
    @State private var placeText = ""

    var body: some View {
        let c = captains.list.first { $0.id == captain.id } ?? captain
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        PhoneZurFace(photo: captains.photos[c.id], name: c.name, size: 48, pixel: c.pixel)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(ZurStatus.word(c.status))
                            Text(([(c.agent as NSString).lastPathComponent] + (c.host.map { [$0.name] } ?? []) + [c.cwd]).joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    ZurPhotoPicker(title: c.avatar == nil ? "Choose Picture" : "Change Picture") { picture in
                        Task { await captains.run(["avatar", c.name, picture], on: c.host) }
                    }
                }
                Section {
                    // Each pick is saved at once; it shows beside the picture and hops onto a prompt that tags it.
                    PixelAvatarPicker(avatar: Binding(get: { c.pixel.avatar }, set: { a in Task { await captains.run(["pixel", c.name, a, c.pixel.color], on: c.host) } }),
                                      color: Binding(get: { c.pixel.color }, set: { k in Task { await captains.run(["pixel", c.name, c.pixel.avatar, k], on: c.host) } }))
                        .padding(.vertical, 4)
                } header: { Text("Pixel Avatar") }
                Section {
                    // The lead is set on the Mac, where its Zurs are; a remote Zur is named NAME@HOST there.
                    Picker("Team lead", selection: Binding(get: { captains.lead(of: c).flatMap { $0.host == nil ? $0.name : nil } ?? "" }, set: { lead in
                        let name = c.host.map { "\(c.name)@\($0.name)" } ?? c.name
                        Task { await captains.run(["lead", name] + (lead.isEmpty ? ["--clear"] : [lead])) }
                    })) {
                        Text("None").tag("")
                        ForEach(captains.list.filter { $0.host == nil && $0.id != c.id }) { Text($0.name).tag($0.name) }
                    }
                } footer: {
                    if let problem = captains.problem { Text(problem).foregroundStyle(.red) }
                }
                Section("Digest") {
                    PhoneMarkdown(text: c.digest.isEmpty ? "Nothing yet." : c.digest).textSelection(.enabled)
                }
                Section {
                    ForEach(Array((c.wake ?? []).enumerated()), id: \.offset) { i, w in
                        VStack(alignment: .leading) {
                            Text(w.when).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text(w.text)
                        }
                        .swipeActions { Button("Remove", role: .destructive) { Task { await captains.run(["wake", c.name, "remove", "\(i + 1)"], on: c.host) } } }
                    }
                    TextField("When: weekdays 09:00, every 2h", text: $when).autocorrectionDisabled().textInputAutocapitalization(.never)
                    TextField("What to do", text: $wakeText)
                    Button("Add Wake-up") {
                        let t = wakeText.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task { if await captains.run(["wake", c.name, "add", when, "--", t], on: c.host) != nil { wakeText = "" } }
                    }
                    .disabled(wakeText.trimmingCharacters(in: .whitespaces).isEmpty)
                } header: { Text("Wake-ups") }
                if c.host == nil {
                    Section {
                        ForEach(places, id: \.self) { place in
                            Text(place).lineLimit(1).truncationMode(.head)
                                .swipeActions { Button("Remove", role: .destructive) { Task { await captains.run(["places", "remove", place]); await loadPlaces() } } }
                        }
                        TextField("Folder on your Mac", text: $placeText).autocorrectionDisabled().textInputAutocapitalization(.never)
                        Button("Add Place") {
                            let path = placeText.trimmingCharacters(in: .whitespacesAndNewlines)
                            Task { if await captains.run(["places", "add", path]) != nil { placeText = "" }; await loadPlaces() }
                        }
                        .disabled(placeText.trimmingCharacters(in: .whitespaces).isEmpty)
                    } header: { Text("Places") } footer: { Text("Folders every Zur on this machine may send its crew to.") }
                }
            }
            .task { if captain.host == nil { await loadPlaces() } }
            .navigationTitle(c.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .modifier(MacLook())
    }

    private func loadPlaces() async {
        if let out = await captains.run(["places", "--json"]), let read = try? JSONDecoder().decode([String].self, from: Data(out.utf8)) { places = read }
    }
}

private struct PhoneNeedCard: View {
    let captain: Captain, need: CaptainNeed
    @State private var answer = ""
    @State private var sending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(need.kind.capitalized).font(.caption.weight(.semibold))
                Spacer()
                Text("from \(need.label?.isEmpty == false ? need.label! : need.pane ?? captain.name)" + (need.zur.flatMap { $0 == captain.name || (need.label ?? "").contains($0) ? nil : " · \($0)" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(need.text).textSelection(.enabled)
            TextField("Answer", text: $answer, axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(1...5)
            HStack {
                if need.kind == "approval" {
                    Button("Deny") { reply("Denied.") }.buttonStyle(.bordered).tint(.red)
                    Button("Approve") { reply("Approved.") }.buttonStyle(.borderedProminent)
                }
                Button("Send") { reply(answer) }.buttonStyle(.bordered).disabled(answer.trimmingCharacters(in: .whitespaces).isEmpty)
                Spacer()
                Button("Dismiss", role: .destructive) {
                    Task { await PhoneCaptains.shared.run(["answer", captain.name, "\(need.id)", "--drop"], on: captain.host) }
                }
                .buttonStyle(.borderless)
            }
            .disabled(sending)
        }
        .padding(12)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func reply(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        sending = true
        Task {
            if await PhoneCaptains.shared.run(["answer", captain.name, "\(need.id)", "--", text], on: captain.host) != nil { answer = "" }
            sending = false
        }
    }
}

/// A new Zur on the Mac or one of its remote hosts, in a folder one of that machine's panes is in or, without one,
/// in any of that machine's places; optionally in a team led by one of the Mac's Zurs.
private struct NewCaptainScreen: View {
    @ObservedObject private var mac = MacClient.shared
    @ObservedObject private var captains = PhoneCaptains.shared
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    /// The host it runs on: "" for the Mac, else a ZurHost id.
    @State private var hostID = ""
    @State private var agent = "claude"
    @State private var folder = ""
    @State private var lead = ""
    @State private var goal = ""
    @State private var picture: String?
    @State private var working = false
    @State private var problem: String?

    private var slug: String { Captain.slug(name) }
    private var host: ZurHost? { captains.hosts.first { $0.id == hostID } }
    /// The chosen machine's panes' folders, for picking one on the phone.
    private var folders: [String] {
        let all = mac.sessions.filter { $0.remote?.id == host?.id }.flatMap { $0.blocks.values.compactMap(\.folder) }
        return Array(Set(all)).sorted()
    }
    /// Why Create is off, said in the form rather than left to a button that does nothing.
    private var missing: String? {
        if slug.isEmpty { return "Give the Zur a name." }
        if captains.list.contains(where: { $0.name == slug && $0.host?.id == host?.id }) { return "There is a Zur called \(slug) there already." }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        PhoneZurFace(photo: picture.flatMap { Data(base64Encoded: $0) }.flatMap(UIImage.init(data:)), name: slug.isEmpty ? "?" : slug, size: 56)
                        VStack(alignment: .leading, spacing: 8) {
                            ZurPhotoPicker(title: picture == nil ? "Choose Picture" : "Change Picture") { picture = $0 }
                            if picture != nil { Button("Remove Picture", role: .destructive) { picture = nil } }
                        }
                        .buttonStyle(.borderless)
                    }
                    TextField("Name", text: $name)
                    if !slug.isEmpty && slug != name { LabeledContent("Saved as", value: slug) }
                    if !captains.hosts.isEmpty {
                        Picker("Runs on", selection: $hostID) {
                            Text("Mac").tag("")
                            ForEach(captains.hosts, id: \.id) { Text($0.name).tag($0.id) }
                        }
                    }
                    Picker("Team lead", selection: $lead) {
                        Text("None").tag("")
                        ForEach(captains.list.filter { $0.host == nil }) { Text($0.name).tag($0.name) }
                    }
                }
                Section {
                    Picker("Agent", selection: $agent) {
                        Text("Claude Code").tag("claude")
                        Text("Codex").tag("codex")
                        Text("Pi").tag("pi")
                    }
                    Picker("Folder", selection: $folder) {
                        Text("Any of your places").tag("")
                        ForEach(folders, id: \.self) { Text(($0 as NSString).lastPathComponent).tag($0) }
                    }
                    TextField("Goal", text: $goal, axis: .vertical).lineLimit(3...6)
                } footer: {
                    if folder.isEmpty { Text("Without a folder it starts in its own and sends its crew to any of your places.") }
                }
                if let text = problem ?? missing {
                    Text(text).foregroundStyle(problem == nil ? Color.secondary : Color.red)
                }
            }
            .navigationTitle("New Zur")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: hostID) { folder = ""; problem = nil }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { create() }.disabled(missing != nil || working)
                }
            }
        }
    }

    private func create() {
        working = true
        problem = nil
        let name = slug, host = host
        var args = ["new", name, "--agent", agent] + (folder.isEmpty ? [] : ["--cwd", folder])
        let lead = lead
        if host == nil && !lead.isEmpty { args += ["--lead", lead] }
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        if !goal.isEmpty { args += ["--goal", goal] }
        Task {
            defer { working = false }
            let captains = PhoneCaptains.shared
            guard await captains.run(args, on: host) != nil else { problem = captains.problem; return }
            if let picture { await captains.run(["avatar", name, picture], on: host) }
            // A remote Zur joins a Mac Zur's team on the Mac.
            if let host, !lead.isEmpty { await captains.run(["lead", "\(name)@\(host.name)", lead]) }
            await captains.refresh()
            await captains.start(name, on: host)
            dismiss()
        }
    }
}

#if DEBUG
/// The mockup's Zurs, for screenshots without a Mac: launched with `-sampleZurs YES` it shows the Zurs list, with
/// `-sampleZurPage ID` too a Zur's page. Nothing connects to a Mac.
struct SampleZurs: View {
    var body: some View {
        Group {
            if let id = UserDefaults.standard.string(forKey: "sampleZurPage"), !id.isEmpty {
                NavigationStack { CaptainDetail(id: id).navigationDestination(for: String.self) { CaptainDetail(id: String($0.dropFirst(4))) } }
                    .modifier(MacLook())
            } else {
                CaptainsScreen()
            }
        }
        .onAppear { PhoneCaptains.shared.preview(Self.zurs, prompts: Self.prompts) }
    }

    static let prompts: [String: ProgramStatus] = [
        "t41": ProgramStatus(state: "blocked", kind: "permission", title: "Run a command", msg: "Push the branch for review",
                             prompt: "a1b2c3", detail: "git push origin rs-approval-ui",
                             options: ["Yes", "Yes, and don’t ask again for git push commands in /Users/me/Projects/Zurafa",
                                       "No, and tell Claude what to do differently (esc)"], seen: 4096, cursor: 1),
        "t5": ProgramStatus(state: "blocked", kind: "permission", title: "Run a command", prompt: "d4e5f6",
                            detail: "pnpm test --filter billing",
                            options: ["Yes, proceed (y)", "Yes, and don't ask again for commands that start with `pnpm test` (p)",
                                      "No, and tell Codex what to do differently (esc)"],
                            seen: 2048, cursor: 1),
        "t42": ProgramStatus(state: "blocked", kind: "permission", title: "Edit deploy.yml", prompt: "e7f8",
                             detail: "/Users/me/Projects/site/.github/workflows/deploy.yml", options: nil),
    ]

    static let zurs: [Captain] = {
        let crew = { (pane: String, label: String, status: String, message: String) -> [String: Any] in
            ["pane": pane, "label": label, "status": status, "message": message]
        }
        let zurs: [[String: Any]] = [
            ["name": "giratina", "pane": "t1", "status": "done", "message": "Passed the iPhone Zurs page rework to Ampharos with your full request.",
             "crew": [crew("t41", "prompt-test", "blocked", "Claude needs your permission"), crew("t42", "deploy-fix", "blocked", "Claude needs your permission")],
             "needs": [["id": 3, "kind": "approval", "text": "OK to merge rs-ios-zurs into main?", "zur": "reshiram"]]],
            ["name": "ampharos", "lead": "giratina", "pane": "t2", "status": "working", "message": "Summarizing live Zur list fields"],
            ["name": "reshiram", "lead": "giratina", "pane": "t3", "status": "done", "message": "Zurafa 0.1.64 is out on Mac, Windows and iPhone.",
             "crew": [crew("t31", "island-ring", "working", "Ring in the Island, last polish"), crew("t32", "chat-width", "error", "Build failed: ChatList.swift:176")]],
            ["name": "victini", "lead": "giratina", "pane": "t4", "status": "idle", "message": "Waits for Reshiram's branch.",
             "crew": [crew("t52", "quote-check", "done", "All seven pages loaded.")]],
            ["name": "rayquaza", "agent": "codex", "pane": "t5", "status": "blocked", "message": "Running pnpm test in elbe-tool"],
            ["name": "latias", "lead": "rayquaza", "pane": "t6", "status": "working", "message": "Running the billing tests",
             "crew": [crew("t61", "months-bundle-fix", "done", "Fixed all three bugs, one commit."), crew("t62", "m1-06-auth", "error", "Tests failed: 2 of 14")]],
            ["name": "entei", "lead": "rayquaza", "pane": "t7", "status": "idle", "message": ""],
            ["name": "hermes", "status": "closed", "message": ""],
        ]
        return zurs.map { fields in
            let all = fields.merging(["agent": "claude", "cwd": "/Users/me/Projects", "dir": "/", "digest": "", "crew": [] as [Any]]) { a, _ in a }
            var c = try! JSONDecoder().decode(Captain.self, from: JSONSerialization.data(withJSONObject: all))
            if c.name == "hermes" { c.host = ZurHost(id: "vps", name: "vps", session: "s2") }
            return c
        }
    }()
}
#endif

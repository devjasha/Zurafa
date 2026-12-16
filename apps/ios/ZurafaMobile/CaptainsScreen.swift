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
    var needCount: Int { list.reduce(0) { $0 + $1.openNeeds.count } }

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
        list = fresh
    }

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

private func statusColor(_ status: String) -> Color {
    switch status {
    case "working": Color(red: 0.95, green: 0.74, blue: 0.36)
    case "blocked", "error": Color(red: 0.93, green: 0.52, blue: 0.60)
    case "done": Color(red: 0.50, green: 0.78, blue: 0.56)
    case "idle": Color(red: 0.57, green: 0.65, blue: 0.68)
    default: .secondary.opacity(0.5)
    }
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

/// Every Zur as a conversation: its face, name and latest word, a dot while it waits on you; a team's members
/// under their lead. A row pushes "zur:ID".
struct ZursList: View {
    @ObservedObject private var captains = PhoneCaptains.shared
    @State private var query = ""
    @State private var creating = false

    var body: some View {
        let shown = captains.tree.filter { e in query.isEmpty || e.captain.name.localizedCaseInsensitiveContains(query) || e.captain.message.localizedCaseInsensitiveContains(query) }
        List {
            if captains.list.isEmpty {
                Text("A Zur is an agent on your Mac, or on one of its remote hosts, that leads a crew of agents, keeps its plan in files, and only asks you what needs you.")
                    .foregroundStyle(.secondary).listRowSeparator(.hidden)
            }
            ForEach(shown, id: \.captain.id) { e in
                // A chat list, not a settings list: the link without its chevron.
                ZurRow(captain: e.captain).background { NavigationLink(value: "zur:\(e.captain.id)") { EmptyView() }.opacity(0) }
                    .padding(.leading, CGFloat(e.depth) * 28)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .searchable(text: $query, prompt: "Search")
        .toolbar { ToolbarItem(placement: .primaryAction) { Button("New Zur", systemImage: "plus") { creating = true } } }
        .sheet(isPresented: $creating) { NewCaptainScreen() }
        .refreshable { await captains.refresh() }
        .task { await captains.poll() }
    }
}

private struct ZurRow: View {
    let captain: Captain
    @ObservedObject private var captains = PhoneCaptains.shared

    var body: some View {
        let c = captain
        HStack(spacing: 14) {
            PhoneZurFace(photo: captains.photos[c.id], name: c.name, size: 44, working: c.status == "working", pixel: c.pixel)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(c.name).font(.headline).lineLimit(1)
                    if let host = c.host { Text(host.name).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Text(preview).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if !c.openNeeds.isEmpty {
                Circle().fill(Color.accentColor).frame(width: 10, height: 10)
                    .accessibilityLabel("\(c.openNeeds.count) waiting on you")
            }
        }
        .padding(.vertical, 6)
    }

    /// What it asks of you first, else its latest word as plain text.
    private var preview: String {
        if let need = captain.openNeeds.first { return need.text }
        let said = (try? AttributedString(markdown: captain.message, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            .map { String($0.characters) } ?? captain.message
        let line = said.split(whereSeparator: \.isNewline).joined(separator: " ")
        if !line.isEmpty { return line }
        return captain.status == "closed" ? "Not running" : "No messages yet"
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
                if !captains.members(of: c).isEmpty || !captains.unreadMembers(of: c).isEmpty || !c.crew.isEmpty { PhoneTeamRow(captain: c) }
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
                            .overlay(alignment: .bottomTrailing) { Circle().fill(statusColor(c.status)).frame(width: 8, height: 8) }
                        VStack(alignment: .leading, spacing: 0) {
                            Text(c.name).font(.headline)
                            Text(c.status == "closed" ? "Not running" : c.status.capitalized).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                ToolbarItem(placement: .primaryAction) { Button("Digest and Wake-ups", systemImage: "info.circle") { infoOpen = true } }
            }
        }
        .sheet(isPresented: $infoOpen) { if let c { PhoneZurInfo(captain: c) } }
    }
}

/// The Zur's team in one scrolling row of avatar buttons: the Zurs it leads (a tap pushes "zur:ID"; one on a host not
/// read here is greyed, from what this Zur's machine last saw of it), then after a thin line its crew as smaller
/// initial circles (a tap opens the pane on the Mac). A long press shows the latest word.
private struct PhoneTeamRow: View {
    let captain: Captain
    @ObservedObject private var captains = PhoneCaptains.shared
    @ObservedObject private var mac = MacClient.shared

    var body: some View {
        let members = captains.members(of: captain), unread = captains.unreadMembers(of: captain)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(members) { m in
                    NavigationLink(value: "zur:\(m.id)") {
                        avatar(name: m.name, status: m.status, size: 40, needs: m.openNeeds.count) {
                            PhoneZurFace(photo: captains.photos[m.id], name: m.name, size: 40, working: m.status == "working", pixel: m.pixel)
                        }
                    }
                    .buttonStyle(.plain)
                    .contextMenu { copy(m.message) } preview: {
                        preview(name: m.host.map { "\(m.name) · \($0.name)" } ?? m.name, status: m.status, message: m.message) {
                            PhoneZurFace(photo: captains.photos[m.id], name: m.name, size: 40, pixel: m.pixel)
                        }
                    }
                }
                ForEach(unread, id: \.self) { key in
                    let seen = captain.remoteSeen?[key], name = String(key[..<(key.lastIndex(of: "@") ?? key.endIndex)])
                    let status = seen?.status ?? "closed", message = seen?.reachable == false ? "Out of reach" : seen?.message ?? ""
                    avatar(name: name, status: status, size: 40, needs: 0) { PhoneZurFace(photo: nil, name: name, size: 40) }
                        .opacity(0.45)
                        .contextMenu { copy(message) } preview: {
                            preview(name: key, status: status, message: message) { PhoneZurFace(photo: nil, name: name, size: 40) }
                        }
                }
                if !captain.crew.isEmpty {
                    if !members.isEmpty || !unread.isEmpty {
                        Rectangle().fill(.separator).frame(width: 1, height: 36).padding(.top, 4)
                    }
                    ForEach(captain.crew) { m in
                        let name = m.label.isEmpty ? m.pane : m.label
                        // A remote crew's panes are the host's: the Mac gets a tab attached to it, and that opens.
                        Button { openCrew(m) } label: {
                            avatar(name: name, status: m.status, size: 32, needs: 0) { initial(name, size: 32) }.padding(.top, 4)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            copy(m.message)
                            Button("Release from Crew", systemImage: "person.badge.minus") {
                                Task { await captains.run(["release", m.pane], on: captain.host) }
                            }
                        } preview: {
                            preview(name: name, status: m.status, message: m.message) { initial(name, size: 40) }
                        }
                    }
                }
            }
            .padding(.horizontal).padding(.vertical, 8)
        }
    }

    /// A face over its name: a status dot, a ring while it works, a red badge for what it asks of you.
    private func avatar(name: String, status: String, size: CGFloat, needs: Int, @ViewBuilder face: () -> some View) -> some View {
        VStack(spacing: 4) {
            face()
                .overlay(alignment: .bottomTrailing) {
                    Circle().fill(statusColor(status)).frame(width: max(8, size * 0.28), height: max(8, size * 0.28))
                        .overlay(Circle().strokeBorder(Color(uiColor: .systemBackground), lineWidth: 2))
                }
                .padding(2)
                .overlay { if status == "working" { Circle().strokeBorder(statusColor(status), lineWidth: 2) } }
                .overlay(alignment: .topTrailing) {
                    if needs > 0 {
                        Text("\(needs)").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15).background(.red, in: Capsule())
                            .offset(x: 4, y: -3)
                    }
                }
            Text(name).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).frame(width: 52)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), \(status == "closed" ? "not running" : status)" + (needs > 0 ? ", \(needs) waiting on you" : ""))
    }

    /// Opens crew member `m`: its pane on the Mac, or for a remote Zur the Mac's tab attached to it.
    private func openCrew(_ m: CaptainCrew) {
        guard let host = captain.host else { mac.openPane = m.pane; captains.open = false; return }
        Task {
            guard let pane = await captains.attach(m.pane, on: host, label: m.label.isEmpty ? m.pane : m.label, session: m.session, agent: m.agent, background: false) else { return }
            mac.openPane = pane
            captains.open = false
        }
    }

    private func initial(_ name: String, size: CGFloat) -> some View {
        Text(name.first.map { String($0).uppercased() } ?? "?").font(.system(size: size * 0.4, weight: .semibold)).foregroundStyle(.secondary)
            .frame(width: size, height: size).background(.quaternary, in: Circle())
    }

    @ViewBuilder private func copy(_ message: String) -> some View {
        if !message.isEmpty { Button("Copy Latest Message", systemImage: "doc.on.doc") { UIPasteboard.general.string = message } }
    }

    private func preview(name: String, status: String, message: String, @ViewBuilder face: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                face()
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.headline)
                    Text(status == "closed" ? "Not running" : status.capitalized).font(.caption).foregroundStyle(.secondary)
                }
            }
            let said = message.isEmpty ? "No messages yet" : message
            Text((try? AttributedString(markdown: said, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(said))
                .font(.subheadline).foregroundStyle(.secondary).lineLimit(8)
        }
        .padding(16).frame(width: 300, alignment: .leading)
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
                            Text(c.status == "closed" ? "Not running" : c.status.capitalized)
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
                if need.kind == "approval" { Button("Approve") { reply("Approved.") }.buttonStyle(.borderedProminent) }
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

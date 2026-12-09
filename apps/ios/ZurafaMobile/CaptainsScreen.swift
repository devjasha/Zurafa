import AgentChat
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

    func refresh() async {
        let hosts = hosts
        await withTaskGroup(of: (String, [Captain]?).self) { group in
            group.addTask { ("", await Self.read(nil)) }
            for host in hosts { group.addTask { (host.id, await Self.read(host)) } }
            for await (id, fresh) in group { if let fresh { byHost[id] = fresh } }
        }
        byHost = byHost.filter { entry in entry.key.isEmpty || hosts.contains { $0.id == entry.key } }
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

    /// Shows the Zur's pane, starting it if closed; a remote one in a tab of its host's workspace on the Mac.
    func open(_ name: String, on host: ZurHost?) async {
        let mac = MacClient.shared
        guard let host else {
            let ws = mac.sessions.first { $0.remote == nil }?.sessionID
            guard let pane = await run(["start", name] + (ws.map { ["-s", $0] } ?? [])), !pane.isEmpty else { return }
            mac.openPane = pane
            open = false
            return
        }
        guard let remote = await run(["start", name], on: host), !remote.isEmpty else { return }
        let c = list.first { $0.name == name && $0.host == host }
        if let session = c?.session,
           let here = mac.sessions.filter({ $0.remote?.id == host.id }).flatMap({ s in s.blocks.filter { $0.value.resume?.session == session }.map(\.key) }).first {
            mac.openPane = here
            open = false
            return
        }
        do {
            let tab = try await mac.request(["type": .string("layout.tab"), "session": .string(host.session), "label": .string(name),
                                             "cols": .number(80), "rows": .number(24), "attach": .string(remote)])
            guard let pane = tab.terminal else { return }
            // Tells the tab which chat it shows, so its chat and picture find the Zur at once.
            if let c, let session = c.session {
                _ = try? await mac.request(["type": .string("layout.resume"), "block": .string(pane),
                                            "agent": .string((c.agent as NSString).lastPathComponent), "session": .string(session)])
            }
            mac.openPane = pane
            open = false
        } catch { problem = error.localizedDescription }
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

/// A Zur's picture, round, or its initial when it has none.
private struct PhoneZurFace: View {
    let photo: UIImage?
    let name: String
    var size: CGFloat = 36
    var body: some View {
        Group {
            if let photo {
                Image(uiImage: photo).resizable().scaledToFill()
            } else {
                Text(name.prefix(1).uppercased()).font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(.quaternary)
            }
        }
        .frame(width: size, height: size).clipShape(Circle())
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

/// The Zurs sheet: each Zur, by the machine it runs on, and a new one.
struct CaptainsScreen: View {
    @ObservedObject private var captains = PhoneCaptains.shared
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false

    var body: some View {
        NavigationStack {
            List {
                if captains.list.isEmpty {
                    Text("A Zur is an agent on your Mac, or on one of its remote hosts, that leads a crew of agents, keeps its plan in files, and only asks you what needs you.")
                        .foregroundStyle(.secondary)
                }
                let groups = [(nil as ZurHost?, "Mac")] + captains.hosts.map { ($0 as ZurHost?, $0.name) }
                ForEach(groups, id: \.1) { host, title in
                    let zurs = captains.list.filter { $0.host == host }
                    if !zurs.isEmpty {
                        Section(groups.count > 1 ? title : "") {
                            ForEach(zurs) { row($0) }
                        }
                    }
                }
            }
            .navigationTitle("Zurs")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { CaptainDetail(id: $0) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button("New Zur", systemImage: "plus") { creating = true } }
            }
            .sheet(isPresented: $creating) { NewCaptainScreen() }
            .refreshable { await captains.refresh() }
        }
        .modifier(MacLook())
        .task { await captains.poll() }
    }

    private func row(_ c: Captain) -> some View {
        NavigationLink(value: c.id) {
            HStack(spacing: 12) {
                PhoneZurFace(photo: captains.photos[c.id], name: c.name)
                    .overlay(alignment: .bottomTrailing) { Circle().fill(statusColor(c.status)).frame(width: 11, height: 11) }
                VStack(alignment: .leading) {
                    Text(c.name)
                    Text(c.status == "closed" ? "Not running" : "\(c.status.capitalized) · \(c.crew.count) in crew")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !c.openNeeds.isEmpty {
                    Text("\(c.openNeeds.count)").font(.caption.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 2).background(.red, in: Capsule())
                }
            }
        }
    }
}

/// One Zur: what it needs from you, its digest, its crew, its wake-ups, and a message to it.
private struct CaptainDetail: View {
    let id: String
    @ObservedObject private var captains = PhoneCaptains.shared
    @ObservedObject private var mac = MacClient.shared
    @State private var message = ""
    @State private var when = "weekdays 09:00"
    @State private var wakeText = ""

    var body: some View {
        let c = captains.list.first { $0.id == id }
        List {
            if let problem = captains.problem {
                Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary) }
            }
            if let c {
                Section {
                    HStack(spacing: 12) {
                        PhoneZurFace(photo: captains.photos[c.id], name: c.name, size: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Image(systemName: "circle.fill").font(.system(size: 8)).foregroundStyle(statusColor(c.status))
                                Text(c.status == "closed" ? "Not running" : c.status.capitalized)
                            }
                            Text(([(c.agent as NSString).lastPathComponent] + (c.host.map { [$0.name] } ?? [])).joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(c.pane == nil ? "Start" : "Open") { Task { await captains.open(c.name, on: c.host) } }.buttonStyle(.bordered)
                    }
                    if !c.message.isEmpty { Text(c.message).font(.callout).foregroundStyle(.secondary).lineLimit(4) }
                    ZurPhotoPicker(title: c.avatar == nil ? "Choose Picture" : "Change Picture") { picture in
                        Task { await captains.run(["avatar", c.name, picture], on: c.host) }
                    }
                }
                if !c.openNeeds.isEmpty {
                    Section("Needs you") {
                        ForEach(c.openNeeds) { PhoneNeedCard(captain: c, need: $0) }
                    }
                }
                Section("Digest") {
                    PhoneMarkdown(text: c.digest.isEmpty ? "Nothing yet." : c.digest).textSelection(.enabled)
                }
                Section("Crew") {
                    if c.crew.isEmpty { Text(c.pane == nil ? "Start the Zur to see its crew." : "No crew yet.").foregroundStyle(.secondary) }
                    ForEach(c.crew) { m in
                        // A remote crew's panes are the host's, not the Mac's: shown, not opened.
                        Button { if c.host == nil { mac.openPane = m.pane; captains.open = false } } label: {
                            HStack(alignment: .firstTextBaseline) {
                                Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(statusColor(m.status))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(m.label.isEmpty ? m.pane : m.label)
                                    if !m.message.isEmpty { Text(m.message).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                                }
                            }
                        }
                        .tint(.primary)
                        .swipeActions { Button("Release") { Task { await captains.run(["release", m.pane], on: c.host) } } }
                    }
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
            } else {
                Text("This Zur is gone.").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(c?.name ?? "Zur")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            if let c {
                HStack {
                    TextField("Message \(c.name)…", text: $message, axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(1...4)
                    Button("Send", systemImage: "arrow.up.circle.fill") { send(c) }
                        .labelStyle(.iconOnly).font(.title2)
                        .disabled(message.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.horizontal).padding(.vertical, 8).background(.bar)
            }
        }
    }

    private func send(_ c: Captain) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        message = ""
        Task { await captains.run(["send", c.name, "--", text], on: c.host) }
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
                Text("from \(need.label?.isEmpty == false ? need.label! : need.pane ?? captain.name)").font(.caption).foregroundStyle(.secondary)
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
        .padding(.vertical, 4)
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

/// A new Zur on the Mac or one of its remote hosts, working in a folder one of that machine's panes is in.
private struct NewCaptainScreen: View {
    @ObservedObject private var mac = MacClient.shared
    @ObservedObject private var captains = PhoneCaptains.shared
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    /// The host it runs on: "" for the Mac, else a ZurHost id.
    @State private var hostID = ""
    @State private var agent = "claude"
    @State private var folder = ""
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
        if folder.isEmpty { return folders.isEmpty ? "Open a pane in the folder it should work in first." : "Choose the folder it works in." }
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
                }
                Section {
                    Picker("Agent", selection: $agent) {
                        Text("Claude Code").tag("claude")
                        Text("Codex").tag("codex")
                        Text("Pi").tag("pi")
                    }
                    Picker("Folder", selection: $folder) {
                        Text("Choose…").tag("")
                        ForEach(folders, id: \.self) { Text(($0 as NSString).lastPathComponent).tag($0) }
                    }
                    TextField("Goal", text: $goal, axis: .vertical).lineLimit(3...6)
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
        var args = ["new", name, "--agent", agent, "--cwd", folder]
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        if !goal.isEmpty { args += ["--goal", goal] }
        Task {
            defer { working = false }
            let captains = PhoneCaptains.shared
            guard await captains.run(args, on: host) != nil else { problem = captains.problem; return }
            if let picture { await captains.run(["avatar", name, picture], on: host) }
            await captains.refresh()
            await captains.open(name, on: host)
            dismiss()
        }
    }
}

import SwiftUI

// Captains on the phone: the Mac's zurafa-orch `captain` commands, run through its daemon (`ui.orch`).
// The Mac's push tells you of a new request; this is where you answer it.

/// Every Captain, read from the Mac every few seconds while one of these screens is open.
@MainActor final class PhoneCaptains: ObservableObject {
    static let shared = PhoneCaptains()
    @Published private(set) var list: [Captain] = []
    @Published var open = false
    @Published var problem: String?
    var needCount: Int { list.reduce(0) { $0 + $1.openNeeds.count } }

    func refresh() async {
        guard let out = try? await MacOrch.run(["captain", "list", "--json"]),
              let fresh = try? JSONDecoder().decode([Captain].self, from: Data(out.utf8)), fresh != list else { return }
        list = fresh
    }

    /// Reads the Captains every 5 s until the calling view goes away.
    func poll() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(5))
        }
    }

    /// Runs `zurafa-orch captain ARGS` on the Mac; its output, nil on failure (said in `problem`).
    @discardableResult func run(_ args: [String]) async -> String? {
        defer { Task { await refresh() } }
        do {
            let out = try await MacOrch.run(["captain"] + args)
            problem = nil
            return out.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            problem = error.localizedDescription
            return nil
        }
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

/// The sessions screen's row for the Captains, with the number of requests waiting on you.
struct CaptainsButton: View {
    @ObservedObject private var captains = PhoneCaptains.shared
    var body: some View {
        Button { captains.open = true } label: {
            HStack {
                Label("Captains", systemImage: "person.3.sequence")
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

/// The Captains sheet: each Captain, and a new one.
struct CaptainsScreen: View {
    @ObservedObject private var captains = PhoneCaptains.shared
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false

    var body: some View {
        NavigationStack {
            List {
                if captains.list.isEmpty {
                    Text("A Captain is an agent on your Mac that leads a crew of agents, keeps its plan in files, and only asks you what needs you.")
                        .foregroundStyle(.secondary)
                }
                ForEach(captains.list) { c in
                    NavigationLink(value: c.name) {
                        HStack {
                            Image(systemName: "circle.fill").font(.system(size: 8)).foregroundStyle(statusColor(c.status))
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
            .navigationTitle("Captains")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { CaptainDetail(name: $0) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button("New Captain", systemImage: "plus") { creating = true } }
            }
            .sheet(isPresented: $creating) { NewCaptainScreen() }
            .refreshable { await captains.refresh() }
        }
        .modifier(MacLook())
        .task { await captains.poll() }
    }
}

/// One Captain: what it needs from you, its digest, its crew, its wake-ups, and a message to it.
private struct CaptainDetail: View {
    let name: String
    @ObservedObject private var captains = PhoneCaptains.shared
    @ObservedObject private var mac = MacClient.shared
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""
    @State private var when = "weekdays 09:00"
    @State private var wakeText = ""

    var body: some View {
        let c = captains.list.first { $0.name == name }
        List {
            if let problem = captains.problem {
                Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary) }
            }
            if let c {
                Section {
                    HStack {
                        Image(systemName: "circle.fill").font(.system(size: 8)).foregroundStyle(statusColor(c.status))
                        Text(c.status == "closed" ? "Not running" : c.status.capitalized)
                        Text("· \((c.agent as NSString).lastPathComponent)").foregroundStyle(.secondary)
                        Spacer()
                        Button(c.pane == nil ? "Start" : "Open") { open(c) }.buttonStyle(.bordered)
                    }
                    if !c.message.isEmpty { Text(c.message).font(.callout).foregroundStyle(.secondary).lineLimit(4) }
                }
                if !c.openNeeds.isEmpty {
                    Section("Needs you") {
                        ForEach(c.openNeeds) { PhoneNeedCard(captain: c.name, need: $0) }
                    }
                }
                Section("Digest") {
                    PhoneMarkdown(text: c.digest.isEmpty ? "Nothing yet." : c.digest).textSelection(.enabled)
                }
                Section("Crew") {
                    if c.crew.isEmpty { Text(c.pane == nil ? "Start the Captain to see its crew." : "No crew yet.").foregroundStyle(.secondary) }
                    ForEach(c.crew) { m in
                        Button { mac.openPane = m.pane; captains.open = false } label: {
                            HStack(alignment: .firstTextBaseline) {
                                Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(statusColor(m.status))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(m.label.isEmpty ? m.pane : m.label)
                                    if !m.message.isEmpty { Text(m.message).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                                }
                            }
                        }
                        .tint(.primary)
                        .swipeActions { Button("Release") { Task { await captains.run(["release", m.pane]) } } }
                    }
                }
                Section {
                    ForEach(Array((c.wake ?? []).enumerated()), id: \.offset) { i, w in
                        VStack(alignment: .leading) {
                            Text(w.when).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text(w.text)
                        }
                        .swipeActions { Button("Remove", role: .destructive) { Task { await captains.run(["wake", c.name, "remove", "\(i + 1)"]) } } }
                    }
                    TextField("When: weekdays 09:00, every 2h", text: $when).autocorrectionDisabled().textInputAutocapitalization(.never)
                    TextField("What to do", text: $wakeText)
                    Button("Add Wake-up") {
                        let t = wakeText.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task { if await captains.run(["wake", c.name, "add", when, "--", t]) != nil { wakeText = "" } }
                    }
                    .disabled(wakeText.trimmingCharacters(in: .whitespaces).isEmpty)
                } header: { Text("Wake-ups") }
            } else {
                Text("This Captain is gone.").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            if c != nil {
                HStack {
                    TextField("Message \(name)…", text: $message, axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(1...4)
                    Button("Send", systemImage: "arrow.up.circle.fill") { send() }
                        .labelStyle(.iconOnly).font(.title2)
                        .disabled(message.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.horizontal).padding(.vertical, 8).background(.bar)
            }
        }
    }

    private func open(_ c: Captain) {
        Task {
            let ws = mac.sessions.first?.sessionID
            guard let pane = await captains.run(["start", c.name] + (ws.map { ["-s", $0] } ?? [])), !pane.isEmpty else { return }
            mac.openPane = pane
            captains.open = false
        }
    }

    private func send() {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        message = ""
        Task { await captains.run(["send", name, "--", text]) }
    }
}

private struct PhoneNeedCard: View {
    let captain: String, need: CaptainNeed
    @State private var answer = ""
    @State private var sending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(need.kind.capitalized).font(.caption.weight(.semibold))
                Spacer()
                Text("from \(need.label?.isEmpty == false ? need.label! : need.pane ?? captain)").font(.caption).foregroundStyle(.secondary)
            }
            Text(need.text).textSelection(.enabled)
            TextField("Answer", text: $answer, axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(1...5)
            HStack {
                if need.kind == "approval" { Button("Approve") { reply("Approved.") }.buttonStyle(.borderedProminent) }
                Button("Send") { reply(answer) }.buttonStyle(.bordered).disabled(answer.trimmingCharacters(in: .whitespaces).isEmpty)
                Spacer()
                Button("Dismiss", role: .destructive) {
                    Task { await PhoneCaptains.shared.run(["answer", captain, "\(need.id)", "--drop"]) }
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
            if await PhoneCaptains.shared.run(["answer", captain, "\(need.id)", "--", text]) != nil { answer = "" }
            sending = false
        }
    }
}

/// A new Captain on the Mac, working in a folder one of its panes is in.
private struct NewCaptainScreen: View {
    @ObservedObject private var mac = MacClient.shared
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var agent = "claude"
    @State private var folder = ""
    @State private var goal = ""
    @State private var working = false
    @State private var problem: String?

    /// The local panes' folders, for picking one on the phone.
    private var folders: [String] {
        let all = mac.sessions.filter { $0.remote == nil }.flatMap { $0.blocks.values.compactMap(\.pwd) }
        return Array(Set(all)).sorted()
    }
    private var validName: Bool { name.range(of: "^[a-z0-9][a-z0-9_-]{0,39}$", options: .regularExpression) != nil }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name (lowercase)", text: $name).autocorrectionDisabled().textInputAutocapitalization(.never)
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
                if let problem { Text(problem).foregroundStyle(.red) }
            }
            .navigationTitle("New Captain")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { create() }.disabled(!validName || folder.isEmpty || working)
                }
            }
        }
    }

    private func create() {
        working = true
        var args = ["new", name, "--agent", agent, "--cwd", folder]
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        if !goal.isEmpty { args += ["--goal", goal] }
        Task {
            defer { working = false }
            let captains = PhoneCaptains.shared
            guard await captains.run(args) != nil else { problem = captains.problem; return }
            let ws = mac.sessions.first { $0.remote == nil }?.sessionID
            await captains.run(["start", name] + (ws.map { ["-s", $0] } ?? []))
            dismiss()
        }
    }
}

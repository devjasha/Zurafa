import AppKit
import MarkdownUI
import SwiftUI

// Captains: long-lived agents that lead a crew of agent panes (zurafa-orch's `captain`). Their
// folders, requests and wake-ups live in zurafa-orch; this is the Mac's view of them.

/// Every Captain, read from zurafa-orch every few seconds; tells you of each new request.
@MainActor final class Captains: ObservableObject {
    static let shared = Captains()
    @Published private(set) var list: [Captain] = []
    /// What the last action said went wrong.
    @Published var problem: String?
    /// Requests already seen ("name:id"); nil until the first read, so old ones don't notify.
    private var seen: Set<String>?
    private var timer: Timer?

    var needCount: Int { list.reduce(0) { $0 + $1.openNeeds.count } }

    func start() {
        guard timer == nil else { return }
        Task { await refresh() }
        // shortcut: polls every 5 s; push from zurafa-orch if Captains ever need to feel instant.
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            MainActor.assumeIsolated { Task { await Captains.shared.refresh() } }
        }
    }

    func refresh() async {
        guard let data = await runOrch(["captain", "list", "--json"]),
              let fresh = try? JSONDecoder().decode([Captain].self, from: data) else { return }
        if fresh != list { list = fresh }
        let keys = Set(fresh.flatMap { c in c.openNeeds.map { "\(c.name):\($0.id)" } })
        if let seen {
            for c in fresh {
                for need in c.openNeeds where !seen.contains("\(c.name):\(need.id)") { notify(c, need) }
            }
        }
        seen = keys
    }

    private func notify(_ c: Captain, _ need: CaptainNeed) {
        let title = "Captain \(c.name) needs you"
        let subtitle = "\(need.kind.capitalized) · from \(need.label?.isEmpty == false ? need.label! : need.pane ?? c.name)"
        if !PhonePush.userAtMac {
            PhonePush.send(pane: need.pane ?? "", thread: "", title: title, subtitle: subtitle, body: need.text, answerable: false)
        }
        Attention.shared.notify(pane: "captain:\(c.name):\(need.id)", title: title, subtitle: subtitle, body: need.text)
    }

    /// Runs `zurafa-orch captain ARGS`, then reads the Captains again. Returns its output, nil on failure.
    @discardableResult func run(_ args: [String]) async -> String? {
        let result = await runOrchResult(["captain"] + args)
        await refresh()
        switch result {
        case .success(let data):
            problem = nil
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        case .failure(let e):
            problem = e.message.isEmpty ? "zurafa-orch captain \(args.first ?? "") failed" : e.message
            return nil
        }
    }
}

extension Color {
    static func captainStatus(_ status: String) -> Color {
        StatusDot.colors[status] ?? .secondary.opacity(status == "closed" ? 0.4 : 0.8)
    }
}

/// The bar's button for the Captains panel, with the number of requests waiting on you.
struct CaptainsIndicator: View {
    @EnvironmentObject var ws: Workspace
    @ObservedObject private var captains = Captains.shared
    var body: some View {
        if !captains.list.isEmpty {
            let count = captains.needCount
            BarButton(symbol: count > 0 ? "person.3.sequence.fill" : "person.3.sequence",
                      help: count > 0 ? "Captains: \(count) waiting on you (⇧⌘U)" : "Captains (⇧⌘U)") { ws.captainsOpen.toggle() }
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

/// The vertical sidebar's Captains, above the workspaces.
struct CaptainsSidebarSection: View {
    @EnvironmentObject var ws: Workspace
    @ObservedObject private var captains = Captains.shared
    var body: some View {
        if !captains.list.isEmpty {
            Text("Captains")
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.inkSoft)
                .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 4)
            ForEach(captains.list) { c in
                let on = ws.captainsOpen && ws.captainShown == c.name
                Button { ws.openCaptain(c.name) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(Color.captainStatus(c.status))
                        Text(c.name).lineLimit(1)
                        Spacer(minLength: 0)
                        if !c.crew.isEmpty { Text("\(c.crew.count)").foregroundStyle(Theme.inkSoft).help("\(c.crew.count) in the crew") }
                        if !c.openNeeds.isEmpty {
                            Text("\(c.openNeeds.count)").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                                .padding(.horizontal, 5).background(Color.red, in: Capsule())
                                .help("\(c.openNeeds.count) waiting on you")
                        }
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 12).frame(height: 28)
                    .background(on ? Theme.activeTab.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// ⇧⌘U: a Captain beside the panes: what it needs from you, its digest, its crew and its wake-ups.
struct CaptainsPanel: View {
    @EnvironmentObject var ws: Workspace
    @ObservedObject private var captains = Captains.shared
    @State private var message = ""
    @State private var confirmArchive = false

    private var shown: Captain? {
        captains.list.first { $0.name == ws.captainShown } ?? captains.list.first
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Picker("Captain", selection: Binding(get: { shown?.name ?? "" }, set: { ws.captainShown = $0 })) {
                    ForEach(captains.list) { Text($0.name).tag($0.name) }
                }
                .labelsHidden().fixedSize()
                .disabled(captains.list.isEmpty)
                Spacer(minLength: 0)
                IconButton(symbol: "plus", help: "New Captain (⌥⇧⌘U)") { ws.newCaptainOpen = true }
                IconButton(symbol: "xmark", help: "Close Captains (⇧⌘U)") { ws.captainsOpen = false }
            }
            .padding(.leading, 12).padding(.trailing, 8).frame(height: 44)
            Divider().opacity(0.35)
            if let problem = captains.problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .onTapGesture { captains.problem = nil }
            }
            if let c = shown {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        header(c)
                        if !c.openNeeds.isEmpty {
                            GroupBox("Needs you") {
                                VStack(spacing: 10) {
                                    ForEach(c.openNeeds) { NeedCard(captain: c.name, need: $0) }
                                }
                            }
                        }
                        GroupBox("Digest") {
                            Markdown(c.digest.isEmpty ? "_Nothing yet._" : c.digest)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(4)
                        }
                        GroupBox("Crew") { CrewList(captain: c) }
                        GroupBox("Wake-ups") { WakeList(captain: c) }
                    }
                    .padding(12)
                }
                Divider().opacity(0.35)
                HStack(spacing: 6) {
                    TextField("Message \(c.name)…", text: $message).textFieldStyle(.roundedBorder).onSubmit { send(c) }
                    Button("Send") { send(c) }.disabled(message.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(10)
                .confirmationDialog("Archive Captain \(c.name)?", isPresented: $confirmArchive) {
                    Button("Archive", role: .destructive) { Task { await captains.run(["remove", c.name]) } }
                } message: { Text("Its folder moves to captains/.archive. Its pane and crew keep running.") }
            } else {
                VStack(spacing: 10) {
                    Text("A Captain is an agent that leads a crew of agents, keeps its plan in files, and only asks you what needs you.")
                        .multilineTextAlignment(.center).foregroundStyle(.secondary)
                    Button("New Captain…") { ws.newCaptainOpen = true }
                }
                .padding(24).frame(maxHeight: .infinity)
            }
        }
        .background(Theme.background.opacity(0.12))
        .task { await captains.refresh() }
    }

    private func header(_ c: Captain) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "circle.fill").font(.system(size: 8)).foregroundStyle(Color.captainStatus(c.status))
                Text(c.status == "closed" ? "Not running" : c.status.capitalized).font(.headline)
                Text("· \((c.agent as NSString).lastPathComponent)").foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button(c.pane == nil ? "Start" : "Open") { open(c) }
                Menu {
                    Button("Show Folder in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: c.dir)]) }
                    Button("Edit Rules (AGENTS.md)") { NSWorkspace.shared.open(URL(fileURLWithPath: c.dir).appendingPathComponent("AGENTS.md")) }
                    Button("Edit Crew Rules (CREW.md)") { NSWorkspace.shared.open(URL(fileURLWithPath: c.dir).appendingPathComponent("CREW.md")) }
                    Button("Edit Plan (NOTES.md)") { NSWorkspace.shared.open(URL(fileURLWithPath: c.dir).appendingPathComponent("NOTES.md")) }
                    Divider()
                    Button("Archive Captain…", role: .destructive) { confirmArchive = true }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize()
            }
            if !c.message.isEmpty {
                Text(c.message).font(.callout).foregroundStyle(.secondary).lineLimit(3)
            }
            Text(c.cwd).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
        }
    }

    private func open(_ c: Captain) {
        Task {
            guard let pane = await captains.run(["start", c.name, "-s", ws.sessionID]), !pane.isEmpty else { return }
            await ws.revealChat(pane)
        }
    }

    private func send(_ c: Captain) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        message = ""
        Task { await captains.run(["send", c.name, "--", text]) }
    }
}

/// A request to you: answer it (typed to the agent that asked) or dismiss it.
private struct NeedCard: View {
    let captain: String, need: CaptainNeed
    @State private var answer = ""
    @State private var sending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(need.kind.capitalized, systemImage: symbol).font(.caption.weight(.semibold))
                Spacer(minLength: 0)
                Text("from \(need.label?.isEmpty == false ? need.label! : need.pane ?? captain)").font(.caption).foregroundStyle(.secondary)
            }
            Text(need.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                TextField("Answer", text: $answer, axis: .vertical).textFieldStyle(.roundedBorder).onSubmit(reply)
                if need.kind == "approval" {
                    Button("Approve") { answer = "Approved."; reply() }
                }
                Button("Send", action: reply).disabled(answer.trimmingCharacters(in: .whitespaces).isEmpty)
                Button { dismiss() } label: { Image(systemName: "xmark") }.help("Dismiss without answering")
            }
            .disabled(sending)
        }
        .padding(8)
        .background(Color.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private var symbol: String {
        switch need.kind { case "approval": "checkmark.seal"; case "access": "key"; default: "questionmark.bubble" }
    }

    private func reply() {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        sending = true
        Task {
            if await Captains.shared.run(["answer", captain, "\(need.id)", "--", text]) != nil { answer = "" }
            sending = false
        }
    }

    private func dismiss() {
        Task { await Captains.shared.run(["answer", captain, "\(need.id)", "--drop"]) }
    }
}

/// The Captain's crew: each agent's status and latest word; add agent panes, or let one go.
private struct CrewList: View {
    @EnvironmentObject var ws: Workspace
    let captain: Captain

    /// Agent panes that could join: not in this crew and not the Captain.
    private var candidates: [(pane: String, label: String)] {
        let crew = Set(captain.crew.map(\.pane))
        return ws.orderedSessions.flatMap { s in ws.tabs(in: s).flatMap { tab in tab.panes.map { ($0, tab.label) } } }
            .filter { pane, _ in ws.meta(pane).thread != nil && !crew.contains(pane) && pane != captain.pane }
            .map { pane, label in (pane, label.isEmpty ? ws.meta(pane).title : label) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if captain.crew.isEmpty {
                Text(captain.pane == nil ? "Start the Captain to see its crew." : "No crew yet: the Captain spawns agents as it works.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(captain.crew) { m in
                Button { ws.jump(to: m.pane) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(Color.captainStatus(m.status))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(m.label.isEmpty ? m.pane : m.label).lineLimit(1)
                            if !m.message.isEmpty { Text(m.message).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Release from Crew") { Task { await Captains.shared.run(["release", m.pane]) } }
                }
            }
            if captain.pane != nil {
                Menu("Add to Crew") {
                    ForEach(candidates, id: \.pane) { c in
                        Button(c.label) { Task { await Captains.shared.run(["adopt", captain.name, c.pane]) } }
                    }
                }
                .menuStyle(.borderlessButton).fixedSize().disabled(candidates.isEmpty)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(4)
    }
}

/// When the Captain wakes up by itself, and what it is told then.
private struct WakeList: View {
    let captain: Captain
    @State private var when = "weekdays 09:00"
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array((captain.wake ?? []).enumerated()), id: \.offset) { i, w in
                HStack(alignment: .firstTextBaseline) {
                    Text(w.when).monospacedDigit().frame(width: 110, alignment: .leading)
                    Text(w.text).lineLimit(2)
                    Spacer(minLength: 0)
                    Button { Task { await Captains.shared.run(["wake", captain.name, "remove", "\(i + 1)"]) } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Remove")
                }
            }
            HStack(spacing: 6) {
                TextField("When", text: $when).textFieldStyle(.roundedBorder).frame(width: 120)
                    .help("weekdays 09:00, daily 18:00, mon,thu 14:00, every 2h")
                TextField("What to do", text: $text).textFieldStyle(.roundedBorder).onSubmit(add)
                Button("Add", action: add).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(4)
    }

    private func add() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        Task { if await Captains.shared.run(["wake", captain.name, "add", when, "--", t]) != nil { text = "" } }
    }
}

/// ⌥⇧⌘U: a new Captain, from scratch or from the focused agent's chat.
struct NewCaptain: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var agent = "claude"
    @State private var folder = ""
    @State private var goal = ""
    @State private var promote = false
    @State private var working = false
    @State private var problem: String?

    private var focusedThread: AgentThread? { ws.meta(ws.tab.focus).thread.flatMap { $0.session.isEmpty || $0.agent == "hermes" ? nil : $0 } }
    private var validName: Bool { name.range(of: "^[a-z0-9][a-z0-9_-]{0,39}$", options: .regularExpression) != nil }

    var body: some View {
        Form {
            TextField("Name", text: $name, prompt: Text("mobile"))
            if let thread = focusedThread {
                Toggle("Make the focused \(ws.meta(ws.tab.focus).agentName) chat the Captain", isOn: $promote)
                    .help("Its conversation, folder and agent carry over (\(thread.agent))")
            }
            if !promote {
                Picker("Agent", selection: $agent) {
                    Text("Claude Code").tag("claude")
                    Text("Codex").tag("codex")
                    Text("Pi").tag("pi")
                }
                LabeledContent("Folder") {
                    HStack {
                        Text(folder.isEmpty ? "Choose…" : folder).lineLimit(1).truncationMode(.middle).foregroundStyle(folder.isEmpty ? .secondary : .primary)
                        Button("Choose…") { choose() }
                    }
                }
            }
            TextField("Goal", text: $goal, prompt: Text("Ship the iPhone app's offline mode"), axis: .vertical).lineLimit(3...6)
            if let problem { Text(problem).foregroundStyle(.red).font(.callout) }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create") { create() }.disabled(!validName || working || (!promote && folder.isEmpty))
            }
        }
        .onAppear { folder = ws.meta(ws.tab.focus).pwd ?? "" }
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
        var args = ["new", name]
        if promote, let thread = focusedThread { args += ["--from", thread.session] } else { args += ["--agent", agent, "--cwd", folder] }
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        if !goal.isEmpty { args += ["--goal", goal] }
        Task {
            defer { working = false }
            let captains = Captains.shared
            guard await captains.run(args) != nil else { problem = captains.problem; return }
            let pane = await captains.run(["start", name, "-s", ws.sessionID])
            ws.openCaptain(name)
            dismiss()
            if let pane, !pane.isEmpty { await ws.revealChat(pane) }
        }
    }
}

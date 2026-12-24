import AgentChat
import AppIntents
import SwiftUI

// The Live Activity's views, plain SwiftUI over the content state, so they can be drawn outside ActivityKit too.

typealias LiveAgent = ZurafaAgentsAttributes.Agent

/// The status colours, as AgentChat's pixel palette has them.
enum Tone {
    static let orange = 0xF2853A, blue = 0x3E7BFA, green = 0x46A758, red = 0xE5484D
    static func rgb(_ v: Int) -> Color { Color(red: Double(v >> 16 & 0xFF) / 255, green: Double(v >> 8 & 0xFF) / 255, blue: Double(v & 0xFF) / 255) }
    /// `v` moved `t` of the way to white (`to` 1) or black (0): readable text in a tint of its own colour.
    static func mix(_ v: Int, _ to: Double, _ t: Double) -> Color {
        let p = [16, 8, 0].map { Double(v >> $0 & 0xFF) / 255 }.map { $0 + (to - $0) * t }
        return Color(red: p[0], green: p[1], blue: p[2])
    }
}

extension LiveAgent {
    /// The Zur's name, else the program's ("Claude Code").
    var title: String { zur ?? name }
    /// The task beside the name; from an older Mac its "Workspace · Tab". A team with its crew: "· 3 of 4 working".
    var subtitle: String? {
        if let crew { return "· \(crew.filter { $0 == "working" }.count) of \(crew.count) working" }
        return (zur == nil ? task ?? place : task).flatMap { $0.isEmpty ? nil : $0 }
    }
    /// The ring read aloud: "3 of 4 working, 1 waiting".
    var crewLabel: String? {
        guard let crew else { return nil }
        let waiting = crew.filter { $0 == "waiting" }.count
        return "\(crew.filter { $0 == "working" }.count) of \(crew.count) working" + (waiting > 0 ? ", \(waiting) waiting" : "")
    }
    /// The second line: neutral words from the Mac.
    var doing: String { activity ?? message ?? word }
    var blocked: Bool { status == "blocked" }
    var answerable: Bool { permission && prompt != nil && hash != nil }
    var started: Date? { since.map { Date(timeIntervalSince1970: $0) } }
    /// One word for its status, as the summary line says it.
    var word: String {
        switch status {
        case "blocked": "needs you"
        case "completed": "done"
        case "error": "failed"
        default: "working"
        }
    }
}

extension ZurafaAgentsAttributes.ContentState {
    /// "3 working · 1 needs you"
    var summary: String {
        [working > 0 ? "\(working) working" : nil, blocked > 0 ? "\(blocked) needs you" : nil]
            .compactMap { $0 }.joined(separator: " · ").nonEmpty ?? "Done"
    }
    /// The one the Island and the box show first: the first blocked, else the first.
    var lead: LiveAgent? { agents.first(where: \.blocked) ?? agents.first }
    /// From a Mac that sends crews (design C3): the Island draws rings; else as before.
    var ringed: Bool { agents.contains { $0.crew != nil } }
    /// The agents in `agents` beyond the ones shown, in one line: "reshiram ×2 working · ampharos done".
    static func line(_ rest: some Sequence<LiveAgent>) -> String {
        var groups: [(key: String, title: String, word: String, n: Int)] = []
        for a in rest {
            let key = a.title + "\n" + a.word
            if let i = groups.firstIndex(where: { $0.key == key }) { groups[i].n += 1 } else { groups.append((key, a.title, a.word, 1)) }
        }
        return groups.map { "\($0.title)\($0.n > 1 ? " ×\($0.n)" : "") \($0.word)" }.joined(separator: " · ")
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// The Lock Screen: header with chips, the one that needs you boxed with its question, then the rows `lockScreen` picks.
struct AgentsLockScreen: View {
    let state: ZurafaAgentsAttributes.ContentState
    let mac: String

    var body: some View {
        let (asking, rows, more) = lockScreen(state.agents, blocked: \.blocked)
        VStack(alignment: .leading, spacing: 6) {
            // Beside a prompt neither header nor "+N more" fits in iOS's 160 pt; the box says "Needs you" itself.
            if asking == nil {
                HStack {
                    Text("Zurafa").font(.headline)
                    Spacer()
                    SummaryChips(state: state)
                }
            }
            if let asking { AskingBox(agent: asking) }
            ForEach(Array(rows.enumerated()), id: \.element.pane) { i, agent in
                if i > 0 { Divider() }
                // Beside a prompt the "+N more" line has no room, so the row says it under its chip.
                AgentRow(agent: agent, more: asking == nil ? 0 : more)
            }
            if more > 0, asking == nil {
                Text("+\(more) more · \(mac)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(asking == nil ? 14 : 10)
    }
}

struct SummaryChips: View {
    let state: ZurafaAgentsAttributes.ContentState

    var body: some View {
        HStack(spacing: 6) {
            if state.blocked > 0 { Chip(text: state.blocked == 1 ? "Needs you" : "\(state.blocked) need you", tone: Tone.orange, solid: true) }
            if state.working > 0 { Chip(text: "\(state.working) working", tone: Tone.blue) }
            if state.blocked + state.working == 0 { Chip(text: "Done", tone: Tone.green) }
        }
    }
}

/// A status pill: tinted, or solid orange for "needs you".
struct Chip<Extra: View>: View {
    let text: String
    let tone: Int
    var solid = false
    var dot = false
    @ViewBuilder var extra: Extra
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 4) {
            if dot { Circle().fill(Tone.rgb(tone)).frame(width: 6, height: 6) }
            if !text.isEmpty { Text(text) }
            extra
        }
        .font(.caption2.weight(.semibold))
        .lineLimit(1)
        .foregroundStyle(solid ? Tone.rgb(0x1A0D00) : Tone.mix(tone, scheme == .dark ? 1 : 0, 0.35))
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Tone.rgb(tone).opacity(solid ? 1 : scheme == .dark ? 0.22 : 0.14), in: Capsule())
    }
}

extension Chip where Extra == EmptyView {
    init(text: String, tone: Int, solid: Bool = false, dot: Bool = false) {
        self.init(text: text, tone: tone, solid: solid, dot: dot) { EmptyView() }
    }
}

/// An agent's status at the row's end; working shows how long.
struct StatusChip: View {
    let agent: LiveAgent

    var body: some View {
        switch agent.status {
        case "blocked": Chip(text: "Needs you", tone: Tone.orange, solid: true)
        case "completed": Chip(text: "Done", tone: Tone.green, dot: true)
        case "error": Chip(text: "Error", tone: Tone.red, dot: true)
        default:
            // With its time the dot alone says working, leaving the row its words.
            if let started = agent.started {
                Chip(text: "", tone: Tone.blue, dot: true) {
                    Text(timerInterval: started...Date.distantFuture, countsDown: false).monospacedDigit().frame(maxWidth: 44)
                }
                .accessibilityLabel("Working")
            } else {
                Chip(text: "Working", tone: Tone.blue, dot: true)
            }
        }
    }
}

/// The Zur's pixel face; another program's tile.
struct AgentFace: View {
    let agent: LiveAgent
    let size: CGFloat
    var ring = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        Group {
            if agent.zur != nil {
                PixelAvatarView(avatar: agent.avatar, color: agent.tint).padding(size * 0.1)
                    .frame(width: size, height: size)
                    .background(Color.gray.opacity(0.18), in: shape)
            } else {
                AgentBadge(agent: agent, size: size)
            }
        }
        .overlay { if ring { shape.strokeBorder(Tone.rgb(Tone.orange), lineWidth: 2).padding(-3) } }
    }
}

struct AgentRow: View {
    let agent: LiveAgent
    var more = 0

    var body: some View {
        HStack(spacing: 10) {
            // The ring takes the plain face's 34 pt: a Lock Screen shot showed 40 pt clipping three rows at iOS's 160 pt.
            if let crew = agent.crew { RingedFace(agent: agent, crew: crew, size: 34, face: 26) } else { AgentFace(agent: agent, size: 34) }
            VStack(alignment: .leading, spacing: 1) {
                NameLine(agent: agent)
                Text(agent.doing).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 2) {
                StatusChip(agent: agent)
                if more > 0 { Text("+\(more) more").font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Design C3: one arc per person round the lead's face, in the Mac's order, 4° apart: blue works, orange waits, faint rests.
struct CrewRing: View {
    let crew: [String]

    var body: some View {
        let n = Double(max(crew.count, 1)), gap = 4.0 / 360
        ZStack {
            ForEach(Array(crew.enumerated()), id: \.offset) { i, status in
                Circle().inset(by: 1.5).trim(from: Double(i) / n + gap / 2, to: Double(i + 1) / n - gap / 2)
                    .stroke(style(status), lineWidth: 3)
            }
        }
        .rotationEffect(.degrees(-90))
    }

    private func style(_ status: String) -> AnyShapeStyle {
        switch status {
        case "working": AnyShapeStyle(Tone.rgb(Tone.blue))
        case "waiting": AnyShapeStyle(Tone.rgb(Tone.orange))
        default: AnyShapeStyle(.secondary.opacity(0.35))
        }
    }
}

/// A face of `face` pt, round, inside its crew's ring of `size` pt; a program without a Zur keeps its tile.
struct RingedFace: View {
    let agent: LiveAgent
    let crew: [String]
    let size: CGFloat
    let face: CGFloat

    var body: some View {
        ZStack {
            CrewRing(crew: crew)
            if agent.zur != nil {
                PixelAvatarView(avatar: agent.avatar, color: agent.tint).padding(face * 0.15)
                    .frame(width: face, height: face)
                    .background(Color.gray.opacity(0.18), in: Circle())
            } else {
                AgentBadge(agent: agent, size: face)
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement()
        .accessibilityLabel(agent.crewLabel ?? agent.word)
    }
}

/// "reshiram  dictation-de"
struct NameLine: View {
    let agent: LiveAgent

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(agent.title).font(.subheadline.weight(.semibold)).layoutPriority(1)
            if let subtitle = agent.subtitle { Text(subtitle).font(.footnote).foregroundStyle(.secondary) }
        }
        .lineLimit(1)
    }
}

/// The one that needs you: who, what it asks, and Deny / Approve for a prompt its menu confirmed, else Open.
struct AskingBox: View {
    let agent: LiveAgent
    var boxed = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Tapping who opens the pane, where the card shows every option.
            Button(intent: OpenPaneIntent(pane: agent.pane)) {
                HStack(spacing: 10) {
                    AgentFace(agent: agent, size: 30, ring: true)
                    NameLine(agent: agent)
                    Spacer(minLength: 4)
                    StatusChip(agent: agent)
                }
            }
            .buttonStyle(.plain)
            Text(agent.question ?? agent.doing).font(.subheadline.weight(.medium)).lineLimit(2)
            HStack(spacing: 8) {
                if agent.answerable, let prompt = agent.prompt, let hash = agent.hash {
                    Button(intent: AnswerPermissionIntent(pane: agent.pane, key: "no", prompt: prompt, hash: hash)) {
                        Text("Deny").frame(maxWidth: .infinity).foregroundStyle(.primary)
                    }
                    .buttonStyle(.bordered)
                    .tint(.gray)
                    Button(intent: AnswerPermissionIntent(pane: agent.pane, key: "1", prompt: prompt, hash: hash)) {
                        Text("Approve").frame(maxWidth: .infinity).foregroundStyle(Tone.rgb(0x1A0D00))
                    }
                    .tint(Tone.rgb(Tone.orange))
                } else {
                    Button(intent: OpenPaneIntent(pane: agent.pane)) { Text("Open").frame(maxWidth: .infinity) }
                        .tint(Tone.rgb(Tone.orange))
                }
            }
            .buttonStyle(.borderedProminent)
            .font(.subheadline.weight(.semibold))
            .controlSize(boxed ? .small : .regular) // the Lock Screen's 160 pt
        }
        .padding(boxed ? 8 : 0)
        .background {
            if boxed {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Tone.rgb(Tone.orange).opacity(0.14))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Tone.rgb(Tone.orange).opacity(0.55)))
            }
        }
    }
}

// MARK: Dynamic Island

/// Compact and minimal: the face of the one that needs you (ringed), else of the first; with crews in a round ring,
/// whole and orange for the one that needs you, else the first team's.
struct IslandFace: View {
    let state: ZurafaAgentsAttributes.ContentState

    var body: some View {
        if let lead = state.lead {
            if state.ringed, let crew = lead.blocked ? ["waiting"] : lead.crew {
                // 24 pt: iOS clips compact content to about 26 pt of the 36.67 pt Island; a 30 pt ring lost its top and bottom.
                RingedFace(agent: lead, crew: crew, size: 24, face: 17)
            } else {
                AgentFace(agent: lead, size: 18, ring: lead.blocked).padding(3)
            }
        }
    }
}

/// Compact trailing: how many need you, in orange, else how many work; with crews "Needs you", else the first team's "3/4".
struct IslandCount: View {
    let state: ZurafaAgentsAttributes.ContentState

    var body: some View {
        if state.ringed, let lead = state.lead, lead.blocked || lead.crew != nil {
            if lead.blocked {
                Text("Needs you").font(.caption.weight(.semibold)).foregroundStyle(Tone.rgb(Tone.orange))
            } else if let crew = lead.crew {
                Text("\(crew.filter { $0 == "working" }.count)/\(crew.count)").font(.caption.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(Tone.mix(Tone.blue, 1, 0.35))
                    .accessibilityLabel(lead.crewLabel ?? "")
            }
        } else if state.blocked > 0 {
            Label("\(state.blocked)", systemImage: "hand.raised.fill").foregroundStyle(Tone.rgb(Tone.orange))
                .font(.caption.weight(.semibold)).labelStyle(.titleAndIcon)
        } else {
            HStack(spacing: 4) {
                Circle().fill(Tone.rgb(Tone.blue)).frame(width: 7, height: 7)
                Text("\(state.working)").font(.caption.weight(.semibold)).foregroundStyle(Tone.mix(Tone.blue, 1, 0.35))
            }
        }
    }
}

/// Expanded: the one that needs you with its question and buttons, else the first two; one line for the rest.
struct IslandExpanded: View {
    let state: ZurafaAgentsAttributes.ContentState

    var body: some View {
        let asking = state.agents.first(where: \.blocked)
        let shown = asking.map { [$0] } ?? Array(state.agents.prefix(2))
        let rest = state.agents.filter { a in !shown.contains { $0.pane == a.pane } }
        VStack(alignment: .leading, spacing: 8) {
            if let asking {
                AskingBox(agent: asking, boxed: false)
            } else {
                ForEach(shown, id: \.pane) { AgentRow(agent: $0) }
            }
            if !rest.isEmpty {
                Text(ZurafaAgentsAttributes.ContentState.line(rest)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

/// The app's tab Tile: the brand glyph in white on its color; no color follows the theme.
struct AgentBadge: View {
    let agent: LiveAgent
    let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.2, style: .continuous)
        let fill = agent.color.map(Tone.rgb) ?? (colorScheme == .dark ? .white : .black)
        let ink: Color = agent.color == nil && colorScheme == .dark ? .black : .white
        shape.fill(fill.gradient)
            .overlay(shape.strokeBorder(.white.opacity(0.25), lineWidth: 0.5))
            .overlay(glyph.foregroundStyle(ink).frame(width: size * 0.48, height: size * 0.48))
            .frame(width: size, height: size * 0.68)
            .frame(width: size, height: size)
    }

    @ViewBuilder private var glyph: some View {
        if let name = agent.glyph, UIImage(named: name) != nil {
            Image(name).renderingMode(.template).resizable().scaledToFit()
        } else {
            Image(systemName: agent.symbol).resizable().scaledToFit()
        }
    }
}

extension ZurafaAgentsAttributes.ContentState {
    /// Design C3 team rows for previews: Giratina's team (and Rayquaza's with `teams` 2), Reshiram's prompt with `waiting`.
    static func sampleTeams(_ teams: Int = 1, waiting: Bool = false) -> Self {
        let now = Date().timeIntervalSince1970
        func row(_ pane: String, _ zur: String, _ avatar: String, _ tint: String, _ doing: String, _ crew: [String]?, status: String = "working") -> LiveAgent {
            .init(pane: pane, name: "Claude Code", glyph: "claude", symbol: "sparkle", color: 0xD97757, place: zur, status: status, message: doing,
                  permission: status == "blocked", prompt: status == "blocked" ? "a1b2" : nil, hash: status == "blocked" ? "6a7b8399c1ed" : nil,
                  zur: zur, avatar: avatar, tint: tint, task: status == "blocked" ? "reshiram needs approval" : nil, activity: doing,
                  question: status == "blocked" ? doing : nil, since: now - 300, crew: crew)
        }
        var agents = [row("t2", "giratina", "frog", "purple", waiting ? "Ampharos editing PhonePush.swift" : "Planning",
                          waiting ? ["working", "working", "waiting", "idle"] : ["working", "working", "working", "idle"])]
        if waiting { agents.insert(row("t3", "giratina", "frog", "purple", "Run xcodebuild", nil, status: "blocked"), at: 0) }
        if teams > 1 { agents.append(row("t5", "rayquaza", "knight", "teal", "Latias reading docs", ["idle", "idle", "working"])) }
        return .init(agents: agents, working: agents.filter { $0.status == "working" }.count, blocked: agents.filter(\.blocked).count)
    }

    /// Rows for previews and the build's screenshots: one Zur blocked, two working, one done, a plain Codex pane.
    static func sample(blocked: Bool = true, answerable: Bool = true, done: Bool = false) -> Self {
        let now = Date().timeIntervalSince1970
        var agents: [LiveAgent] = [
            .init(pane: "1", name: "Claude Code", glyph: "claude", symbol: "sparkle", color: 0xD97757, place: "giratina · release-0.1.68",
                  status: "blocked", message: "Run xcodebuild", permission: answerable, prompt: answerable ? "a1b2" : nil, hash: answerable ? "6a7b8399c1ed" : nil,
                  zur: "giratina", avatar: "frog", tint: "purple", task: "release-0.1.68", activity: "Run xcodebuild", question: "Run xcodebuild", since: now - 120),
            .init(pane: "2", name: "Claude Code", glyph: "claude", symbol: "sparkle", color: 0xD97757, place: "reshiram · dictation-de",
                  status: "working", message: "Running tests", permission: false,
                  zur: "reshiram", avatar: "fox", tint: "orange", task: "dictation-de", activity: "Running tests", since: now - 252),
            .init(pane: "3", name: "Claude Code", glyph: "claude", symbol: "sparkle", color: 0xD97757, place: "reshiram · push-presence",
                  status: "working", message: "Editing PhonePush.swift", permission: false,
                  zur: "reshiram", avatar: "fox", tint: "orange", task: "push-presence", activity: "Editing PhonePush.swift", since: now - 65),
            .init(pane: "4", name: "Claude Code", glyph: "claude", symbol: "sparkle", color: 0xD97757, place: "ampharos",
                  status: "completed", message: "Finished", permission: false,
                  zur: "ampharos", avatar: "robot", tint: "blue", activity: "Finished", since: now - 30),
            .init(pane: "5", name: "Codex", glyph: "openai", symbol: "sparkle", color: nil, place: "website",
                  status: "working", message: "Running npm", permission: false, task: "website", activity: "Running npm", since: now - 600),
        ]
        if !blocked { agents.removeFirst() }
        if done { agents = agents.map { var a = $0; a.status = "completed"; a.activity = "Finished"; a.question = nil; return a } }
        return .init(agents: agents, working: agents.filter { $0.status == "working" }.count, blocked: agents.filter(\.blocked).count)
    }
}

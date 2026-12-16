import SwiftUI

/// A lead Zur's team in place of the panes, which keep running behind it; the Zurs panel stays open beside it.
/// One line of counts, what the team needs from you, then one table: each Zur in tree order with its crew under
/// it, their status and how long ago it last changed, their latest word, and their last 24 h from `captain history`.
/// ⇧⌘S or Esc closes it. As the Windows app's drawDashboard().
struct TeamDashboard: View {
    @EnvironmentObject var ws: Workspace
    @ObservedObject private var captains = Captains.shared
    @FocusState private var focused: Bool
    @State private var history: TeamHistory?
    @State private var historyNote: String?
    let zur: String

    /// A row of the table: a Zur, or a member of its crew under it.
    private struct Row: Identifiable {
        let zur: Captain, crew: CaptainCrew?
        var id: String { "\(zur.id)/\(crew?.pane ?? "")" }
        var status: String { crew?.status ?? zur.status }
        var message: String { crew?.message ?? zur.message }
        var pane: String? { crew?.pane ?? zur.pane }
    }

    var body: some View {
        if let lead = captains.list.first(where: { $0.id == zur }) {
            let team = Captains.team(of: lead, in: captains.list)
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    captains.face(lead, size: 28)
                    Text("\(lead.name)'s team").font(.title3.weight(.semibold))
                    summary(team).font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Text("⇧⌘S").font(.caption.monospaced()).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.separator))
                    IconButton(symbol: "xmark", help: "Close Team Dashboard (Esc)") { ws.dashboard = nil }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if team.needs > 0 {
                            ForEach(team.zurs) { c in ForEach(c.openNeeds) { NeedCard(captain: c, need: $0) } }
                        }
                        table(team.zurs.flatMap { z in [Row(zur: z, crew: nil)] + z.crew.map { Row(zur: z, crew: $0) } }, lead: lead)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.background.opacity(0.12))
            .focusable().focusEffectDisabled().focused($focused)
            .onAppear { focused = true }
            .task(id: zur) {
                history = nil; historyNote = nil
                while !Task.isCancelled {
                    await loadHistory()
                    try? await Task.sleep(for: .seconds(30))
                }
            }
            .onExitCommand { if focused { ws.dashboard = nil } } // not from a need card's answer field, which has the focus then
        } else {
            Color.clear.onAppear { ws.dashboard = nil } // its Zur was archived
        }
    }

    /// "2 working · 1 needs you · 14 turns in 24 h": a count only above 0, else "All quiet"; the turns once read.
    private func summary(_ team: Captains.Team) -> Text {
        var parts: [Text] = []
        if team.working > 0 { parts.append(Text("\(team.working) working")) }
        if team.needs > 0 { parts.append(Text("\(team.needs) needs you").foregroundColor(.orange)) }
        if parts.isEmpty { parts.append(Text("All quiet")) }
        if let h = history { parts.append(Text("\(h.turns) turns in 24 h")) }
        return parts.dropFirst().reduce(parts[0]) { $0 + Text(" · ") + $1 }
    }

    /// Reads the history: the lead's team from its host, and any of its Zurs on another host from theirs. On a
    /// failure the last history stays, with a note.
    private func loadHistory() async {
        guard let lead = captains.list.first(where: { $0.id == zur }) else { return }
        let zurs = Captains.team(of: lead, in: captains.list).zurs.filter { $0.id == lead.id || $0.host != lead.host }
        var lines: Set<TeamHistory.Line> = [] // a host's Zurs can share lines
        var read = 0, failed: String?
        for c in zurs {
            let args = ["captain", "history", c.name, "--since", "24h", "--json"]
            do {
                let out = if let host = c.host { Data((try await DaemonClient.shared.request(Captains.request(args, on: host)).out ?? "").utf8) }
                          else { try await runOrchResult(args).get() }
                for var l in try JSONDecoder().decode([TeamHistory.Line].self, from: out) { l.host = c.host?.id; lines.insert(l) }
                read += 1
            } catch {
                failed = (error as? OrchError)?.message ?? error.localizedDescription
            }
        }
        guard !Task.isCancelled else { return }
        let list = captains.list
        if read > 0 {
            history = TeamHistory(Array(lines), now: .now) { l in
                list.first { $0.name == l.zur && $0.host?.id == l.host }?.crew.first { $0.pane == l.pane }?.label
            }
        }
        historyNote = failed.map { "History not read: \($0)" }
    }

    /// The team, a row per agent: who, status and age, latest word, and a strip of its last 24 h; under them
    /// the colours and the strip's hours.
    private func table(_ rows: [Row], lead: Captain) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 0) {
            GridRow {
                ForEach(["Agent", "Status", "Latest", "Last 24 h"], id: \.self) { Text($0.uppercased()).font(.caption2).foregroundStyle(.tertiary) }
            }
            .padding(.bottom, 6)
            Divider()
            ForEach(rows) { r in
                let key = r.pane.map { TeamHistory.key($0, host: r.zur.host?.id) }
                GridRow {
                    cell(r) { agent(r, lead: r.crew == nil && r.zur.id == lead.id) }.frame(width: 210, alignment: .leading)
                    cell(r) { status(r.status, age: key.flatMap { history?.age($0) }) }.frame(width: 110, alignment: .leading)
                    cell(r) {
                        Text(inlineMarkdown(r.message)).lineLimit(1).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .help(r.message)
                    cell(r) { strip(key.flatMap { k in history?.lanes.first { $0.id == k } }) }.frame(minWidth: 230, maxWidth: .infinity)
                }
                .frame(height: 40)
                Divider()
            }
            GridRow {
                HStack(spacing: 14) {
                    ForEach([("working", "Working"), ("blocked", "Blocked or error"), ("done", "Done"), ("idle", "Idle")], id: \.0) { state, label in
                        HStack(spacing: 5) { RoundedRectangle(cornerRadius: 2).fill(stripColor(state)).frame(width: 8, height: 8); Text(label) }
                    }
                }
                .gridCellColumns(3)
                ticks
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(.top, 6)
        }
    }

    /// A row's cell: clicking it shows the Zur in the panel, or a crew member's pane in place of the dashboard;
    /// double-clicking a Zur's row (the lead's too) opens its chat full size.
    private func cell(_ r: Row, @ViewBuilder _ content: () -> some View) -> some View {
        Button {
            if let m = r.crew { ws.showCrew(m.pane) } else { ws.captainShown = r.zur.id; ws.captainsOpen = true }
        } label: {
            content().frame(maxHeight: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture(count: 2).onEnded { if r.crew == nil { ws.openZur(r.zur, split: .horizontal) } })
        .disabled(r.crew != nil && r.zur.host != nil) // a remote crew's panes are the host's
        .contextMenu { menu(r) }
    }

    @ViewBuilder private func menu(_ r: Row) -> some View {
        if let m = r.crew {
            if r.zur.host == nil { Button("Show Pane") { ws.jump(to: m.pane) } }
            Button("Release from Crew") { Task { await captains.run(["release", m.pane], on: r.zur.host) } }
        } else {
            if let pane = captains.localPane(r.zur, in: ws) {
                Button("Open Chat Split Right") { ws.openZur(r.zur, split: .horizontal) }
                Button("Open Chat Split Down") { ws.openZur(r.zur, split: .vertical) }
                Button("Open Chat in Tab") { ws.openZur(r.zur, split: nil) }
                Divider()
                Button("Go to Its Workspace") { ws.jump(to: pane) }
                Button("Show Terminal") { ws.showTerminal(pane) }
            }
            if r.zur.host == nil {
                let candidates = ws.crewCandidates(for: r.zur)
                Menu("Add Open Agent to Crew") {
                    ForEach(candidates, id: \.pane) { c in Button(c.label) { Task { await captains.run(["adopt", r.zur.name, c.pane]) } } }
                }
                .disabled(candidates.isEmpty)
            }
        }
    }

    private func agent(_ r: Row, lead: Bool) -> some View {
        HStack(spacing: 8) {
            if let m = r.crew {
                Text("↳").foregroundStyle(.tertiary).padding(.leading, 6)
                ZurFace(photo: nil, name: m.label.isEmpty ? m.pane : m.label, size: 22, status: m.status)
                Text(m.label.isEmpty ? m.pane : m.label).lineLimit(1).foregroundStyle(.secondary)
            } else {
                captains.face(r.zur, size: 26, status: true)
                Text(r.zur.name).fontWeight(.semibold).lineLimit(1)
                if lead {
                    Text("lead").font(.caption2).foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 4).overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor.opacity(0.4)))
                }
                if let host = r.zur.host { Text("· \(host.name)").foregroundStyle(.secondary).lineLimit(1) }
            }
        }
    }

    private func status(_ s: String, age: String?) -> some View {
        HStack(spacing: 5) {
            Circle().fill(Color.captainStatus(s)).frame(width: 7, height: 7)
            Text(s == "closed" ? "Not running" : s.capitalized)
            if let age { Text(age).foregroundStyle(.tertiary) }
        }
        .font(.callout).lineLimit(1)
    }

    /// A pane's lane over the last 24 h as a thin track; an empty track without one.
    private func strip(_ lane: TeamHistory.Lane?) -> some View {
        Canvas { ctx, size in
            guard let h = history, let lane else { return }
            let span = h.now.timeIntervalSince(h.start)
            for s in lane.segments {
                let x0 = size.width * s.from.timeIntervalSince(h.start) / span, x1 = size.width * s.to.timeIntervalSince(h.start) / span
                ctx.fill(Path(CGRect(x: x0, y: 0, width: max(1, x1 - x0), height: size.height)), with: .color(stripColor(s.state)))
            }
        }
        .frame(height: 8)
        .background(.quaternary.opacity(0.5))
        .clipShape(Capsule())
    }

    /// Done and Idle muted, so Working and Blocked stand out and hours sitting Done don't read as a bright bar.
    private func stripColor(_ state: String) -> Color {
        Color.captainStatus(state).opacity(state == "done" || state == "idle" ? 0.35 : 1)
    }

    /// The strip's hours: every sixth clock hour, then "now"; or why there is no history yet.
    @ViewBuilder private var ticks: some View {
        if let h = history {
            VStack(alignment: .leading, spacing: 2) {
                Canvas { ctx, size in
                    let cal = Calendar.current, span = h.now.timeIntervalSince(h.start)
                    var t = cal.dateInterval(of: .hour, for: h.start)?.end ?? h.start
                    while cal.component(.hour, from: t) % 6 != 0 { t += 3600 }
                    for t in stride(from: t, to: h.now.addingTimeInterval(-2 * 3600), by: 6 * 3600) { // clear of "now"
                        let x = size.width * t.timeIntervalSince(h.start) / span
                        ctx.draw(Text(t.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)))), at: CGPoint(x: x, y: size.height / 2), anchor: x < 10 ? .leading : .center)
                    }
                    ctx.draw(Text("now"), at: CGPoint(x: size.width, y: size.height / 2), anchor: .trailing)
                }
                .frame(height: 14)
                if let note = historyNote { Text(note).lineLimit(2) }
            }
        } else {
            Text(historyNote ?? "Reading the history…").lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A Team dashboard's graphs from `captain history --json`: a lane per agent over the 24 h to `now` in segments by
/// state, Zurs first, and the turns finished in each of the last 24 clock hours (a pane's `turn` going up; without
/// one, a line that leaves working). As the Windows app's Model.zurHistory.
struct TeamHistory: Equatable {
    /// A pane's line; a request's line (no pane) is read and left out.
    struct Line: Decodable, Hashable {
        let t: Double // ms
        let pane: String?, state: String?, title: String?, zur: String?
        let turn: Int?
        let isZur: Bool?
        /// Set by the app: the remote host it was read from, nil here.
        var host: String? = nil
        enum CodingKeys: String, CodingKey { case t, pane, state, title, zur, turn, isZur = "is_zur" }
    }
    struct Segment: Equatable { var from, to: Date; let state: String }
    struct Lane: Equatable, Identifiable { let id: String, label: String, isZur: Bool, segments: [Segment] }
    struct Hour: Equatable, Identifiable { let start: Date; var turns: Int; var id: Date { start } }
    let start: Date, now: Date
    private(set) var lanes: [Lane] = []
    private(set) var hours: [Hour]
    /// When each pane's last line came, by its lane's id ("host|pane"): what its age on the dashboard counts from.
    private(set) var last: [String: Date] = [:]
    var turns: Int { hours.reduce(0) { $0 + $1.turns } }

    /// A pane's lane id; `host` is nil on the lead's machine.
    static func key(_ pane: String, host: String?) -> String { "\(host ?? "")|\(pane)" }

    /// How long ago pane `key`'s last line came: "now", "4m", "3h"; nil without one.
    func age(_ key: String) -> String? {
        guard let t = last[key] else { return nil }
        let m = Int(now.timeIntervalSince(t) / 60)
        return m < 1 ? "now" : m < 60 ? "\(m)m" : m < 1440 ? "\(m / 60)h" : "\(m / 1440)d"
    }

    /// `label(line)`: a crew member's label, if the app knows it.
    init(_ lines: [Line], now: Date, label: (Line) -> String? = { _ in nil }) {
        let hour: TimeInterval = 3600
        self.now = now
        start = now.addingTimeInterval(-24 * hour)
        let first = (Calendar.current.dateInterval(of: .hour, for: now)?.start ?? now).addingTimeInterval(-23 * hour)
        hours = (0..<24).map { Hour(start: first.addingTimeInterval(Double($0) * hour), turns: 0) }
        var byPane: [String: [Line]] = [:]
        for l in lines { if let p = l.pane { byPane[Self.key(p, host: l.host), default: []].append(l) } }
        for (key, ls) in byPane {
            let ls = ls.sorted { $0.t < $1.t }, date = { (l: Line) in Date(timeIntervalSince1970: l.t / 1000) }
            last[key] = ls.last.map(date)
            var segs: [Segment] = []
            for (i, l) in ls.enumerated() {
                if i > 0 {
                    let p = ls[i - 1]
                    let done = if let a = l.turn, let b = p.turn { max(0, a - b) } else { p.state == "working" && l.state != "working" ? 1 : 0 }
                    let bin = Int((date(l).timeIntervalSince(first) / hour).rounded(.down))
                    if hours.indices.contains(bin) { hours[bin].turns += done }
                }
                let from = max(date(l), start), to = min(i + 1 < ls.count ? date(ls[i + 1]) : now, now), state = l.state ?? ""
                guard state != "closed", to > from else { continue }
                if let s = segs.last, s.state == state, s.to == from { segs[segs.count - 1].to = to } else { segs.append(Segment(from: from, to: to, state: state)) }
            }
            guard let last = ls.last, !segs.isEmpty else { continue }
            let isZur = last.isZur == true
            let name = [isZur ? last.zur : nil, label(last), last.title, last.pane].compactMap { $0 }.first { !$0.isEmpty } ?? key
            lanes.append(Lane(id: key, label: name, isZur: isZur, segments: segs))
        }
        lanes.sort { ($0.isZur ? 0 : 1, $0.segments[0].from, $0.id) < ($1.isZur ? 0 : 1, $1.segments[0].from, $1.id) }
    }
}

import Charts
import SwiftUI

/// A lead Zur's team in place of the panes, which keep running behind it; the Zurs panel stays open beside it.
/// Counts, what the team needs from you, each Zur with its crew, and the last 24 h from `captain history`:
/// a lane per agent coloured by state, and the turns finished each hour.
struct TeamDashboard: View {
    @EnvironmentObject var ws: Workspace
    @ObservedObject private var captains = Captains.shared
    @FocusState private var focused: Bool
    @State private var history: TeamHistory?
    @State private var historyNote: String?
    let zur: String

    var body: some View {
        if let lead = captains.list.first(where: { $0.id == zur }) {
            // A remote Zur's pane ids are its host's: this Mac has no turn count for them.
            let team = Captains.team(of: lead, in: captains.list) { pane, host in host == nil ? ws.metas[pane]?.turn : nil }
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    captains.face(lead, size: 28)
                    Text("\(lead.name)'s Team").font(.title3.weight(.semibold))
                    Spacer(minLength: 0)
                    IconButton(symbol: "xmark", help: "Close Team Dashboard (Esc)") { ws.dashboard = nil }
                }
                HStack(spacing: 10) {
                    stat(team.working, "Working")
                    stat(team.blocked, "Blocked or Error", warn: true)
                    stat(team.needs, "Need You", warn: true)
                    stat(team.turns, "Turns").help("Turns finished by the agents on this Mac")
                }
                HStack(alignment: .top, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Needs You").font(.headline)
                        ScrollView {
                            VStack(spacing: 8) {
                                if team.needs == 0 { Text("Nothing waiting on you.").font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) }
                                ForEach(team.zurs) { c in ForEach(c.openNeeds) { NeedCard(captain: c, need: $0) } }
                            }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    }
                    .frame(minWidth: 240, idealWidth: 300, maxWidth: 320)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) { ForEach(team.zurs) { section($0) } }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                graphs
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

    /// Reads the history: the lead's team from its host, and any of its Zurs on another host from theirs. On a
    /// failure the last graphs stay, with a note.
    private func loadHistory() async {
        guard let lead = captains.list.first(where: { $0.id == zur }) else { return }
        let zurs = Captains.team(of: lead, in: captains.list) { _, _ in nil }.zurs.filter { $0.id == lead.id || $0.host != lead.host }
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

    /// The swimlanes and the turns per hour, or a quiet note.
    @ViewBuilder private var graphs: some View {
        let note = historyNote.map { Text($0).font(.caption).foregroundStyle(.secondary) }
        if let h = history {
            let names = Dictionary(uniqueKeysWithValues: h.lanes.map { ($0.id, $0.label) })
            let height = CGFloat(h.lanes.count) * 20 + 24
            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Last 24 Hours").font(.headline)
                    if h.lanes.isEmpty {
                        Text("Nothing happened in the last 24 hours.").font(.callout).foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            Chart(h.lanes) { lane in
                                ForEach(lane.segments, id: \.from) { s in
                                    BarMark(xStart: .value("From", s.from), xEnd: .value("To", s.to), y: .value("Agent", lane.id), height: 10)
                                        .foregroundStyle(StatusDot.colors[s.state] ?? Theme.inkSoft.opacity(0.4))
                                }
                            }
                            .chartXScale(domain: h.start...h.now)
                            .chartXAxis { AxisMarks(values: .stride(by: .hour, count: 6)) { AxisGridLine(); AxisValueLabel(format: .dateTime.hour()) } }
                            .chartYAxis {
                                AxisMarks(position: .leading) { v in
                                    AxisValueLabel { Text(v.as(String.self).flatMap { names[$0] } ?? "").lineLimit(1).frame(maxWidth: 130, alignment: .leading) }
                                }
                            }
                            .frame(height: height)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(height: min(height, 200))
                    }
                    note
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Turns per Hour (\(h.hours.reduce(0) { $0 + $1.turns }))").font(.headline)
                    Chart(h.hours) { BarMark(x: .value("Hour", $0.start, unit: .hour), y: .value("Turns", $0.turns)).foregroundStyle(StatusDot.colors["done"] ?? .green) }
                        .chartXAxis { AxisMarks(values: .stride(by: .hour, count: 6)) { AxisGridLine(); AxisValueLabel(format: .dateTime.hour()) } }
                        .frame(height: 120)
                }
                .frame(width: 280)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("Last 24 Hours").font(.headline)
                note ?? Text("Reading the history…").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func stat(_ n: Int, _ label: String, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(n)").font(.title.weight(.semibold)).foregroundStyle(warn && n > 0 ? Color.orange : Color.primary)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// A Zur's card, which shows it in the panel, and its crew under it.
    private func section(_ c: Captain) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { ws.captainShown = c.id; ws.captainsOpen = true } label: {
                HStack(alignment: .top, spacing: 10) {
                    captains.face(c, size: 32, status: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.host.map { "\(c.name) · \($0.name)" } ?? c.name).font(.headline).lineLimit(1)
                        Text(inlineMarkdown(c.message.isEmpty ? (c.status == "closed" ? "Not running" : c.status.capitalized) : c.message))
                            .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10).frame(maxWidth: 480, alignment: .leading)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Show \(c.name) in the Zurs panel")
            if c.pane != nil { CrewStrip(captain: c).padding(.horizontal, -12) } // its cards bring their own margin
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

    /// `label(line)`: a crew member's label, if the app knows it.
    init(_ lines: [Line], now: Date, label: (Line) -> String? = { _ in nil }) {
        let hour: TimeInterval = 3600
        self.now = now
        start = now.addingTimeInterval(-24 * hour)
        let first = (Calendar.current.dateInterval(of: .hour, for: now)?.start ?? now).addingTimeInterval(-23 * hour)
        hours = (0..<24).map { Hour(start: first.addingTimeInterval(Double($0) * hour), turns: 0) }
        var byPane: [String: [Line]] = [:]
        for l in lines { if let p = l.pane { byPane["\(l.host ?? "")|\(p)", default: []].append(l) } }
        for (key, ls) in byPane {
            let ls = ls.sorted { $0.t < $1.t }, date = { (l: Line) in Date(timeIntervalSince1970: l.t / 1000) }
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

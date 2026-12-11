import SwiftUI

/// A lead Zur's team in place of the panes, which keep running behind it; the Zurs panel stays open beside it.
/// Counts, what the team needs from you, and each Zur with its crew. v1: no graphs and no history.
struct TeamDashboard: View {
    @EnvironmentObject var ws: Workspace
    @ObservedObject private var captains = Captains.shared
    @FocusState private var focused: Bool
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
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.background.opacity(0.12))
            .focusable().focusEffectDisabled().focused($focused)
            .onAppear { focused = true }
            .onExitCommand { if focused { ws.dashboard = nil } } // not from a need card's answer field, which has the focus then
        } else {
            Color.clear.onAppear { ws.dashboard = nil } // its Zur was archived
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

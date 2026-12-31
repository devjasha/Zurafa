import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct ZurafaAgentsBundle: WidgetBundle {
    var body: some Widget {
        AgentsLiveActivity()
        HermesLiveActivity()
    }
}

/// "Zurafa agents": the Mac's agents at a glance, with Approve/Deny for permission prompts. Views: AgentsViews.swift.
struct AgentsLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ZurafaAgentsAttributes.self) { context in
            AgentsLockScreen(state: context.state, mac: context.attributes.mac)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) { IslandExpanded(state: context.state) }
            } compactLeading: {
                IslandFace(state: context.state)
            } compactTrailing: {
                IslandCount(state: context.state)
            } minimal: {
                IslandFace(state: context.state)
            }
        }
    }
}

#Preview("Lock Screen", as: .content, using: ZurafaAgentsAttributes(mac: "MacBook Pro")) {
    AgentsLiveActivity()
} contentStates: {
    ZurafaAgentsAttributes.ContentState.sampleTeams()
    ZurafaAgentsAttributes.ContentState.sampleTeams(2)
    ZurafaAgentsAttributes.ContentState.sampleTeams(2, waiting: true)
    ZurafaAgentsAttributes.ContentState.sample()
    ZurafaAgentsAttributes.ContentState.sample(blocked: false)
    ZurafaAgentsAttributes.ContentState.sample(blocked: false, done: true)
}

#Preview("Island", as: .dynamicIsland(.expanded), using: ZurafaAgentsAttributes(mac: "MacBook Pro")) {
    AgentsLiveActivity()
} contentStates: {
    ZurafaAgentsAttributes.ContentState.sampleTeams(2)
    ZurafaAgentsAttributes.ContentState.sampleTeams(2, waiting: true)
    ZurafaAgentsAttributes.ContentState.sample()
    ZurafaAgentsAttributes.ContentState.sample(blocked: false)
}

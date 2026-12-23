import ActivityKit
import AppIntents

// Compiled into the app and the widget extension. The Mac starts and updates the activity through APNs,
// so these types and their JSON keys are the contract with the Mac (attributes-type "ZurafaAgentsAttributes").
struct ZurafaAgentsAttributes: ActivityAttributes {
    struct Agent: Codable, Hashable {
        var pane: String        // daemon pane/terminal id, used by Approve/Deny
        var name: String        // program title, e.g. "Claude Code", "Pi"
        var glyph: String?      // brand asset name, e.g. "claude", "openai", "googlegemini", "pi"; nil -> use `symbol`
        var symbol: String      // SF Symbol fallback, e.g. "sparkle"
        var color: Int?         // 0xRRGGBB badge color; nil = follow theme (white on dark / black on light)
        var place: String       // "Zur · task"; an older Mac: "Workspace · Tab"
        var status: String      // "working" | "blocked" | "completed" | "error"
        var message: String?    // the neutral activity; an older Mac: status message / pane title, <= 120 chars
        var permission: Bool    // blocked on a permission prompt that Yes/No can answer
        var prompt: String?     // the prompt and menu hash Yes/No answer; nil from an older Mac
        var hash: String?
        // From Zurafa 0.1.68 on; nil from an older Mac.
        var zur: String? = nil      // the Zur the pane belongs to; nil for other panes
        var avatar: String? = nil   // its pixel face and tint, AgentChat PixelAvatar ids
        var tint: String? = nil
        var task: String? = nil     // the tab's label, nil when it repeats the Zur
        var activity: String? = nil // what it does, in neutral words ("Running tests"): never a command or path
        var question: String? = nil // blocked: what it asks to do ("Run xcodebuild")
        var since: Double? = nil    // seconds since 1970 it has been in this status
        var crew: [String]? = nil   // a team row's people, lead first then by name: "working" | "waiting" | "idle", <= 8
    }
    struct ContentState: Codable, Hashable {
        var agents: [Agent]     // at most 6, blocked first, then working, then completed/error
        var working: Int
        var blocked: Int
    }
    var mac: String             // Mac's name, static
}

/// Yes or No from the Live Activity, for the prompt and menu it showed. A LiveActivityIntent in the app
/// target runs in the app's process, where it answers like the notification's buttons do.
struct AnswerPermissionIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Answer Permission"
    // Unlocking first: approving runs a command on the Mac.
    static var authenticationPolicy = IntentAuthenticationPolicy.requiresAuthentication

    @Parameter(title: "Pane") var pane: String
    @Parameter(title: "Key") var key: String
    @Parameter(title: "Prompt") var prompt: String
    @Parameter(title: "Menu") var hash: String

    init() {}
    init(pane: String, key: String, prompt: String, hash: String) {
        self.pane = pane
        self.key = key
        self.prompt = prompt
        self.hash = hash
    }

    func perform() async throws -> some IntentResult {
        #if !WIDGET
        await Notifications.answer(pane, key: key, prompt: prompt, hash: hash)
        #endif
        return .result()
    }
}

/// "More…" on the Live Activity: opens the app on the pane, where the card shows every option.
struct OpenPaneIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Open Pane"
    static var openAppWhenRun = true

    @Parameter(title: "Pane") var pane: String

    init() {}
    init(pane: String) { self.pane = pane }

    func perform() async throws -> some IntentResult {
        #if !WIDGET
        await MainActor.run { MacClient.shared.openPane = pane }
        #endif
        return .result()
    }
}

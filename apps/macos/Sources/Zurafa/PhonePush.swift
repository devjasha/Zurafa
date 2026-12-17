import CoreGraphics
import Foundation

/// Sends agent notifications to phones running the Zurafa iOS app, through the relay on the website,
/// which holds the Apple Push key. Phones register with the daemon; see `push.register`.
enum PhonePush {
    static let relay = URL(string: "https://zurafa-website.vercel.app/api/push")!

    /// Someone used this Mac's keyboard or mouse in the last two minutes.
    static var userAtMac: Bool {
        let idle = [CGEventType.keyDown, .mouseMoved, .leftMouseDown, .scrollWheel]
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
        return idle < 120
    }

    /// What a permission push carries so the phone can answer it: the prompt and the menu's hash
    /// (never the labels), and the number of the "Yes, always allow" option when it may be offered.
    struct Approval: Equatable {
        var prompt: String
        var hash: String
        var always: Int?
    }

    static func send(pane: String, thread: String, title: String, subtitle: String, body: String, answerable: Bool, approval: Approval? = nil) {
        Task {
            guard let devices = try? await DaemonClient.shared.request(["type": .string("push.list")]).devices else { return }
            // Without the prompt and its menu the phone can only open the pane.
            let category = approval == nil ? "" : approval?.always != nil ? "permission-always" : "permission"
            for device in devices {
                var push: [String: Any] = [
                    "token": device.token, "sandbox": device.sandbox, "pane": pane, "thread": thread,
                    "title": title, "subtitle": subtitle, "body": body, "category": answerable ? category : "",
                ]
                if let approval, answerable {
                    push["prompt"] = approval.prompt
                    push["hash"] = approval.hash
                    push["always"] = approval.always
                }
                // Apple answers 410 once the app is gone from that phone.
                if await post(push) == 410 {
                    _ = try? await DaemonClient.shared.request(["type": .string("push.unregister"), "token": .string(device.token)])
                }
            }
        }
    }

    /// The relay's HTTP status, nil when it could not be reached.
    private static func post(_ body: [String: Any]) async -> Int? {
        var request = URLRequest(url: relay)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return (try? await URLSession.shared.data(for: request)).flatMap { ($0.1 as? HTTPURLResponse)?.statusCode }
    }

    // MARK: Approvals: what leaves the Mac, through the relay and Apple, about a permission prompt.

    /// The option a notification may offer as "Yes, always allow this". None for Codex: its option
    /// writes the user's global Codex rules, so only the apps' cards offer it, with a warning. A menu
    /// that names Codex counts too, for panes the Mac can't tell (remote tabs, unknown agents).
    static func alwaysOption(_ labels: [String], program: Program) -> Int? {
        program == .codex || labels.contains(where: { $0.contains("Codex") }) ? nil : ProgramStatus.alwaysOption(labels)
    }

    /// The push's text for a permission prompt: the command, file or address, then the agent's reason,
    /// secrets masked. An edit sends only its file's path: what gets written can hold keys.
    static func approvalBody(_ record: ProgramStatus) -> String {
        var detail = record.detail ?? ""
        if record.title?.hasPrefix("Edit ") == true { detail = String(detail.prefix { $0 != "\n" }) }
        return [maskSecrets(detail), maskSecrets(record.msg ?? "")].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static let masks: [(NSRegularExpression, String)] = [
        // JSON string values whose key says key, token, secret, password or auth (an MCP tool's input is JSON).
        (#"(?i)("(?:[^"\\]|\\.)*(?:key|token|secret|password|auth)(?:[^"\\]|\\.)*"\s*:\s*)"(?:[^"\\]|\\.)*""#, "$1\"•••\""),
        // Header values: Authorization, Cookie, and any header whose name says key, token, secret or auth.
        (#"(?i)\b((?:[a-z0-9-]*(?:key|token|secret|auth)[a-z0-9-]*|cookie|set-cookie)\s*:\s*)[^'"\n]+"#, "$1•••"),
        // user:pass@ in a URL.
        (#"(?i)\b([a-z][a-z0-9+.-]*://[^/\s:@]+):[^/\s@]+@"#, "$1:•••@"),
        // URL query values for keys that name a secret.
        (##"(?i)([?&][a-z0-9_.-]*(?:token|key|secret|password|sig|signature)=)[^&\s'"#]+"##, "$1•••"),
        // curl -u user:pass.
        (#"(?<=^|\s)(-u|--user)(\s+|=)([^\s:]+):\S+"#, "$1$2$3:•••"),
        // --password X, --token X (and =X).
        (#"(?<=^|\s)(--password|--token)(\s+|=)\S+"#, "$1$2•••"),
        // mysql's -pPASSWORD; -p alone (a port, a prompt) stays.
        (#"(?<=^|\s)-p[^\s=-]\S*"#, "-p•••"),
        // At a word's start, as the shell sets them: NAME_TOKEN=, NAME_KEY=, NAME_SECRET=, NAME_PASSWORD=, and bare TOKEN=, SECRET=, PASSWORD=.
        (#"(?i)(?<=^|[\s;(])((?:[a-z0-9_]*_)?(?:token|secret|password|passwd)|[a-z0-9_]*_key)=(?:"[^"]*"|'[^']*'|\S+)"#, "$1=•••"),
        // Known key formats, at 20 characters or more.
        (#"\b(?=[A-Za-z0-9_-]{20,})(?:sk-|ghp_|github_pat_|xox[a-z]-|AKIA)[A-Za-z0-9_-]+"#, "•••"),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }
    // shortcut: '/' ends a run, so paths stay readable; a base64 secret with '/' in it is masked only in its long pieces.
    private static let longRun = try! NSRegularExpression(pattern: #"[A-Za-z0-9+=_-]{32,}"#)

    /// `text` with what looks like a secret replaced by •••: best effort, before it goes to the relay.
    static func maskSecrets(_ text: String) -> String {
        var out = text
        for (regex, template) in masks {
            out = regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: template)
        }
        // Long base64 or hex runs (- and _ count), with both letters and digits, as tokens have.
        for match in longRun.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed() {
            guard let range = Range(match.range, in: out) else { continue }
            let run = out[range]
            if run.contains(where: \.isLetter) && run.contains(where: \.isNumber) { out.replaceSubrange(range, with: "•••") }
        }
        return out
    }

    // MARK: "Zurafa agents" Live Activity; the iOS app's ZurafaAgentsAttributes decodes these.

    struct Agent: Codable, Equatable {
        var pane: String
        var name: String
        var glyph: String?
        var symbol: String
        var color: UInt32?
        var place: String
        var status: String // working, blocked, completed or error
        var message: String?
        var permission: Bool
        /// The prompt and menu hash its Yes and No answer; nil until the menu is on screen.
        var prompt: String? = nil
        var hash: String? = nil
    }
    struct AgentsState: Codable, Equatable {
        var agents: [Agent] // at most 6, blocked first
        var working: Int
        var blocked: Int
    }

    @MainActor private static var latest: AgentsState?
    @MainActor private static var pushed: AgentsState?
    @MainActor private static var pushedAt = Date.distantPast
    @MainActor private static var pending: Task<Void, Never>?
    /// Phones sent a push-to-start that have not registered their activity's token yet.
    @MainActor private static var starting: Set<String> = []
    private static let mac = Host.current().localizedName ?? "Mac"

    /// Takes the agents' state on every pane change; pushes it at most every 5 s, at once when an agent becomes blocked.
    @MainActor static func activity(_ state: AgentsState) {
        guard state != latest else { return }
        let urgent = state.blocked > (latest?.blocked ?? 0)
        latest = state
        if urgent { pending?.cancel(); pending = nil }
        guard pending == nil else { return } // the pending push takes the latest state
        let wait = urgent ? 0 : max(0, 5 - Date().timeIntervalSince(pushedAt))
        pending = Task { @MainActor in
            // Even a zero wait lets the rest of this event's changes land first.
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            pending = nil
            guard let state = latest, state != pushed else { return }
            let blocked = state.blocked > (pushed?.blocked ?? 0) ? state.agents.first { $0.status == "blocked" } : nil
            pushed = state
            pushedAt = Date()
            await pushActivity(state, alert: blocked.map { ["title": "\($0.name) needs you", "body": $0.message ?? $0.place] })
        }
    }

    @MainActor private static func pushActivity(_ state: AgentsState, alert: [String: String]?) async {
        guard let devices = try? await DaemonClient.shared.request(["type": .string("push.list")]).devices,
              let encoded = try? JSONEncoder().encode(state), let content = try? JSONSerialization.jsonObject(with: encoded) else { return }
        let active = state.working + state.blocked > 0
        if !active { starting = [] }
        for device in devices {
            var body: [String: Any] = ["kind": "activity", "sandbox": device.sandbox, "state": content]
            if let token = device.activity_token, !token.isEmpty {
                starting.remove(device.token)
                body["token"] = token
                body["event"] = active ? "update" : "end"
                if !active { body["dismissal"] = Int(Date().timeIntervalSince1970) + 300 }
            } else if active, let token = device.start_token, !starting.contains(device.token) {
                starting.insert(device.token)
                body["token"] = token
                body["event"] = "start"
                body["attributes"] = ["mac": mac]
            } else { continue }
            // Apple shows a start's alert, so it needs one even when nobody is blocked.
            if let alert = alert ?? (body["event"] as? String == "start" ? ["title": "Zurafa agents", "body": "\(state.working) working on \(mac)"] : nil) {
                body["alert"] = alert
            }
            // 410: the activity is over on the phone; forget its token so the next change starts a new one.
            if await post(body) == 410, body["event"] as? String != "start" {
                _ = try? await DaemonClient.shared.request(["type": .string("push.register"), "device": .object(["token": .string(device.token), "activity_token": .string("")])])
            }
        }
    }
}

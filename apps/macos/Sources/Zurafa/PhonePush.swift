import Foundation

/// Sends agent notifications to phones running the Zurafa iOS app, through the relay on the website,
/// which holds the Apple Push key. Phones register with the daemon; see `push.register`.
enum PhonePush {
    /// With the slash: the website redirects /api/push to it.
    static let relay = URL(string: "https://zurafa-website.vercel.app/api/push/")!

    /// Whether a push goes out: never while the iPhone app is open (the daemon's `phone_open`), except a
    /// permission prompt, which the app shows only inside its pane. Using the Mac holds nothing back.
    /// One open phone silences every phone: the daemon keeps one presence, not one per device.
    static func goesOut(phoneOpen: Bool, permission: Bool) -> Bool {
        permission || !phoneOpen
    }

    /// Whether a pane's push goes to the phone at all (2026-12-22, the user: only the lead sends; it tells you when
    /// someone may not run something). `zur`: the Zur the pane works for, `own`: it is that Zur's own pane.
    /// A permission prompt always goes (from the lead, `promptTitle`); else only a lead Zur's own pane, or any pane
    /// while there are no Zurs at all.
    @MainActor static func pushes(_ m: PaneMeta, zur: Captain?, own: Bool, in list: [Captain]) -> Bool {
        m.waitingForPermission || speaks(zur: zur, own: own, in: list)
    }

    /// Whether a pane speaks to the phone for itself (pushes, its own Live Activity row): a lead Zur's own pane,
    /// or any pane while there are no Zurs.
    @MainActor static func speaks(zur: Captain?, own: Bool, in list: [Captain]) -> Bool {
        zur.map { own && Captains.lead(of: $0, in: list) == nil } ?? list.isEmpty
    }

    /// A Zur's name as a push title starts it: "giratina" → "Giratina".
    static func titled(_ name: String) -> String { name.prefix(1).uppercased() + name.dropFirst() }

    /// A permission push's title, sent as the lead: "Giratina: Reshiram needs approval"; the lead's own, or a pane with
    /// no lead, under its own name.
    static func promptTitle(lead: String?, agent: String) -> String {
        let asks = "\(titled(agent)) needs approval"
        return lead.map { $0 == agent ? asks : "\(titled($0)): \(asks)" } ?? asks
    }

    /// A push's subtitle: under a Zur only the tab, unless it repeats the workspace or the Zur ("zur: giratina");
    /// else where the pane is, each place once.
    static func subtitle(host: String?, session: String?, tab: String?, zur: String?) -> String {
        if let zur { return tab.flatMap { [session, "zur: \(zur)", ""].contains($0) ? nil : $0 } ?? "" }
        var out: [String] = []
        for p in [host.map { "on \($0)" }, session, tab] { if let p, !p.isEmpty, !out.contains(p) { out.append(p) } }
        return out.joined(separator: " · ")
    }

    /// `text` without Markdown: no `**`, `__`, `~~`, backticks, heading, quote or list markers; a link as its words;
    /// whitespace collapsed to single spaces.
    static func plainText(_ text: String) -> String {
        var t = text.replacingOccurrences(of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?m)^[ \t]*(#{1,6}|>|[-*+]|\d+[.)])[ \t]+"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\*\*|__|~~|`"#, with: "", options: .regularExpression)
        return t.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// A finished pane's push body: plain words, secrets masked (before the cut, so a cut key can't slip past), at most 180.
    static func pushBody(_ text: String) -> String {
        let t = Secrets.mask(plainText(text))
        return t.count > 180 ? t.prefix(179) + "…" : t
    }

    /// What a permission push carries so the phone can answer it: the prompt and the menu's hash
    /// (never the labels), and the number of the "Yes, always allow" option when it may be offered.
    struct Approval: Equatable {
        var prompt: String
        var hash: String
        var always: Int?
    }

    /// `permission`: a permission prompt's push, answerable or not.
    static func send(pane: String, thread: String, title: String, subtitle: String, body: String, answerable: Bool,
                     permission: Bool = false, approval: Approval? = nil) {
        Task {
            guard let list = try? await DaemonClient.shared.request(["type": .string("push.list")]), let devices = list.devices,
                  goesOut(phoneOpen: list.phone_open == true, permission: permission) else { return }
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
        return [Secrets.mask(detail), Secrets.mask(record.msg ?? "")].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    // MARK: "Zurafa agents" Live Activity; the iOS app's ZurafaAgentsAttributes decodes these.

    struct Agent: Codable, Equatable {
        var pane: String
        var name: String
        var glyph: String?
        var symbol: String
        var color: UInt32?
        var place: String  // older phones: "Zur · task"
        var status: String // working, blocked, completed or error
        var message: String? // older phones: the same neutral words as `activity`
        var permission: Bool
        /// The prompt and menu hash its Yes and No answer; nil until the menu is on screen.
        var prompt: String? = nil
        var hash: String? = nil
        /// The Zur this pane belongs to and its pixel face (ids as in AgentChat's PixelAvatar); nil for other panes.
        var zur: String? = nil
        var avatar: String? = nil
        var tint: String? = nil
        /// The tab's label; nil when it only repeats the workspace or the Zur.
        var task: String? = nil
        /// `activityText`: never a raw command, path or message.
        var activity: String? = nil
        /// Blocked only: `question`, what it asks to do in a word or two.
        var question: String? = nil
        /// When it entered this status, seconds since 1970.
        var since: Double? = nil
        /// A team row's people for the phone's ring: the lead, then its Zurs by name, each "working", "waiting" or
        /// "idle", at most 8; nil for other rows (and from older Macs), which draw as before.
        var crew: [String]? = nil
    }

    // MARK: The words a Lock Screen shows. This table is the safety rule: no command, path, URL or final message
    // leaves the Mac in a Live Activity, as nothing else masks them there. PhonePushTests pins it.

    private static let interpreters: Set<String> = ["python", "python3", "node", "ruby", "perl", "bash", "sh", "zsh", "fish", "deno", "bun", "osascript", "php"]

    /// `w` when it is a plain word (a program or file name), else nil: no "/", ":", "=", "@", quotes or spaces.
    private static func plain(_ w: Substring?) -> String? {
        guard let w, w.count <= 30, w.first?.isLetter == true,
              w.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._+-".contains($0)) }) else { return nil }
        return String(w)
    }

    /// What an agent is doing, for the Live Activity: `text` is its status message or pane title.
    static func activityText(state: String, text: String?, record: ProgramStatus? = nil) -> String {
        switch state {
        case "blocked": return record.map(question) ?? "Waiting for you"
        case "done", "completed": return "Finished"
        case "error": return "Stopped on an error"
        default: break
        }
        // Pane titles start with a spinner glyph ("✳ Running …").
        let words = (text ?? "").drop { !$0.isLetter }.split(whereSeparator: \.isWhitespace)
        guard let verb = words.first else { return "Working" }
        let rest = words.dropFirst()
        switch verb {
        case "Running":
            if rest.first.map({ interpreters.contains(String($0)) }) == true || rest.contains(where: { $0.contains("<<") }) { return "Running a script" }
            if rest.contains(where: { $0.lowercased().contains("test") }) { return "Running tests" }
            return plain(rest.first).map { "Running \($0)" } ?? "Running a command"
        case "Editing", "Reading", "Writing", "Updating", "Creating":
            return plain(rest.first?.split(separator: "/").last).map { "\(verb) \($0)" } ?? "\(verb) a file"
        default:
            return "Working"
        }
    }

    /// A prompt's question for the Lock Screen: the tool and the first word of what it runs or edits, never the
    /// whole command, a path or an address.
    static func question(_ r: ProgramStatus) -> String {
        guard r.kind == "permission" else { return r.kind == "question" ? "Asks you a question" : "Waiting for you" }
        let title = r.title ?? ""
        let first = (r.detail ?? "").split(whereSeparator: \.isWhitespace).first
        if title == "Run a command" {
            if first.map({ interpreters.contains(String($0)) }) == true { return "Run a script" }
            return plain(first).map { "Run \($0)" } ?? "Run a command"
        }
        if title.hasPrefix("Edit ") { return plain(title.dropFirst(5).split(separator: "/").last).map { "Edit \($0)" } ?? "Edit a file" }
        if title.hasPrefix("Fetch ") { return "Fetch a web page" }
        if title.hasPrefix("Use ") { return plain(title.dropFirst(4).split(separator: " ").first).map { "Use \($0)" } ?? "Use a tool" }
        return "Needs approval"
    }
    struct AgentsState: Codable, Equatable {
        var agents: [Agent] // at most 6, blocked first
        var working: Int
        var blocked: Int
    }

    /// A live pane for the Live Activity: its row as it would show alone (its own Zur's face, the tab as `task`),
    /// the Zur it works for, whether it is that Zur's own pane, and whether it shows a permission prompt.
    struct LivePane {
        var row: Agent
        var zur: Captain?
        var own: Bool
        var asking: Bool
    }

    /// The Live Activity's rows (2026-12-23, the user: a team's work shows while only a member works): one row per
    /// team under its lead's name and face, live while anyone on it works, saying who in `activity` ("Ampharos running
    /// tests") and the others in `task` ("Reshiram working · 1 waiting"); and one row per prompt, with the exact pane
    /// and hash its buttons answer. A lead's own prompt is its team's row. A pane with no Zur while Zurs exist shows
    /// only when it asks; with no Zurs each pane is its own row. Done panes leave after 10 minutes. Prompts first, at most 6.
    @MainActor static func teamRows(_ panes: [LivePane], in list: [Captain], now: Double) -> AgentsState {
        var rows: [Agent] = [], teams: [(lead: Captain, members: [LivePane])] = []
        var leadAsks: [String: Int] = [:], waiting: [String: Int] = [:] // lead id → its own prompt's row; members' prompts
        for p in panes where p.row.status != "completed" || now - (p.row.since ?? now) <= 600 {
            let lead = Captains.pushLead(of: p.zur, in: list)
            if p.row.status == "blocked" {
                var row = p.row
                if let lead, p.own, p.zur?.id == lead.id { leadAsks[lead.id] = rows.count }
                else if let lead {
                    waiting[lead.id, default: 0] += 1
                    // Someone else's prompt shows under its lead: "giratina · reshiram needs approval".
                    if lead.id != p.zur?.id {
                        row.task = String("\(p.zur?.name ?? row.name) \(p.asking ? "needs approval" : "needs you")".prefix(120))
                        row.zur = String(lead.name.prefix(60))
                        (row.avatar, row.tint) = (lead.pixel.avatar, lead.pixel.color)
                    }
                }
                row.place = String([row.zur, row.task].compactMap { $0 }.joined(separator: " · ").prefix(120))
                rows.append(row)
            } else if let lead, p.zur != nil {
                if let i = teams.firstIndex(where: { $0.lead.id == lead.id }) { teams[i].members.append(p) } else { teams.append((lead, [p])) }
            } else if list.isEmpty { rows.append(p.row) }
        }
        // The ring's order is the only thing telling its segments apart, so it stays put: the lead, then by name.
        // Members on other machines known only by name (`remoteMembers` with no Captain entry) are left out.
        func people(of lead: Captain) -> [String] {
            let team = [lead] + list.filter { $0.id != lead.id && Captains.pushLead(of: $0, in: list)?.id == lead.id }.sorted { $0.name < $1.name }
            return team.prefix(8).map { c in
                let states = Set(panes.filter { $0.zur?.id == c.id }.map(\.row.status))
                return states.contains("blocked") ? "waiting" : states.contains("working") ? "working" : "idle"
            }
        }
        for (lead, members) in teams {
            let workers = members.filter { $0.row.status == "working" }.sorted { ($0.row.since ?? 0) > ($1.row.since ?? 0) }
            let leads = { (p: LivePane) in p.own && p.zur?.id == lead.id }
            guard let head = workers.first(where: leads) ?? workers.first ?? members.max(by: { ($0.row.since ?? 0) < ($1.row.since ?? 0) }) else { continue }
            func name(_ p: LivePane) -> String { titled(p.zur?.name ?? p.row.name) + (p.own ? "" : " crew") }
            let said = head.row.activity ?? "Working"
            let activity = leads(head) ? said : "\(name(head)) \(said.prefix(1).lowercased() + said.dropFirst())"
            var others: [String] = []
            for p in workers where p.row.pane != head.row.pane && !others.contains(name(p)) && name(p) != name(head) { others.append(name(p)) }
            let crew = others.isEmpty ? nil : others.prefix(2).joined(separator: ", ") + (others.count > 2 ? " +\(others.count - 2)" : "") + " working"
            let team = [crew, waiting[lead.id].map { "\($0) waiting" }].compactMap { $0 }
            if let i = leadAsks[lead.id] {
                // The team first, the tab last: a cut line must still say who works ("release · Ampharo…" did not).
                rows[i].task = String(([activity] + team + [rows[i].task].compactMap { $0 }).joined(separator: " · ").prefix(120))
                rows[i].place = String([rows[i].zur, rows[i].task].compactMap { $0 }.joined(separator: " · ").prefix(120))
                rows[i].crew = people(of: lead)
                continue
            }
            let task = team.isEmpty ? nil : String(team.joined(separator: " · ").prefix(120))
            let status = !workers.isEmpty ? "working" : members.contains { $0.row.status == "error" } ? "error" : "completed"
            let since = workers.isEmpty ? members.compactMap(\.row.since).max() : workers.compactMap(\.row.since).min()
            let zur = String(lead.name.prefix(60)), line = String(activity.prefix(120))
            rows.append(Agent(pane: head.row.pane, name: head.row.name, glyph: head.row.glyph, symbol: head.row.symbol, color: head.row.color,
                              place: String([zur, task].compactMap { $0 }.joined(separator: " · ").prefix(120)), status: status,
                              message: line, permission: false, zur: zur, avatar: lead.pixel.avatar, tint: lead.pixel.color, task: task,
                              activity: line, since: since, crew: people(of: lead)))
        }
        let rank = ["blocked": 0, "working": 1]
        rows.sort { (rank[$0.status] ?? 2, $0.place, $0.pane) < (rank[$1.status] ?? 2, $1.place, $1.pane) }
        return AgentsState(agents: Array(rows.prefix(6)), working: rows.filter { $0.status == "working" }.count,
                           blocked: rows.filter { $0.status == "blocked" }.count)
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
            await pushActivity(state, alert: blocked.map { ["title": "\($0.zur ?? $0.name) needs you", "body": $0.question ?? $0.place] })
        }
    }

    /// `state` at most `limit` bytes: APNs refuses a whole update over 4 KB, alert included. First the last rows'
    /// crews go, then the last rows, so a prompt (rows are sorted prompts first) never leaves for a ring.
    static func fitting(_ state: AgentsState, limit: Int = 3000) -> AgentsState {
        var state = state
        while (try? JSONEncoder().encode(state).count) ?? 0 > limit {
            if let i = state.agents.lastIndex(where: { $0.crew != nil }) { state.agents[i].crew = nil }
            else if state.agents.count > 1 { state.agents.removeLast() } else { break }
        }
        return state
    }

    @MainActor private static func pushActivity(_ state: AgentsState, alert: [String: String]?) async {
        guard let devices = try? await DaemonClient.shared.request(["type": .string("push.list")]).devices,
              let encoded = try? JSONEncoder().encode(fitting(state)), let content = try? JSONSerialization.jsonObject(with: encoded) else { return }
        #if DEBUG
        print("Live Activity state: \(encoded.count) bytes (APNs takes 4 KB with the alert)")
        #endif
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

import Foundation

/// Hermes' scheduled tasks (its cron jobs, `GET /api/jobs`) and their runs (cron sessions), read only: what the task pill,
/// the task list and a task's detail show. Zurafa never pauses, runs or deletes a task. Shared by the iPhone and the Mac
/// (linked into apps/macos Sources and Tests); Windows has the same rules in model.js.
struct HermesJob: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var prompt = ""
    /// `schedule_display`, else the schedule's own display or expression.
    var schedule = ""
    var timezone: String?
    var paused = false
    var next: Date?
    var last: Date?
    /// `latest_execution.started_at`: when the latest run started.
    var started: Date?
    var status: String?
    var error: String?
    var streak = 0
    var deliver: String?

    enum Health: String { case ok, error, paused, waiting }
    var health: Health {
        if paused { return .paused }
        if streak > 0 || ["error", "failed", "failure", "timeout"].contains(status?.lowercased() ?? "") { return .error }
        return last == nil && status == nil ? .waiting : .ok
    }

    /// Where a run's answer goes, "Telegram" for `telegram:1234`; nil when Hermes keeps it.
    var target: String? {
        guard let d = deliver?.trimmingCharacters(in: .whitespaces), !d.isEmpty, !["local", "none", "origin"].contains(d.lowercased()) else { return nil }
        let head = d.split(separator: ":").first.map(String.init) ?? d
        return head.prefix(1).uppercased() + head.dropFirst()
    }
}

/// One run of a task: a session of `source=cron`. Hermes names no task on it.
struct HermesRun: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var started: Date?
}

enum HermesTasks {
    /// What ⓘ offers to copy: a task's answer that ends so makes a card on the iPhone's Hermes start screen (HermesWidgets).
    static let widgetHelp = "Ask Hermes to create a scheduled task that ends with a `zurafa-widget` block, like this:"
    static let widgetExample = """
    ```zurafa-widget
    {"v":1,"id":"mails","type":"list","title":"Mails today","items":[{"text":"Invoice due 5 Jan","state":"warn"},{"text":"Meeting moved to Friday","state":"ok"}],"caption":"14 newsletters, nothing urgent","tint":"orange","ask":"Show me the invoice","stale_after":"36h"}
    ```
    """
    /// How near a run's start must be to a task's last run to count as probably its run.
    static let near: TimeInterval = 5 * 60

    /// `{jobs:[…]}` or the jobs alone, as Hermes or the daemon gives them; anything unreadable is left out.
    static func jobs(_ raw: Any?) -> [HermesJob] {
        let list = raw as? [[String: Any]] ?? (raw as? [String: Any])?["jobs"] as? [[String: Any]] ?? []
        return list.compactMap { j in
            guard let id = string(j["id"]), !id.isEmpty else { return nil }
            let schedule = j["schedule"] as? [String: Any]
            let latest = j["latest_execution"] as? [String: Any]
            let state = (j["state"] as? String)?.lowercased()
            return HermesJob(
                id: id, name: string(j["name"]).flatMap { $0.isEmpty ? nil : $0 } ?? id, prompt: j["prompt"] as? String ?? "",
                schedule: [j["schedule_display"], schedule?["display"], schedule?["expr"], j["schedule"]].lazy.compactMap { $0 as? String }.first { !$0.isEmpty } ?? "",
                timezone: j["timezone"] as? String, paused: state == "paused" || j["enabled"] as? Bool == false,
                next: date(j["next_run_at"]), last: date(j["last_run_at"]), started: date(latest?["started_at"]),
                status: (j["last_status"] as? String) ?? (latest?["status"] as? String), error: (j["last_error"] as? String) ?? (latest?["error"] as? String),
                streak: (j["failure_streak"] as? Int) ?? 0,
                deliver: (j["deliver"] as? String) ?? (j["deliver"] as? [Any])?.first as? String ?? (j["deliver"] as? [String: Any]).flatMap { string($0["platform"]) ?? string($0["target"]) })
        }
    }

    /// The cron sessions of `GET /api/sessions?source=cron` (or the daemon's `runs`), newest first; nothing else.
    static func runs(_ raw: Any?) -> [HermesRun] {
        let list = raw as? [[String: Any]] ?? (raw as? [String: Any])?["data"] as? [[String: Any]] ?? []
        let runs = list.compactMap { s -> HermesRun? in
            // Only what says it is a cron run: widgets are read from these alone.
            guard s["source"] as? String == "cron", let id = string(s["id"]) else { return nil }
            let title = [s["title"], s["preview"]].compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
            return HermesRun(id: id, title: title ?? "Run", started: date(s["started_at"]) ?? date(s["created_at"]) ?? date(s["last_active"]))
        }
        return runs.sorted { ($0.started ?? .distantPast) > ($1.started ?? .distantPast) }
    }

    /// "⏰ 3 tasks · next 07:00" ("⏰ 3 Aufgaben · nächste 07:00" in the German chat), nil without tasks.
    static func pill(_ jobs: [HermesJob], now: Date = Date(), calendar: Calendar = .current, german: Bool = false) -> String? {
        guard !jobs.isEmpty else { return nil }
        let count = german ? "⏰ \(jobs.count) \(jobs.count == 1 ? "Aufgabe" : "Aufgaben")" : "⏰ \(jobs.count) \(jobs.count == 1 ? "task" : "tasks")"
        let next = jobs.filter { !$0.paused }.compactMap(\.next).filter { $0 >= now.addingTimeInterval(-60) }.min()
        return next.map { "\(count) · \(german ? "nächste" : "next") \(clock($0, now: now, calendar: calendar, german: german))" } ?? count
    }

    /// Active tasks, then paused ones, each soonest first.
    static func groups(_ jobs: [HermesJob]) -> (active: [HermesJob], paused: [HermesJob]) {
        let sorted = jobs.sorted { ($0.next ?? .distantFuture, $0.name) < ($1.next ?? .distantFuture, $1.name) }
        return (sorted.filter { !$0.paused }, sorted.filter(\.paused))
    }

    /// The task a run probably came from: its title holds the task's exact name, and it started within a few minutes of
    /// that task's last run. Only one task may fit, else it stays unassigned. A guess to show, never to act on.
    static func origin(of run: HermesRun, in jobs: [HermesJob]) -> HermesJob? {
        guard let started = run.started else { return nil }
        let fits = jobs.filter { j in
            !j.name.isEmpty && run.title.contains(j.name)
                && [j.last, j.started].contains { $0.map { abs($0.timeIntervalSince(started)) <= near } ?? false }
        }
        return fits.count == 1 ? fits[0] : nil
    }

    /// An earlier run of a task: its title holds the task's exact name (one task only), but it didn't start with the task's
    /// last run. Shown as such, so older runs aren't "unassigned"; never acted on.
    static func earlier(of run: HermesRun, in jobs: [HermesJob]) -> HermesJob? {
        guard origin(of: run, in: jobs) == nil else { return nil }
        let fits = jobs.filter { !$0.name.isEmpty && run.title.contains($0.name) }
        return fits.count == 1 ? fits[0] : nil
    }

    /// What a run chat says it is, in the German Hermes chat: "Wohl von X", "Früherer Lauf von X", or "Keiner Aufgabe zugeordnet".
    static func provenance(of run: HermesRun, in jobs: [HermesJob]) -> String {
        if let j = origin(of: run, in: jobs) { return "Wohl von \(j.name)" }
        if let j = earlier(of: run, in: jobs) { return "Früherer Lauf von \(j.name)" }
        return "Keiner Aufgabe zugeordnet"
    }

    /// `text` without its fenced `zurafa-widget` blocks, and the last block's body; an unclosed block stays text.
    static func stripWidget(_ text: String, fence: String = "zurafa-widget") -> (text: String, widget: String?) {
        var kept: [Substring] = [], open: [Substring]?, widget: String?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if var body = open {
                if t.hasPrefix("```") { (widget, open) = (body.joined(separator: "\n"), nil) } else { body.append(line); open = body }
            } else if t.hasPrefix("```"), t.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased() == fence {
                open = []
            } else {
                kept.append(line)
            }
        }
        if let open { kept += ["```" + fence] + open }
        return (kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), widget)
    }

    /// A run's chat lines with the zurafa-widget and zurafa-live blocks taken out of the answers, and the blocks of its last
    /// answer: the run chat shows them apart (a preview, or folded "Widget data" / "Daten der Live-Aktivität") instead of raw JSON.
    static func runLines(_ lines: [String]) -> (lines: [String], widget: String?, live: String?) {
        var widget: String?, live: String?
        let out = lines.map { line -> String in
            guard var o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], o["kind"] as? String == "assistant",
                  let text = o["text"] as? String else { return line }
            let (afterWidget, w) = stripWidget(text)
            let (rest, l) = stripWidget(afterWidget, fence: "zurafa-live")
            (widget, live) = (w, l)
            guard w != nil || l != nil else { return line }
            o["text"] = rest
            return (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? line
        }
        return (out, widget, live)
    }

    /// "07:00" today, "Tue 07:00" within a week, else "5 Jan 07:00".
    static func clock(_ date: Date, now: Date = Date(), calendar: Calendar = .current, german: Bool = false) -> String {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: german ? "de_DE" : "en_GB")
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        f.dateFormat = days == 0 ? "HH:mm" : abs(days) < 7 ? "EEE HH:mm" : "d MMM HH:mm"
        return f.string(from: date)
    }

    /// A time as Hermes gives it: epoch seconds (or milliseconds), or ISO 8601 with or without a zone.
    static func date(_ v: Any?) -> Date? {
        if let n = v as? Double ?? (v as? Int).map(Double.init), n > 0 { return Date(timeIntervalSince1970: n > 1e12 ? n / 1000 : n) }
        guard let s = (v as? String)?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if let n = Double(s) { return date(n) }
        let iso = ISO8601DateFormatter()
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]] {
            iso.formatOptions = options
            if let d = iso.date(from: s) { return d }
        }
        // With a zone but no seconds: "2026-12-31T17:40+01:00".
        let z = DateFormatter()
        z.locale = Locale(identifier: "en_US_POSIX")
        z.dateFormat = "yyyy-MM-dd'T'HH:mmXXXXX"
        if let d = z.date(from: s) { return d }
        // No zone: Hermes' own clock, taken as UTC.
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        for format in ["yyyy-MM-dd'T'HH:mm:ss.SSSSSS", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss"] {
            f.dateFormat = format
            if let d = f.date(from: s) { return d }
        }
        return nil
    }

    private static func string(_ v: Any?) -> String? { (v as? String) ?? (v as? Int).map(String.init) }
}

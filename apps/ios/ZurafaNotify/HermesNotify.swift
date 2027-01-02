import Foundation

// Compiled into the notification service extension, the app and the Mac's tests.

/// Hermes' own notifications (relay kind `hermes-notify`). The relay shows only a neutral fallback and puts Hermes' block in
/// the push's `hermes` field; this extension swaps it in only for a task the user allowed:
///
///     {"aps": {"alert": {"title": "Hermes", "body": "Neue Nachricht von Hermes · in Zurafa öffnen"}, "mutable-content": 1, "category": "hermes", …},
///      "hermes": {"id": "losgehen", "task": "Termine", "kind": "reminder", "title": "Jetzt losgehen", "body": "…", "reply": true, "snooze": true}}
///
/// The sender "Hermes · <task>" is always drawn here; Hermes sets only the title and text. When the extension doesn't run
/// in time, iOS shows the fallback, never the block. The approval is per task: id and task both come from whoever holds
/// the handle, so the id (the collapse id) adds no protection, it would only ask again for every new one.
enum HermesNotify {
    static let group = "group.dev.zurafa.mobile"
    /// [task] the user allowed, written by the app.
    static let tasksKey = "hermesNotifyTasks"
    /// [[id, task]] allowed before approvals were per task: still honoured here, rewritten to tasks by the app (HermesHome).
    static let addedKey = "hermesNotifyAdded"
    /// [[id, task, title]] the extension met without an approval, newest last: the app's "Allow?" asks.
    static let unaskedKey = "hermesNotifyUnasked"
    /// Set on a push shown as "nicht freigegeben": [id, task]. A tap on it opens the approval; Erlauben shows it again (catchUp).
    static let askKey = "hermesAsk"
    static let fallback = "Neue Nachricht von Hermes · in Zurafa öffnen"
    static var store: UserDefaults? { UserDefaults(suiteName: group) }

    struct Shown: Equatable {
        var title: String
        var subtitle = ""
        var body: String
        /// hermes, plus -r with a reply field and -s with "In 10 Min. erinnern" (Notifications registers all four).
        var category = "hermes"
    }

    /// What a push shows, and the ask it leaves when its task isn't allowed; nil for a push that isn't Hermes' own.
    /// Never the task's name on the Lock Screen while not allowed: it is chosen freely and could read like a warning.
    static func shown(_ info: [AnyHashable: Any], tasks: [String]) -> (shown: Shown, unasked: [String]?)? {
        guard let h = info["hermes"] as? [String: Any], let id = h["id"] as? String, let task = h["task"] as? String, !id.isEmpty, !task.isEmpty else { return nil }
        let title = h["title"] as? String ?? ""
        guard tasks.contains(task) else {
            return (Shown(title: "Hermes · nicht freigegeben", body: "Tippen zum Prüfen und Erlauben"), [id, task, String(title.prefix(60))])
        }
        let category = "hermes" + (h["reply"] as? Bool == true ? "-r" : "") + (h["snooze"] as? Bool == true ? "-s" : "")
        return (Shown(title: "Hermes · \(task)", subtitle: title, body: h["body"] as? String ?? "", category: category), nil)
    }

    /// The tasks allowed: the new list and the tasks of the old [id, task] pairs, so an update allows what it allowed before
    /// even when the extension runs before the app rewrote them.
    static func tasks(in store: UserDefaults? = store) -> [String] {
        var tasks = store?.stringArray(forKey: tasksKey) ?? []
        for pair in store?.array(forKey: addedKey) as? [[String]] ?? [] where pair.count == 2 && !tasks.contains(pair[1]) { tasks.append(pair[1]) }
        return tasks
    }
    static func unasked(in store: UserDefaults? = store) -> [[String]] { store?.array(forKey: unaskedKey) as? [[String]] ?? [] }

    /// Keeps one ask per task, the newest, at most 20.
    static func remember(_ ask: [String], in store: UserDefaults? = store) {
        guard let store, ask.count == 3 else { return }
        store.set(Array((unasked(in: store).filter { $0.count != 3 || $0[1] != ask[1] } + [ask]).suffix(20)), forKey: unaskedKey)
    }

    /// After Erlauben for `task` in the app: of the delivered notifications shown as "nicht freigegeben", those of exactly
    /// this task, newest first, at most 3, with what the extension would show now. Other tasks stay grey.
    static func catchUp(_ delivered: [(id: String, date: Date, info: [AnyHashable: Any])], task: String) -> [(id: String, shown: Shown)] {
        delivered.filter { $0.info[askKey] != nil && ($0.info["hermes"] as? [String: Any])?["task"] as? String == task }
            .sorted { $0.date > $1.date }.prefix(3)
            .compactMap { d in shown(d.info, tasks: [task]).flatMap { $0.unasked == nil ? (d.id, $0.shown) : nil } }
    }
}

/// The "Hermes-Verbindung" the user copies once onto Hermes' machine (`zurafa-live-send connect`): the relay's URL and
/// two handles the relay issued, one for notifications (from the device token), one for Live Activities (from the
/// push-to-start token). No token in it, and never sent by the app: only copied.
enum HermesConnectionRules {
    static let relay = "https://zurafa-website.vercel.app/api/push/"

    enum Status: Equatable {
        case notCopied
        case copied
        /// A token changed since the copy: the handles on Hermes' machine no longer reach this iPhone.
        case recopy
    }

    /// The text copied: one line of JSON, the shape zurafa-live-send reads.
    static func text(alert: String?, start: String?, relay: String = relay) -> String {
        var o = ["relay": relay]
        o["alert"] = alert
        o["start"] = start
        return String(decoding: (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
    }

    /// `current` the tokens this iPhone has now, `copied` those the last copy held.
    static func status(current: [String], copied: [String]) -> Status {
        if copied.isEmpty { return .notCopied }
        return current.allSatisfy(copied.contains) ? .copied : .recopy
    }
}

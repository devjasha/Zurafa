import Foundation

// Compiled into the notification service extension, the app and the Mac's tests.

/// Hermes' own notifications (relay kind `hermes-notify`). The relay shows only a neutral fallback and puts Hermes' block in
/// the push's `hermes` field; this extension swaps it in:
///
///     {"aps": {"alert": {"title": "Hermes", "body": "Neue Nachricht von Hermes · in Zurafa öffnen"}, "mutable-content": 1, "category": "hermes",
///              "interruption-level": "active", …},
///      "hermes": {"id": "losgehen", "task": "Termine", "kind": "reminder", "title": "Jetzt losgehen", "body": "…", "reply": true, "snooze": true}}
///
/// Opt-out: the one-time Hermes-Verbindung is the approval, so everything shows at once, except a muted task (neutral,
/// passive, silent: an extension can't drop a notification without Apple's filtering entitlement) and everything once the
/// user cut the connection. Same App Group keys as HermesTrust (the Live Activity's). The sender "Hermes · <task>" is
/// always drawn here; Hermes sets only the title and text. When the extension doesn't run in time, iOS shows the fallback.
enum HermesNotify {
    static let group = "group.dev.zurafa.mobile"
    static let connectedKey = "hermesConnected"
    static let mutedKey = "hermesMuted"
    /// When this extension let a push break through Focus (time-sensitive), the last 24 hours.
    static let urgentKey = "hermesUrgent"
    /// Time-sensitive at most this often a day; past it `active`: a manipulated Hermes can't break through Focus 10 times an hour.
    static let urgentPerDay = 3
    static let fallback = "Neue Nachricht von Hermes · in Zurafa öffnen"
    static var store: UserDefaults? { UserDefaults(suiteName: group) }

    struct Shown: Equatable {
        var title: String
        var subtitle = ""
        var body: String
        /// hermes, plus -r with a reply field and -s with "In 10 Min. erinnern" (Notifications registers all four, each with
        /// "Aufgabe stummschalten").
        var category = "hermes"
        /// passive, active or time-sensitive (UNNotificationInterruptionLevel).
        var level = "active"
        var sound = true
    }

    /// What a push shows; nil for a push that isn't Hermes' own. `urgent` the time-sensitive ones of the last 24 hours.
    static func shown(_ info: [AnyHashable: Any], muted: [String], connected: Bool, urgent: [Date], now: Date) -> Shown? {
        guard let h = info["hermes"] as? [String: Any], let id = h["id"] as? String, let task = h["task"] as? String, !id.isEmpty, !task.isEmpty else { return nil }
        guard connected else { return Shown(title: "Hermes", body: "Verbindung getrennt · in Zurafa neu verbinden", level: "passive", sound: false) }
        // Nothing of a muted task on the Lock Screen, not even its name.
        guard !muted.contains(task), !muted.contains("id:" + id) else { return Shown(title: "Hermes", body: "Stummgeschaltete Aufgabe", level: "passive", sound: false) }
        // From the block's kind (the relay sends at most `active`); the aps level only for a block without one.
        let asked = ["reminder": "time-sensitive", "result": "active", "info": "passive"][h["kind"] as? String ?? ""]
            ?? (info["aps"] as? [String: Any])?["interruption-level"] as? String ?? "active"
        let level = asked == "time-sensitive" && urgent.filter({ now.timeIntervalSince($0) < 86400 }).count >= urgentPerDay ? "active" : asked
        let category = "hermes" + (h["reply"] as? Bool == true ? "-r" : "") + (h["snooze"] as? Bool == true ? "-s" : "")
        return Shown(title: "Hermes · \(task)", subtitle: h["title"] as? String ?? "", body: h["body"] as? String ?? "", category: category, level: level)
    }

    /// No App Group: not connected (HermesTrust.connected).
    static func connected(in store: UserDefaults? = store) -> Bool { store.map { $0.object(forKey: connectedKey) as? Bool ?? true } ?? false }
    static func muted(in store: UserDefaults? = store) -> [String] { store?.stringArray(forKey: mutedKey) ?? [] }
    static func urgent(in store: UserDefaults? = store) -> [Date] { store?.array(forKey: urgentKey) as? [Date] ?? [] }

    /// Notes one time-sensitive push, keeping the last 24 hours.
    static func noteUrgent(now: Date, in store: UserDefaults? = store) {
        store?.set(urgent(in: store).filter { now.timeIntervalSince($0) < 86400 } + [now], forKey: urgentKey)
    }

    /// The task a delivered notification came from, for "Aufgabe stummschalten".
    static func task(_ info: [AnyHashable: Any]) -> String? { (info["hermes"] as? [String: Any])?["task"] as? String }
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

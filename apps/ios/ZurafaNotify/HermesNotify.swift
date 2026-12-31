import Foundation

// Compiled into the notification service extension, the app and the Mac's tests.

/// Hermes' own notifications (relay kind `hermes-notify`). The relay shows only a neutral fallback and puts Hermes' block in
/// the push's `hermes` field; this extension swaps it in only for an [id, task] the user allowed:
///
///     {"aps": {"alert": {"title": "Hermes", "body": "Neue Nachricht von Hermes · in Zurafa öffnen"}, "mutable-content": 1, "category": "hermes", …},
///      "hermes": {"id": "losgehen", "task": "Termine", "kind": "reminder", "title": "Jetzt losgehen", "body": "…", "reply": true, "snooze": true}}
///
/// The sender "Hermes · <task>" is always drawn here; Hermes sets only the title and text. When the extension doesn't run
/// in time, iOS shows the fallback, never the block.
enum HermesNotify {
    static let group = "group.dev.zurafa.mobile"
    /// [[id, task]] the user allowed, written by the app.
    static let addedKey = "hermesNotifyAdded"
    /// [[id, task, title]] the extension met without an approval, newest last: the app's "Allow?" asks.
    static let unaskedKey = "hermesNotifyUnasked"
    static let fallback = "Neue Nachricht von Hermes · in Zurafa öffnen"
    static var store: UserDefaults? { UserDefaults(suiteName: group) }

    struct Shown: Equatable {
        var title: String
        var subtitle = ""
        var body: String
        /// hermes, plus -r with a reply field and -s with "In 10 Min. erinnern" (Notifications registers all four).
        var category = "hermes"
    }

    /// What a push shows, and the ask it leaves when its pair isn't allowed; nil for a push that isn't Hermes' own.
    static func shown(_ info: [AnyHashable: Any], added: [[String]]) -> (shown: Shown, unasked: [String]?)? {
        guard let h = info["hermes"] as? [String: Any], let id = h["id"] as? String, let task = h["task"] as? String, !id.isEmpty, !task.isEmpty else { return nil }
        let title = h["title"] as? String ?? ""
        guard added.contains([id, task]) else {
            return (Shown(title: "Hermes · nicht freigegeben", body: "In Zurafa prüfen"), [id, task, String(title.prefix(60))])
        }
        let category = "hermes" + (h["reply"] as? Bool == true ? "-r" : "") + (h["snooze"] as? Bool == true ? "-s" : "")
        return (Shown(title: "Hermes · \(task)", subtitle: title, body: h["body"] as? String ?? "", category: category), nil)
    }

    static func added(in store: UserDefaults? = store) -> [[String]] { store?.array(forKey: addedKey) as? [[String]] ?? [] }
    static func unasked(in store: UserDefaults? = store) -> [[String]] { store?.array(forKey: unaskedKey) as? [[String]] ?? [] }

    /// Keeps one ask per id, the newest, at most 20.
    static func remember(_ ask: [String], in store: UserDefaults? = store) {
        guard let store, ask.count == 3 else { return }
        store.set(Array((unasked(in: store).filter { $0.first != ask[0] } + [ask]).suffix(20)), forKey: unaskedKey)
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

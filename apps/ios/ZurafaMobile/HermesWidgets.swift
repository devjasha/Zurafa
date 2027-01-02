import Foundation
#if SWIFT_PACKAGE
// The Mac's tests link this file; HermesTasks lives in the Mac app there.
@testable import Zurafa
#endif

/// A card on the Hermes start screen, as a task of Hermes' ends its answer:
///
///     ```zurafa-widget
///     {"v":1,"id":"mails","type":"list","title":"Mails today","items":[{"text":"…","state":"warn"}],"caption":"…","tint":"orange","ask":"…"}
///     ```
///
/// Data in a fixed shape, never code: four types, plain capped text, no HTML, links or images. Read only from the last block
/// of the last answer of a scheduled run (`source=cron`), and shown only once the user added its id (HermesWidgets.board).
struct HermesWidget: Codable, Equatable {
    enum Kind: String, Codable { case stat, list, note, progress }
    struct Item: Codable, Equatable {
        var text: String
        var state: String?
    }
    var id: String
    var kind: Kind
    var title: String
    var value: String?
    var progress: Double?
    var items: [Item] = []
    var text: String?
    var caption: String?
    var state: String?
    var tint: String?
    /// Text a tap puts into the composer, shown in full; never sent by itself.
    var ask: String?
    var staleAfter: TimeInterval = HermesWidgets.staleDefault
}

/// What one run's answer holds for the start screen.
enum HermesFound: Codable, Equatable {
    case none
    case unreadable
    case widget(HermesWidget)
}

/// One run read for widgets, kept so it is read once.
struct HermesSighting: Codable, Equatable {
    var session: String
    var title: String
    var started: Date?
    var found: HermesFound
    /// Its `zurafa-live` block; nil: not read for one yet (a run cached by an older version).
    var live: HermesLiveFound? = nil
}

/// A card the start screen shows.
enum HermesCard: Equatable, Identifiable {
    case widget(HermesWidget, HermesSighting, stale: Bool)
    case unreadable(HermesSighting)

    /// A widget's card is its id within its task: the same id from another task is another card.
    var id: String {
        switch self {
        case .widget(let w, let s, _): "w:" + HermesWidgets.name(s.title) + "/" + w.id
        case .unreadable(let s): "u:" + s.session
        }
    }
}

enum HermesWidgets {
    static let fence = "zurafa-widget"
    static let staleDefault: TimeInterval = 36 * 3600
    static let most = 8
    static let tints = ["red", "orange", "yellow", "green", "teal", "blue", "purple", "pink"]
    static let states = ["ok", "warn", "error"]

    /// The widget of one run: only from the last `zurafa-widget` block of the last assistant message, and only of a
    /// `source=cron` session. Chats, earlier messages and tool output never make a widget.
    static func found(messages: Any, source: String?) -> HermesFound {
        guard let text = lastAnswer(messages, source: source), let block = block(in: text) else { return .none }
        return parse(block)
    }

    /// The last non-empty assistant message of a `source=cron` session: the only text widgets and live activities come from.
    static func lastAnswer(_ messages: Any, source: String?) -> String? {
        guard source == "cron" else { return nil }
        let object = messages as? [String: Any]
        let list = messages as? [[String: Any]] ?? object?["data"] as? [[String: Any]] ?? object?["messages"] as? [[String: Any]] ?? []
        return list.last(where: { $0["role"] as? String == "assistant" && !HermesRules.text($0).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            .map(HermesRules.text)
    }

    /// The body of the last fenced `zurafa-widget` block in `text`.
    static func block(in text: String) -> String? { HermesTasks.stripWidget(text).widget }

    /// One block's JSON as a widget; an unknown type or version is no widget, broken JSON or a missing id unreadable.
    static func parse(_ json: String) -> HermesFound {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let id = (o["id"] as? String).map({ clean($0, 40) }), !id.isEmpty else { return .unreadable }
        if let v = o["v"], (v as? Int) != 1 { return .none }
        guard let kind = (o["type"] as? String).flatMap(HermesWidget.Kind.init) else { return .none }
        var w = HermesWidget(id: id, kind: kind, title: clean(o["title"] as? String ?? "", 40))
        w.caption = (o["caption"] as? String).map { clean($0, 80) }
        w.state = (o["state"] as? String).flatMap { states.contains($0) ? $0 : nil }
        w.tint = (o["tint"] as? String).flatMap { tints.contains($0) ? $0 : nil }
        w.ask = (o["ask"] as? String).map { clean($0, 200) }.flatMap { $0.isEmpty ? nil : $0 }
        w.staleAfter = duration(o["stale_after"]) ?? staleDefault
        switch kind {
        case .stat:
            guard let value = (o["value"] as? String) ?? (o["value"] as? NSNumber).map({ "\($0)" }) else { return .unreadable }
            w.value = clean(value, 24)
        case .progress:
            guard let n = o["value"] as? Double, n.isFinite else { return .unreadable }
            w.progress = min(max(n, 0), 1)
        case .list:
            guard let items = o["items"] as? [[String: Any]] else { return .unreadable }
            w.items = items.prefix(5).compactMap { i in
                (i["text"] as? String).map { HermesWidget.Item(text: clean($0, 80), state: (i["state"] as? String).flatMap { states.contains($0) ? $0 : nil }) }
            }
        case .note:
            guard let text = o["text"] as? String else { return .unreadable }
            w.text = clean(text, 280)
        }
        return .widget(w)
    }

    /// Plain text: tags, Markdown links and images, web addresses and bidi controls (which could turn text around) taken
    /// out; capped at `most` characters.
    static func clean(_ text: String, _ most: Int) -> String {
        var t = text
        for (pattern, with) in [(#"!?\[([^\]]*)\]\([^)]*\)"#, "$1"), (#"<[^>]*>"#, ""), (#"(?i)\b[a-z][a-z0-9+.-]*://\S*"#, "…"), (#"(?i)\bwww\.\S+"#, "…"), ("[\u{202A}-\u{202E}\u{2066}-\u{2069}]", ""), (#"\s+"#, " ")] {
            t = t.replacingOccurrences(of: pattern, with: with, options: .regularExpression)
        }
        t = t.trimmingCharacters(in: .whitespaces)
        return t.count > most ? String(t.prefix(most - 1)) + "…" : t
    }

    /// "36h", "90m", "2d", "45s" or seconds, at most 30 days.
    static func duration(_ v: Any?) -> TimeInterval? {
        if let n = v as? Double, n > 0 { return min(n, 30 * 86400) }
        guard let s = (v as? String)?.trimmingCharacters(in: .whitespaces).lowercased(), let unit = s.last,
              let n = Double(s.dropLast()), n > 0, let scale = ["s": 1.0, "m": 60, "h": 3600, "d": 86400][String(unit)] else { return nil }
        return min(n * scale, 30 * 86400)
    }

    /// The cards, at most eight: each widget from the newest run of its task (id and task name both: the same id from
    /// another task never fills or replaces it), unless muted, in the order they first came (a newer run never moves a
    /// card); then blocks that couldn't be read, the newest per task, unless a newer run of it gave a widget. Opt-out: the
    /// connection to Hermes is the approval (HermesTrust).
    static func board(_ sightings: [HermesSighting], muted: [String], now: Date = Date()) -> [HermesCard] {
        var cards: [HermesCard] = newest(sightings, muted: muted, widget).map { w, s in
            .widget(w, s, stale: s.started.map { now.timeIntervalSince($0) > w.staleAfter } ?? true)
        }
        var tasks: Set<String> = []
        for s in sorted(sightings) {
            let task = name(s.title)
            guard tasks.insert(task).inserted, s.found == .unreadable, !muted.contains(task) else { continue }
            cards.append(.unreadable(s))
        }
        return Array(cards.prefix(most))
    }

    static func widget(_ s: HermesSighting) -> (id: String, value: HermesWidget)? { if case .widget(let w) = s.found { (w.id, w) } else { nil } }

    static func sorted(_ sightings: [HermesSighting]) -> [HermesSighting] { sightings.sorted { ($0.started ?? .distantPast) > ($1.started ?? .distantPast) } }

    /// Widgets' and live activities' rule: for each [id, task] not muted, the newest run of that task whose block has that
    /// id, in the order the pairs first came.
    static func newest<T>(_ sightings: [HermesSighting], muted: [String], _ block: (HermesSighting) -> (id: String, value: T)?) -> [(T, HermesSighting)] {
        let newest = sorted(sightings)
        var seen: Set<[String]> = []
        let pairs = newest.reversed().compactMap { s in block(s).map { [$0.id, name(s.title)] } }.filter { seen.insert($0).inserted }
        return pairs.compactMap { p in
            guard !HermesTrust.isMuted(task: p[1], id: p[0], in: muted) else { return nil }
            for s in newest { if let b = block(s), b.id == p[0], name(s.title) == p[1] { return (b.value, s) } }
            return nil
        }
    }

    /// A run's title without its dates and times, which change from run to run: the task's part.
    static func name(_ title: String) -> String {
        title.replacingOccurrences(of: #"[0-9][0-9:.\-/T Z]*"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    }
}

/// Once after the update to opt-out: the old declines become mutes (the user's "no" holds), the approval lists go.
enum HermesOptOut {
    static let doneKey = "hermesOptOutMigrated"
    /// The old keys: approvals and asks in the App Group, declines and pushed copies in the app's own defaults.
    static let oldGroupKeys = ["hermesNotifyAdded", "hermesNotifyTasks", "hermesNotifyUnasked", "hermesLiveAdded"]
    static let oldKeys = ["hermesWidgetsAdded", "hermesWidgetsDeclined", "hermesLiveDeclined", "hermesNotifyDeclined", "hermesNotifyDeclinedTasks",
                          "hermesLivePushed", "hermesLiveNoticed", "hermesLiveNoticeTimes"]

    /// Declined tasks stay tasks; declined ids (widgets, Live Activities, notifications by id) become "id:<id>".
    static func mutes(existing: [String], tasks: [String], ids: [String]) -> [String] {
        var out = existing
        for m in tasks + ids.map({ "id:" + $0 }) where !m.isEmpty && m != "id:" && !out.contains(m) { out.append(m) }
        return out
    }
}

/// Which screen the iPhone shows, from two checks that run apart: its Mac (MacClient) and Hermes (`GET /health`).
enum HermesHomeMode: String, Codable {
    /// Zurafa as usual: sessions and Zurs; Hermes behind its button.
    case normal
    /// Only Hermes answers: its start screen.
    case hermes
    /// Neither answers, with Hermes set up here: the start screen from the cache, greyed out.
    case offline
}

/// The switch between them, steady: a change holds for 10 s before it shows, never while a chat, a sheet or typing is
/// open, and never back to the normal app by itself: a returning Mac only raises a banner.
struct HermesHomeSwitch: Equatable {
    static let settle: TimeInterval = 10
    private(set) var shown: HermesHomeMode
    /// The Mac answers again while the start screen shows: "Your Mac is back · Open Zurafa".
    private(set) var macBack = false
    private var candidate: HermesHomeMode?
    private var since: Date?

    /// Without a key on this iPhone Hermes isn't set up here: always the normal app, never "unreachable".
    static func target(mac: Bool, hermes: Bool, key: Bool) -> HermesHomeMode {
        !key || mac ? .normal : hermes ? .hermes : .offline
    }

    /// Opens where the app was last, without waiting for either check.
    init(last: HermesHomeMode, key: Bool) { shown = key ? last : .normal }

    /// What the next launch opens in: the normal app once the Mac came back.
    var saved: HermesHomeMode { macBack ? .normal : shown }

    mutating func update(mac: Bool, hermes: Bool, key: Bool, held: Bool, now: Date) {
        let target = Self.target(mac: mac, hermes: hermes, key: key)
        if !key { return self = Self(last: .normal, key: false) }
        macBack = target == .normal && shown != .normal
        guard target != shown, !macBack else { (candidate, since) = (nil, nil); return }
        if candidate != target { (candidate, since) = (target, now); return }
        guard let since, now.timeIntervalSince(since) >= Self.settle, shown != .normal || !held else { return }
        (shown, candidate, self.since) = (target, nil, nil)
    }

    /// The banner's "Open Zurafa".
    mutating func openZurafa() { (shown, macBack, candidate, since) = (.normal, false, nil, nil) }

    /// Whether the app shows the Hermes start screen: always when only Hermes is in reach, and with the Mac in reach when
    /// the sessions' Hermes button opened it. That needs the direct connection (a key here): without it the start screen
    /// reads no runs and would stay empty.
    static func showsHermes(_ mode: HermesHomeMode, side: HomeSide, key: Bool) -> Bool { mode != .normal || (key && side == .hermes) }
}

/// With the Mac in reach, which start screen shows: the sessions' Hermes button and a tap on a Hermes notification set
/// Hermes, the start screen's "‹ Mac" (or "Open Zurafa" when the Mac is back) sets the Mac again.
enum HomeSide: String {
    static let key = "homeSide"
    case mac, hermes
}

/// The start screen's "Letzte Chats" bar and "Senden an" chips (HermesHomeScreen). A message sent there goes in the
/// background and opens no chat; a mark says what came while the chat wasn't on screen, until it is opened.
enum HermesRecent {
    /// What a chat holds that the user hasn't seen: an answer, or a run that failed or was interrupted (its retry link is in the chat).
    enum Mark: String { case new, failed }
    enum Status: Equatable { case working, failed, new, none }
    /// How a run's end is told: a notification with the app away, a toast in front, nothing for the chat on screen.
    enum Notice: Equatable { case notification, toast, none }

    static let count = 5
    /// A picked chat stays the target this long, then "Neuer Chat" again.
    static let targetFor: TimeInterval = 600

    /// The bar: the newest chats with a session, without those taken off it here (nothing changes in Hermes).
    static func bar(_ chats: [HermesChatTab], hidden: Set<String>) -> [HermesChatTab] {
        Array(chats.filter { !$0.id.hasPrefix("new-") && !hidden.contains($0.id) }.prefix(count))
    }

    static func status(busy: Bool, mark: Mark?) -> Status {
        busy ? .working : mark == .failed ? .failed : mark == .new ? .new : .none
    }

    /// Where the next message goes; nil is a chat of its own (never the newest one). A pick lapses after `targetFor`,
    /// or once its chat left the list (closed: sending there would fail).
    static func target(_ picked: String?, at: Date?, now: Date, chats: [HermesChatTab]) -> String? {
        guard let picked, let at, now.timeIntervalSince(at) < targetFor, chats.contains(where: { $0.id == picked }) else { return nil }
        return picked
    }

    /// The chips after "Neuer Chat": the two newest of the bar, and the target when it is older.
    static func chips(_ bar: [HermesChatTab], target: String?) -> [HermesChatTab] {
        let two = Array(bar.prefix(2))
        guard let target, !two.contains(where: { $0.id == target }), let t = bar.first(where: { $0.id == target }) else { return two }
        return two + [t]
    }

    static func notice(active: Bool, onScreen: Bool) -> Notice { !active ? .notification : onScreen ? .none : .toast }
}

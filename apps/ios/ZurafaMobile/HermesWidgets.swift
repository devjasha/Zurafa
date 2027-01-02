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
    /// An id the user hasn't added yet: only "New widget … Add to start screen?".
    case approve(HermesWidget, HermesSighting)
    /// A live activity id the user hasn't allowed yet: "New Live Activity … Show on the Lock Screen?".
    case approveLive(HermesLive, HermesSighting)
    /// A notification Hermes sent from a task the user hasn't allowed (HermesNotify): "Neue Mitteilung … erlauben?".
    case approveNotify(task: String, title: String)
    case unreadable(HermesSighting)

    var id: String {
        switch self {
        case .widget(let w, _, _): "w:" + w.id
        case .approve(let w, _): "a:" + w.id
        case .approveLive(let l, _): "l:" + l.id
        case .approveNotify(let task, _): "n:" + task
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

    /// The cards, at most eight: each added widget from the newest run of the task it was added from (id and task name
    /// both: the same id from another task never fills it), in the order added (a newer run never moves it, an unknown id
    /// never takes its place); then an "Add?" card per new id; then blocks that couldn't be read, the newest per task,
    /// unless a newer run of it gave a widget. Declined ids, and added ids from another task, ask no more.
    /// `added` is [id, task name] as HermesHome stores them.
    /// Live activities ask after the widgets, from their own approvals (`liveAdded`, `liveDeclined`).
    static func board(_ sightings: [HermesSighting], added: [[String]], declined: Set<String>, liveAdded: [[String]] = [], liveDeclined: Set<String> = [],
                      now: Date = Date()) -> [HermesCard] {
        let newest = sorted(sightings)
        var cards: [HermesCard] = approved(newest, added: added, widget).map { w, s in
            .widget(w, s, stale: s.started.map { now.timeIntervalSince($0) > w.staleAfter } ?? true)
        }
        cards += asks(newest, added: added, declined: declined, liveAdded: liveAdded, liveDeclined: liveDeclined)
        var tasks: Set<String> = []
        for s in newest {
            let task = name(s.title)
            guard tasks.insert(task).inserted, s.found == .unreadable else { continue }
            cards.append(.unreadable(s))
        }
        return Array(cards.prefix(most))
    }

    /// The "Add?" and "Allow?" cards still open, widgets then live activities: on the start screen and, with a Mac, in ⓘ.
    static func asks(_ sightings: [HermesSighting], added: [[String]], declined: Set<String>, liveAdded: [[String]], liveDeclined: Set<String>) -> [HermesCard] {
        unasked(sightings, added: added, declined: declined, widget).map { .approve($0, $1) }
            + unasked(sightings, added: liveAdded, declined: liveDeclined, HermesLives.live).map { .approveLive($0, $1) }
    }

    static func widget(_ s: HermesSighting) -> (id: String, value: HermesWidget)? { if case .widget(let w) = s.found { (w.id, w) } else { nil } }

    static func sorted(_ sightings: [HermesSighting]) -> [HermesSighting] { sightings.sorted { ($0.started ?? .distantPast) > ($1.started ?? .distantPast) } }

    /// The approval rule of widgets and live activities: for each added [id, task], in the order added, the newest run of
    /// that task whose block has that id. The same id from another task never counts.
    static func approved<T>(_ sightings: [HermesSighting], added: [[String]], _ block: (HermesSighting) -> (id: String, value: T)?) -> [(T, HermesSighting)] {
        let newest = sorted(sightings)
        return added.compactMap { a in
            guard a.count == 2 else { return nil }
            for s in newest { if let b = block(s), b.id == a[0], name(s.title) == a[1] { return (b.value, s) } }
            return nil
        }
    }

    /// The newest block of each id neither added nor declined: what the "Add?" cards ask about, newest first.
    static func unasked<T>(_ sightings: [HermesSighting], added: [[String]], declined: Set<String>, _ block: (HermesSighting) -> (id: String, value: T)?) -> [(T, HermesSighting)] {
        var asked = Set(added.compactMap { $0.count == 2 ? $0[0] : nil }).union(declined)
        return sorted(sightings).compactMap { s in block(s).flatMap { asked.insert($0.id).inserted ? ($0.value, s) : nil } }
    }

    /// A run's title without its dates and times, which change from run to run: the task's part.
    static func name(_ title: String) -> String {
        title.replacingOccurrences(of: #"[0-9][0-9:.\-/T Z]*"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    }
}

/// Live Activities Hermes pushed for a pair not allowed (HermesHome.checkPushed): ended at once, kept for their "Allow?" card.
enum HermesPushed {
    static let most = 10
    static let noticesPerDay = 3

    /// Keeps the copy with the time it came; past `most`, the oldest goes.
    static func keep(_ pushed: [String: HermesSighting], _ l: HermesLive, task: String, now: Date) -> [String: HermesSighting] {
        var p = pushed
        p["push:" + l.id] = HermesSighting(session: "push:" + l.id, title: task, started: now, found: .none, live: .live(l))
        while p.count > most, let oldest = p.min(by: { ($0.value.started ?? .distantPast) < ($1.value.started ?? .distantPast) })?.key { p[oldest] = nil }
        return p
    }

    /// What "Erlauben" on this card starts at once: only a pushed copy's own card (the pair it came with), not declined, not over.
    static func catchUp(_ card: HermesSighting, pushed: [String: HermesSighting], declined: Set<String>, now: Date) -> HermesLive? {
        guard pushed[card.session] == card, case .live(let l)? = card.live, card.session == "push:" + l.id,
              !declined.contains(l.id), l.end > now else { return nil }
        return l
    }

    /// Whether ending this pair says so in a notification: never for a declined id, once per pair, at most 3 in 24 hours.
    static func notice(_ pair: [String], noticed: [[String]], sent: [Date], declined: Set<String>, now: Date) -> Bool {
        !declined.contains(pair[0]) && !noticed.contains(pair) && sent.filter { now.timeIntervalSince($0) < 86400 }.count < noticesPerDay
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

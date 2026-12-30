import Foundation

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
}

/// A card the start screen shows.
enum HermesCard: Equatable, Identifiable {
    case widget(HermesWidget, HermesSighting, stale: Bool)
    /// An id the user hasn't added yet: only "New widget … Add to start screen?".
    case approve(HermesWidget, HermesSighting)
    case unreadable(HermesSighting)

    var id: String {
        switch self {
        case .widget(let w, _, _): "w:" + w.id
        case .approve(let w, _): "a:" + w.id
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
    static let example = """
    ```zurafa-widget
    {"v":1,"id":"mails","type":"list","title":"Mails today","items":[{"text":"Invoice due 5 Jan","state":"warn"},{"text":"Meeting moved to Friday","state":"ok"}],"caption":"14 newsletters, nothing urgent","tint":"orange","ask":"Show me the invoice","stale_after":"36h"}
    ```
    """

    /// The widget of one run: only from the last `zurafa-widget` block of the last assistant message, and only of a
    /// `source=cron` session. Chats, earlier messages and tool output never make a widget.
    static func found(messages: Any, source: String?) -> HermesFound {
        guard source == "cron" else { return .none }
        let object = messages as? [String: Any]
        let list = messages as? [[String: Any]] ?? object?["data"] as? [[String: Any]] ?? object?["messages"] as? [[String: Any]] ?? []
        guard let last = list.last(where: { $0["role"] as? String == "assistant" && !HermesRules.text($0).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              let block = block(in: HermesRules.text(last)) else { return .none }
        return parse(block)
    }

    /// The body of the last fenced `zurafa-widget` block in `text`.
    static func block(in text: String) -> String? {
        var body: String?, open: [Substring]?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if open != nil {
                if t.hasPrefix("```") { body = open!.joined(separator: "\n"); open = nil } else { open!.append(line) }
            } else if t.hasPrefix("```"), t.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased() == fence {
                open = []
            }
        }
        return body
    }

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

    /// Plain text: tags, Markdown links and images, and web addresses taken out; capped at `most` characters.
    static func clean(_ text: String, _ most: Int) -> String {
        var t = text
        for (pattern, with) in [(#"!?\[([^\]]*)\]\([^)]*\)"#, "$1"), (#"<[^>]*>"#, ""), (#"(?i)\b[a-z][a-z0-9+.-]*://\S*"#, "…"), (#"(?i)\bwww\.\S+"#, "…"), (#"\s+"#, " ")] {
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

    /// The cards, at most eight: each added id from its newest run, in the order added (a newer run never moves it, an
    /// unknown id never takes its place); then an "Add?" card per new id; then blocks that couldn't be read, the newest per
    /// task, unless a newer run of it gave a widget. Declined ids ask no more.
    static func board(_ sightings: [HermesSighting], added: [String], declined: Set<String>, now: Date = Date()) -> [HermesCard] {
        let newest = sightings.sorted { ($0.started ?? .distantPast) > ($1.started ?? .distantPast) }
        func widget(_ s: HermesSighting) -> HermesWidget? { if case .widget(let w) = s.found { w } else { nil } }
        var cards: [HermesCard] = added.compactMap { id in
            newest.first { widget($0)?.id == id }.map { s in
                .widget(widget(s)!, s, stale: s.started.map { now.timeIntervalSince($0) > widget(s)!.staleAfter } ?? true)
            }
        }
        var asked = Set(added).union(declined)
        for s in newest {
            guard let w = widget(s), !asked.contains(w.id) else { continue }
            asked.insert(w.id)
            cards.append(.approve(w, s))
        }
        var tasks: Set<String> = []
        for s in newest {
            let task = name(s.title)
            guard tasks.insert(task).inserted, s.found == .unreadable else { continue }
            cards.append(.unreadable(s))
        }
        return Array(cards.prefix(most))
    }

    /// A run's title without its dates and times, which change from run to run: the task's part.
    static func name(_ title: String) -> String {
        title.replacingOccurrences(of: #"[0-9][0-9:.\-/T Z]*"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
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
}

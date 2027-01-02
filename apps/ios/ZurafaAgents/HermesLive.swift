import Foundation
#if os(iOS)
import ActivityKit
import AppIntents
#endif
#if SWIFT_PACKAGE
// The Mac's tests link this file; HermesTasks lives in the Mac app there.
@testable import Zurafa
#endif

// Compiled into the app, the widget extension and the Mac's tests.

/// A Live Activity a scheduled task of Hermes asks for, as it ends its answer:
///
///     ```zurafa-live
///     {"id":"dentist","type":"reminder","start_at":"2026-12-31T08:00+01:00","end_at":"2026-12-31T10:30+01:00","title":"Dentist","at":"2026-12-31T10:00+01:00"}
///     ```
///
/// Data in a fixed shape, never code: the types of HermesLiveBody, plain capped text, ISO times. The rules are the widgets':
/// only the last block of the last answer of a `source=cron` run, shown only for an [id, task] the user allowed. The app
/// starts it while it is open (no push), from `start_at` until `end_at`; the countdown runs on the iPhone.
struct HermesLive: Codable, Hashable {
    var id: String
    var start: Date
    var end: Date
    var body: HermesLiveBody

    /// What the "Add?" card names it by.
    var title: String {
        switch body {
        case .reminder(let r): r.title
        case .timetable(let t): "\(t.line) → \(t.to)"
        case .card(let c): c.title
        }
    }

    /// "+10 min" on a reminder: its times later by `seconds`, and its end no sooner than the new time.
    mutating func later(_ seconds: TimeInterval) {
        guard case .reminder(var r) = body else { return }
        r.at = r.at?.addingTimeInterval(seconds)
        r.leave = r.leave?.addingTimeInterval(seconds)
        end = max(end, (r.at ?? end).addingTimeInterval(seconds))
        body = .reminder(r)
    }
}

/// The types Hermes may use. A new type is a struct of its fields with `init?(HermesLiveFields)`, a case here, a line in
/// `types` and its views (HermesLiveViews.swift; the compiler asks for them).
enum HermesLiveBody: Codable, Hashable {
    case reminder(HermesReminder)
    case timetable(HermesTimetable)
    case card(HermesLiveCard)
}

/// A reminder with a countdown ("Dentist in 24:12"), or a day list of up to five points.
struct HermesReminder: Codable, Hashable {
    struct Item: Codable, Hashable {
        var text: String
        var at: Date?
    }
    var title: String
    var at: Date?
    var leave: Date?
    var place: String?
    var note: String?
    var items: [Item] = []
}

/// A departure: a countdown to it, the platform and up to four stops.
struct HermesTimetable: Codable, Hashable {
    var line: String
    var to: String
    /// The planned departure, an ISO time; `delay` minutes later is when it leaves.
    var dep: Date
    var delay: Int = 0
    var platform: String?
    var stops: [String] = []
    var change: String?

    var leaves: Date { dep.addingTimeInterval(TimeInterval(delay * 60)) }
}

/// Hermes' own design from fixed parts: a symbol from a list, one of 8 colours, a title, 1-3 lines, one value and a badge.
/// The header "Hermes · <task>" is the app's; nothing here can look like the system or a bank.
struct HermesLiveCard: Codable, Hashable {
    enum Value: Codable, Hashable {
        case countdown(Date)
        case progress(Double, label: String?)
        case steps(Int, of: Int)
        case number(String)
    }
    var title: String
    var symbol: String?
    var tint: String?
    var lines: [String]
    var value: Value
    var badge: String?
    /// The compact Island: "symbol" or "badge" in front, "value" or "badge" behind.
    var lead = "symbol"
    var trail = "value"

    /// The widgets' 8 colours (HermesWidgets.tints), by name.
    static let colors = ["red", "orange", "yellow", "green", "teal", "blue", "purple", "pink"]

    /// Generic symbols only: no apple.logo, lock, creditcard, phone, faceid or others that look like the system or a bank.
    static let symbols: Set<String> = [
        "sparkles", "star.fill", "heart.fill", "bell.fill", "calendar", "clock.fill", "alarm.fill", "timer", "hourglass", "stopwatch.fill",
        "cart.fill", "bag.fill", "shippingbox.fill", "shippingbox", "gift.fill", "tag.fill", "airplane", "car.fill", "bus.fill", "tram.fill",
        "bicycle", "figure.walk", "figure.run", "map.fill", "mappin", "house.fill", "building.2.fill", "sun.max.fill", "cloud.fill", "cloud.rain.fill",
        "cloud.bolt.fill", "snowflake", "wind", "thermometer.medium", "umbrella.fill", "drop.fill", "flame.fill", "leaf.fill", "fork.knife", "cup.and.saucer.fill",
        "wineglass.fill", "birthday.cake.fill", "pills.fill", "cross.case.fill", "bed.double.fill", "dumbbell.fill", "sportscourt.fill", "soccerball", "book.fill", "graduationcap.fill",
        "pencil", "briefcase.fill", "doc.text.fill", "chart.bar.fill", "checkmark.circle.fill", "exclamationmark.triangle.fill", "target", "flag.fill", "music.note", "pawprint.fill",
        "washer.fill", "parkingsign", "trash.fill", "server.rack",
    ]
}

/// What shows from Hermes, opt-out: everything the connected Hermes sends (the one-time Hermes-Verbindung, or the direct
/// connection, is the approval), except muted tasks, and nothing once the user chose "Push-Verbindung trennen". Both live in the
/// App Group, written by the app, read by the widget extension, the notification service extension (HermesNotify, same
/// keys) and the app.
enum HermesTrust {
    static let group = "group.dev.zurafa.mobile"
    /// false after "Push-Verbindung trennen", true again after copying the connection. Absent counts as connected: a handle
    /// only exists after a copy, and the direct connection is the user's own key.
    static let connectedKey = "hermesConnected"
    /// Muted: task names, or "id:<id>" (migrated declines of a widget, Live Activity or notification id).
    static let mutedKey = "hermesMuted"
    static var store: UserDefaults? { UserDefaults(suiteName: group) }

    /// No App Group: not connected, the view shows nothing from the block.
    static func connected(in store: UserDefaults? = store) -> Bool { store.map { $0.object(forKey: connectedKey) as? Bool ?? true } ?? false }
    static func muted(in store: UserDefaults? = store) -> [String] { store?.stringArray(forKey: mutedKey) ?? [] }
    static func isMuted(task: String, id: String, in muted: [String]) -> Bool { muted.contains(task) || muted.contains("id:" + id) }

    /// Whether a Live Activity of this id and task shows its block.
    static func shows(_ id: String, task: String, in store: UserDefaults? = store) -> Bool {
        connected(in: store) && !isMuted(task: task, id: id, in: muted(in: store))
    }
}

#if !WIDGET
/// What one run's answer holds for the Lock Screen.
enum HermesLiveFound: Codable, Equatable {
    case none
    case unreadable
    case live(HermesLive)
}

/// One block's fields, cleaned as the widgets' are.
struct HermesLiveFields {
    let o: [String: Any]
    /// Plain text, capped; nil when missing or empty.
    func text(_ key: String, _ most: Int) -> String? {
        ((o[key] as? String) ?? (o[key] as? NSNumber).map { "\($0)" }).map { HermesWidgets.clean($0, most) }.flatMap { $0.isEmpty ? nil : $0 }
    }
    func date(_ key: String) -> Date? { HermesTasks.date(o[key]) }
    func texts(_ key: String, _ most: Int, count: Int) -> [String] {
        ((o[key] as? [Any]) ?? []).compactMap { HermesLiveFields(o: ["t": $0]).text("t", most) }.prefix(count).map { $0 }
    }
    func objects(_ key: String, count: Int) -> [HermesLiveFields] { ((o[key] as? [[String: Any]]) ?? []).prefix(count).map(HermesLiveFields.init) }
}

extension HermesLiveBody {
    static let types: [String: (HermesLiveFields) -> HermesLiveBody?] = [
        "reminder": { HermesReminder($0).map(HermesLiveBody.reminder) },
        "timetable": { HermesTimetable($0).map(HermesLiveBody.timetable) },
        "card": { HermesLiveCard($0).map(HermesLiveBody.card) },
    ]
}

extension HermesReminder {
    /// title, at, leave_at?, place?, note?; or items (at most 5 of {text, at?}) instead of at.
    init?(_ f: HermesLiveFields) {
        guard let title = f.text("title", 40) else { return nil }
        self.init(title: title, at: f.date("at"), leave: f.date("leave_at"), place: f.text("place", 40), note: f.text("note", 80),
                  items: f.objects("items", count: 5).compactMap { i in i.text("text", 40).map { Item(text: $0, at: i.date("at")) } })
        guard at != nil || !items.isEmpty else { return nil }
    }
}

extension HermesTimetable {
    /// line, to, dep (ISO time), delay_min?, platform?, stops? (at most 4), change_at?.
    init?(_ f: HermesLiveFields) {
        guard let line = f.text("line", 6), let to = f.text("to", 30), let dep = f.date("dep") else { return nil }
        let delay = (f.o["delay_min"] as? NSNumber)?.intValue ?? 0
        self.init(line: line, to: to, dep: dep, delay: min(max(delay, 0), 999), platform: f.text("platform", 4),
                  stops: f.texts("stops", 20, count: 4), change: f.text("change_at", 20))
    }
}

extension HermesLiveCard {
    /// title, lines (1-3), exactly one value of countdown_to, progress (+ label), steps [n, m] or number; symbol, tint,
    /// badge and island are dropped when not allowed, never guessed. A field `task` in the block is ignored.
    init?(_ f: HermesLiveFields) {
        let lines = f.texts("lines", 60, count: 3)
        guard let title = f.text("title", 40), !lines.isEmpty, let v = f.o["value"] as? [String: Any] else { return nil }
        let kinds = ["countdown_to", "progress", "steps", "number"].filter { v[$0] != nil }
        guard kinds.count == 1 else { return nil }
        let value: Value
        switch kinds[0] {
        case "countdown_to":
            guard let d = HermesTasks.date(v["countdown_to"]) else { return nil }
            value = .countdown(d)
        case "progress":
            guard let n = (v["progress"] as? NSNumber)?.doubleValue, n.isFinite else { return nil }
            value = .progress(min(max(n, 0), 1), label: HermesLiveFields(o: v).text("label", 16))
        case "steps":
            guard let s = v["steps"] as? [Int], s.count == 2, s[1] >= 1, s[1] <= 99, (0...s[1]).contains(s[0]) else { return nil }
            value = .steps(s[0], of: s[1])
        default:
            guard let n = HermesLiveFields(o: v).text("number", 8) else { return nil }
            value = .number(n)
        }
        let island = HermesLiveFields(o: f.o["island"] as? [String: Any] ?? [:])
        let plain = CharacterSet.letters.union(.decimalDigits).union(.punctuationCharacters).union(.whitespaces)
        self.init(title: title, symbol: (f.o["symbol"] as? String).flatMap { Self.symbols.contains($0) ? $0 : nil },
                  tint: (f.o["tint"] as? String).flatMap { Self.colors.contains($0) ? $0 : nil }, lines: lines, value: value,
                  badge: f.text("badge", 6).flatMap { $0.unicodeScalars.allSatisfy(plain.contains) ? $0 : nil },
                  lead: island.text("lead", 8) == "badge" ? "badge" : "symbol", trail: island.text("trail", 8) == "badge" ? "badge" : "value")
    }
}

enum HermesLives {
    static let fence = "zurafa-live"
    static let help = "Bitte Hermes um eine geplante Aufgabe, die mit einem `zurafa-live`-Block endet. Solange Zurafa zwischen start_at und end_at offen ist, erscheint sie auf dem Sperrbildschirm. Mit der Hermes-Verbindung startet Hermes sie selbst zur richtigen Zeit (`zurafa-live-send live`, mit \"task\"):"
    static let example = """
    ```zurafa-live
    {"id":"dentist","type":"reminder","start_at":"2026-12-31T08:00:00+01:00","end_at":"2026-12-31T10:30:00+01:00","title":"Dentist","at":"2026-12-31T10:00:00+01:00","leave_at":"2026-12-31T09:45:00+01:00","place":"Dr. Lenz","note":"Bring the insurance card"}
    ```
    """

    /// The block of one run: only the last `zurafa-live` block of the last answer of a `source=cron` session.
    static func found(messages: Any, source: String?, started: Date? = nil) -> HermesLiveFound {
        guard let text = HermesWidgets.lastAnswer(messages, source: source), let block = HermesTasks.stripWidget(text, fence: fence).widget else { return .none }
        return parse(block, started: started)
    }

    /// The most a block may hold: well under ActivityKit's 4 KB.
    static let most = 2048
    /// How long one may show without an end_at: as long as iOS keeps a Live Activity.
    static let longest: TimeInterval = 8 * 3600

    /// One block's JSON; an unknown type or version is none; broken JSON, over 2 KB, a missing id, field or time unreadable.
    /// Without start_at it starts with the run (`started`), without end_at it ends 8 hours after its start.
    static func parse(_ json: String, started: Date? = nil) -> HermesLiveFound {
        guard json.utf8.count <= most, let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { return .unreadable }
        let f = HermesLiveFields(o: o)
        guard let id = f.text("id", 40) else { return .unreadable }
        if let v = o["v"], (v as? Int) != 1 { return .none }
        guard let make = (o["type"] as? String).flatMap({ HermesLiveBody.types[$0] }) else { return .none }
        guard let start = f.date("start_at") ?? started, let body = make(f) else { return .unreadable }
        let end = f.date("end_at") ?? start.addingTimeInterval(longest)
        guard end > start else { return .unreadable }
        return .live(HermesLive(id: id, start: start, end: end, body: body))
    }

    /// What to show now: for each [id, task] not muted, the newest run of that task holding that id (the widgets' rule),
    /// while start ≤ now < end.
    static func due(_ sightings: [HermesSighting], muted: [String], now: Date = Date()) -> [(live: HermesLive, task: String, session: String)] {
        HermesWidgets.newest(sightings, muted: muted, live).compactMap { l, s in
            l.start <= now && now < l.end ? (l, HermesWidgets.name(s.title), s.session) : nil
        }
    }

    static func live(_ s: HermesSighting) -> (id: String, value: HermesLive)? {
        if case .live(let l)? = s.live { (l.id, l) } else { nil }
    }
}
#endif

#if os(iOS)
/// The Hermes Live Activity. Started by the app from a cron run, or by Hermes through the relay (kind hermes-live,
/// push-to-start: `attributes` from the block's id and task). The view checks HermesTrust either way (muted, or the
/// connection cut: nothing from the block), and the app ends such ones (HermesHome.checkPushed).
struct HermesLiveAttributes: ActivityAttributes {
    typealias ContentState = HermesLive
    var id: String
    /// The task's name: the header "Hermes · <task>" is drawn by the app, never taken from the block.
    var task: String
}

/// "Done" on a reminder: ends it on this iPhone; nothing goes to Hermes.
struct HermesLiveDoneIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Erledigt"
    @Parameter(title: "Activity") var activity: String
    init() {}
    init(activity: String) { self.activity = activity }
    func perform() async throws -> some IntentResult {
        #if !WIDGET
        for a in Activity<HermesLiveAttributes>.activities where a.id == activity { await a.end(nil, dismissalPolicy: .immediate) }
        #endif
        return .result()
    }
}

/// "+10 min" on a reminder: on this iPhone only.
struct HermesLiveLaterIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "In 10 Minuten erinnern"
    @Parameter(title: "Activity") var activity: String
    init() {}
    init(activity: String) { self.activity = activity }
    func perform() async throws -> some IntentResult {
        #if !WIDGET
        for a in Activity<HermesLiveAttributes>.activities where a.id == activity {
            var s = a.content.state
            s.later(600)
            await a.update(ActivityContent(state: s, staleDate: s.end))
        }
        #endif
        return .result()
    }
}
#endif

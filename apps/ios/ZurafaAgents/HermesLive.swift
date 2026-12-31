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

/// The user's approvals as the widget extension reads them: [id, task] pairs in the App Group, written by the app.
enum HermesLiveApproval {
    static let group = "group.dev.zurafa.mobile"
    static let key = "hermesLiveAdded"
    static var store: UserDefaults? { UserDefaults(suiteName: group) }

    /// Unreadable approvals count as none: the view then shows nothing from the block.
    static func allowed(_ id: String, task: String, in store: UserDefaults? = store) -> Bool {
        (store?.array(forKey: key) as? [[String]] ?? []).contains([id, task])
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

enum HermesLives {
    static let fence = "zurafa-live"
    static let help = "Ask Hermes to create a scheduled task that ends with a `zurafa-live` block. While Zurafa is open between start_at and end_at, it shows on the Lock Screen:"
    static let example = """
    ```zurafa-live
    {"id":"dentist","type":"reminder","start_at":"2026-12-31T08:00:00+01:00","end_at":"2026-12-31T10:30:00+01:00","title":"Dentist","at":"2026-12-31T10:00:00+01:00","leave_at":"2026-12-31T09:45:00+01:00","place":"Dr. Lenz","note":"Bring the insurance card"}
    ```
    """

    /// The block of one run: only the last `zurafa-live` block of the last answer of a `source=cron` session.
    static func found(messages: Any, source: String?) -> HermesLiveFound {
        guard let text = HermesWidgets.lastAnswer(messages, source: source), let block = HermesTasks.stripWidget(text, fence: fence).widget else { return .none }
        return parse(block)
    }

    /// One block's JSON; an unknown type or version is none; broken JSON, a missing id, field or time unreadable.
    static func parse(_ json: String) -> HermesLiveFound {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { return .unreadable }
        let f = HermesLiveFields(o: o)
        guard let id = f.text("id", 40) else { return .unreadable }
        if let v = o["v"], (v as? Int) != 1 { return .none }
        guard let make = (o["type"] as? String).flatMap({ HermesLiveBody.types[$0] }) else { return .none }
        guard let start = f.date("start_at"), let end = f.date("end_at"), end > start, let body = make(f) else { return .unreadable }
        return .live(HermesLive(id: id, start: start, end: end, body: body))
    }

    /// What to show now: for each allowed [id, task], the newest run of that task holding that id (the widgets' rule),
    /// while start ≤ now < end.
    static func due(_ sightings: [HermesSighting], allowed: [[String]], now: Date = Date()) -> [(live: HermesLive, task: String, session: String)] {
        HermesWidgets.approved(sightings, added: allowed, live).compactMap { l, s in
            l.start <= now && now < l.end ? (l, HermesWidgets.name(s.title), s.session) : nil
        }
    }

    static func live(_ s: HermesSighting) -> (id: String, value: HermesLive)? {
        if case .live(let l)? = s.live { (l.id, l) } else { nil }
    }
}
#endif

#if os(iOS)
/// The Hermes Live Activity. Started only by the app, for a pair the user allowed; the view checks it again in the App Group.
struct HermesLiveAttributes: ActivityAttributes {
    typealias ContentState = HermesLive
    var id: String
    /// The task's name as approved: the header "Hermes · <task>" is drawn by the app, never taken from the block.
    var task: String
}

/// "Done" on a reminder: ends it on this iPhone; nothing goes to Hermes.
struct HermesLiveDoneIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Done"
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
    static var title: LocalizedStringResource = "Remind Me in 10 Minutes"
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

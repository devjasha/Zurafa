import ActivityKit
import AgentChat
import AppIntents
import SwiftUI
import WidgetKit

/// "Hermes": a reminder or a timetable from a scheduled task of Hermes, started by the app (HermesHome.syncLive). The header
/// "Hermes · <task>" comes from the approved pair; a pair the App Group doesn't hold shows only "Hermes · nicht freigegeben".
struct HermesLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: HermesLiveAttributes.self) { context in
            HermesLiveLock(live: context.state, task: context.attributes.task, allowed: Self.allowed(context), over: context.isStale)
                .activityBackgroundTint(Color.black.opacity(0.8))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let ok = Self.allowed(context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    if ok { HermesLiveExpanded(live: context.state, task: context.attributes.task, activity: context.activityID) } else { HermesNotApproved() }
                }
            } compactLeading: {
                if ok { HermesLiveLead(live: context.state) } else { HermesDot(tint: HermesLook.muted) }
            } compactTrailing: {
                if ok { HermesLiveTrail(live: context.state) } else { Text(verbatim: "—").foregroundStyle(HermesLook.muted) }
            } minimal: {
                if ok { HermesLiveLead(live: context.state) } else { HermesDot(tint: HermesLook.muted) }
            }
            .keylineTint(HermesLook.purple)
        }
    }

    static func allowed(_ context: ActivityViewContext<HermesLiveAttributes>) -> Bool {
        HermesLiveApproval.allowed(context.attributes.id, task: context.attributes.task)
    }
}

enum HermesLook {
    static let purple = Color(red: 0.79, green: 0.64, blue: 1)
    static let late = Color(red: 1, green: 0.48, blue: 0.42)
    static let warn = Color(red: 1, green: 0.78, blue: 0.36)
    static let muted = Color(red: 0.6, green: 0.6, blue: 0.66)

    /// A card's colour: one of the widgets' 8, else Hermes' purple.
    static func tint(_ name: String?) -> Color {
        guard let name, HermesLiveCard.colors.contains(name) else { return purple }
        let v = PixelAvatar.rgb(name)
        return Color(red: Double(v >> 16 & 0xFF) / 255, green: Double(v >> 8 & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

}

/// A countdown that runs on the iPhone, read as one ("in 13 Minuten"), never as a clock time. iOS 18 counts in minutes,
/// in German; iOS 17 shows "in 12:59" with Text(timerInterval:).
struct HermesCountdown: View {
    let to: Date
    let from: Date
    var compact = false
    var body: some View {
        if #available(iOS 18, *) {
            // "in 13 Minuten", "in 1 Stunde und 19 Minuten"; the compact Island "13 Minuten". The system has no shorter German form.
            Group {
                if compact { Text(.currentDate, format: .offset(to: to, allowedFields: [.hour, .minute], maxFieldCount: 1, sign: .never)) }
                else { Text(.currentDate, format: .reference(to: to, allowedFields: [.hour, .minute], maxFieldCount: 2)) }
            }
            .environment(\.locale, Locale(identifier: "de_DE")).lineLimit(1).minimumScaleFactor(compact ? 0.6 : 0.5)
        } else {
            // Text(timerInterval:) takes the room of its longest value: hours only when it starts an hour or more before.
            let hours = to.timeIntervalSince(from) >= 3600
            (Text(verbatim: "in ") + Text(timerInterval: min(from, to)...to, countsDown: true)).monospacedDigit().lineLimit(1)
                .frame(width: compact ? (hours ? 84 : 66) : (hours ? 200 : 150), alignment: compact ? .trailing : .leading)
        }
    }
}

/// Hermes' purple dot with its H.
struct HermesDot: View {
    var tint = HermesLook.purple
    var mark = "H"
    var body: some View {
        Text(verbatim: mark).font(.system(size: 11, weight: .heavy)).foregroundStyle(.black)
            .frame(width: 20, height: 20).background(tint, in: Circle())
    }
}

/// A line or platform as a white sign.
struct HermesSign: View {
    let text: String
    var body: some View {
        Text(verbatim: text).font(.system(size: 13, weight: .heavy)).foregroundStyle(.black)
            .padding(.horizontal, 6).background(.white, in: RoundedRectangle(cornerRadius: 5)).lineLimit(1)
    }
}

struct HermesNotApproved: View {
    var body: some View {
        HStack(spacing: 8) {
            HermesDot(tint: HermesLook.muted)
            Text(verbatim: "Hermes · nicht freigegeben").font(.subheadline.weight(.semibold))
            Spacer(minLength: 0)
        }
    }
}

// MARK: Lock Screen

struct HermesLiveLock: View {
    let live: HermesLive
    let task: String
    let allowed: Bool
    let over: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !allowed {
                HermesNotApproved()
                Text(verbatim: "Öffne Zurafa, um diese Quelle zu prüfen.").font(.caption).foregroundStyle(HermesLook.muted)
            } else {
                HStack(spacing: 8) {
                    lead
                    Text(verbatim: over ? overTitle : title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if case .card(let c) = live.body, let b = c.badge { HermesBadge(text: b, tint: HermesLook.tint(c.tint)) }
                    Spacer(minLength: 4)
                    Text(verbatim: "Hermes · \(task)").font(.caption).foregroundStyle(HermesLook.muted).lineLimit(1)
                }
                if over {
                    Text(verbatim: "Beendet um \(live.end.formatted(date: .omitted, time: .shortened)) · verschwindet gleich").font(.caption).foregroundStyle(HermesLook.muted)
                } else {
                    switch live.body {
                    case .reminder(let r): reminder(r)
                    case .timetable(let t): timetable(t)
                    case .card(let c): HermesCardBody(card: c, start: live.start, big: 34)
                    }
                }
            }
        }
        .padding(16)
        .foregroundStyle(.white)
        .opacity(over ? 0.75 : 1)
    }

    private var title: String {
        switch live.body {
        case .reminder(let r): r.title
        case .timetable(let t): "→ \(t.to)"
        case .card(let c): c.title
        }
    }
    private var overTitle: String {
        switch live.body {
        case .reminder(let r): r.title
        case .timetable(let t): t.to
        case .card(let c): c.title
        }
    }

    @ViewBuilder private var lead: some View {
        switch live.body {
        case .timetable(let t): HermesSign(text: t.line)
        case .card(let c): HermesCardSymbol(card: c)
        case .reminder: HermesDot()
        }
    }

    @ViewBuilder private func reminder(_ r: HermesReminder) -> some View {
        if let at = r.at, r.items.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                HermesCountdown(to: at, from: live.start).font(.system(size: 30, weight: .bold))
                Text(verbatim: "bis \(at.formatted(date: .omitted, time: .shortened))" + (r.place.map { " · \($0)" } ?? ""))
                    .font(.caption).foregroundStyle(HermesLook.muted).lineLimit(1)
            }
            ProgressView(timerInterval: min(live.start, at)...at, countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }.progressViewStyle(.linear)
                .tint(HermesLook.purple)
            if let leave = r.leave {
                Text(verbatim: "Losgehen um \(leave.formatted(date: .omitted, time: .shortened))" + (r.note.map { " · \($0)" } ?? ""))
                    .font(.caption).foregroundStyle(HermesLook.muted).lineLimit(1)
            } else if let note = r.note {
                Text(verbatim: note).font(.caption).foregroundStyle(HermesLook.muted).lineLimit(1)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(r.items.enumerated()), id: \.offset) { _, item in
                    HStack(spacing: 6) {
                        Image(systemName: "square").font(.caption)
                        Text(verbatim: item.text).font(.subheadline).lineLimit(1)
                        if let at = item.at { Text(verbatim: at.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(HermesLook.muted) }
                    }
                }
            }
            .padding(.top, 2)
        }
    }

    @ViewBuilder private func timetable(_ t: HermesTimetable) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            HermesCountdown(to: t.leaves, from: live.start).font(.system(size: 30, weight: .bold))
            Text(verbatim: "ab \(t.dep.formatted(date: .omitted, time: .shortened))").font(.subheadline)
            if t.delay > 0 { Text(verbatim: "+\(t.delay)").font(.subheadline.bold()).foregroundStyle(HermesLook.late) }
            if let p = t.platform {
                Text(verbatim: "· Gleis").font(.subheadline)
                HermesSign(text: p)
            }
        }
        .lineLimit(1)
        if t.stops.count >= 2 { HermesTrack(live: live, t: t) }
    }
}

/// The stops on a line: done as time goes from departure to the end, the change marked.
struct HermesTrack: View {
    let live: HermesLive
    let t: HermesTimetable
    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                ProgressView(timerInterval: min(t.leaves, live.end)...live.end, countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }.progressViewStyle(.linear)
                    .tint(HermesLook.purple).padding(.horizontal, 6)
                HStack(spacing: 0) {
                    ForEach(Array(t.stops.enumerated()), id: \.offset) { i, _ in
                        if i > 0 { Spacer(minLength: 0) }
                        Circle().strokeBorder(i == 0 ? HermesLook.purple : HermesLook.muted, lineWidth: 3)
                            .background(Circle().fill(Color.black)).frame(width: 13, height: 13)
                    }
                }
            }
            HStack(spacing: 0) {
                ForEach(Array(t.stops.enumerated()), id: \.offset) { i, stop in
                    if i > 0 { Spacer(minLength: 4) }
                    Text(verbatim: stop == t.change ? "\(stop) · Umstieg" : stop)
                }
            }
            .font(.caption2).foregroundStyle(HermesLook.muted).lineLimit(1)
        }
        .padding(.top, 4)
    }
}

// MARK: Dynamic Island

struct HermesLiveLead: View {
    let live: HermesLive
    var body: some View {
        switch live.body {
        case .timetable(let t): HermesSign(text: t.line)
        case .card(let c): if c.lead == "badge", let b = c.badge { HermesBadge(text: b, tint: HermesLook.tint(c.tint)) } else { HermesCardSymbol(card: c) }
        case .reminder: HermesDot()
        }
    }
}

struct HermesLiveTrail: View {
    let live: HermesLive
    var body: some View {
        switch live.body {
        case .reminder(let r):
            if let at = r.at, r.items.isEmpty {
                HermesCountdown(to: at, from: live.start, compact: true).foregroundStyle(HermesLook.purple)
            } else {
                Text(verbatim: "\(r.items.count) heute").foregroundStyle(Color(white: 0.87))
            }
        case .timetable(let t):
            HermesCountdown(to: t.leaves, from: live.start, compact: true)
                .foregroundStyle(t.delay > 0 ? HermesLook.late : .white)
        case .card(let c):
            if c.trail == "badge", let b = c.badge { HermesBadge(text: b, tint: HermesLook.tint(c.tint)) }
            else { HermesCardValue(card: c, start: live.start, compact: true).foregroundStyle(HermesLook.tint(c.tint)) }
        }
    }
}

struct HermesLiveExpanded: View {
    let live: HermesLive
    let task: String
    let activity: String
    private func time(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch live.body {
            case .reminder(let r): reminder(r)
            case .timetable(let t): timetable(t)
            case .card(let c):
                HStack(spacing: 8) {
                    HermesCardSymbol(card: c)
                    Text(verbatim: c.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if let b = c.badge { HermesBadge(text: b, tint: HermesLook.tint(c.tint)) }
                    Spacer(minLength: 0)
                }
                HermesCardBody(card: c, start: live.start, big: 28)
            }
            Text(verbatim: "Hermes · \(task)").font(.caption2).foregroundStyle(HermesLook.muted).lineLimit(1)
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder private func reminder(_ r: HermesReminder) -> some View {
        HStack(spacing: 8) {
            if let leave = r.leave {
                HermesDot(tint: HermesLook.warn, mark: "!")
                Text(verbatim: "Losgehen um \(time(leave))").font(.subheadline.weight(.semibold))
            } else {
                HermesDot()
                Text(verbatim: r.title).font(.subheadline.weight(.semibold))
            }
            Spacer(minLength: 0)
            if let at = r.at { Text(verbatim: time(at)).font(.caption).foregroundStyle(HermesLook.muted) }
        }
        if r.items.isEmpty {
            Text(verbatim: [r.leave != nil ? r.title + (r.at.map { " um \(time($0))" } ?? "") : nil, r.place, r.note].compactMap { $0 }.joined(separator: ", "))
                .font(.subheadline).lineLimit(2)
            HStack(spacing: 8) {
                Button(intent: HermesLiveDoneIntent(activity: activity)) { Text(verbatim: "Erledigt").frame(maxWidth: .infinity) }
                Button(intent: HermesLiveLaterIntent(activity: activity)) { Text(verbatim: "+10 Min.").frame(maxWidth: .infinity) }
            }
            .buttonStyle(.bordered).tint(.white).font(.subheadline)
        } else {
            ForEach(Array(r.items.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 6) {
                    Image(systemName: "square").font(.caption)
                    Text(verbatim: item.text).font(.subheadline).lineLimit(1)
                    if let at = item.at { Text(verbatim: time(at)).font(.caption).foregroundStyle(HermesLook.muted) }
                }
            }
        }
    }

    @ViewBuilder private func timetable(_ t: HermesTimetable) -> some View {
        HStack(spacing: 8) {
            HermesSign(text: t.line)
            Text(verbatim: t.delay > 0 ? "+\(t.delay) Min. Verspätung" : "pünktlich").font(.subheadline.weight(.semibold))
                .foregroundStyle(t.delay > 0 ? HermesLook.late : .white)
            Spacer(minLength: 0)
            Text(verbatim: t.delay > 0 ? "jetzt \(time(t.leaves))" : "ab \(time(t.dep))").font(.caption).foregroundStyle(HermesLook.muted)
        }
        HStack(spacing: 6) {
            Text(verbatim: "→ \(t.to)").font(.subheadline)
            if let p = t.platform {
                Text(verbatim: "· Gleis").font(.subheadline)
                HermesSign(text: p)
            }
        }
        if let c = t.change { Text(verbatim: "Umstieg in \(c)").font(.caption).foregroundStyle(HermesLook.muted) }
    }
}

// MARK: card

/// The card's symbol in its colour; without an allowed one, Hermes' dot.
struct HermesCardSymbol: View {
    let card: HermesLiveCard
    var body: some View {
        if let s = card.symbol, HermesLiveCard.symbols.contains(s) {
            Image(systemName: s).font(.system(size: 15, weight: .semibold)).foregroundStyle(HermesLook.tint(card.tint)).frame(width: 20, height: 20)
        } else {
            HermesDot(tint: HermesLook.tint(card.tint))
        }
    }
}

struct HermesBadge: View {
    let text: String
    let tint: Color
    var body: some View {
        Text(verbatim: text).font(.caption2.weight(.bold)).foregroundStyle(tint)
            .padding(.horizontal, 6).padding(.vertical, 1).background(tint.opacity(0.2), in: Capsule()).lineLimit(1)
    }
}

/// The card's one value: a countdown, a percentage, steps or a number.
struct HermesCardValue: View {
    let card: HermesLiveCard
    let start: Date
    var compact = false
    var body: some View {
        switch card.value {
        case .countdown(let to):
            HermesCountdown(to: to, from: start, compact: compact)
        case .progress(let p, _): Text(verbatim: "\(Int((p * 100).rounded())) %").monospacedDigit()
        case .steps(let n, let m): Text(verbatim: "\(n)/\(m)").monospacedDigit()
        case .number(let n): Text(verbatim: n)
        }
    }
}

/// Value and lines, as the Lock Screen and the expanded Island show them.
struct HermesCardBody: View {
    let card: HermesLiveCard
    let start: Date
    let big: CGFloat
    var body: some View {
        let tint = HermesLook.tint(card.tint)
        switch card.value {
        case .progress(let p, let label):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                HermesCardValue(card: card, start: start).font(.system(size: big, weight: .bold))
                Text(verbatim: ([label].compactMap { $0 } + card.lines.prefix(1)).joined(separator: " · ")).font(.caption).foregroundStyle(HermesLook.muted).lineLimit(1)
            }
            Capsule().fill(Color.white.opacity(0.18)).frame(height: 5)
                .overlay(alignment: .leading) { GeometryReader { g in Capsule().fill(tint).frame(width: g.size.width * p) } }
            rest(1)
        case .steps(let n, let m):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                HermesCardValue(card: card, start: start).font(.system(size: big, weight: .bold))
                Text(verbatim: card.lines.first ?? "").font(.caption).foregroundStyle(HermesLook.muted).lineLimit(1)
            }
            HStack(spacing: 3) { ForEach(0..<m, id: \.self) { i in Capsule().fill(i < n ? tint : Color.white.opacity(0.18)).frame(height: 5) } }
            rest(1)
        default:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                HermesCardValue(card: card, start: start).font(.system(size: big, weight: .bold)).lineLimit(1)
                Text(verbatim: card.lines.first ?? "").font(.caption).foregroundStyle(HermesLook.muted).lineLimit(2)
            }
            rest(1)
        }
    }

    @ViewBuilder private func rest(_ from: Int) -> some View {
        ForEach(Array(card.lines.dropFirst(from).enumerated()), id: \.offset) { _, line in
            Text(verbatim: line).font(.caption).foregroundStyle(HermesLook.muted).lineLimit(1)
        }
    }
}

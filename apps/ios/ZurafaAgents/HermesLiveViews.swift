import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// "Hermes": a reminder or a timetable from a scheduled task of Hermes, started by the app (HermesHome.syncLive). The header
/// "Hermes · <task>" comes from the approved pair; a pair the App Group doesn't hold shows only "Hermes · not approved".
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
                if ok { HermesLiveLead(live: context.state) } else { HermesDot() }
            } compactTrailing: {
                if ok { HermesLiveTrail(live: context.state) }
            } minimal: {
                if ok { HermesLiveLead(live: context.state) } else { HermesDot() }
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

    /// A countdown that runs on the iPhone; past the time it stays at 0:00.
    static func countdown(to target: Date, from start: Date) -> Text {
        Text(timerInterval: min(start, target)...target, countsDown: true)
    }
    /// Width for a countdown: room for hours only when it starts an hour or more before.
    static func width(_ target: Date, from start: Date, _ minutes: CGFloat, _ hours: CGFloat) -> CGFloat { target.timeIntervalSince(start) >= 3600 ? hours : minutes }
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
            Text("Hermes · not approved").font(.subheadline.weight(.semibold))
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
                Text("Open Zurafa to allow or remove it.").font(.caption).foregroundStyle(HermesLook.muted)
            } else {
                HStack(spacing: 8) {
                    lead
                    Text(verbatim: over ? overTitle : title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(verbatim: "Hermes · \(task)").font(.caption).foregroundStyle(HermesLook.muted).lineLimit(1)
                }
                if over {
                    Text(verbatim: "Ended \(live.end.formatted(date: .omitted, time: .shortened)) · goes away shortly").font(.caption).foregroundStyle(HermesLook.muted)
                } else {
                    switch live.body {
                    case .reminder(let r): reminder(r)
                    case .timetable(let t): timetable(t)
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
        }
    }
    private var overTitle: String {
        switch live.body {
        case .reminder(let r): r.title
        case .timetable(let t): t.to
        }
    }

    @ViewBuilder private var lead: some View {
        if case .timetable(let t) = live.body { HermesSign(text: t.line) } else { HermesDot() }
    }

    @ViewBuilder private func reminder(_ r: HermesReminder) -> some View {
        if let at = r.at, r.items.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                HermesLook.countdown(to: at, from: live.start).font(.system(size: 34, weight: .bold)).monospacedDigit()
                    .frame(width: HermesLook.width(at, from: live.start, 118, 170), alignment: .leading).lineLimit(1)
                Text(verbatim: "until \(at.formatted(date: .omitted, time: .shortened))" + (r.place.map { " · \($0)" } ?? ""))
                    .font(.caption).foregroundStyle(HermesLook.muted).lineLimit(1)
            }
            ProgressView(timerInterval: min(live.start, at)...at, countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }.progressViewStyle(.linear)
                .tint(HermesLook.purple)
            if let leave = r.leave {
                Text(verbatim: "Leave at \(leave.formatted(date: .omitted, time: .shortened))" + (r.note.map { " · \($0)" } ?? ""))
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
            HermesLook.countdown(to: t.leaves, from: live.start).font(.system(size: 34, weight: .bold)).monospacedDigit()
                .frame(width: HermesLook.width(t.leaves, from: live.start, 118, 170), alignment: .leading).lineLimit(1)
            Text(verbatim: "dep \(t.dep.formatted(date: .omitted, time: .shortened))").font(.subheadline)
            if t.delay > 0 { Text(verbatim: "+\(t.delay)").font(.subheadline.bold()).foregroundStyle(HermesLook.late) }
            if let p = t.platform {
                Text("· Platform").font(.subheadline)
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
                    Text(verbatim: stop == t.change ? "\(stop) · change" : stop)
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
        if case .timetable(let t) = live.body { HermesSign(text: t.line) } else { HermesDot() }
    }
}

struct HermesLiveTrail: View {
    let live: HermesLive
    var body: some View {
        switch live.body {
        case .reminder(let r):
            if let at = r.at, r.items.isEmpty {
                HermesLook.countdown(to: at, from: live.start).monospacedDigit().foregroundStyle(HermesLook.purple)
                    .frame(width: HermesLook.width(at, from: live.start, 44, 60), alignment: .trailing)
            } else {
                Text("\(r.items.count) today").foregroundStyle(Color(white: 0.87))
            }
        case .timetable(let t):
            HermesLook.countdown(to: t.leaves, from: live.start).monospacedDigit()
                .foregroundStyle(t.delay > 0 ? HermesLook.late : .white)
                .frame(width: HermesLook.width(t.leaves, from: live.start, 44, 60), alignment: .trailing)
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
            }
            Text(verbatim: "Hermes · \(task)").font(.caption2).foregroundStyle(HermesLook.muted).lineLimit(1)
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder private func reminder(_ r: HermesReminder) -> some View {
        HStack(spacing: 8) {
            if let leave = r.leave {
                HermesDot(tint: HermesLook.warn, mark: "!")
                Text("Leave at \(time(leave))").font(.subheadline.weight(.semibold))
            } else {
                HermesDot()
                Text(verbatim: r.title).font(.subheadline.weight(.semibold))
            }
            Spacer(minLength: 0)
            if let at = r.at { Text(verbatim: time(at)).font(.caption).foregroundStyle(HermesLook.muted) }
        }
        if r.items.isEmpty {
            Text(verbatim: [r.leave != nil ? r.title + (r.at.map { " at \(time($0))" } ?? "") : nil, r.place, r.note].compactMap { $0 }.joined(separator: ", "))
                .font(.subheadline).lineLimit(2)
            HStack(spacing: 8) {
                Button(intent: HermesLiveDoneIntent(activity: activity)) { Text("Done").frame(maxWidth: .infinity) }
                Button(intent: HermesLiveLaterIntent(activity: activity)) { Text("+10 min").frame(maxWidth: .infinity) }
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
            Text(verbatim: t.delay > 0 ? "+\(t.delay) min late" : "On time").font(.subheadline.weight(.semibold))
                .foregroundStyle(t.delay > 0 ? HermesLook.late : .white)
            Spacer(minLength: 0)
            Text(verbatim: t.delay > 0 ? "now \(time(t.leaves))" : "dep \(time(t.dep))").font(.caption).foregroundStyle(HermesLook.muted)
        }
        HStack(spacing: 6) {
            Text(verbatim: "→ \(t.to)").font(.subheadline)
            if let p = t.platform {
                Text("· Platform").font(.subheadline)
                HermesSign(text: p)
            }
        }
        if let c = t.change { Text(verbatim: "Change at \(c)").font(.caption).foregroundStyle(HermesLook.muted) }
    }
}

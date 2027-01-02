import AgentChat
import SwiftUI

/// Hermes' scheduled tasks and their runs on the iPhone, read only: from Hermes itself with a key here, else through the
/// Mac (`ui.hermes.jobs`). The last list stays for when neither answers.
@MainActor final class HermesTasksFeed: ObservableObject {
    static let shared = HermesTasksFeed()
    @Published private(set) var jobs: [HermesJob] = []
    @Published private(set) var runs: [HermesRun] = []
    @Published private(set) var version: String?
    @Published private(set) var problem: String?
    /// When the list was last read from Hermes.
    @Published private(set) var at: Date?

    private struct Cache: Codable {
        var jobs: [HermesJob]
        var runs: [HermesRun]
        var version: String?
        var at: Date?
    }
    private static var cacheURL: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("hermes-tasks.json") }

    init() {
        if let data = try? Data(contentsOf: Self.cacheURL), let c = try? JSONDecoder().decode(Cache.self, from: data) { (jobs, runs, version, at) = (c.jobs, c.runs, c.version, c.at) }
    }

    func load() async {
        do {
            if HermesDirect.shared.configured {
                let t = try await HermesDirect.shared.tasks()
                (jobs, runs, version) = (HermesTasks.jobs(t.jobs), HermesTasks.runs(t.runs), t.version ?? version)
            } else {
                let m = try await MacClient.shared.request(["type": .string("ui.hermes.jobs")])
                (jobs, runs, version) = (HermesTasks.jobs(Self.plain(m.jobs)), HermesTasks.runs(Self.plain(m.runs)), m.version ?? version)
            }
            (at, problem) = (Date(), nil)
            #if DEBUG
            if HermesDirect.shared.isSample { return }
            #endif
            try? JSONEncoder().encode(Cache(jobs: jobs, runs: runs, version: version, at: at)).write(to: Self.cacheURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            problem = error.localizedDescription
        }
    }

    /// A run as chat lines, to read.
    func lines(of run: String) async throws -> [String] {
        if HermesDirect.shared.configured { return [HermesRules.mode] + HermesRules.history(try await HermesDirect.shared.messages(run), images: HermesMedia.remembered(run)) }
        return try await MacClient.shared.request(["type": .string("ui.hermes.run"), "session": .string(run)]).lines ?? []
    }

    /// "Direct · stuart-1 · Hermes 0.23.1", or "via Mac": the chat's footer.
    var route: String {
        guard HermesDirect.shared.configured else { return "über den Mac" }
        let host = URLComponents(string: HermesDirect.shared.url)?.host ?? ""
        let name = host.contains(where: \.isLetter) ? String(host.prefix { $0 != "." }) : host
        return (["Direkt", name] + (version.map { ["Hermes \($0)"] } ?? [])).filter { !$0.isEmpty }.joined(separator: " · ")
    }

    func runs(of job: HermesJob) -> [HermesRun] { runs.filter { HermesTasks.origin(of: $0, in: jobs)?.id == job.id } }
    func earlierRuns(of job: HermesJob) -> [HermesRun] { runs.filter { HermesTasks.earlier(of: $0, in: jobs)?.id == job.id } }
    var unassigned: [HermesRun] { runs.filter { HermesTasks.origin(of: $0, in: jobs) == nil && HermesTasks.earlier(of: $0, in: jobs) == nil } }

    private static func plain(_ v: [JSONValue]?) -> Any? { v.flatMap { try? JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) } }

    #if DEBUG
    func preview(jobs: [HermesJob], runs: [HermesRun], version: String) { (self.jobs, self.runs, self.version, at) = (jobs, runs, version, Date()) }
    #endif
}

/// "⏰ 3 tasks · next 07:00" under the title, as the team pill sits under a Zur's: a tap lists the tasks.
struct HermesTaskPill: View {
    @ObservedObject private var feed = HermesTasksFeed.shared
    let open: () -> Void
    var body: some View {
        if let pill = HermesTasks.pill(feed.jobs, german: true) {
            Button(action: open) {
                HStack(spacing: 6) {
                    if feed.jobs.contains(where: { $0.health == .error }) { Circle().fill(.red).frame(width: 7, height: 7) }
                    Text(pill).font(.subheadline).lineLimit(1)
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12).padding(.vertical, 4)
                .background(Color(uiColor: .secondarySystemFill), in: Capsule()).contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(pill.replacingOccurrences(of: "⏰ ", with: "Scheduled: "))
            .accessibilityHint("Lists Hermes' scheduled tasks")
        }
    }
}

/// A task's state as a dot: ok, failing, paused, not run yet.
struct HermesHealthDot: View {
    let health: HermesJob.Health
    var body: some View {
        Circle().fill(Self.color(health)).frame(width: 8, height: 8).accessibilityHidden(true)
    }
    static func color(_ h: HermesJob.Health) -> Color { [.ok: .green, .error: .red, .paused: .gray, .waiting: .blue][h] ?? .gray }
    static func word(_ h: HermesJob.Health) -> String { [.ok: "OK", .error: "Failing", .paused: "Paused", .waiting: "Not run yet"][h] ?? "" }
}

/// Hermes' tasks, active then paused, and runs that fit no task. Read only: a task is changed by asking Hermes.
struct HermesTasksView: View {
    @ObservedObject private var feed = HermesTasksFeed.shared
    var body: some View {
        let groups = HermesTasks.groups(feed.jobs)
        List {
            if feed.jobs.isEmpty {
                Section { Text(feed.problem ?? "No scheduled tasks yet.").foregroundStyle(.secondary) }
            }
            ForEach([("Active", groups.active), ("Paused", groups.paused)], id: \.0) { title, jobs in
                if !jobs.isEmpty {
                    Section(title) { ForEach(jobs) { job in NavigationLink { HermesJobDetail(job: job) } label: { HermesJobRow(job: job) } } }
                }
            }
            if !feed.unassigned.isEmpty {
                Section {
                    ForEach(feed.unassigned.prefix(20)) { run in NavigationLink { HermesRunScreen(run: run) } label: { HermesRunRow(run: run) } }
                } header: { Text("Unassigned Runs") } footer: { Text("Runs Zurafa can't safely match to a task.") }
            }
            Section {} footer: {
                Text("Ask Hermes in the chat to add, change, pause or remove a task.\(feed.problem.map { "\n\($0)" } ?? "")")
            }
        }
        .navigationTitle("Scheduled")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await feed.load() }
        .task { await feed.load() }
    }
}

struct HermesJobRow: View {
    let job: HermesJob
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            HermesHealthDot(health: job.health)
            VStack(alignment: .leading, spacing: 2) {
                Text(job.name).font(.body.weight(.medium)).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(job.name), \(HermesHealthDot.word(job.health)), \(detail)")
    }
    private var detail: String {
        var parts = [job.schedule]
        if job.paused { parts.append("paused") }
        else if job.health == .error { parts.append("failed" + (job.streak > 1 ? " \(job.streak)× in a row" : "") + (job.last.map { " " + HermesTasks.clock($0) } ?? "")) }
        else if let last = job.last { parts.append("last \(HermesTasks.clock(last))") }
        if !job.paused, let next = job.next { parts.append("next \(HermesTasks.clock(next))") }
        if let target = job.target { parts.append("→ \(target)") }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// One task: when, what, where its answer goes, how it stands, and its runs Zurafa could match. Nothing here changes it.
struct HermesJobDetail: View {
    let job: HermesJob
    @ObservedObject private var feed = HermesTasksFeed.shared
    @State private var whole = false
    var body: some View {
        Form {
            Section("When") {
                Text(job.schedule.isEmpty ? "Not given" : job.schedule)
                if let tz = job.timezone { LabeledContent("Time Zone", value: tz) }
            }
            Section("What") {
                Text(verbatim: job.prompt.isEmpty ? "—" : job.prompt).lineLimit(whole ? nil : 3)
                if job.prompt.count > 140 { Button(whole ? "Less" : "More") { whole.toggle() } }
            }
            Section("Target") { Text(job.target.map { "→ \($0)" } ?? "Kept in Hermes") }
            Section("Status") {
                LabeledContent("State") { HStack(spacing: 6) { HermesHealthDot(health: job.health); Text(HermesHealthDot.word(job.health)) } }
                if let last = job.last { LabeledContent("Last Run", value: HermesTasks.clock(last) + (job.status.map { " · \($0)" } ?? "")) }
                if !job.paused, let next = job.next { LabeledContent("Next Run", value: HermesTasks.clock(next)) }
                if job.streak > 0 { LabeledContent("Failures in a Row", value: "\(job.streak)") }
                if let error = job.error, !error.isEmpty { Text(verbatim: error).font(.footnote).foregroundStyle(.red) }
            }
            Section {
                let runs = feed.runs(of: job)
                if runs.isEmpty { Text("None Zurafa can match to this task.").foregroundStyle(.secondary) }
                ForEach(runs) { run in NavigationLink { HermesRunScreen(run: run) } label: { HermesRunRow(run: run) } }
            } header: { Text("Recent Runs") } footer: { Text("A run counts as probably from this task when its title holds the task's name and it started with the task's last run.") }
            let earlier = feed.earlierRuns(of: job)
            if !earlier.isEmpty {
                Section {
                    ForEach(earlier.prefix(20)) { run in NavigationLink { HermesRunScreen(run: run) } label: { HermesRunRow(run: run) } }
                } header: { Text("Earlier Runs") } footer: { Text("Older runs whose title holds the task's name.") }
            }
        }
        .navigationTitle(job.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct HermesRunRow: View {
    let run: HermesRun
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: run.title).lineLimit(1)
            if let started = run.started { Text(HermesTasks.clock(started)).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

/// A run opened as a chat to read, marked as such at the top; it takes no message.
struct HermesRunScreen: View {
    let run: HermesRun
    @ObservedObject private var feed = HermesTasksFeed.shared
    @AppStorage(HermesButton.nameKey) private var name = "Hermes"
    @AppStorage(HermesButton.avatarKey) private var avatar = ""
    @AppStorage(HermesButton.colorKey) private var color = ""
    @State private var log = ChatLog()
    @State private var widget: String?
    @State private var live: String?
    @State private var problem: String?

    var body: some View {
        let turns = log.turns(live: false)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Geplanter Lauf · nur lesen", systemImage: "alarm").font(.footnote.weight(.semibold))
                    Text(HermesTasks.provenance(of: run, in: feed.jobs)).font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                if let problem { Text(problem).font(.footnote).foregroundStyle(.red) }
                ForEach(turns, id: \.id) { turn in PhoneTurn(turn: turn, name: name, program: .tool("Hermes"), live: false, record: nil, dir: nil) }
                // The answer's widget block as the card it makes, not raw JSON; a preview, nothing to tap.
                if let widget {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Widget preview").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        switch HermesWidgets.parse(widget) {
                        case .widget(let w): HermesCardView(card: .widget(w, HermesSighting(session: run.id, title: run.title, started: run.started, found: .widget(w)), stale: false), ask: { _ in }, preview: true)
                        case .unreadable: HermesCardView(card: .unreadable(HermesSighting(session: run.id, title: run.title, started: run.started, found: .unreadable)), ask: { _ in }, preview: true)
                        case .none: Text("Not a widget Zurafa shows").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                // The answer's zurafa-live block: what it would show, and its data folded, not raw JSON in the answer.
                if let live {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: "Live-Aktivität").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        switch HermesLives.parse(live, started: run.started) {
                        case .live(let l):
                            Label { Text(verbatim: "\(l.title) · \(l.start.formatted(date: .omitted, time: .shortened))–\(l.end.formatted(date: .omitted, time: .shortened))") } icon: { Image(systemName: "platter.filled.bottom.iphone") }
                                .font(.footnote)
                        case .unreadable: Label { Text(verbatim: "Live-Aktivität konnte nicht gelesen werden") } icon: { Image(systemName: "exclamationmark.triangle") }.font(.footnote)
                        case .none: Text(verbatim: "Keine Live-Aktivität, die Zurafa zeigt").font(.footnote).foregroundStyle(.secondary)
                        }
                        DisclosureGroup { Text(verbatim: live).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) } label: { Text(verbatim: "Daten der Live-Aktivität") }
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .environment(\.pixelAvatar, (avatar, color))
        }
        .navigationTitle(run.started.map { "Run · \(HermesTasks.clock($0))" } ?? "Run")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            do {
                var log = ChatLog()
                let (lines, widget, live) = HermesTasks.runLines(try await feed.lines(of: run.id))
                log.add(lines.map { Data($0.utf8) })
                (self.log, self.widget, self.live) = (log, widget, live)
            } catch { problem = error.localizedDescription }
        }
    }
}

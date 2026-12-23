import UserNotifications
import AgentChat
import XCTest
@testable import Zurafa

final class PhonePushTests: XCTestCase {
    private func masked(_ text: String) -> String { Secrets.mask(text) }

    func testOnlyAnOpenPhoneHoldsPushesBackAndNeverAPermissionPrompt() {
        XCTAssertTrue(PhonePush.goesOut(phoneOpen: false, permission: false), "app closed: every push")
        XCTAssertFalse(PhonePush.goesOut(phoneOpen: true, permission: false), "app open: no finished or Zur pushes")
        XCTAssertTrue(PhonePush.goesOut(phoneOpen: true, permission: true), "a prompt in another pane shows nowhere else in the app")
        XCTAssertEqual(PhonePush.relay.absoluteString, "https://zurafa-website.vercel.app/api/push/", "no 308 round trip")
    }

    private func zur(_ name: String, lead: String? = nil) throws -> Captain {
        var fields: [String: Any] = ["name": name, "agent": "claude", "cwd": "/", "dir": "/", "status": "idle", "message": "", "digest": "", "crew": [] as [Any]]
        if let lead { fields["lead"] = lead }
        return try JSONDecoder().decode(Captain.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    private func meta(_ state: String, kind: String? = nil) -> PaneMeta {
        var m = PaneMeta(program: .claude)
        m.setStatus("claude", ProgramStatus(state: state, kind: kind, msg: "x", prompt: kind == nil ? nil : "a1"))
        m.shown = "claude"
        return m
    }

    /// The user, 2026-12-22: only the lead sends; the lead tells you when someone may not run something.
    @MainActor func testOnlyTheLeadPushesButEveryPromptGoesFromIt() throws {
        let (giratina, reshiram, victini) = (try zur("giratina"), try zur("reshiram", lead: "giratina"), try zur("victini", lead: "reshiram"))
        let list = [giratina, reshiram, victini]
        let (done, error, asks) = (meta("done"), meta("error"), meta("blocked", kind: "permission"))
        XCTAssertTrue(PhonePush.pushes(done, zur: giratina, own: true, in: list), "lead finished")
        XCTAssertTrue(PhonePush.pushes(error, zur: giratina, own: true, in: list), "lead error")
        XCTAssertFalse(PhonePush.pushes(done, zur: reshiram, own: true, in: list), "member finished")
        XCTAssertFalse(PhonePush.pushes(error, zur: reshiram, own: true, in: list), "member error")
        XCTAssertFalse(PhonePush.pushes(done, zur: giratina, own: false, in: list), "the lead's crew pane")
        XCTAssertFalse(PhonePush.pushes(done, zur: nil, own: false, in: list), "a plain pane while Zurs exist")
        XCTAssertTrue(PhonePush.pushes(done, zur: nil, own: false, in: []), "a plain pane on a Mac without Zurs")
        XCTAssertTrue(PhonePush.pushes(asks, zur: victini, own: false, in: list), "a member's crew prompt")
        // Sent as the top of the team; a pane with no Zur under the only lead, else under its own name.
        XCTAssertEqual(Captains.pushLead(of: victini, in: list)?.name, "giratina")
        XCTAssertEqual(PhonePush.promptTitle(lead: "giratina", agent: "reshiram"), "Giratina: Reshiram needs approval")
        XCTAssertEqual(PhonePush.promptTitle(lead: "giratina", agent: "giratina"), "Giratina needs approval")
        XCTAssertEqual(Captains.pushLead(of: nil, in: list)?.name, "giratina", "the sole lead")
        XCTAssertNil(Captains.pushLead(of: nil, in: list + [try zur("rayquaza")]), "two leads: none")
        XCTAssertEqual(PhonePush.promptTitle(lead: nil, agent: "Claude Code"), "Claude Code needs approval")
        // A bad captain.json can't hang the Mac.
        let loop = [try zur("x", lead: "y"), try zur("y", lead: "x")]
        XCTAssertNotNil(Captains.pushLead(of: loop[0], in: loop))
        XCTAssertFalse(PhonePush.pushes(done, zur: loop[0], own: true, in: loop))
    }

    func testPushSubtitleNeverRepeatsTheZurOrItsWorkspace() {
        XCTAssertEqual(PhonePush.subtitle(host: nil, session: "zur: giratina", tab: "zur: giratina", zur: "giratina"), "")
        XCTAssertEqual(PhonePush.subtitle(host: nil, session: "zur: reshiram", tab: "dictation-de", zur: "reshiram"), "dictation-de")
        XCTAssertEqual(PhonePush.subtitle(host: nil, session: "Work", tab: "Work", zur: nil), "Work")
        XCTAssertEqual(PhonePush.subtitle(host: "box", session: "Work", tab: "api", zur: nil), "on box · Work · api")
        XCTAssertEqual(PhonePush.subtitle(host: nil, session: "Work", tab: nil, zur: nil), "Work")
    }

    func testPushBodyIsPlainMaskedAndShort() {
        XCTAssertEqual(PhonePush.plainText("**Verdict:** ok"), "Verdict: ok")
        XCTAssertEqual(PhonePush.plainText("See [the report](https://x.io/r) and `swift test`"), "See the report and swift test")
        XCTAssertEqual(PhonePush.plainText("## Done\n\n- one\n* two\n1. three\n> quote __b__"), "Done one two three quote b")
        XCTAssertEqual(PhonePush.plainText("keep snake_case and a * b"), "keep snake_case and a * b")
        let masked = PhonePush.pushBody("**Key:** `OPENAI_API_KEY=sk-live-secret` set")
        XCTAssertTrue(masked.hasPrefix("Key: ") && !masked.contains("sk-live") && !masked.contains("**"), masked)
        let long = PhonePush.pushBody(String(repeating: "word ", count: 100))
        XCTAssertEqual(long.count, 180)
        XCTAssertTrue(long.hasSuffix("…"))
        // Masked before the cut: a key cut short would no longer look like one.
        let key = "ghp_1234567890abcdefghijklmnop"
        XCTAssertFalse(PhonePush.pushBody(String(repeating: "a ", count: 80) + key).contains("ghp_"))
    }

    func testEachSecretRuleMasks() {
        // URL query keys token, key, secret, password, sig, signature.
        XCTAssertEqual(masked("curl 'https://x.io/a?token=abc&page=2'"), "curl 'https://x.io/a?token=•••&page=2'")
        XCTAssertEqual(masked("https://x.io/?api_key=abc"), "https://x.io/?api_key=•••")
        XCTAssertEqual(masked("https://x.io/?client_secret=a1"), "https://x.io/?client_secret=•••")
        XCTAssertEqual(masked("https://x.io/?password=hunter2"), "https://x.io/?password=•••")
        XCTAssertEqual(masked("https://s3.io/f?X-Amz-Signature=deadbeef&sig=1"), "https://s3.io/f?X-Amz-Signature=•••&sig=•••")
        // user:pass in a URL, and curl -u user:pass.
        XCTAssertEqual(masked("git clone https://me:hunter2@git.io/r"), "git clone https://me:•••@git.io/r")
        XCTAssertEqual(masked("curl -u admin:hunter2 https://x.io"), "curl -u admin:••• https://x.io")
        XCTAssertEqual(masked("curl --user=admin:hunter2 x"), "curl --user=admin:••• x")
        // Any header whose name has key, token, secret or auth.
        XCTAssertEqual(masked("curl -H 'Authorization: Bearer abc' x"), "curl -H 'Authorization: •••' x")
        XCTAssertEqual(masked("curl -H \"X-Api-Key: abc\" x"), "curl -H \"X-Api-Key: •••\" x")
        XCTAssertEqual(masked("-H 'X-Auth-Token: t'"), "-H 'X-Auth-Token: •••'")
        XCTAssertEqual(masked("-H 'X-Client-Secret: s'"), "-H 'X-Client-Secret: •••'")
        // -pPASSWORD, and --password / --token.
        XCTAssertEqual(masked("mysql -uroot -phunter2 db"), "mysql -uroot -p••• db")
        XCTAssertEqual(masked("mkdir -p build && ssh -p 22 h"), "mkdir -p build && ssh -p 22 h")
        XCTAssertEqual(masked("tool --password hunter2 --token=abc"), "tool --password ••• --token=•••")
        // Bare TOKEN=, PASSWORD=, SECRET=, and NAME_KEY=.
        XCTAssertEqual(masked("TOKEN=abc PASSWORD='p w' SECRET=\"s\" make"), "TOKEN=••• PASSWORD=••• SECRET=••• make")
        XCTAssertEqual(masked("GITHUB_TOKEN=abc AWS_SECRET_ACCESS_KEY=x OPENAI_API_KEY=y run"), "GITHUB_TOKEN=••• AWS_SECRET_ACCESS_KEY=••• OPENAI_API_KEY=••• run")
        // JSON keys, as an MCP tool's input shows them.
        XCTAssertEqual(masked(#"{"api_key":"abc","query":"x","Authorization" : "Bearer t","refresh_token":"a\"b","limit":5}"#),
                       #"{"api_key":"•••","query":"x","Authorization" : "•••","refresh_token":"•••","limit":5}"#)
        XCTAssertEqual(masked(#"{"password": "p w", "user": "me"}"#), #"{"password": "•••", "user": "me"}"#)
        // Known prefixes, at 20 characters or more.
        for key in ["sk-proj1234567890abcdef", "ghp_1234567890abcdefgh", "github_pat_11ABCDEFG0123", "xoxb-1234567890-abcdef", "AKIAIOSFODNN7EXAMPLE"] {
            XCTAssertEqual(masked("use \(key) now"), "use ••• now", key)
        }
        XCTAssertEqual(masked("sk-short ghp_abc"), "sk-short ghp_abc", "under 20 characters")
        // Long runs with letters and digits, '-' and '_' counted.
        XCTAssertEqual(masked("x a1b2c3d4e5_f6a7b8c9-d0e1f2a3b4c5d6e7f8 y"), "x ••• y")
        XCTAssertEqual(masked("cat /Users/me/Projects/some-long-directory-name/file.txt"), "cat /Users/me/Projects/some-long-directory-name/file.txt")
    }

    func testAnEditSendsOnlyItsPath() {
        let edit = ProgramStatus(state: "blocked", kind: "permission", title: "Edit .env", msg: nil, prompt: "a1",
                                 detail: "/Users/me/app/.env\nOPENAI_API_KEY=sk-live-very-secret-value\nother line")
        XCTAssertEqual(PhonePush.approvalBody(edit), "/Users/me/app/.env")
        let run = ProgramStatus(state: "blocked", kind: "permission", title: "Run a command", msg: "Deploy with the token",
                                prompt: "a2", detail: "DEPLOY_TOKEN=abc ./deploy.sh")
        XCTAssertEqual(PhonePush.approvalBody(run), "DEPLOY_TOKEN=••• ./deploy.sh\nDeploy with the token")
    }

    func testAlwaysAllowIsOfferedOnlyWhereItIsSafe() {
        let claude = ["Yes", "Yes, and don’t ask again for git commands in /repo", "No"]
        XCTAssertEqual(PhonePush.alwaysOption(claude, program: .claude), 2)
        XCTAssertEqual(PhonePush.alwaysOption(["Yes", "Yes, allow all edits during this session (shift+tab)", "No"], program: .claude), nil)
        XCTAssertEqual(PhonePush.alwaysOption(["Yes", "Yes, and always allow access to x/ from this project", "No"], program: .claude), 2)
        XCTAssertEqual(PhonePush.alwaysOption(["Yes", "Yes, and switch to auto mode, always", "No"], program: .claude), nil, "never auto mode")
        // Codex's "don't ask again" writes the user's global Codex rules: not from a notification.
        XCTAssertEqual(PhonePush.alwaysOption(["Yes, proceed (y)", "Yes, and don't ask again for this command (p)", "No (esc)"], program: .codex), nil)
    }

    func testTheLiveActivityCarriesThePromptAndHashOnlyWhenAnswerable() throws {
        let asking = PhonePush.Agent(pane: "t1", name: "Claude Code", symbol: "sparkle", place: "W · T", status: "blocked",
                                     message: "git push", permission: true, prompt: "a1b2", hash: "6a7b8399c1ed")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(asking)) as? [String: Any]
        XCTAssertEqual(json?["prompt"] as? String, "a1b2")
        XCTAssertEqual(json?["hash"] as? String, "6a7b8399c1ed")
        XCTAssertNil(json?["options"], "never the labels")
        let working = PhonePush.Agent(pane: "t2", name: "Codex", symbol: "sparkle", place: "W · T", status: "working", permission: false)
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(working)) as? [String: Any]
        XCTAssertNil(plain?["prompt"])
        XCTAssertEqual(try JSONDecoder().decode(PhonePush.Agent.self, from: JSONEncoder().encode(asking)), asking)
    }

    /// The Live Activity's words: the table is the safety rule, as nothing masks a Lock Screen.
    func testLiveActivityWordsNeverCarryACommandPathOrMessage() {
        func working(_ text: String?) -> String { PhonePush.activityText(state: "working", text: text) }
        let rows: [(String?, String)] = [
            ("Running swift test --filter ComposerRulesTests", "Running tests"),
            ("✳ Running cargo test --no-fail-fast", "Running tests"),
            ("Running python3 - <<'EOF' p='Tests/ZurafaTests/x.swift'", "Running a script"),
            ("Running cat <<EOF > /tmp/x", "Running a script"),
            ("Running git push origin main", "Running git"),
            ("Running DEPLOY_TOKEN=abc ./deploy.sh", "Running a command"),
            ("Running /usr/bin/curl https://x.io/?token=abc", "Running a command"),
            ("Editing /Users/me/app/Sources/PhonePush.swift", "Editing PhonePush.swift"),
            ("Reading ~/.ssh/id_ed25519", "Reading id_ed25519"),
            ("Writing https://x.io/a", "Writing a"),
            ("Writing 'odd name'.txt", "Writing a file"),
            ("Live Activity redesign", "Working"),
            ("", "Working"), (nil, "Working"),
        ]
        for (text, want) in rows { XCTAssertEqual(working(text), want, text ?? "nil") }
        let final = "I put the key sk-proj1234567890abcdef in /Users/me/.env, see https://x.io"
        XCTAssertEqual(PhonePush.activityText(state: "done", text: final), "Finished")
        XCTAssertEqual(PhonePush.activityText(state: "completed", text: final), "Finished")
        XCTAssertEqual(PhonePush.activityText(state: "error", text: final), "Stopped on an error")
        XCTAssertEqual(PhonePush.activityText(state: "blocked", text: final), "Waiting for you")

        func ask(_ title: String?, _ detail: String?, kind: String = "permission") -> String {
            PhonePush.question(ProgramStatus(state: "blocked", kind: kind, title: title, msg: "Deploy with /etc/token", prompt: "a1", detail: detail))
        }
        let questions: [(String, String)] = [
            (ask("Run a command", "xcodebuild archive -scheme ZurafaMobile"), "Run xcodebuild"),
            (ask("Run a command", "DEPLOY_TOKEN=abc ./deploy.sh"), "Run a command"),
            (ask("Run a command", "/bin/rm -rf /Users/me"), "Run a command"),
            (ask("Run a command", "python3 - <<'EOF'"), "Run a script"),
            (ask("Edit deploy.yml", "/p/deploy.yml\nsecret: hunter2"), "Edit deploy.yml"),
            (ask("Fetch docs.example.com", "https://docs.example.com/a?token=xyz"), "Fetch a web page"),
            (ask("Use github · create_issue", #"{"title":"x"}"#), "Use github"),
            (ask(nil, nil), "Needs approval"),
            (ask("Which branch? /Users/me/secret", nil, kind: "question"), "Asks you a question"),
        ]
        for (got, want) in questions { XCTAssertEqual(got, want) }
        // Through activityText too, as `message` and `question` both carry it.
        let blocked = ProgramStatus(state: "blocked", kind: "permission", title: "Run a command", prompt: "a1", detail: "curl https://x.io/?token=abc")
        XCTAssertEqual(PhonePush.activityText(state: "blocked", text: nil, record: blocked), "Run curl")
        for out in rows.map({ working($0.0) }) + questions.map(\.0) + [PhonePush.activityText(state: "blocked", text: nil, record: blocked)] {
            for leak in ["<<", "/", "://", "=", "token", "@"] { XCTAssertFalse(out.contains(leak), "\(out) has \(leak)") }
        }
    }

    private func live(_ pane: String, _ state: String, zur: Captain?, own: Bool = true, text: String? = nil, since: Double = 1000,
                      asking: Bool = false) -> PhonePush.LivePane {
        let activity = PhonePush.activityText(state: state, text: text)
        return .init(row: PhonePush.Agent(pane: pane, name: "Claude Code", symbol: "sparkle", place: zur?.name ?? "", status: state == "done" ? "completed" : state,
                                          message: activity, permission: asking, prompt: asking ? "p-\(pane)" : nil, hash: asking ? "h-\(pane)" : nil,
                                          zur: zur?.name, avatar: zur?.pixel.avatar, tint: zur?.pixel.color, activity: activity, since: since),
                     zur: zur, own: own, asking: asking)
    }

    /// The user, 2026-12-23: no Live Activity while Ampharos works and Giratina is idle. One row per team, under its lead.
    @MainActor func testTheLiveActivityShowsATeamWhileOnlyAMemberWorks() throws {
        let (giratina, ampharos, reshiram) = (try zur("giratina"), try zur("ampharos", lead: "giratina"), try zur("reshiram", lead: "giratina"))
        let (rayquaza, latios) = (try zur("rayquaza"), try zur("latios", lead: "rayquaza"))
        let list = [giratina, ampharos, reshiram, rayquaza, latios]
        func rows(_ panes: [PhonePush.LivePane], in l: [Captain]? = nil, now: Double = 1100) -> PhonePush.AgentsState {
            PhonePush.teamRows(panes, in: l ?? list, now: now)
        }

        // Lead idle, a member working: one working row named after the lead, saying who.
        var s = rows([live("t2", "working", zur: ampharos, text: "Running swift test")])
        XCTAssertEqual(s.working, 1)
        XCTAssertEqual(s.agents.map(\.zur), ["giratina"])
        XCTAssertEqual(s.agents[0].avatar, giratina.pixel.avatar)
        XCTAssertEqual(s.agents[0].activity, "Ampharos running tests")
        XCTAssertEqual(s.agents[0].pane, "t2", "a tap opens the one at work")

        // Lead and two members working: one row, the lead's own words, the others in task; since is the earliest.
        s = rows([live("t1", "working", zur: giratina, text: "Editing /a/Workspace.swift", since: 1050),
                  live("t2", "working", zur: ampharos, since: 1020), live("t3", "working", zur: reshiram, since: 1040)])
        XCTAssertEqual(s.agents.count, 1)
        XCTAssertEqual(s.agents[0].activity, "Editing Workspace.swift")
        XCTAssertEqual(s.agents[0].task, "Reshiram, Ampharos working", "newest first, names only")
        XCTAssertEqual(s.agents[0].place, "giratina · Reshiram, Ampharos working")
        XCTAssertEqual(s.agents[0].since, 1020)
        XCTAssertEqual(s.agents[0].pane, "t1")

        // The newest worker speaks when the lead is idle.
        s = rows([live("t2", "working", zur: ampharos, since: 1000), live("t3", "working", zur: reshiram, text: "Reading x.md", since: 1050)])
        XCTAssertEqual(s.agents[0].activity, "Reshiram reading x.md")
        XCTAssertEqual(s.agents[0].task, "Ampharos working")

        // A member's prompt: the team row stays working and says "1 waiting"; the prompt has its own row with the hash.
        s = rows([live("t2", "working", zur: ampharos), live("t3", "blocked", zur: reshiram, asking: true)])
        XCTAssertEqual([s.working, s.blocked], [1, 1], "one prompt, one blocked row")
        XCTAssertEqual(s.agents.map(\.status), ["blocked", "working"])
        XCTAssertEqual(s.agents[0].hash, "h-t3")
        XCTAssertEqual(s.agents[0].pane, "t3")
        XCTAssertEqual(s.agents[0].zur, "giratina")
        XCTAssertEqual(s.agents[0].task, "reshiram needs approval")
        XCTAssertEqual(s.agents[1].task, "1 waiting")
        XCTAssertEqual(s.agents[1].pane, "t2", "never the asking pane: the phone keys rows by pane")

        // Only the asking member is active: the prompt row alone.
        s = rows([live("t3", "blocked", zur: reshiram, asking: true)])
        XCTAssertEqual([s.working, s.blocked, s.agents.count], [0, 1, 1])

        // The lead itself asks: its prompt row is the team's row, with the team's work in it; no second row.
        var asks = live("t1", "blocked", zur: giratina, asking: true)
        asks.row.task = "release"
        s = rows([asks, live("t2", "working", zur: ampharos)])
        XCTAssertEqual([s.working, s.blocked, s.agents.count], [0, 1, 1])
        XCTAssertEqual(s.agents[0].hash, "h-t1")
        XCTAssertEqual(s.agents[0].task, "Ampharos working · release", "who works first, the tab last, so a cut keeps the names")
        XCTAssertEqual(s.agents[0].place, "giratina · Ampharos working · release")

        // All idle (no live panes): no rows, so the activity ends.
        s = rows([])
        XCTAssertEqual(s.working + s.blocked, 0)

        // Two teams: two rows.
        s = rows([live("t2", "working", zur: ampharos), live("t5", "working", zur: latios)])
        XCTAssertEqual(Set(s.agents.compactMap(\.zur)), ["giratina", "rayquaza"])
        XCTAssertEqual(s.working, 2)

        // No Zurs: one row per pane, as before.
        s = rows([live("t1", "working", zur: nil), live("t2", "completed", zur: nil)], in: [])
        XCTAssertEqual(s.agents.map(\.pane), ["t1", "t2"])
        XCTAssertEqual(s.working, 1)
    }

    /// The decision (2026-12-23): a pane with no Zur, while Zurs exist, keeps nothing alive; it shows only when it asks.
    @MainActor func testAPaneWithNoZurShowsOnlyWhenItAsks() throws {
        let list = [try zur("giratina"), try zur("ampharos", lead: "giratina")]
        var s = PhonePush.teamRows([live("t9", "working", zur: nil)], in: list, now: 1100)
        XCTAssertEqual([s.working, s.blocked, s.agents.count], [0, 0, 0], "the sole lead's activity is not kept alive")
        s = PhonePush.teamRows([live("t9", "blocked", zur: nil, asking: true)], in: list, now: 1100)
        XCTAssertEqual(s.blocked, 1)
        XCTAssertEqual(s.agents[0].task, "Claude Code needs approval")
    }

    @MainActor func testDoneMembersLeaveTheTeamAndPromptsComeFirst() throws {
        let (giratina, ampharos, reshiram) = (try zur("giratina"), try zur("ampharos", lead: "giratina"), try zur("reshiram", lead: "giratina"))
        let list = [giratina, ampharos, reshiram]
        // Only done members: one completed row, timed from the newest finish, gone 10 minutes after it.
        let done = [live("t2", "done", zur: ampharos, since: 1000), live("t3", "done", zur: reshiram, since: 1300)]
        var s = PhonePush.teamRows(done, in: list, now: 1400)
        XCTAssertEqual(s.agents.map(\.status), ["completed"])
        XCTAssertEqual(s.agents[0].since, 1300)
        XCTAssertEqual(s.agents[0].activity, "Reshiram finished")
        XCTAssertNil(s.agents[0].task, "done members aren't counted as working")
        XCTAssertEqual(PhonePush.teamRows(done, in: list, now: 1300 + 601).agents.count, 0)
        // A done member beside a worker isn't named.
        s = PhonePush.teamRows([live("t2", "working", zur: ampharos), live("t3", "done", zur: reshiram, since: 1050)], in: list, now: 1100)
        XCTAssertEqual(s.agents[0].activity, "Ampharos working")
        XCTAssertNil(s.agents[0].task)

        // Seven teams at work and two prompts: both prompts stay in the 6 rows.
        var many: [Captain] = [], panes: [PhonePush.LivePane] = []
        for i in 0..<7 {
            let lead = try zur("lead\(i)"), member = try zur("member\(i)", lead: "lead\(i)")
            many += [lead, member]
            panes.append(live("w\(i)", "working", zur: member))
        }
        panes += [live("b1", "blocked", zur: many[13], asking: true), live("b2", "blocked", zur: many[11], asking: true)]
        s = PhonePush.teamRows(panes, in: many, now: 1100)
        XCTAssertEqual(s.agents.count, 6)
        XCTAssertEqual(Set(s.agents.prefix(2).map(\.pane)), ["b1", "b2"])
        XCTAssertEqual([s.working, s.blocked], [7, 2], "the counts stay whole")
    }

    /// The team row's words come from activityText only, never raw text.
    @MainActor func testTheTeamRowSaysWhoInSafeWords() throws {
        let list = [try zur("giratina"), try zur("ampharos", lead: "giratina")]
        let cases: [(String?, String)] = [
            ("Running git push origin main", "Ampharos running git"),
            ("Running DEPLOY_TOKEN=abc ./deploy.sh", "Ampharos running a command"),
            ("Editing /Users/me/.env", "Ampharos editing a file"),
            ("✳ Thinking about the token sk-live-123", "Ampharos working"),
            (nil, "Ampharos working"),
        ]
        for (text, want) in cases {
            let s = PhonePush.teamRows([live("t2", "working", zur: list[1], text: text)], in: list, now: 1100)
            XCTAssertEqual(s.agents.first?.activity, want, text ?? "nil")
        }
        // A Zur's crew pane is named as its crew.
        let s = PhonePush.teamRows([live("t4", "working", zur: list[1], own: false)], in: list, now: 1100)
        XCTAssertEqual(s.agents.first?.activity, "Ampharos crew working")
    }

    /// Design C3 (2026-12-23): a team row carries its people's states for the ring, the lead first, then by name.
    @MainActor func testTheTeamRowCarriesItsCrewLeadFirstThenByName() throws {
        let giratina = try zur("giratina")
        let (reshiram, ampharos, victini, zekrom) = (try zur("reshiram", lead: "giratina"), try zur("ampharos", lead: "giratina"),
                                                     try zur("victini", lead: "giratina"), try zur("zekrom", lead: "reshiram"))
        let list = [giratina, reshiram, ampharos, victini, zekrom, try zur("rayquaza")]
        // The lead has no pane (idle), Reshiram's prompt shows under the team as waiting, Zekrom (led by Reshiram) is in it too.
        var s = PhonePush.teamRows([live("t2", "working", zur: ampharos), live("t3", "blocked", zur: reshiram, asking: true)], in: list, now: 1100)
        XCTAssertEqual(s.agents.map(\.status), ["blocked", "working"])
        XCTAssertNil(s.agents[0].crew, "a member's prompt row has no ring")
        XCTAssertEqual(s.agents[1].crew, ["idle", "working", "waiting", "idle", "idle"], "giratina, ampharos, reshiram, victini, zekrom")
        // The lead's own prompt merged with its team's row carries the crew too.
        s = PhonePush.teamRows([live("t1", "blocked", zur: giratina, asking: true), live("t4", "working", zur: victini, own: false)], in: list, now: 1100)
        XCTAssertEqual(s.agents.count, 1)
        XCTAssertEqual(s.agents[0].crew, ["waiting", "idle", "idle", "working", "idle"], "a crew pane works for its Zur")
        // More than 8: the first 8 in that order.
        var big = [giratina]
        for i in 0..<10 { big.append(try zur("m\(i)", lead: "giratina")) }
        s = PhonePush.teamRows([live("t9", "working", zur: big[10])], in: big, now: 1100)
        XCTAssertEqual(s.agents[0].crew, ["idle"] + Array(repeating: "idle", count: 7), "m9 is 10th, cut")
        s = PhonePush.teamRows([live("t9", "working", zur: big[1])], in: big, now: 1100)
        XCTAssertEqual(s.agents[0].crew?.count, 8)
        XCTAssertEqual(s.agents[0].crew?[1], "working")
        // No Zurs: no ring.
        XCTAssertNil(PhonePush.teamRows([live("t1", "working", zur: nil)], in: [], now: 1100).agents[0].crew)
    }

    /// Victini: crews go before rows, and a prompt row never leaves for a ring.
    func testFittingDropsCrewsBeforeRowsAndKeepsPrompts() throws {
        func row(_ pane: String, _ status: String, text n: Int) -> PhonePush.Agent {
            PhonePush.Agent(pane: pane, name: "Claude Code", glyph: "claude", symbol: "sparkle", color: 0xD97757, place: "giratina · " + String(repeating: "x", count: n),
                            status: status, message: String(repeating: "m", count: n), permission: status == "blocked", prompt: status == "blocked" ? "a1b2" : nil,
                            hash: status == "blocked" ? "6a7b8399c1ed" : nil, zur: "giratina", avatar: "fox", tint: "orange", task: String(repeating: "x", count: n),
                            activity: String(repeating: "a", count: n), since: 1766400000.123, crew: Array(repeating: "working", count: 8))
        }
        // Ordinary words: six rows with eight people each fit whole.
        let usual = PhonePush.AgentsState(agents: (0..<6).map { row("t\($0)", $0 < 2 ? "blocked" : "working", text: 20) }, working: 4, blocked: 2)
        XCTAssertEqual(PhonePush.fitting(usual), usual)
        // Long words: under the limit, both prompts kept, and rows only left out once no crew is left.
        let long = PhonePush.AgentsState(agents: (0..<6).map { row("t\($0)", $0 < 2 ? "blocked" : "working", text: 120) }, working: 4, blocked: 2)
        let fit = PhonePush.fitting(long)
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(fit).count, 3000)
        XCTAssertEqual(fit.agents.filter { $0.status == "blocked" }.map(\.pane), ["t0", "t1"])
        XCTAssertLessThan(fit.agents.count, 6)
        XCTAssertTrue(fit.agents.allSatisfy { $0.crew == nil })
    }

    func testALiveActivityTooBigForAPNsDropsItsLastRows() throws {
        let row = PhonePush.Agent(pane: "t1", name: "Claude Code", symbol: "sparkle", place: String(repeating: "x", count: 120), status: "working",
                                  message: String(repeating: "m", count: 120), permission: false, zur: "giratina", avatar: "fox", tint: "orange",
                                  task: String(repeating: "x", count: 120), activity: String(repeating: "a", count: 120), since: 1766400000)
        let full = PhonePush.AgentsState(agents: Array(repeating: row, count: 6), working: 6, blocked: 0)
        let fit = PhonePush.fitting(full)
        XCTAssertLessThan(fit.agents.count, 6)
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(fit).count, 3000)
        XCTAssertEqual(fit.working, 6, "the counts stay whole")
        let small = PhonePush.AgentsState(agents: Array(repeating: PhonePush.Agent(pane: "t1", name: "Pi", symbol: "s", place: "", status: "working", permission: false), count: 6), working: 6, blocked: 0)
        XCTAssertEqual(PhonePush.fitting(small), small)
    }

    func testCodexAlwaysIsWarnedInTheAppsOnly() {
        let codex = ProgramStatus(state: "blocked", kind: "permission", prompt: "a1",
                                  options: ["Yes, proceed (y)", "Yes, and don't ask again for commands that start with `touch x` (p)",
                                            "No, and tell Codex what to do differently (esc)"])
        XCTAssertEqual(codex.alwaysWarning(2, agent: "codex"), ProgramStatus.codexRulesWarning)
        XCTAssertEqual(codex.alwaysWarning(2, agent: nil), ProgramStatus.codexRulesWarning, "the menu names Codex")
        XCTAssertNil(codex.alwaysWarning(1, agent: "codex"))
        XCTAssertNil(PhonePush.alwaysOption(codex.options!, program: .codex), "never in a notification")
        XCTAssertNil(PhonePush.alwaysOption(codex.options!, program: .ssh), "nor where the Mac can't tell it is Codex")
        XCTAssertNil(PhonePush.alwaysOption(codex.options!, program: .shell))
        let claude = ProgramStatus(state: "blocked", kind: "permission", prompt: "a2",
                                   options: ["Yes", "Yes, and don’t ask again for git commands in /repo", "No"])
        XCTAssertNil(claude.alwaysWarning(2, agent: "claude"))
    }

    func testAToastAnswersOnlyThePromptItWasDrawnFor() {
        let b = ProgramStatus(state: "blocked", kind: "permission", prompt: "bbb", options: ["Yes", "No"])
        XCTAssertNil(ProgramStatus.answering(b, prompt: "aaa", hash: nil), "A's toast, B on screen: open the pane")
        XCTAssertNil(ProgramStatus.answering(b, prompt: nil, hash: nil), "nothing captured: open the pane")
        XCTAssertNil(ProgramStatus.answering(b, prompt: nil, hash: "6a7b8399c1ed"), "a hash without its prompt")
        XCTAssertEqual(ProgramStatus.answering(b, prompt: "bbb", hash: nil)?.hash, "6a7b8399c1ed")
        let captured = ProgramStatus.answering(b, prompt: "aaa", hash: "abcdefabcdef")
        XCTAssertEqual(captured?.prompt, "aaa", "a captured prompt and hash go as they are: the daemon finds them stale")
        XCTAssertEqual(captured?.hash, "abcdefabcdef")
        XCTAssertNil(ProgramStatus.answering(ProgramStatus(state: "blocked", kind: "permission", prompt: "bbb"), prompt: "bbb", hash: nil), "menu not confirmed")
    }

    func testMacNotificationsAnswerOnlyAConfirmedMenu() {
        XCTAssertNil(Attention.category(prompt: "a1", hash: nil, always: nil), "no menu yet: it only opens")
        XCTAssertNil(Attention.category(prompt: nil, hash: "6a7b8399c1ed", always: nil))
        XCTAssertEqual(Attention.category(prompt: "a1", hash: "6a7b8399c1ed", always: nil), "permission")
        XCTAssertEqual(Attention.category(prompt: "a1", hash: "6a7b8399c1ed", always: 2), "permission-always")
        let run = ProgramStatus(state: "blocked", kind: "permission", title: "Run a command", msg: "Deploy",
                                prompt: "a1", detail: "a\nb\nc\nd\ne")
        XCTAssertEqual(Attention.text(run), "a\nb\nc\nd\n…\nDeploy")
        XCTAssertEqual(Attention.text(ProgramStatus(state: "blocked", kind: "permission", msg: "Why")), "Why")
    }

    func testMacNotificationAnswersAskToUnlock() {
        let categories = Dictionary(uniqueKeysWithValues: Attention.categories.map { ($0.identifier, $0) })
        XCTAssertEqual(categories[Attention.permission]?.actions.map(\.identifier), ["yes", "no", "show"])
        XCTAssertEqual(categories[Attention.permissionAlways]?.actions.map(\.identifier), ["yes", "always", "no", "show"])
        for category in categories.values {
            for action in category.actions {
                XCTAssertEqual(action.options.contains(.authenticationRequired), action.identifier != "show", "\(category.identifier) \(action.identifier)")
            }
        }
    }

    /// The iPhone's compact row: inline only a plain Yes and the No option; the command on one line, masked.
    func testCompactRowAnswersOnlyAPlainYesAndNo() {
        let claude = ["Yes", "Yes, and don’t ask again for git push commands", "No, and tell Claude what to do differently (esc)"]
        XCTAssertTrue(ProgramStatus.plainYes(claude))
        XCTAssertEqual(ProgramStatus.noOption(claude), 3)
        XCTAssertFalse(ProgramStatus.plainYes(["Yes, and use auto mode", "Yes, manually approve edits", "No, keep planning"]))
        XCTAssertFalse(ProgramStatus.plainYes(["Yes, and don't ask again for this command", "No"]), "an 'always' option 1")
        XCTAssertFalse(ProgramStatus.plainYes(["Update now", "Skip", "Skip until next version"]), "Codex's update menu")
        XCTAssertNil(ProgramStatus.noOption(["Update now", "Skip"]))
        XCTAssertFalse(ProgramStatus.plainYes([]))
    }

    func testCompactRowLine() {
        func line(_ title: String?, _ detail: String?) -> String {
            ProgramStatus(state: "blocked", kind: "permission", title: title, detail: detail).oneLine
        }
        XCTAssertEqual(line("Run a command", "git push origin main"), "$ git push origin main")
        XCTAssertEqual(line("Run a command", "pnpm test\n  && pnpm lint"), "$ pnpm test && pnpm lint")
        XCTAssertEqual(line("Run a command", "curl -H 'Authorization: Bearer abc123' https://x.dev"), "$ curl -H 'Authorization: •••' https://x.dev")
        XCTAssertEqual(line("Edit deploy.yml", "/p/deploy.yml\nsecret: hunter2"), "✎ deploy.yml", "an edit shows only its file")
        XCTAssertEqual(line("Fetch docs.example.com", "https://docs.example.com/a?token=xyz"), "↗ docs.example.com")
        XCTAssertEqual(line("Use github · create_issue", #"{"title":"x"}"#), "Use github · create_issue")
        XCTAssertEqual(line(nil, nil), "Needs approval")
    }

    /// The chat's card gets the prompt, what it wants, the command and its menu; Codex's "always" its warning.
    func testChatCardGetsThePrompt() {
        var m = PaneMeta()
        m.shown = "claude"
        XCTAssertNil(ChatAgent.permission(m, agent: "claude"))
        m.setStatus("claude", ProgramStatus(state: "blocked", kind: "permission", title: "Run a command", msg: "Push it", prompt: "a1", detail: "git push"))
        XCTAssertEqual(ChatAgent.permission(m, agent: "claude"), ChatPermission(prompt: "a1", title: "Run a command", detail: "git push"), "menu not confirmed yet")
        let codex = ["Yes, proceed (y)", "Yes, and don't ask again for commands that start with `git push` (p)", "No, and tell Codex what to do differently (esc)"]
        m.setStatus("claude", ProgramStatus(state: "blocked", kind: "permission", title: "Run a command", prompt: "a1", detail: "git push", options: codex))
        XCTAssertEqual(ChatAgent.permission(m, agent: "codex"),
                       ChatPermission(prompt: "a1", title: "Run a command", detail: "git push", options: codex, warnings: [2: ProgramStatus.codexRulesWarning]))
        m.setStatus("claude", ProgramStatus(state: "working"))
        XCTAssertNil(ChatAgent.permission(m, agent: "codex"))
    }
}

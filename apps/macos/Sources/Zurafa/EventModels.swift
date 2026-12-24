import ImageIO
import UniformTypeIdentifiers
import AgentChat
import CryptoKit
import Foundation

struct ProgramStatus: Codable, Equatable {
    var state: String
    var kind: String?
    var progress: Int?
    var app: String?
    var title: String?
    var msg: String?
    /// A permission prompt's id, made fresh for each prompt; answers name it.
    var prompt: String?
    /// What the prompt asks to do: the command, file or address.
    var detail: String?
    /// The prompt's menu, while it is on screen.
    var options: [String]?
    /// How far the watcher has confirmed the menu in the pane's output.
    var seen: UInt64?
    /// The option, from 1, that the menu's marker is on.
    var cursor: Int?
}

extension ProgramStatus {
    /// What an answer names the menu by, so its labels never travel: the first 12 hex digits of
    /// sha256 over the labels joined by newlines, as the daemon computes it.
    var optionsHash: String? { options.map(Self.hash) }
    static func hash(_ labels: [String]) -> String {
        SHA256.hash(data: Data(labels.joined(separator: "\n").utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }
    /// A permission prompt whose menu is on screen now, so its options can be answered.
    var answerable: Bool { state == "blocked" && kind == "permission" && prompt != nil && options?.isEmpty == false }

    /// The option, from 1, that says "Yes, always allow this": a Yes that keeps allowing ("always",
    /// "don't ask again"), never the one that switches to auto mode.
    static func alwaysOption(_ labels: [String]) -> Int? {
        labels.firstIndex { label in
            let l = label.lowercased().replacingOccurrences(of: "’", with: "'")
            return l.hasPrefix("yes, and") && !l.contains("auto mode") && (l.contains("always") || l.contains("don't ask again"))
        }.map { $0 + 1 }
    }

    /// What an answer names: the prompt a toast, notification or card was drawn for, with its menu's
    /// hash, taken from `record` (the pane's now) only while that is still the prompt's. nil: open the
    /// pane, never answer another prompt.
    static func answering(_ record: ProgramStatus?, prompt: String?, hash: String?) -> (prompt: String, hash: String)? {
        guard let prompt, let hash = hash ?? (record?.prompt == prompt ? record?.optionsHash : nil) else { return nil }
        return (prompt, hash)
    }

    static let codexRulesWarning = "Adds a rule to your global Codex rules: Codex won't ask again in any project."

    /// What an in-app card says under option `n`: Codex's "don't ask again" writes the user's global
    /// Codex rules, so it is offered only there, with this. `agent` is the pane's agent when known;
    /// Codex's menu names Codex too.
    func alwaysWarning(_ n: Int, agent: String?) -> String? {
        guard let labels = options, Self.alwaysOption(labels) == n,
              agent == "codex" || labels.contains(where: { $0.contains("Codex") }) else { return nil }
        return Self.codexRulesWarning
    }

    /// Option 1 says Yes, not "always" or auto mode: the one Yes a list row or ⌘↩ may answer.
    static func plainYes(_ labels: [String]) -> Bool {
        guard let first = labels.first else { return false }
        return first.lowercased().hasPrefix("yes") && !first.localizedCaseInsensitiveContains("auto mode") && alwaysOption(labels) != 1
    }

    /// The No a list row may answer: the last option that starts with "No", from 1; nil when none does.
    static func noOption(_ labels: [String]) -> Int? {
        labels.lastIndex { $0.lowercased().hasPrefix("no") }.map { $0 + 1 }
    }

    /// The prompt on one line, for a list read at a glance, secrets masked: "$ command", "✎ file" for an edit,
    /// "↗ host" for a fetch, else what it wants.
    var oneLine: String {
        let title = self.title ?? "Needs approval"
        if title.hasPrefix("Edit ") { return "✎ " + title.dropFirst(5) }
        if title.hasPrefix("Fetch ") { return "↗ " + title.dropFirst(6) }
        let command = (detail ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        return title == "Run a command" && !command.isEmpty ? "$ " + Secrets.mask(command) : Secrets.mask(title)
    }
}

/// Masking what looks like a secret in a command, a header, a URL or JSON: for pushes, the lock screen and the
/// iPhone's list rows. Foundation only, so the Mac and the iPhone share it.
enum Secrets {
    private static let masks: [(NSRegularExpression, String)] = [
        // JSON string values whose key says key, token, secret, password or auth (an MCP tool's input is JSON).
        (#"(?i)("(?:[^"\\]|\\.)*(?:key|token|secret|password|auth)(?:[^"\\]|\\.)*"\s*:\s*)"(?:[^"\\]|\\.)*""#, "$1\"•••\""),
        // Header values: Authorization, Cookie, and any header whose name says key, token, secret or auth.
        (#"(?i)\b((?:[a-z0-9-]*(?:key|token|secret|auth)[a-z0-9-]*|cookie|set-cookie)\s*:\s*)[^'"\n]+"#, "$1•••"),
        // user:pass@ in a URL.
        (#"(?i)\b([a-z][a-z0-9+.-]*://[^/\s:@]+):[^/\s@]+@"#, "$1:•••@"),
        // URL query values for keys that name a secret.
        (##"(?i)([?&][a-z0-9_.-]*(?:token|key|secret|password|sig|signature)=)[^&\s'"#]+"##, "$1•••"),
        // curl -u user:pass.
        (#"(?<=^|\s)(-u|--user)(\s+|=)([^\s:]+):\S+"#, "$1$2$3:•••"),
        // --password X, --token X (and =X).
        (#"(?<=^|\s)(--password|--token)(\s+|=)\S+"#, "$1$2•••"),
        // mysql's -pPASSWORD; -p alone (a port, a prompt) stays.
        (#"(?<=^|\s)-p[^\s=-]\S*"#, "-p•••"),
        // At a word's start, as the shell sets them: NAME_TOKEN=, NAME_KEY=, NAME_SECRET=, NAME_PASSWORD=, and bare TOKEN=, SECRET=, PASSWORD=.
        (#"(?i)(?<=^|[\s;(])((?:[a-z0-9_]*_)?(?:token|secret|password|passwd)|[a-z0-9_]*_key)=(?:"[^"]*"|'[^']*'|\S+)"#, "$1=•••"),
        // Known key formats, at 20 characters or more.
        (#"\b(?=[A-Za-z0-9_-]{20,})(?:sk-|ghp_|github_pat_|xox[a-z]-|AKIA)[A-Za-z0-9_-]+"#, "•••"),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }
    // shortcut: '/' ends a run, so paths stay readable; a base64 secret with '/' in it is masked only in its long pieces.
    private static let longRun = try! NSRegularExpression(pattern: #"[A-Za-z0-9+=_-]{32,}"#)

    /// `text` with what looks like a secret replaced by •••: best effort, before it goes to the relay or
    /// into a list read at a glance.
    static func mask(_ text: String) -> String {
        var out = text
        for (regex, template) in masks {
            out = regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: template)
        }
        // Long base64 or hex runs (- and _ count), with both letters and digits, as tokens have.
        for match in longRun.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed() {
            guard let range = Range(match.range, in: out) else { continue }
            let run = out[range]
            if run.contains(where: \.isLetter) && run.contains(where: \.isNumber) { out.replaceSubrange(range, with: "•••") }
        }
        return out
    }
}

struct StatusRecords: Codable {
    var records: [String: ProgramStatus]
    /// The id of the record that stands for the pane, as the daemon picks it.
    var shown: String?
    /// Goes up each time the pane's agent finishes a turn (its root record leaves working).
    var turn: Int?
    var shownRecord: ProgramStatus? { shown.flatMap { records[$0] } }
}
struct RemoteHost: Codable, Identifiable, Equatable {
    var id: String
    var label: String
    var hostname: String
    var user: String?
    var port: Int

    var destination: String { user.map { "\($0)@\(hostname)" } ?? hostname }
    var addressLabel: String { port == 22 ? hostname : "\(hostname):\(port)" }
    // shortcut: matches macOS's default shared VM subnet only; store a flag if users change it.
    var isLocalVM: Bool { hostname.hasPrefix("192.168.64.") }
    var isKali: Bool { isLocalVM && "\(label) \(hostname)".localizedCaseInsensitiveContains("kali") }
    var wire: JSONValue {
        .object(["id": .string(id), "label": .string(label), "hostname": .string(hostname),
                 "user": user.map(JSONValue.string) ?? .null, "port": .number(Double(port))])
    }
}
struct BlockSnapshot: Codable {
    var blockID: String
    var running: Bool
    var exitCode: Int?
    var statuses: StatusRecords
    var title: String?
    var pwd: String?
    var foreground: ForegroundProcess?
    /// The pane whose agent spawned this one; absent from older daemons.
    var parent: String?
    /// Milliseconds since the Unix epoch.
    var started: Double?
    /// The agent session the pane's agent reported; kept after the agent quits.
    var resume: AgentThread?
    enum CodingKeys: String, CodingKey { case blockID = "block_id", running, exitCode = "exit_code", statuses, title, pwd, foreground, parent, started, resume }
    /// The shell's folder as a path: `pwd` is its OSC 7 report, `file://host/path`.
    var folder: String? { pwd.map { URL(string: $0).flatMap { $0.isFileURL ? $0.path : nil } ?? $0 } }
}
/// A Claude Code session or Codex thread: what `zurafa-orch follow` takes.
struct AgentThread: Codable, Equatable {
    var agent: String
    var session: String
}
struct ForegroundProcess: Codable {
    var name: String
    var cwd: String
    var pid: UInt32
    var executable: String?
    var argv: [String]?
}
struct WindowSnapshot: Codable {
    var windowID: String
    var label: String
    var layout: Layout
    var selectedBlock: String
    var zoomedBlock: String?
    /// Panes over the layout; absent from older daemons.
    var floating: [FloatingPane]?
    enum CodingKeys: String, CodingKey { case windowID = "window_id", label, layout, selectedBlock = "selected_block", zoomedBlock = "zoomed_block", floating }
    /// Docked panes in layout order, then floating ones.
    var panes: [String] { layout.panes + (floating ?? []).map(\.blockID) }
}
/// A pane floating over its tab, its frame `[x, y, w, h]` in fractions of the tab.
struct FloatingPane: Codable, Equatable {
    var blockID: String
    var frame: [Double]
    enum CodingKeys: String, CodingKey { case blockID = "block_id", frame }
}
struct SessionSnapshot: Codable {
    var sessionID: String
    var label: String
    var remote: RemoteHost?
    var revision: UInt64
    var activeWindow: String?
    var windows: [WindowSnapshot]
    var blocks: [String: BlockSnapshot]
    /// Running panes in no tab; absent from older daemons.
    var hidden: [String]?
    enum CodingKeys: String, CodingKey { case sessionID = "session_id", label, remote, revision, activeWindow = "active_window", windows, blocks, hidden }
}
extension SessionSnapshot {
    /// A Zur's own workspace, which Show Zur Workspaces off folds into its Zur: on the Mac, `zur-NAME` (as zurafa-orch
    /// makes it), and NAME a Zur there in `list`. Until the list is read (nil), one labelled "zur: NAME" counts, so
    /// none flashes at launch. A `zur-` workspace an archived Zur left stays a workspace.
    func isZurWorkspace(in list: [Captain]?) -> Bool {
        guard remote == nil, sessionID.hasPrefix("zur-") else { return false }
        let name = sessionID.dropFirst(4)
        guard let list else { return label == "zur: \(name)" }
        return list.contains { $0.host == nil && $0.name == name }
    }
}
struct EventSnapshot: Codable {
    var protocolVersion: Int
    var instance: String
    var sequence: UInt64
    var sessions: [String: SessionSnapshot]
    enum CodingKeys: String, CodingKey { case protocolVersion = "protocol", instance, sequence, sessions }
}
struct EventEnvelope: Codable {
    var protocolVersion: Int
    var instance: String
    var sequence: UInt64
    var timestamp: UInt64
    var category: String
    var sessionID: String?
    var blockID: String?
    var type: String?
    var name: String?
    var payload: JSONValue
    enum CodingKeys: String, CodingKey { case protocolVersion = "protocol", instance, sequence, timestamp, category, sessionID = "session_id", blockID = "block_id", type, name, payload }
    var eventName: String { category == "terminal" ? "terminal.\(name ?? "")" : type ?? "" }
}

struct EventCursor {
    private(set) var instance: String?
    private(set) var sequence: UInt64 = 0

    mutating func establish(_ snapshot: EventSnapshot) {
        instance = snapshot.instance
        sequence = snapshot.sequence
    }

    mutating func accept(_ event: EventEnvelope) -> Bool {
        guard instance == event.instance, event.sequence == sequence + 1 else { return false }
        sequence = event.sequence
        return true
    }
}

// Zurs (zurafa-orch `captain list --json`; they were called Captains), shared with the phone, which reads
// them through `ui.orch`. A remote workspace's host has its own, read through that workspace.

struct CaptainNeed: Decodable, Hashable, Identifiable {
    let id: Int
    let kind: String
    let text: String
    let pane: String?
    let label: String?
    /// The Zur whose agent asked (`NAME`, or `NAME@HOST` for a member on another device): a team's requests wait with its lead.
    let zur: String?
    /// Set on a copy of a request mirrored from a member on another device (`zur` = `NAME@HOST`): its id there.
    let remoteID: Int?
    enum CodingKeys: String, CodingKey { case id, kind, text, pane, label, zur, remoteID = "remote_id" }
}

/// A request once: the Zur that holds it (answer it there) and the Zur in the list that asked.
struct ZurRequest: Hashable, Identifiable {
    let holder: Captain
    let need: CaptainNeed
    /// The Zur `need.zur` names (`NAME` on the holder's host, `NAME@HOST` by its host's name); the holder when unnamed or not listed.
    let asker: Captain
    var id: String { "\(holder.id)#\(need.id)" }
}

/// How a team is doing: its size, who needs you (blocked or asking, each once) and who works.
struct TeamSummary: Equatable {
    let total: Int, needsYou: Int, working: Int
    init(_ members: [(status: String, asks: Int)]) {
        total = members.count
        needsYou = members.filter { $0.status == "blocked" || $0.asks > 0 }.count
        working = members.filter { $0.status == "working" }.count
    }
}

/// Where a team member stands in the lead chat's team pill and its sheet, in the order the sheet lists them.
enum TeamGroup: Int, CaseIterable {
    case needsYou, failed, working, waiting, done

    init(status: String, asks: Int) {
        switch status {
        case _ where status == "blocked" || asks > 0: self = .needsYou
        case "error": self = .failed
        case "working", "starting": self = .working
        case "idle": self = .waiting
        default: self = .done
        }
    }

    var title: String { ["Needs you", "Failed", "Working", "Waiting", "Done"][rawValue] }
    /// The status whose colour its words wear.
    var status: String { ["blocked", "error", "working", "idle", "done"][rawValue] }

    /// The pill's words: "1 needs you", "1 failed", "2 working", those that aren't 0; none at all says "all quiet".
    static func pill(_ groups: [TeamGroup]) -> [(group: TeamGroup, text: String)] {
        [(TeamGroup.needsYou, "needs you"), (.failed, "failed"), (.working, "working")].compactMap { g, word in
            let n = groups.filter { $0 == g }.count
            return n > 0 ? (g, "\(n) \(word)") : nil
        }
    }
}

/// One row of a lead's team in its pill's sheet: a Zur under it, or a crew member (`crew`) of `zur`.
struct TeamRow: Identifiable {
    let zur: Captain
    let crew: CaptainCrew?
    let group: TeamGroup
    var id: String { crew.map { "\(zur.id)/\($0.pane)" } ?? zur.id }
    var name: String { crew.map { $0.label.isEmpty ? $0.pane : $0.label } ?? zur.name }
    var status: String { crew?.status ?? zur.status }
    var message: String { crew?.message ?? zur.message }
    /// The pane that shows its chat, on the machine it runs on.
    var pane: String? { crew?.pane ?? zur.pane }

    /// `lead`'s own crew, then each Zur of `team` (everyone under it, in tree order) followed by its crew. `asks`: the
    /// requests a Zur asked, which put it under "Needs you". The lead itself is no row: its chat is the one open.
    static func rows(lead: Captain, team: [Captain], asks: (Captain) -> Int) -> [TeamRow] {
        let crew = { (z: Captain) in z.crew.map { TeamRow(zur: z, crew: $0, group: TeamGroup(status: $0.status, asks: 0)) } }
        return crew(lead) + team.flatMap { [TeamRow(zur: $0, crew: nil, group: TeamGroup(status: $0.status, asks: asks($0)))] + crew($0) }
    }
}

/// What the lead's machine last saw of a member on another device.
struct RemoteMemberSeen: Decodable, Hashable {
    let status: String?
    let message: String?
    let reachable: Bool?
    let error: String?
}

struct CaptainCrew: Decodable, Hashable, Identifiable {
    let pane: String
    let label: String
    let status: String
    let message: String
    /// Its agent and chat, once it reported one (nil from an older zurafa-orch): how a tab attached to a
    /// remote crew member's pane is found again.
    var agent: String?
    var session: String?
    var id: String { pane }
}

struct CaptainWake: Decodable, Hashable {
    let when: String
    let text: String
}

/// A picture as a Zur keeps it: the middle square at 128 px, JPEG, in base64; small enough to ride in its list.
func zurPicture(_ image: CGImage) -> String? {
    let side = min(image.width, image.height)
    guard side > 0, let square = image.cropping(to: CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2, width: side, height: side)),
          let ctx = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    ctx.interpolationQuality = .high
    ctx.draw(square, in: CGRect(x: 0, y: 0, width: 128, height: 128))
    let data = NSMutableData()
    guard let small = ctx.makeImage(), let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, small, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
    return CGImageDestinationFinalize(dest) ? (data as Data).base64EncodedString() : nil
}

/// The host a remote Zur runs on, and the workspace of ours that reaches it.
struct ZurHost: Decodable, Hashable {
    let id: String
    let name: String
    let session: String
}

/// One Zur, as `zurafa-orch captain list --json` gives it.
struct Captain: Decodable, Hashable, Identifiable {
    let name: String
    let agent: String
    let cwd: String
    let dir: String
    /// Its pane, on the machine it runs on.
    let pane: String?
    /// Its chat's session id, once its agent reported one: how a remote Zur's pane is found here.
    let session: String?
    /// The Zur's pane status (idle, working, blocked, ...), or "closed".
    let status: String
    let message: String
    let digest: String
    let crew: [CaptainCrew]
    let needs: [CaptainNeed]?
    let wake: [CaptainWake]?
    /// Its picture: a small image in base64.
    let avatar: String?
    /// The pixel avatar picked for it (`captain pixel`); nil wears the one its name gives.
    let pixelPick: PixelPick?
    /// The Zur on its machine that leads it.
    let lead: String?
    /// Members on other devices it leads, `NAME@HOST`, and how they were when last looked at.
    let remoteMembers: [String]?
    let remoteSeen: [String: RemoteMemberSeen]?
    /// Set by the app: nil on this machine, else the remote host it was read from.
    var host: ZurHost?
    var id: String { host.map { "\(name)@\($0.id)" } ?? name }
    enum CodingKeys: String, CodingKey {
        case name, agent, cwd, dir, pane, session, status, message, digest, crew, needs, wake, avatar, lead
        case remoteMembers = "remote_members", remoteSeen = "remote_seen", pixelPick = "pixel"
    }
    struct PixelPick: Decodable, Hashable { let avatar: String, color: String }
    var openNeeds: [CaptainNeed] { needs ?? [] }
    var picture: Data? { avatar.flatMap { Data(base64Encoded: $0) } }
    /// Its pixel avatar: the one picked for it, else one from its name, so it is the same on every device.
    /// It sits at its picture's corner, stands in for a missing picture, and perches on a prompt that tags it.
    var pixel: (avatar: String, color: String) { pixelPick.map { ($0.avatar, $0.color) } ?? Self.pixel(name) }
    static func pixel(_ name: String) -> (avatar: String, color: String) {
        let h = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFFFF }
        return (PixelAvatar.byName[h % PixelAvatar.byName.count].id, PixelAvatar.colors[(h / 7) % PixelAvatar.colors.count].id)
    }

    /// Every open request in `list` once. A copy mirrored from a member whose host is read here is left out: that
    /// member holds the original, since its lead's folder isn't on its host.
    static func requests(in list: [Captain]) -> [ZurRequest] {
        list.flatMap { holder in
            holder.openNeeds.compactMap { need -> ZurRequest? in
                let asker = need.zur.flatMap { spec -> Captain? in
                    guard let at = spec.firstIndex(of: "@") else { return list.first { $0.name == spec && $0.host == holder.host } }
                    let name = String(spec[..<at]), host = String(spec[spec.index(after: at)...])
                    return list.first { $0.name == name && $0.host?.name == host }
                }
                if need.remoteID != nil, need.zur?.contains("@") == true, asker != nil { return nil }
                return ZurRequest(holder: holder, need: need, asker: asker ?? holder)
            }
        }
    }

    /// A name the user typed, as a Zur name: lowercase letters, digits, - and _.
    static func slug(_ name: String) -> String {
        let words = name.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            .components(separatedBy: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_").inverted).filter { !$0.isEmpty }
        return String(words.joined(separator: "-").drop { $0 == "_" }.prefix(40))
    }
}

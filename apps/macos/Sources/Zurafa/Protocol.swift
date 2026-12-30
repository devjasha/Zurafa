import AgentChat
import Foundation

/// Every protocol message in one flat shape (docs/ipc-protocol.md); nil fields are left out on the wire.
struct Msg: Codable {
    var type: String
    var id: Int?
    var `protocol`: Int?
    var cols: Int?
    var rows: Int?
    var cwd: String?
    var command: [String]?
    var terminal: String?
    var data: Data? // base64, the default Data strategy of JSONEncoder and JSONDecoder
    var code: Int?
    var state: String?
    var message: String?
    var snapshot: EventSnapshot?
    var hosts: [RemoteHost]?
    var event: EventEnvelope?
    var subscription: String?
    var instance: String?
    var after_sequence: UInt64?
    var missed: UInt64?
    var end: UInt64? // output byte offset, so a replay and live output can be merged
    var since: UInt64? // attach: only the output after this offset
    var gap: Bool? // attach: `since` was no longer buffered, so `data` is the whole buffer
    var mine: Bool? // size: this connection is the one sizing the terminal; others show its grid as-is
    // hello_ok and server.status
    var stale: Bool?
    var pid: Int32?
    var started_at: Double?
    var tailscale: TailscaleDevice? // server.status: the app's own Tailscale device, nil while off
    var appearance: MacAppearance? // ui.appearance and its broadcast
    var devices: [PushDevice]? // push.list
    var phone_open: Bool? // push.list: the iPhone app is open (ui.present); older daemons leave it out
    var path: String? // ui.paste_image: where the Mac saved the phone's image
    var lines: [String]? // ui.chat: `zurafa-orch follow` lines of a pane's chat
    var next: Int? // ui.chat: the index to read from next
    var first: Int? // ui.chat: the index of its first line; older daemons leave it out and read from `from`
    var busy: Bool? // ui.chat for block "hermes": a Hermes run is streaming
    var name: String? // ui.chat for block "hermes", ui.hermes.config: what the user calls their Hermes
    var avatar: String? // the same two: its PixelAvatar id, and that avatar's color id
    var color: String?
    var chat: String? // ui.chat for block "hermes", ui.hermes.send, ui.hermes.new: which Hermes chat
    var chats: [HermesChatTab]? // ui.chat for block "hermes": every chat, newest first
    var working: [String]? // ui.hermes.state and the `hermes` event: the chats Hermes is answering in
    var done: HermesDone? // the `hermes` event when a run ended
    // ui.hermes.config
    var url: String?
    var hasKey: Bool?
    var connected: Bool?
    var error: String?
    var keychain: String? // ui.hermes.config, ui.hermes.state: why the Keychain failed and what to do, e.g. allow Zurafa in it
    var hidden: [String]? // ui.hermes.state and the `hermes` event: Hermes sessions closed on the Mac, which the iPhone hides too
    var jobs: [JSONValue]? // ui.hermes.jobs: Hermes' scheduled tasks as Hermes gives them (HermesTasks.jobs reads them)
    var runs: [JSONValue]? // ui.hermes.jobs: its latest runs, cron sessions (HermesTasks.runs)
    var version: String? // ui.hermes.jobs: Hermes' version from its /health
    var key: String? // ui.hermes.export only, which only a device over Tailscale gets: straight into its Keychain
    // ui.hermes.control: Hermes' MCP access to Zurafa, its token; `url` is its endpoint
    var enabled: Bool?
    var token: String?
    var out: String? // ui.orch: what zurafa-orch printed
    // ui.action, which the daemon sends the Mac app for an agent, and the app's ui.action.result
    var call: Int?
    var action: String?
    var args: [String: JSONValue]?
    var ok: Bool?
    var theme: String? // ui.theme: a phone's theme pick; "" is the default
}

/// One Hermes chat, a tab in the chat panel.
/// A chat's `follow` lines read so far through the daemon (`ui.chat.read`): its last lines first, then
/// new ones as they come and older pages as asked.
struct ChatPages: Equatable {
    /// The lines read, oldest first; `first` is the index of the first, `next` the one to read on from.
    private(set) var lines: [String] = []
    private(set) var first = 0
    private(set) var next = 0
    private var read = false
    /// An older page came back empty: nothing older is left.
    private var top = false
    static let tail = 60

    /// Older lines may be left to read, with `before: first`.
    var hasEarlier: Bool { !top && first > 0 }

    /// The read to send next: the last `tail` lines first, then on from `next`.
    var query: [String: JSONValue] { read ? ["from": .number(Double(next))] : ["from": .number(0), "tail": .number(Double(Self.tail))] }

    /// Takes the reply to `query`. True when the chat starts over from `lines` (the first read, a
    /// restarted daemon counting from 0 again, or skipped lines); else the reply's lines go on the end.
    mutating func take(_ new: [String], first: Int?, next: Int?) -> Bool {
        let end = next ?? self.next + new.count
        // An older daemon sends no `first`: its lines go on from `next`, or start at 0 once it restarted.
        let from = first ?? (read && end >= self.next ? self.next : 0)
        if read, from == self.next, end >= self.next {
            lines += new
            self.next = end
            return false
        }
        (lines, self.first, self.next, read, top) = (new, from, end, true, false)
        return true
    }

    /// Takes the reply to `before: first`. True when its lines went in at the start; a page that
    /// doesn't end where `lines` start (the chat started over meanwhile, an older daemon) is dropped.
    mutating func prepend(_ old: [String], first: Int?) -> Bool {
        guard let first, first + old.count == self.first else { return false }
        if old.isEmpty { top = true } else { (lines, self.first) = (old + lines, first) }
        return true
    }
}

struct HermesChatTab: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var busy: Bool
}

/// A Hermes run that ended, from the `hermes` event: what a notification says.
struct HermesDone: Codable, Equatable {
    var chat: String
    var title: String
    var text: String // the answer's start
    var failed: Bool
}

/// Zurafa's own Tailscale device (`zurafa-tailscale`), as `server.status` reports it.
struct TailscaleDevice: Codable, Equatable {
    var state: String // Starting, NeedsLogin, Running, Stopped, …
    var auth_url: String?
    var login: String? // the device's owner; nil when tagged
    var name: String? // e.g. my-mac-zurafa.tail1234.ts.net
    var tags: [String]?
    var cert: Bool?
    var cert_error: String?
    var error: String?
}

/// A phone that wants agent notifications, registered with `push.register`.
struct PushDevice: Codable {
    var token: String // APNs device token, hex
    var sandbox: Bool // development builds go through Apple's sandbox
    var name: String
    var start_token: String? // ActivityKit push-to-start token
    var activity_token: String? // the running Live Activity's push token
}

/// The Mac's look with its theme resolved for both appearances, so the phone draws exactly what the Mac draws.
struct MacAppearance: Codable, Equatable {
    struct Colors: Codable, Equatable {
        var background: UInt32
        var foreground: UInt32
        var accent: UInt32
        var cursor: UInt32
        var selection: UInt32?
        var palette: [UInt32] // the 16 ANSI colors
    }
    var mode: String // system, light or dark
    var light: Colors
    var dark: Colors
    var animation: UInt32? // the chat's animation color; nil keeps the star's colors
    var theme: String? // the theme's name; nil is the default
    var themes: [String]? // every name a phone may pick; nil from an older Mac app
}

struct DaemonError: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

/// Splits a byte stream into frames: 4-byte big-endian length, then the body.
struct FrameDecoder {
    static let max = 16 << 20
    private var buf = Data()

    static func frame(_ body: Data) -> Data {
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) } + body
    }

    /// Appends bytes and returns every frame body they complete.
    mutating func push(_ bytes: Data) throws -> [Data] {
        buf.append(bytes)
        var out: [Data] = []
        while buf.count >= 4 {
            let n = buf.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard n <= Self.max else { throw DaemonError("frame too large") }
            guard buf.count >= 4 + n else { break }
            out.append(Data(buf.dropFirst(4).prefix(n)))
            buf = Data(buf.dropFirst(4 + n))
        }
        return out
    }
}

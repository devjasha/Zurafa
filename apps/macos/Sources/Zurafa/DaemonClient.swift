import AgentChat
import Combine
import Foundation
import Network

/// The app's single connection to zurafa-daemon. All state lives on the main actor.
@MainActor final class DaemonClient: ObservableObject {
    static let shared = DaemonClient()
    static let socket = ProcessInfo.processInfo.environment["ZURAFA_SOCKET"]
        ?? NSHomeDirectory() + "/Library/Application Support/\(applicationSupportName)/daemon.sock"

    private static var applicationSupportName: String {
        Bundle.main.object(forInfoDictionaryKey: "ZURAFAApplicationSupportName") as? String ?? "Zurafa"
    }

    /// True when the daemon is unreachable; the top bar shows a Reconnect banner.
    @Published private(set) var down = false
    /// The daemon runs older code than this app: an update replaced it on disk, or it predates
    /// the `stale` field. It keeps running until it is restarted.
    @Published private(set) var stale = false
    var onDisconnect: () -> Void = {}
    /// Every (re)connect: the daemon sends a new connection no terminal output until it attaches.
    var onConnect: () -> Void = {}
    var onSnapshot: (EventSnapshot) -> Void = { _ in }
    var onEvent: (EventEnvelope) -> Void = { _ in }
    var onOutput: (String, Data, UInt64?) -> Void = { _, _, _ in }
    /// A terminal's real grid, and whether this app is the one sizing it.
    var onSize: (String, Int, Int, Bool) -> Void = { _, _, _, _ in }
    /// A `ui.action` an agent asked for; answer it with `ui.action.result`.
    var onAction: (Msg) -> Void = { _ in }
    /// A phone picked the theme.
    var onTheme: (String) -> Void = { _ in }
    /// Hermes' state: which chats it is answering in, and a run that ended.
    var onHermes: (Msg) -> Void = { _ in }

    private var conn: NWConnection?
    private var live = false // hello_ok received on `conn`
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<Msg, Error>] = [:]
    private var ready: Task<Void, Error>?
    private var cursor = EventCursor()
    private var resyncing = false

    /// Connects, launching the daemon if nobody answers. Also the Reconnect action.
    func start() {
        if ready != nil && !down { return }
        down = false
        ready = Task {
            do {
                if (try? await connect()) != nil { return }
                try launch()
                for _ in 0..<20 {
                    try await Task.sleep(for: .milliseconds(100))
                    if (try? await connect()) != nil { return }
                }
                throw DaemonError("zurafa-daemon did not answer at \(Self.socket)")
            } catch {
                down = true
                throw error
            }
        }
    }

    func request(_ m: Msg) async throws -> Msg {
        try await ready?.value
        guard live, let c = conn else { throw DaemonError("daemon not connected") }
        return try await call(m, on: c)
    }

    func request(_ object: [String: JSONValue]) async throws -> Msg {
        try await ready?.value
        guard live, let c = conn else { throw DaemonError("daemon not connected") }
        return try await call(try JSONEncoder().encode(object), on: c)
    }

    func snapshot() async throws -> EventSnapshot {
        guard let s = try await request(["type": .string("events.snapshot")]).snapshot else {
            throw DaemonError("snapshot reply missing state")
        }
        return s
    }

    /// Fire-and-forget; dropped while disconnected.
    func send(_ m: Msg) {
        if live, let c = conn { write(m, on: c) }
    }

    private func connect() async throws {
        let c = NWConnection(to: .unix(path: Self.socket), using: .tcp)
        conn = c
        c.stateUpdateHandler = { [weak self] s in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                switch s {
                case .waiting, .failed, .cancelled: self?.drop(c)
                default: break
                }
            } }
        }
        c.start(queue: Self.io)
        receive(c)
        let hello = try await call(Msg(type: "hello", protocol: 2), on: c)
        guard hello.type == "hello_ok", hello.protocol == 2 else { throw DaemonError("daemon requires protocol 2") }
        stale = hello.stale ?? true
        guard let snapshot = try await call(try JSONEncoder().encode(["type": JSONValue.string("events.subscribe_all"), "subscription": .string("app")]), on: c).snapshot else {
            throw DaemonError("subscription reply missing snapshot")
        }
        accept(snapshot)
        live = true
        down = false
        onConnect()
    }

    private func call(_ m: Msg, on c: NWConnection) async throws -> Msg {
        try await call(JSONEncoder().encode(m), on: c)
    }

    private func call(_ body: Data, on c: NWConnection) async throws -> Msg {
        guard conn === c else { throw DaemonError("daemon not connected") }
        let id = nextID
        nextID += 1
        guard var object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw DaemonError("invalid request") }
        object["id"] = id
        let data = try JSONSerialization.data(withJSONObject: object)
        return try await withCheckedThrowingContinuation { k in
            pending[id] = k
            c.send(content: FrameDecoder.frame(data), completion: .idempotent)
        }
    }

    private func write(_ m: Msg, on c: NWConnection) {
        // Msg only holds strings, numbers and Data, so encoding cannot fail
        c.send(content: FrameDecoder.frame(try! JSONEncoder().encode(m)), completion: .idempotent)
    }

    /// The socket's own queue: frames are split and decoded there, so the main thread only applies them.
    nonisolated private static let io = DispatchQueue(label: "dev.zurafa.daemon", qos: .userInteractive)

    private final class Reader: @unchecked Sendable {
        var frames = FrameDecoder()
        let json = JSONDecoder()
    }

    nonisolated private func receive(_ c: NWConnection, _ reader: Reader = Reader()) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, err in
            let messages = Result { try reader.frames.push(data ?? Data()).map { try reader.json.decode(Msg.self, from: $0) } }
            let ok = (try? messages.get()) != nil && !done && err == nil
            if ok { self?.receive(c, reader) }
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, self.conn === c else { return }
                guard let messages = try? messages.get() else { return self.drop(c) }
                messages.forEach(self.dispatch)
                if !ok { self.drop(c) }
            } }
        }
    }

    private func dispatch(_ m: Msg) {
        if let id = m.id, let k = pending.removeValue(forKey: id) {
            m.type == "error" ? k.resume(throwing: DaemonError(m.message ?? "daemon error")) : k.resume(returning: m)
        } else if m.type == "output", let t = m.terminal, let data = m.data {
            onOutput(t, data, m.end)
        } else if m.type == "size", let t = m.terminal, let cols = m.cols, let rows = m.rows {
            onSize(t, cols, rows, m.mine ?? true)
        } else if m.type == "events.event", let event = m.event {
            if !cursor.accept(event) { return resync() }
            onEvent(event)
        } else if m.type == "ui.action" {
            onAction(m)
        } else if m.type == "ui.theme", let theme = m.theme {
            onTheme(theme)
        } else if m.type == "hermes" {
            onHermes(m)
        } else if m.type == "events.gap" || m.type == "output.gap" {
            resync()
        }
    }

    private func accept(_ snapshot: EventSnapshot) {
        cursor.establish(snapshot)
        onSnapshot(snapshot)
    }

    private func resync() {
        guard !resyncing, live else { return }
        resyncing = true
        Task {
            defer { resyncing = false }
            do {
                guard let snapshot = try await request(["type": .string("events.resync"), "subscription": .string("app")]).snapshot else {
                    throw DaemonError("resync reply missing snapshot")
                }
                accept(snapshot)
            } catch { down = true; conn?.cancel() }
        }
    }

    private func drop(_ c: NWConnection) {
        guard conn === c else { return }
        let wasLive = live
        (conn, live) = (nil, false)
        c.cancel()
        let p = pending
        pending = [:]
        p.values.forEach { $0.resume(throwing: DaemonError("daemon disconnected")) }
        if wasLive {
            down = true
            onDisconnect()
            ready = nil
            start()
        }
    }

    /// Starts the daemon in its own session so it outlives the app (and a Ctrl-C in `swift run`).
    private func launch() throws {
        let path = ProcessInfo.processInfo.environment["ZURAFA_DAEMON"]
            ?? Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("zurafa-daemon").path
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var files: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&files)
        defer { posix_spawn_file_actions_destroy(&files) }
        for fd: Int32 in 0...2 { posix_spawn_file_actions_addopen(&files, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0) }
        let argv: [UnsafeMutablePointer<CChar>?] = [path, "--socket", Self.socket].map { (s: String) in strdup(s) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid = pid_t()
        let r = posix_spawn(&pid, path, &files, &attr, argv, environ)
        guard r == 0 else { throw DaemonError("cannot launch \(path): \(String(cString: strerror(r)))") }
        DispatchQueue.global().async { waitpid(pid, nil, 0) } // reap it if it dies while the app runs
    }
}

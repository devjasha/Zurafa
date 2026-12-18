import AppKit
@preconcurrency import UserNotifications

/// Tells you when an agent needs you, finishes or fails while you look elsewhere,
/// and counts the panes waiting on you on the Dock icon.
@MainActor final class Attention: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Attention()
    /// Called with the pane of a notification you click.
    var onOpen: (String) -> Void = { _ in }
    /// Called with the pane, the key to answer with (an option's number or "no"), and the prompt and
    /// menu hash the notification was posted for.
    var onAnswer: (String, String, String?, String?) -> Void = { _, _, _, _ in }
    private var authorized: Bool?

    /// Without a bundle (`swift run`), touching the notification center crashes.
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()
    }

    /// Set early, so clicking a notification that launched the app still reaches it.
    func start(onOpen: @escaping (String) -> Void, onAnswer: @escaping (String, String, String?, String?) -> Void) {
        self.onOpen = onOpen
        self.onAnswer = onAnswer
        center?.delegate = self
        center?.setNotificationCategories(Self.categories)
    }

    /// The permission prompts' buttons. Answering from the banner doesn't pull you into the app; Show does.
    /// Every answer asks to unlock the Mac first, as on the phone: it runs a command. Never auto mode from
    /// here: that needs the card's second press.
    nonisolated static var categories: Set<UNNotificationCategory> {
        let yes = UNNotificationAction(identifier: "yes", title: "Yes", options: .authenticationRequired)
        let always = UNNotificationAction(identifier: "always", title: "Yes, always allow this", options: .authenticationRequired)
        let no = UNNotificationAction(identifier: "no", title: "No", options: [.destructive, .authenticationRequired])
        let show = UNNotificationAction(identifier: "show", title: "Show", options: .foreground)
        return [UNNotificationCategory(identifier: permission, actions: [yes, no, show], intentIdentifiers: []),
                UNNotificationCategory(identifier: permissionAlways, actions: [yes, always, no, show], intentIdentifiers: [])]
    }

    nonisolated static let permission = "permission", permissionAlways = "permission-always"

    /// The buttons a notification gets: answers only with the prompt and its confirmed menu.
    nonisolated static func category(prompt: String?, hash: String?, always: Int?) -> String? {
        guard prompt != nil, hash != nil else { return nil }
        return always == nil ? permission : permissionAlways
    }

    struct PaneNote: Equatable { var name, title, subtitle, body: String }
    /// A pane notification's words: who (its Zur, the agent its status names, its program, the tab's given name), never
    /// how the Mac reaches it, and never the live terminal title, where shells put the running command, secrets and all.
    /// Windows' `Model.paneNote` keeps the same rule.
    nonisolated static func paneNote(_ m: PaneMeta, zur: String?, tab: Tab?, host: String?, session: String?) -> PaneNote {
        let app = AgentIcon.program(for: m.record?.app).flatMap { $0 == .shell ? nil : $0 }
        let program = m.program == .ssh || m.program == .shell ? nil : m.program
        let name = zur ?? app?.title ?? program?.title ?? tab?.name ?? "Terminal"
        let verb = m.status == "completed" ? "finished" : m.record?.state == "error" ? "failed" : "needs you"
        let subtitle = [host.map { "on \($0)" }, session, tab?.name].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return PaneNote(name: name, title: "\(name) \(verb)", subtitle: subtitle, body: m.statusMessage ?? "")
    }

    /// A permission prompt's notification text: what it asks to do (up to 4 lines), then the agent's reason.
    /// It stays on this Mac, so nothing is masked.
    nonisolated static func text(_ record: ProgramStatus) -> String {
        let detail = (record.detail ?? "").split(separator: "\n", omittingEmptySubsequences: false)
        let shown = detail.prefix(4).joined(separator: "\n") + (detail.count > 4 ? "\n…" : "")
        return [shown, record.msg ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func setBadge(_ count: Int) {
        NSApp.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
    }

    /// `prompt` and `hash` name the menu its buttons answer: without a hash it can only open the pane.
    /// `always` is the "Yes, always allow this" option's number, when one may be offered here.
    func notify(pane: String, title: String, subtitle: String, body: String, prompt: String? = nil, hash: String? = nil, always: Int? = nil) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.body = body
        // Its buttons answer only the prompt it was posted for.
        content.userInfo = ["pane": pane, "prompt": prompt ?? "", "hash": hash ?? "", "always": always.map(String.init) ?? ""].filter { !$0.value.isEmpty }
        if let category = Self.category(prompt: prompt, hash: hash, always: always) { content.categoryIdentifier = category }
        // One notification per pane: a newer status replaces the older one.
        let request = UNNotificationRequest(identifier: pane, content: content, trigger: nil)
        Task {
            if authorized == nil { authorized = (try? await center.requestAuthorization(options: [.alert, .badge])) ?? false }
            if authorized == true { try? await center.add(request) }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard let pane = info["pane"] as? String else { return }
        let action = response.actionIdentifier
        let key = ["yes": "1", "no": "no", "always": info["always"] as? String][action] ?? nil
        if let key {
            let (prompt, hash) = (info["prompt"] as? String, info["hash"] as? String)
            await MainActor.run { onAnswer(pane, key, prompt, hash) }
            return
        }
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
            onOpen(pane)
        }
    }
}

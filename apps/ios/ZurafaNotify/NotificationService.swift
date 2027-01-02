import UserNotifications

/// ZurafaNotify: Hermes' own notifications show their text unless muted or disconnected (HermesNotify). Every other
/// push passes unchanged.
final class NotificationService: UNNotificationServiceExtension {
    private var original: UNNotificationContent?
    private var handler: ((UNNotificationContent) -> Void)?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler handler: @escaping (UNNotificationContent) -> Void) {
        (self.handler, original) = (handler, request.content)
        let now = Date()
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent,
              let r = HermesNotify.shown(request.content.userInfo, muted: HermesNotify.muted(), connected: HermesNotify.connected(),
                                         urgent: HermesNotify.urgent(), now: now) else { return finish(request.content) }
        content.title = r.title
        content.subtitle = r.subtitle
        content.body = r.body
        content.categoryIdentifier = r.category
        content.interruptionLevel = ["passive": .passive, "time-sensitive": .timeSensitive][r.level] ?? .active
        if !r.sound { content.sound = nil }
        if r.level == "time-sensitive" { HermesNotify.noteUrgent(now: now) }
        finish(content)
    }

    /// Out of time: the relay's neutral fallback, never the text from `hermes`.
    override func serviceExtensionTimeWillExpire() {
        if let original { finish(original) }
    }

    private func finish(_ content: UNNotificationContent) {
        handler?(content)
        handler = nil
    }
}

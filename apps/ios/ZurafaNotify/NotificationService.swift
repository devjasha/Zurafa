import UserNotifications

/// ZurafaNotify: Hermes' own notifications show their text only for a task the user allowed (HermesNotify). Every other
/// push passes unchanged.
final class NotificationService: UNNotificationServiceExtension {
    private var original: UNNotificationContent?
    private var handler: ((UNNotificationContent) -> Void)?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler handler: @escaping (UNNotificationContent) -> Void) {
        (self.handler, original) = (handler, request.content)
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent,
              let r = HermesNotify.shown(request.content.userInfo, tasks: HermesNotify.tasks()) else { return finish(request.content) }
        content.title = r.shown.title
        content.subtitle = r.shown.subtitle
        content.body = r.shown.body
        content.categoryIdentifier = r.shown.category
        if let ask = r.unasked {
            HermesNotify.remember(ask)
            content.userInfo[HermesNotify.askKey] = Array(ask.prefix(2))
        }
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

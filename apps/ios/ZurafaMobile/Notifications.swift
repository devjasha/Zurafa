import ActivityKit
import UIKit
@preconcurrency import UserNotifications

/// Agent notifications from the Mac, pushed through the relay while the app is closed. Like the Mac's
/// banners: tap to open the pane; a permission prompt can be approved or denied from the banner.
final class Notifications: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ app: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // Unlocking first: approving runs a command on the Mac. Never auto mode from here: that needs the card's second tap.
        let yes = UNNotificationAction(identifier: "yes", title: "Yes", options: .authenticationRequired)
        let always = UNNotificationAction(identifier: "always", title: "Yes, always allow this", options: .authenticationRequired)
        let no = UNNotificationAction(identifier: "no", title: "No", options: [.destructive, .authenticationRequired])
        let open = UNNotificationAction(identifier: "open", title: "Open", options: .foreground)
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "permission", actions: [yes, no, open], intentIdentifiers: []),
            UNNotificationCategory(identifier: "permission-always", actions: [yes, always, no, open], intentIdentifiers: []),
        ])
        watchActivities()
        return true
    }

    /// Asks once, after the first connection to a Mac, when the notifications make sense.
    static func enable() {
        Task {
            guard (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) == true else { return }
            await UIApplication.shared.registerForRemoteNotifications()
        }
    }

    func application(_ app: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        Task { @MainActor in MacClient.shared.pushToken = token.hex }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // With the app open, the Mac's pushes stay quiet (it holds them back too, `MacClient.present`). Permission
        // prompts still show: inside a pane, nothing else on screen tells of another pane's prompt. Hermes' own
        // banner (MacClient.hermesChanged) is local and shows.
        guard notification.request.trigger is UNPushNotificationTrigger else { return [.banner, .list, .sound] }
        return notification.request.content.categoryIdentifier.hasPrefix("permission") ? [.banner, .list, .sound] : []
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard let pane = info["pane"] as? String else { return }
        // Option 1 is Yes on every menu; the push names the always option's number.
        let key = ["yes": "1", "no": "no", "always": (info["always"] as? Int).map(String.init)][response.actionIdentifier] ?? nil
        switch response.actionIdentifier {
        case "yes", "no", "always":
            // Only the prompt the push showed: without it, the pane opens instead.
            guard let key, let prompt = info["prompt"] as? String, let hash = info["hash"] as? String else { return await MainActor.run { MacClient.shared.openPane = pane } }
            await Self.answer(pane, key: key, prompt: prompt, hash: hash)
        case _ where pane.hasPrefix("hermes:"):
            await MainActor.run { MacClient.shared.openHermes(chat: String(pane.dropFirst(7))) }
        default:
            await MainActor.run { MacClient.shared.openPane = pane }
        }
    }

    /// From a notification's or the Live Activity's buttons: types only into the prompt and menu they showed.
    static func answer(_ pane: String, key: String, prompt: String, hash: String) async {
        let app = await UIApplication.shared
        // The answer needs a few seconds of connecting while the app may be in the background.
        let task = await app.beginBackgroundTask()
        await MacClient.shared.answerPermission(pane, key: key, prompt: prompt, hash: hash)
        await app.endBackgroundTask(task)
    }

    /// Hands the Mac the Live Activity's push tokens: one to start it (iOS 17.2+), one to update the running one.
    private func watchActivities() {
        typealias Agents = Activity<ZurafaAgentsAttributes>
        if #available(iOS 17.2, *) {
            Task { for await token in Agents.pushToStartTokenUpdates { await MainActor.run { MacClient.shared.startToken = token.hex } } }
        }
        // For screenshots without a Mac: `-sampleActivity FILE`, a ContentState as JSON, starts the Live Activity here, drawn by iOS.
        if let file = UserDefaults.standard.string(forKey: "sampleActivity") {
            Task {
                for old in Agents.activities { await old.end(nil, dismissalPolicy: .immediate) }
                do {
                    let state = try JSONDecoder().decode(ZurafaAgentsAttributes.ContentState.self, from: Data(contentsOf: URL(fileURLWithPath: file)))
                    _ = try Agents.request(attributes: .init(mac: "MacBook Pro"), content: .init(state: state, staleDate: nil))
                } catch { print("sampleActivity: \(error)") }
            }
        }
        #if DEBUG
        if let file = UserDefaults.standard.string(forKey: "sampleLive") { Task { await HermesHome.sampleLive(file) } }
        #endif
        Task {
            for activity in Agents.activities { watch(activity) }
            for await activity in Agents.activityUpdates {
                // One activity per phone: a newer one replaces the rest.
                for other in Agents.activities where other.id != activity.id { await other.end(nil, dismissalPolicy: .immediate) }
                watch(activity)
            }
        }
    }

    private func watch(_ activity: Activity<ZurafaAgentsAttributes>) {
        Task { for await token in activity.pushTokenUpdates { await MainActor.run { MacClient.shared.activityToken = token.hex } } }
        Task {
            for await state in activity.activityStateUpdates where state == .ended || state == .dismissed {
                // Only clear when no other activity took over the token.
                if !Activity<ZurafaAgentsAttributes>.activities.contains(where: { $0.id != activity.id && $0.activityState == .active }) {
                    await MainActor.run { MacClient.shared.activityToken = "" }
                }
                return
            }
        }
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

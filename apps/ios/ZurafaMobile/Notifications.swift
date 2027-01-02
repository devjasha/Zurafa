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
        // Hermes' own (HermesNotify): -r with a reply field, -s with a reminder in 10 minutes. Both act on this iPhone, the
        // reply goes to Hermes as a new chat (Self.reply).
        let reply = UNTextInputNotificationAction(identifier: "hermes-reply", title: "Antworten", options: .authenticationRequired,
                                                  textInputButtonTitle: "Senden", textInputPlaceholder: "Antwort an Hermes")
        let later = UNNotificationAction(identifier: "hermes-later", title: "In 10 Min. erinnern")
        let done = UNNotificationAction(identifier: "hermes-done", title: "Erledigt")
        // Opt-out: mutes the task from the Lock Screen, no unlocking (it only takes away), in the background.
        let mute = UNNotificationAction(identifier: "hermes-mute", title: "Aufgabe stummschalten", options: .destructive)
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "permission", actions: [yes, no, open], intentIdentifiers: []),
            UNNotificationCategory(identifier: "permission-always", actions: [yes, always, no, open], intentIdentifiers: []),
            UNNotificationCategory(identifier: "hermes", actions: [done, mute], intentIdentifiers: []),
            UNNotificationCategory(identifier: "hermes-r", actions: [reply, done, mute], intentIdentifiers: []),
            UNNotificationCategory(identifier: "hermes-s", actions: [later, done, mute], intentIdentifiers: []),
            UNNotificationCategory(identifier: "hermes-r-s", actions: [reply, later, done, mute], intentIdentifiers: []),
        ])
        watchActivities()
        // Once the Hermes-Verbindung was copied, keep the device token fresh to notice when it changes.
        if !HermesConnection.shared.copied.isEmpty { Self.enable() }
        return true
    }

    /// Asks once, after the first connection to a Mac, when the notifications make sense.
    static func enable() {
        #if DEBUG
        // Against the fake Hermes (`-hermesFake`): its alert would hold the simulator's shots.
        if HermesDirect.fake != nil { return }
        #endif
        Task {
            guard (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) == true else { return }
            await UIApplication.shared.registerForRemoteNotifications()
        }
    }

    /// A Hermes run ended while the app was away (HermesRuns): iOS woke the app for it.
    func application(_ app: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == HermesRuns.id else { return completionHandler() }
        HermesRuns.shared.finished = completionHandler
        _ = HermesRuns.shared.session // joins the system's session again; its events follow
    }

    func application(_ app: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        Task { @MainActor in
            MacClient.shared.pushToken = token.hex
            HermesConnection.shared.alertToken = token.hex
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // With the app open, the Mac's pushes stay quiet (it holds them back too, `MacClient.present`). Permission
        // prompts still show: inside a pane, nothing else on screen tells of another pane's prompt. Hermes' own
        // banner (MacClient.hermesChanged) is local and shows.
        guard notification.request.trigger is UNPushNotificationTrigger else { return [.banner, .list, .sound] }
        // Hermes' own come from Hermes, not the Mac: nothing on screen says them.
        if notification.request.content.categoryIdentifier.hasPrefix("hermes") { return [.banner, .list, .sound] }
        return notification.request.content.categoryIdentifier.hasPrefix("permission") ? [.banner, .list, .sound] : []
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let content = response.notification.request.content
        if content.categoryIdentifier.hasPrefix("hermes") { return await hermes(response) }
        let info = content.userInfo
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

    /// Hermes' own notification: a tap opens Hermes, never a link from the push; its buttons act on this iPhone.
    private func hermes(_ response: UNNotificationResponse) async {
        let request = response.notification.request
        switch response.actionIdentifier {
        case "hermes-reply":
            guard let text = (response as? UNTextInputNotificationResponse)?.userText.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
            await Self.reply(text, to: request.content)
        case "hermes-later":
            guard let again = request.content.mutableCopy() as? UNMutableNotificationContent else { return }
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 600, repeats: false)
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: request.identifier + "-later", content: again, trigger: trigger))
        case "hermes-done":
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [request.identifier])
        case "hermes-mute":
            await Self.mute(request.content.userInfo)
        case UNNotificationDismissActionIdentifier:
            break
        default:
            let info = request.content.userInfo
            await MainActor.run { Self.openHermes(info) }
        }
    }

    /// A tap on Hermes' own notification: the Hermes start screen (with the direct connection), and the chat.
    @MainActor static func openHermes(_ info: [AnyHashable: Any]) {
        HermesHome.shared.showHermes()
        MacClient.shared.openHermes(chat: nil)
    }

    /// "Aufgabe stummschalten": the task of this push into the mute list (App Group), its delivered notifications gone.
    static func mute(_ info: [AnyHashable: Any]) async {
        guard let task = HermesNotify.task(info) else { return }
        let app = await UIApplication.shared
        let bg = await app.beginBackgroundTask()
        await HermesHome.shared.mute(task)
        await app.endBackgroundTask(bg)
    }

    /// The reply field: a new Hermes chat "Antwort auf „<title>“" with the notification as context. When it can't be
    /// sent (no Hermes key here, no tailnet), the text stays as the Hermes draft and a notification says so: nothing is lost.
    static func reply(_ text: String, to content: UNNotificationContent) async {
        let title = content.subtitle.isEmpty ? content.title : content.subtitle
        let message = "Antwort auf „\(title)“" + (content.body.isEmpty ? "" : " (\(content.body))") + ":\n\(text)"
        let app = await UIApplication.shared
        let task = await app.beginBackgroundTask()
        do {
            let direct = await HermesDirect.shared
            // Returns once Hermes took it as a run, or it waits in the outbox for the next opening.
            _ = try await direct.send(chat: await direct.newChat(), text: message, images: [])
        } catch {
            await MainActor.run { UserDefaults.standard.set(message, forKey: "draft.hermes") }
            let note = UNMutableNotificationContent()
            note.title = "Antwort an Hermes konnte nicht gesendet werden"
            note.body = "Sie liegt als Entwurf im Hermes-Chat: \(error.localizedDescription)"
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "hermes-reply-failed", content: note, trigger: nil))
        }
        await app.endBackgroundTask(task)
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
            // Hermes' own, for the Hermes-Verbindung: Hermes starts its Live Activity through the relay with a handle of it.
            Task { for await token in Activity<HermesLiveAttributes>.pushToStartTokenUpdates { await MainActor.run { HermesConnection.shared.startToken = token.hex } } }
        }
        // One Hermes started without the user's approval: ended at once, with an "Allow?" card on the start screen.
        if UserDefaults.standard.string(forKey: "sampleLive") == nil {
            Task {
                for a in Activity<HermesLiveAttributes>.activities { await HermesHome.shared.checkPushed(a) }
                for await a in Activity<HermesLiveAttributes>.activityUpdates { await HermesHome.shared.checkPushed(a) }
            }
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

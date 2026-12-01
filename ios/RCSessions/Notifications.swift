import SwiftUI
import UserNotifications

/// Push notifications from the Mac helper: registration, presentation, and opening the chat.
@MainActor
final class NotificationsController: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationsController()
    weak var store: SessionStore?
    private(set) var deviceToken: String?

    #if DEBUG
    static let apnsEnvironment = "sandbox"       // development-signed builds
    #else
    static let apnsEnvironment = "production"
    #endif

    func start(store: SessionStore) {
        self.store = store
        UNUserNotificationCenter.current().delegate = self
    }

    /// Asks for permission (once) and registers with APNs; the token goes to the helper.
    func requestAndRegister() async {
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        guard granted else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }

    #if DEBUG
    /// UI tests: a local notification shaped like the Mac's push, to exercise showing and opening it.
    func scheduleTestNotification(sessionId: String, title: String, after seconds: Double) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = "test · finished"
        content.body = "Finished"
        content.sound = .default
        content.userInfo = ["sessionId": sessionId, "kind": "finished"]
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "rcs-test", content: content, trigger: trigger))
    }
    #endif

    func didRegister(token: Data) {
        deviceToken = token.map { String(format: "%02x", $0) }.joined()
        Task { await store?.sendDeviceRegistration() }
    }

    // Completion-handler forms on purpose: the async versions finish off the main thread, which
    // trips a UIKit assertion when a tap brings the app forward.

    // A banner even while the app is open, unless that chat is on screen.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let id = notification.request.content.userInfo["sessionId"] as? String
        DispatchQueue.main.async {
            let viewing = MainActor.assumeIsolated { NotificationsController.shared.store?.viewingSessionId }
            completionHandler(id != nil && id == viewing ? [] : [.banner, .sound, .list])
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let id = info["sessionId"] as? String
        let noteId = info["noteId"] as? String
        DispatchQueue.main.async {
            if let id { MainActor.assumeIsolated { NotificationsController.shared.store?.openFromNotification = id } }
            // Not about a chat (e.g. a reminder from another agent): open the Notifications list.
            else if let noteId { MainActor.assumeIsolated { NotificationsController.shared.store?.openNoteFromNotification = noteId } }
            completionHandler()
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in NotificationsController.shared.didRegister(token: deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        let message = error.localizedDescription.contains("aps-environment")
            ? "This build of the app can't receive notifications yet: push isn't enabled for its App ID (see the README)."
            : error.localizedDescription
        Task { @MainActor in NotificationsController.shared.store?.notificationError = message }
    }
}

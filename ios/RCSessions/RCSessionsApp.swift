import SwiftUI
import UserNotifications

@main
struct RCSessionsApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = SessionStore()
    @Environment(\.scenePhase) private var scenePhase

    @ViewBuilder private var root: some View {
        #if DEBUG
        if ProcessInfo.processInfo.environment["RCS_MARKDOWN_DEMO"] != nil {
            MarkdownDemoView()
        } else {
            ContentView()
        }
        #else
        ContentView()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            root
                .environment(store)
                .preferredColorScheme(.dark)
                .tint(Color(red: 0.85, green: 0.47, blue: 0.34))
                .onOpenURL { url in store.configure(from: url) }
                .task {
                    NotificationsController.shared.start(store: store)
                    if store.isConfigured { await store.setUpNotifications() }
                    #if DEBUG
                    let env = ProcessInfo.processInfo.environment
                    if let id = env["RCS_TEST_NOTIFY_SESSION"] {
                        NotificationsController.shared.scheduleTestNotification(sessionId: id, title: env["RCS_TEST_NOTIFY_TITLE"] ?? "Test", after: 15)
                    }
                    #endif
                }
                .onChange(of: scenePhase) { _, phase in
                    // The app icon badge shows how many chats finished that you haven't opened.
                    if phase != .active { UNUserNotificationCenter.current().setBadgeCount(store.unreadCount) }
                }
        }
    }
}

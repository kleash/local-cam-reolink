import SwiftUI
import UserNotifications

@main
struct NurseryApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @AppStorage("tab") private var tab = "live"

    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                LiveView().tabItem { Label("Live", systemImage: "video") }.tag("live")
                ActivityView().tabItem { Label("Activity", systemImage: "list.bullet") }.tag("activity")
                HistoryView().tabItem { Label("History", systemImage: "clock.arrow.circlepath") }.tag("history")
                SleepView().tabItem { Label("Sleep", systemImage: "moon.zzz") }.tag("sleep")
                SettingsView().tabItem { Label("Settings", systemImage: "gearshape") }.tag("settings")
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            if granted { DispatchQueue.main.async { application.registerForRemoteNotifications() } }
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        UserDefaults.standard.set(deviceToken.map { String(format: "%02x", $0) }.joined(), forKey: "pushToken")
        Task { try? await registerPhone() }  // runs on every launch, so a failure (Tailscale off) fixes itself next time
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("Push registration failed: \(error.localizedDescription)")
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        UserDefaults.standard.set("activity", forKey: "tab")  // tapping an alert opens the Activity list
    }
}

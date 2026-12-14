import Observa
import SwiftUI
import UserNotifications

@main
struct ExampleApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = Model.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                // observa-example://open?utm_source=… opens the app with a campaign.
                .onOpenURL { url in Observa.handleLink(url) }
        }
    }
}

final class Model: ObservableObject {
    static let shared = Model()
    @Published var push = "Notifications: not asked yet"
    @Published var stats = Observa.stats()
    /// The person's in-app inbox, kept up to date by Observa.
    @Published var inbox: [InAppMessage] = []
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let info = Bundle.main.infoDictionary ?? [:]
        let key = ProcessInfo.processInfo.environment["OBSERVA_KEY"] ?? info["ObservaKey"] as? String ?? ""
        var config = ObservaConfig(key: key, endpoint: info["ObservaEndpoint"] as? String ?? "http://localhost:8090")
        config.debug = true
        Observa.start(config)
        Observa.onMessagesChange { messages in Model.shared.inbox = messages }
        UNUserNotificationCenter.current().delegate = self
        demo(ProcessInfo.processInfo.environment["OBSERVA_DEMO"])
        return true
    }

    /// For a run without a person at the screen: `SIMCTL_CHILD_OBSERVA_DEMO=crash-swift xcrun simctl launch …`.
    private func demo(_ action: String?) {
        guard let action = action else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            switch action {
            case "track": Observa.track("demo.button_pressed", ["button": "demo"])
            case "identify": Observa.identify("ios-demo-user", traits: ["plan": "trial"])
            case "error": Observa.captureError(DemoError.notFound(id: 3), ["where": "demo"])
            case "crash-objc": _ = NSArray()[3]
            case "crash-swift": fatalError("The example crashed on purpose")
            default: break
            }
        }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Observa.setPushToken(deviceToken) { ok in
            DispatchQueue.main.async { Model.shared.push = ok ? "Notifications: on" : "Notifications: Observa didn't take the token" }
        }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        DispatchQueue.main.async { Model.shared.push = "Notifications: no token (\(error.localizedDescription))" }
    }

    /// Observa's quiet check that the app is still installed: nothing to do.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler done: @escaping (UIBackgroundFetchResult) -> Void) {
        done(.noData)
    }

    /// With the app on screen, show the notification anyway.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }

    /// A tap on a notification: Observa reports the open of its own and gives the link to open.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        if let link = Observa.notificationOpened(response.notification.request.content.userInfo) {
            DispatchQueue.main.async { Model.shared.push = "Opened from a notification: \(link)" }
        }
        done()
    }
}

struct ContentView: View {
    @EnvironmentObject private var model: Model

    var body: some View {
        NavigationView {
            List {
                Section {
                    Text("Queued \(model.stats.queued) · sent \(model.stats.sent) · rejected \(model.stats.rejected)")
                    Text(Observa.visitorHeader() ?? "starting…").font(.caption).foregroundColor(.secondary)
                    Text(model.push)
                }
                Section {
                    action("Track demo.button_pressed") {
                        Observa.track("demo.button_pressed", ["button": "track", "at": Date()])
                    }
                    action("Identify ios-demo-user") { Observa.identify("ios-demo-user", traits: ["plan": "trial"]) }
                    action("Consent to email") {
                        Observa.consent(["email": true], ConsentOptions(text: "Send me news by email", form: "example"))
                    }
                    action("Report a caught error") { Observa.captureError(DemoError.notFound(id: 3), ["where": "example"]) }
                    action("Turn on notifications") { askForNotifications() }
                    action("Crash the app (array index)") { _ = NSArray()[3] }
                    action("Crash the app (Swift)") { fatalError("The example crashed on purpose") }
                    action("Sign out (reset)") { Observa.reset() }
                    action("Send now") { Observa.flush() }
                    action("Refresh messages") { Observa.refreshMessages() }
                }
                Section(header: Text("Inbox (\(model.inbox.filter { !$0.read }.count) unread)")) {
                    if model.inbox.isEmpty { Text("Empty.").foregroundColor(.secondary) }
                    ForEach(model.inbox, id: \.id) { message in
                        VStack(alignment: message.language == "ar" ? .trailing : .leading, spacing: 6) {
                            if let title = message.title { Text(title).font(.headline) }
                            Text(message.body)
                            HStack {
                                Button(message.read ? "Mark unread" : "Mark read") {
                                    message.read ? Observa.markMessageUnread(message.id) : Observa.markMessageRead(message.id)
                                }
                                Spacer()
                                Button("Delete", role: .destructive) { Observa.deleteMessage(message.id) }
                            }
                            .buttonStyle(.borderless)
                        }
                        .frame(maxWidth: .infinity, alignment: message.language == "ar" ? .trailing : .leading)
                        .multilineTextAlignment(message.language == "ar" ? .trailing : .leading)
                        .listRowBackground(message.read ? nil : Color.teal.opacity(0.08))
                    }
                }
            }
            .navigationTitle("Observa example")
            .onAppear {
                Observa.screen("Home")
                refresh()
            }
        }
    }

    private func action(_ label: String, _ run: @escaping () -> Void) -> some View {
        Button(label) {
            run()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { refresh() }
        }
    }

    private func refresh() { model.stats = Observa.stats() }

    private func askForNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            DispatchQueue.main.async {
                if granted { UIApplication.shared.registerForRemoteNotifications() } else { model.push = "Notifications: not allowed" }
            }
        }
    }
}

enum DemoError: Error {
    case notFound(id: Int)
}

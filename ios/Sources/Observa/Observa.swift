import Foundation

/// Observa for iPhone and iPad apps: app opens, screens, crashes, your own events and push notifications.
///
/// Start it once, as the app starts (in `application(_:didFinishLaunchingWithOptions:)`, or your SwiftUI `App`'s `init`):
/// ```swift
/// Observa.start(ObservaConfig(key: "pk_live_…", endpoint: "https://observa.example.com"))
/// ```
/// Every call is safe from any thread, returns at once and never throws: tracking must never break the app. Calls made
/// before `start` are ignored.
public enum Observa {
    private static let lock = NSLock()
    private static var shared: ObservaClient?

    private static var client: ObservaClient? {
        lock.lock()
        defer { lock.unlock() }
        return shared
    }

    /// Starts the client. A second call is ignored.
    public static func start(_ config: ObservaConfig) {
        lock.lock()
        defer { lock.unlock() }
        guard shared == nil else { return }
        let client = ObservaClient(env: AppleEnvironment())
        shared = client
        client.start(config)
    }

    /// Records a business event: `Observa.track("booking.confirmed", ["nights": 3])`.
    public static func track(_ type: String, _ properties: [String: Any?] = [:], attributes: [String: Any?]? = nil) {
        client?.track(type, properties, attributes)
    }

    /// Records a screen view (`screen.viewed`); later events and errors name the screen. In SwiftUI, from `.onAppear`.
    public static func screen(_ name: String, _ properties: [String: Any?] = [:]) {
        client?.screen(name, properties)
    }

    /// From now on this phone is that person, e.g. after sign-in: your stable user id, never an email. Joins the
    /// anonymous visitor's earlier activity to them.
    public static func identify(_ userId: String, traits: [String: Any?] = [:]) {
        client?.identify(userId, traits)
    }

    /// Sets properties on the person's profile: `Observa.setProfile(["plan": "pro"])`.
    public static func setProfile(_ properties: [String: Any?]) {
        client?.setProfile(properties)
    }

    /// Removes properties from the person's profile.
    public static func unsetProfile(_ names: [String]) {
        client?.unsetProfile(names)
    }

    /// Records what the person agreed to, per channel: `Observa.consent(["email": true], ConsentOptions(text: …))`. Pass the
    /// exact text they were shown: Observa keeps it as evidence.
    public static func consent(_ channels: [String: Bool], _ options: ConsentOptions = ConsentOptions()) {
        client?.consent(channels, options)
    }

    /// Reports an error you caught, as `$error`. Crashes are reported by themselves.
    public static func captureError(_ error: Error, _ properties: [String: Any?]? = nil) {
        client?.captureError(error, properties)
    }

    /// Forgets the user and starts a new anonymous visitor, e.g. on sign-out. Notifications move to the new visitor.
    public static func reset() {
        client?.reset()
    }

    /// The campaign tags (`utm_…`) of a link that opened the app: call it from SwiftUI's `onOpenURL`, or your scene
    /// delegate's `scene(_:openURLContexts:)` and `scene(_:continue:)` (a universal link).
    public static func handleLink(_ url: URL) {
        client?.openedWith(url.absoluteString)
    }

    // MARK: - push

    /// Tells Observa this phone's token from Apple, so campaigns and journeys can send it notifications through
    /// Observa's Apple (APNs) connection: call it from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`
    /// at every launch. Observa keeps it on the person's profile and records push consent; when Observa can't be
    /// reached, it is sent again later by itself. `done` says whether Observa has it.
    public static func setPushToken(_ deviceToken: Data, done: ((Bool) -> Void)? = nil) {
        setPushToken(deviceToken.map { String(format: "%02x", $0) }.joined(), provider: .apns, done: done)
    }

    /// The same with a token as text: Firebase's (`provider: .fcm`), for an app that sends through Firebase, or Apple's.
    public static func setPushToken(_ token: String, provider: PushProvider, done: ((Bool) -> Void)? = nil) {
        guard let client = client else {
            done?(false)
            return
        }
        client.setPushToken(token, provider, done)
    }

    /// Stops Observa's notifications on this phone, e.g. when the person turns them off in the app's settings.
    public static func removePushToken(done: ((Bool) -> Void)? = nil) {
        guard let client = client else {
            done?(false)
            return
        }
        client.removePushToken(done)
    }

    /// Call it when the person tapped a notification, with its `userInfo` (in
    /// `userNotificationCenter(_:didReceive:withCompletionHandler:)`). For one of Observa's it reports the open, keeps the
    /// link's campaign for the visit, and returns the link to open in the app; for any other notification, nil.
    @discardableResult
    public static func notificationOpened(_ userInfo: [AnyHashable: Any]) -> URL? {
        client?.notificationOpened(userInfo).flatMap(URL.init(string:))
    }

    /// True for a message only Observa needs, e.g. its quiet check that the app is still installed: in
    /// `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`, call the handler with `.noData` and stop.
    public static func isSilent(_ userInfo: [AnyHashable: Any]) -> Bool {
        userInfo["observa"] as? String == "check"
    }

    // MARK: - in-app messages

    /// The person's inbox, newest first, as last fetched: messages from campaigns and journeys that keep them in the
    /// inbox, with whether each was read. `refreshMessages()` or `onMessagesChange` to have it fetched.
    public static func messages() -> [InAppMessage] {
        client?.messages?.inbox() ?? []
    }

    /// How many inbox messages are unread, as last fetched (for a badge).
    public static func unreadMessages() -> Int {
        client?.messages?.unread() ?? 0
    }

    /// Called with the inbox, on the main thread, whenever it changes (fetched, read, deleted). Keep the token and
    /// pass it to `removeMessagesListener` when the screen goes.
    @discardableResult
    public static func onMessagesChange(_ listener: @escaping ([InAppMessage]) -> Void) -> UUID? {
        client?.messages?.addListener(listener)
    }

    public static func removeMessagesListener(_ token: UUID?) {
        guard let token = token else { return }
        client?.messages?.removeListener(token)
    }

    /// Asks Observa for the person's messages now (the listeners hear the answer), and shows a pop-up that is waiting.
    public static func refreshMessages() {
        client?.messages?.refresh()
    }

    public static func markMessageRead(_ id: String) {
        client?.messages?.mark(id, "read")
    }

    public static func markMessageUnread(_ id: String) {
        client?.messages?.mark(id, "unread")
    }

    /// Removes the message from the person's inbox, on every phone and browser.
    public static func deleteMessage(_ id: String) {
        client?.messages?.mark(id, "delete")
    }

    // MARK: - your servers

    /// `<anonymousId>;<sessionId>` for the `Observa-Visitor` header of a request to your own servers, or nil before the
    /// client is ready. Your servers' SDKs read it, so their events and errors land on this person.
    public static func visitorHeader() -> String? {
        client?.visitorHeader()
    }

    /// `["Observa-Visitor": …]` when `url`'s host is one of `visitorHosts`, else empty, so other companies' servers never
    /// get it.
    public static func visitorHeaders(for url: URL) -> [String: String] {
        client?.visitorHeaders(url.absoluteString) ?? [:]
    }

    // MARK: - sending

    /// Starts sending what is queued now.
    public static func flush() {
        client?.flush()
    }

    /// What the client has done since it started.
    public static func stats() -> ObservaStats {
        client?.stats() ?? ObservaStats(queued: 0, sent: 0, rejected: 0, dropped: 0, retried: 0)
    }

    /// Sends what it can within `timeout`, keeps the rest for the next launch and stops. Apps rarely need it; never on
    /// the main thread, since it waits for the network.
    public static func shutdown(timeout: TimeInterval = 5) {
        client?.shutdown(timeout)
    }
}

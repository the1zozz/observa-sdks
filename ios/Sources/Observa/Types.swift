import Foundation

/// How the client starts: `ObservaConfig(key: "pk_live_…", endpoint: "https://observa.example.com")`, then any setting.
public struct ObservaConfig {
    /// The source's publishable key (`pk_…`). A secret key (`sk_…`) is refused: anyone can read an app's keys.
    public var key: String
    /// Observa's base address, with no path, e.g. `https://observa.example.com`.
    public var endpoint: String

    /// Records `app.installed`, `app.updated`, `app.opened` and `app.backgrounded`.
    public var trackAppLifecycle = true
    /// Reports crashes (an uncaught Objective-C exception, or a Swift runtime trap) as `$error`.
    public var captureErrors = true
    /// The service name errors are grouped by; the bundle identifier when not set.
    public var service: String?
    /// The app's version and build; read from the bundle when not set.
    public var appVersion: String?
    public var appBuild: String?

    public var maxErrorsPerMinute = 60
    public var flushInterval: TimeInterval = 5
    /// At most 100.
    public var maxBatchSize = 20
    public var maxQueueSize = 1_000
    public var sessionTimeout: TimeInterval = 30 * 60
    public var requestTimeout: TimeInterval = 10

    /// Your own servers' hosts, e.g. `api.example.com` or `*.example.com`: only requests to them get the visitor header.
    public var visitorHosts: [String] = []
    /// False records and sends nothing, e.g. in tests or until the person agreed to analytics.
    public var enabled = true
    /// Logs what the SDK does, with the prefix `[observa]`.
    public var debug = false

    /// In-app messages: fetch the person's messages from Observa and show pop-ups by themselves, over the app. With
    /// false nothing is fetched until the app calls `Observa.refreshMessages()`, and no pop-up is shown.
    public var inAppMessages = true
    /// Before a pop-up is shown: return false to keep it for later (e.g. not during checkout). On the main thread.
    public var onInAppMessage: ((InAppMessage) -> Bool)?
    /// When a pop-up's button is pressed: return false to open the link yourself (e.g. with your app's navigation). By
    /// default the SDK opens it with `UIApplication.open`: a web page or one of the app's own links. On the main thread.
    public var onInAppClick: ((InAppMessage) -> Bool)?

    public init(key: String, endpoint: String) {
        self.key = key
        self.endpoint = endpoint
    }
}

/// What the client has done since it started.
public struct ObservaStats: Equatable {
    /// Waiting to be sent, including a batch on its way.
    public let queued: Int
    public let sent: Int
    /// Refused by Observa or by the SDK's own checks (a wrong event name, an event too large).
    public let rejected: Int
    /// Thrown away: the queue was full, or too many errors in a minute.
    public let dropped: Int
    /// Batches sent again after a failure.
    public let retried: Int

    public init(queued: Int, sent: Int, rejected: Int, dropped: Int, retried: Int) {
        self.queued = queued
        self.sent = sent
        self.rejected = rejected
        self.dropped = dropped
        self.retried = retried
    }
}

/// The evidence that goes with a consent: what the person was shown and where.
public struct ConsentOptions {
    public var text: String?
    public var form: String?
    public var topic: String?

    public init(text: String? = nil, form: String? = nil, topic: String? = nil) {
        self.text = text
        self.form = form
        self.topic = topic
    }
}

/// An in-app message from a campaign or journey, for this person: shown once as a pop-up (`popup` while not yet
/// shown), kept in the inbox (`inbox`) until it expires or is deleted, or both. `language` is the one it was written in
/// for the person (`ar` reads right to left).
public struct InAppMessage: Equatable {
    /// How it looks: `modal` (a card in the middle), `top`, `bottom` or `full`; colours as `#rrggbb`.
    public struct Display: Equatable {
        public var layout: String
        public var background: String
        public var text: String
        public var accent: String
        /// The corners' radius, in points.
        public var radius: Int
    }

    public var id: String
    public var language: String
    public var title: String?
    public var body: String
    /// A picture's address.
    public var image: String?
    /// The button's words, and where it goes; without a button the person closes the message.
    public var button: String?
    public var url: String?
    public var display: Display
    public var popup: Bool
    public var inbox: Bool
    public var read: Bool
    /// ISO-8601 times.
    public var createdAt: String
    public var expiresAt: String
}

/// Whose servers deliver the phone's notifications: Apple's directly, or Firebase's.
public enum PushProvider: String {
    case apns
    case fcm
}

/// One request to Observa and its answer. Status 0 is a network failure or a timeout, which is retried.
struct TransportResponse {
    var status: Int
    var body: String?
    var retryAfter: TimeInterval = 0
}

protocol Transport {
    /// Posts `body` (JSON) to `url` and waits for the answer; never throws. Called on the SDK's own queue.
    func send(url: String, body: Data) -> TransportResponse
    /// Reads `url` and waits for the answer; never throws.
    func get(url: String) -> TransportResponse
}

extension Transport {
    func get(url: String) -> TransportResponse { TransportResponse(status: 0) }
}

/// Where the SDK keeps what lasts between launches.
protocol KeyValueStore {
    func get(_ key: String) -> String?
    /// `now` writes before it returns: for a crash, when the process is about to end.
    func put(_ key: String, _ value: String, now: Bool)
    func remove(_ key: String, now: Bool)
}

final class Cancellable {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    func cancel() { action() }
}

/// The SDK's own serial queue: requests, reading the saved state, timers.
protocol Scheduler {
    func execute(_ task: @escaping () -> Void)
    func schedule(after seconds: TimeInterval, _ task: @escaping () -> Void) -> Cancellable
    func every(_ seconds: TimeInterval, _ task: @escaping () -> Void) -> Cancellable
}

enum AppState { case active, background }

/// What the core reads from the phone: Apple's in `AppleEnvironment`, a fake in the tests.
protocol Environment: AnyObject {
    var platform: String { get }
    var scheduler: Scheduler { get }
    func storage() -> KeyValueStore?
    func transport(timeout: TimeInterval) -> Transport
    func now() -> Date

    /// os, device, screen, locale, timezone: the `context` of every event.
    func device() -> [String: Any]
    /// The app's id, version and build, as the bundle says.
    func app() -> [String: String]
    /// "iPhone15,2 · iOS 18.2": the phone, for the person's devices in Observa.
    func deviceName() -> String

    /// `.active` the first time the app is on screen and each time it comes back; `.background` when it leaves.
    func onAppState(_ listener: @escaping (AppState) -> Void) -> Cancellable
    /// A crash: the kind, the message and the stack, on the crashing thread, before the process ends.
    func onCrash(_ handler: @escaping (CrashReport) -> Void) -> Cancellable

    func log(_ message: String)
    func warn(_ message: String)

    /// Shows a pop-up over the app, and returns how to take it away; nil when the app is not on screen (then it
    /// waits). `clicked` and `closed` come on the main thread.
    func showMessage(_ message: InAppMessage, clicked: @escaping () -> Void, closed: @escaping () -> Void) -> Cancellable?
    /// Opens a link the way the phone does.
    func openUrl(_ url: String)
    /// Runs `task` on the main thread (the app's listeners expect it there).
    func onMain(_ task: @escaping () -> Void)
}

extension Environment {
    func showMessage(_ message: InAppMessage, clicked: @escaping () -> Void, closed: @escaping () -> Void) -> Cancellable? {
        nil
    }
    func openUrl(_ url: String) {}
    func onMain(_ task: @escaping () -> Void) { task() }
}

struct CrashReport {
    var kind: String
    var message: String?
    var stack: [String]
}

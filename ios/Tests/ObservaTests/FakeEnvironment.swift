import Foundation
@testable import Observa

/// Time that moves only when a test moves it, and tasks that run only when a test runs them.
final class ManualScheduler: Scheduler {
    private final class Task {
        var at: Date
        let period: TimeInterval
        let run: () -> Void
        var cancelled = false
        init(at: Date, period: TimeInterval, run: @escaping () -> Void) {
            self.at = at
            self.period = period
            self.run = run
        }
    }

    var now: Date
    private var tasks: [Task] = []
    private let lock = NSLock()

    init(now: Date) { self.now = now }

    func execute(_ task: @escaping () -> Void) { add(Task(at: now, period: 0, run: task)) }

    func schedule(after seconds: TimeInterval, _ task: @escaping () -> Void) -> Cancellable {
        add(Task(at: now.addingTimeInterval(seconds), period: 0, run: task))
    }

    func every(_ seconds: TimeInterval, _ task: @escaping () -> Void) -> Cancellable {
        add(Task(at: now.addingTimeInterval(seconds), period: seconds, run: task))
    }

    @discardableResult
    private func add(_ task: Task) -> Cancellable {
        lock.lock()
        tasks.append(task)
        lock.unlock()
        return Cancellable { task.cancelled = true }
    }

    private func next(until end: Date, oneOff: Bool) -> Task? {
        lock.lock()
        defer { lock.unlock() }
        tasks.removeAll { $0.cancelled }
        let due = tasks.filter { $0.at <= end && (!oneOff || $0.period == 0) }.min { $0.at < $1.at }
        if let task = due {
            if task.period > 0 { task.at = task.at.addingTimeInterval(task.period) } else { tasks.removeAll { $0 === task } }
        }
        return due
    }

    /// Runs what is due, and what that makes due, but not the timers that repeat for ever.
    func runUntilIdle() {
        for _ in 0..<10_000 {
            guard let task = next(until: now, oneOff: true) else { return }
            task.run()
        }
        fatalError("tasks never settle")
    }

    /// Moves time on, running the timers that come due on the way.
    func advance(_ seconds: TimeInterval) {
        let end = now.addingTimeInterval(seconds)
        while let task = next(until: end, oneOff: false) {
            if task.period > 0 {
                now = max(now, task.at.addingTimeInterval(-task.period))
            } else {
                now = max(now, task.at)
            }
            task.run()
            runUntilIdle()
        }
        now = end
        runUntilIdle()
    }
}

final class MemoryStore: KeyValueStore {
    var values: [String: String] = [:]
    func get(_ key: String) -> String? { values[key] }
    func put(_ key: String, _ value: String, now: Bool) { values[key] = value }
    func remove(_ key: String, now: Bool) { values[key] = nil }
}

struct Request {
    let url: String
    let body: Data
    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
    var events: [[String: Any]] { json["events"] as? [[String: Any]] ?? [] }
}

final class FakeTransport: Transport {
    private let lock = NSLock()
    private(set) var requests: [Request] = []
    /// Answers in order; after them, 202.
    var answers: [TransportResponse] = []
    var offline = false

    func send(url: String, body: Data) -> TransportResponse {
        lock.lock()
        defer { lock.unlock() }
        requests.append(Request(url: url, body: body))
        if offline { return TransportResponse(status: 0) }
        if !url.contains("/ingest/v1/client/") || url.hasSuffix("/client/messages") { return TransportResponse(status: 204) }
        return answers.isEmpty ? TransportResponse(status: 202, body: #"{"accepted":1,"rejected":0}"#) : answers.removeFirst()
    }

    func clear() {
        lock.lock()
        requests.removeAll()
        lock.unlock()
    }

    /// The person's messages, as Observa would answer them.
    var inbox: [[String: Any]] = []
    private(set) var fetches: [String] = []
    var fetchStatus = 200

    func get(url: String) -> TransportResponse {
        lock.lock()
        defer { lock.unlock() }
        fetches.append(url)
        let body = try! JSONSerialization.data(withJSONObject: ["messages": inbox])
        return TransportResponse(status: fetchStatus, body: String(data: body, encoding: .utf8))
    }

    /// Reports to a message's shown and click links.
    var reports: [String] { requests.map { $0.url }.filter { $0.contains("/e/") } }
    /// read, unread and delete.
    var marks: [[String: Any]] { requests.filter { $0.url.hasSuffix("/client/messages") }.map { $0.json } }

    var batches: [Request] { requests.filter { $0.url.hasSuffix("/client/events") } }
    var events: [[String: Any]] { batches.flatMap { $0.events } }
    var types: [String] { events.compactMap { $0["type"] as? String } }
    var pushes: [Request] { requests.filter { $0.url.hasSuffix("/client/push") } }
}

final class FakeEnvironment: Environment {
    let platform = "IOS"
    let manual: ManualScheduler
    var scheduler: Scheduler { manual }
    let store: MemoryStore?
    let transport: FakeTransport
    var appInfo = ["id": "com.example.app", "version": "1.0", "build": "1"]
    var warnings: [String] = []
    var appState: ((AppState) -> Void)?
    var crash: ((CrashReport) -> Void)?

    init(store: MemoryStore? = MemoryStore(), transport: FakeTransport = FakeTransport()) {
        self.store = store
        self.transport = transport
        manual = ManualScheduler(now: Date(timeIntervalSince1970: 1_750_000_000))
    }

    func storage() -> KeyValueStore? { store }
    func transport(timeout: TimeInterval) -> Transport { transport }
    func now() -> Date { manual.now }

    func device() -> [String: Any] {
        [
            "os": ["name": "iOS", "version": "18.2"],
            "device": ["type": "mobile", "model": "iPhone15,2", "manufacturer": "Apple"],
            "screen": ["width": 393, "height": 852, "scale": 3.0],
        ]
    }

    func app() -> [String: String] { appInfo }
    func deviceName() -> String { "iPhone15,2 · iOS 18.2" }

    func onAppState(_ listener: @escaping (AppState) -> Void) -> Cancellable {
        appState = listener
        return Cancellable { [weak self] in self?.appState = nil }
    }

    func onCrash(_ handler: @escaping (CrashReport) -> Void) -> Cancellable {
        crash = handler
        return Cancellable { [weak self] in self?.crash = nil }
    }

    func log(_ message: String) {}

    /// False: the app is not on screen, so a pop-up waits.
    var onScreen = true
    /// The pop-ups shown, with what their × and button do.
    final class Popup {
        let message: InAppMessage
        let clicked: () -> Void
        let closed: () -> Void
        var hidden = false
        init(_ message: InAppMessage, _ clicked: @escaping () -> Void, _ closed: @escaping () -> Void) {
            self.message = message
            self.clicked = clicked
            self.closed = closed
        }
    }
    var popups: [Popup] = []
    var opened: [String] = []

    func showMessage(_ message: InAppMessage, clicked: @escaping () -> Void, closed: @escaping () -> Void) -> Cancellable? {
        guard onScreen else { return nil }
        let popup = Popup(message, clicked, closed)
        popups.append(popup)
        return Cancellable { popup.hidden = true }
    }

    func openUrl(_ url: String) { opened.append(url) }
    func warn(_ message: String) { warnings.append(message) }
}

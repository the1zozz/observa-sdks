import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Apple's side of the SDK: files in Application Support, URLSession, the app's notifications, the crash handlers.
final class AppleEnvironment: Environment {
    let platform = "IOS"
    let scheduler: Scheduler = QueueScheduler()

    func storage() -> KeyValueStore? { FileStore() }
    func transport(timeout: TimeInterval) -> Transport { URLSessionTransport(timeout: timeout) }
    func now() -> Date { Date() }

    private lazy var fixed: [String: Any] = {
        var device: [String: Any] = ["manufacturer": "Apple", "model": Self.model()]
        var os: [String: Any] = ["name": "iOS"]
        #if canImport(UIKit) && !os(watchOS)
        let ui = UIDevice.current
        os["name"] = ui.systemName == "iPadOS" ? "iPadOS" : "iOS"
        os["version"] = ui.systemVersion
        device["type"] = ui.userInterfaceIdiom == .pad ? "tablet" : "mobile"
        #else
        os["version"] = ProcessInfo.processInfo.operatingSystemVersionString
        device["type"] = "mobile"
        #endif
        return ["os": os, "device": device]
    }()

    func device() -> [String: Any] {
        var details = fixed
        // The phone doesn't change while the app runs, but the screen turns and the person may change the language.
        #if canImport(UIKit) && !os(watchOS)
        let bounds = UIScreen.main.bounds
        details["screen"] = ["width": Int(bounds.width), "height": Int(bounds.height), "scale": Double(UIScreen.main.scale)]
        #endif
        details["locale"] = Locale.preferredLanguages.first ?? Locale.current.identifier
        details["timezone"] = TimeZone.current.identifier
        return details
    }

    func app() -> [String: String] {
        let info = Bundle.main.infoDictionary ?? [:]
        var app: [String: String] = [:]
        if let id = Bundle.main.bundleIdentifier { app["id"] = id }
        if let version = info["CFBundleShortVersionString"] as? String { app["version"] = version }
        if let build = info["CFBundleVersion"] as? String { app["build"] = build }
        return app
    }

    func deviceName() -> String {
        let os = fixed["os"] as? [String: Any] ?? [:]
        let system = [os["name"] as? String, os["version"] as? String].compactMap { $0 }.joined(separator: " ")
        return "\(Self.model()) · \(system)"
    }

    /// "iPhone15,2", or the simulated model's on the simulator.
    static func model() -> String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: &system.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return model.isEmpty ? "iPhone" : model
    }

    // MARK: - the app on screen

    func onAppState(_ listener: @escaping (AppState) -> Void) -> Cancellable {
        #if canImport(UIKit) && !os(watchOS)
        let center = NotificationCenter.default
        let tokens = [
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { _ in
                listener(.active)
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in
                listener(.background)
            },
        ]
        // The app may already be on screen when Observa starts (it is started late, from a view).
        DispatchQueue.main.async {
            if UIApplication.shared.applicationState == .active { listener(.active) }
        }
        return Cancellable { tokens.forEach { center.removeObserver($0) } }
        #else
        return Cancellable {}
        #endif
    }

    // MARK: - in-app messages

    #if canImport(UIKit) && !os(watchOS)
    func showMessage(_ message: InAppMessage, clicked: @escaping () -> Void, closed: @escaping () -> Void) -> Cancellable? {
        // UIKit only on the main thread; the SDK's queue waits a moment for the answer (is the app on screen?).
        var shown: InAppWindow?
        let work = {
            guard UIApplication.shared.applicationState == .active else { return }
            shown = InAppWindow(message, clicked: clicked, closed: closed)
        }
        if Thread.isMainThread {
            work()
        } else {
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                work()
                done.signal()
            }
            guard done.wait(timeout: .now() + 2) == .success else { return nil }
        }
        guard let window = shown else { return nil }
        return Cancellable { DispatchQueue.main.async { window.dismiss() } }
    }

    func openUrl(_ url: String) {
        guard let target = URL(string: url) else { return }
        DispatchQueue.main.async { UIApplication.shared.open(target) }
    }
    #endif

    func onMain(_ task: @escaping () -> Void) {
        if Thread.isMainThread { task() } else { DispatchQueue.main.async(execute: task) }
    }

    // MARK: - crashes

    func onCrash(_ handler: @escaping (CrashReport) -> Void) -> Cancellable {
        CrashHandlers.install(handler)
        return Cancellable { CrashHandlers.uninstall() }
    }

    func log(_ message: String) {
        NSLog("[observa] %@", message)
    }

    func warn(_ message: String) {
        NSLog("[observa] %@", message)
    }
}

/// An uncaught Objective-C exception (`NSRangeException` from an array, a missing key…), and the signals a Swift trap
/// (`fatalError`, a forced unwrap of nil, an index out of range) or a bad memory access raises. The app's own handlers,
/// and the system's crash report, still run afterwards.
///
/// A signal handler may only do very little safely; reporting from one is best effort, as in every crash reporter that
/// sends from the app itself. The report is saved before anything else, and the SDK gives up rather than wait for a
/// lock another thread holds.
enum CrashHandlers {
    private static var handler: ((CrashReport) -> Void)?
    private static var previousException: (@convention(c) (NSException) -> Void)?
    private static var previousSignals: [Int32: sigaction] = [:]
    private static let signals: [Int32] = [SIGABRT, SIGILL, SIGSEGV, SIGFPE, SIGBUS, SIGTRAP]
    private static var installed = false
    private static var reporting = false

    static func install(_ report: @escaping (CrashReport) -> Void) {
        handler = report
        guard !installed else { return }
        installed = true
        previousException = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            CrashHandlers.report(CrashReport(kind: exception.name.rawValue, message: exception.reason,
                                             stack: exception.callStackSymbols))
            CrashHandlers.previousException?(exception)
        }
        for signal in signals {
            var action = sigaction()
            action.__sigaction_u.__sa_sigaction = { number, info, context in
                // Without the handler's own frames: the stack starts where the signal was raised.
                let stack = Thread.callStackSymbols
                let raised = stack.firstIndex { $0.contains("_sigtramp") }.map { $0 + 1 } ?? 0
                CrashHandlers.report(CrashReport(kind: CrashHandlers.name(number), message: nil,
                                                 stack: Array(stack[raised...])))
                CrashHandlers.restore(number)
                raise(number) // the default action, or the app's own handler: the crash goes on as it would have
            }
            action.sa_flags = SA_SIGINFO
            sigemptyset(&action.sa_mask)
            var previous = sigaction()
            sigaction(signal, &action, &previous)
            previousSignals[signal] = previous
        }
    }

    static func uninstall() {
        handler = nil
    }

    private static func report(_ crash: CrashReport) {
        guard !reporting, let handler = handler else { return }
        reporting = true
        handler(crash)
    }

    private static func restore(_ signal: Int32) {
        if var previous = previousSignals[signal] {
            sigaction(signal, &previous, nil)
        } else {
            Darwin.signal(signal, SIG_DFL)
        }
    }

    private static func name(_ signal: Int32) -> String {
        switch signal {
        case SIGABRT: return "SIGABRT"
        case SIGILL: return "SIGILL"
        case SIGSEGV: return "SIGSEGV"
        case SIGFPE: return "SIGFPE"
        case SIGBUS: return "SIGBUS"
        case SIGTRAP: return "SIGTRAP"
        default: return "SIGNAL \(signal)"
        }
    }
}

/// One file per key in Application Support/Observa, out of the user's sight and backups' way of iCloud.
final class FileStore: KeyValueStore {
    private let folder: URL?
    private let writes = DispatchQueue(label: "observa.store")

    init() {
        let fm = FileManager.default
        var folder = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Observa", isDirectory: true)
        if var url = folder {
            try? fm.createDirectory(at: url, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
            folder = url
        }
        self.folder = folder
    }

    private func file(_ key: String) -> URL? { folder?.appendingPathComponent(key + ".json") }

    func get(_ key: String) -> String? {
        writes.sync {}
        guard let url = file(key) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    func put(_ key: String, _ value: String, now: Bool) {
        guard let url = file(key) else { return }
        let write = { try? value.write(to: url, atomically: true, encoding: .utf8) }
        if now { writes.sync { _ = write() } } else { writes.async { _ = write() } }
    }

    func remove(_ key: String, now: Bool) {
        guard let url = file(key) else { return }
        let delete = { try? FileManager.default.removeItem(at: url) }
        if now { writes.sync { _ = delete() } } else { writes.async { _ = delete() } }
    }
}

/// A POST with a timeout; a network error or a timeout answers status 0, which is retried.
final class URLSessionTransport: Transport {
    private let session: URLSession

    init(timeout: TimeInterval) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout * 2
        configuration.httpAdditionalHeaders = ["User-Agent": "\(library)/\(sdkVersion)"]
        session = URLSession(configuration: configuration)
    }

    func get(url: String) -> TransportResponse {
        guard let target = URL(string: url) else { return TransportResponse(status: 400) }
        var request = URLRequest(url: target)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let done = DispatchSemaphore(value: 0)
        var answer = TransportResponse(status: 0)
        session.dataTask(with: request) { data, response, _ in
            if let http = response as? HTTPURLResponse {
                answer = TransportResponse(status: http.statusCode, body: data.flatMap { String(data: $0, encoding: .utf8) })
            }
            done.signal()
        }.resume()
        done.wait()
        return answer
    }

    func send(url: String, body: Data) -> TransportResponse {
        guard let target = URL(string: url) else { return TransportResponse(status: 400) }
        var request = URLRequest(url: target)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let done = DispatchSemaphore(value: 0)
        var answer = TransportResponse(status: 0)
        session.dataTask(with: request) { data, response, _ in
            if let http = response as? HTTPURLResponse {
                let retryAfter = (http.value(forHTTPHeaderField: "Retry-After")).flatMap(TimeInterval.init) ?? 0
                answer = TransportResponse(status: http.statusCode, body: data.flatMap { String(data: $0, encoding: .utf8) },
                                           retryAfter: retryAfter)
            }
            done.signal()
        }.resume()
        done.wait()
        return answer
    }
}

/// One serial queue, named so it shows in a crash report.
final class QueueScheduler: Scheduler {
    private let queue = DispatchQueue(label: "observa", qos: .utility)

    func execute(_ task: @escaping () -> Void) {
        queue.async(execute: task)
    }

    func schedule(after seconds: TimeInterval, _ task: @escaping () -> Void) -> Cancellable {
        let item = DispatchWorkItem(block: task)
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
        return Cancellable { item.cancel() }
    }

    func every(_ seconds: TimeInterval, _ task: @escaping () -> Void) -> Cancellable {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + seconds, repeating: seconds, leeway: .milliseconds(500))
        timer.setEventHandler(handler: task)
        timer.resume()
        return Cancellable { timer.cancel() }
    }
}

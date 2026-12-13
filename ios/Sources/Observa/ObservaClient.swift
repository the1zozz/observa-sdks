import Foundation

let sdkVersion = "0.1.0"
let library = "observa-ios"
let visitorHeaderName = "Observa-Visitor"

/// Must match ClientEvent.TYPE_PATTERN on the server.
private let eventType = try! NSRegularExpression(
    pattern: "^(\\$[a-z][a-z0-9_]*(\\.[a-z0-9_]+)*|[a-z][a-z0-9_]*(\\.[a-z0-9_]+)+)$")
private let maxTypeLength = 128
private let path = "/ingest/v1/client/events"
private let pushPath = "/ingest/v1/client/push"
private let maxEventBytes = 32 * 1024
/// A request stays under 512 KB (contract §5), with room for the envelope.
private let maxRequestBytes = 512 * 1024 - 1024
/// What is kept on the phone for the next launch.
private let maxSavedBytes = 512 * 1024
/// Calls made before the saved state is read are held, at most this many.
private let maxEarlyCalls = 1_000
private let saveDelay: TimeInterval = 1
/// How long a crashing thread waits for the SDK to send its error.
private let crashWait: TimeInterval = 2
/// How long after sign-in or one of the app's events the SDK looks for messages a campaign may have sent.
private let messageDelay: TimeInterval = 4
/// Events the SDK records by itself: a campaign doesn't answer them, so they don't prompt a look for messages.
private let automatic: Set<String> = ["screen.viewed", "app.opened", "app.backgrounded", "app.installed", "app.updated"]

enum Keys {
    static let anonymousId = "observa.aid"
    static let userId = "observa.uid"
    static let session = "observa.session"
    static let queue = "observa.queue"
    static let app = "observa.app"
    static let push = "observa.push"
    /// The in-app pop-ups this phone has shown, newest last.
    static let shown = "observa.shown"
    static let all = [anonymousId, userId, session, queue, app, push, shown]
}

private struct Entry {
    let event: [String: Any]
    let bytes: Int
}

private struct Session {
    var id: String
    var lastActivity: Double
    var campaign: [String: String]?

    var text: String {
        var json: [String: Any] = ["id": id, "lastActivity": lastActivity]
        if let campaign = campaign { json["campaign"] = campaign }
        return jsonText(json) ?? "{}"
    }

    static func parse(_ text: String?) -> Session? {
        guard let json = parseObject(text), let id = json["id"] as? String,
              let last = (json["lastActivity"] as? NSNumber)?.doubleValue else { return nil }
        return Session(id: id, lastActivity: last, campaign: json["campaign"] as? [String: String])
    }
}

/// The phone's push token as last given, and for whom Observa has it (`u:<userId>` or `a:<anonymousId>`), if anyone.
private struct PushRegistration {
    var token: String
    var provider: String
    var sentFor: String?

    var text: String {
        var json: [String: Any] = ["token": token, "provider": provider]
        if let sentFor = sentFor { json["sentFor"] = sentFor }
        return jsonText(json) ?? "{}"
    }

    static func parse(_ text: String?) -> PushRegistration? {
        guard let json = parseObject(text), let token = json["token"] as? String, !token.isEmpty else { return nil }
        return PushRegistration(token: token, provider: json["provider"] as? String ?? "apns", sentFor: json["sentFor"] as? String)
    }
}

/// The client behind `Observa`. Every public method swallows its own errors: tracking must never break the app.
///
/// State is guarded by one lock that is never held during a request. Requests, reading the saved state and timers run on
/// the SDK's own queue; the app's threads only take the lock for a moment. Events wait in a bounded queue and are sent
/// in batches; a failed batch is retried with backoff. The queue is also kept on the phone, so events recorded offline,
/// or just before the app was closed, are sent on the next launch with the same ids. Calls made while the saved state is
/// read are held and run in order afterwards, with the time they were made.
final class ObservaClient {
    private let env: Environment
    private let lock = NSRecursiveLock()

    private var config: ObservaConfig?
    private var endpoint = ""
    private var visitorHosts: [String] = []
    private var service: String?
    private var app: [String: String] = [:]
    private var transport: Transport?
    private var storage: KeyValueStore?

    /// The saved state, read once at start and written through.
    private var cache: [String: String] = [:]
    private var ready = false
    private var early: [() -> Void] = []
    private let started = DispatchSemaphore(value: 0)
    private var startedAt = Date()

    private var queue: [Entry] = []
    /// The batch on its way: saved with the queue, so a kill mid-request does not lose it.
    private var inFlight: [Entry]?
    private var attempt = 0
    private var retryAt = Date.distantPast
    private var splitTo = 0
    private var closed = false
    private var warned = Set<String>()
    private var sent = 0
    private var rejected = 0
    private var dropped = 0
    private var retried = 0
    /// Waiting for the queue to empty, or for a send to fail: `flushAndWait` and `shutdown`.
    private var idleWaiters: [DispatchSemaphore] = []

    private var timer: Cancellable?
    private var saveTimer: Cancellable?
    private var teardown: [Cancellable] = []
    private var appState = AppState.active
    /// The app has been on screen since the process started.
    private var opened = false
    private var currentScreen: String?
    private var linkCampaign: [String: String]?
    private var errorTimes: [Date] = []
    private var reportedOpens: [String] = []
    private var reportingCrash = false
    /// The person's in-app messages; nil until `start`, and when the SDK is off.
    private(set) var messages: MessageCenter?

    init(env: Environment) {
        self.env = env
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: - start

    func start(_ input: ObservaConfig) {
        let go: Bool = locked {
            if config != nil || closed {
                log(closed ? "init after shutdown; ignoring" : "init called twice; ignoring")
                return false
            }
            guard !input.key.trimmingCharacters(in: .whitespaces).isEmpty,
                  !input.endpoint.trimmingCharacters(in: .whitespaces).isEmpty else {
                env.warn("key and endpoint are required")
                return false
            }
            if input.key.hasPrefix("sk_") {
                // Anyone can read the keys inside an app, and Observa refuses a secret key from a client anyway.
                env.warn("a secret key (sk_…) must never be in an app. Observa is off; use the source's publishable "
                    + "key (pk_…) here, and rotate the secret key if this build was shared.")
                return false
            }
            var settings = input
            settings.maxBatchSize = min(max(settings.maxBatchSize, 1), 100)
            settings.maxQueueSize = max(settings.maxQueueSize, 1)
            settings.maxErrorsPerMinute = max(settings.maxErrorsPerMinute, 0)
            config = settings
            guard settings.enabled else {
                log("disabled: nothing is recorded or sent")
                started.signal()
                return false
            }
            var trimmed = settings.endpoint.trimmingCharacters(in: .whitespaces)
            while trimmed.hasSuffix("/") { trimmed.removeLast() }
            endpoint = trimmed
            visitorHosts = settings.visitorHosts.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                .filter { !$0.isEmpty }
            var info = env.app()
            if let version = settings.appVersion { info["version"] = version }
            if let build = settings.appBuild { info["build"] = build }
            app = info.filter { !$0.value.isEmpty }
            service = settings.service ?? app["id"]
            transport = env.transport(timeout: settings.requestTimeout)
            storage = env.storage()
            startedAt = env.now()
            if storage == nil {
                env.warn("no storage: every launch is a new visitor, and events not yet sent are lost when the app closes.")
            }
            messages = MessageCenter(
                env: env, transport: transport!, context: { [weak self] in self?.messageContext() },
                saved: SavedState(get: { [weak self] key in self?.locked { self?.cache[key] } ?? nil },
                                  put: { [weak self] key, value in self?.locked { self?.write(key, value) } }),
                popups: settings.inAppMessages, onMessage: settings.onInAppMessage, onClick: settings.onInAppClick,
                log: { [weak self] message in self?.log(message) })
            if settings.captureErrors {
                teardown.append(env.onCrash { [weak self] report in self?.onCrash(report) })
            }
            // Now, not once the saved state is read: the app may be on screen before that.
            teardown.append(env.onAppState { [weak self] state in
                self?.call("app state") { at in self?.onAppState(state, at) }
            })
            return true
        }
        if go { env.scheduler.execute { [weak self] in self?.begin() } }
    }

    /// Waits until the saved state is read and the client is running, at most `timeout`.
    func awaitReady(_ timeout: TimeInterval) -> Bool {
        if locked({ ready }) { return true }
        guard started.wait(timeout: .now() + timeout) == .success else { return false }
        started.signal() // for the next waiter
        return true
    }

    private func begin() {
        defer { started.signal() }
        if let store = storage {
            for key in Keys.all { if let value = store.get(key) { cache[key] = value } }
        }
        let held: [() -> Void] = locked {
            // Before the held calls run: they would make the visitor id that tells a first launch apart. Without
            // storage every launch looks like the first, so none is called an install.
            let firstLaunch = storage != nil && cache[Keys.app] == nil && cache[Keys.anonymousId] == nil
            restoreQueue()
            ready = true
            if config?.trackAppLifecycle == true { recordLaunch(firstLaunch) }
            let calls = early
            early = []
            return calls
        }
        held.forEach { $0() }
        let go: Bool = locked {
            guard !closed, let config = config else { return false }
            timer = env.scheduler.every(config.flushInterval) { [weak self] in self?.pump() }
            return true
        }
        guard go else { return }
        pump()
        syncPush(nil)
        if locked({ config?.inAppMessages == true }) { messages?.soon(1) }
    }

    /// Events a previous launch could not send go first, for the same key only.
    private func restoreQueue() {
        guard let saved = parseObject(cache[Keys.queue]), saved["key"] as? String == config?.key,
              let events = saved["events"] as? [[String: Any]] else { return }
        let restored = events.compactMap { event -> Entry? in
            guard let id = event["id"] as? String, !id.isEmpty, let type = event["type"] as? String, !type.isEmpty,
                  let data = jsonData(event) else { return nil }
            return Entry(event: event, bytes: data.count)
        }
        queue.insert(contentsOf: restored, at: 0)
        trimQueue()
        if !restored.isEmpty { log("sending \(restored.count) events saved by the previous launch") }
    }

    /// `app.installed` on the first launch, `app.updated` when the version or build changed. `app.opened` waits until
    /// the app is on screen: iOS also starts apps in the background, e.g. for a notification or a background fetch.
    private func recordLaunch(_ firstLaunch: Bool) {
        let at = startedAt
        let version = app["version"]
        let build = app["build"]
        let previous = parseObject(cache[Keys.app])
        if firstLaunch {
            enqueue("app.installed", clean(["version": version, "build": build]), nil, at)
        } else if let previous = previous, version != nil || build != nil,
                  previous["version"] as? String != version || previous["build"] as? String != build {
            enqueue("app.updated", clean([
                "version": version, "build": build,
                "previousVersion": previous["version"] as? String, "previousBuild": previous["build"] as? String,
            ]), nil, at)
        }
        write(Keys.app, jsonText(clean(["version": version, "build": build])) ?? "{}")
    }

    // MARK: - the public calls

    func track(_ type: String, _ properties: [String: Any?], _ attributes: [String: Any?]?) {
        call("track") { at in self.enqueue(type, properties, attributes, at) }
    }

    func screen(_ name: String, _ properties: [String: Any?]) {
        call("screen") { at in
            guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return self.log("screen needs a name") }
            self.currentScreen = name
            var body = properties
            body["name"] = name
            self.enqueue("screen.viewed", body, nil, at)
        }
    }

    func identify(_ userId: String, _ traits: [String: Any?]) {
        call("identify") { at in
            guard !userId.isEmpty else { return self.log("identify needs a userId") }
            self.write(Keys.userId, userId)
            self.enqueue("$identify", traits, nil, at)
            self.env.scheduler.execute { self.syncPush(nil) }
            if self.config?.inAppMessages == true { self.messages?.soon(messageDelay) }
        }
    }

    func setProfile(_ properties: [String: Any?]) {
        call("setProfile") { at in
            guard !properties.isEmpty else { return self.log("setProfile needs at least one property") }
            self.enqueue("$profile.set", properties, nil, at)
        }
    }

    func unsetProfile(_ names: [String]) {
        call("unsetProfile") { at in
            let list = names.filter { !$0.isEmpty }
            guard !list.isEmpty else { return self.log("unsetProfile needs at least one property name") }
            self.enqueue("$profile.unset", ["properties": list], nil, at)
        }
    }

    func consent(_ channels: [String: Bool], _ options: ConsentOptions) {
        call("consent") { at in
            guard !channels.isEmpty else { return self.log("consent needs at least one channel set to true or false") }
            var body: [String: Any?] = ["channels": channels]
            if let topic = options.topic { body["topic"] = topic }
            if let text = options.text { body["text"] = text }
            if let form = options.form { body["form"] = form }
            self.enqueue("$consent.update", body, nil, at)
        }
    }

    func captureError(_ error: Error, _ properties: [String: Any?]?) {
        let stack = Thread.callStackSymbols
        call("captureError") { at in
            let ns = error as NSError
            let kind = String(reflecting: type(of: error))
            let message = ns.domain.hasPrefix("NSCocoa") || ns.domain.hasPrefix("NSURL") || ns.domain.hasPrefix("NSPOSIX")
                ? ns.localizedDescription : String(describing: error)
            // A Swift error has no stack of its own: it is grouped by its type and value, as the message says.
            let place = "\(ns.domain)#\(ns.code)\n\(String(describing: error))"
            self.recordError(kind: kind, message: message, stack: stack, fingerprint: fingerprint(kind, place),
                             handled: true, fatal: false, properties: properties, at: at)
        }
    }

    /// Forgets the user and starts a new anonymous visitor and visit. The phone's notifications move to the new visitor,
    /// so the person who signed out no longer gets them here.
    func reset() {
        call("reset") { _ in
            self.erase(Keys.userId)
            self.erase(Keys.anonymousId)
            self.erase(Keys.session)
            self.messages?.clear()
            self.env.scheduler.execute { self.syncPush(nil) }
        }
    }

    /// The campaign tags of a link that opened the app, for the visit.
    func openedWith(_ link: String?) {
        guard let campaign = campaignOf(link) else { return }
        locked { linkCampaign = campaign }
    }

    // MARK: - push

    func setPushToken(_ token: String, _ provider: PushProvider, _ callback: ((Bool) -> Void)?) {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            log("setPushToken needs the token from Apple or Firebase")
            return answer(callback, false)
        }
        guard locked({ config?.enabled == true && !closed }) else { return answer(callback, false) }
        env.scheduler.execute { [weak self] in
            guard let self = self else { return }
            self.locked {
                let saved = self.pushRegistration()
                if saved?.token != value || saved?.provider != provider.rawValue {
                    self.write(Keys.push, PushRegistration(token: value, provider: provider.rawValue, sentFor: nil).text)
                }
            }
            self.syncPush(callback)
        }
    }

    func removePushToken(_ callback: ((Bool) -> Void)?) {
        guard locked({ config?.enabled == true && !closed }) else { return answer(callback, false) }
        env.scheduler.execute { [weak self] in
            guard let self = self else { return }
            let saved: PushRegistration? = self.locked {
                let saved = self.pushRegistration()
                if saved != nil { self.erase(Keys.push) }
                return saved
            }
            self.answer(callback, saved.map { self.sendPush("unsubscribe", $0) } ?? false)
        }
    }

    /// For one of Observa's notifications: reports its open (once per message), keeps the link's campaign tags for the
    /// visit, and returns the link to open in the app. Nil for any other notification.
    func notificationOpened(_ data: [AnyHashable: Any]?) -> String? {
        guard let data = data, text(data["observa"]) == "1" else { return nil }
        let link = text(data["link"]).flatMap { $0.isEmpty ? nil : $0 }
        if let campaign = campaignOf(link) { locked { linkCampaign = campaign } }
        let click = text(data["click"]) ?? ""
        let id = text(data["messageId"]).flatMap { $0.isEmpty ? nil : $0 } ?? click
        let (first, transport, on): (Bool, Transport?, Bool) = locked {
            let first = !reportedOpens.contains(id)
            if first {
                reportedOpens.append(id)
                if reportedOpens.count > 100 { reportedOpens.removeFirst() }
            }
            return (first, self.transport, config?.enabled == true && !closed)
        }
        let lower = click.lowercased()
        if first, on, let transport = transport, lower.hasPrefix("https://") || lower.hasPrefix("http://") {
            env.scheduler.execute { [weak self] in
                let status = transport.send(url: click, body: Data()).status
                self?.log("notification open reported (\(status))")
            }
        }
        return link
    }

    private func text(_ value: Any?) -> String? {
        switch value {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    private func answer(_ callback: ((Bool) -> Void)?, _ ok: Bool) {
        callback?(ok)
    }

    private func pushRegistration() -> PushRegistration? { PushRegistration.parse(cache[Keys.push]) }

    /// Who the phone's notifications are for now.
    private func pushOwner() -> String { cache[Keys.userId].map { "u:\($0)" } ?? "a:\(anonymousId())" }

    /// Sends the saved token unless Observa already has it for whoever is signed in now: after a new token, a sign-in, a
    /// sign-out, or a failed try. On the SDK's queue.
    private func syncPush(_ callback: ((Bool) -> Void)?) {
        let state: (PushRegistration, String)? = locked {
            guard let saved = pushRegistration(), ready, config?.enabled == true, !closed else { return nil }
            return (saved, pushOwner())
        }
        guard let (saved, owner) = state else { return answer(callback, false) }
        if saved.sentFor == owner { return answer(callback, true) }
        let ok = sendPush("subscribe", saved)
        if ok {
            locked {
                if let latest = pushRegistration(), latest.token == saved.token, pushOwner() == owner {
                    write(Keys.push, PushRegistration(token: latest.token, provider: latest.provider, sentFor: owner).text)
                }
            }
        }
        answer(callback, ok)
    }

    private func sendPush(_ action: String, _ registration: PushRegistration) -> Bool {
        let request: (Transport, Data)? = locked {
            guard let transport = transport, let config = config else { return nil }
            var device: [String: Any] = ["provider": registration.provider, "token": registration.token]
            if action == "subscribe" {
                device["name"] = env.deviceName()
                if let version = app["version"] { device["appVersion"] = version }
            }
            var body: [String: Any] = ["key": config.key, "action": action, "anonymousId": anonymousId(), "device": device]
            if let userId = cache[Keys.userId] { body["userId"] = userId }
            return jsonData(body).map { (transport, $0) }
        }
        guard let (transport, body) = request else { return false }
        let answer = transport.send(url: endpoint + pushPath, body: body)
        let ok = (200..<300).contains(answer.status)
        log("push token \(action): \(ok ? "done" : "not done (\(answer.status))")")
        if !ok, (400..<500).contains(answer.status), answer.status != 408, answer.status != 429 {
            warnOnce("push-\(answer.status)",
                     "Observa refused the push token (\(answer.status)\(answer.body.map { ": \($0)" } ?? "")).")
        }
        return ok
    }

    // MARK: - visitor header

    /// `<anonymousId>;<sessionId>`, or nil before the client is ready. Never the user id.
    func visitorHeader() -> String? {
        locked {
            guard config?.enabled == true, ready, !closed else { return nil }
            return "\(anonymousId());\(touchSession(env.now()).id)"
        }
    }

    /// The header for a request to `url` when its host is one of `visitorHosts`, else an empty dictionary.
    func visitorHeaders(_ url: String) -> [String: String] {
        guard isOwnServer(url), let value = visitorHeader() else { return [:] }
        return [visitorHeaderName: value]
    }

    private func isOwnServer(_ url: String) -> Bool {
        let text = url.trimmingCharacters(in: .whitespaces)
        guard let match = try? NSRegularExpression(pattern: "^https?://([^/?#:]+)", options: .caseInsensitive)
            .firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return false }
        let host = text[range].lowercased()
        return locked { visitorHosts }.contains { pattern in
            pattern.hasPrefix("*.") ? host.hasSuffix(String(pattern.dropFirst())) : host == pattern
        }
    }

    // MARK: - flush, stats, shutdown

    /// Starts sending what is queued, on the SDK's queue.
    func flush() {
        env.scheduler.execute { [weak self] in self?.pump() }
    }

    /// Sends what is queued and waits until the queue is empty or Observa can't be reached, at most `timeout`. Never on
    /// the main thread: it waits for the network.
    @discardableResult
    func flushAndWait(_ timeout: TimeInterval) -> Bool {
        guard locked({ config?.enabled == true }) else { return true }
        guard awaitReady(timeout) else { return false }
        let done = DispatchSemaphore(value: 0)
        let idle: Bool = locked {
            if queue.isEmpty && inFlight == nil { return true }
            idleWaiters.append(done)
            retryAt = .distantPast
            return false
        }
        if idle { return true }
        flush()
        let finished = done.wait(timeout: .now() + timeout) == .success
        return locked {
            idleWaiters.removeAll { $0 === done }
            return finished && queue.isEmpty
        }
    }

    func stats() -> ObservaStats {
        locked {
            ObservaStats(queued: queue.count + (inFlight?.count ?? 0), sent: sent, rejected: rejected, dropped: dropped,
                         retried: retried)
        }
    }

    /// Stops timers and listeners, sends what it can within `timeout` and keeps the rest for the next launch.
    func shutdown(_ timeout: TimeInterval) {
        guard !locked({ closed }) else { return }
        flushAndWait(timeout)
        locked {
            closed = true
            timer?.cancel()
            timer = nil
            teardown.forEach { $0.cancel() }
            teardown.removeAll()
            messages?.stop()
            saveQueue(now: true)
        }
    }

    // MARK: - the app on screen and off

    /// Under the lock.
    private func onAppState(_ state: AppState, _ at: Date) {
        let lifecycle = config?.trackAppLifecycle == true
        if state == .active {
            if !opened {
                opened = true
                if lifecycle { enqueue("app.opened", ["fromBackground": false], nil, at) }
            } else if appState == .background {
                retryAt = .distantPast // the network may be back: try at once rather than after the backoff
                if lifecycle { enqueue("app.opened", ["fromBackground": true], nil, at) }
                env.scheduler.execute { [weak self] in self?.pump() }
                env.scheduler.execute { [weak self] in self?.syncPush(nil) }
                if config?.inAppMessages == true { messages?.soon(0) }
            }
            appState = .active
            messages?.appShown()
        } else if appState != .background {
            appState = .background
            if lifecycle { enqueue("app.backgrounded", [:], nil, at) }
            // iOS may stop the app at any moment now: keep the queue, then try to send it.
            saveQueue(now: true)
            env.scheduler.execute { [weak self] in self?.pump() }
        }
    }

    // MARK: - errors

    /// On the crashing thread, before the process ends: the error is saved for the next launch.
    private func onCrash(_ report: CrashReport) {
        // Never report the SDK's own failure while reporting; and the lock may be held by the thread that crashed.
        guard lock.lock(before: Date(timeIntervalSinceNow: 0.5)) else { return }
        defer { lock.unlock() }
        guard !reportingCrash, ready, !closed else { return }
        reportingCrash = true
        recordError(kind: report.kind, message: report.message, stack: report.stack,
                    fingerprint: fingerprint(report.kind, topFrames(report.stack, skipping: ["$s7Observa"])),
                    handled: false, fatal: true, properties: nil, at: env.now())
        saveQueue(now: true)
        lock.unlock()
        // A moment for the batch to leave, when the network is quick; the saved copy covers the rest. What left is taken
        // off the saved copy at once: the process ends before the usual save.
        let sentInTime = flushAndWait(crashWait)
        lock.lock()
        if sentInTime { saveQueue(now: true) }
        reportingCrash = false
    }

    private func recordError(kind: String, message: String?, stack: [String], fingerprint: String, handled: Bool,
                             fatal: Bool, properties: [String: Any?]?, at: Date) {
        guard let config = config else { return }
        errorTimes.removeAll { at.timeIntervalSince($0) >= 60 }
        if errorTimes.count >= config.maxErrorsPerMinute {
            drop(1, "too many errors this minute")
            return
        }
        errorTimes.append(at)
        var body = properties ?? [:]
        body["kind"] = kind
        if let message = truncate(message, maxMessage) { body["message"] = message }
        if !stack.isEmpty { body["stack"] = truncate(stack.joined(separator: "\n"), maxStack) }
        body["fingerprint"] = fingerprint
        body["level"] = fatal ? "FATAL" : "ERROR"
        body["handled"] = handled
        if !handled { body["thread"] = Thread.isMainThread ? "main" : (Thread.current.name ?? "") }
        if let service = service { body["service"] = service }
        if let screen = currentScreen { body["screen"] = screen }
        enqueue("$error", body, nil, at)
    }

    // MARK: - queue

    /// Runs `fn` now when the saved state is read, else holds it (with the time of the call) until it is.
    private func call(_ operation: String, _ fn: @escaping (Date) -> Void) {
        locked {
            guard config?.enabled == true, !closed else { return }
            let at = env.now()
            if ready { return fn(at) }
            guard early.count < maxEarlyCalls else { return drop(1, "too many calls before the client was ready") }
            early.append { [weak self] in self?.locked { fn(at) } }
        }
    }

    /// Under the lock.
    private func enqueue(_ type: String, _ body: [String: Any?], _ attributes: [String: Any?]?, _ at: Date) {
        guard !closed, let config = config else { return }
        guard type.count <= maxTypeLength,
              eventType.firstMatch(in: type, range: NSRange(type.startIndex..., in: type)) != nil else {
            return reject(1, "invalid event type \"\(type)\" (use dotted lowercase, e.g. booking.confirmed)")
        }
        let session = touchSession(at)
        var subject: [String: Any] = ["anonymousId": anonymousId()]
        if let userId = cache[Keys.userId] { subject["userId"] = userId }
        var event: [String: Any] = [
            "id": uuid(),
            "type": type,
            "occurredAt": iso(at),
            "platform": env.platform,
            "sessionId": session.id,
            "subject": subject,
            "body": jsonObject(body),
            "context": context(session),
        ]
        if let attributes = attributes, !attributes.isEmpty { event["attributes"] = jsonObject(attributes) }
        guard let data = jsonData(event) else { return reject(1, "event \"\(type)\" has data that cannot be sent as JSON") }
        guard data.count <= maxEventBytes else {
            return reject(1, "event \"\(type)\" is larger than \(maxEventBytes) bytes: send ids and the values you need")
        }
        queue.append(Entry(event: event, bytes: data.count))
        trimQueue()
        scheduleSave()
        if queue.count >= config.maxBatchSize { env.scheduler.execute { [weak self] in self?.pump() } }
    }

    /// Sends batches one at a time until the queue is empty or a send fails. On the SDK's queue.
    private func pump() {
        while sendNextBatch() {}
        locked {
            guard inFlight == nil else { return }
            idleWaiters.forEach { $0.signal() }
            idleWaiters.removeAll()
        }
    }

    /// One batch; true to go on with the next.
    private func sendNextBatch() -> Bool {
        let request: ([Entry], Data, Transport)? = locked {
            guard let config = config, let transport = transport, ready, inFlight == nil, !queue.isEmpty,
                  env.now() >= retryAt else { return nil }
            let limit = splitTo > 0 ? min(splitTo, config.maxBatchSize) : config.maxBatchSize
            let batch = take(limit)
            inFlight = batch
            let envelope: [String: Any] = ["key": config.key, "sentAt": iso(env.now()), "events": batch.map { $0.event }]
            guard let body = jsonData(envelope) else {
                inFlight = nil
                reject(batch.count, "a batch could not be written as JSON")
                return nil
            }
            return (batch, body, transport)
        }
        guard let (batch, body, transport) = request else { return false }
        let answer = transport.send(url: endpoint + path, body: body)
        return locked {
            defer {
                inFlight = nil
                scheduleSave()
            }
            return handle(batch, answer)
        }
    }

    private func handle(_ batch: [Entry], _ answer: TransportResponse) -> Bool {
        let status = answer.status
        if (200..<300).contains(status) {
            let refused = min(batch.count, reportRejections(batch, answer.body))
            sent += batch.count - refused
            rejected += refused
            log("sent \(batch.count - refused) events" + (refused > 0 ? ", \(refused) refused" : ""))
            // A campaign may answer one of these events with an in-app message: look a moment later.
            if config?.inAppMessages == true, batch.contains(where: { entry in
                let type = entry.event["type"] as? String ?? ""
                return !type.hasPrefix("$") && !automatic.contains(type)
            }) {
                messages?.soon(messageDelay)
            }
            attempt = 0
            retryAt = .distantPast
            splitTo = 0
            return true
        }
        if isRetryable(status) {
            requeue(batch)
            attempt += 1
            retried += 1
            let after = status == 429 || status == 503 ? answer.retryAfter : 0
            let wait = max(backoff(attempt), after)
            retryAt = env.now().addingTimeInterval(wait)
            _ = env.scheduler.schedule(after: wait) { [weak self] in self?.pump() }
            log("send failed (status \(status)); retry #\(attempt) in \(Int(wait * 1000)) ms")
            return false
        }
        if status == 413 && batch.count > 1 {
            requeue(batch)
            splitTo = (batch.count + 1) / 2
            log("batch too large; sending \(splitTo) events at a time")
            return true
        }
        reject(batch.count, "Observa refused a batch of \(batch.count) (status \(status))")
        if status == 401 || status == 403 {
            warnOnce("auth", "Observa refused the key (status \(status)): check it is the source's publishable key "
                + "(pk_…). Events are not being stored.")
        }
        splitTo = 0
        return true
    }

    private func take(_ limit: Int) -> [Entry] {
        var bytes = 64
        var n = 0
        while n < queue.count && n < limit {
            let size = queue[n].bytes + 1
            if n > 0 && bytes + size > maxRequestBytes { break }
            bytes += size
            n += 1
        }
        let batch = Array(queue.prefix(n))
        queue.removeFirst(n)
        return batch
    }

    private func reportRejections(_ batch: [Entry], _ body: String?) -> Int {
        guard let outcome = parseObject(body) else { return 0 }
        let refused = (outcome["rejected"] as? NSNumber)?.intValue ?? 0
        if refused > 0, config?.debug == true {
            for error in outcome["errors"] as? [[String: Any]] ?? [] {
                let index = (error["index"] as? NSNumber)?.intValue ?? -1
                let reasons = (error["reasons"] as? [[String: Any]] ?? [])
                    .map { "\(($0["field"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "event") \($0["message"] as? String ?? "")" }
                    .joined(separator: "; ")
                let type = batch.indices.contains(index) ? batch[index].event["type"] as? String ?? "?" : "?"
                log("rejected \"\(type)\" (#\(index)): \(reasons)")
            }
        }
        return refused
    }

    private func requeue(_ batch: [Entry]) {
        queue.insert(contentsOf: batch, at: 0)
        trimQueue()
    }

    private func trimQueue() {
        let max = config?.maxQueueSize ?? 1_000
        if queue.count > max {
            let overflow = queue.count - max
            queue.removeFirst(overflow)
            drop(overflow, "queue full; dropped oldest events")
        }
    }

    private func drop(_ count: Int, _ reason: String) {
        dropped += count
        log("dropped \(count): \(reason)")
    }

    private func reject(_ count: Int, _ reason: String) {
        rejected += count
        log("rejected \(count): \(reason)")
    }

    // MARK: - saving

    private func scheduleSave() {
        guard storage != nil, saveTimer == nil else { return }
        saveTimer = env.scheduler.schedule(after: saveDelay) { [weak self] in
            self?.locked {
                self?.saveTimer = nil
                self?.saveQueue(now: false)
            }
        }
    }

    /// The batch on its way and the queue, newest kept when space runs out. Under the lock.
    private func saveQueue(now: Bool) {
        guard let store = storage, let config = config else { return }
        saveTimer?.cancel()
        saveTimer = nil
        let all = (inFlight ?? []) + queue
        if all.isEmpty {
            cache[Keys.queue] = nil
            store.remove(Keys.queue, now: now)
            return
        }
        var kept: [[String: Any]] = []
        var bytes = 0
        for entry in all.reversed() {
            if bytes + entry.bytes > maxSavedBytes { break }
            kept.append(entry.event)
            bytes += entry.bytes
        }
        guard let value = jsonText(["key": config.key, "events": Array(kept.reversed())] as [String: Any]) else { return }
        cache[Keys.queue] = value
        store.put(Keys.queue, value, now: now)
    }

    // MARK: - identity

    private func write(_ key: String, _ value: String) {
        cache[key] = value
        storage?.put(key, value, now: false)
    }

    private func erase(_ key: String) {
        cache[key] = nil
        storage?.remove(key, now: false)
    }

    /// Who asks for messages: only once the saved state is read, so the anonymous id is this phone's own.
    private func messageContext() -> MessageContext? {
        locked {
            guard let config = config, config.enabled, ready, !closed else { return nil }
            return MessageContext(endpoint: endpoint, key: config.key, anonymousId: anonymousId())
        }
    }

    private func anonymousId() -> String {
        if let id = cache[Keys.anonymousId] { return id }
        let id = uuid()
        write(Keys.anonymousId, id)
        return id
    }

    private func touchSession(_ at: Date) -> Session {
        let timeout = config?.sessionTimeout ?? 30 * 60
        let time = at.timeIntervalSince1970 * 1000
        var session = Session.parse(cache[Keys.session])
        let campaign = linkCampaign
        linkCampaign = nil
        if session == nil || time - session!.lastActivity > timeout * 1000 {
            session = Session(id: uuid(), lastActivity: time, campaign: campaign)
        } else if let campaign = campaign {
            session!.campaign = campaign // a later link in the same visit counts (the last click)
        }
        session!.lastActivity = max(session!.lastActivity, time)
        write(Keys.session, session!.text)
        return session!
    }

    private func context(_ session: Session) -> [String: Any] {
        var context: [String: Any] = ["library": ["name": library, "version": sdkVersion]]
        // Observa keeps the service in its own column, as it does for the server SDKs: Errors groups by it.
        if let service = service { context["service"] = service }
        for (key, value) in env.device() { context[key] = jsonValue(value) }
        if !app.isEmpty { context["app"] = app }
        if let name = currentScreen {
            var screen = context["screen"] as? [String: Any] ?? [:]
            screen["name"] = name
            context["screen"] = screen
        }
        if let campaign = session.campaign { context["campaign"] = campaign }
        return context
    }

    // MARK: - utilities

    private func clean(_ values: [String: String?]) -> [String: Any?] {
        values.compactMapValues { value in value.flatMap { $0.isEmpty ? nil : $0 } }
    }

    private func warnOnce(_ kind: String, _ message: String) {
        let first = locked { warned.insert(kind).inserted }
        if first { env.warn(message) }
    }

    private func log(_ message: String) {
        if config?.debug == true { env.log(message) }
    }
}

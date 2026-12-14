import Foundation

private let messagesPath = "/ingest/v1/client/messages"
private let shownKeep = 100
/// Fetches are at least this far apart, however often something asks for one.
let minimumGap: TimeInterval = 30

/// Who is asking, and where Observa is.
struct MessageContext {
    let endpoint: String
    let key: String
    let anonymousId: String
}

/// A message as Observa sends it: the public one, and where the SDK reports it shown and clicked.
final class WireMessage {
    var message: InAppMessage
    let shown: String?
    let click: String?

    init(_ message: InAppMessage, shown: String?, click: String?) {
        self.message = message
        self.shown = shown
        self.click = click
    }
}

/// The saved state the client reads at start and writes through.
struct SavedState {
    let get: (String) -> String?
    let put: (String, String) -> Void
}

/// The person's in-app messages on this phone: fetched from Observa at start, when the app comes back to the front, and
/// soon after sign-in or an event a campaign may answer; the newest pop-up not yet shown is shown over the app, one at a
/// time; the inbox is kept for the app to list. Never throws: a failed fetch leaves the last list.
///
/// Everything but the reads runs on the SDK's one queue, so nothing here needs a lock beyond the list, which the app
/// reads from any thread.
final class MessageCenter {
    private let env: Environment
    private let transport: Transport
    private let context: () -> MessageContext?
    private let saved: SavedState
    private let popups: Bool
    private let onMessage: ((InAppMessage) -> Bool)?
    private let onClick: ((InAppMessage) -> Bool)?
    private let log: (String) -> Void

    private let listLock = NSLock()
    private var wire: [WireMessage] = []
    private var listeners: [UUID: ([InAppMessage]) -> Void] = [:]
    private var showing: Cancellable?
    private var last = Date.distantPast
    private var timer: Cancellable?
    private var stopped = false

    init(env: Environment, transport: Transport, context: @escaping () -> MessageContext?, saved: SavedState,
         popups: Bool, onMessage: ((InAppMessage) -> Bool)?, onClick: ((InAppMessage) -> Bool)?,
         log: @escaping (String) -> Void) {
        self.env = env
        self.transport = transport
        self.context = context
        self.saved = saved
        self.popups = popups
        self.onMessage = onMessage
        self.onClick = onClick
        self.log = log
    }

    private var list: [WireMessage] {
        get {
            listLock.lock()
            defer { listLock.unlock() }
            return wire
        }
        set {
            listLock.lock()
            wire = newValue
            listLock.unlock()
        }
    }

    /// The inbox, newest first, as last fetched.
    func inbox() -> [InAppMessage] { list.filter { $0.message.inbox }.map { $0.message } }

    func unread() -> Int { list.filter { $0.message.inbox && !$0.message.read }.count }

    func addListener(_ listener: @escaping ([InAppMessage]) -> Void) -> UUID {
        let id = UUID()
        listLock.lock()
        listeners[id] = listener
        listLock.unlock()
        return id
    }

    func removeListener(_ id: UUID) {
        listLock.lock()
        listeners[id] = nil
        listLock.unlock()
    }

    /// Fetches now, then calls `done` (on the SDK's queue).
    func refresh(_ done: (() -> Void)? = nil) {
        env.scheduler.execute { [self] in
            fetchNow()
            done?()
        }
    }

    /// Fetches in `delay`, or when the last fetch is `minimumGap` old if that is later; one at a time.
    func soon(_ delay: TimeInterval) {
        env.scheduler.execute { [self] in
            guard !stopped, timer == nil else { return }
            let wait = max(delay, last.addingTimeInterval(minimumGap).timeIntervalSince(env.now()), 0)
            timer = env.scheduler.schedule(after: wait) { [self] in
                timer = nil
                fetchNow()
            }
        }
    }

    /// The app came to the front: a pop-up that waited can show now.
    func appShown() {
        env.scheduler.execute { [self] in showNext() }
    }

    func mark(_ id: String, _ action: String) {
        env.scheduler.execute { [self] in
            guard let context = context(), let message = list.first(where: { $0.message.id == id }) else { return }
            if action == "delete" {
                list = list.filter { $0 !== message }
            } else {
                message.message.read = action == "read"
                list = list
            }
            changed()
            let body: [String: Any] = ["key": context.key, "anonymousId": context.anonymousId, "id": id, "action": action]
            guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
            let answer = transport.send(url: context.endpoint + messagesPath, body: data)
            if !(200..<300).contains(answer.status) { log("marking a message failed (status \(answer.status))") }
        }
    }

    /// A new person on this phone (sign-out): their messages are not this one's.
    func clear() {
        env.scheduler.execute { [self] in
            hide()
            list = []
            last = .distantPast
            changed()
        }
    }

    func stop() {
        env.scheduler.execute { [self] in
            stopped = true
            timer?.cancel()
            timer = nil
            hide()
        }
    }

    private func fetchNow() {
        guard !stopped, let context = context() else { return }
        last = env.now()
        let url = context.endpoint + messagesPath + "?key=" + encode(context.key) + "&anonymousId="
            + encode(context.anonymousId)
        let answer = transport.get(url: url)
        guard (200..<300).contains(answer.status), let body = answer.body?.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let messages = json["messages"] as? [Any] else {
            log("messages not fetched (status \(answer.status))")
            return
        }
        guard !stopped else { return }
        list = messages.compactMap { MessageCenter.parse($0 as? [String: Any]) }
        changed()
        showNext()
    }

    /// The newest pop-up this phone has not shown, if none is showing, the app is on screen and lets it.
    private func showNext() {
        guard popups, !stopped, showing == nil else { return }
        let shown = shownIds()
        guard let next = list.first(where: { $0.message.popup && !shown.contains($0.message.id) }) else { return }
        if let onMessage = onMessage {
            var show = true
            onMainAndWait { show = onMessage(next.message) }
            if !show { return }
        }
        var done = false
        let once: (@escaping () -> Void) -> Void = { [self] fn in
            env.scheduler.execute {
                guard !done else { return }
                done = true
                fn()
            }
        }
        guard let hide = env.showMessage(next.message, clicked: { once { [self] in clicked(next) } },
                                         closed: { once { [self] in closed() } }) else { return }
        showing = hide
        remember(next.message.id)
        report(next.shown)
        next.message.popup = false
    }

    private func clicked(_ message: WireMessage) {
        report(message.click)
        message.message.read = true
        list = list
        changed()
        hide()
        var open = true
        if let onClick = onClick { onMainAndWait { open = onClick(message.message) } }
        if open, let url = safeUrl(message.message.url) { env.openUrl(url) }
        showNext()
    }

    private func closed() {
        hide()
        showNext()
    }

    private func hide() {
        let hide = showing
        showing = nil
        hide?.cancel()
    }

    private func changed() {
        let inbox = self.inbox()
        listLock.lock()
        let all = Array(listeners.values)
        listLock.unlock()
        guard !all.isEmpty else { return }
        env.onMain { all.forEach { $0(inbox) } }
    }

    /// The app's hooks run on the main thread, where they may read its screens; the SDK's queue waits for them.
    private func onMainAndWait(_ task: @escaping () -> Void) {
        if Thread.isMainThread { return task() }
        let done = DispatchSemaphore(value: 0)
        env.onMain {
            task()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
    }

    /// A report to one of the message's signed links; nothing to read back.
    private func report(_ url: String?) {
        guard let url = url, !url.isEmpty else { return }
        if transport.send(url: url, body: Data()).status == 0 { log("report not sent: \(url)") }
    }

    private func shownIds() -> [String] {
        guard let text = saved.get(Keys.shown), let data = text.data(using: .utf8),
              let ids = (try? JSONSerialization.jsonObject(with: data)) as? [String] else { return [] }
        return ids
    }

    private func remember(_ id: String) {
        let ids = Array((shownIds() + [id]).suffix(shownKeep))
        if let data = try? JSONSerialization.data(withJSONObject: ids), let text = String(data: data, encoding: .utf8) {
            saved.put(Keys.shown, text)
        }
    }

    private func encode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    static func parse(_ json: [String: Any]?) -> WireMessage? {
        guard let json = json, let id = json["id"] as? String, !id.isEmpty, let body = json["body"] as? String else {
            return nil
        }
        let text = { (name: String) -> String? in (json[name] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let display = json["display"] as? [String: Any] ?? [:]
        let message = InAppMessage(
            id: id,
            language: text("language") ?? "en",
            title: text("title"),
            body: body,
            image: text("image"),
            button: text("button"),
            url: text("url"),
            display: InAppMessage.Display(
                layout: display["layout"] as? String ?? "modal",
                background: display["background"] as? String ?? "#ffffff",
                text: display["text"] as? String ?? "#111827",
                accent: display["accent"] as? String ?? "#0f766e",
                radius: (display["radius"] as? NSNumber)?.intValue ?? 12
            ),
            popup: json["popup"] as? Bool ?? false,
            inbox: json["inbox"] as? Bool ?? false,
            read: json["read"] as? Bool ?? false,
            createdAt: text("createdAt") ?? "",
            expiresAt: text("expiresAt") ?? ""
        )
        return WireMessage(message, shown: text("shown"), click: text("click"))
    }
}

/// A link the button may open: a web page or one of the app's own links (`myapp://offers`); never a script.
func safeUrl(_ url: String?) -> String? {
    guard let value = url?.trimmingCharacters(in: .whitespaces), let colon = value.firstIndex(of: ":") else { return nil }
    let scheme = value[..<colon].lowercased()
    guard let first = scheme.first, first.isLetter,
          scheme.allSatisfy({ $0.isLetter || $0.isNumber || "+.-".contains($0) }),
          !["javascript", "data", "file", "vbscript", "blob", "about"].contains(scheme) else { return nil }
    return value
}

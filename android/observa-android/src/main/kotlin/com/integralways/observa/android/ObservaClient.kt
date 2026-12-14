package com.integralways.observa.android

import org.json.JSONArray
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

internal const val SDK_VERSION = "0.1.0"
internal const val LIBRARY = "observa-android"
internal const val VISITOR_HEADER = "Observa-Visitor"

/** Must match ClientEvent.TYPE_PATTERN on the server. */
private val EVENT_TYPE = Regex("^(\\$[a-z][a-z0-9_]*(\\.[a-z0-9_]+)*|[a-z][a-z0-9_]*(\\.[a-z0-9_]+)+)$")
private const val MAX_TYPE_LENGTH = 128
private const val PATH = "/ingest/v1/client/events"
private const val PUSH_PATH = "/ingest/v1/client/push"
private const val MAX_EVENT_BYTES = 32 * 1024
/** A request stays under 512 KB (contract §5), with room for the envelope. */
private const val MAX_REQUEST_BYTES = 512 * 1024 - 1024
/** What is kept on the phone for the next launch. */
private const val MAX_SAVED_BYTES = 512 * 1024
/** Calls made before the saved state is read are held, at most this many. */
private const val MAX_EARLY_CALLS = 1_000
private const val SAVE_DELAY_MS = 1_000L
/** How long a crashing thread waits for the SDK to record its error. */
private const val CRASH_WAIT_MS = 2_000L
/** How long after sign-in or one of the app's events the SDK looks for messages a campaign may have sent. */
private const val MESSAGE_DELAY_MS = 4_000L
/** Events the SDK records by itself: a campaign doesn't answer them, so they don't prompt a look for messages. */
private val AUTOMATIC = setOf("screen.viewed", "app.opened", "app.backgrounded", "app.installed", "app.updated")

internal object Keys {
    const val ANONYMOUS_ID = "observa.aid"
    const val USER_ID = "observa.uid"
    const val SESSION = "observa.session"
    const val QUEUE = "observa.queue"
    const val APP = "observa.app"
    const val PUSH = "observa.push"
    /** The in-app pop-ups this phone has shown, newest last. */
    const val SHOWN = "observa.shown"
    val ALL = listOf(ANONYMOUS_ID, USER_ID, SESSION, QUEUE, APP, PUSH, SHOWN)
}

private class Entry(val event: JSONObject, val bytes: Int)

private class Session(val id: String, var lastActivity: Long, var campaign: Map<String, String>?) {
    fun toJson(): String = JSONObject().put("id", id).put("lastActivity", lastActivity)
        .also { json -> campaign?.let { json.put("campaign", JSONObject(it)) } }.toString()

    companion object {
        fun parse(text: String?): Session? = try {
            val json = JSONObject(text ?: return null)
            val campaign = json.optJSONObject("campaign")?.let { c -> c.keys().asSequence().associateWith { c.getString(it) } }
            Session(json.getString("id"), json.getLong("lastActivity"), campaign)
        } catch (e: Exception) {
            null
        }
    }
}

/** The phone's push token as last given, and for whom Observa has it (`u:<userId>` or `a:<anonymousId>`), if anyone. */
private class PushRegistration(val token: String, val provider: String, val sentFor: String?) {
    fun toJson(): String = JSONObject().put("token", token).put("provider", provider)
        .also { if (sentFor != null) it.put("sentFor", sentFor) }.toString()

    companion object {
        fun parse(text: String?): PushRegistration? = try {
            val json = JSONObject(text ?: return null)
            val token = json.optString("token")
            if (token.isEmpty()) null else PushRegistration(token, json.optString("provider", "fcm"),
                json.optString("sentFor").ifEmpty { null })
        } catch (e: Exception) {
            null
        }
    }
}

/**
 * The client behind [Observa]. Every public method swallows its own errors: tracking must never break the app.
 *
 * State is guarded by one lock that is never held during a request. Requests, reading the saved state and timers run
 * on the SDK's own thread ([Environment.scheduler]); the app's threads only take the lock for a moment.
 *
 * Events wait in a bounded queue and are sent in batches; a failed batch is retried with backoff. The queue is also
 * kept on the phone, so events recorded offline, or just before the app was closed, are sent on the next launch with
 * the same ids (Observa stores each event once). Calls made while the saved state is read are held and run in order
 * afterwards, with the time they were made.
 */
internal class ObservaClient(private val env: Environment) {
    private val lock = Any()

    private var config: ObservaConfig? = null
    private var endpoint = ""
    private var visitorHosts: List<String> = emptyList()
    private var service: String? = null
    private var app: Map<String, String> = emptyMap()
    private var transport: Transport? = null
    private var storage: KeyValueStore? = null

    /** The saved state, read once at start and written through. */
    private val cache = HashMap<String, String>()
    @Volatile private var ready = false
    private var early = ArrayList<() -> Unit>()
    private val started = CountDownLatch(1)
    private var startedAt = 0L

    private val queue = ArrayDeque<Entry>()
    /** The batch on its way: saved with the queue, so a kill mid-request does not lose it. */
    private var inFlight: List<Entry>? = null
    private var attempt = 0
    private var retryAt = 0L
    private var splitTo = 0
    @Volatile private var closed = false
    private val warned = HashSet<String>()
    private var sent = 0
    private var rejected = 0
    private var dropped = 0
    private var retried = 0
    /** Waiting for the queue to empty, or for a send to fail: [flush] and [shutdown]. */
    private val idleWaiters = ArrayList<CountDownLatch>()

    private var timer: Cancellable? = null
    private var saveTimer: Cancellable? = null
    private val teardown = ArrayList<Cancellable>()
    private var appState = AppState.ACTIVE
    /** An activity has been seen since the process started. */
    private var opened = false
    private var currentScreen: String? = null
    private var linkCampaign: Map<String, String>? = null
    private val errorTimes = ArrayDeque<Long>()
    private val reportedOpens = LinkedHashSet<String>()
    /** The person's in-app messages; null until `init`, and when the SDK is off. */
    @Volatile internal var messages: MessageCenter? = null

    // ---- start ----

    fun init(config: ObservaConfig) = guard("init") {
        synchronized(lock) {
            if (this.config != null || closed) {
                log(if (closed) "init after shutdown; ignoring" else "init called twice; ignoring")
                return@guard
            }
            require(config.key.isNotBlank() && config.endpoint.isNotBlank()) { "key and endpoint are required" }
            if (config.key.startsWith("sk_")) {
                // Anyone can read the keys inside an app, and Observa refuses a secret key from a client anyway.
                env.warn("a secret key (sk_…) must never be in an app. Observa is off; use the source's publishable " +
                    "key (pk_…) here, and rotate the secret key if this build was shared.")
                return@guard
            }
            config.maxBatchSize = config.maxBatchSize.coerceIn(1, 100)
            config.maxQueueSize = config.maxQueueSize.coerceAtLeast(1)
            config.maxErrorsPerMinute = config.maxErrorsPerMinute.coerceAtLeast(0)
            this.config = config
            if (!config.enabled) {
                log("disabled: nothing is recorded or sent")
                started.countDown()
                return@guard
            }
            endpoint = config.endpoint.trim().trimEnd('/')
            visitorHosts = config.visitorHosts.map { it.trim().lowercase(Locale.ROOT) }.filter { it.isNotEmpty() }
            app = HashMap(env.app()).apply {
                config.appVersion?.let { put("version", it) }
                config.appBuild?.let { put("build", it) }
            }.filterValues { it.isNotEmpty() }
            service = config.service ?: app["id"]
            transport = env.transport(config.requestTimeoutMs)
            storage = env.storage()
            startedAt = env.now()
            if (storage == null) {
                env.warn("no storage: every launch is a new visitor, and events not yet sent are lost when the app closes.")
            }
            messages = MessageCenter(
                env, transport!!, ::messageContext,
                object : SavedState {
                    override fun get(key: String): String? = synchronized(lock) { cache[key] }
                    override fun put(key: String, value: String) = synchronized(lock) { write(key, value) }
                },
                config.inAppMessages, config.onInAppMessage, config.onInAppClick,
            ) { message, error -> log(message, error) }
            if (config.captureErrors) teardown += env.onUncaughtException { _, error -> onUncaught(error) }
            // Now, not once the saved state is read: the first activity may come before that.
            teardown += env.onAppState { state -> call("app state") { at -> onAppState(state, at) } }
            teardown += env.onActivity { shown -> call("activity") { at -> onActivity(shown, at) } }
        }
        env.scheduler.execute { start() }
    }

    /** Waits until the saved state is read and the client is running, at most `timeoutMs`. */
    fun awaitReady(timeoutMs: Long): Boolean = try {
        started.await(timeoutMs, TimeUnit.MILLISECONDS)
    } catch (e: InterruptedException) {
        Thread.currentThread().interrupt()
        false
    }

    private fun start() {
        try {
            storage?.let { store -> Keys.ALL.forEach { key -> read(store, key)?.let { cache[key] = it } } }
            val held: List<() -> Unit>
            synchronized(lock) {
                // Before the held calls run: they would make the visitor id that tells a first launch apart. Without
                // storage every launch looks like the first, so none is called an install.
                val firstLaunch = storage != null && !cache.containsKey(Keys.APP) && !cache.containsKey(Keys.ANONYMOUS_ID)
                restoreQueue()
                ready = true
                if (config!!.trackAppLifecycle) recordLaunch(firstLaunch)
                held = early
                early = ArrayList()
            }
            held.forEach { it() }
            synchronized(lock) {
                if (closed) return
                timer = env.scheduler.every(config!!.flushIntervalMs) { pump() }
            }
            pump()
            syncPush(null)
            if (config!!.inAppMessages && appState == AppState.ACTIVE) messages?.soon(1_000)
        } catch (e: Exception) {
            ready = true
            log("start failed", e)
        } finally {
            started.countDown()
        }
    }

    private fun read(store: KeyValueStore, key: String): String? = try {
        store.get(key)
    } catch (e: Exception) {
        log("could not read $key", e)
        null
    }

    /** Events a previous launch could not send go first, for the same key only. */
    private fun restoreQueue() {
        val raw = cache[Keys.QUEUE] ?: return
        val saved = try {
            JSONObject(raw)
        } catch (e: Exception) {
            return
        }
        if (saved.optString("key") != config?.key) return
        val events = saved.optJSONArray("events") ?: return
        val restored = (0 until events.length()).mapNotNull { i ->
            val event = events.optJSONObject(i)
            if (event != null && event.optString("id").isNotEmpty() && event.optString("type").isNotEmpty()) {
                Entry(event, utf8Length(event.toString()))
            } else {
                null
            }
        }
        restored.asReversed().forEach { queue.addFirst(it) }
        trimQueue()
        if (restored.isNotEmpty()) log("sending ${restored.size} events saved by the previous launch")
    }

    /**
     * `app.installed` on the first launch, `app.updated` when the version or build changed. An app that already had
     * Observa's visitor before it named its version counts as neither. `app.opened` waits for the first activity: Android
     * also starts the app's process for work nobody sees, e.g. a push message.
     */
    private fun recordLaunch(firstLaunch: Boolean) {
        val at = startedAt
        val version = app["version"]
        val build = app["build"]
        val previous = try {
            cache[Keys.APP]?.let { JSONObject(it) }
        } catch (e: Exception) {
            null
        }
        if (firstLaunch) {
            enqueue("app.installed", clean("version" to version, "build" to build), null, at)
        } else if (previous != null && (version != null || build != null) &&
            (previous.optString("version").ifEmpty { null } != version || previous.optString("build").ifEmpty { null } != build)
        ) {
            enqueue("app.updated", clean(
                "version" to version, "build" to build,
                "previousVersion" to previous.optString("version").ifEmpty { null },
                "previousBuild" to previous.optString("build").ifEmpty { null },
            ), null, at)
        }
        write(Keys.APP, JSONObject(clean("version" to version, "build" to build)).toString())
    }

    // ---- the public calls ----

    fun track(type: String, body: Map<String, Any?>, attributes: Map<String, Any?>?) = call("track") { at ->
        enqueue(type, body, attributes, at)
    }

    fun screen(name: String, properties: Map<String, Any?>) = call("screen") { at ->
        require(name.isNotBlank()) { "screen needs a name" }
        currentScreen = name
        enqueue("screen.viewed", properties + ("name" to name), null, at)
    }

    fun identify(userId: String, traits: Map<String, Any?>) = call("identify") { at ->
        require(userId.isNotEmpty()) { "userId is required" }
        write(Keys.USER_ID, userId)
        enqueue("\$identify", traits, null, at)
        env.scheduler.execute { syncPush(null) }
        if (config?.inAppMessages == true) messages?.soon(MESSAGE_DELAY_MS)
    }

    fun setProfile(properties: Map<String, Any?>) = call("setProfile") { at ->
        require(properties.isNotEmpty()) { "setProfile needs at least one property" }
        enqueue("\$profile.set", properties, null, at)
    }

    fun unsetProfile(names: List<String>) = call("unsetProfile") { at ->
        val list = names.filter { it.isNotEmpty() }
        require(list.isNotEmpty()) { "unsetProfile needs at least one property name" }
        enqueue("\$profile.unset", mapOf("properties" to list), null, at)
    }

    fun consent(channels: Map<String, Boolean>, options: ConsentOptions) = call("consent") { at ->
        require(channels.isNotEmpty()) { "consent needs at least one channel set to true or false" }
        val body = LinkedHashMap<String, Any?>()
        body["channels"] = channels
        options.topic?.let { body["topic"] = it }
        options.text?.let { body["text"] = it }
        options.form?.let { body["form"] = it }
        enqueue("\$consent.update", body, null, at)
    }

    fun captureError(error: Throwable, handled: Boolean, properties: Map<String, Any?>?) = call("captureError") { at ->
        recordError(error, handled, false, properties, at)
    }

    /**
     * Forgets the user and starts a new anonymous visitor and visit. The phone's notifications move to the new visitor,
     * so the person who signed out no longer gets them here.
     */
    fun reset() = call("reset") {
        erase(Keys.USER_ID)
        erase(Keys.ANONYMOUS_ID)
        erase(Keys.SESSION)
        messages?.clear()
        env.scheduler.execute { syncPush(null) }
    }

    /** The campaign tags of a link that opened the app, for the visit. */
    fun openedWith(link: String?) = guard("link") {
        val campaign = campaignOf(link) ?: return@guard
        synchronized(lock) { linkCampaign = campaign }
    }

    // ---- push ----

    fun setPushToken(token: String, provider: String, callback: ObservaCallback?) {
        try {
            val value = token.trim()
            require(value.isNotEmpty()) { "setPushToken needs the token from your push library" }
            require(provider == "fcm" || provider == "apns") { "provider is fcm or apns" }
            if (config?.enabled != true || closed) return answer(callback, false)
            env.scheduler.execute {
                guard("setPushToken") {
                    synchronized(lock) {
                        val saved = pushRegistration()
                        if (saved == null || saved.token != value || saved.provider != provider) {
                            write(Keys.PUSH, PushRegistration(value, provider, null).toJson())
                        }
                    }
                }
                syncPush(callback)
            }
        } catch (e: Exception) {
            log("setPushToken failed", e)
            answer(callback, false)
        }
    }

    fun removePushToken(callback: ObservaCallback?) {
        try {
            if (config?.enabled != true || closed) return answer(callback, false)
            env.scheduler.execute {
                try {
                    val saved = synchronized(lock) {
                        pushRegistration()?.also { erase(Keys.PUSH) }
                    }
                    answer(callback, saved != null && sendPush("unsubscribe", saved))
                } catch (e: Exception) {
                    log("removePushToken failed", e)
                    answer(callback, false)
                }
            }
        } catch (e: Exception) {
            log("removePushToken failed", e)
            answer(callback, false)
        }
    }

    /**
     * For one of Observa's notifications: reports its open (once per message), keeps the link's campaign tags for the
     * visit, and returns the link to open in the app. Null for any other notification.
     */
    fun notificationOpened(data: Map<String, String?>?): String? = try {
        if (data == null || data["observa"] != "1") {
            null
        } else {
            val link = data["link"]?.ifEmpty { null }
            campaignOf(link)?.let { synchronized(lock) { linkCampaign = it } }
            val click = data["click"].orEmpty()
            val id = data["messageId"]?.ifEmpty { null } ?: click
            val first = synchronized(lock) {
                reportedOpens.add(id).also { if (reportedOpens.size > 100) reportedOpens.remove(reportedOpens.first()) }
            }
            val transport = this.transport
            if (first && Regex("^https?://", RegexOption.IGNORE_CASE).containsMatchIn(click) && transport != null &&
                config?.enabled == true && !closed
            ) {
                env.scheduler.execute {
                    guard("notification open") {
                        val status = transport.send(click, "").status
                        log("notification open reported ($status)")
                    }
                }
            }
            link
        }
    } catch (e: Exception) {
        log("notificationOpened failed", e)
        null
    }

    private fun answer(callback: ObservaCallback?, ok: Boolean) {
        try {
            callback?.done(ok)
        } catch (e: Exception) {
            log("the push callback failed", e)
        }
    }

    private fun pushRegistration(): PushRegistration? = PushRegistration.parse(cache[Keys.PUSH])

    /** Who the phone's notifications are for now. */
    private fun pushOwner(): String = cache[Keys.USER_ID]?.let { "u:$it" } ?: "a:${anonymousId()}"

    /**
     * Sends the saved token unless Observa already has it for whoever is signed in now: after a new token, a sign-in, a
     * sign-out, or a failed try. Runs on the SDK's thread.
     */
    private fun syncPush(callback: ObservaCallback?) {
        var ok = false
        try {
            val (saved, owner) = synchronized(lock) {
                val saved = pushRegistration()
                if (saved == null || !ready || config?.enabled != true || closed) return answer(callback, false)
                saved to pushOwner()
            }
            if (saved.sentFor == owner) return answer(callback, true)
            ok = sendPush("subscribe", saved)
            if (ok) {
                synchronized(lock) {
                    val latest = pushRegistration()
                    if (latest != null && latest.token == saved.token && pushOwner() == owner) {
                        write(Keys.PUSH, PushRegistration(latest.token, latest.provider, owner).toJson())
                    }
                }
            }
        } catch (e: Exception) {
            log("push token not sent", e)
        }
        answer(callback, ok)
    }

    private fun sendPush(action: String, registration: PushRegistration): Boolean {
        val transport = this.transport ?: return false
        val body = synchronized(lock) {
            val device = JSONObject().put("provider", registration.provider).put("token", registration.token)
            if (action == "subscribe") {
                device.put("name", env.deviceName())
                app["version"]?.let { device.put("appVersion", it) }
            }
            JSONObject().put("key", config!!.key).put("action", action).put("anonymousId", anonymousId())
                .also { json -> cache[Keys.USER_ID]?.let { json.put("userId", it) } }
                .put("device", device).toString()
        }
        val answer = transport.send("$endpoint$PUSH_PATH", body)
        val ok = answer.status in 200..299
        log("push token $action: ${if (ok) "done" else "not done (${answer.status})"}")
        if (!ok && answer.status in 400..499 && answer.status != 408 && answer.status != 429) {
            warnOnce("push-${answer.status}",
                "Observa refused the push token (${answer.status}${answer.body?.let { ": $it" } ?: ""}).")
        }
        return ok
    }

    // ---- visitor header ----

    /** `<anonymousId>;<sessionId>`, or null before the client is ready. Never the user id. */
    fun visitorHeader(): String? = try {
        synchronized(lock) {
            if (config?.enabled != true || !ready || closed) null else "${anonymousId()};${touchSession(env.now()).id}"
        }
    } catch (e: Exception) {
        log("visitorHeader failed", e)
        null
    }

    /** The header for a request to `url` when its host is one of `visitorHosts`, else an empty map. */
    fun visitorHeaders(url: String): Map<String, String> = try {
        val value = if (isOwnServer(url)) visitorHeader() else null
        if (value == null) emptyMap() else mapOf(VISITOR_HEADER to value)
    } catch (e: Exception) {
        log("visitorHeaders failed", e)
        emptyMap()
    }

    private fun isOwnServer(url: String): Boolean {
        val host = Regex("^https?://([^/?#:]+)", RegexOption.IGNORE_CASE).find(url.trim())?.groupValues?.get(1)
            ?.lowercase(Locale.ROOT) ?: return false
        return visitorHosts.any { pattern ->
            if (pattern.startsWith("*.")) host.endsWith(pattern.substring(1)) else host == pattern
        }
    }

    // ---- flush, stats, shutdown ----

    /** Starts sending what is queued, on the SDK's thread. */
    fun flush() {
        env.scheduler.execute { pump() }
    }

    /**
     * Sends what is queued and waits until the queue is empty or Observa can't be reached, at most `timeoutMs`. Never
     * on the main thread: it waits for the network.
     */
    fun flushAndWait(timeoutMs: Long): Boolean {
        if (config?.enabled != true) return true
        if (!awaitReady(timeoutMs)) return false
        val latch = CountDownLatch(1)
        synchronized(lock) {
            if (queue.isEmpty() && inFlight == null) return true
            idleWaiters += latch
            retryAt = 0
        }
        flush()
        return try {
            latch.await(timeoutMs, TimeUnit.MILLISECONDS) && synchronized(lock) { queue.isEmpty() }
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        } finally {
            synchronized(lock) { idleWaiters.remove(latch) }
        }
    }

    fun stats(): ObservaStats = synchronized(lock) {
        ObservaStats(queue.size + (inFlight?.size ?: 0), sent, rejected, dropped, retried)
    }

    /**
     * Stops timers and listeners, sends what it can within `timeoutMs` and keeps the rest for the next launch. Later
     * calls are ignored.
     */
    fun shutdown(timeoutMs: Long) {
        if (closed) return
        try {
            flushAndWait(timeoutMs)
        } catch (e: Exception) {
            log("shutdown failed", e)
        }
        try {
            synchronized(lock) {
                closed = true
                timer?.cancel()
                timer = null
                teardown.forEach { it.cancel() }
                teardown.clear()
                messages?.stop()
                saveQueue(now = true)
            }
        } catch (e: Exception) {
            log("shutdown failed", e)
        }
    }

    // ---- the app in front and behind ----

    /** Under the lock. */
    private fun onAppState(state: AppState, at: Long) {
        run {
            val was = appState
            appState = state
            if (state == AppState.BACKGROUND && was != AppState.BACKGROUND) {
                if (config?.trackAppLifecycle == true) enqueue("app.backgrounded", emptyMap(), null, at)
                // Android may stop the app at any moment now: keep the queue, then try to send it.
                saveQueue(now = true)
                env.scheduler.execute { pump() }
            } else if (state == AppState.ACTIVE && was == AppState.BACKGROUND) {
                retryAt = 0 // the network may be back: try at once rather than after the backoff
                if (config?.trackAppLifecycle == true) {
                    enqueue("app.opened", mapOf("fromBackground" to true), null, at)
                }
                env.scheduler.execute { pump() }
                env.scheduler.execute { syncPush(null) }
                if (config?.inAppMessages == true) messages?.soon(0)
            }
        }
    }

    /** Under the lock. The link first, so the visit it starts carries its campaign. */
    private fun onActivity(shown: ActivityShown, at: Long) {
        openedWith(shown.link)
        if (config?.trackNotificationOpens == true) notificationOpened(shown.extras)
        if (!opened) {
            opened = true
            if (config?.trackAppLifecycle == true) enqueue("app.opened", mapOf("fromBackground" to false), null, at)
        }
        if (config?.trackActivities == true && currentScreen != shown.name) {
            currentScreen = shown.name
            enqueue("screen.viewed", mapOf("name" to shown.name), null, at)
        }
        messages?.activityShown()
    }

    // ---- errors ----

    @Volatile private var reportingError = false

    /** On the crashing thread, before the app's own handler ends the app: the error is saved for the next launch. */
    private fun onUncaught(error: Throwable) {
        if (reportingError || !ready || closed) return // never report the SDK's own failure while reporting
        reportingError = true
        try {
            synchronized(lock) {
                recordError(error, handled = false, fatal = true, properties = null, at = env.now())
                saveQueue(now = true)
            }
            // A moment for the batch to leave, when the network is quick; the saved copy covers the rest. What left is
            // taken off the saved copy at once: the process ends before the usual save.
            if (flushAndWait(CRASH_WAIT_MS)) synchronized(lock) { saveQueue(now = true) }
        } catch (e: Throwable) {
            log("error capture failed", e)
        } finally {
            reportingError = false
        }
    }

    private fun recordError(error: Throwable, handled: Boolean, fatal: Boolean, properties: Map<String, Any?>?, at: Long) {
        val config = config ?: return
        while (errorTimes.isNotEmpty() && at - errorTimes.first() >= 60_000) errorTimes.removeFirst()
        if (errorTimes.size >= config.maxErrorsPerMinute) {
            drop(1, "too many errors this minute")
            return
        }
        errorTimes.addLast(at)
        val report = describe(error)
        val body = LinkedHashMap<String, Any?>(properties ?: emptyMap())
        body["kind"] = report.kind
        report.message?.let { body["message"] = it }
        report.stack?.let { body["stack"] = it }
        body["fingerprint"] = report.fingerprint
        body["level"] = if (fatal) "FATAL" else "ERROR"
        body["handled"] = handled
        if (!handled) body["thread"] = Thread.currentThread().name
        service?.let { body["service"] = it }
        currentScreen?.let { body["screen"] = it }
        enqueue("\$error", body, null, at)
    }

    // ---- queue ----

    /** Runs `fn` now when the saved state is read, else holds it (with the time of the call) until it is. */
    private fun call(operation: String, fn: (Long) -> Unit) = guard(operation) {
        synchronized(lock) {
            if (config?.enabled != true || closed) return@guard
            val at = env.now()
            if (ready) {
                fn(at)
                return@guard
            }
            if (early.size >= MAX_EARLY_CALLS) {
                drop(1, "too many calls before the client was ready")
                return@guard
            }
            early += { guard(operation) { synchronized(lock) { fn(at) } } }
        }
    }

    /** Under the lock. */
    private fun enqueue(type: String, body: Map<String, Any?>, attributes: Map<String, Any?>?, at: Long) {
        if (closed) return
        if (type.length > MAX_TYPE_LENGTH || !EVENT_TYPE.matches(type)) {
            reject(1, "invalid event type \"$type\" (use dotted lowercase, e.g. booking.confirmed)")
            return
        }
        val session = touchSession(at)
        val event = JSONObject()
            .put("id", uuid())
            .put("type", type)
            .put("occurredAt", iso(at))
            .put("platform", env.platform)
            .put("sessionId", session.id)
            .put("subject", JSONObject().also { subject ->
                cache[Keys.USER_ID]?.let { subject.put("userId", it) }
                subject.put("anonymousId", anonymousId())
            })
            .put("body", jsonObject(body))
            .put("context", context(session))
        if (!attributes.isNullOrEmpty()) event.put("attributes", jsonObject(attributes))
        val size = utf8Length(event.toString())
        if (size > MAX_EVENT_BYTES) {
            reject(1, "event \"$type\" is larger than $MAX_EVENT_BYTES bytes: send ids and the values you need")
            return
        }
        queue.addLast(Entry(event, size))
        trimQueue()
        scheduleSave()
        if (queue.size >= config!!.maxBatchSize) env.scheduler.execute { pump() }
    }

    /** Sends batches one at a time until the queue is empty or a send fails. On the SDK's thread. */
    private fun pump() {
        try {
            while (sendNextBatch()) Unit
        } catch (e: Exception) {
            log("send failed", e)
        }
        notifyIdleIfDone()
    }

    private fun notifyIdleIfDone() {
        synchronized(lock) {
            if (inFlight != null) return
            idleWaiters.forEach { it.countDown() }
            idleWaiters.clear()
        }
    }

    /** One batch; true to go on with the next. */
    private fun sendNextBatch(): Boolean {
        val transport = this.transport ?: return false
        val batch: List<Entry>
        val body: String
        synchronized(lock) {
            val config = config ?: return false
            if (!ready || inFlight != null || queue.isEmpty() || env.now() < retryAt) return false
            val limit = if (splitTo > 0) minOf(splitTo, config.maxBatchSize) else config.maxBatchSize
            batch = take(limit)
            inFlight = batch
            body = JSONObject().put("key", config.key).put("sentAt", iso(env.now()))
                .put("events", JSONArray(batch.map { it.event })).toString()
        }
        val answer = try {
            transport.send("$endpoint$PATH", body)
        } catch (e: Exception) {
            log("transport failed", e)
            TransportResponse(0)
        }
        synchronized(lock) {
            try {
                return handle(batch, answer)
            } finally {
                inFlight = null
                scheduleSave()
            }
        }
    }

    private fun handle(batch: List<Entry>, answer: TransportResponse): Boolean {
        val status = answer.status
        if (status in 200..299) {
            val refused = minOf(batch.size, reportRejections(batch, answer.body))
            sent += batch.size - refused
            rejected += refused
            log("sent ${batch.size - refused} events" + if (refused > 0) ", $refused refused" else "")
            // A campaign may answer one of these events with an in-app message: look a moment later.
            if (config?.inAppMessages == true && batch.any { entry ->
                    entry.event.optString("type").let { !it.startsWith("$") && it !in AUTOMATIC }
                }) {
                messages?.soon(MESSAGE_DELAY_MS)
            }
            attempt = 0
            retryAt = 0
            splitTo = 0
            return true
        }
        if (isRetryable(status)) {
            requeue(batch)
            attempt++
            retried++
            val after = if (status == 429 || status == 503) answer.retryAfterSeconds * 1_000 else 0
            val wait = maxOf(backoff(attempt), after)
            retryAt = env.now() + wait
            env.scheduler.schedule(wait) { pump() }
            log("send failed (status $status); retry #$attempt in ${retryAt - env.now()} ms")
            return false
        }
        if (status == 413 && batch.size > 1) {
            requeue(batch)
            splitTo = (batch.size + 1) / 2
            log("batch too large; sending $splitTo events at a time")
            return true
        }
        reject(batch.size, "Observa refused a batch of ${batch.size} (status $status)")
        if (status == 401 || status == 403) {
            warnOnce("auth", "Observa refused the key (status $status): check it is the source's publishable key " +
                "(pk_…). Events are not being stored.")
        }
        splitTo = 0
        return true
    }

    private fun take(limit: Int): List<Entry> {
        val batch = ArrayList<Entry>()
        var bytes = 64
        while (queue.isNotEmpty() && batch.size < limit) {
            val size = queue.first().bytes + 1
            if (batch.isNotEmpty() && bytes + size > MAX_REQUEST_BYTES) break
            bytes += size
            batch += queue.removeFirst()
        }
        return batch
    }

    private fun reportRejections(batch: List<Entry>, body: String?): Int {
        if (body.isNullOrEmpty()) return 0
        return try {
            val outcome = JSONObject(body)
            val refused = outcome.optInt("rejected", 0)
            if (refused > 0 && config?.debug == true) {
                val errors = outcome.optJSONArray("errors") ?: JSONArray()
                for (i in 0 until errors.length()) {
                    val error = errors.optJSONObject(i) ?: continue
                    val index = error.optInt("index", -1)
                    val reasons = error.optJSONArray("reasons") ?: JSONArray()
                    val text = (0 until reasons.length()).mapNotNull { reasons.optJSONObject(it) }
                        .joinToString("; ") { "${it.optString("field").ifEmpty { "event" }} ${it.optString("message")}" }
                    log("rejected \"${batch.getOrNull(index)?.event?.optString("type") ?: "?"}\" (#$index): $text")
                }
            }
            refused
        } catch (e: Exception) {
            0
        }
    }

    private fun requeue(batch: List<Entry>) {
        batch.asReversed().forEach { queue.addFirst(it) }
        trimQueue()
    }

    private fun trimQueue() {
        val max = config?.maxQueueSize ?: 1_000
        if (queue.size > max) {
            val overflow = queue.size - max
            repeat(overflow) { queue.removeFirst() }
            drop(overflow, "queue full; dropped oldest events")
        }
    }

    private fun drop(count: Int, reason: String) {
        dropped += count
        log("dropped $count: $reason")
    }

    private fun reject(count: Int, reason: String) {
        rejected += count
        log("rejected $count: $reason")
    }

    // ---- saving ----

    private fun scheduleSave() {
        if (storage == null || saveTimer != null) return
        saveTimer = env.scheduler.schedule(SAVE_DELAY_MS) {
            guard("save") {
                synchronized(lock) {
                    saveTimer = null
                    saveQueue(now = false)
                }
            }
        }
    }

    /** The batch on its way and the queue, newest kept when space runs out. Under the lock. */
    private fun saveQueue(now: Boolean) {
        val store = storage ?: return
        val config = config ?: return
        saveTimer?.cancel()
        saveTimer = null
        val all = (inFlight ?: emptyList()) + queue
        try {
            if (all.isEmpty()) {
                cache.remove(Keys.QUEUE)
                store.remove(Keys.QUEUE, now)
                return
            }
            val kept = ArrayList<JSONObject>()
            var bytes = 0
            for (entry in all.asReversed()) {
                if (bytes + entry.bytes > MAX_SAVED_BYTES) break
                kept += entry.event
                bytes += entry.bytes
            }
            kept.reverse()
            val value = JSONObject().put("key", config.key).put("events", JSONArray(kept)).toString()
            cache[Keys.QUEUE] = value
            store.put(Keys.QUEUE, value, now)
        } catch (e: Exception) {
            log("could not save the queue", e)
        }
    }

    // ---- identity ----

    private fun write(key: String, value: String) {
        cache[key] = value
        try {
            storage?.put(key, value)
        } catch (e: Exception) {
            log("could not save $key", e)
        }
    }

    private fun erase(key: String) {
        cache.remove(key)
        try {
            storage?.remove(key)
        } catch (e: Exception) {
            log("could not remove $key", e)
        }
    }

    /** Who asks for messages: only once the saved state is read, so the anonymous id is this phone's own. */
    private fun messageContext(): MessageContext? = synchronized(lock) {
        val config = config
        if (config == null || !config.enabled || !ready || closed) null
        else MessageContext(endpoint, config.key, anonymousId())
    }

    private fun anonymousId(): String = cache[Keys.ANONYMOUS_ID] ?: uuid().also { write(Keys.ANONYMOUS_ID, it) }

    private fun touchSession(at: Long): Session {
        val timeout = config?.sessionTimeoutMs ?: (30 * 60_000L)
        var session = Session.parse(cache[Keys.SESSION])
        val campaign = linkCampaign
        linkCampaign = null
        if (session == null || at - session.lastActivity > timeout) {
            session = Session(uuid(), at, campaign)
        } else if (campaign != null) {
            session.campaign = campaign // a later link in the same visit counts (the last click)
        }
        session.lastActivity = maxOf(session.lastActivity, at)
        write(Keys.SESSION, session.toJson())
        return session
    }

    private fun context(session: Session): JSONObject {
        val context = JSONObject().put("library", JSONObject().put("name", LIBRARY).put("version", SDK_VERSION))
        // Observa keeps the service in its own column, as it does for the server SDKs: Errors groups by it.
        service?.let { context.put("service", it) }
        try {
            env.device().forEach { (k, v) -> context.put(k, toJson(v)) }
        } catch (e: Exception) {
            log("device details failed", e)
        }
        if (app.isNotEmpty()) context.put("app", JSONObject(app))
        currentScreen?.let { name ->
            val screen = context.optJSONObject("screen") ?: JSONObject()
            context.put("screen", screen.put("name", name))
        }
        session.campaign?.let { context.put("campaign", JSONObject(it)) }
        return context
    }

    // ---- utilities ----

    private fun guard(operation: String, fn: () -> Unit) {
        try {
            fn()
        } catch (e: Exception) {
            log("$operation failed", e)
        }
    }

    private fun warnOnce(kind: String, message: String) {
        if (warned.add(kind)) env.warn(message)
    }

    private fun log(message: String, error: Throwable? = null) {
        if (config?.debug == true) env.log(message, error)
    }

    private companion object {
        fun iso(at: Long): String = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.ROOT)
            .apply { timeZone = TimeZone.getTimeZone("UTC") }.format(Date(at))

        fun clean(vararg pairs: Pair<String, String?>): Map<String, Any?> =
            pairs.filter { !it.second.isNullOrEmpty() }.toMap()
    }
}

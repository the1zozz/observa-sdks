package com.integralways.observa.android

/**
 * How the client starts: `ObservaConfig("pk_live_…", "https://observa.example.com")`, then any setting, e.g.
 * `apply { debug = true }` in Kotlin or `config.setDebug(true)` in Java.
 */
public class ObservaConfig(
    /** The source's publishable key (`pk_…`). A secret key (`sk_…`) is refused: anyone can read an app's keys. */
    public val key: String,
    /** Observa's base address, with no path, e.g. `https://observa.example.com`. */
    public val endpoint: String,
) {
    /** Records `app.installed`, `app.updated`, `app.opened` and `app.backgrounded`. */
    public var trackAppLifecycle: Boolean = true

    /** Reports exceptions nobody caught as `$error`, before the app's own handler (and Android) ends the app. */
    public var captureErrors: Boolean = true

    /** Reports the open of one of Observa's notifications by itself when an activity starts from it. */
    public var trackNotificationOpens: Boolean = true

    /** Records `screen.viewed` with the activity's name whenever an activity comes to the front. */
    public var trackActivities: Boolean = false

    /** The service name errors are grouped by; the app's package name when not set. */
    public var service: String? = null

    /** The app's version and build; read from the app's package when not set. */
    public var appVersion: String? = null
    public var appBuild: String? = null

    public var maxErrorsPerMinute: Int = 60
    public var flushIntervalMs: Long = 5_000
    /** At most 100. */
    public var maxBatchSize: Int = 20
    public var maxQueueSize: Int = 1_000
    public var sessionTimeoutMs: Long = 30 * 60_000L
    public var requestTimeoutMs: Int = 10_000

    /**
     * Your own servers' hosts, e.g. `api.example.com` or `*.example.com`: only requests to them get the visitor header.
     */
    public var visitorHosts: List<String> = emptyList()

    /** False records and sends nothing, e.g. in tests or until the person agreed to analytics. */
    public var enabled: Boolean = true

    /** Logs what the SDK does to Logcat, tag `Observa`. */
    public var debug: Boolean = false
}

/** What the client has done since it started. */
public data class ObservaStats(
    /** Waiting to be sent, including a batch on its way. */
    public val queued: Int,
    public val sent: Int,
    /** Refused by Observa or by the SDK's own checks (a wrong event name, an event too large). */
    public val rejected: Int,
    /** Thrown away: the queue was full, or too many errors in a minute. */
    public val dropped: Int,
    /** Batches sent again after a failure. */
    public val retried: Int,
)

/** The evidence that goes with a consent: what the person was shown and where. */
public class ConsentOptions @JvmOverloads constructor(
    public val text: String? = null,
    public val form: String? = null,
    public val topic: String? = null,
)

/** Called when a push token call is done: true when Observa has (or forgot) the token. */
public fun interface ObservaCallback {
    public fun done(ok: Boolean)
}

/** One request to Observa and its answer. Status 0 is a network failure or a timeout, which is retried. */
internal class TransportResponse(val status: Int, val body: String? = null, val retryAfterSeconds: Long = 0)

internal fun interface Transport {
    /** Posts `body` (JSON) to `url`; never throws. Called on the SDK's own thread, never the app's. */
    fun send(url: String, body: String): TransportResponse
}

/** Where the SDK keeps what lasts between launches. */
internal interface KeyValueStore {
    fun get(key: String): String?
    /** `now` writes before it returns: for a crash, when the process is about to end. */
    fun put(key: String, value: String, now: Boolean = false)
    fun remove(key: String, now: Boolean = false)
}

internal fun interface Cancellable {
    fun cancel()
}

/** The SDK's one background thread: requests, reading the saved state, timers. */
internal interface Scheduler {
    fun execute(task: Runnable)
    fun schedule(delayMs: Long, task: Runnable): Cancellable
    fun every(periodMs: Long, task: Runnable): Cancellable
    fun shutdown()
}

internal enum class AppState { ACTIVE, BACKGROUND }

/** An activity in front: its name, the link that opened it and its intent's extras (a notification's data). */
internal class ActivityShown(val name: String, val link: String?, val extras: Map<String, String>)

/** What the core reads from the phone; Android's in [AndroidEnvironment], a fake in the tests. */
internal interface Environment {
    val platform: String
    val scheduler: Scheduler
    fun storage(): KeyValueStore?
    fun transport(timeoutMs: Int): Transport
    fun now(): Long

    /** os, device, screen, locale, timezone: the `context` of every event. */
    fun device(): Map<String, Any?>

    /** The app's id, version and build, as the package says. */
    fun app(): Map<String, String>

    /** "Pixel 7 · Android 15": the phone, as a person would name it. */
    fun deviceName(): String

    fun onAppState(listener: (AppState) -> Unit): Cancellable

    /** An activity came to the front; the link and extras only the first time its intent is seen. */
    fun onActivity(listener: (ActivityShown) -> Unit): Cancellable
    fun onUncaughtException(handler: (Thread, Throwable) -> Unit): Cancellable

    fun log(message: String, error: Throwable? = null)
    fun warn(message: String)
}

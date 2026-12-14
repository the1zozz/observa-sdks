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

    /**
     * In-app messages: fetch the person's messages from Observa and show pop-ups by themselves, over the activity in
     * front. With false nothing is fetched until the app calls [Observa.refreshMessages], and no pop-up is shown.
     */
    public var inAppMessages: Boolean = true

    /** Before a pop-up is shown: return false to keep it for later (e.g. not during checkout). */
    public var onInAppMessage: InAppMessageFilter? = null

    /**
     * When a pop-up's button is pressed: return false to open the link yourself (e.g. with your app's navigation). By
     * default the SDK opens it with an `ACTION_VIEW` intent: a web page or one of the app's own links.
     */
    public var onInAppClick: InAppClickHandler? = null
}

/** Decides whether a pop-up shows now; false keeps it for later. */
public fun interface InAppMessageFilter {
    public fun show(message: InAppMessage): Boolean
}

/** Called when a pop-up's button is pressed; false means the app opens the link itself. */
public fun interface InAppClickHandler {
    public fun open(message: InAppMessage): Boolean
}

/** Told the inbox whenever it changes (fetched, read, deleted), on the main thread. */
public fun interface InboxListener {
    public fun changed(messages: List<InAppMessage>)
}

/** How a pop-up looks: `modal` (a card in the middle), `top`, `bottom` or `full`; colours as `#rrggbb`. */
public class InAppDisplay(
    public val layout: String,
    public val background: String,
    public val text: String,
    public val accent: String,
    /** The corners' radius, in dp. */
    public val radius: Int,
)

/**
 * An in-app message from a campaign or journey, for this person: shown once as a pop-up ([popup] while not yet
 * shown), kept in the inbox ([inbox]) until it expires or is deleted, or both. [language] is the one it was written in
 * for the person (`ar` reads right to left).
 */
public class InAppMessage(
    public val id: String,
    public val language: String,
    public val title: String?,
    public val body: String,
    /** A picture's address. */
    public val image: String?,
    /** The button's words, and where it goes; without a button the person closes the message. */
    public val button: String?,
    public val url: String?,
    public val display: InAppDisplay,
    public val popup: Boolean,
    public val inbox: Boolean,
    public val read: Boolean,
    /** ISO-8601 times. */
    public val createdAt: String,
    public val expiresAt: String,
)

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

    /** Reads `url`; never throws. */
    fun get(url: String): TransportResponse = TransportResponse(0)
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

    /**
     * Shows a pop-up over the activity in front, and returns how to take it away; null when no activity is in front
     * (then it waits). `clicked` and `closed` come on the main thread.
     */
    fun showMessage(message: InAppMessage, clicked: () -> Unit, closed: () -> Unit): Cancellable? = null

    /** Opens a link the way the phone does. */
    fun openUrl(url: String) = Unit

    /** Runs `task` on the main thread (the app's listeners expect it there). */
    fun onMain(task: () -> Unit) = task()
}

package com.integralways.observa.android

import android.content.Context
import android.content.Intent

/**
 * Observa for Android apps: app opens, screens, errors, your own events and push notifications.
 *
 * Start it once, in your `Application.onCreate`:
 * ```
 * Observa.init(this, ObservaConfig("pk_live_…", "https://observa.example.com"))
 * ```
 * Every call is safe from any thread, returns at once and never throws: tracking must never break the app. Calls made
 * before `init` are ignored.
 */
public object Observa {
    @Volatile private var client: ObservaClient? = null

    /** Starts the client. A second call is ignored. */
    @JvmStatic
    public fun init(context: Context, config: ObservaConfig) {
        try {
            synchronized(this) {
                if (client != null) return
                client = ObservaClient(AndroidEnvironment(context)).also { it.init(config) }
            }
        } catch (e: Exception) {
            android.util.Log.w("Observa", "init failed", e)
        }
    }

    /** Records a business event: `track("booking.confirmed", mapOf("nights" to 3))`. */
    @JvmStatic
    @JvmOverloads
    public fun track(type: String, properties: Map<String, Any?> = emptyMap(), attributes: Map<String, Any?>? = null) {
        client?.track(type, properties, attributes)
    }

    /** Records a screen view (`screen.viewed`); later events and errors name the screen. */
    @JvmStatic
    @JvmOverloads
    public fun screen(name: String, properties: Map<String, Any?> = emptyMap()) {
        client?.screen(name, properties)
    }

    /**
     * From now on this phone is that person, e.g. after sign-in: your stable user id, never an email. Joins the
     * anonymous visitor's earlier activity to them.
     */
    @JvmStatic
    @JvmOverloads
    public fun identify(userId: String, traits: Map<String, Any?> = emptyMap()) {
        client?.identify(userId, traits)
    }

    /** Sets properties on the person's profile: `setProfile(mapOf("plan" to "pro"))`. */
    @JvmStatic
    public fun setProfile(properties: Map<String, Any?>) {
        client?.setProfile(properties)
    }

    /** Removes properties from the person's profile. */
    @JvmStatic
    public fun unsetProfile(names: List<String>) {
        client?.unsetProfile(names)
    }

    /**
     * Records what the person agreed to, per channel: `consent(mapOf("email" to true), ConsentOptions(text, form))`.
     * Pass the exact text they were shown: Observa keeps it as evidence.
     */
    @JvmStatic
    @JvmOverloads
    public fun consent(channels: Map<String, Boolean>, options: ConsentOptions = ConsentOptions()) {
        client?.consent(channels, options)
    }

    /** Reports an exception you caught, as `$error`. Exceptions nobody caught are reported by themselves. */
    @JvmStatic
    @JvmOverloads
    public fun captureError(error: Throwable, properties: Map<String, Any?>? = null) {
        client?.captureError(error, true, properties)
    }

    /** Forgets the user and starts a new anonymous visitor, e.g. on sign-out. Notifications move to the new visitor. */
    @JvmStatic
    public fun reset() {
        client?.reset()
    }

    /**
     * The campaign tags (`utm_…`) of a link that opened an activity that was already running, e.g. from `onNewIntent`.
     * Links that start or resume an activity are read by themselves.
     */
    @JvmStatic
    public fun handleLink(link: String?) {
        client?.openedWith(link)
    }

    // ---- push ----

    /**
     * Tells Observa this phone's Firebase (FCM) token, so campaigns and journeys can send it notifications. Call it at
     * every launch with `FirebaseMessaging.getInstance().token`, and from `onNewToken`. Observa keeps it on the
     * person's profile and records push consent; when Observa can't be reached, it is sent again later by itself.
     */
    @JvmStatic
    @JvmOverloads
    public fun setPushToken(token: String, callback: ObservaCallback? = null) {
        val client = client
        if (client == null) callback?.done(false) else client.setPushToken(token, "fcm", callback)
    }

    /** Stops Observa's notifications on this phone, e.g. when the person turns them off in the app's settings. */
    @JvmStatic
    @JvmOverloads
    public fun removePushToken(callback: ObservaCallback? = null) {
        val client = client
        if (client == null) callback?.done(false) else client.removePushToken(callback)
    }

    /**
     * Call it when the app was opened from a notification, with the notification's data. For one of Observa's it
     * reports the open (once, even if the SDK already saw it), keeps the link's campaign for the visit, and returns the
     * link to open in the app; for any other notification it returns null.
     */
    @JvmStatic
    public fun notificationOpened(data: Map<String, String?>?): String? = client?.notificationOpened(data)

    /** [notificationOpened] with the intent that opened the activity: Firebase puts the data in its extras. */
    @JvmStatic
    public fun notificationOpened(intent: Intent?): String? {
        val extras = try {
            intent?.extras?.let { bundle ->
                bundle.keySet().mapNotNull { key ->
                    @Suppress("DEPRECATION")
                    (bundle.get(key) as? String)?.let { key to it }
                }.toMap()
            }
        } catch (e: RuntimeException) {
            null
        }
        return notificationOpened(extras)
    }

    /**
     * True for a message only Observa needs, e.g. its quiet check that the app is still installed: your
     * `FirebaseMessagingService.onMessageReceived` should return without showing anything.
     */
    @JvmStatic
    public fun isSilent(data: Map<String, String?>?): Boolean = data?.get("observa") == "check"

    // ---- in-app messages ----

    /**
     * The person's inbox, newest first, as last fetched: messages from campaigns and journeys that keep them in the
     * inbox, with whether each was read. [refreshMessages] or [addMessagesListener] to have it fetched.
     */
    @JvmStatic
    public fun messages(): List<InAppMessage> = client?.messages?.inbox() ?: emptyList()

    /** How many inbox messages are unread, as last fetched (for a badge). */
    @JvmStatic
    public fun unreadMessages(): Int = client?.messages?.unread() ?: 0

    /** Called with the inbox, on the main thread, whenever it changes (fetched, read, deleted). */
    @JvmStatic
    public fun addMessagesListener(listener: InboxListener) {
        client?.messages?.addListener(listener)
    }

    @JvmStatic
    public fun removeMessagesListener(listener: InboxListener) {
        client?.messages?.removeListener(listener)
    }

    /** Asks Observa for the person's messages now (the listeners hear the answer), and shows a pop-up that is waiting. */
    @JvmStatic
    public fun refreshMessages() {
        client?.messages?.refresh()
    }

    @JvmStatic
    public fun markMessageRead(id: String) {
        client?.messages?.mark(id, "read")
    }

    @JvmStatic
    public fun markMessageUnread(id: String) {
        client?.messages?.mark(id, "unread")
    }

    /** Removes the message from the person's inbox, on every phone and browser. */
    @JvmStatic
    public fun deleteMessage(id: String) {
        client?.messages?.mark(id, "delete")
    }

    // ---- your servers ----

    /**
     * `<anonymousId>;<sessionId>` for the `Observa-Visitor` header of a request to your own servers, or null before the
     * client is ready. Your servers' SDKs read it, so their events and errors land on this person.
     */
    @JvmStatic
    public fun visitorHeader(): String? = client?.visitorHeader()

    /**
     * `{"Observa-Visitor": …}` when `url`'s host is one of `visitorHosts`, else empty, so other companies' servers never
     * get it. With OkHttp, add it in an interceptor.
     */
    @JvmStatic
    public fun visitorHeaders(url: String): Map<String, String> = client?.visitorHeaders(url) ?: emptyMap()

    // ---- sending ----

    /** Starts sending what is queued now. */
    @JvmStatic
    public fun flush() {
        client?.flush()
    }

    /** What the client has done since it started. */
    @JvmStatic
    public fun stats(): ObservaStats = client?.stats() ?: ObservaStats(0, 0, 0, 0, 0)

    /**
     * Sends what it can within `timeoutMs`, keeps the rest for the next launch and stops. Apps rarely need it; never
     * on the main thread, since it waits for the network.
     */
    @JvmStatic
    @JvmOverloads
    public fun shutdown(timeoutMs: Long = 5_000) {
        client?.shutdown(timeoutMs)
    }
}

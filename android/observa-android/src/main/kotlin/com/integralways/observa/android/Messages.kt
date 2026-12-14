package com.integralways.observa.android

import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder
import java.util.concurrent.CopyOnWriteArrayList

private const val MESSAGES_PATH = "/ingest/v1/client/messages"
private const val SHOWN_KEEP = 100
/** Fetches are at least this far apart, however often something asks for one. */
internal const val MIN_GAP_MS = 30_000L

/** Who is asking, and where Observa is. */
internal class MessageContext(val endpoint: String, val key: String, val anonymousId: String)

/** A message as Observa sends it: the public one, and where the SDK reports it shown and clicked. */
internal class WireMessage(var message: InAppMessage, val shown: String?, val click: String?)

/** The saved state the client reads at start and writes through. */
internal interface SavedState {
    fun get(key: String): String?
    fun put(key: String, value: String)
}

/**
 * The person's in-app messages on this phone: fetched from Observa at start, when the app comes back to the front, and
 * soon after sign-in or an event a campaign may answer; the newest pop-up not yet shown is shown over the activity in
 * front, one at a time; the inbox is kept for the app to list. Never throws: a failed fetch leaves the last list.
 *
 * Everything but the reads runs on the SDK's one thread, so nothing here needs a lock; the list is replaced, never
 * changed in place, so the app reads it from any thread.
 */
internal class MessageCenter(
    private val env: Environment,
    private val transport: Transport,
    private val context: () -> MessageContext?,
    private val saved: SavedState,
    private val popups: Boolean,
    private val onMessage: InAppMessageFilter?,
    private val onClick: InAppClickHandler?,
    private val log: (String, Throwable?) -> Unit,
) {
    @Volatile private var list: List<WireMessage> = emptyList()
    private val listeners = CopyOnWriteArrayList<InboxListener>()
    private var showing: Cancellable? = null
    private var last = Long.MIN_VALUE / 2
    private var timer: Cancellable? = null
    private var stopped = false

    /** The inbox, newest first, as last fetched. */
    fun inbox(): List<InAppMessage> = list.filter { it.message.inbox }.map { it.message }

    fun unread(): Int = list.count { it.message.inbox && !it.message.read }

    fun addListener(listener: InboxListener) {
        listeners += listener
    }

    fun removeListener(listener: InboxListener) {
        listeners -= listener
    }

    /** Fetches now, then calls `done` (on the SDK's thread). */
    fun refresh(done: (() -> Unit)? = null) = env.scheduler.execute {
        fetchNow()
        done?.invoke()
    }

    /** Fetches in `delayMs`, or when the last fetch is [MIN_GAP_MS] old if that is later; one at a time. */
    fun soon(delayMs: Long) = env.scheduler.execute {
        if (stopped || timer != null) return@execute
        val wait = maxOf(delayMs, last + MIN_GAP_MS - env.now(), 0L)
        timer = env.scheduler.schedule(wait) {
            timer = null
            fetchNow()
        }
    }

    /** An activity came to the front: a pop-up that waited for one can show now. */
    fun activityShown() = env.scheduler.execute { showNext() }

    fun mark(id: String, action: String) = env.scheduler.execute {
        val context = context() ?: return@execute
        val message = list.firstOrNull { it.message.id == id } ?: return@execute
        list = if (action == "delete") {
            list.filter { it !== message }
        } else {
            message.message = copy(message.message, read = action == "read")
            list.toList()
        }
        changed()
        val body = JSONObject().put("key", context.key).put("anonymousId", context.anonymousId).put("id", id)
            .put("action", action).toString()
        val answer = transport.send(context.endpoint + MESSAGES_PATH, body)
        if (answer.status !in 200..299) log("marking a message failed (status ${answer.status})", null)
    }

    /** A new person on this phone (sign-out): their messages are not this one's. */
    fun clear() = env.scheduler.execute {
        hide()
        list = emptyList()
        last = Long.MIN_VALUE / 2
        changed()
    }

    fun stop() = env.scheduler.execute {
        stopped = true
        timer?.cancel()
        timer = null
        hide()
    }

    private fun fetchNow() {
        if (stopped) return
        val context = context() ?: return
        last = env.now()
        try {
            val url = context.endpoint + MESSAGES_PATH + "?key=" + encode(context.key) + "&anonymousId=" +
                encode(context.anonymousId)
            val answer = transport.get(url)
            if (answer.status !in 200..299 || answer.body == null) {
                log("messages not fetched (status ${answer.status})", null)
                return
            }
            val array = JSONObject(answer.body).optJSONArray("messages") ?: return
            if (stopped) return
            list = (0 until array.length()).mapNotNull { parse(array.optJSONObject(it)) }
            changed()
            showNext()
        } catch (e: Exception) {
            log("messages not fetched", e)
        }
    }

    /** The newest pop-up this phone has not shown, if none is showing, an activity is in front and the app lets it. */
    private fun showNext() {
        if (!popups || stopped || showing != null) return
        val shown = shown()
        val next = list.firstOrNull { it.message.popup && it.message.id !in shown } ?: return
        try {
            if (onMessage?.show(next.message) == false) return
        } catch (e: Exception) {
            log("onInAppMessage failed", e)
        }
        var done = false
        val once = { fn: () -> Unit ->
            env.scheduler.execute {
                if (!done) {
                    done = true
                    fn()
                }
            }
        }
        val hide = env.showMessage(next.message, { once { clicked(next) } }, { once { closed() } }) ?: return
        showing = hide
        remember(next.message.id)
        report(next.shown)
        next.message = copy(next.message, popup = false)
    }

    private fun clicked(message: WireMessage) {
        report(message.click)
        message.message = copy(message.message, read = true)
        list = list.toList()
        changed()
        hide()
        val open = try {
            onClick?.open(message.message) != false
        } catch (e: Exception) {
            log("onInAppClick failed", e)
            true
        }
        val url = safeUrl(message.message.url)
        if (open && url != null) {
            try {
                env.openUrl(url)
            } catch (e: Exception) {
                log("opening the link failed", e)
            }
        }
        showNext()
    }

    private fun closed() {
        hide()
        showNext()
    }

    private fun hide() {
        val hide = showing ?: return
        showing = null
        try {
            hide.cancel()
        } catch (e: Exception) {
            log("closing the pop-up failed", e)
        }
    }

    private fun changed() {
        val inbox = inbox()
        if (listeners.isEmpty()) return
        env.onMain {
            listeners.forEach {
                try {
                    it.changed(inbox)
                } catch (e: Exception) {
                    log("an inbox listener failed", e)
                }
            }
        }
    }

    /** A report to one of the message's signed links; nothing to read back. */
    private fun report(url: String?) {
        if (url.isNullOrEmpty()) return
        val answer = transport.send(url, "")
        if (answer.status == 0) log("report not sent: $url", null)
    }

    private fun shown(): List<String> = try {
        val array = JSONArray(saved.get(Keys.SHOWN) ?: "[]")
        (0 until array.length()).mapNotNull { array.optString(it).takeIf { id -> id.isNotEmpty() } }
    } catch (e: Exception) {
        emptyList()
    }

    private fun remember(id: String) {
        try {
            saved.put(Keys.SHOWN, JSONArray((shown() + id).takeLast(SHOWN_KEEP)).toString())
        } catch (e: Exception) {
            // storage full: Observa's own record still stops it showing again
        }
    }

    private companion object {
        fun encode(value: String): String = URLEncoder.encode(value, "UTF-8")

        fun copy(m: InAppMessage, popup: Boolean = m.popup, read: Boolean = m.read) = InAppMessage(
            m.id, m.language, m.title, m.body, m.image, m.button, m.url, m.display, popup, m.inbox, read, m.createdAt,
            m.expiresAt,
        )

        fun parse(json: JSONObject?): WireMessage? {
            if (json == null) return null
            val id = json.optString("id")
            val body = json.opt("body") as? String
            if (id.isEmpty() || body == null) return null
            val display = json.optJSONObject("display") ?: JSONObject()
            val text = { name: String -> (json.opt(name) as? String)?.takeIf { it.isNotEmpty() } }
            return WireMessage(
                InAppMessage(
                    id = id,
                    language = json.optString("language", "en"),
                    title = text("title"),
                    body = body,
                    image = text("image"),
                    button = text("button"),
                    url = text("url"),
                    display = InAppDisplay(
                        layout = display.optString("layout", "modal"),
                        background = display.optString("background", "#ffffff"),
                        text = display.optString("text", "#111827"),
                        accent = display.optString("accent", "#0f766e"),
                        radius = display.optInt("radius", 12),
                    ),
                    popup = json.optBoolean("popup"),
                    inbox = json.optBoolean("inbox"),
                    read = json.optBoolean("read"),
                    createdAt = json.optString("createdAt"),
                    expiresAt = json.optString("expiresAt"),
                ),
                text("shown"),
                text("click"),
            )
        }
    }
}

/** Schemes the button never opens: they run code or read the phone's files. */
private val UNSAFE = Regex("^(javascript|data|file|content|vbscript|blob|about|intent):", RegexOption.IGNORE_CASE)
private val SCHEME = Regex("^[a-z][a-z0-9+.-]*:", RegexOption.IGNORE_CASE)

/** A link the button may open: a web page or one of the app's own links (`myapp://offers`); never a script. */
internal fun safeUrl(url: String?): String? {
    val value = url?.trim() ?: return null
    return if (SCHEME.containsMatchIn(value) && !UNSAFE.containsMatchIn(value)) value else null
}

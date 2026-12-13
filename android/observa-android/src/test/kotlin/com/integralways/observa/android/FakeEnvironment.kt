package com.integralways.observa.android

import org.json.JSONArray
import org.json.JSONObject

/** Time that moves only when a test moves it, and tasks that run only when a test runs them. */
internal class ManualScheduler(var now: Long) : Scheduler {
    private class Task(var at: Long, val period: Long, val run: Runnable) {
        var cancelled = false
    }

    private val tasks = ArrayList<Task>()

    override fun execute(task: Runnable) {
        synchronized(tasks) { tasks += Task(now, 0, task) }
    }

    override fun schedule(delayMs: Long, task: Runnable): Cancellable = add(Task(now + delayMs, 0, task))

    override fun every(periodMs: Long, task: Runnable): Cancellable = add(Task(now + periodMs, periodMs, task))

    override fun shutdown() = Unit

    private fun add(task: Task): Cancellable {
        synchronized(tasks) { tasks += task }
        return Cancellable { task.cancelled = true }
    }

    /** Runs what is due, and what that makes due, but not the timers that repeat for ever. */
    fun runUntilIdle() {
        repeat(10_000) {
            val next = synchronized(tasks) {
                tasks.removeAll { it.cancelled }
                tasks.filter { it.at <= now && it.period == 0L }.minByOrNull { it.at }?.also { tasks.remove(it) }
            } ?: return
            next.run.run()
        }
        error("tasks never settle")
    }

    /** Moves time on, running the timers that come due on the way. */
    fun advance(ms: Long) {
        val end = now + ms
        while (true) {
            val next = synchronized(tasks) {
                tasks.removeAll { it.cancelled }
                tasks.filter { it.at <= end }.minByOrNull { it.at }
            } ?: break
            now = maxOf(now, next.at)
            synchronized(tasks) {
                if (next.period > 0) next.at += next.period else tasks.remove(next)
            }
            next.run.run()
            runUntilIdle()
        }
        now = end
        runUntilIdle()
    }
}

internal class MemoryStore : KeyValueStore {
    val values = HashMap<String, String>()
    var failing = false

    override fun get(key: String): String? {
        if (failing) throw IllegalStateException("disk")
        return values[key]
    }

    override fun put(key: String, value: String, now: Boolean) {
        if (failing) throw IllegalStateException("disk")
        values[key] = value
    }

    override fun remove(key: String, now: Boolean) {
        if (failing) throw IllegalStateException("disk")
        values.remove(key)
    }
}

internal class Request(val url: String, val body: String) {
    val json: JSONObject by lazy { JSONObject(body) }
    val events: List<JSONObject> by lazy {
        val array = json.optJSONArray("events") ?: JSONArray()
        (0 until array.length()).map { array.getJSONObject(it) }
    }
}

internal class FakeTransport : Transport {
    val requests = ArrayList<Request>()
    /** Answers in order; after them, 202. */
    val answers = ArrayDeque<TransportResponse>()
    var failWith: RuntimeException? = null

    override fun send(url: String, body: String): TransportResponse {
        synchronized(requests) { requests += Request(url, body) }
        failWith?.let { throw it }
        return answers.removeFirstOrNull() ?: TransportResponse(202, """{"accepted":1,"rejected":0}""")
    }

    val batches: List<Request> get() = synchronized(requests) { requests.filter { it.url.endsWith("/client/events") } }
    val events: List<JSONObject> get() = batches.flatMap { it.events }
    val pushes: List<Request> get() = synchronized(requests) { requests.filter { it.url.endsWith("/client/push") } }
}

internal class FakeEnvironment(
    val store: MemoryStore? = MemoryStore(),
    val transport: FakeTransport = FakeTransport(),
    start: Long = 1_750_000_000_000,
) : Environment {
    override val platform = "ANDROID"
    override val scheduler = ManualScheduler(start)
    var appInfo: Map<String, String> = mapOf("id" to "com.example.app", "version" to "1.0", "build" to "1")
    val warnings = ArrayList<String>()
    var appStateListener: ((AppState) -> Unit)? = null
    var activityListener: ((ActivityShown) -> Unit)? = null
    var crashHandler: ((Thread, Throwable) -> Unit)? = null

    override fun storage(): KeyValueStore? = store
    override fun transport(timeoutMs: Int): Transport = transport
    override fun now(): Long = scheduler.now

    override fun device(): Map<String, Any?> = mapOf(
        "os" to mapOf("name" to "Android", "version" to "15", "apiLevel" to 35),
        "device" to mapOf("type" to "mobile", "model" to "Pixel 7", "manufacturer" to "Google"),
        "screen" to mapOf("width" to 412, "height" to 915, "scale" to 2.625),
    )

    override fun app(): Map<String, String> = appInfo
    override fun deviceName(): String = "Pixel 7 · Android 15"

    override fun onAppState(listener: (AppState) -> Unit): Cancellable {
        appStateListener = listener
        return Cancellable { appStateListener = null }
    }

    override fun onActivity(listener: (ActivityShown) -> Unit): Cancellable {
        activityListener = listener
        return Cancellable { activityListener = null }
    }

    override fun onUncaughtException(handler: (Thread, Throwable) -> Unit): Cancellable {
        crashHandler = handler
        return Cancellable { crashHandler = null }
    }

    override fun log(message: String, error: Throwable?) = Unit

    override fun warn(message: String) {
        warnings += message
    }
}

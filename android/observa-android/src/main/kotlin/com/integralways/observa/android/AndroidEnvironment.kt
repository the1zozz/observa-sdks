package com.integralways.observa.android

import android.app.Activity
import android.app.Application
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.content.ActivityNotFoundException
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.Collections
import java.util.Locale
import java.lang.ref.WeakReference
import java.util.TimeZone
import java.util.WeakHashMap
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit

private const val TAG = "Observa"

/** Android's side of the SDK: SharedPreferences, HttpURLConnection, the activities' lifecycle, the crash handler. */
internal class AndroidEnvironment(context: Context) : Environment {
    private val application = context.applicationContext as Application

    override val platform = "ANDROID"
    override val scheduler: Scheduler = ThreadScheduler()

    override fun storage(): KeyValueStore = PreferencesStore(
        application.getSharedPreferences("com.integralways.observa", Context.MODE_PRIVATE),
    )

    override fun transport(timeoutMs: Int): Transport = HttpTransport(timeoutMs)

    override fun now(): Long = System.currentTimeMillis()

    private val fixed: Map<String, Any?> by lazy {
        val tablet = application.resources.configuration.smallestScreenWidthDp >= 600
        val device = linkedMapOf<String, Any?>("type" to if (tablet) "tablet" else "mobile")
        Build.MODEL?.takeIf { it.isNotBlank() }?.let { device["model"] = it }
        (Build.MANUFACTURER ?: Build.BRAND)?.takeIf { it.isNotBlank() }?.let { device["manufacturer"] = it }
        linkedMapOf(
            "os" to mapOf("name" to "Android", "version" to (Build.VERSION.RELEASE ?: ""), "apiLevel" to Build.VERSION.SDK_INT),
            "device" to device,
        )
    }

    override fun device(): Map<String, Any?> {
        val details = LinkedHashMap(fixed)
        // The phone doesn't change while the app runs, but the screen turns and the person may change the language.
        val metrics = application.resources.displayMetrics
        details["screen"] = mapOf(
            "width" to Math.round(metrics.widthPixels / metrics.density),
            "height" to Math.round(metrics.heightPixels / metrics.density),
            "scale" to metrics.density,
        )
        details["locale"] = Locale.getDefault().toLanguageTag()
        details["timezone"] = TimeZone.getDefault().id
        return details
    }

    override fun app(): Map<String, String> {
        val app = linkedMapOf("id" to application.packageName)
        try {
            val info = application.packageManager.getPackageInfo(application.packageName, 0)
            info.versionName?.let { app["version"] = it }
            @Suppress("DEPRECATION")
            val build = if (Build.VERSION.SDK_INT >= 28) info.longVersionCode else info.versionCode.toLong()
            app["build"] = build.toString()
        } catch (e: PackageManager.NameNotFoundException) {
            // only the package name, then
        }
        return app
    }

    override fun deviceName(): String {
        val model = Build.MODEL?.takeIf { it.isNotBlank() } ?: "Android phone"
        return "$model · Android ${Build.VERSION.RELEASE}"
    }

    // ---- activities ----

    private val appStateListeners = Collections.synchronizedList(ArrayList<(AppState) -> Unit>())
    private val activityListeners = Collections.synchronizedList(ArrayList<(ActivityShown) -> Unit>())
    private var lifecycle: Application.ActivityLifecycleCallbacks? = null
    /** The activity in front, for pop-ups; null between a pause and the next resume. */
    @Volatile private var resumed: WeakReference<Activity>? = null
    private val main = Handler(Looper.getMainLooper())

    override fun onAppState(listener: (AppState) -> Unit): Cancellable {
        watchActivities()
        appStateListeners += listener
        return Cancellable { appStateListeners -= listener }
    }

    override fun onActivity(listener: (ActivityShown) -> Unit): Cancellable {
        watchActivities()
        activityListeners += listener
        return Cancellable { activityListeners -= listener }
    }

    @Synchronized
    private fun watchActivities() {
        if (lifecycle != null) return
        val callbacks = object : Application.ActivityLifecycleCallbacks {
            private var started = 0
            private var background = false
            /** Each intent once: a resumed activity still holds the intent that opened it. */
            private val seen = WeakHashMap<Intent, Boolean>()

            override fun onActivityStarted(activity: Activity) {
                started++
                if (started == 1 && background) {
                    background = false
                    emit(AppState.ACTIVE)
                }
            }

            override fun onActivityStopped(activity: Activity) {
                started = maxOf(0, started - 1)
                // A screen turning stops and starts the activity: that is not the app leaving the front.
                if (started == 0 && !activity.isChangingConfigurations && !background) {
                    background = true
                    emit(AppState.BACKGROUND)
                }
            }

            override fun onActivityResumed(activity: Activity) {
                resumed = WeakReference(activity)
                val intent = activity.intent
                val fresh = intent != null && seen.put(intent, true) == null
                shown(activity, if (fresh) intent else null)
            }

            override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) = Unit
            override fun onActivityPaused(activity: Activity) {
                if (resumed?.get() === activity) resumed = null
            }
            override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit
            override fun onActivityDestroyed(activity: Activity) = Unit
        }
        lifecycle = callbacks
        application.registerActivityLifecycleCallbacks(callbacks)
    }

    private fun emit(state: AppState) {
        synchronized(appStateListeners) { appStateListeners.toList() }.forEach { safely { it(state) } }
    }

    private fun shown(activity: Activity, intent: Intent?) {
        val extras = HashMap<String, String>()
        try {
            intent?.extras?.let { bundle ->
                for (key in bundle.keySet()) {
                    @Suppress("DEPRECATION")
                    val value = bundle.get(key)
                    if (value is String) extras[key] = value
                }
            }
        } catch (e: RuntimeException) {
            // an extra the app's own classes would be needed to read
        }
        val event = ActivityShown(activity.javaClass.simpleName, intent?.dataString, extras)
        synchronized(activityListeners) { activityListeners.toList() }.forEach { safely { it(event) } }
    }

    // ---- in-app messages ----

    override fun showMessage(message: InAppMessage, clicked: () -> Unit, closed: () -> Unit): Cancellable? {
        watchActivities()
        val activity = resumed?.get()?.takeUnless { it.isFinishing || it.isDestroyed } ?: return null
        var view: InAppView? = null
        main.post {
            if (activity.isFinishing || activity.isDestroyed) {
                closed()
                return@post
            }
            try {
                view = InAppView(activity, message, clicked, closed).also { it.show() }
            } catch (e: RuntimeException) {
                Log.d(TAG, "showing a pop-up failed", e)
                closed()
            }
        }
        return Cancellable { main.post { view?.dismiss() } }
    }

    override fun openUrl(url: String) {
        try {
            application.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } catch (e: ActivityNotFoundException) {
            Log.d(TAG, "nothing on the phone opens $url")
        }
    }

    override fun onMain(task: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) task() else main.post(task)
    }

    // ---- crashes ----

    override fun onUncaughtException(handler: (Thread, Throwable) -> Unit): Cancellable {
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        val ours = Thread.UncaughtExceptionHandler { thread, error ->
            try {
                handler(thread, error)
            } catch (e: Throwable) {
                // never into the app
            }
            // The app's own handler, or Android's, which shows the crash and ends the app.
            previous?.uncaughtException(thread, error)
        }
        Thread.setDefaultUncaughtExceptionHandler(ours)
        return Cancellable {
            if (Thread.getDefaultUncaughtExceptionHandler() === ours) Thread.setDefaultUncaughtExceptionHandler(previous)
        }
    }

    override fun log(message: String, error: Throwable?) {
        if (error != null) Log.d(TAG, message, error) else Log.d(TAG, message)
    }

    override fun warn(message: String) {
        Log.w(TAG, message)
    }

    private inline fun safely(fn: () -> Unit) {
        try {
            fn()
        } catch (e: Exception) {
            Log.d(TAG, "listener failed", e)
        }
    }
}

/** SharedPreferences: `apply()` writes in the background, `commit()` before it returns. */
internal class PreferencesStore(private val prefs: SharedPreferences) : KeyValueStore {
    override fun get(key: String): String? = prefs.getString(key, null)

    override fun put(key: String, value: String, now: Boolean) {
        val edit = prefs.edit().putString(key, value)
        if (now) edit.commit() else edit.apply()
    }

    override fun remove(key: String, now: Boolean) {
        val edit = prefs.edit().remove(key)
        if (now) edit.commit() else edit.apply()
    }
}

/** A POST (or a GET) with a timeout; a network error or a timeout answers status 0, which is retried. */
internal class HttpTransport(private val timeoutMs: Int) : Transport {
    override fun get(url: String): TransportResponse {
        var connection: HttpURLConnection? = null
        return try {
            connection = (URL(url).openConnection() as HttpURLConnection).apply {
                connectTimeout = timeoutMs
                readTimeout = timeoutMs
                useCaches = false
                setRequestProperty("User-Agent", "$LIBRARY/$SDK_VERSION (Android ${Build.VERSION.RELEASE})")
            }
            val status = connection.responseCode
            val text = try {
                (if (status >= 400) connection.errorStream else connection.inputStream)?.let { readAll(it) }
            } catch (e: Exception) {
                null
            }
            TransportResponse(status, text)
        } catch (e: Exception) {
            TransportResponse(0)
        } finally {
            connection?.disconnect()
        }
    }

    override fun send(url: String, body: String): TransportResponse {
        var connection: HttpURLConnection? = null
        return try {
            connection = (URL(url).openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = timeoutMs
                readTimeout = timeoutMs
                doOutput = true
                useCaches = false
                setRequestProperty("Content-Type", "application/json")
                setRequestProperty("User-Agent", "$LIBRARY/$SDK_VERSION (Android ${Build.VERSION.RELEASE})")
            }
            val bytes = body.toByteArray(Charsets.UTF_8)
            connection.setFixedLengthStreamingMode(bytes.size)
            connection.outputStream.use { it.write(bytes) }
            val status = connection.responseCode
            val text = try {
                (if (status >= 400) connection.errorStream else connection.inputStream)?.let { readAll(it) }
            } catch (e: Exception) {
                null
            }
            val retryAfter = connection.getHeaderField("Retry-After")?.trim()?.toLongOrNull() ?: 0
            TransportResponse(status, text, retryAfter)
        } catch (e: Exception) {
            TransportResponse(0)
        } finally {
            connection?.disconnect()
        }
    }

    private fun readAll(input: InputStream): String = input.use {
        val out = ByteArrayOutputStream()
        val buffer = ByteArray(8 * 1024)
        var total = 0
        while (true) {
            val n = it.read(buffer)
            if (n < 0 || total > 256 * 1024) break
            out.write(buffer, 0, n)
            total += n
        }
        out.toString("UTF-8")
    }
}

/** One daemon thread, named so it shows in a thread dump. */
internal class ThreadScheduler : Scheduler {
    private val executor: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor { task ->
        Thread(task, "observa").apply { isDaemon = true }
    }

    override fun execute(task: Runnable) {
        try {
            executor.execute(guarded(task))
        } catch (e: Exception) {
            // shut down: nothing more runs
        }
    }

    override fun schedule(delayMs: Long, task: Runnable): Cancellable = try {
        val future = executor.schedule(guarded(task), delayMs, TimeUnit.MILLISECONDS)
        Cancellable { future.cancel(false) }
    } catch (e: Exception) {
        Cancellable { }
    }

    override fun every(periodMs: Long, task: Runnable): Cancellable = try {
        val future = executor.scheduleWithFixedDelay(guarded(task), periodMs, periodMs, TimeUnit.MILLISECONDS)
        Cancellable { future.cancel(false) }
    } catch (e: Exception) {
        Cancellable { }
    }

    override fun shutdown() {
        executor.shutdown()
    }

    private fun guarded(task: Runnable) = Runnable {
        try {
            task.run()
        } catch (e: Throwable) {
            Log.d(TAG, "task failed", e)
        }
    }
}

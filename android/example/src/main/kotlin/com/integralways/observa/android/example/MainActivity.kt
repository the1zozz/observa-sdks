package com.integralways.observa.android.example

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import com.google.firebase.messaging.FirebaseMessaging
import com.integralways.observa.android.ConsentOptions
import com.integralways.observa.android.InAppMessage
import com.integralways.observa.android.InboxListener
import com.integralways.observa.android.Observa

/** One button per call, and what the SDK has done so far. */
class MainActivity : Activity() {
    private lateinit var status: TextView
    private lateinit var push: TextView
    private lateinit var inbox: LinearLayout
    private val inboxListener = InboxListener { messages -> showInbox(messages) }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val layout = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(48, 96, 48, 48)
        }
        status = TextView(this).apply { textSize = 16f }
        push = TextView(this).apply {
            textSize = 16f
            text = if (BuildConfig.FIREBASE) "Notifications: not asked yet" else
                "Notifications: no Firebase (put google-services.json in android/example)"
        }
        layout.addView(TextView(this).apply {
            text = if (BuildConfig.OBSERVA_KEY.isEmpty()) "No key: set observa.key in android/local.properties"
            else "Observa at ${BuildConfig.OBSERVA_ENDPOINT}"
        })
        layout.addView(status)
        layout.addView(push)
        layout.addView(button("Track demo.button_pressed") {
            Observa.track("demo.button_pressed", mapOf("button" to "track", "at" to System.currentTimeMillis()))
        })
        layout.addView(button("Identify android-demo-user") {
            Observa.identify("android-demo-user", mapOf("plan" to "trial"))
        })
        layout.addView(button("Consent to email") {
            Observa.consent(mapOf("email" to true), ConsentOptions(text = "Send me news by email", form = "example"))
        })
        layout.addView(button("Report a caught error") {
            try {
                listOf<Int>()[3]
            } catch (e: IndexOutOfBoundsException) {
                Observa.captureError(e, mapOf("where" to "example"))
            }
        })
        if (BuildConfig.FIREBASE) layout.addView(button("Turn on notifications") { askForNotifications() })
        layout.addView(button("Crash the app") {
            throw IllegalStateException("The example crashed on purpose")
        })
        layout.addView(button("Sign out (reset)") { Observa.reset() })
        layout.addView(button("Send now") { Observa.flush() })
        layout.addView(button("Refresh messages") { Observa.refreshMessages() })
        inbox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        layout.addView(inbox)
        showInbox(Observa.messages())
        setContentView(ScrollView(this).apply { addView(layout) })
        openedFrom(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        openedFrom(intent)
    }

    override fun onResume() {
        super.onResume()
        refresh()
    }

    override fun onStart() {
        super.onStart()
        Observa.addMessagesListener(inboxListener)
    }

    override fun onStop() {
        Observa.removeMessagesListener(inboxListener)
        super.onStop()
    }

    /** The person's in-app inbox: what campaigns kept for them, with read, unread and delete. */
    private fun showInbox(messages: List<InAppMessage>) {
        inbox.removeAllViews()
        inbox.addView(TextView(this).apply {
            textSize = 20f
            setPadding(0, 32, 0, 8)
            text = "Inbox (${messages.count { !it.read }} unread)"
        })
        if (messages.isEmpty()) inbox.addView(TextView(this).apply { text = "Empty." })
        messages.forEach { message ->
            inbox.addView(TextView(this).apply {
                textSize = 16f
                setPadding(0, 16, 0, 0)
                textDirection = if (message.language == "ar") TextView.TEXT_DIRECTION_RTL else TextView.TEXT_DIRECTION_LTR
                text = listOfNotNull(if (message.read) null else "●", message.title, message.body).joinToString("  ")
            })
            val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
            row.addView(button(if (message.read) "Mark unread" else "Mark read") {
                if (message.read) Observa.markMessageUnread(message.id) else Observa.markMessageRead(message.id)
            })
            row.addView(button("Delete") { Observa.deleteMessage(message.id) })
            inbox.addView(row)
        }
    }

    /** A tap on one of Observa's notifications: the open is reported, and this is the link to show. */
    private fun openedFrom(intent: Intent?) {
        val link = Observa.notificationOpened(intent) ?: return
        push.text = "Opened from a notification: $link"
    }

    private fun askForNotifications() {
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
            return
        }
        ExampleMessagingService.channel(this)
        FirebaseMessaging.getInstance().token
            .addOnSuccessListener { token ->
                Observa.setPushToken(token) { ok ->
                    runOnUiThread { push.text = if (ok) "Notifications: on" else "Notifications: Observa didn't take the token" }
                }
            }
            .addOnFailureListener { e -> push.text = "Notifications: no token (${e.message})" }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) askForNotifications()
        else push.text = "Notifications: not allowed"
    }

    private fun button(label: String, action: () -> Unit) = Button(this).apply {
        text = label
        isAllCaps = false
        setOnClickListener {
            action()
            it.postDelayed({ refresh() }, 1_500)
        }
    }

    private fun refresh() {
        val stats = Observa.stats()
        status.text = "Queued ${stats.queued} · sent ${stats.sent} · rejected ${stats.rejected} · dropped ${stats.dropped}\n" +
            "Visitor: ${Observa.visitorHeader() ?: "starting…"}"
    }
}

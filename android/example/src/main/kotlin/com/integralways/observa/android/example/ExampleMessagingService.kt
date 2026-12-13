package com.integralways.observa.android.example

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import com.integralways.observa.android.Observa

/**
 * Firebase's messages. In the background Android shows a notification by itself; with the app in front it comes here,
 * and the app shows it.
 */
class ExampleMessagingService : FirebaseMessagingService() {
    override fun onNewToken(token: String) {
        Observa.setPushToken(token)
    }

    override fun onMessageReceived(message: RemoteMessage) {
        // Observa's quiet check that the app is still installed: nothing to show.
        if (Observa.isSilent(message.data)) return
        val title = message.notification?.title ?: message.data["title"] ?: return
        val body = message.notification?.body ?: message.data["body"]
        show(this, title, body, message.data)
    }

    companion object {
        const val CHANNEL = "general"

        fun channel(context: Context) {
            if (Build.VERSION.SDK_INT >= 26) {
                context.getSystemService(NotificationManager::class.java).createNotificationChannel(
                    NotificationChannel(CHANNEL, "General", NotificationManager.IMPORTANCE_DEFAULT),
                )
            }
        }

        fun show(context: Context, title: String, body: String?, data: Map<String, String>) {
            channel(context)
            // The message's data goes with the tap, so the activity can tell Observa it was opened.
            val open = Intent(context, MainActivity::class.java).apply {
                data.forEach { (k, v) -> putExtra(k, v) }
                addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
            }
            val tap = PendingIntent.getActivity(context, data.hashCode(), open,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
            @Suppress("DEPRECATION")
            val builder = if (Build.VERSION.SDK_INT >= 26) android.app.Notification.Builder(context, CHANNEL)
            else android.app.Notification.Builder(context)
            val notification = builder.setSmallIcon(android.R.drawable.ic_dialog_info)
                .setContentTitle(title).setContentText(body).setContentIntent(tap).setAutoCancel(true).build()
            context.getSystemService(NotificationManager::class.java).notify(data.hashCode(), notification)
        }
    }
}

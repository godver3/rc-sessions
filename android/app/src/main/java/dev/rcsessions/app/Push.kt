package dev.rcsessions.app

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import androidx.core.app.NotificationCompat
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume

/** Optional FCM push. Without google-services.json in the build (BuildConfig.HAS_FCM false) everything here is a no-op. */
object Push {
    const val CHANNEL = "sessions"

    private fun available(ctx: Context): Boolean {
        if (!BuildConfig.HAS_FCM) return false
        return try { FirebaseApp.getApps(ctx).isNotEmpty() || FirebaseApp.initializeApp(ctx) != null } catch (_: Exception) { false }
    }

    suspend fun token(ctx: Context): String? {
        if (!available(ctx)) return null
        return suspendCancellableCoroutine { cont ->
            FirebaseMessaging.getInstance().token.addOnCompleteListener { t -> cont.resume(if (t.isSuccessful) t.result else null) }
        }
    }

    fun ensureChannel(ctx: Context) {
        val nm = ctx.getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(CHANNEL, "Sessions and notes", NotificationManager.IMPORTANCE_HIGH))
    }
}

/**
 * Receives data messages from helper/fcm.js. Expected data keys: title, body, subtitle?, sessionId?, noteId?, kind?.
 * fcm.js sends data-only messages, so this builds every notification (and skips the chat on screen).
 */
class PushService : FirebaseMessagingService() {
    override fun onNewToken(token: String) {
        // Re-registered with the helper the next time the app opens (SessionStore.registerPush).
    }

    override fun onMessageReceived(msg: RemoteMessage) {
        val d = msg.data
        val sessionId = d["sessionId"]
        if (sessionId != null && sessionId == MainActivity.viewingSessionId) return
        Push.ensureChannel(this)
        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            sessionId?.let { putExtra("sessionId", it) }
            d["noteId"]?.let { putExtra("noteId", it) }
        }
        val pi = PendingIntent.getActivity(this, (sessionId ?: d["noteId"] ?: "x").hashCode(), intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val title = d["title"] ?: msg.notification?.title ?: "RC Sessions"
        val body = d["body"] ?: msg.notification?.body ?: ""
        val n = NotificationCompat.Builder(this, Push.CHANNEL)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(title)
            .setSubText(d["subtitle"])
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setAutoCancel(true)
            .setContentIntent(pi)
            .build()
        val tag = sessionId?.let { "$it-${d["kind"]}" } ?: d["noteId"] ?: System.currentTimeMillis().toString()
        try { getSystemService(NotificationManager::class.java).notify(tag, 0, n) } catch (_: SecurityException) {}
    }
}

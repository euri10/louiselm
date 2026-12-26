package dev.louiselm.capture

import android.Manifest
import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import java.io.IOException

internal const val ATTENTION_CHANNEL = "louiselm-attention"

/** Firebase callbacks run off the main thread. Network work belongs to WorkManager, not this service. */
@SuppressLint("MissingFirebaseInstanceTokenRefresh") // FID mode uses onRegistered; lint still requires deprecated onNewToken.
class AttentionMessagingService : FirebaseMessagingService() {
    override fun onRegistered(installationId: String) {
        if (!validAttentionInstallation(installationId)) return
        try {
            AttentionWorker.enqueue(applicationContext, registeredFid = installationId)
        } catch (_: IOException) {
            // Durable state was not readable; opening the app retries registration.
        }
    }

    override fun onMessageReceived(message: RemoteMessage) {
        if (message.notification != null) return
        val generation = attentionWakeGeneration(message.data) ?: return
        val state = AttentionState(applicationContext)
        try {
            val owner = state.readyOwner() ?: return
            val nonce = state.notificationNonce(owner) ?: return
            val tap = NotificationTap(nonce, generation, after = state.expandedThrough(owner))
            sendBroadcast(Intent(PhoneControlActivity.SESSIONS_CHANGED).setPackage(packageName))
            state.deliver(owner, generation) { showAttentionNotification(applicationContext, tap) }
            if (state.readyOwner() != owner || state.expandedThrough(owner) >= generation) {
                getSystemService(NotificationManager::class.java).cancel(tap.tag, 1)
                return
            }
            AttentionWorker.enqueue(applicationContext, state)
        } catch (_: IOException) {
            // Fail closed on durable-state failure. The app retries pending work on resume.
        }
    }
}

/** Android's own switches: runtime permission, app notifications and the fixed channel. */
internal fun attentionAllowed(context: Context): Boolean {
    if (Build.VERSION.SDK_INT >= 33 &&
        context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
    ) return false
    val manager = context.getSystemService(NotificationManager::class.java)
    // The first alert creates the channel. Until then nothing can have blocked it.
    val importance = manager.getNotificationChannel(ATTENTION_CHANNEL)?.importance
    return manager.areNotificationsEnabled() && importance != NotificationManager.IMPORTANCE_NONE
}

/** Fixed app-owned notification, without inbox content, identifiers, or remote Intent extras. */
internal fun showAttentionNotification(context: Context, tap: NotificationTap): Boolean {
    val manager = context.getSystemService(NotificationManager::class.java)
    manager.createNotificationChannel(NotificationChannel(
        ATTENTION_CHANNEL,
        context.getString(R.string.attention_channel),
        NotificationManager.IMPORTANCE_DEFAULT,
    ).apply { lockscreenVisibility = Notification.VISIBILITY_PRIVATE })
    if (!attentionAllowed(context)) return false
    val intent = notificationIntent(context, tap)
    val notification = Notification.Builder(context, ATTENTION_CHANNEL)
        .setSmallIcon(R.drawable.ic_attention)
        .setContentTitle(context.getString(R.string.attention_notification_title))
        .setContentText(context.getString(R.string.attention_notification_body))
        .setVisibility(Notification.VISIBILITY_PRIVATE)
        .setAutoCancel(true)
        .setOnlyAlertOnce(true)
        .setGroup(if (tap.reference == null) null else ATTENTION_CHANNEL)
        .setGroupAlertBehavior(Notification.GROUP_ALERT_SUMMARY)
        .setContentIntent(PendingIntent.getActivity(context, 0, intent, PendingIntent.FLAG_IMMUTABLE))
        .build()
    return try {
        manager.notify(tap.tag, 1, notification)
        true
    } catch (_: SecurityException) {
        false // Permission can be revoked between the check and notify; do not consume the generation.
    }
}

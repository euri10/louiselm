package dev.louiselm.capture

import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.os.SystemClock
import java.io.IOException

internal const val NOTIFICATION_ACTION = "dev.louiselm.capture.OPEN_NOTIFICATION"

/** Private routing only. A null reference is the immediate alert before the worker reaches Capture. */
internal data class NotificationTap(val nonce: String, val generation: Long, val reference: String? = null, val after: Long = 0) {
    // Android cancellation is by tag and id. Never reuse either pair for a later event.
    val tag get() = "$ATTENTION_CHANNEL/$nonce/${reference ?: "pending"}/$generation"
}

/** A fresh non-exported Activity works from cold and warm tasks without reusing another Session's state. */
internal fun notificationIntent(context: Context, tap: NotificationTap): Intent =
    Intent(context, PhoneControlActivity::class.java).setAction(NOTIFICATION_ACTION)
        .setIdentifier("${tap.nonce}/${tap.generation}/${tap.reference.orEmpty()}/${tap.after}")

internal fun notificationTap(intent: Intent): NotificationTap? {
    if (intent.action != NOTIFICATION_ACTION || intent.extras != null) return null
    val identifier = intent.identifier ?: return null
    if (identifier.length > 109) return null
    val parts = identifier.split('/')
    if (parts.size != 4 || !validCanonicalUuid(parts[0])) return null
    val generation = attentionWakeGeneration(mapOf("generation" to parts[1])) ?: return null
    val reference = parts[2].ifEmpty { null }
    if (reference != null && (!reference.matches(Regex("[0-9a-f]{32}")) || reference == "00".repeat(16))) return null
    val after = parts[3].toLongOrNull() ?: return null
    if (after !in 0 until generation || after.toString() != parts[3]) return null
    return NotificationTap(parts[0], generation, reference, after)
}

/** Remove only our retired alerts. Other notification channels belong to other operations. */
internal fun cancelObsoleteNotifications(context: Context) {
    val manager = context.getSystemService(NotificationManager::class.java)
    for (alert in manager.activeNotifications) {
        val tag = alert.tag ?: continue
        if (alert.notification.channelId == ATTENTION_CHANNEL &&
            (tag == ATTENTION_CHANNEL || tag.startsWith("$ATTENTION_CHANNEL/"))) {
            manager.cancel(tag, alert.id)
        }
    }
}

/** One foreground tap. Retry keeps its original generation even if the notification tray changes. */
internal class NotificationNavigation(private val activity: PhoneControlActivity) {
    private var pending: NotificationTap? = null
    private var invalid = false
    private var opened: PhoneControlTarget? = null

    fun leave() {
        pending = null
        invalid = false
        opened = null
    }

    fun viewingOrigin() = opened != null && opened == activity.sessionScreen.target

    fun readIntent(intent: Intent) {
        pending = notificationTap(intent)
        invalid = pending == null
    }

    val waiting get() = invalid || pending != null

    // A passive Home scan does not advance the Activity token. The UI thread
    // invalidates prior checks on the next scan or when the view goes away.
    @Volatile private var checkVersion = 0L

    fun cancelCheck() {
        checkVersion++
    }

    /** Only accepted live reads supply targets. No cancellation from a wake, tap or receipt alone. */
    fun reconcile(period: PhoneControlPeriod, targets: Set<PhoneControlTarget>) {
        if (targets.isEmpty() || !period.readOnly) return
        val owner = PairingStore(activity).binding() ?: return
        val unchanged = PhoneControlStore(activity).grantGuard()
        val token = activity.generation.get()
        val started = SystemClock.elapsedRealtime()
        val version = checkVersion
        activity.receiptExecutor.execute {
            val state = AttentionState(activity)
            val nonce = state.registeredNonce(owner) ?: return@execute
            fun current(): Boolean {
                val now = SystemClock.elapsedRealtime()
                return checkVersion == version && activity.foreground && activity.active(token) && period.isActive(now) &&
                    now - started < LIST_LIFETIME_MS && unchanged() && state.registeredNonce(owner) == nonce
            }
            if (!current()) return@execute
            val manager = activity.getSystemService(NotificationManager::class.java)
            val alerts = activeWakeAlerts(manager, nonce)
            val references = alerts.keys.map { it.reference }.distinct()
            if (references.isEmpty()) return@execute
            val result = activity.client.checkNotifications(period, references, SystemClock.elapsedRealtime(), ::current)
            if (result !is PhoneControlResult.Value) return@execute
            for ((wake, target) in result.value) {
                val tag = alerts[wake] ?: continue
                if (target in targets && current()) manager.cancel(tag, 1)
            }
        }
    }

    fun open(): Boolean {
        if (invalid) {
            activity.render(R.string.notification_expired)
            return true
        }
        val tap = pending ?: return false
        val current = activity.authority.period ?: return false
        val pairing = PairingStore(activity)
        val binding = pairing.binding()
        if (binding == null) {
            activity.render(R.string.notification_expired)
            return true
        }
        if (!hasReceiverNetworkAccess(activity)) {
            activity.render(R.string.local_network_denied)
            return true
        }
        activity.authority.task<PhoneControlTarget?>({ active ->
            val permitted = {
                active() && activity.foreground && pairing.binding() == binding &&
                    current.isActive(SystemClock.elapsedRealtime())
            }
            val nonce = try {
                AttentionState(activity).notificationNonce(binding)
            } catch (_: IOException) {
                return@task PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            }
            if (!permitted() || nonce != tap.nonce) {
                return@task PhoneControlResult.Failure(PhoneControlOutcome.STALE_SUBJECT)
            }
            val reference = if (tap.reference == null) {
                when (val batch = activity.client.notificationReferences(tap.generation)) {
                    is PhoneControlResult.Failure -> return@task batch
                    is PhoneControlResult.Value -> {
                        val origins = batch.value.filter { it.generation > tap.after }.associateBy { it.reference }.values
                        if (origins.size > 1) return@task PhoneControlResult.Value(null)
                        origins.singleOrNull()?.takeIf { it.generation == tap.generation }?.reference
                            ?: return@task PhoneControlResult.Failure(PhoneControlOutcome.STALE_SUBJECT)
                    }
                }
            } else tap.reference
            activity.client.resolveNotification(current, reference, tap.generation,
                SystemClock.elapsedRealtime(), permitted)
        }, failure = { outcome ->
            if (activity.foreground && activity.authority.period === current) {
                if (outcome == PhoneControlOutcome.STALE_SUBJECT) activity.render(R.string.notification_expired)
                else activity.showFailure(outcome)
            }
        }) { target, _ ->
            activity.busy = false
            if (!activity.foreground || activity.authority.period !== current || pending != tap) return@task
            if (binding != pairing.binding() || !current.isActive(SystemClock.elapsedRealtime())) {
                activity.render(R.string.notification_expired)
            } else if (target == null) {
                activity.render(R.string.notification_multiple)
            } else {
                pending = null
                opened = target
                activity.sessionScreen.selectTarget(target, null)
                activity.sessionScreen.readTarget()
            }
        }
        return true
    }
}

/** Only expanded children have a provable event. Android owns the automatic group summary. */
private fun activeWakeAlerts(manager: NotificationManager, nonce: String): Map<WakeReference, String> {
    val prefix = "$ATTENTION_CHANNEL/$nonce/"
    val alerts = mutableMapOf<WakeReference, String>()
    for (alert in manager.activeNotifications) {
        val tag = alert.tag ?: continue
        if (alert.id != 1 || alert.notification.channelId != ATTENTION_CHANNEL || !tag.startsWith(prefix)) continue
        val reference = tag.removePrefix(prefix).substringBefore('/')
        if (!reference.matches(Regex("[0-9a-f]{32}")) || reference == "00".repeat(16)) continue
        val generation = tag.substringAfterLast('/').toLongOrNull() ?: continue
        if (generation > 0 && tag == "$prefix$reference/$generation") {
            alerts[WakeReference(generation, reference)] = tag
        }
    }
    return alerts
}

/** Called on the serial wake worker. Collapse reminders for one origin without changing an older intent. */
internal fun publishWake(
    context: Context,
    state: AttentionState,
    owner: String,
    generation: Long,
    references: List<WakeReference>,
): Boolean {
    val nonce = state.notificationNonce(owner) ?: return true
    val previous = state.expandedThrough(owner)
    if (generation <= previous) return true
    val manager = context.getSystemService(NotificationManager::class.java)
    val latest = references.filter { it.generation > previous }.associateBy { it.reference }
    for (row in latest.values) {
        if (state.readyOwner() != owner) return true
        val tap = NotificationTap(nonce, row.generation, row.reference)
        if (!showAttentionNotification(context, tap)) return false
        if (state.readyOwner() != owner) {
            manager.cancel(tap.tag, 1)
            return true
        }
    }
    for ((wake, tag) in activeWakeAlerts(manager, nonce)) {
        val replacement = latest[wake.reference] ?: continue
        if (wake.generation < replacement.generation) manager.cancel(tag, 1)
    }
    // An empty reply means the wake expired. Keep the generic alert because work may still wait.
    if (references.isEmpty()) return state.expanded(owner, generation)
    val prefix = "$ATTENTION_CHANNEL/$nonce/pending/"
    for (alert in manager.activeNotifications) {
        val tag = alert.tag ?: continue
        if (tag.startsWith(prefix) && (tag.removePrefix(prefix).toLongOrNull() ?: continue) <= generation) {
            manager.cancel(tag, alert.id)
        }
    }
    return state.expanded(owner, generation)
}

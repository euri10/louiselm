package dev.louiselm.capture

import android.app.AlertDialog
import android.os.SystemClock
import android.view.View
import android.widget.Button
import java.io.IOException
import java.security.GeneralSecurityException
import java.security.ProviderException
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import org.json.JSONException

internal data class LocalDraftData(val key: PhoneLocalKey, val listing: PhoneDraftListing)
private data class LocalOfflineData(val key: PhoneLocalKey, val pinWarning: PhonePinWarning)
private data class PendingLocalData(val token: Long, val offline: LocalOfflineData?, val drafts: LocalDraftData?) {
    fun discard() {
        offline?.key?.close()
        drafts?.key?.close()
    }
}

internal inline fun <T> offlineResult(block: () -> PhoneControlResult<T>): PhoneControlResult<T> = try {
    block()
} catch (_: GeneralSecurityException) {
    PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
} catch (_: IOException) {
    PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
} catch (_: SecurityException) {
    PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
} catch (_: ProviderException) {
    PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
} catch (_: IllegalArgumentException) {
    PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED)
} catch (_: IllegalStateException) {
    PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
} catch (_: JSONException) {
    PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED)
}

/**
 * Loads device-local keys and drafts independently of the online task generation.
 * Owned by one Activity; cancellation disposes any not-yet-installed keys.
 */
internal class PhoneLocalData(private val activity: PhoneControlActivity) {
    private val actionHistory get() = activity.actionHistory
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val reconciliation get() = activity.reconciliation
    private val sessionScreen get() = activity.sessionScreen
    private val sessionSelection get() = activity.sessionSelection
    private val voice get() = activity.voice

    private val localGeneration = AtomicLong()
    private val pendingLocalData = AtomicReference<PendingLocalData?>()
    private lateinit var localRetryButton: Button
    var loadingLocalData = false
        private set
    var localLoadAttempted = false
        private set
    private var lostDraftDialog: AlertDialog? = null

    var removingSubmission: PhoneSubmittedDraft? = null
        private set
    var failedRemoval: PhoneSubmittedDraft? = null
        private set

    /**
     * Recheck the journal and exact retained revision off the network queue. Only a
     * composer warning can authorize replacing an untracked copy with a send block.
     */
    fun removeSubmission(reference: PhoneSubmittedDraft, local: PhoneLocalKey, textDraft: PhoneDraft? = null,
        allowUntracked: Boolean = false, removed: (Boolean) -> Unit) {
        if (activity.busy || !activity.foreground || composer.draftKey !== local || !local.isAvailable()) return
        removingSubmission = reference
        failedRemoval = null
        authority.task({ active ->
            (activity.application as CaptureApplication).withDrafts(listOf(reference.id)) {
                val tracked = try {
                    activity.pendingActionsStore.pendingForAdmission().any {
                        if (textDraft == null) it.draft == reference else textDraft.matchesTextSubmission(reference, it)
                    }
                } catch (_: PendingPhoneActionStoreException) {
                    false
                }
                if (!tracked && !allowUntracked) PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                else offlineResult {
                    val key = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                    val deleted = activity.draftStore.discardSubmission(reference, key, keepSendBlock = !tracked) {
                        active() && activity.foreground && local.isAvailable()
                    }
                    if (deleted) PhoneControlResult.Value(!tracked)
                    else PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                }
            }
        }, {
            removingSubmission = null
            failedRemoval = reference
            if (activity.foreground) activity.render()
        }, local = true) { blocked, _ ->
            activity.busy = false
            removingSubmission = null
            if (composer.draftKey !== local || !local.isAvailable()) return@task
            removed(blocked)
            if (activity.foreground) {
                activity.saved.refreshList(afterRemoval = true)
                activity.render()
                reconciliation.scheduleReconciliation(0)
            }
        }
    }

    fun dismissLostDraftDialog() {
        lostDraftDialog?.dismiss()
    }

    fun addRetryControl(add: (View) -> Unit) {
        localRetryButton = Button(activity).apply {
            setText(R.string.phone_local_data_retry)
            setOnClickListener { openLocalData() }
        }
        add(localRetryButton)
    }

    fun renderRetry(offlineAvailable: Boolean, draftAvailable: Boolean) {
        localRetryButton.visibility = if (activity.foreground && activity.deviceUsable() && localLoadAttempted &&
            (!offlineAvailable || !draftAvailable || composer.showingSaved && activity.saved.needsRetry)) View.VISIBLE else View.GONE
        localRetryButton.isEnabled = !activity.busy && !loadingLocalData
    }

    /** A local load never invalidates a concurrent online read or action. */
    fun openLocalData(message: Int? = null) {
        if (!activity.foreground || !activity.deviceUsable() || loadingLocalData) return
        val needOffline = offline.offlineKey == null
        val needDrafts = !composer.draftsReady
        if (!needOffline && !needDrafts) {
            if (composer.showingSaved) activity.saved.show()
            return
        }
        val token = localGeneration.incrementAndGet()
        loadingLocalData = true
        activity.render(preserveStatus = true)
        val valid = { localGeneration.get() == token && !activity.isDestroyed && !activity.isFinishing && activity.deviceUsable() }
        activity.networkExecutor.execute {
            val openedOffline = if (needOffline && valid()) offlineResult {
                val key = activity.offlineKeyStore.open()
                PhoneControlResult.Value(LocalOfflineData(key, offline.readPinWarning(key)))
            } else null
            val loaded = if (needDrafts && valid()) offlineResult {
                val key = activity.draftKeyStore.open()
                var data: LocalDraftData? = null
                try {
                    val secret = key.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                    data = LocalDraftData(key, activity.draftStore.list(secret))
                    PhoneControlResult.Value(data)
                } finally {
                    if (data == null) key.close()
                }
            } else null
            val pending = PendingLocalData(token, (openedOffline as? PhoneControlResult.Value)?.value,
                (loaded as? PhoneControlResult.Value)?.value)
            if (!valid() || !pendingLocalData.compareAndSet(null, pending)) pending.discard()
            else if (!valid() && pendingLocalData.compareAndSet(pending, null)) pending.discard()
            activity.runOnUiThread {
                val result = pendingLocalData.get()?.takeIf {
                    it.token == token && pendingLocalData.compareAndSet(it, null)
                }
                if (localGeneration.get() != token) {
                    result?.discard()
                    return@runOnUiThread
                }
                loadingLocalData = false
                if (!activity.foreground || !valid() || result == null) {
                    result?.discard()
                    return@runOnUiThread
                }
                result.offline?.let { offline.installOfflineKey(it.key, it.pinWarning) }
                result.drafts?.let(composer::installDrafts)
                localLoadAttempted = true
                offline.schedulePinRefresh()
                activity.render(message, preserveStatus = message == null)
                val restoredLocal = activity.restoreLocalPosition()
                if (!restoredLocal && composer.showingSaved) activity.saved.show(message = message)
                if (result.drafts != null && !restoredLocal) {
                    if (offline.showingOffline && offline.selectedOffline != null && offline.visibleOfflinePage != null) {
                        offline.displayOfflinePage(requireNotNull(offline.selectedOffline), requireNotNull(offline.visibleOfflinePage))
                    }
                    else if (!composer.showingDrafts && !voice.showingVoice && !sessionSelection.showingSelection &&
                        !actionHistory.showingActionHistory && sessionScreen.sessionPage != null) {
                        sessionScreen.displayPage(requireNotNull(sessionScreen.sessionPage))
                    }
                    if (authority.period?.isActive(SystemClock.elapsedRealtime()) == true) reconciliation.scheduleReconciliation(0)
                    voice.resumeVoiceJobs()
                } else if (result.drafts == null && needDrafts && activity.draftKeyStore.hasProvenDraftKeyLoss()) confirmLostDraftKey()
            }
        }
    }

    fun cancelLocalDataLoad() {
        removingSubmission = null
        failedRemoval = null
        localGeneration.incrementAndGet()
        pendingLocalData.getAndSet(null)?.discard()
        loadingLocalData = false
        localLoadAttempted = false
        lostDraftDialog?.dismiss()
        lostDraftDialog = null
    }

    private fun confirmLostDraftKey() {
        if (lostDraftDialog?.isShowing == true) return
        val dialog = AlertDialog.Builder(activity).setTitle(R.string.phone_draft_key_lost_title).setMessage(R.string.phone_draft_key_lost_message)
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_draft_key_delete) { _, _ ->
                if (activity.busy || !activity.foreground || !activity.deviceUsable()) return@setPositiveButton
                authority.task({ mayContinue -> offlineResult {
                    if (!mayContinue() || !activity.foreground) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                    activity.draftKeyStore.resetLostDraftKey()
                    PhoneControlResult.Value(Unit)
                } }, { if (activity.foreground) activity.render(R.string.saved_failed) }, local = true) { _, _ ->
                    activity.busy = false
                    if (activity.foreground) openLocalData(R.string.phone_draft_key_reset)
                }
            }.create()
        lostDraftDialog = dialog
        dialog.setOnDismissListener { if (lostDraftDialog === dialog) lostDraftDialog = null }
        activity.showSecureDialog(dialog)
    }
}

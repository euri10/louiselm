package dev.louiselm.capture

import android.os.CancellationSignal
import android.os.SystemClock
import android.view.View
import android.widget.Button
import java.security.GeneralSecurityException
import java.util.concurrent.atomic.AtomicReference

private data class PendingPreparation(val token: Long, val value: PreparedPhoneControlUnlock)
private data class PendingPeriod(val token: Long, val value: PhoneControlPeriod)

/**
 * Owns the screen's online period, enrollment and biometric challenge.
 * Submits work to the Activity's shared executor; all completions retain its generation fence.
 */
internal class PhoneControlAuthority(private val activity: PhoneControlActivity) {
    private val attention get() = activity.attention
    private val composer get() = activity.composer
    private val localData get() = activity.localData
    private val offline get() = activity.offline
    private val queueControls get() = activity.queueControls
    private val reconciliation get() = activity.reconciliation
    private val runReview get() = activity.runReview
    private val sessionScreen get() = activity.sessionScreen
    private val voice get() = activity.voice
    private val voiceArchive get() = activity.voiceArchive

    private val pendingPreparation = AtomicReference<PendingPreparation?>()
    private val pendingPeriod = AtomicReference<PendingPeriod?>()
    private lateinit var enableButton: Button
    private lateinit var checkButton: Button
    private lateinit var unlockButton: Button
    private lateinit var lockButton: Button
    var currentStatus: PhoneControlStatus = PhoneControlStatus.Disabled
        private set
    var period: PhoneControlPeriod? = null
        private set
    private var preparedUnlock: PreparedPhoneControlUnlock? = null
    private var cancellation: CancellationSignal? = null
    private val expiryCheck = Runnable { scheduleExpiry() }

    fun clearAuthority() {
        pendingPreparation.getAndSet(null)?.value?.discard()
        pendingPeriod.getAndSet(null)?.value?.lock()
        preparedUnlock?.discard()
        preparedUnlock = null
        cancellation?.cancel()
        cancellation = null
        lockPeriod()
    }

    fun lockPeriod() {
        period?.lock()
        period = null
    }

    fun markDisabled() {
        currentStatus = PhoneControlStatus.Disabled
    }

    fun initializeStatus() {
        task({ activity.client.status() }) { status, _ ->
            currentStatus = status
            activity.busy = false
            activity.render(if (attention.invalidTarget()) R.string.phone_stale else null)
            if (!attention.invalidTarget()) openReadIfNeeded()
        }
    }

    fun recheckOnResume(current: PhoneControlPeriod, onReady: () -> Unit) {
        task({ activity.client.status() }, { outcome ->
            activity.lockWorkspace()
            activity.showFailure(outcome)
        }) { status, _ ->
            activity.busy = false
            currentStatus = status
            if (period !== current || status !is PhoneControlStatus.Granted || status.value != current.grant) {
                activity.lockWorkspace()
                activity.showFailure(PhoneControlOutcome.REVOKED)
            } else if (!current.isActive(SystemClock.elapsedRealtime())) {
                scheduleExpiry()
            } else {
                activity.render()
                onReady()
            }
        }
    }

    fun addEnrollmentControls(add: (View) -> Unit) {
        enableButton = Button(activity).apply {
            text = activity.getString(R.string.phone_enable)
            setOnClickListener { activity.withNetwork { beginEnrollment() } }
        }
        add(enableButton)
        checkButton = Button(activity).apply {
            text = activity.getString(R.string.phone_check)
            setOnClickListener { activity.withNetwork { checkEnrollment() } }
        }
        add(checkButton)
        unlockButton = Button(activity).apply {
            text = activity.getString(R.string.phone_unlock)
            setOnClickListener { activity.withNetwork { prepareUnlock() } }
        }
        add(unlockButton)
    }

    fun addLockControl(addBarButton: (Button) -> Unit) {
        lockButton = Button(activity).apply { text = activity.getString(R.string.phone_lock); setOnClickListener { activity.lockWorkspace() } }
        addBarButton(lockButton)
    }

    fun renderAuthorityStatus(message: Int?, preserveStatus: Boolean) {
        if (!preserveStatus) activity.statusView.text = when {
            message != null -> activity.getString(message)
            activity.busy -> activity.getString(R.string.phone_busy)
            period?.isActive(SystemClock.elapsedRealtime()) == true ->
                activity.getString(if (period?.readOnly == true) R.string.phone_read_unlocked else R.string.phone_unlocked)
            currentStatus is PhoneControlStatus.Pending -> activity.getString(R.string.phone_pending, (currentStatus as PhoneControlStatus.Pending).value.matchingCode)
            currentStatus is PhoneControlStatus.Granted -> activity.getString(R.string.phone_locked)
            else -> activity.getString(R.string.phone_disabled)
        }
    }

    fun renderEnrollment(unlocked: Boolean) {
        enableButton.visibility = if (currentStatus is PhoneControlStatus.Granted) View.GONE else View.VISIBLE
        checkButton.visibility = if (currentStatus is PhoneControlStatus.Pending) View.VISIBLE else View.GONE
        unlockButton.visibility = if (currentStatus is PhoneControlStatus.Granted && (!unlocked || period?.readOnly == true)) View.VISIBLE else View.GONE
    }

    fun renderLockControl(unlocked: Boolean) {
        lockButton.visibility = if (unlocked) View.VISIBLE else View.GONE
    }

    fun renderEnrollmentEnabled() {
        enableButton.isEnabled = !activity.busy
        checkButton.isEnabled = !activity.busy
        unlockButton.isEnabled = !activity.busy
    }

    private fun beginEnrollment() {
        task({ maySend -> activity.client.enroll(maySend) }, { outcome ->
            task({ activity.client.status() }) { status, _ ->
                currentStatus = status
                activity.busy = false
                activity.showFailure(outcome)
            }
        }) { pending, _ ->
            currentStatus = PhoneControlStatus.Pending(pending)
            activity.busy = false
            activity.render()
        }
    }

    private fun checkEnrollment() {
        task({ maySend -> activity.client.checkEnrollment(maySend) }) { grant, _ ->
            if (grant != null) currentStatus = PhoneControlStatus.Granted(grant)
            activity.busy = false
            activity.render()
            openReadIfNeeded()
        }
    }

    fun openReadIfNeeded() {
        if (!activity.foreground || !activity.deviceUsable() || activity.busy || period != null || currentStatus !is PhoneControlStatus.Granted ||
            offline.showingOffline || composer.showingDrafts || voice.showingVoice || !hasReceiverNetworkAccess(activity)) return
        val token = activity.generation.incrementAndGet()
        activity.busy = true
        activity.render()
        activity.networkExecutor.execute {
            completeUnlock(token, activity.client.openRead { activity.foreground && activity.active(token) })
        }
    }

    private fun prepareUnlock() {
        localData.openLocalData()
        task({ maySend -> activity.client.prepareUnlock(maySend) }) { prepared, token ->
            try {
                cancellation = PhoneControlAuthenticator(activity).start(prepared.signing, { signature ->
                    if (!activity.active(token)) return@start
                    cancellation = null
                    if (signature == null || signature !== prepared.signing) {
                        preparedUnlock?.discard()
                        preparedUnlock = null
                        activity.busy = false
                        activity.render(R.string.phone_auth_denied)
                    } else finishUnlock(prepared, signature, token)
                }, { cancelled ->
                    if (!activity.active(token)) return@start
                    cancellation = null
                    preparedUnlock?.discard()
                    preparedUnlock = null
                    activity.busy = false
                    activity.render(if (cancelled) R.string.phone_auth_cancelled else R.string.phone_auth_denied)
                })
            } catch (_: IllegalArgumentException) {
                preparedUnlock?.discard()
                preparedUnlock = null
                activity.busy = false
                activity.render(R.string.phone_auth_denied)
            } catch (_: SecurityException) {
                preparedUnlock?.discard()
                preparedUnlock = null
                activity.busy = false
                activity.render(R.string.phone_auth_denied)
            }
        }
    }

    private fun finishUnlock(prepared: PreparedPhoneControlUnlock, signature: java.security.Signature, token: Long) {
        activity.networkExecutor.execute {
            val startedAt = SystemClock.elapsedRealtime()
            val result = try {
                if (!activity.active(token)) PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                else {
                    signature.update(prepared.proof.transcript())
                    activity.client.finishUnlock(prepared, signature.sign(), startedAt) { activity.active(token) }
                }
            } catch (_: GeneralSecurityException) {
                PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            }
            if (result is PhoneControlResult.Failure) prepared.discard()
            completeUnlock(token, result)
        }
    }

    private fun completeUnlock(token: Long, result: PhoneControlResult<PhoneControlPeriod>) {
        if (result is PhoneControlResult.Value) {
            val pending = PendingPeriod(token, result.value)
            if (!activity.active(token) || !pendingPeriod.compareAndSet(null, pending)) result.value.lock()
            else if (!activity.active(token) && pendingPeriod.compareAndSet(pending, null)) result.value.lock()
        }
        activity.runOnUiThread {
            if (!activity.active(token)) {
                takePeriod(token)?.lock()
                return@runOnUiThread
            }
            preparedUnlock = null
            activity.busy = false
            when (result) {
                is PhoneControlResult.Value -> {
                    val opened = takePeriod(token) ?: return@runOnUiThread
                    if (opened.readOnly && !activity.foreground) {
                        opened.lock()
                        return@runOnUiThread
                    }
                    period?.lock()
                    period = opened
                    reconciliation.resetReconciliation()
                    scheduleExpiry()
                    offline.schedulePinRefresh()
                    activity.render()
                    if (!attention.openRecordedOrDismiss()) {
                        reconciliation.scheduleReconciliation(0)
                        if (runReview.showingRuns && runReview.selectedRunId != null) activity.withNetwork { runReview.readSelectedRun() }
                        else if (sessionScreen.target != null) activity.withNetwork { sessionScreen.readTarget() }
                        else if (!attention.attentionNavigation) activity.withNetwork { sessionScreen.readSessions() }
                        voice.resumeVoiceJobs()
                    }
                }
                is PhoneControlResult.Failure -> activity.showFailure(result.outcome)
            }
        }
    }

    /**
     * Queue one operation on the shared executor and complete on the main thread only while
     * its generation is still active. The stale callback owns any discarded result cleanup.
     */
    fun <T> task(
        operation: (() -> Boolean) -> PhoneControlResult<T>,
        failure: ((PhoneControlOutcome) -> Unit)? = null,
        stale: ((PhoneControlResult<T>) -> Unit)? = null,
        showBusy: Boolean = true,
        complete: (T, Long) -> Unit,
    ) {
        val token = activity.generation.incrementAndGet()
        if (showBusy) {
            activity.busy = true
            activity.render()
        }
        activity.networkExecutor.execute {
            val result = operation { activity.active(token) }
            val preparation = (result as? PhoneControlResult.Value)?.value as? PreparedPhoneControlUnlock
            if (preparation != null) {
                val pending = PendingPreparation(token, preparation)
                if (!activity.active(token) || !pendingPreparation.compareAndSet(null, pending)) preparation.discard()
                else if (!activity.active(token) && pendingPreparation.compareAndSet(pending, null)) preparation.discard()
            }
            activity.runOnUiThread {
                if (!activity.active(token)) {
                    takePreparation(token)?.discard()
                    stale?.invoke(result)
                    return@runOnUiThread
                }
                if (preparation != null) {
                    preparedUnlock = takePreparation(token) ?: return@runOnUiThread
                }
                when (result) {
                    is PhoneControlResult.Value -> complete(result.value, token)
                    is PhoneControlResult.Failure -> {
                        activity.busy = false
                        if (failure == null) activity.showFailure(result.outcome) else failure(result.outcome)
                    }
                }
            }
        }
    }

    private fun takePreparation(token: Long): PreparedPhoneControlUnlock? {
        val pending = pendingPreparation.get() ?: return null
        return if (pending.token == token && pendingPreparation.compareAndSet(pending, null)) pending.value else null
    }

    private fun takePeriod(token: Long): PhoneControlPeriod? {
        val pending = pendingPeriod.get() ?: return null
        return if (pending.token == token && pendingPeriod.compareAndSet(pending, null)) pending.value else null
    }

    fun scheduleExpiry() {
        activity.handler.removeCallbacks(expiryCheck)
        val remaining = period?.remainingMs(SystemClock.elapsedRealtime()) ?: return
        if (remaining == 0L) {
            queueControls.clearEdit()
            voiceArchive.clearVoiceReview()
            if (voice.recording) voice.stopVoice(false)
            voice.cancelVoicePreparation()
            lockPeriod()
            reconciliation.resetReconciliation()
            sessionScreen.cancelRefresh()
            reconciliation.cancelPoll()
            if (!offline.showingOffline) {
                runReview.clearRunsForLock()
                runReview.clearPrepared()
                sessionScreen.clearPageHistory()
                activity.conversation.removeAllViews()
                activity.render(R.string.phone_expired)
                openReadIfNeeded()
            } else activity.render()
            return
        }
        activity.handler.postDelayed(expiryCheck, remaining)
    }
}

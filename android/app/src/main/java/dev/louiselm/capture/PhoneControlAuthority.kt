package dev.louiselm.capture

import android.os.CancellationSignal
import android.os.SystemClock
import android.view.View
import android.widget.Button
import android.widget.TextView
import android.widget.Toast
import java.security.GeneralSecurityException
import java.util.concurrent.atomic.AtomicReference

private data class PendingPreparation(val token: Long, val value: PreparedPhoneControlUnlock)
private data class PendingPeriod(val token: Long, val value: PhoneControlPeriod)

/**
 * Owns the screen's read lease, enrollment and inline Act proof.
 * Network and local tasks share the Activity generation and busy state.
 */
internal class PhoneControlAuthority(private val activity: PhoneControlActivity) {
    private var localTask: Long? = null
    private val attention get() = activity.attention
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val queueControls get() = activity.queueControls
    private val reconciliation get() = activity.reconciliation
    private val sessionScreen get() = activity.sessionScreen
    private val voice get() = activity.voice
    private val voiceArchive get() = activity.voiceArchive

    private val pendingPreparation = AtomicReference<PendingPreparation?>()
    private val pendingPeriod = AtomicReference<PendingPeriod?>()
    private lateinit var actStatusView: TextView
    private lateinit var lockButton: Button
    var currentStatus: PhoneControlStatus = PhoneControlStatus.Disabled
        private set
    var period: PhoneControlPeriod? = null
        private set
    private var preparedUnlock: PreparedPhoneControlUnlock? = null
    private var cancellation: CancellationSignal? = null
    private var endUnconfirmed = false
    private var actAdmissionNotice: Int? = null
    private var openingAct = false
    private var proofSubmitted = false
    private var openingToken: Long? = null
    private val openingTimeout = Runnable { if (openingAct) failOpening(R.string.phone_auth_timed_out) }
    private val actState get() = (activity.application as CaptureApplication).phoneAct
    val actPeriod: PhoneControlPeriod?
        get() = actState.current()?.takeIf { it.grant == (currentStatus as? PhoneControlStatus.Granted)?.value }
    // A read proof does not advertise acting support. Check that on the inline Act proof.
    val canRequestSessionActions: Boolean get() = actPeriod == null || actPeriod?.sendSupported == true
    private val actTick = Runnable { if (activity.foreground) activity.render(preserveStatus = true) }
    private val expiryCheck = Runnable { scheduleExpiry() }

    /** Read loss drops read authority and any unfinished proof; only invalidation drops Act. */
    fun clearAuthority(preserveAct: Boolean = true) {
        cancelOpening()
        lockPeriod()
        if (!preserveAct) invalidateAct()
    }

    /** Dismissing an action review must also release any pending fingerprint prompt. */
    fun cancelActReview() {
        if (!openingAct) return
        activity.generation.incrementAndGet()
        cancelOpening()
        activity.busy = false
    }

    private fun cancelOpening() {
        openingAct = false
        proofSubmitted = false
        openingToken = null
        activity.handler.removeCallbacks(openingTimeout)
        pendingPreparation.getAndSet(null)?.value?.discard()
        pendingPeriod.getAndSet(null)?.value?.let(::discardOpened)
        preparedUnlock?.discard()
        preparedUnlock = null
        val prompt = cancellation
        cancellation = null
        prompt?.cancel()
    }

    private fun discardOpened(opened: PhoneControlPeriod) {
        opened.lock()
        if (!opened.readOnly && !activity.networkExecutor.isShutdown) {
            // Best-effort cleanup after discarding an Act period (including a stale proof).
            // The key is already gone and the computer's original deadlines remain binding.
            activity.networkExecutor.execute { activity.client.endAct(opened.grant, opened.periodId) }
        }
    }

    private fun invalidateAct() {
        actState.lock()?.let(::discardOpened)
    }

    fun lockPeriod() {
        period?.lock()
        period = null
    }

    fun updateStatus(status: PhoneControlStatus) {
        // A confirmed different or absent grant cannot authorize End for the old period.
        if (status !is PhoneControlStatus.Granted || actState.current()?.grant != status.value) actState.lock()
        currentStatus = status
    }

    fun markDisabled() = updateStatus(PhoneControlStatus.Disabled)

    /** Recheck after a generic refusal or a return from the laptop. Ignore a
     * late answer once the operator has moved on or changed pairing. */
    fun checkDisabledPairing() {
        if (currentStatus != PhoneControlStatus.Disabled || activity.busy || !activity.foreground) return
        val token = activity.generation.get()
        activity.networkExecutor.execute {
            if (!activity.active(token)) return@execute
            val result = activity.client.status()
            val missing = (result as? PhoneControlResult.Value)?.value as? PhoneControlStatus.Forgotten
                ?: return@execute
            activity.runOnUiThread {
                if (!activity.active(token) || !activity.foreground || currentStatus != PhoneControlStatus.Disabled) return@runOnUiThread
                updateStatus(missing)
                activity.render()
                if (activity.showingSettings) activity.setup.forgotten()
            }
        }
    }

    fun initializeStatus() {
        task({ activity.client.status() }, { outcome ->
            if (activity.foreground && activity.showingSettings && activity.setup.access) activity.setup.readFailed(outcome)
            else activity.showFailure(outcome)
        }) { status, _ ->
            updateStatus(status)
            activity.busy = false
            activity.render(if (attention.invalidTarget()) R.string.phone_stale else null)
            if (activity.showingSettings && activity.setup.access) activity.setup.resumed()
            else if (!attention.invalidTarget()) openReadIfNeeded()
        }
    }

    fun recheckOnResume(current: PhoneControlPeriod, onReady: () -> Unit) {
        task({ activity.client.status() }, { outcome ->
            activity.lockWorkspace(preserveAct = outcome != PhoneControlOutcome.REVOKED &&
                outcome != PhoneControlOutcome.UNAUTHENTICATED)
            activity.showFailure(outcome)
            // A temporary pairing/status failure gets one silent retry, never another Act proof.
            if (outcome == PhoneControlOutcome.UNAVAILABLE && activity.foreground) initializeStatus()
        }) { status, _ ->
            activity.busy = false
            updateStatus(status)
            if (status !is PhoneControlStatus.Granted || status.value != current.grant) {
                activity.lockWorkspace(preserveAct = false)
                activity.showFailure(PhoneControlOutcome.REVOKED)
            } else if (period !== current) {
                activity.renewReadWorkspace()
            } else if (!current.isActive(SystemClock.elapsedRealtime())) {
                scheduleExpiry()
            } else {
                activity.render()
                onReady()
            }
        }
    }

    fun addActStatus(status: (View) -> Unit) {
        actStatusView = TextView(activity).apply { textSize = 18f }
        status(actStatusView)
    }

    fun addLockControl(addBarButton: (Button) -> Unit) {
        lockButton = Button(activity).apply {
            setText(R.string.phone_lock)
            setOnClickListener { lockActions() }
        }
        addBarButton(lockButton)
    }

    fun renderAuthorityStatus(message: Int?, preserveStatus: Boolean) {
        if (!preserveStatus) {
            val status = when {
                message != null -> activity.getString(message)
                activity.busy && localTask == activity.generation.get() -> activity.getString(R.string.saved_updating)
                activity.busy -> activity.getString(R.string.phone_busy)
                period?.isActive(SystemClock.elapsedRealtime()) == true -> ""
                currentStatus is PhoneControlStatus.Pending -> activity.getString(R.string.setup_review)
                currentStatus is PhoneControlStatus.Granted && !hasReceiverNetworkAccess(activity) -> activity.getString(R.string.local_network_denied)
                currentStatus is PhoneControlStatus.Granted -> activity.getString(R.string.phone_locked)
                currentStatus is PhoneControlStatus.Forgotten -> activity.getString(R.string.setup_forgotten)
                currentStatus == PhoneControlStatus.Unpaired -> activity.getString(R.string.phone_unpaired)
                else -> activity.getString(R.string.phone_disabled)
            }
            val notice = actAdmissionNotice
            activity.statusView.text = when {
                notice == null -> status
                status.isEmpty() -> activity.getString(notice)
                else -> activity.getString(R.string.phone_status_with_notice, status, activity.getString(notice))
            }
            activity.statusView.visibility = if (activity.statusView.text.isEmpty()) View.GONE else View.VISIBLE
        }
    }

    fun renderLockControl() {
        activity.handler.removeCallbacks(actTick)
        val visible = currentStatus is PhoneControlStatus.Granted && activity.foreground && activity.deviceUsable()
        val remaining = actPeriod?.remainingMs(SystemClock.elapsedRealtime()) ?: 0
        val page = sessionScreen.sessionPage
        val showStatus = remaining > 0 || endUnconfirmed || activity.showingSettings || sessionScreen.replying ||
            (page?.operateSessions == true && page.currentInteractions != null)
        actStatusView.visibility = if (visible && showStatus) View.VISIBLE else View.GONE
        actStatusView.text = when {
            remaining > 0 -> activity.getString(R.string.phone_act_remaining, (remaining + 59_999L) / 60_000L)
            endUnconfirmed -> activity.getString(R.string.phone_act_end_unconfirmed)
            else -> activity.getString(R.string.phone_read_unlocked)
        }
        lockButton.visibility = if (visible && (remaining > 0 || openingAct)) View.VISIBLE else View.GONE
        if (visible && remaining > 0) activity.handler.postDelayed(actTick, (remaining - 1L) % 60_000L + 1L)
    }

    fun lockActions() {
        activity.generation.incrementAndGet()
        val ended = actState.lock()
        cancelOpening()
        activity.stopControls.clearReplacement()
        activity.busy = ended != null
        activity.render(if (ended == null) R.string.phone_auth_cancelled else null)
        if (ended != null) {
            val token = activity.generation.get()
            activity.networkExecutor.execute {
                val result = activity.client.endAct(ended.grant, ended.periodId)
                activity.runOnUiThread {
                    if (!activity.active(token)) return@runOnUiThread
                    activity.busy = false
                    endUnconfirmed = result is PhoneControlResult.Failure
                    activity.render()
                    reconciliation.scheduleReconciliation(0)
                    sessionScreen.scheduleRefresh()
                }
            }
        } else reconciliation.scheduleReconciliation(0)
    }

    fun openReadIfNeeded() {
        if ((activity.showingSettings && !activity.setup.access) || !activity.foreground || !activity.deviceUsable() || activity.busy || period != null || currentStatus !is PhoneControlStatus.Granted ||
            offline.showingOffline || composer.showingDrafts || voice.showingVoice || !hasReceiverNetworkAccess(activity)) return
        val token = activity.generation.incrementAndGet()
        activity.busy = true
        activity.render()
        activity.networkExecutor.execute {
            val result = activity.client.openRead { activity.foreground && activity.active(token) }
            deliverPeriod(token, result, { outcome ->
                if (activity.showingSettings && activity.setup.access) activity.setup.readFailed(outcome)
                else if (result is PhoneControlResult.Failure && result.transportFailure) activity.render(R.string.notification_offline)
                else activity.showFailure(outcome)
            }) { opened ->
                if (!opened.readOnly || !activity.foreground) {
                    opened.lock()
                    return@deliverPeriod
                }
                updateStatus(PhoneControlStatus.Granted(opened.grant))
                period?.lock()
                period = opened
                reconciliation.resetReconciliation()
                scheduleExpiry()
                offline.schedulePinRefresh()
                if (!activity.acceptRestoredHistory(opened.grant)) return@deliverPeriod
                activity.render()
                if (activity.showingSettings && activity.setup.access) activity.setup.ready()
                else if (!activity.notification.open() && !activity.showingSettings) {
                    reconciliation.scheduleReconciliation(0)
                    if (activity.actionHistory.showingActionHistory) activity.actionHistory.readActionHistory()
                    else if (sessionScreen.target != null && sessionScreen.restoringHistory) {
                        if (hasReceiverNetworkAccess(activity)) sessionScreen.readTarget(interaction = false)
                        else activity.render(R.string.phone_unavailable)
                    }
                    else if (sessionScreen.target != null) activity.withNetwork { sessionScreen.readTarget() }
                    else if (!attention.attentionNavigation) activity.withNetwork { sessionScreen.readSessions(interaction = false) }
                    voice.resumeVoiceJobs()
                }
            }
        }
    }

    /** Open the Act period only in response to an explicit acting operation. */
    fun withAct(read: PhoneControlPeriod?, start: (PhoneControlPeriod) -> Unit) {
        if (activity.isDestroyed || activity.isFinishing) return
        if (activity.busy) {
            refuseAct(R.string.phone_act_busy_not_sent)
            return
        }
        if (!activity.foreground || !activity.deviceUsable() || read == null || period !== read ||
            !read.isActive(SystemClock.elapsedRealtime())) {
            refuseAct(R.string.phone_act_read_not_sent)
            return
        }
        if (sessionScreen.sessionPage?.operateSessions == false) {
            refuseAct(R.string.phone_session_read_only)
            return
        }
        actAdmissionNotice = null
        val current = actPeriod
        if (current != null && current.grant == read.grant) {
            start(current)
            return
        }
        actState.lock()
        val epoch = actState.begin()
        openingAct = true
        val deadline = SystemClock.elapsedRealtime() + 120_000L
        openingToken = activity.generation.get() + 1L
        activity.handler.postDelayed(openingTimeout, 120_000L)
        task({ maySend -> activity.client.prepareUnlock { maySend() && actState.active(epoch) } },
            ::openingRefused) { prepared, token ->
            if (!actState.active(epoch) || prepared.grant != read.grant) {
                failOpening(R.string.phone_act_not_sent)
                return@task
            }
            try {
                val prompt = PhoneControlAuthenticator(activity).start(prepared.signing, { signature ->
                    if (!activity.active(token) || !openingAct || proofSubmitted || preparedUnlock !== prepared) return@start
                    cancellation = null
                    if (SystemClock.elapsedRealtime() >= deadline) {
                        failOpening(R.string.phone_auth_timed_out)
                    } else if (signature == null || signature !== prepared.signing || !actState.active(epoch)) {
                        failOpening(R.string.phone_auth_denied)
                    } else finishAct(prepared, signature, token, epoch, deadline, read, start)
                }, { cancelled ->
                    if (!activity.active(token) || !openingAct || proofSubmitted || preparedUnlock !== prepared) return@start
                    cancellation = null
                    failOpening(if (cancelled) R.string.phone_auth_cancelled else R.string.phone_auth_denied)
                })
                // Test doubles and platform failures can complete synchronously.
                if (openingAct && !proofSubmitted && activity.active(token) && preparedUnlock === prepared) cancellation = prompt
            } catch (_: IllegalArgumentException) {
                failOpening(R.string.phone_auth_denied)
            } catch (_: SecurityException) {
                failOpening(R.string.phone_auth_denied)
            }
        }
    }

    private fun refuseAct(message: Int) {
        // Read recovery and other operation results must not erase this tap's refusal.
        actAdmissionNotice = message
        if (activity.foreground && activity.deviceUsable()) {
            activity.render()
            // The authority status line can be off-screen while the operator is composing.
            Toast.makeText(activity, message, Toast.LENGTH_LONG).show()
        }
    }

    private fun openingRefused(outcome: PhoneControlOutcome) {
        if (outcome == PhoneControlOutcome.UNAUTHENTICATED || outcome == PhoneControlOutcome.REVOKED) {
            activity.busy = false
            cancelOpening()
            activity.showFailure(outcome)
        } else failOpening(R.string.phone_act_not_sent)
    }

    private fun failOpening(message: Int) {
        activity.generation.incrementAndGet()
        cancelOpening()
        activity.busy = false
        activity.render(message)
    }

    private fun finishAct(
        prepared: PreparedPhoneControlUnlock, signature: java.security.Signature, token: Long, epoch: Long, deadline: Long,
        read: PhoneControlPeriod, start: (PhoneControlPeriod) -> Unit,
    ) {
        // Consume the callback before scheduling: a duplicate callback cannot submit twice.
        proofSubmitted = true
        activity.networkExecutor.execute {
            val permitted = { activity.active(token) && actState.active(epoch) && SystemClock.elapsedRealtime() < deadline }
            val result = try {
                if (!permitted() || !prepared.available()) PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                else {
                    val startedAt = SystemClock.elapsedRealtime()
                    signature.update(prepared.proof.transcript())
                    activity.client.finishUnlock(prepared, signature.sign(), startedAt, permitted)
                }
            } catch (_: GeneralSecurityException) {
                PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            }
            prepared.discard()
            deliverPeriod(token, result, ::openingRefused) { opened ->
                openingAct = false
                proofSubmitted = false
                preparedUnlock = null
                openingToken = null
                cancellation = null
                activity.handler.removeCallbacks(openingTimeout)
                if (!activity.foreground || period !== read || !read.isActive(SystemClock.elapsedRealtime()) ||
                    opened.grant != read.grant || !actState.install(epoch, opened)) {
                    discardOpened(opened)
                    failOpening(R.string.phone_act_not_sent)
                } else {
                    endUnconfirmed = false
                    activity.render()
                    start(opened)
                }
            }
        }
    }

    /**
     * The only UI route to a new acting request. [reviewCurrent] may refuse a stale
     * review on the main thread after Act proof; [before] and the operation then
     * run only for a still-current review.
     */
    fun actTask(
        operation: (PhoneControlPeriod, () -> Boolean) -> PhoneControlResult<PhoneActionAttempt>,
        failure: ((PhoneControlOutcome) -> Unit)? = null,
        stale: ((PhoneControlResult<PhoneActionAttempt>) -> Unit)? = null,
        reviewCurrent: () -> Boolean = { true },
        before: () -> Unit = {},
        complete: (PhoneActionAttempt, Long) -> Unit,
    ) {
        withAct(period) { act ->
            if (sessionScreen.sessionPage?.operateSessions == false || !reviewCurrent()) return@withAct
            before()
            task({ maySend -> operation(act) { maySend() && act.isActive(SystemClock.elapsedRealtime()) } },
                { outcome ->
                    if (outcome == PhoneControlOutcome.EXPIRED) expireAction(null)
                    else if (failure == null) activity.showFailure(outcome) else failure(outcome)
                }, stale) { attempt, token ->
                actState.scheduleExpiry()
                if (attempt.outcome == PhoneControlOutcome.EXPIRED) expireAction(attempt)
                else complete(attempt, token)
            }
        }
    }

    private fun expireAction(attempt: PhoneActionAttempt?) {
        invalidateAct()
        activity.busy = false
        if (attempt != null) reconciliation.rememberAttempt(attempt)
        activity.render(if (attempt == null) R.string.phone_act_not_sent else R.string.phone_send_unknown)
        reconciliation.scheduleReconciliation(0)
        sessionScreen.scheduleRefresh()
    }

    private fun deliverPeriod(
        token: Long, result: PhoneControlResult<PhoneControlPeriod>,
        failure: (PhoneControlOutcome) -> Unit, opened: (PhoneControlPeriod) -> Unit,
    ) {
        if (result is PhoneControlResult.Value) {
            val pending = PendingPeriod(token, result.value)
            if (!activity.active(token) || !pendingPeriod.compareAndSet(null, pending)) {
                result.value.lock()
                if (!result.value.readOnly) activity.client.endAct(result.value.grant, result.value.periodId)
            } else if (!activity.active(token) && pendingPeriod.compareAndSet(pending, null)) {
                result.value.lock()
                if (!result.value.readOnly) activity.client.endAct(result.value.grant, result.value.periodId)
            }
        }
        activity.runOnUiThread {
            if (!activity.active(token)) {
                takePeriod(token)?.let(::discardOpened)
                return@runOnUiThread
            }
            activity.busy = false
            when (result) {
                is PhoneControlResult.Value -> takePeriod(token)?.let(opened)
                is PhoneControlResult.Failure -> failure(result.outcome)
            }
        }
    }

    /**
     * Queue one operation and complete on the main thread only while
     * its generation is still active. The stale callback owns any discarded result cleanup.
     */
    fun <T> task(
        operation: (() -> Boolean) -> PhoneControlResult<T>,
        failure: ((PhoneControlOutcome) -> Unit)? = null,
        stale: ((PhoneControlResult<T>) -> Unit)? = null,
        showBusy: Boolean = true,
        local: Boolean = false,
        complete: (T, Long) -> Unit,
    ) {
        val token = activity.generation.incrementAndGet()
        if (openingAct && openingToken != token) cancelOpening()
        localTask = token.takeIf { local }
        if (showBusy) {
            activity.busy = true
            activity.render()
        }
        val worker = if (local) activity.removalExecutor else activity.networkExecutor
        worker.execute {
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
            activity.rememberSessionHistory()
            queueControls.clearEdit()
            voiceArchive.clearVoiceReview()
            if (voice.recording) voice.stopVoice(false)
            voice.cancelVoicePreparation()
            lockPeriod()
            reconciliation.resetReconciliation()
            sessionScreen.cancelRefresh()
            reconciliation.cancelPoll()
            if (!offline.showingOffline && !composer.showingDrafts) {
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

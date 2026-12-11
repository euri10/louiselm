package dev.louiselm.capture

import android.app.AlertDialog
import android.os.SystemClock
import android.view.View
import android.widget.Button
import android.widget.TextView
import java.security.MessageDigest

private data class PhoneStopCard(
    val target: PhoneControlTarget, val revision: Long, val turnId: String, val button: Button, val status: TextView,
)

private data class PhoneReplacementFlight(
    val target: PhoneControlTarget, val turnId: String, val operationId: String, val period: PhoneControlPeriod,
    val draft: PhoneSubmittedDraft?,
)

/** Owns Stop and Stop-and-send controls and the in-memory, period-bound replacement flight. */
internal class PhoneStopControls(private val activity: PhoneControlActivity) {
    private val actionHistory get() = activity.actionHistory
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val reconciliation get() = activity.reconciliation
    private val runReview get() = activity.runReview
    private val sessionScreen get() = activity.sessionScreen
    private val sessionSelection get() = activity.sessionSelection
    private val voice get() = activity.voice

    private lateinit var stopAndSendButton: Button
    private lateinit var stopAndSendStatus: TextView
    private var stopCard: PhoneStopCard? = null
    private var replacementFlight: PhoneReplacementFlight? = null

    val replacementOperationId: String? get() = replacementFlight?.operationId

    fun clearReplacement() {
        replacementFlight = null
    }

    fun clearStopCard() {
        stopCard = null
    }

    fun hideStopAndSend() {
        stopAndSendButton.visibility = View.GONE
        stopAndSendStatus.visibility = View.GONE
    }

    fun addStopAndSend(add: (View) -> Unit) {
        stopAndSendButton = Button(activity).apply {
            setText(R.string.phone_stop_and_send)
            setOnClickListener { reviewStopAndSend() }
        }
        add(stopAndSendButton)
        stopAndSendStatus = TextView(activity).apply { visibility = View.GONE }
        add(stopAndSendStatus)
    }

    fun addStopCard(page: PhoneControlReply.SessionPage) {
        val selected = sessionScreen.target
        val turn = page.stopTurnId ?: page.queue?.replacement?.takeIf {
            it.status == "acknowledged" && it.cancellation == "acknowledged"
        }?.targetTurnId
        if (selected != null && turn != null && runReview.linkedRunSession == null) {
            val button = Button(activity).apply { setText(R.string.phone_stop) }
            val status = TextView(activity)
            val card = PhoneStopCard(selected, page.revision, turn, button, status)
            stopCard = card
            button.setOnClickListener { reviewStop(card) }
            activity.conversation.addView(button)
            activity.conversation.addView(status)
        }
    }

    private fun relatedStops(): List<PendingPhoneAction> {
        val selected = sessionScreen.target ?: return emptyList()
        val receiver = authority.period?.grant?.receiverIdentity ?: return emptyList()
        return reconciliation.pendingActions.filter { it.action == 9 && it.receiverIdentity == receiver &&
            it.controllerId == selected.controllerId && it.subjectId == selected.subjectId }
    }

    fun stopDigest(turn: String): String = phoneControlHex(
        MessageDigest.getInstance("SHA-256").digest(byteArrayOf(1) + phoneControlHex(turn, 16)),
    )

    private fun stopAvailable(card: PhoneStopCard): Boolean {
        val page = sessionScreen.sessionPage ?: return false
        val pending = page.queue?.replacement?.takeIf { it.status == "acknowledged" && it.cancellation == "acknowledged" }
        if (!activity.foreground || activity.busy || offline.showingOffline || composer.showingDrafts || sessionSelection.showingSelection || actionHistory.showingActionHistory ||
            runReview.showingPrepared || runReview.showingRuns || voice.showingVoice || runReview.linkedRunSession != null || sessionScreen.target != card.target ||
            page.revision != card.revision || (page.stopTurnId != card.turnId && pending?.targetTurnId != card.turnId) ||
            authority.period?.isActive(SystemClock.elapsedRealtime()) != true || !authority.canRequestSessionActions ||
            !reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable) return false
        val digest = stopDigest(card.turnId)
        return relatedStops().none { action ->
            when (reconciliation.evidence[action.operationId]?.state) {
                PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reconciliation.reviewed
                PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED -> action.payloadHash == digest
                else -> true
            }
        }
    }

    fun updateStopControl() {
        val card = stopCard ?: return
        card.button.isEnabled = stopAvailable(card)
        val related = relatedStops()
        card.status.setText(when {
            related.any { reconciliation.evidence[it.operationId]?.state !in
                setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED, PhoneActionState.FENCED_NO_EFFECT) } -> R.string.phone_stop_unknown
            related.any { it.payloadHash == stopDigest(card.turnId) &&
                reconciliation.evidence[it.operationId]?.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED) } -> R.string.phone_stop_requested
            else -> R.string.phone_stop_ready
        })
    }

    fun updateStopAndSendControl() {
        val card = stopCard
        val visible = composer.sendVisible && card != null
        stopAndSendButton.visibility = if (visible) View.VISIBLE else View.GONE
        val replacementPending = replacementFlight != null || sessionScreen.sessionPage?.queue?.replacement != null
        val uncertain = sessionScreen.sessionPage?.queue?.uncertain == true
        stopAndSendButton.isEnabled = card != null && stopAvailable(card) && composer.sendEnabled && !replacementPending && !uncertain
        val reason = if (visible && composer.sendEnabled && !stopAndSendButton.isEnabled) when {
            replacementPending -> R.string.phone_stop_and_send_pending
            uncertain -> R.string.phone_stop_and_send_uncertain
            else -> R.string.phone_stop_and_send_unavailable
        } else null
        stopAndSendStatus.visibility = if (reason != null) View.VISIBLE else View.GONE
        stopAndSendStatus.text = reason?.let(activity::getString).orEmpty()
    }

    private fun reviewStopAndSend() {
        val card = stopCard ?: return
        if (!stopAndSendButton.isEnabled || !stopAvailable(card)) return
        val current = authority.period ?: return
        val source = composer.draftSource ?: return
        val snapshot = composer.editorSnapshot(source)
        val text = composer.draftSendText(snapshot)
        try {
            phoneControlReplacementPayload(card.turnId, text)
        } catch (_: IllegalArgumentException) {
            composer.noteSendOutcome(R.string.phone_send_invalid)
            activity.render()
            return
        }
        val dialog = AlertDialog.Builder(activity).setTitle(R.string.phone_stop_and_send)
            .setMessage(activity.getString(R.string.phone_stop_and_send_review, text))
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_stop_and_send) { _, _ ->
                if (authority.period === current && stopAndSendButton.isEnabled && stopAvailable(card) &&
                    composer.matchesSelectedDraft(snapshot)) {
                    activity.withNetwork { submitStopAndSend(current, card, snapshot, text) }
                } else activity.render(R.string.phone_send_review_changed)
            }.create()
        activity.showReview(dialog)
    }

    private fun submitStopAndSend(current: PhoneControlPeriod, card: PhoneStopCard, snapshot: PhoneDraft, text: String) {
        if (authority.period !== current || !stopAvailable(card) || !stopAndSendButton.isEnabled) return
        val local = composer.draftKey ?: return
        val saved = composer.reviewedVersion(snapshot) ?: return
        val mutation = composer.mutationEpoch
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: return
        // A transient pause may delay the reply; retaining its identity is not dispatch authority.
        fun remember(attempt: PhoneActionAttempt): Boolean {
            val act = authority.actPeriod?.takeIf { it.periodId == attempt.pending.periodId } ?: return false
            if (activity.isDestroyed || activity.isFinishing || !activity.deviceUsable() || authority.period !== current || sessionScreen.target != card.target ||
                pairing.binding() != binding || !current.isActive(SystemClock.elapsedRealtime()) ||
                attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) return false
            val known = reconciliation.evidence[attempt.pending.operationId]
            if (replacementFlight?.let { it.operationId != attempt.pending.operationId } == true ||
                known?.state in setOf(PhoneActionState.FENCED_NO_EFFECT, PhoneActionState.REJECTED, PhoneActionState.DETAILS_REMOVED)) return false
            reconciliation.rememberPending(attempt.pending)
            if (known == null) attempt.record?.let(reconciliation::rememberRecord)
            if (attempt.record?.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED) ||
                attempt.record == null && attempt.outcome == PhoneControlOutcome.UNAVAILABLE) {
                replacementFlight = PhoneReplacementFlight(card.target, card.turnId, attempt.pending.operationId, act, attempt.pending.draft)
            }
            if (attempt.record?.state !in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED)) {
                composer.noteSendOutcome(R.string.phone_send_unknown)
            }
            return true
        }
        authority.actTask({ act, maySend ->
            val permitted = {
                activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime()) &&
                    local.isAvailable()
            }
            composer.submitReviewed(saved, text, local, mutation, permitted) { submitted ->
                activity.client.stopAndSend(act, card.target, card.revision, card.turnId, text, activity.pendingActionsStore,
                    SystemClock.elapsedRealtime(), submitted, permitted)
            }
        }, { outcome ->
            if (!activity.foreground) return@actTask
            if (outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                activity.lockWorkspace()
                activity.showFailure(outcome)
            } else {
                val message = if (outcome == PhoneControlOutcome.STALE_SUBJECT) R.string.phone_send_review_changed
                    else R.string.phone_send_unavailable
                composer.noteSendOutcome(message)
                activity.render(message)
                reconciliation.scheduleReconciliation(0)
            }
        }, stale = { result ->
            if (result is PhoneControlResult.Value && remember(result.value) && activity.foreground) {
                reconciliation.scheduleReconciliation(0)
                sessionScreen.scheduleRefresh()
            }
        }, before = { reconciliation.reconciliationLoaded = false }) { attempt, _ ->
            activity.busy = false
            if (attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                if (activity.foreground && authority.period === current && pairing.binding() == binding) {
                    activity.lockWorkspace()
                    activity.showFailure(requireNotNull(attempt.outcome))
                }
                return@actTask
            }
            if (!remember(attempt) || !activity.foreground) return@actTask
            activity.render()
            reconciliation.scheduleReconciliation(0)
            sessionScreen.scheduleRefresh()
        }
    }

    fun maybeDispatchReplacement(page: PhoneControlReply.SessionPage) {
        val flight = replacementFlight ?: return
        val current = authority.period ?: return
        if (!activity.foreground || authority.actPeriod !== flight.period || sessionScreen.target != flight.target || !flight.period.isActive(SystemClock.elapsedRealtime())) {
            replacementFlight = null
            return
        }
        val evidence = reconciliation.evidence[flight.operationId]?.state
        if (evidence in setOf(PhoneActionState.FENCED_NO_EFFECT, PhoneActionState.REJECTED, PhoneActionState.DETAILS_REMOVED)) {
            replacementFlight = null
            return
        }
        if (evidence !in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED)) return
        val queue = page.queue ?: return
        val replacement = queue.replacement ?: return
        if (replacement.phoneOperationId != flight.operationId || replacement.targetTurnId != flight.turnId ||
            replacement.status in setOf("unsent", "uncertain")) {
            replacementFlight = null
            return
        }
        if (activity.busy || !reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable || queue.uncertain || page.status != "ready" ||
            replacement.status != "acknowledged" || replacement.cancellation != "acknowledged") return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: return
        replacementFlight = null
        authority.task({ maySend ->
            activity.client.dispatchReplacement(flight.period, flight.target, page.revision, flight.turnId, replacement.entry.id,
                flight.operationId, activity.pendingActionsStore, SystemClock.elapsedRealtime(), flight.draft) {
                activity.foreground && maySend() && pairing.binding() == binding && flight.period.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome ->
            if (!activity.foreground) return@task
            if (outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                activity.lockWorkspace(preserveAct = false)
                activity.showFailure(outcome)
            } else activity.render(R.string.phone_send_unknown)
            reconciliation.scheduleReconciliation(0)
        }) { attempt, _ ->
            activity.busy = false
            if (!activity.foreground || authority.period !== current || authority.actPeriod !== flight.period || pairing.binding() != binding || !flight.period.isActive(SystemClock.elapsedRealtime())) return@task
            reconciliation.rememberAttempt(attempt)
            if (attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                activity.lockWorkspace(preserveAct = false)
                activity.showFailure(requireNotNull(attempt.outcome))
                return@task
            }
            if (attempt.record?.state != PhoneActionState.DISPATCHED) composer.noteSendOutcome(R.string.phone_send_unknown)
            activity.render()
            reconciliation.scheduleReconciliation(0)
            sessionScreen.scheduleRefresh()
        }
    }

    private fun reviewStop(card: PhoneStopCard) {
        if (!stopAvailable(card)) return
        val dialog = AlertDialog.Builder(activity).setTitle(R.string.phone_stop)
            .setMessage(if (sessionScreen.sessionPage?.stopTurnId == card.turnId) R.string.phone_stop_review else R.string.phone_stop_replacement_review)
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_stop) { _, _ ->
                if (stopAvailable(card)) activity.withNetwork { submitStop(card) } else activity.render(R.string.phone_send_review_changed)
            }.create()
        activity.showReview(dialog)
    }

    private fun submitStop(card: PhoneStopCard) {
        if (!stopAvailable(card)) return
        val current = authority.period ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: return
        authority.actTask({ act, maySend ->
            activity.client.stopTurn(act, card.target, card.revision, card.turnId, activity.pendingActionsStore,
                SystemClock.elapsedRealtime()) {
                activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome ->
            if (!activity.foreground) return@actTask
            if (outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                activity.lockWorkspace()
                activity.showFailure(outcome)
            } else {
                activity.render()
                reconciliation.scheduleReconciliation(0)
            }
        }, before = { reconciliation.reconciliationLoaded = false }) { attempt, _ ->
            activity.busy = false
            if (!activity.foreground || authority.period !== current || pairing.binding() != binding || !current.isActive(SystemClock.elapsedRealtime())) return@actTask
            reconciliation.rememberAttempt(attempt)
            if (attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                activity.lockWorkspace()
                activity.showFailure(requireNotNull(attempt.outcome))
            } else {
                activity.render()
                reconciliation.scheduleReconciliation(0)
                sessionScreen.scheduleRefresh()
            }
        }
    }
}

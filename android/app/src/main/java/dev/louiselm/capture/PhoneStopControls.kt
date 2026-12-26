package dev.louiselm.capture

import android.app.AlertDialog
import android.os.SystemClock
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.view.isVisible
import java.security.MessageDigest

private data class PhoneStopCard(
    val target: PhoneControlTarget, val revision: Long, val turnId: String, val button: Button, val status: TextView,
)

private data class PhoneReplacementFlight(
    val target: PhoneControlTarget, val turnId: String, val operationId: String, val period: PhoneControlPeriod,
    val draft: PhoneSubmittedDraft?,
)

/** Owns plain Stop and the in-memory, period-bound replacement flight. */
internal class PhoneStopControls(private val activity: PhoneControlActivity) {
    private val actionHistory get() = activity.actionHistory
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val reconciliation get() = activity.reconciliation
    private val sessionScreen get() = activity.sessionScreen
    private val sessionSelection get() = activity.sessionSelection
    private val voice get() = activity.voice

    private lateinit var row: LinearLayout
    private lateinit var stop: Button
    private lateinit var send: Button
    private var stopCard: PhoneStopCard? = null
    private var replacementFlight: PhoneReplacementFlight? = null

    val replacementOperationId: String? get() = replacementFlight?.operationId
    val replacementPending: Boolean
        get() = replacementFlight != null || sessionScreen.sessionPage?.queue?.replacement != null

    fun clearReplacement() {
        replacementFlight = null
    }

    fun clearStopCard() {
        stopCard = null
    }

    /** Reply, Answer and Send occupy the same space to the right of Stop. */
    fun addDock(sendButton: Button) {
        send = sendButton
        stop = Button(activity).apply {
            setText(R.string.phone_stop_work)
            contentDescription = activity.getString(R.string.phone_stop_work_description)
            pill(outline = true)
            minHeight = dp(58)
            setOnClickListener {
                if (isShown && isEnabled) stopCard?.let(::reviewStop)
            }
        }
        row = LinearLayout(activity).apply {
            gravity = Gravity.CENTER_VERTICAL
            pad(16, 8, 16, 16)
            addView(stop, LinearLayout.LayoutParams(0, -2, 1f).apply { marginEnd = dp(12) })
            addView(activity.sessionDock, LinearLayout.LayoutParams(0, -2, 1f))
            addView(send, LinearLayout.LayoutParams(0, -2, 1f))
        }
        activity.sendDock.addView(row)
    }

    fun addStopCard(page: PhoneControlReply.SessionPage, menu: LinearLayout) {
        val selected = sessionScreen.target
        val turn = page.stopTurnId ?: page.queue?.replacement?.takeIf {
            it.status == "acknowledged" && it.cancellation == "acknowledged"
        }?.targetTurnId
        if (selected != null && turn != null) {
            val button = Button(activity).apply {
                setText(R.string.phone_stop)
                menuRow(R.drawable.ic_pause, destructive = true)
            }
            val status = TextView(activity)
            val card = PhoneStopCard(selected, page.revision, turn, button, status)
            stopCard = card
            button.setOnClickListener { reviewStop(card) }
            menu.addView(button)
            menu.addView(status)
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

    private fun stopBlockReason(target: PhoneControlTarget, revision: Long, turnId: String): Int? {
        val page = sessionScreen.sessionPage ?: return R.string.phone_stop_and_send_unavailable
        val pending = page.queue?.replacement?.takeIf { it.status == "acknowledged" && it.cancellation == "acknowledged" }
        val sameTurn = page.stopTurnId == turnId && page.revision >= revision
        val sameVeto = page.stopTurnId == null && pending?.targetTurnId == turnId && page.revision == revision
        if (!activity.foreground || activity.busy || offline.showingOffline || composer.showingDrafts || sessionSelection.showingSelection || actionHistory.showingActionHistory ||
            voice.showingVoice || sessionScreen.target != target ||
            (!sameTurn && !sameVeto) ||
            authority.period?.isActive(SystemClock.elapsedRealtime()) != true) return R.string.phone_stop_and_send_unavailable
        if (!page.operateSessions || !authority.canRequestSessionActions) return R.string.phone_unsupported
        if (!reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable) return R.string.phone_send_wait
        val digest = stopDigest(turnId)
        for (action in relatedStops()) {
            when (reconciliation.evidence[action.operationId]?.state) {
                PhoneActionState.FENCED_NO_EFFECT -> if (action.operationId !in reconciliation.reviewed) return R.string.phone_send_review
                PhoneActionState.ACCEPTED -> if (action.payloadHash == digest) return R.string.phone_stop_requested
                PhoneActionState.COMPLETED -> if (action.payloadHash == digest) return R.string.phone_stop_and_send_already_stopped
                else -> return R.string.phone_stop_unknown
            }
        }
        return null
    }

    private fun stopAvailable(card: PhoneStopCard): Boolean =
        stopBlockReason(card.target, card.revision, card.turnId) == null

    fun updateStopControl() {
        val page = sessionScreen.sessionPage
        val live = page != null && page.operateSessions && !offline.showingOffline &&
            !composer.showingDrafts && !voice.showingVoice && activity.foreground
        row.isVisible = send.isVisible || activity.sessionDock.isVisible
        activity.sendDock.setBackgroundColor(if (send.isVisible) 0xffeef1f6.toInt() else android.graphics.Color.TRANSPARENT)
        activity.sendDock.elevation = if (send.isVisible) row.dp(4).toFloat() else 0f
        // Reserve Send’s width when work ends. Reply can use the full row.
        stop.visibility = when {
            !live -> View.GONE
            page.stopTurnId != null || page.status in WORKING_SESSION_STATES || composer.awaitingWorkPage(page) -> View.VISIBLE
            send.isVisible -> View.INVISIBLE
            else -> View.GONE
        }
        val card = stopCard
        val reason = if (card == null) R.string.phone_stop_and_send_unavailable
            else stopBlockReason(card.target, card.revision, card.turnId)
        stop.isEnabled = reason == null && page?.stopTurnId != null
        val description = reason?.let(activity::getString)
        if (stop.stateDescription != description) stop.stateDescription = description
        if (card != null) {
            card.button.isEnabled = reason == null
            card.button.stateDescription = stop.stateDescription
            card.status.setText(reason ?: R.string.phone_stop_ready)
        }
    }

    /** The reserved replacement is independent of the 20 ordinary waiting places. */
    fun replacementBlockReason(page: PhoneControlReply.SessionPage, text: String): Int? {
        if (page.queue?.uncertain == true) return R.string.phone_queue_uncertain
        if (page.queue?.replacement?.status == "unsent") return R.string.phone_stop_and_send_unsent
        if (replacementPending) return R.string.phone_stop_and_send_pending
        if (page.status == "cancelling") return R.string.phone_stop_and_send_cancelling
        val turn = page.stopTurnId ?: return R.string.phone_stop_and_send_unavailable
        val target = sessionScreen.target ?: return R.string.phone_stop_and_send_unavailable
        stopBlockReason(target, page.revision, turn)?.let { return it }
        return try {
            phoneControlReplacementPayload(turn, text)
            null
        } catch (_: IllegalArgumentException) {
            R.string.phone_stop_and_send_invalid
        }
    }

    /** Submit the already chosen exact interruption; no second review or ordinary-Send fallback. */
    fun submitStopAndSend(review: PhoneSendReview) {
        if (!review.choices.requiresChoice || review.choices.interruptionBlocked != null) return
        val current = review.period
        val target = review.target
        val turn = review.page.stopTurnId ?: return
        val text = review.text
        val local = composer.draftKey ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: return
        // A transient pause may delay the reply; retaining its identity is not dispatch authority.
        fun remember(attempt: PhoneActionAttempt): Boolean {
            val act = authority.actPeriod?.takeIf { it.periodId == attempt.pending.periodId } ?: return false
            if (activity.isDestroyed || activity.isFinishing || !activity.deviceUsable() || authority.period !== current || sessionScreen.target != target ||
                pairing.binding() != binding || !current.isActive(SystemClock.elapsedRealtime()) ||
                attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) return false
            val known = reconciliation.evidence[attempt.pending.operationId]
            if (replacementFlight?.let { it.operationId != attempt.pending.operationId } == true ||
                known?.state in setOf(PhoneActionState.FENCED_NO_EFFECT, PhoneActionState.REJECTED, PhoneActionState.DETAILS_REMOVED)) return false
            reconciliation.rememberPending(attempt.pending)
            if (known == null) attempt.record?.let(reconciliation::rememberRecord)
            if (attempt.record?.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED) ||
                attempt.record == null && attempt.outcome == PhoneControlOutcome.UNAVAILABLE) {
                replacementFlight = PhoneReplacementFlight(target, turn, attempt.pending.operationId, act, attempt.pending.draft)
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
            composer.submitReviewed(review.draft, text, local, review.mutation, permitted) { submitted ->
                activity.client.stopAndSend(act, target, review.page.revision, turn, text, activity.pendingActionsStore,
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
        }, reviewCurrent = { composer.checkSendReview(review) }, before = { reconciliation.reconciliationLoaded = false }) { attempt, _ ->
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
        if (!page.operateSessions || !activity.foreground || authority.actPeriod !== flight.period || sessionScreen.target != flight.target || !flight.period.isActive(SystemClock.elapsedRealtime())) {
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
            (activity.application as CaptureApplication).withDrafts(listOfNotNull(flight.draft?.id)) {
                activity.client.dispatchReplacement(flight.period, flight.target, page.revision, flight.turnId, replacement.entry.id,
                    flight.operationId, activity.pendingActionsStore, SystemClock.elapsedRealtime(), flight.draft) {
                    activity.foreground && maySend() && pairing.binding() == binding && flight.period.isActive(SystemClock.elapsedRealtime())
                }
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
        }, reviewCurrent = { authority.period === current && stopAvailable(card) },
            before = { reconciliation.reconciliationLoaded = false }) { attempt, _ ->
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

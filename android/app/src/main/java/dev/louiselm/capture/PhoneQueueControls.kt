package dev.louiselm.capture

import android.app.AlertDialog
import android.os.SystemClock
import android.view.View
import android.widget.Button
import android.widget.TextView

/** Owns queue presentation and explicit revision-bound queue operations. */
internal class PhoneQueueControls(private val activity: PhoneControlActivity) {
    private val actionHistory get() = activity.actionHistory
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val reconciliation get() = activity.reconciliation
    private val runReview get() = activity.runReview
    private val sessionScreen get() = activity.sessionScreen
    private val sessionSelection get() = activity.sessionSelection
    private val voice get() = activity.voice

    private lateinit var queueEditButton: Button
    fun dismissEditDialog() = activity.textDrafts.dismissDialog()

    fun clearEdit() = dismissEditDialog()

    fun addQueueRecovery(add: (View) -> Unit) {
        queueEditButton = Button(activity).apply {
            setText(R.string.phone_queue_recover)
            setOnClickListener { activity.textDrafts.recoverQueue() }
        }
        add(queueEditButton)
    }

    fun renderRecovery() {
        queueEditButton.visibility = if (activity.foreground && activity.textDrafts.available &&
            activity.textDrafts.hasQueueEdits) View.VISIBLE else View.GONE
    }

    fun addQueue(page: PhoneControlReply.SessionPage, line: (String) -> TextView) {
        val queue = page.queue
        if (queue != null) {
            fun queueEntry(label: String, entry: PhoneQueueEntry) {
                line(activity.getString(R.string.phone_queue_entry, label, entry.text))
                if (entry.truncated) line(activity.getString(R.string.phone_truncated))
            }
            line(activity.getString(R.string.phone_queue_heading))
            line(activity.getString(R.string.phone_queue_pending)).apply { tag = R.string.phone_queue_pending; visibility = View.GONE }
            val queueTarget = sessionScreen.target
            if (queue.paused && runReview.linkedRunSession == null) {
                line(activity.getString(R.string.phone_queue_paused))
                if (queueTarget != null) activity.conversation.addView(Button(activity).apply {
                    isAllCaps = false
                    text = activity.getString(R.string.phone_queue_continue)
                    tag = R.string.phone_queue_manage
                    setOnClickListener { mutateQueue(8, queueTarget, queue.revision) }
                })
            }
            if (queue.uncertain) line(activity.getString(R.string.phone_queue_uncertain))
            queue.stop?.let { stop -> line(activity.getString(R.string.phone_stop_outcome, queueCancellation(stop.status))) }
            queue.active?.let { active ->
                queueEntry(activity.getString(R.string.phone_queue_active, queueState(active.status)), active.entry)
            }
            if (queue.entries.isEmpty()) line(activity.getString(R.string.phone_queue_empty))
            for ((index, entry) in queue.entries.withIndex()) {
                val label = if (queue.paused) R.string.phone_queue_waiting_paused else R.string.phone_queue_waiting
                queueEntry(activity.getString(label, index + 1), entry)
                activity.conversation.addView(Button(activity).apply {
                    isAllCaps = false
                    text = activity.getString(R.string.phone_queue_manage)
                    tag = R.string.phone_queue_manage
                    setOnClickListener { if (queueTarget != null) manageQueueEntry(entry, index, queue.entries.size, queueTarget, queue.revision) }
                })
            }
            queue.replacement?.let { replacement ->
                queueEntry(activity.getString(R.string.phone_queue_replacement, queueState(replacement.status)), replacement.entry)
                line(activity.getString(R.string.phone_queue_cancellation, queueCancellation(replacement.cancellation)))
            }
        } else line(activity.getString(R.string.phone_queue_unavailable))
    }

    private fun queueState(status: String): String = activity.getString(when (status) {
        "admitting" -> R.string.phone_queue_state_admitting
        "dispatched" -> R.string.phone_queue_state_dispatched
        "not_sent" -> R.string.phone_queue_state_not_sent
        "uncertain" -> R.string.phone_queue_state_uncertain
        "cancelling" -> R.string.phone_queue_state_cancelling
        "acknowledged" -> R.string.phone_queue_state_acknowledged
        else -> R.string.phone_queue_state_unsent
    })

    private fun queueCancellation(status: String): String = activity.getString(when (status) {
        "requesting" -> R.string.phone_queue_cancel_requesting
        "requested" -> R.string.phone_queue_cancel_requested
        "acknowledged" -> R.string.phone_queue_cancel_acknowledged
        "completed" -> R.string.phone_queue_cancel_completed
        "not_sent" -> R.string.phone_queue_cancel_not_sent
        "failed" -> R.string.phone_stop_failed
        "vetoed" -> R.string.phone_stop_vetoed
        else -> R.string.phone_queue_cancel_unknown
    })

    fun relatedQueueActions(): List<PendingPhoneAction> {
        val selected = sessionScreen.target ?: return emptyList()
        val receiver = authority.period?.grant?.receiverIdentity ?: return emptyList()
        return reconciliation.pendingActions.filter { it.action in 5..8 && it.receiverIdentity == receiver &&
            it.controllerId == selected.controllerId && it.subjectId == selected.subjectId }
    }

    private fun queueBlocked(): Boolean = relatedQueueActions().any { action ->
        when (reconciliation.evidence[action.operationId]?.state) {
            PhoneActionState.COMPLETED -> action.expectedRevision == sessionScreen.sessionPage?.queue?.revision
            PhoneActionState.DETAILS_REMOVED -> action.expectedRevision == sessionScreen.sessionPage?.queue?.revision && action.operationId !in reconciliation.reviewed
            PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reconciliation.reviewed
            else -> true
        }
    }

    private fun queueAvailable(): Boolean = activity.foreground && !activity.busy && !offline.showingOffline && !composer.showingDrafts &&
        !sessionSelection.showingSelection && !actionHistory.showingActionHistory && !runReview.showingPrepared && !runReview.showingRuns && !voice.showingVoice &&
        runReview.linkedRunSession == null && sessionScreen.target != null && sessionScreen.sessionPage?.queue?.uncertain == false &&
        authority.period?.isActive(SystemClock.elapsedRealtime()) == true && authority.canRequestSessionActions &&
        reconciliation.reconciliationLoaded && reconciliation.answerStorageAvailable && !queueBlocked()

    fun updateQueueControls() {
        if (!activity.hasConversation()) return
        val review = relatedQueueActions().any { action ->
            val state = reconciliation.evidence[action.operationId]?.state
            action.operationId !in reconciliation.reviewed && (state == PhoneActionState.FENCED_NO_EFFECT ||
                state == PhoneActionState.DETAILS_REMOVED && action.expectedRevision == sessionScreen.sessionPage?.queue?.revision)
        }
        val waiting = !reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable || queueBlocked()
        for (index in 0 until activity.conversation.childCount) {
            val view = activity.conversation.getChildAt(index)
            if (view is Button && view.tag == R.string.phone_queue_manage) view.isEnabled = queueAvailable()
            if (view is TextView && view.tag == R.string.phone_queue_pending) {
                view.visibility = if (waiting) View.VISIBLE else View.GONE
                view.setText(if (review) R.string.phone_queue_review else R.string.phone_queue_pending)
            }
        }
    }

    private fun mutateQueue(action: Int, requested: PhoneControlTarget, revision: Long,
        entry: PhoneQueueEntry? = null, position: Int = 0, snapshot: PhoneTextSnapshot? = null) {
        if (action == 7 && snapshot == null) {
            activity.render(R.string.phone_draft_save_failed)
            return
        }
        if (!queueAvailable() || sessionScreen.target != requested || sessionScreen.sessionPage?.queue?.revision != revision) {
            activity.render(R.string.phone_queue_changed)
            return
        }
        val current = authority.period ?: return
        val binding = PairingStore(activity.applicationContext).binding() ?: return
        val local = composer.draftKey
        authority.actTask({ act, maySend ->
            when (val submitted = activity.textDrafts.references(listOfNotNull(snapshot), local)) {
                is PhoneControlResult.Failure -> submitted
                is PhoneControlResult.Value -> activity.client.queueAction(act, requested, revision,
                    action, entry?.id ?: "00".repeat(16), position, snapshot?.draft?.text.orEmpty(), activity.pendingActionsStore,
                    SystemClock.elapsedRealtime(), submitted.value) {
                    activity.foreground && maySend() && PairingStore(activity.applicationContext).binding() == binding &&
                        current.isActive(SystemClock.elapsedRealtime())
                }
            }
        }, { outcome ->
            if (activity.foreground) {
                activity.showFailure(outcome)
                reconciliation.scheduleReconciliation(0)
            }
        }, before = { reconciliation.reconciliationLoaded = false }) { attempt, _ ->
            activity.busy = false
            if (!activity.foreground || authority.period !== current || !current.isActive(SystemClock.elapsedRealtime())) return@actTask
            reconciliation.rememberAttempt(attempt)
            if (attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                activity.lockWorkspace()
                activity.showFailure(requireNotNull(attempt.outcome))
            } else {
                activity.render()
                reconciliation.scheduleReconciliation(0)
                if (attempt.record?.state == PhoneActionState.COMPLETED) sessionScreen.readTarget(interaction = false) else sessionScreen.scheduleRefresh()
            }
        }
    }

    private fun manageQueueEntry(entry: PhoneQueueEntry, index: Int, count: Int, target: PhoneControlTarget, revision: Long) {
        if (!queueAvailable() || sessionScreen.target != target || sessionScreen.sessionPage?.queue?.revision != revision) return
        val actions = mutableListOf<String>().apply {
            add(activity.getString(R.string.phone_queue_cancel))
            if (index > 0) add(activity.getString(R.string.phone_queue_move_earlier))
            if (index + 1 < count) add(activity.getString(R.string.phone_queue_move_later))
            add(activity.getString(R.string.phone_queue_replace))
        }.toTypedArray()
        val dialog = AlertDialog.Builder(activity).setTitle(R.string.phone_queue_manage).setItems(actions) { _, which ->
            when (actions[which]) {
                activity.getString(R.string.phone_queue_cancel) -> mutateQueue(5, target, revision, entry)
                activity.getString(R.string.phone_queue_move_earlier) -> mutateQueue(6, target, revision, entry, index)
                activity.getString(R.string.phone_queue_move_later) -> mutateQueue(6, target, revision, entry, index + 2)
                activity.getString(R.string.phone_queue_replace) -> {
                    if (entry.id == "00".repeat(16)) {
                        activity.render(R.string.phone_invalid)
                        return@setItems
                    }
                    val draft = activity.textDrafts.template(target, PhoneDraftEditor(PhoneDraftInput.QUEUE, entry.id))
                    if (draft == null || !activity.textDrafts.available) {
                        activity.render(R.string.phone_draft_unavailable)
                    } else activity.textDrafts.showEditor(draft) { snapshot ->
                        mutateQueue(7, target, revision, entry, snapshot = snapshot)
                    }
                }
            }
        }.create()
        activity.showSecureDialog(dialog)
    }
}

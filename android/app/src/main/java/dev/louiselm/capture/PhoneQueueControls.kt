package dev.louiselm.capture

import android.app.AlertDialog
import android.os.SystemClock
import android.text.Editable
import android.text.InputFilter
import android.text.InputType
import android.text.TextWatcher
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.TextView

private data class PhoneQueueEdit(
    val receiver: String, val target: PhoneControlTarget, val entryId: String, var text: String,
)

/**
 * Owns queue presentation, the temporary Replace editor and revision-bound queue actions.
 * Only the editor's text snapshot crosses configuration recreation.
 */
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
    private var queueEdit: PhoneQueueEdit? = null
    private var queueEditDialog: AlertDialog? = null

    fun restoreEdit(previous: Any?) {
        queueEdit = previous as? PhoneQueueEdit
    }

    fun retainedEdit(): Any? = queueEdit?.takeIf { it.text.isNotEmpty() }

    fun dismissEditDialog() {
        queueEditDialog?.dismiss()
        queueEditDialog = null
    }

    fun clearEdit() {
        queueEdit = null
        dismissEditDialog()
    }

    fun addQueueRecovery(add: (View) -> Unit) {
        queueEditButton = Button(activity).apply {
            setText(R.string.phone_queue_recover)
            setOnClickListener { queueEdit?.let { showQueueEdit(it) } }
        }
        add(queueEditButton)
    }

    fun renderRecovery(unlocked: Boolean) {
        queueEditButton.visibility = if (activity.foreground && unlocked && !queueEdit?.text.isNullOrEmpty()) View.VISIBLE else View.GONE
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
                queueEntry(activity.getString(R.string.phone_queue_waiting, index + 1), entry)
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
        entry: PhoneQueueEntry? = null, position: Int = 0, text: String = "") {
        if (!queueAvailable() || sessionScreen.target != requested || sessionScreen.sessionPage?.queue?.revision != revision) {
            activity.render(R.string.phone_queue_changed)
            return
        }
        val current = authority.period ?: return
        val binding = PairingStore(activity.applicationContext).binding() ?: return
        authority.actTask({ act, maySend ->
            activity.client.queueAction(act, requested, revision, action, entry?.id ?: "00".repeat(16), position, text,
                activity.pendingActionsStore, SystemClock.elapsedRealtime()) {
                activity.foreground && maySend() && PairingStore(activity.applicationContext).binding() == binding &&
                    current.isActive(SystemClock.elapsedRealtime())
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
        AlertDialog.Builder(activity).setTitle(R.string.phone_queue_manage).setItems(actions) { _, which ->
            when (actions[which]) {
                activity.getString(R.string.phone_queue_cancel) -> mutateQueue(5, target, revision, entry)
                activity.getString(R.string.phone_queue_move_earlier) -> mutateQueue(6, target, revision, entry, index)
                activity.getString(R.string.phone_queue_move_later) -> mutateQueue(6, target, revision, entry, index + 2)
                activity.getString(R.string.phone_queue_replace) -> {
                    val receiver = authority.period?.grant?.receiverIdentity ?: return@setItems
                    val existing = queueEdit
                    if (existing != null && (existing.receiver != receiver || existing.target != target || existing.entryId != entry.id)) {
                        showQueueEdit(existing)
                    } else {
                        val edit = existing ?: PhoneQueueEdit(receiver, target, entry.id, "").also { queueEdit = it }
                        showQueueEdit(edit) { text -> mutateQueue(7, target, revision, entry, text = text) }
                    }
                }
            }
        }.show()
    }

    private fun showQueueEdit(edit: PhoneQueueEdit, submit: ((String) -> Unit)? = null) {
        val input = EditText(activity).apply {
            hint = activity.getString(R.string.phone_queue_replace_hint)
            isSaveEnabled = false
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE
            filters = arrayOf(InputFilter.LengthFilter(4095))
            setText(edit.text)
            addTextChangedListener(object : TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
                override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
                override fun afterTextChanged(s: Editable?) {
                    if (!s.isNullOrEmpty()) edit.text = s.toString()
                }
            })
        }
        val builder = AlertDialog.Builder(activity).setTitle(R.string.phone_queue_replace)
            .setMessage(R.string.phone_queue_temporary).setView(input)
            .setNegativeButton(R.string.phone_queue_discard) { _, _ -> if (queueEdit === edit) queueEdit = null }
            .setNeutralButton(R.string.phone_queue_keep, null)
        if (submit != null) builder.setPositiveButton(android.R.string.ok) { _, _ ->
            if (input.text.isNotEmpty()) submit(input.text.toString())
        }
        queueEditDialog = builder.create().apply {
            setOnDismissListener {
                queueEditDialog = null
                if (queueEdit === edit && edit.text.isEmpty()) queueEdit = null
                if (activity.foreground && !activity.isDestroyed && !activity.isFinishing) activity.render()
            }
            show()
        }
    }
}

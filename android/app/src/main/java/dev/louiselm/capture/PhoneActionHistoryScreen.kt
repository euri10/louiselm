package dev.louiselm.capture

import android.graphics.Rect
import android.os.SystemClock
import android.view.View
import android.widget.Button
import android.widget.TextView
import androidx.core.view.doOnNextLayout

private const val PREVIOUS_SEND_PAGE_SIZE = 8

private data class ActionHistoryRows(
    val records: List<PhoneActionRecord>,
    val unavailable: List<Pair<PendingPhoneAction, PhoneControlOutcome>>,
    val nextAfter: String?,
)

/** Owns paginated receiver action-history presentation for one Activity. */
internal class PhoneActionHistoryScreen(private val activity: PhoneControlActivity) {
    private val attention get() = activity.attention
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val runReview get() = activity.runReview
    private val sessionScreen get() = activity.sessionScreen
    private val sessionSelection get() = activity.sessionSelection
    private val voice get() = activity.voice

    private lateinit var actionHistoryButton: Button
    private lateinit var moreActionHistoryButton: Button
    private var nextAfter: String? = null
    // Non-null means exact previous-send inspection, even if its local identity
    // could not be recovered. Never fall back to unrelated history in that case.
    private var previousSendActions: List<PendingPhoneAction>? = null
    var showingActionHistory = false

    fun clearPage() {
        nextAfter = null
    }

    fun closeHistory() {
        showingActionHistory = false
        previousSendActions = null
        clearPage()
    }

    fun addHistoryTool(addTool: (Button, () -> Unit) -> Unit) {
        actionHistoryButton = Button(activity).apply { text = activity.getString(R.string.phone_action_history) }
        addTool(actionHistoryButton) { activity.withNetwork {
            previousSendActions = null
            sessionSelection.clearSelection()
            readActionHistory()
        } }
    }

    fun addHistoryPaging(add: (View) -> Unit) {
        moreActionHistoryButton = Button(activity).apply {
            text = activity.getString(R.string.phone_more_actions)
            setOnClickListener { activity.withNetwork { readActionHistory(nextAfter) } }
        }
        add(moreActionHistoryButton)
    }

    fun renderHistoryTool(unlocked: Boolean) {
        actionHistoryButton.visibility = if (unlocked && !offline.showingOffline) View.VISIBLE else View.GONE
        actionHistoryButton.isEnabled = !activity.busy
    }

    fun renderHistoryPaging(unlocked: Boolean) {
        moreActionHistoryButton.visibility = if (unlocked && !offline.showingOffline && showingActionHistory && !nextAfter.isNullOrEmpty()) View.VISIBLE else View.GONE
        moreActionHistoryButton.isEnabled = !activity.busy
    }

    /** Open the exact pending identities, not a paginated search across the workspace. */
    fun openPreviousSend(actions: List<PendingPhoneAction>) {
        if (activity.busy || !activity.foreground || !activity.deviceUsable() || activity.isDestroyed || activity.isFinishing ||
            authority.period?.isActive(SystemClock.elapsedRealtime()) != true) return
        previousSendActions = actions.sortedWith(compareBy(PendingPhoneAction::expectedRevision, PendingPhoneAction::action, PendingPhoneAction::operationId))
        sessionSelection.clearSelection()
        offline.showingOffline = false
        offline.clearOfflinePage()
        activity.conversation.removeAllViews()
        clearPage()
        readActionHistory()
    }

    fun readActionHistory(after: String? = null) {
        voice.stopVoicePlayback()
        voice.showingVoice = false
        val current = authority.period ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            activity.lockWorkspace(preserveAct = false)
            activity.render(R.string.phone_unavailable)
            return
        }
        attention.clearRunTarget()
        runReview.clearRunSession()
        runReview.clearRuns()
        runReview.clearPrepared()
        composer.closeDraftList()
        showingActionHistory = true
        sessionScreen.cancelRefresh()
        val focused = previousSendActions
        authority.task({ maySend ->
            val permitted = {
                activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
            if (focused != null) readPreviousSend(current, focused, after, permitted)
            else when (val result = activity.client.readActionHistoryPage(current, SystemClock.elapsedRealtime(), after = after, maySend = permitted)) {
                is PhoneControlResult.Value -> PhoneControlResult.Value(ActionHistoryRows(result.value.records, emptyList(), result.value.nextAfter))
                is PhoneControlResult.Failure -> result
            }
        }, { outcome ->
            if (activity.foreground) {
                if (focused != null && outcome in setOf(PhoneControlOutcome.EXPIRED, PhoneControlOutcome.REVOKED,
                        PhoneControlOutcome.UNAUTHENTICATED)) closeHistory()
                activity.showFailure(outcome)
            }
        }) { page, token ->
            activity.busy = false
            if (!activity.foreground) return@task
            val bindingChanged = pairing.binding() != binding
            if (bindingChanged || authority.period !== current || !current.isActive(SystemClock.elapsedRealtime())) {
                if (bindingChanged) activity.lockWorkspace(preserveAct = false)
                else activity.renewReadWorkspace()
                return@task
            }
            nextAfter = page.nextAfter
            authority.scheduleExpiry()
            activity.render()
            activity.conversation.removeAllViews()
            activity.conversation.visibility = View.VISIBLE
            if (focused != null) {
                val title = addLine(activity.getString(R.string.phone_previous_send), heading = true)
                title.doOnNextLayout {
                    if (activity.active(token) && activity.foreground && showingActionHistory)
                        it.requestRectangleOnScreen(Rect(0, 0, it.width, it.height), true)
                }
                addLine(activity.getString(R.string.phone_previous_send_read_only))
                if (focused.isEmpty()) addLine(activity.getString(R.string.phone_previous_send_no_identity))
            } else if (page.records.isEmpty()) {
                addLine(activity.getString(R.string.phone_no_actions))
            }
            for (record in page.records) {
                val state = if (focused != null) previousSendState(record) else when (record.state) {
                    PhoneActionState.UNKNOWN -> when {
                        record.dispatchedEvidence.isNotEmpty() -> R.string.phone_action_dispatched_unknown
                        record.acceptedEvidence.isNotEmpty() -> R.string.phone_action_accepted_unknown
                        else -> R.string.phone_action_unknown
                    }
                    PhoneActionState.ACCEPTED -> R.string.phone_action_accepted
                    PhoneActionState.QUEUED -> R.string.phone_action_queued
                    PhoneActionState.DISPATCHED -> R.string.phone_action_dispatched
                    PhoneActionState.COMPLETED -> if (record.action == 10) R.string.phone_replacement_cancel_acknowledged else R.string.phone_action_completed
                    PhoneActionState.REMOVED -> R.string.phone_queue_entry_removed
                    PhoneActionState.REJECTED -> R.string.phone_action_rejected
                    PhoneActionState.FENCED_NO_EFFECT -> R.string.phone_action_fenced
                    PhoneActionState.DETAILS_REMOVED -> R.string.phone_action_removed
                }
                val link = record.replacement
                val row = when {
                    link?.entryId != null && link.originalOperationId != null -> activity.getString(
                        R.string.phone_action_replacement_dispatch_row, record.action, activity.getString(state), record.operationId,
                        link.targetTurnId, link.entryId, link.originalOperationId,
                    )
                    link != null -> activity.getString(R.string.phone_action_replacement_start_row,
                        record.action, activity.getString(state), record.operationId, link.targetTurnId)
                    else -> activity.getString(R.string.phone_action_row, record.action, activity.getString(state), record.operationId)
                }
                addLine(if (focused == null) row else previousSendRow(record.action, record.controllerId, record.subjectId, row))
            }
            if (focused != null) {
                for ((action, outcome) in page.unavailable) {
                    val state = if (outcome == PhoneControlOutcome.OUT_OF_SCOPE) R.string.phone_previous_send_history_denied
                        else R.string.phone_previous_send_history_unavailable
                    addLine(previousSendRow(action.action, action.controllerId, action.subjectId, activity.getString(R.string.phone_action_row,
                        action.action, activity.getString(state), action.operationId)))
                }
                val unknown = focused.isEmpty() || page.unavailable.isNotEmpty() || page.records.any {
                    it.state in setOf(PhoneActionState.UNKNOWN, PhoneActionState.DETAILS_REMOVED)
                } || focused.none { it.action in setOf(3, 11) }
                if (unknown) addLine(activity.getString(R.string.phone_previous_send_manual))
                if (unknown || page.records.any { it.state == PhoneActionState.REJECTED })
                    addLine(activity.getString(R.string.phone_previous_send_retry_guard))
                else addLine(activity.getString(R.string.phone_previous_send_refresh))
                addLine(activity.getString(R.string.phone_previous_send_other_session))
            }
        }
    }

    private fun addLine(value: String, heading: Boolean = false): TextView =
        TextView(activity).apply {
            text = value
            textSize = if (heading) 20f else 16f
            isAccessibilityHeading = heading
            setTextIsSelectable(!heading)
            activity.conversation.addView(this)
        }

    private fun previousSendRow(action: Int, controllerId: String, subjectId: String, row: String): String =
        activity.getString(R.string.phone_previous_send_row, activity.getString(when (action) {
            10 -> R.string.phone_previous_send_stop
            11 -> R.string.phone_previous_send_dispatch
            else -> R.string.phone_send
        }), row, activity.getString(R.string.phone_session_identity, controllerId, subjectId))

    private fun previousSendState(record: PhoneActionRecord): Int = when (record.state) {
        PhoneActionState.UNKNOWN -> when {
            record.action != 10 && record.dispatchedEvidence.isNotEmpty() -> R.string.phone_submission_sent_unknown
            record.action == 10 && record.acceptedEvidence.isNotEmpty() -> R.string.phone_submission_stop_unknown
            record.acceptedEvidence.isNotEmpty() -> R.string.phone_submission_accepted_unknown
            else -> if (record.action == 10) R.string.phone_action_unknown else R.string.phone_submission_unknown
        }
        PhoneActionState.ACCEPTED -> if (record.action == 10) R.string.phone_stop_requested else R.string.phone_submission_accepted
        PhoneActionState.QUEUED -> R.string.phone_submission_queued
        PhoneActionState.DISPATCHED -> R.string.phone_submission_sent
        PhoneActionState.COMPLETED -> if (record.action == 10) R.string.phone_replacement_cancel_acknowledged else R.string.phone_submission_completed
        PhoneActionState.REMOVED -> R.string.phone_submission_removed
        PhoneActionState.REJECTED -> R.string.phone_submission_rejected
        PhoneActionState.FENCED_NO_EFFECT -> R.string.phone_submission_fenced
        PhoneActionState.DETAILS_REMOVED -> R.string.phone_submission_history_missing
    }

    /** Use the existing identity-validating read API, with a bounded batch per page. */
    private fun readPreviousSend(period: PhoneControlPeriod, actions: List<PendingPhoneAction>, after: String?,
        permitted: () -> Boolean): PhoneControlResult<ActionHistoryRows> {
        val start = if (after == null) 0 else actions.indexOfFirst { it.operationId == after } + 1
        val batch = actions.drop(start).take(PREVIOUS_SEND_PAGE_SIZE)
        val records = mutableListOf<PhoneActionRecord>()
        val unavailable = mutableListOf<Pair<PendingPhoneAction, PhoneControlOutcome>>()
        for (action in batch) {
            if (!permitted()) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            if (action.receiverIdentity != period.grant.receiverIdentity) {
                unavailable.add(action to PhoneControlOutcome.OUT_OF_SCOPE)
                continue
            }
            when (val result = activity.client.readActionHistory(period, action, SystemClock.elapsedRealtime(), permitted)) {
                is PhoneControlResult.Value -> records.add(result.value)
                is PhoneControlResult.Failure -> {
                    if (result.outcome in setOf(PhoneControlOutcome.EXPIRED, PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED))
                        return result
                    unavailable.add(action to result.outcome)
                }
            }
        }
        val next = batch.lastOrNull()?.operationId?.takeIf { start + batch.size < actions.size }
        // Inspection never marks a fence reviewed or edits pending evidence.
        return PhoneControlResult.Value(ActionHistoryRows(records, unavailable, next))
    }
}

package dev.louiselm.capture

import android.graphics.Rect
import android.os.SystemClock
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.view.doOnNextLayout

private const val PREVIOUS_SEND_PAGE_SIZE = 8

private data class ActionHistoryRows(
    val records: List<PhoneActionRecord>,
    val unavailable: List<Pair<PendingPhoneAction, PhoneControlOutcome>>,
    val nextAfter: String?,
)

private data class PreviousSend(
    val actions: List<PendingPhoneAction>,
    val copies: List<PhoneDraft>,
    val hasUntrackedText: Boolean,
    val sessionStatus: Int?,
    // A focused read can be newer than passive reconciliation. Keep only the
    // displayed result for this single selection, never an acting decision.
    var lastResult: Int? = null,
)

/** Owns paginated receiver action-history presentation for one Activity. */
internal class PhoneActionHistoryScreen(private val activity: PhoneControlActivity) {
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val sessionScreen get() = activity.sessionScreen
    private val sessionSelection get() = activity.sessionSelection
    private val voice get() = activity.voice

    private lateinit var actionHistoryButton: Button
    private lateinit var moreActionHistoryButton: Button
    private lateinit var previousSendPanel: LinearLayout
    private var previousSendDetails: LinearLayout? = null
    private var nextAfter: String? = null
    // Non-null means exact previous-send inspection, even if its local identity
    // could not be recovered. Never fall back to unrelated history in that case.
    private var previousSend: PreviousSend? = null
    var showingActionHistory = false

    fun clearPage() {
        nextAfter = null
    }

    fun closeHistory() {
        showingActionHistory = false
        previousSend = null
        previousSendDetails = null
        previousSendPanel.removeAllViews()
        clearPage()
    }

    fun addHistoryTool(addTool: (Button, () -> Unit) -> Unit) {
        actionHistoryButton = Button(activity).apply { text = activity.getString(R.string.phone_action_history) }
        addTool(actionHistoryButton) { activity.withNetwork {
            closeHistory()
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

    fun addPreviousSendView(parent: LinearLayout) {
        previousSendPanel = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            visibility = View.GONE
        }
        parent.addView(previousSendPanel)
    }

    /** The workspace and its recovery controls are inaccessible while inspecting one Send. */
    fun renderPreviousSend(unlocked: Boolean): Boolean {
        val show = unlocked && activity.foreground && showingActionHistory && previousSend != null
        previousSendPanel.visibility = if (show) View.VISIBLE else View.GONE
        return show
    }

    /** Open the exact pending identities, not a paginated search across the workspace. */
    fun openPreviousSend(actions: List<PendingPhoneAction>, copies: List<PhoneDraft>, hasUntrackedText: Boolean) {
        if (activity.busy || !activity.foreground || !activity.deviceUsable() || activity.isDestroyed || activity.isFinishing ||
            authority.period?.isActive(SystemClock.elapsedRealtime()) != true) return
        previousSend = PreviousSend(
            actions.sortedWith(compareBy(PendingPhoneAction::expectedRevision, PendingPhoneAction::action, PendingPhoneAction::operationId)),
            copies, hasUntrackedText,
            if (hasUntrackedText) null else actions.singleOrNull()?.let(composer::previousSendSessionStatus),
        )
        previousSendDetails = null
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
        composer.closeDraftList()
        showingActionHistory = true
        sessionScreen.cancelRefresh()
        // History owns its operation identities. Unlock must not reopen a hidden Session.
        sessionScreen.clearBrowseForReview()
        val focusedActions = previousSend?.actions
        val expanded = previousSendDetails?.visibility == View.VISIBLE
        if (focusedActions != null) {
            previousSendPanel.removeAllViews()
            addLine(previousSendPanel, activity.getString(R.string.phone_previous_send), heading = true)
            addLine(previousSendPanel, activity.getString(R.string.phone_send_pending))
        }
        authority.task({ maySend ->
            val permitted = {
                activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
            if (focusedActions != null) readPreviousSend(current, focusedActions, after, permitted)
            else when (val result = activity.client.readActionHistoryPage(current, SystemClock.elapsedRealtime(), after = after, maySend = permitted)) {
                is PhoneControlResult.Value -> PhoneControlResult.Value(ActionHistoryRows(result.value.records, emptyList(), result.value.nextAfter))
                is PhoneControlResult.Failure -> result
            }
        }, { outcome ->
            if (activity.foreground) {
                if (focusedActions != null) closeHistory()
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
            if (focusedActions != null) {
                val focused = previousSend?.takeIf { it.actions === focusedActions } ?: return@task
                showPreviousSend(focused, page, expanded, token)
            } else {
                if (page.records.isEmpty()) addLine(activity.conversation, activity.getString(R.string.phone_no_actions))
                for (record in page.records) addRecord(record)
            }
        }
    }

    private fun showPreviousSend(focused: PreviousSend, page: ActionHistoryRows, expanded: Boolean, token: Long) {
        val panel = previousSendPanel
        panel.removeAllViews()
        val heading = if (page.unavailable.isNotEmpty()) R.string.phone_message_to_check else R.string.phone_previous_send
        val title = addLine(panel, activity.getString(heading), heading = true)
        val actions = focused.actions
        title.doOnNextLayout {
            if (activity.active(token) && activity.foreground && previousSend?.actions === actions)
                it.requestRectangleOnScreen(Rect(0, 0, it.width, it.height), true)
        }
        if (focused.copies.isEmpty()) addLine(panel, activity.getString(R.string.phone_previous_send_no_text))
        for (copy in focused.copies) addLine(panel, copy.text)
        // Summarize the instruction's send, not its preceding Stop. A partial
        // history page cannot establish an outcome for the whole selection.
        val send = page.records.singleOrNull { it.action != 10 } ?: page.records.singleOrNull()
        val incomplete = focused.hasUntrackedText || page.records.size != focused.actions.size
        val status = when {
            focused.actions.isEmpty() -> R.string.phone_previous_send_no_identity
            actions.size == 1 && page.unavailable.isNotEmpty() && focused.lastResult == null && !focused.hasUntrackedText &&
                activity.reconciliation.evidence[actions.single().operationId] == null -> R.string.phone_previous_send_no_record
            page.unavailable.isNotEmpty() -> R.string.phone_previous_send_history_unavailable
            incomplete || send == null -> R.string.phone_send_unknown
            send.action == 10 && send.state == PhoneActionState.COMPLETED -> R.string.phone_previous_send_stop_confirmed
            else -> previousSendState(send)
        }
        val needsComputer = incomplete || send == null || send.action == 10 || page.records.any {
            it.state in setOf(PhoneActionState.UNKNOWN, PhoneActionState.DETAILS_REMOVED, PhoneActionState.REJECTED)
        }
        addLine(panel, activity.getString(status))
        if (page.unavailable.isNotEmpty()) {
            focused.lastResult?.let {
                addLine(panel, activity.getString(R.string.phone_previous_send_last_result, activity.getString(it)))
            }
            focused.sessionStatus?.let { addLine(panel, activity.getString(it)) }
            addLine(panel, activity.getString(if (focused.sessionStatus == null) R.string.phone_previous_send_check_original
                else R.string.phone_previous_send_check))
        } else {
            if (!incomplete && actions.size == 1) focused.lastResult = status
            addLine(panel, activity.getString(when {
                status == R.string.phone_submission_sent_unknown -> R.string.phone_send_check_changes
                needsComputer -> R.string.phone_previous_send_manual
                else -> R.string.phone_previous_send_refresh
            }))
        }

        val details = activity.addDetails(panel, expanded)
        previousSendDetails = details
        for (record in page.records) {
            addLine(details, previousSendRow(record.action, record.controllerId, record.subjectId, historyRow(record, previousSendState(record))))
        }
        for ((action, outcome) in page.unavailable) {
            val state = if (outcome == PhoneControlOutcome.OUT_OF_SCOPE) R.string.phone_previous_send_history_denied
                else R.string.phone_previous_send_history_unavailable
            val row = activity.getString(R.string.phone_action_row, action.action, activity.getString(state), action.operationId)
            addLine(details, previousSendRow(action.action, action.controllerId, action.subjectId, row))
        }
        for (copy in focused.copies) {
            if (copy.context.isNotEmpty()) {
                addLine(details, activity.getString(R.string.phone_send_review_instruction))
                addLine(details, requireNotNull(copy.submitted).text)
            }
        }
        addLine(details, activity.getString(R.string.phone_previous_send_read_only))
        if (needsComputer) addLine(details, activity.getString(R.string.phone_previous_send_retry_guard))
        addLine(details, activity.getString(R.string.phone_previous_send_other_session))
        nextAfter?.let { after -> addButton(details, R.string.phone_more_actions) { readActionHistory(after) } }
        addButton(details, R.string.phone_previous_send_refresh_history) { readActionHistory() }
        addButton(panel, R.string.phone_sessions) { sessionScreen.showSessions() }
    }

    private fun addButton(parent: LinearLayout, label: Int, click: () -> Unit) {
        parent.addView(Button(activity).apply {
            setText(label)
            isAllCaps = false
            minHeight = (48 * resources.displayMetrics.density).toInt()
            setOnClickListener { if (!activity.busy) activity.withNetwork(click) }
        })
    }

    private fun addLine(parent: LinearLayout, value: String, heading: Boolean = false): TextView =
        TextView(activity).apply {
            text = value
            textSize = if (heading) 20f else 16f
            isAccessibilityHeading = heading
            isSaveEnabled = false
            setTextIsSelectable(!heading)
            parent.addView(this)
        }

    private fun addRecord(record: PhoneActionRecord) {
        val title = when (record.action) {
            3 -> R.string.phone_send
            4 -> R.string.phone_answer
            5 -> R.string.phone_history_cancel
            6 -> R.string.phone_history_move
            7 -> R.string.phone_history_replace
            8 -> R.string.phone_queue_continue
            9 -> R.string.phone_stop
            10 -> R.string.phone_previous_send_stop
            11 -> R.string.phone_previous_send_dispatch
            13 -> R.string.phone_setting_change
            14 -> R.string.session_close
            51 -> R.string.phone_selection_create
            else -> R.string.phone_action_history
        }
        val card = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            settingsRow()
        }
        activity.conversation.addView(card, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT,
        ).apply { bottomMargin = card.dp(10) })
        val date = java.text.DateFormat.getDateTimeInstance(java.text.DateFormat.MEDIUM, java.text.DateFormat.SHORT)
        val time = date.format(java.util.Date(record.updatedAtMs))
        addLine(card, activity.getString(R.string.phone_history_title, activity.getString(title), time), heading = true)
            .label(18, true)
        val state = historyState(record)
        addLine(card, activity.getString(state)).apply {
            label(16, ink = MUTED)
            pad(0, 8)
        }
        addLine(activity.addDetails(card), historyRow(record, state))
    }

    private fun historyState(record: PhoneActionRecord): Int = when (record.state) {
        PhoneActionState.INTERRUPTED -> R.string.phone_send_interrupted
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

    private fun historyRow(record: PhoneActionRecord, state: Int): String {
        val link = record.replacement
        return when {
            link?.entryId != null && link.originalOperationId != null -> activity.getString(
                R.string.phone_action_replacement_dispatch_row, record.action, activity.getString(state), record.operationId,
                link.targetTurnId, link.entryId, link.originalOperationId,
            )
            link != null -> activity.getString(R.string.phone_action_replacement_start_row,
                record.action, activity.getString(state), record.operationId, link.targetTurnId)
            else -> activity.getString(R.string.phone_action_row, record.action, activity.getString(state), record.operationId)
        }
    }

    private fun previousSendRow(action: Int, controllerId: String, subjectId: String, row: String): String =
        activity.getString(R.string.phone_previous_send_row, activity.getString(when (action) {
            10 -> R.string.phone_previous_send_stop
            11 -> R.string.phone_previous_send_dispatch
            else -> R.string.phone_send
        }), row, activity.getString(R.string.phone_session_identity, controllerId, subjectId))

    private fun previousSendState(record: PhoneActionRecord): Int = when (record.state) {
        PhoneActionState.INTERRUPTED -> R.string.phone_send_interrupted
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

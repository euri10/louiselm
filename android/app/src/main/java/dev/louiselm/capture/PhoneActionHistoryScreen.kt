package dev.louiselm.capture

import android.os.SystemClock
import android.view.View
import android.widget.Button
import android.widget.TextView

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
    private var actionHistoryPage: PhoneControlReply.ActionHistoryPage? = null
    var showingActionHistory = false

    fun clearPage() {
        actionHistoryPage = null
    }

    fun closeHistory() {
        showingActionHistory = false
        clearPage()
    }

    fun addHistoryTool(addTool: (Button, () -> Unit) -> Unit) {
        actionHistoryButton = Button(activity).apply { text = activity.getString(R.string.phone_action_history) }
        addTool(actionHistoryButton) { activity.withNetwork { sessionSelection.clearSelection(); readActionHistory() } }
    }

    fun addHistoryPaging(add: (View) -> Unit) {
        moreActionHistoryButton = Button(activity).apply {
            text = activity.getString(R.string.phone_more_actions)
            setOnClickListener { activity.withNetwork { readActionHistory(actionHistoryPage?.nextAfter) } }
        }
        add(moreActionHistoryButton)
    }

    fun renderHistoryTool(unlocked: Boolean) {
        actionHistoryButton.visibility = if (unlocked && !offline.showingOffline) View.VISIBLE else View.GONE
        actionHistoryButton.isEnabled = !activity.busy
    }

    fun renderHistoryPaging(unlocked: Boolean) {
        moreActionHistoryButton.visibility = if (unlocked && !offline.showingOffline && showingActionHistory && !actionHistoryPage?.nextAfter.isNullOrEmpty()) View.VISIBLE else View.GONE
        moreActionHistoryButton.isEnabled = !activity.busy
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
        authority.task({ maySend ->
            activity.client.readActionHistoryPage(current, SystemClock.elapsedRealtime(), after = after) {
                activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (activity.foreground) activity.showFailure(outcome) }) { page, _ ->
            activity.busy = false
            if (!activity.foreground) return@task
            val bindingChanged = pairing.binding() != binding
            if (bindingChanged || authority.period !== current || !current.isActive(SystemClock.elapsedRealtime())) {
                if (bindingChanged) activity.lockWorkspace(preserveAct = false)
                else activity.renewReadWorkspace()
                return@task
            }
            actionHistoryPage = page
            authority.scheduleExpiry()
            activity.render()
            activity.conversation.removeAllViews()
            activity.conversation.visibility = View.VISIBLE
            if (page.records.isEmpty()) {
                activity.conversation.addView(TextView(activity).apply { text = activity.getString(R.string.phone_no_actions) })
            }
            for (record in page.records) {
                val state = when (record.state) {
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
                activity.conversation.addView(TextView(activity).apply {
                    val link = record.replacement
                    text = when {
                        link?.entryId != null && link.originalOperationId != null -> activity.getString(
                            R.string.phone_action_replacement_dispatch_row, record.action, activity.getString(state), record.operationId,
                            link.targetTurnId, link.entryId, link.originalOperationId,
                        )
                        link != null -> activity.getString(R.string.phone_action_replacement_start_row,
                            record.action, activity.getString(state), record.operationId, link.targetTurnId)
                        else -> activity.getString(R.string.phone_action_row, record.action, activity.getString(state), record.operationId)
                    }
                    textSize = 16f
                })
            }
        }
    }
}

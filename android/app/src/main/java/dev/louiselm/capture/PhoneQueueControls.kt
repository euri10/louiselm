package dev.louiselm.capture

import android.app.AlertDialog
import android.graphics.Typeface
import android.os.SystemClock
import android.text.TextUtils
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.content.ContextCompat

/** Owns queue presentation and explicit revision-bound queue operations. */
internal class PhoneQueueControls(private val activity: PhoneControlActivity) {
    private val actionHistory get() = activity.actionHistory
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val reconciliation get() = activity.reconciliation
    private val sessionScreen get() = activity.sessionScreen
    private val sessionSelection get() = activity.sessionSelection
    private val voice get() = activity.voice

    private lateinit var queueEditButton: Button
    private lateinit var stopResult: LinearLayout
    private var lastTurn: String? = null
    private var expandedList = false
    private val expandedEntries = mutableSetOf<String>()

    fun dismissEditDialog() = activity.textDrafts.dismissDialog()

    fun clearEdit() = dismissEditDialog()

    fun addQueueRecovery(add: (View) -> Unit) {
        stopResult = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            pad(16, 0)
            visibility = View.GONE
        }
        activity.sessionNotices.addView(stopResult)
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

    fun clearSessionState() {
        expandedList = false
        expandedEntries.clear()
        lastTurn = null
    }

    fun clearStopResult() {
        clearSessionState()
        stopResult.removeAllViews()
        stopResult.visibility = View.GONE
    }

    /** A retained Stop can outlive the work it stopped. */
    fun stopped(page: PhoneControlReply.SessionPage): Boolean {
        if (page.stopTurnId != null) lastTurn = page.stopTurnId
        val queue = page.queue ?: return false
        return queue.stop?.status == "acknowledged" && page.status == "ready" &&
            page.stopTurnId == null && queue.replacement == null && queue.active == null &&
            (queue.stop.targetTurnId == lastTurn || lastTurn == null && queue.paused && queue.entries.isNotEmpty())
    }

    fun addQueue(page: PhoneControlReply.SessionPage, agent: String, stopped: Boolean) {
        stopResult.removeAllViews()
        stopResult.visibility = View.GONE
        val queue = page.queue ?: return
        if (queue.entries.size <= 3) expandedList = false
        expandedEntries.retainAll(queue.entries.map { it.id }.toSet())
        val menuTarget = sessionScreen.target?.takeIf { page.operateSessions && !queue.uncertain }
        val section = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            tag = R.string.phone_queue_heading
            pad(if (resources.configuration.fontScale > 1.3f) 16 else 56, 0, 0, 0)
        }
        activity.conversation.addView(section)
        fun line(parent: LinearLayout, value: String, size: Int = 14, colour: Int = MUTED) =
            TextView(activity).apply {
                text = value
                label(size, ink = colour)
                parent.addView(this)
            }
        fun heading(value: String) = line(section, value).apply {
            setTypeface(typeface, Typeface.BOLD)
            isAccessibilityHeading = true
            pad(0, 6, 0, 8)
            val clock = ContextCompat.getDrawable(context, R.drawable.ic_clock)
            clock?.setBounds(0, 0, dp(15), dp(15))
            clock?.setTint(currentTextColor)
            setCompoundDrawablesRelative(clock, null, null, null)
            compoundDrawablePadding = dp(4)
        }
        fun bubble(warning: Boolean = false, waiting: Boolean = false) = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            background = when {
                warning -> queueWarning()
                waiting -> shape(0xFFFFFF, 20).apply {
                    setStroke(dp(1), 0xff8b93a3.toInt(), dp(4).toFloat(), dp(3).toFloat())
                }
                else -> shape(0xFFFFFF, 20).apply { setStroke(dp(2), 0xff1b56b3.toInt()) }
            }
            pad(16, 10, if (waiting && menuTarget != null) 4 else 14, 10)
            section.addView(this, LinearLayout.LayoutParams(-1, -2).apply { bottomMargin = dp(10) })
        }
        fun message(parent: LinearLayout, entry: PhoneQueueEntry, preview: Boolean = false) {
            line(parent, entry.text, 16, INK).apply {
                if (preview && entry.id !in expandedEntries) {
                    maxLines = 2
                    ellipsize = TextUtils.TruncateAt.END
                    setOnClickListener {
                        expandedEntries.add(entry.id)
                        maxLines = Int.MAX_VALUE
                        ellipsize = null
                        setTextIsSelectable(true)
                    }
                } else setTextIsSelectable(true)
            }
            if (entry.truncated) line(parent, activity.getString(R.string.phone_truncated))
        }
        line(section, activity.getString(R.string.phone_queue_pending)).apply {
            tag = R.string.phone_queue_pending
            visibility = View.GONE
            warnAboutQueue()
        }
        fun uncertain(entry: PhoneQueueEntry) {
            heading(activity.getString(R.string.phone_queue_check))
            val row = bubble(warning = true)
            message(row, entry)
            line(row, activity.getString(R.string.phone_queue_check_text, agent), colour = 0x7A4800).pad(0, 4, 0, 0)
        }
        if (queue.uncertain && queue.active?.status != "uncertain" && queue.replacement?.status != "uncertain") {
            line(section, activity.getString(R.string.phone_queue_uncertain)).warnAboutQueue()
        }
        val count = queue.entries.size
        if (stopped && count == 0) {
            stopResult.visibility = View.VISIBLE
            line(stopResult, activity.getString(R.string.phone_stopped), 16).apply {
                accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
                gravity = Gravity.CENTER
                pad(0, 6)
            }
        } else if (!stopped) queue.stop?.let { stop ->
            line(section, activity.getString(R.string.phone_stop_outcome, queueCancellation(stop.status)))
        }
        queue.active?.takeUnless { it.status == "dispatched" }?.let { active ->
            if (active.status == "uncertain") uncertain(active.entry)
            else {
                val row = bubble()
                line(row, activity.getString(R.string.phone_queue_active, queueState(active.status))).isAccessibilityHeading = true
                message(row, active.entry)
            }
        }
        queue.replacement?.takeUnless { it.status == "dispatched" }?.let { replacement ->
            when (replacement.status) {
                "uncertain" -> uncertain(replacement.entry)
                "cancelling" -> {
                    heading(activity.getString(R.string.phone_queue_stopping, agent))
                    val row = bubble()
                    message(row, replacement.entry)
                    line(row, activity.getString(R.string.phone_queue_after_stop, agent)).pad(0, 4, 0, 0)
                }
                else -> {
                    val row = bubble(warning = replacement.status == "unsent")
                    line(row, activity.getString(R.string.phone_queue_replacement, queueState(replacement.status))).isAccessibilityHeading = true
                    message(row, replacement.entry)
                    line(row, activity.getString(R.string.phone_queue_cancellation, queueCancellation(replacement.cancellation)))
                }
            }
        }
        if (queue.paused) heading(activity.getString(R.string.phone_queue_paused, count))
        else if (count > 0) heading(activity.getString(R.string.phone_queue_heading, agent, count))
        val target = sessionScreen.target
        val extra = mutableListOf<View>()
        for ((index, entry) in queue.entries.withIndex()) {
            val row = bubble(waiting = true)
            row.orientation = LinearLayout.HORIZONTAL
            val body = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL }
            row.addView(body, LinearLayout.LayoutParams(0, -2, 1f))
            message(body, entry, preview = count > 3)
            val position = when {
                queue.uncertain -> R.string.phone_queue_blocked
                index == 0 && queue.paused -> R.string.phone_queue_when_continued
                index == 0 -> R.string.phone_queue_next
                index == 1 -> R.string.phone_queue_after
                index == 2 -> R.string.phone_queue_third
                else -> null
            }
            val caption = position?.let(activity::getString) ?: activity.getString(R.string.phone_queue_position, index + 1)
            line(body, caption).pad(0, 4, 0, 0)
            if (menuTarget != null) row.addView(Button(activity).apply {
                tool(R.string.phone_queue_manage, R.drawable.ic_more)
                contentDescription = activity.getString(R.string.phone_queue_manage_description, index + 1)
                tag = R.string.phone_queue_manage
                setOnClickListener { manageQueueEntry(entry, index, count, menuTarget, queue.revision) }
            }, section.dp(48), section.dp(48))
            if (index >= 3 && !expandedList) {
                row.visibility = View.GONE
                extra.add(row)
            }
        }
        if (extra.isNotEmpty()) section.addView(Button(activity).apply {
            text = resources.getQuantityString(R.plurals.phone_queue_more, extra.size, extra.size)
            isAllCaps = false
            background = null
            gravity = Gravity.START or Gravity.CENTER_VERTICAL
            label(15, true, 0x1B56B3)
            pad(0, 0)
            minHeight = dp(48)
            setOnClickListener {
                expandedList = true
                extra.forEach { it.visibility = View.VISIBLE }
                visibility = View.GONE
            }
        })
        if (queue.paused && page.operateSessions && target != null) section.addView(Button(activity).apply {
            setText(R.string.phone_queue_continue)
            isAllCaps = false
            pill(outline = true)
            if (queue.replacement?.status == "cancelling") isEnabled = false
            else tag = R.string.phone_queue_manage
            setOnClickListener { mutateQueue(8, target, queue.revision) }
        })
    }

    private fun queueState(status: String): String = activity.getString(when (status) {
        "admitting" -> R.string.phone_queue_state_admitting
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
        return relatedQueueActions(receiver, selected)
    }

    private fun relatedQueueActions(receiver: String, selected: PhoneControlTarget): List<PendingPhoneAction> =
        reconciliation.pendingActions.filter { it.action in 5..8 && it.receiverIdentity == receiver &&
            it.controllerId == selected.controllerId && it.subjectId == selected.subjectId }

    /** The same queue guard is visible in detached saved-work recovery; it grants no authority. */
    fun queueBlockReasonFor(source: PhoneOfflineSource): Int? {
        val revision = sessionScreen.sessionPage?.queue?.revision.takeIf {
            source.target == sessionScreen.target && source.receiver == authority.period?.grant?.receiverIdentity
        }
        return queueBlockReason(source.receiver, source.target, revision)
    }

    private fun queueBlockReason(receiver: String, target: PhoneControlTarget, revision: Long?): Int? {
        val related = relatedQueueActions(receiver, target)
        if (activity.textDrafts.hasUntrackedSubmission(receiver, target, PhoneDraftInput.QUEUE.action, related)) return R.string.phone_queue_pending
        var review = false
        for (action in related) {
            when (reconciliation.evidence[action.operationId]?.state) {
                PhoneActionState.COMPLETED -> if (action.expectedRevision == revision) review = true
                PhoneActionState.DETAILS_REMOVED -> if (action.expectedRevision == revision && action.operationId !in reconciliation.reviewed) review = true
                PhoneActionState.FENCED_NO_EFFECT -> if (action.operationId !in reconciliation.reviewed) review = true
                else -> return R.string.phone_queue_pending
            }
        }
        return R.string.phone_queue_review.takeIf { review }
    }

    private fun queueBlockReason(): Int? {
        val target = sessionScreen.target ?: return null
        val receiver = authority.period?.grant?.receiverIdentity ?: return null
        return queueBlockReason(receiver, target, sessionScreen.sessionPage?.queue?.revision)
    }

    private fun queueAvailable(): Boolean = activity.foreground && !activity.busy && !offline.showingOffline && !composer.showingDrafts &&
        !sessionSelection.showingSelection && !actionHistory.showingActionHistory && !voice.showingVoice &&
        sessionScreen.target != null && sessionScreen.sessionPage?.queue?.uncertain == false &&
        authority.period?.isActive(SystemClock.elapsedRealtime()) == true && authority.canRequestSessionActions &&
        reconciliation.reconciliationLoaded && reconciliation.answerStorageAvailable && queueBlockReason() == null

    fun updateQueueControls() {
        if (!activity.hasConversation()) return
        val section = activity.conversation.findViewWithTag<LinearLayout>(R.string.phone_queue_heading) ?: return
        val reason = queueBlockReason()
        val waiting = !reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable || reason != null
        val available = queueAvailable()
        fun update(view: View) {
            if (view is Button && view.tag == R.string.phone_queue_manage) view.isEnabled = available
            if (view is TextView && view.tag == R.string.phone_queue_pending) {
                view.visibility = if (waiting) View.VISIBLE else View.GONE
                view.setText(reason ?: R.string.phone_queue_pending)
            }
            if (view is ViewGroup) for (index in 0 until view.childCount) update(view.getChildAt(index))
        }
        update(section)
        update(stopResult)
    }

    private fun mutateQueue(action: Int, requested: PhoneControlTarget, revision: Long,
        entry: PhoneQueueEntry? = null, position: Int = 0, snapshot: PhoneTextSnapshot? = null) {
        if (action == 7 && snapshot == null) {
            activity.render(R.string.phone_draft_save_failed)
            return
        }
        fun reviewedQueue() = queueAvailable() && sessionScreen.target == requested &&
            sessionScreen.sessionPage?.queue?.revision == revision &&
            (action != 7 || entry != null && snapshot != null &&
                snapshot.draft.source.target == requested &&
                snapshot.draft.editor == PhoneDraftEditor(PhoneDraftInput.QUEUE, entry.id) &&
                sessionScreen.sessionPage?.queue?.entries?.any { it.id == entry.id } == true &&
                activity.textDrafts.isCurrent(snapshot))
        if (!reviewedQueue()) {
            activity.render(R.string.phone_queue_changed)
            return
        }
        val current = authority.period ?: return
        val binding = PairingStore(activity.applicationContext).binding() ?: return
        val local = composer.draftKey
        authority.actTask({ act, maySend ->
            val permitted = {
                activity.foreground && maySend() && PairingStore(activity.applicationContext).binding() == binding &&
                    current.isActive(SystemClock.elapsedRealtime()) && (snapshot == null || local?.isAvailable() == true)
            }
            if (snapshot != null && local != null) {
                activity.textDrafts.submitQueueReplacement(snapshot, revision, local, permitted) { submitted ->
                    activity.client.queueAction(act, requested, revision, action, entry?.id ?: "00".repeat(16), position,
                        snapshot.draft.text, activity.pendingActionsStore, SystemClock.elapsedRealtime(), listOf(submitted), permitted)
                }
            } else if (action == 7) PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            else activity.client.queueAction(act, requested, revision, action, entry?.id ?: "00".repeat(16), position,
                "", activity.pendingActionsStore, SystemClock.elapsedRealtime(), maySend = permitted)
        }, { outcome ->
            if (activity.foreground) {
                activity.showFailure(outcome)
                reconciliation.scheduleReconciliation(0)
            }
        }, reviewCurrent = {
            if (action != 7 || authority.period === current && reviewedQueue() &&
                snapshot?.draft?.source?.receiver == current.grant.receiverIdentity && composer.draftKey === local) true
            else {
                activity.render(if (authority.canRequestSessionActions) R.string.phone_queue_replace_review_changed
                    else R.string.phone_unsupported)
                false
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
        val title = activity.getString(R.string.phone_queue_manage_description, index + 1)
        val dialog = AlertDialog.Builder(activity).setTitle(title).setItems(actions) { _, which ->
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

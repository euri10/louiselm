package dev.louiselm.capture

import android.app.AlertDialog
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.SystemClock
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.roundToInt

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
    fun dismissEditDialog() = activity.textDrafts.dismissDialog()

    fun clearEdit() = dismissEditDialog()

    fun addQueueRecovery(add: (View) -> Unit) {
        stopResult = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            pad(16, 0)
            visibility = View.GONE
        }
        activity.sendDock.addView(stopResult)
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

    fun renderStopResult(live: Boolean) {
        if (sessionScreen.sessionPage == null) {
            lastTurn = null
            stopResult.removeAllViews()
        }
        stopResult.visibility = if (live && stopResult.childCount > 0) View.VISIBLE else View.GONE
    }

    fun addQueue(page: PhoneControlReply.SessionPage) {
        stopResult.removeAllViews()
        stopResult.visibility = View.GONE
        if (page.stopTurnId != null) lastTurn = page.stopTurnId
        val queue = page.queue ?: return
        val density = activity.resources.displayMetrics.density
        val spacing = (8 * density).roundToInt()
        val section = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            tag = R.string.phone_queue_heading
            setPadding(0, spacing * 2, 0, spacing * 2)
        }
        activity.conversation.addView(section)
        fun line(parent: LinearLayout, value: String, size: Float = 16f): TextView {
            val view = TextView(activity).apply {
                text = value
                label(size.toInt(), ink = MUTED)
                setTextIsSelectable(true)
            }
            parent.addView(view)
            return view
        }
        fun heading(parent: LinearLayout, value: String, size: Float = 18f) = line(parent, value, size).apply {
            setTypeface(typeface, Typeface.BOLD)
            isAccessibilityHeading = true
        }
        fun themeColor(attribute: Int): Int {
            val color = activity.obtainStyledAttributes(intArrayOf(attribute))
            return try {
                color.getColor(0, Color.GRAY)
            } finally {
                color.recycle()
            }
        }
        val normalBorder = themeColor(android.R.attr.colorControlNormal)
        val replacementBorder = themeColor(android.R.attr.colorAccent)
        fun block(replacement: Boolean = false): LinearLayout {
            val border = GradientDrawable().apply {
                cornerRadius = spacing * 2f
                setColor(Color.BLACK or PALE)
                setStroke(maxOf(1, ((if (replacement) 2 else 1) * density).roundToInt()),
                    if (replacement) replacementBorder else normalBorder)
            }
            val row = LinearLayout(activity).apply {
                orientation = LinearLayout.VERTICAL
                background = border
                setPadding(spacing, spacing, spacing, spacing)
            }
            section.addView(row, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = spacing })
            return row
        }
        fun instruction(row: LinearLayout, entry: PhoneQueueEntry) {
            line(row, entry.text)
            if (entry.truncated) line(row, activity.getString(R.string.phone_truncated))
        }
        heading(section, activity.getString(R.string.phone_queue_heading))
        line(section, activity.getString(R.string.phone_queue_pending)).apply { tag = R.string.phone_queue_pending; visibility = View.GONE }
        if (queue.uncertain) line(section, activity.getString(R.string.phone_queue_uncertain))
        // The owner retains an older Stop even after other work has begun.
        val waiting = queue.paused && queue.entries.isNotEmpty()
        val stopped = queue.stop?.status == "acknowledged" && page.status == "ready" &&
            page.stopTurnId == null && queue.replacement == null && queue.active == null &&
            (queue.stop.targetTurnId == lastTurn || lastTurn == null && waiting)
        if (stopped) {
            stopResult.visibility = View.VISIBLE
            val message = if (waiting) R.string.phone_stopped_waiting else R.string.phone_stopped
            heading(stopResult, activity.getString(message), 16f).apply {
                accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
                gravity = Gravity.CENTER
                pad(0, 6)
            }
        } else queue.stop?.let { stop ->
            line(section, activity.getString(R.string.phone_stop_outcome, queueCancellation(stop.status)))
        }
        queue.active?.let { active ->
            val row = block()
            heading(row, activity.getString(R.string.phone_queue_active, queueState(active.status)), 16f)
            instruction(row, active.entry)
        }
        val queueTarget = sessionScreen.target
        if (queue.paused) {
            heading(section, activity.getString(R.string.phone_queue_paused), 16f).setPadding(0, spacing, 0, 0)
            val parent = if (stopped && waiting) stopResult else section
            if (page.operateSessions && queueTarget != null) parent.addView(Button(activity).apply {
                isAllCaps = false
                text = activity.getString(R.string.phone_queue_continue)
                pill(outline = true)
                tag = R.string.phone_queue_manage
                setOnClickListener { mutateQueue(8, queueTarget, queue.revision) }
            })
        } else if (queue.entries.isNotEmpty()) {
            heading(section, activity.getString(R.string.phone_queue_waiting_heading), 16f).setPadding(0, spacing, 0, 0)
        }
        if (queue.entries.isEmpty()) line(section, activity.getString(R.string.phone_queue_empty))
        for ((index, entry) in queue.entries.withIndex()) {
            val row = block()
            instruction(row, entry)
            val footer = LinearLayout(activity).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
            }
            val label = if (queue.paused) R.string.phone_queue_waiting_paused else R.string.phone_queue_waiting
            line(footer, activity.getString(label, index + 1), 14f).layoutParams =
                LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            val manage = Button(activity).apply {
                isAllCaps = false
                setText(R.string.phone_queue_manage)
                contentDescription = activity.getString(R.string.phone_queue_manage_description, index + 1)
                minHeight = (48 * density).roundToInt()
                tag = R.string.phone_queue_manage
                setOnClickListener { if (queueTarget != null) manageQueueEntry(entry, index, queue.entries.size, queueTarget, queue.revision) }
            }
            if (page.operateSessions) footer.addView(manage, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT))
            row.addView(footer)
        }
        queue.replacement?.let { replacement ->
            val row = block(replacement = true)
            heading(row, activity.getString(R.string.phone_queue_replacement, queueState(replacement.status)), 16f)
            instruction(row, replacement.entry)
            line(row, activity.getString(R.string.phone_queue_cancellation, queueCancellation(replacement.cancellation)), 14f)
        }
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

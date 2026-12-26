package dev.louiselm.capture

import android.app.AlertDialog
import android.content.DialogInterface
import android.graphics.Color
import android.os.SystemClock
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.view.ViewCompat

/** Home owns the review. Only the encrypted action identity survives leaving the screen. */
internal class PhoneClose(private val activity: PhoneControlActivity) {
    private val authority get() = activity.authority
    private val reconciliation get() = activity.reconciliation
    private val screen get() = activity.sessionScreen
    private var notice: TextView? = null
    private var confirmation: AlertDialog? = null
    private var lastTarget: PhoneControlTarget? = null
    private var lastLabel: String? = null

    fun leave() {
        confirmation?.dismiss()
        confirmation = null
        notice = null
        lastTarget = null
        lastLabel = null
    }

    fun attach(panel: LinearLayout) {
        notice = TextView(activity).apply {
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
            label(17, bold = true)
            pad(8, 12)
            visibility = View.GONE
            panel.addView(this)
        }
        update()
    }

    private fun label(row: PhoneSessionRow): String {
        val summary = row.summary
        val id = summary.localId ?: summary.sessionId ?: summary.agent
        return if (summary.name.isBlank()) id else activity.getString(R.string.session_close_label, id, summary.name)
    }

    private fun pending() = reconciliation.pendingActions.filter {
        it.action == 14 && it.receiverIdentity == authority.period?.grant?.receiverIdentity
    }

    private fun failure(record: PhoneActionRecord): Int {
        fun digest(part: String) = phoneCloseEvidence("accepted", record.operationId, record.subjectId, ":$part")
        return when (record.acceptedEvidence) {
            digest("queue") -> R.string.session_close_queue
            digest("shutdown") -> R.string.session_close_shutdown
            else -> R.string.session_close_unknown
        }
    }

    /** Report only exact evidence. An absent row never settles the operation. */
    fun update(submitting: PhoneControlTarget? = null) {
        val view = notice ?: return
        val page = screen.browsePage ?: return
        if (!activity.foreground || !activity.deviceUsable() || page.state !in setOf(PhoneListState.CURRENT, PhoneListState.UNCHECKED)) {
            view.visibility = View.GONE
            return
        }
        val closing = mutableSetOf<PhoneControlTarget>()
        if (submitting != null) closing.add(submitting)
        val messages = pending().map { action ->
            val target = PhoneControlTarget(action.controllerId, action.subjectId)
            val row = page.rows.firstOrNull { it.target == target }
            val name = row?.let(::label) ?: lastLabel?.takeIf { target == lastTarget && action.grantId == authority.period?.grant?.grantId &&
                action.grantRevision == authority.period?.grant?.revision } ?: activity.getString(R.string.session_close_target)
            val record = reconciliation.evidence[action.operationId]
            if (record == null || record.state == PhoneActionState.ACCEPTED) closing.add(target)
            when (record?.state) {
                PhoneActionState.COMPLETED -> {
                    reconciliation.markReviewed(action.operationId)
                    activity.getString(R.string.session_close_done, name)
                }
                PhoneActionState.FENCED_NO_EFFECT -> {
                    reconciliation.markReviewed(action.operationId)
                    activity.getString(R.string.session_close_refused)
                }
                PhoneActionState.REJECTED -> activity.getString(R.string.session_close_refused)
                PhoneActionState.UNKNOWN -> activity.getString(failure(record))
                else -> activity.getString(R.string.session_close_check, name)
            }
        }
        screen.showClosing(closing)
        if (messages.isEmpty()) {
            view.visibility = View.GONE
            return
        }
        val text = messages.joinToString("\n")
        view.visibility = View.VISIBLE
        if (view.text != text) view.text = text
    }

    fun wrap(card: PhoneSessionCard, row: PhoneSessionRow, current: () -> Boolean): PhoneSwipeRow {
        fun close() {
            if (!card.isShown || !current() || activity.busy || confirmation?.isShowing == true) return
            activity.withNetwork { review(row, current) }
        }
        ViewCompat.addAccessibilityAction(card, activity.getString(R.string.session_close_action, label(row))) { _, _ ->
            close()
            true
        }
        val button = Button(activity).apply {
            background = shape(DELETE_RED, 20)
            label(17, bold = true, ink = Color.WHITE)
            setText(R.string.session_close)
            isAllCaps = false
            pad(0, 0, 20, 0)
            setOnClickListener { if (isShown) close() }
        }
        val params = card.layoutParams
        return PhoneSwipeRow(card, button).apply { layoutParams = params }
    }

    private fun review(row: PhoneSessionRow, current: () -> Boolean) {
        val period = authority.period ?: return
        if (!current() || activity.busy || !authority.canRequestSessionActions ||
            !reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable) return
        if (pending().any { it.controllerId == row.target.controllerId && it.subjectId == row.target.subjectId &&
                reconciliation.evidence[it.operationId]?.state != PhoneActionState.FENCED_NO_EFFECT }) {
            reconciliation.scheduleReconciliation(0)
            return
        }
        authority.task({ allowed ->
            activity.client.readSession(period, row.target, SystemClock.elapsedRealtime(), limit = 1, maySend = allowed)
        }, { outcome ->
            activity.showFailure(outcome)
            screen.sessionsChanged()
        }) { page, _ ->
            activity.busy = false
            activity.render()
            if (!current() || period !== authority.period) return@task
            if (!period.confirmInteraction(SystemClock.elapsedRealtime())) {
                activity.renewReadWorkspace()
                return@task
            }
            val queue = page.queue
            if (!page.operateSessions || page.status == "disposing" || queue == null || queue.uncertain ||
                page.currentInteractions?.incomplete == true || page.currentPermission?.incomplete == true ||
                page.status == "waiting_permission" && page.currentPermission == null) {
                activity.render(R.string.session_close_changed)
                return@task
            }
            val effects = buildList {
                val unsent = queue.active?.status == "not_sent"
                if (page.status !in setOf("ready", "error") || page.stopTurnId != null || queue.active != null && !unsent)
                    add(activity.getString(R.string.session_close_work))
                val waiting = queue.entries.size + if (unsent) 1 else 0
                if (waiting > 0) add(activity.resources.getQuantityString(R.plurals.session_close_waiting, waiting, waiting))
                if (queue.replacement != null && queue.replacement.status != "dispatched")
                    add(activity.getString(R.string.session_close_replacement))
                if (page.currentPermission != null) add(activity.getString(R.string.session_close_permission))
                val requests = page.currentInteractions?.entries.orEmpty()
                if (requests.any { it is PhoneControlEntry.Question }) add(activity.getString(R.string.session_close_question))
                if (requests.any { it is PhoneControlEntry.Plan }) add(activity.getString(R.string.session_close_plan))
            }
            if (effects.isEmpty()) submit(row, page.revision, current)
            else {
                val dialog = AlertDialog.Builder(activity)
                    .setTitle(activity.getString(R.string.session_close_title, label(row)))
                    .setMessage((effects + activity.getString(R.string.session_close_changes)).joinToString(" "))
                    .setNegativeButton(R.string.session_close_keep, null)
                    .setPositiveButton(R.string.session_close) { _, _ -> submit(row, page.revision, current) }
                    .create()
                confirmation = dialog
                activity.showReview(dialog)
                dialog.getButton(DialogInterface.BUTTON_NEGATIVE).requestFocusFromTouch()
            }
        }
    }

    private fun submit(row: PhoneSessionRow, revision: Long, current: () -> Boolean) {
        if (!current() || activity.busy) {
            if (activity.foreground && activity.deviceUsable()) activity.render(R.string.session_close_changed)
            return
        }
        val read = authority.period ?: return
        authority.actTask({ act, allowed ->
            activity.client.closeSession(act, row.target, revision, activity.pendingActionsStore, SystemClock.elapsedRealtime()) {
                activity.foreground && allowed() && read.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome ->
            update()
            activity.showFailure(outcome)
            reconciliation.scheduleReconciliation(0)
        }, reviewCurrent = current, before = {
            reconciliation.invalidateAvailability()
            update(row.target)
        }) { attempt, _ ->
            activity.busy = false
            if (!activity.foreground || authority.period !== read) return@actTask
            reconciliation.rememberAttempt(attempt)
            if (attempt.outcome == PhoneControlOutcome.REVOKED || attempt.outcome == PhoneControlOutcome.UNAUTHENTICATED) {
                activity.showFailure(attempt.outcome)
                return@actTask
            }
            lastTarget = row.target
            lastLabel = label(row)
            activity.render()
            update()
            reconciliation.scheduleReconciliation(0)
            screen.sessionsChanged()
        }
    }
}

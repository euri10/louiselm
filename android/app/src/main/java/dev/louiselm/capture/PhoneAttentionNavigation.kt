package dev.louiselm.capture

import android.app.Activity
import android.content.Intent
import android.os.SystemClock
import android.view.View
import android.view.ViewTreeObserver
import android.widget.TextView
import dev.louiselm.capture.PhoneControlActivity.Companion.ATTENTION
import dev.louiselm.capture.PhoneControlActivity.Companion.ATTENTION_COUNT
import dev.louiselm.capture.PhoneControlActivity.Companion.ATTENTION_DISMISS
import dev.louiselm.capture.PhoneControlActivity.Companion.ATTENTION_GENERATION
import dev.louiselm.capture.PhoneControlActivity.Companion.ATTENTION_OPERATION_ID
import dev.louiselm.capture.PhoneControlActivity.Companion.ATTENTION_RECORDED
import dev.louiselm.capture.PhoneControlActivity.Companion.CONTROLLER_ID
import dev.louiselm.capture.PhoneControlActivity.Companion.RESULT_ID
import dev.louiselm.capture.PhoneControlActivity.Companion.RUN_ID
import dev.louiselm.capture.PhoneControlActivity.Companion.SUBJECT_ID

private data class AttentionDismiss(val generation: Long, val operationId: String?, val count: Int)

/** Owns the incoming Attention target and recorded-result draw/seen handshake for one Activity. */
internal class PhoneAttentionNavigation(private val activity: PhoneControlActivity) {
    private val authority get() = activity.authority
    private val runReview get() = activity.runReview
    private val sessionScreen get() = activity.sessionScreen

    var attentionNavigation = false
        private set
    private var attentionDismiss: AttentionDismiss? = null
    private var attentionRecordedGeneration: Long? = null
    private var attentionRecordedPage: PhoneControlReply.AttentionRecorded? = null
    private var attentionRecordedAnchor: View? = null
    private var attentionRecordedStatus: TextView? = null
    private var attentionRecordedAttempted = false
    private var attentionRecordedSeen = false
    private var attentionDrawObserver: ViewTreeObserver? = null
    private var attentionDrawListener: ViewTreeObserver.OnDrawListener? = null
    var attentionRunId: String? = null
        private set
    var attentionResultId: String? = null
        private set

    fun readIntent(intent: Intent) {
        attentionNavigation = intent.getBooleanExtra(ATTENTION, false) || intent.hasExtra(CONTROLLER_ID) ||
            intent.hasExtra(SUBJECT_ID) || intent.hasExtra(RUN_ID) || intent.hasExtra(RESULT_ID)
        sessionScreen.target = try {
            val controller = intent.getStringExtra(CONTROLLER_ID)
            val subject = intent.getStringExtra(SUBJECT_ID)
            if (controller != null && subject != null) PhoneControlTarget(controller, subject) else null
        } catch (_: IllegalArgumentException) {
            null
        }
        attentionRunId = try {
            intent.getStringExtra(RUN_ID)?.also { phoneControlRunIdBytes(it) }
        } catch (_: IllegalArgumentException) {
            null
        }
        if (intent.hasExtra(RUN_ID) && (intent.hasExtra(CONTROLLER_ID) || intent.hasExtra(SUBJECT_ID))) {
            sessionScreen.target = null
            attentionRunId = null
        }
        attentionResultId = intent.getStringExtra(RESULT_ID)?.takeIf(::validSavedResultId)
        if (intent.hasExtra(RESULT_ID) && (attentionResultId == null || attentionRunId == null)) {
            sessionScreen.target = null
            attentionRunId = null
            attentionResultId = null
        }
        val dismissMode = intent.getStringExtra(ATTENTION_DISMISS)
        if (dismissMode != null) {
            attentionNavigation = true
            val generation = intent.getLongExtra(ATTENTION_GENERATION, -1)
            val operation = intent.getStringExtra(ATTENTION_OPERATION_ID)
            val count = intent.getIntExtra(ATTENTION_COUNT, 0)
            val validTarget = when (dismissMode) {
                "all" -> count > 0 && operation == null && !intent.hasExtra(ATTENTION_OPERATION_ID)
                "single" -> count == 1 && operation != null && validCanonicalUuid(operation) &&
                    operation != "00000000-0000-0000-0000-000000000000"
                else -> false
            }
            if (validTarget && generation in 0..9_007_199_254_740_991L && sessionScreen.target == null && attentionRunId == null &&
                !intent.hasExtra(CONTROLLER_ID) && !intent.hasExtra(SUBJECT_ID) && !intent.hasExtra(RUN_ID) &&
                !intent.hasExtra(RESULT_ID)) {
                attentionDismiss = AttentionDismiss(generation, operation, count)
            }
        }
        if (intent.hasExtra(ATTENTION_RECORDED)) {
            attentionNavigation = true
            val generation = intent.getLongExtra(ATTENTION_GENERATION, -1)
            if (intent.getBooleanExtra(ATTENTION_RECORDED, false) && generation in 0..9_007_199_254_740_991L &&
                dismissMode == null && !intent.hasExtra(ATTENTION_OPERATION_ID) && !intent.hasExtra(CONTROLLER_ID) &&
                !intent.hasExtra(SUBJECT_ID) && !intent.hasExtra(RUN_ID) && !intent.hasExtra(RESULT_ID)) {
                attentionRecordedGeneration = generation
            } else {
                attentionDismiss = null
            }
        }
        runReview.restoreAttentionTarget(attentionRunId, attentionResultId)
    }

    fun invalidTarget(): Boolean = attentionNavigation && sessionScreen.target == null && attentionRunId == null &&
        attentionDismiss == null && attentionRecordedGeneration == null

    fun clearRunTarget() {
        attentionRunId = null
        attentionResultId = null
    }

    fun openRecordedOrDismiss(): Boolean {
        val recordedGeneration = attentionRecordedGeneration
        val dismissal = attentionDismiss
        if (recordedGeneration != null) activity.withNetwork { readRecordedAttention(recordedGeneration) }
        else if (dismissal != null) activity.withNetwork { dismissAttention(dismissal) }
        else return false
        return true
    }

    fun resumeRecordedOrDismiss(current: PhoneControlPeriod): Boolean {
        val recorded = attentionRecordedPage
        if (recorded != null && attentionRecordedAnchor?.parent === activity.conversation) {
            showRecordedAttention(recorded, current)
            return true
        }
        val recordedGeneration = attentionRecordedGeneration
        if (recordedGeneration != null && recorded == null) {
            activity.withNetwork { readRecordedAttention(recordedGeneration) }
            return true
        }
        val dismissal = attentionDismiss
        if (dismissal != null) {
            activity.withNetwork { dismissAttention(dismissal) }
            return true
        }
        return false
    }

    fun clearRecordedPage() {
        removeAttentionDrawListener()
        attentionRecordedPage = null
        attentionRecordedAnchor = null
        attentionRecordedStatus = null
        attentionRecordedAttempted = false
        attentionRecordedSeen = false
    }

    fun disposeRecordedPage() {
        removeAttentionDrawListener()
        attentionRecordedPage = null
    }

    private fun dismissAttention(dismissal: AttentionDismiss) {
        val current = authority.period ?: return
        if (!activity.foreground || attentionDismiss != dismissal || !current.isActive(SystemClock.elapsedRealtime())) return
        authority.task({ maySend ->
            activity.client.dismissStoppedAttention(current, dismissal.generation, dismissal.operationId,
                SystemClock.elapsedRealtime()) { maySend() && activity.foreground && authority.period === current && attentionDismiss == dismissal }
        }, failure = { outcome ->
            activity.busy = false
            attentionDismiss = null
            // Return to the inbox's onResume refresh without reporting a dismissal or resending.
            when (outcome) {
                PhoneControlOutcome.STALE_SUBJECT -> activity.finish()
                PhoneControlOutcome.OUT_OF_SCOPE -> activity.render(R.string.attention_dismiss_denied)
                else -> activity.showFailure(outcome)
            }
        }) { reply, _ ->
            if (!activity.foreground || authority.period !== current || attentionDismiss != dismissal) return@task
            attentionDismiss = null
            activity.busy = false
            when {
                reply.dismissed > dismissal.count -> activity.showFailure(PhoneControlOutcome.MALFORMED)
                reply.dismissed < dismissal.count -> {
                    activity.render()
                    activity.statusView.text = activity.resources.getQuantityString(
                        R.plurals.attention_dismiss_incomplete, dismissal.count, reply.dismissed, dismissal.count,
                    )
                    activity.statusView.visibility = View.VISIBLE
                }
                else -> {
                    activity.setResult(Activity.RESULT_OK)
                    activity.finish()
                }
            }
        }
    }

    private fun readRecordedAttention(expectedGeneration: Long) {
        val current = authority.period ?: return
        if (!activity.foreground || attentionRecordedGeneration != expectedGeneration || !current.isActive(SystemClock.elapsedRealtime())) return
        authority.task({ maySend -> activity.client.readRecordedAttention(current, expectedGeneration, SystemClock.elapsedRealtime()) {
            maySend() && activity.foreground && authority.period === current && attentionRecordedGeneration == expectedGeneration
        } }) { page, _ ->
            if (!activity.foreground || authority.period !== current || attentionRecordedGeneration != expectedGeneration) return@task
            activity.busy = false
            attentionRecordedPage = page
            attentionRecordedAttempted = false
            attentionRecordedSeen = false
            showRecordedAttention(page, current)
        }
    }

    private fun showRecordedAttention(page: PhoneControlReply.AttentionRecorded, current: PhoneControlPeriod) {
        removeAttentionDrawListener()
        activity.conversation.removeAllViews()
        val anchor = TextView(activity).apply { setText(R.string.attention_recorded_title); textSize = 18f; isAccessibilityHeading = true }
        attentionRecordedAnchor = anchor
        activity.conversation.addView(anchor)
        for (item in page.items) {
            activity.conversation.addView(TextView(activity).apply {
                text = activity.getString(R.string.attention_recorded_heading, item.agent, item.subjectId)
                isAccessibilityHeading = true
            })
            activity.conversation.addView(TextView(activity).apply { text = item.text; setTextIsSelectable(true) })
        }
        val notice = TextView(activity).apply {
            setText(when {
                page.items.isEmpty() -> R.string.attention_recorded_empty
                attentionRecordedSeen -> R.string.attention_recorded_seen
                attentionRecordedAttempted -> R.string.attention_recorded_changed
                else -> R.string.attention_recorded_wait
            })
        }
        attentionRecordedStatus = notice
        activity.conversation.addView(notice)
        activity.conversation.visibility = View.VISIBLE
        activity.render()
        if (page.items.isEmpty() || attentionRecordedAttempted || attentionRecordedSeen) return
        val observer = activity.conversation.viewTreeObserver
        if (!observer.isAlive) return
        var posted = false
        val listener = object : ViewTreeObserver.OnDrawListener {
            override fun onDraw() {
                if (posted || !activity.foreground || authority.period !== current || attentionRecordedPage !== page ||
                    anchor.parent !== activity.conversation || !anchor.isShown) return
                posted = true
                activity.conversation.post {
                    removeAttentionDrawListener()
                    if (activity.foreground && authority.period === current && attentionRecordedPage === page && anchor.parent === activity.conversation && anchor.isShown) {
                        markRecordedAttentionSeen(page, current)
                    }
                }
            }
        }
        attentionDrawObserver = observer
        attentionDrawListener = listener
        observer.addOnDrawListener(listener)
        activity.conversation.invalidate()
    }

    fun removeAttentionDrawListener() {
        val observer = attentionDrawObserver
        val listener = attentionDrawListener
        attentionDrawObserver = null
        attentionDrawListener = null
        if (observer != null && observer.isAlive && listener != null) observer.removeOnDrawListener(listener)
    }

    private fun markRecordedAttentionSeen(page: PhoneControlReply.AttentionRecorded, current: PhoneControlPeriod) {
        if (attentionRecordedAttempted || attentionRecordedSeen || page.items.isEmpty()) return
        attentionRecordedAttempted = true
        authority.task({ maySend -> activity.client.markRecordedAttentionSeen(current, page.generation, page.items, SystemClock.elapsedRealtime()) {
            maySend() && activity.foreground && authority.period === current && attentionRecordedPage === page && attentionRecordedAnchor?.parent === activity.conversation
        } }, failure = {
            if (attentionRecordedPage === page) attentionRecordedStatus?.setText(R.string.attention_recorded_changed)
        }, showBusy = false) { _, _ ->
            if (authority.period === current && attentionRecordedPage === page) {
                attentionRecordedSeen = true
                attentionRecordedStatus?.setText(R.string.attention_recorded_seen)
            }
        }
    }
}

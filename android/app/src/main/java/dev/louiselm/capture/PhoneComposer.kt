package dev.louiselm.capture

import android.app.AlertDialog
import android.graphics.Color
import android.graphics.Typeface
import android.os.SystemClock
import android.text.Editable
import android.text.InputFilter
import android.text.InputType
import android.text.TextWatcher
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.core.view.doOnNextLayout
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

private const val MAX_DRAFTS = 128
private const val DRAFT_CONTEXT_PAGE_SIZE = 8
internal val WORKING_SESSION_STATES = setOf("admitting", "preparing", "prompting", "running", "waiting_permission", "cancelling")
private val ACCEPTED_SEND_STATES = setOf(PhoneActionState.ACCEPTED, PhoneActionState.QUEUED, PhoneActionState.DISPATCHED, PhoneActionState.COMPLETED)
private val KNOWN_SEND_STATES = ACCEPTED_SEND_STATES + setOf(PhoneActionState.FENCED_NO_EFFECT, PhoneActionState.REMOVED, PhoneActionState.INTERRUPTED)

internal data class PhoneSendChoices(
    val requiresChoice: Boolean, val ordinaryBlocked: Int?, val interruptionBlocked: Int?,
    val awaitingPage: Boolean = false,
) {
    val enabled: Boolean get() = ordinaryBlocked == null || requiresChoice && interruptionBlocked == null
}

/** One displayed choice bound to the exact saved draft and currently observed Session state. */
internal data class PhoneSendReview(
    val period: PhoneControlPeriod, val target: PhoneControlTarget, val page: PhoneControlReply.SessionPage,
    val draft: PhoneDraft, val text: String, val mutation: Long, val destination: PhoneOfflineSource?,
    val detached: PhoneOfflineSource?, val choices: PhoneSendChoices,
) {
    fun matchesPage(current: PhoneControlReply.SessionPage): Boolean {
        if (current.status != page.status || current.stopTurnId != page.stopTurnId || current.queue != page.queue ||
            current.currentPermission != page.currentPermission || current.currentInteractions != page.currentInteractions) return false
        if (current.revision == page.revision) return true
        // Keep signing the original revision so the owner can check actual request identities.
        return choices.requiresChoice && current.revision > page.revision && page.stopTurnId != null &&
            page.queue != null && page.currentPermission?.incomplete != true && page.currentInteractions?.incomplete != true
    }

    // Recreation restores the target without the row. A detached draft can belong elsewhere.
    fun destinationName(placeholder: String): String? = listOfNotNull(destination, draft.source).firstOrNull {
        it.receiver == period.grant.receiverIdentity && it.target == target && it.name.isNotBlank() && it.name != placeholder
    }?.name
}

/**
 * Owns the visible composer, detached drafts and selected context for one Activity.
 * Editor state is main-thread-owned; durable saves and settlement keep their existing epoch fences.
 */
internal class PhoneComposer(private val activity: PhoneControlActivity) {
    private val actionHistory get() = activity.actionHistory
    private val authority get() = activity.authority
    private val localData get() = activity.localData
    private val offline get() = activity.offline
    private val reconciliation get() = activity.reconciliation
    private val sessionScreen get() = activity.sessionScreen
    private val sessionSelection get() = activity.sessionSelection
    private val settingControls get() = activity.settingControls
    private val stopControls get() = activity.stopControls
    private val voice get() = activity.voice
    private val voiceArchive get() = activity.voiceArchive

    private lateinit var draftDiscardButton: Button
    private lateinit var closeReplyButton: Button
    private lateinit var draftDestinationButton: Button
    private lateinit var editorHeading: TextView
    private lateinit var writingPanel: LinearLayout
    private lateinit var writingScroll: ScrollView
    private lateinit var composerPanel: LinearLayout
    private lateinit var draftContextView: LinearLayout
    private lateinit var composerHeading: TextView
    private lateinit var editorRow: LinearLayout
    lateinit var editorBox: FrameLayout
        private set
    val inlineVoice get() = !showingDrafts && !offline.showingOffline && sendInput.isShown
    private lateinit var sendInput: EditText
    private lateinit var sendButton: Button
    private lateinit var choiceHint: TextView
    private lateinit var submittedPanel: LinearLayout
    private lateinit var replacementStatus: TextView
    private lateinit var draftStatus: TextView
    private lateinit var sendStatus: TextView
    private lateinit var checkPreviousSendButton: Button
    var draftKey: PhoneLocalKey? = null
        private set
    var draftsReady = false
        private set
    private var draftsDamaged = false
    var showingDrafts = false
        private set
    val showingSaved get() = showingDrafts && selectedDraft == null
    private var selectedDraft: PhoneOfflineSource? = null
    private data class LockedDraft(val identity: Pair<String, PhoneControlTarget>?)
    private var lockedDraft: LockedDraft? = null
    val awaitingUnlock: Boolean get() = lockedDraft != null
    var destinationDraft: PhoneOfflineSource? = null
    private val drafts = mutableMapOf<Pair<String, PhoneControlTarget>, String>()
    private var draftTarget: PhoneControlTarget? = null
    private var draftReceiver: String? = null
    private var changingDraft = false
    var draftSource: PhoneOfflineSource? = null
        private set
    private var draftContextOffset = 0
    private data class DisplayedContext(
        val key: Pair<String, PhoneControlTarget>, val selections: List<PhoneDraftSelection>,
        val offset: Int, val detached: Boolean, val discarding: Boolean,
    )
    private var displayedContext: DisplayedContext? = null
    private val draftSources = mutableMapOf<Pair<String, PhoneControlTarget>, PhoneOfflineSource>()
    private val draftContexts = mutableMapOf<Pair<String, PhoneControlTarget>, List<PhoneDraftSelection>>()
    private val savedDrafts = mutableMapOf<Pair<String, PhoneControlTarget>, PhoneDraft>()
    /** Ciphertext revisions of the boxes as loaded. A Send keeps the revision it was made from. */
    private val loadedRevisions = mutableMapOf<String, String>()
    private val blockedSends = mutableSetOf<String>()
    private val submissions = linkedMapOf<PhoneSubmittedDraft, PhoneDraft>()
    private data class SubmittedViews(val status: TextView, val body: TextView, val guidance: TextView,
        val history: Button, val copy: Button, val discard: Button,
        val copyNotice: TextView, val discardNotice: TextView)
    private val submittedViews = linkedMapOf<PhoneSubmittedDraft, SubmittedViews>()
    /** This screen is posting an ordinary Send. Meaningful only while the Activity is busy. */
    private var postingSend = false
    private val failedDraftCleanup = mutableSetOf<String>()
    private val dirtyDrafts = linkedMapOf<Pair<String, PhoneControlTarget>, PhoneDraft>()
    private val draftGeneration = AtomicLong()
    private val draftMutation = AtomicLong()
    private var savingDraft = false
    private var pendingDraftSave: AtomicReference<PhoneDraft?>? = null
    private var pendingDraftPublished: AtomicBoolean? = null
    private var discardingDraft: Pair<String, PhoneControlTarget>? = null
    private var draftSaveNotice: Int? = null
    private var sendNotice: Int? = null
    private var checkingSend: Pair<PendingPhoneAction, Long>? = null
    val checkingOperation get() = checkingSend?.first?.operationId

    val draftEpoch: Long get() = draftGeneration.get()
    val mutationEpoch: Long get() = draftMutation.get()
    val hasPendingWrites: Boolean get() = savingDraft || dirtyDrafts.isNotEmpty() || discardingDraft != null
    val writesSettled: Boolean get() = !hasPendingWrites && draftSaveNotice == null
    val canInspectDrafts: Boolean get() = draftsReady && !draftsDamaged && writesSettled

    private fun editorSnapshot(source: PhoneOfflineSource): PhoneDraft =
        PhoneDraft(source, sendInput.text.toString(), draftContexts[source.receiver to source.target].orEmpty().toList())

    fun draftSnapshot(source: PhoneOfflineSource): PhoneDraft {
        val key = source.receiver to source.target
        return PhoneDraft(source, drafts[key].orEmpty(), draftContexts[key].orEmpty().toList())
    }

    fun sourceForDraft(key: Pair<String, PhoneControlTarget>): PhoneOfflineSource? = draftSources[key]

    fun savedDraft(key: Pair<String, PhoneControlTarget>): PhoneDraft? = savedDrafts[key]

    fun savedDraftSnapshot(): Map<Pair<String, PhoneControlTarget>, PhoneDraft> = savedDrafts.toMap()

    fun hasDraft(key: Pair<String, PhoneControlTarget>): Boolean = key in drafts

    fun matchesDraft(key: Pair<String, PhoneControlTarget>, draft: PhoneDraft): Boolean =
        drafts[key] == draft.text && draftContexts[key].orEmpty() == draft.context

    private fun matchesSelectedDraft(snapshot: PhoneDraft): Boolean =
        draftSource == snapshot.source && matchesDraft(snapshot.source.receiver to snapshot.source.target, snapshot)

    private fun reviewedVersion(snapshot: PhoneDraft): PhoneDraft? =
        savedDrafts[snapshot.source.receiver to snapshot.source.target]?.takeIf { it == snapshot }

    fun noteSendOutcome(message: Int) {
        sendNotice = message
    }

    // Voice completions update only the draft fields proven durable by that operation.
    fun rememberVoicePreparation(snapshot: PhoneDraft) {
        val key = snapshot.source.receiver to snapshot.source.target
        drafts[key] = snapshot.text
        draftSources[key] = snapshot.source
        savedDrafts[key] = snapshot
    }

    fun rememberVoiceFill(draft: PhoneDraft, updateEditor: Boolean) {
        val key = draft.source.receiver to draft.source.target
        drafts[key] = draft.text
        savedDrafts[key] = draft
        if (updateEditor && draftReceiver == key.first && draftTarget == key.second) {
            changingDraft = true
            sendInput.setText(draft.text)
            changingDraft = false
        }
    }

    fun rememberVoiceEdit(draft: PhoneDraft) {
        val key = draft.source.receiver to draft.source.target
        drafts[key] = draft.text
        draftSources[key] = draft.source
        draftContexts[key] = draft.context
        savedDrafts[key] = draft
    }

    fun eligibleSubmittedDrafts(): Map<String, Pair<String, PhoneControlTarget>> =
        savedDrafts.filter { (key, value) -> matchesDraft(key, value) }
            .mapKeys { (_, value) -> activity.draftStore.id(value.source) }
            .mapValues { it.value.source.receiver to it.value.source.target }

    fun presentDraftIds(): Set<String> =
        (savedDrafts.values.map { it.source } + draftSources.values).map(activity.draftStore::id).toSet()

    fun submittedVersions(): Set<PhoneSubmittedDraft> = submissions.keys.toSet()

    fun savedDraftsForDigest(): List<PhoneDraft> = savedDrafts.values.toList()

    fun applySettlements(
        draftToken: Long, mutation: Long, local: PhoneLocalKey?,
        cleanup: Map<String, Boolean>, consumed: List<Pair<String, PhoneControlTarget>>,
        settledSubmissions: Set<PhoneSubmittedDraft>,
    ) {
        if (draftGeneration.get() != draftToken || draftKey !== local) return
        val removedSubmission = settledSubmissions.mapNotNull(submissions::remove).isNotEmpty()
        val unchanged = draftMutation.get() == mutation
        if (unchanged) {
            for ((id, succeeded) in cleanup) {
                if (succeeded) failedDraftCleanup.remove(id) else failedDraftCleanup.add(id)
            }
            for (key in consumed) {
                drafts.remove(key)
                draftSources[key]?.let { loadedRevisions.remove(activity.draftStore.id(it)) }
                savedDrafts.remove(key)
                draftSources.remove(key)
                draftContexts.remove(key)
                if (draftReceiver == key.first && draftTarget == key.second) clearInput()
            }
        }
        if ((removedSubmission || unchanged && consumed.isNotEmpty()) && showingSaved) {
            // Reload after reconciliation publishes its cursor and evidence. Loading Saved
            // starts a new task generation and would otherwise invalidate that result.
            activity.handler.post {
                if (activity.foreground && activity.deviceUsable() && draftKey === local) refreshDraftRows()
            }
        }
    }

    fun closeDraftList() {
        showingDrafts = false
        selectedDraft = null
    }

    fun openDetachedDraft(source: PhoneOfflineSource) {
        showingDrafts = true
        selectedDraft = source
    }

    fun clearInput() {
        changingDraft = true
        sendInput.text.clear()
        changingDraft = false
    }

    fun hideComposerControls() {
        writingScroll.visibility = View.GONE
        composerPanel.visibility = View.GONE
        sendInput.visibility = View.GONE
        sendButton.visibility = View.GONE
        replacementStatus.visibility = View.GONE
        draftStatus.visibility = View.GONE
        sendStatus.visibility = View.GONE
        checkPreviousSendButton.visibility = View.GONE
        draftContextView.visibility = View.GONE
        draftDiscardButton.visibility = View.GONE
        draftDestinationButton.visibility = View.GONE
    }

    fun addComposerControls(addToColumn: (View) -> Unit) {
        val spacing = (16 * activity.resources.displayMetrics.density).toInt()
        composerPanel = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(0, spacing, 0, spacing)
            visibility = View.GONE
        }
        writingPanel = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL }
        fun add(view: View) = writingPanel.addView(view)
        composerHeading = TextView(activity).apply {
            setText(R.string.phone_composer_heading)
            label(18, true)
            isAccessibilityHeading = true
        }
        composerPanel.addView(composerHeading)
        submittedPanel = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL }
        composerPanel.addView(submittedPanel)
        replacementStatus = TextView(activity)
        composerPanel.addView(replacementStatus)
        editorHeading = TextView(activity).apply {
            setText(R.string.phone_send_hint)
            setTypeface(typeface, Typeface.BOLD)
            isAccessibilityHeading = true
        }
        editorHeading.label(16, true)
        editorRow = LinearLayout(activity).apply {
            gravity = android.view.Gravity.CENTER_VERTICAL
            minimumHeight = dp(48)
            addView(editorHeading, LinearLayout.LayoutParams(0, -2, 1f))
        }
        add(editorRow)
        draftContextView = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL }
        add(draftContextView)
        draftDestinationButton = Button(activity).apply {
            setText(R.string.saved_other)
            label(17, ink = 0x004BD0)
            background = null
            gravity = android.view.Gravity.START or android.view.Gravity.CENTER_VERTICAL
            isAllCaps = false
            pad(0, 4)
            minHeight = dp(48)
            setOnClickListener { selectedDraft?.let { source -> activity.withNetwork { activity.saved.leave(); sessionScreen.showSessions(source) } } }
        }
        sendInput = EditText(activity).apply {
            hint = activity.getString(R.string.phone_send_hint)
            isSaveEnabled = false
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE or InputType.TYPE_TEXT_FLAG_CAP_SENTENCES
            filters = arrayOf(InputFilter.LengthFilter(8 * 1024 * 1024), InputFilter { _, start, end, _, _, _ ->
                val receiver = draftReceiver
                val selected = draftTarget
                if (!changingDraft && start < end && receiver != null && selected != null &&
                    drafts.size >= MAX_DRAFTS && (receiver to selected) !in drafts) {
                    sendNotice = R.string.phone_draft_limit
                    activity.render()
                    ""
                } else null
            })
            minHeight = dp(48)
            label(16)
            setHintTextColor(Color.BLACK or MUTED)
            background = messageBox()
            pad(16, 12)
        }
        editorBox = FrameLayout(activity).apply { addView(sendInput, -1, -2) }
        add(editorBox)
        draftStatus = TextView(activity).apply { accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE }
        draftStatus.label(14, ink = MUTED)
        draftStatus.pad(0, 8)
        add(draftStatus)
        add(draftDestinationButton)
        checkPreviousSendButton = Button(activity).apply {
            setText(R.string.phone_check_previous_send)
            isAllCaps = false
            minHeight = (48 * activity.resources.displayMetrics.density).toInt()
            setOnClickListener { checkPreviousSend() }
        }
        checkPreviousSendButton.pill(outline = true)
        checkPreviousSendButton.setCompoundDrawablesRelativeWithIntrinsicBounds(R.drawable.ic_history, 0, 0, 0)
        add(checkPreviousSendButton)
        sendStatus = TextView(activity).apply { accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE }
        // Same size as draftStatus, so the first letter does not move the editor.
        sendStatus.label(14, ink = MUTED)
        sendStatus.pad(0, 8)
        add(sendStatus)
        sendButton = Button(activity).apply {
            text = activity.getString(R.string.phone_send)
            setOnClickListener { sendPrompt() }
        }
        sendButton.pill()
        choiceHint = TextView(activity).apply {
            label(15, ink = MUTED)
            gravity = android.view.Gravity.CENTER
            pad(16, 4)
            setText(R.string.phone_send_choices)
            visibility = View.GONE
        }
        add(choiceHint)
        writingScroll = object : ScrollView(activity) {
            override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
                // Leave the buttons outside this viewport even when the IME is taller than the conversation.
                val room = MeasureSpec.getSize(heightMeasureSpec)
                val limit = minOf(room / 2, (room - dp(88)).coerceAtLeast(0))
                super.onMeasure(widthMeasureSpec, MeasureSpec.makeMeasureSpec(limit, MeasureSpec.AT_MOST))
            }

            override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
                super.onLayout(changed, left, top, right, bottom)
                revealEditor(this, changed)
            }
        }.apply {
            isSmoothScrollingEnabled = false
            visibility = View.GONE
            pad(16, 0)
        }
        activity.sendDock.addView(writingScroll)
        stopControls.addDock(sendButton)
        draftDiscardButton = Button(activity).apply {
            setText(R.string.phone_draft_discard)
            pill(outline = true)
            label(16)
            minHeight = dp(48)
            maxWidth = dp(108)
            background = null
            pad(8, 8)
            setOnClickListener { confirmDiscardDraft() }
        }
        editorRow.addView(draftDiscardButton, -2, -2)
        closeReplyButton = Button(activity).apply {
            tool(R.string.home_close_reply, R.drawable.ic_close)
            setOnClickListener { sessionScreen.closeReply() }
        }
        editorRow.addView(closeReplyButton, editorRow.dp(48), editorRow.dp(48))
        sendInput.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
            override fun afterTextChanged(s: Editable?) {
                if (changingDraft) return
                val receiver = draftReceiver
                val selected = draftTarget
                if (receiver != null && selected != null) {
                    val key = receiver to selected
                    drafts[key] = s?.toString().orEmpty()
                    draftSource?.let { draftSources[key] = it }
                    queueDraftSave(key)
                }
                sendNotice = when (sendNotice) {
                    R.string.phone_send_invalid -> sendNotice.takeIf { sendDigest() == null }
                    R.string.phone_draft_limit -> sendNotice.takeIf { s.isNullOrEmpty() }
                    else -> null
                }
                activity.render(preserveStatus = true)
            }
        })
        addToColumn(composerPanel)
    }

    private var lastPanelHeight = 0

    /** Keep the draft and delivery warning visible after resizing, without moving a reader on a poll. */
    fun revealEditor(scroll: ScrollView, resized: Boolean) {
        if ((scroll === writingScroll) != (writingPanel.parent === writingScroll)) return
        if (!resized && lastPanelHeight == writingPanel.height) return
        lastPanelHeight = writingPanel.height
        if (!sendInput.hasFocus() || !sendInput.isShown || !activity.foreground || !activity.deviceUsable()) return
        val bounds = android.graphics.Rect()
        if (sendInput.height > scroll.height) sendInput.getFocusedRect(bounds)
        else {
            sendInput.getDrawingRect(bounds)
            // Include delivery warnings when they fit with the whole input.
            if (writingPanel.height <= scroll.height) bounds.bottom = writingPanel.height - editorBox.top
        }
        scroll.offsetDescendantRectToMyCoords(sendInput, bounds)
        when {
            bounds.bottom > scroll.scrollY + scroll.height -> scroll.scrollTo(0, bounds.bottom - scroll.height)
            bounds.top < scroll.scrollY -> scroll.scrollTo(0, bounds.top)
        }
    }

    fun focusReply() {
        if (!sendInput.isShown || !sendInput.isEnabled) return
        sendInput.requestFocus()
        sendInput.setSelection(sendInput.length())
        activity.window.insetsController?.show(android.view.WindowInsets.Type.ime())
    }

    fun renderComposer(unlocked: Boolean, draftAvailable: Boolean): Boolean {
        // Private drafts and previous-send recovery remain local even without action access.
        val readOnly = sessionScreen.sessionPage?.operateSessions == false
        val local = showingDrafts || offline.showingOffline
        val selected = activity.foreground && activity.deviceUsable() && !sessionSelection.showingSelection && draftSource != null
        val showComposer = selected && (local || sessionScreen.replying && !readOnly)
        if (!showComposer && sendInput.hasFocus()) sendInput.clearFocus()
        editorRow.visibility = if (showComposer) View.VISIBLE else View.GONE
        sendInput.visibility = if (showComposer) View.VISIBLE else View.GONE
        val currentDraftKey = if (draftReceiver != null && draftTarget != null) requireNotNull(draftReceiver) to requireNotNull(draftTarget) else null
        sendInput.isEnabled = draftAvailable && !voice.voicePreparing && !voiceArchive.voiceApplying && (currentDraftKey == null || currentDraftKey != discardingDraft)
        val saved = currentDraftKey != null && draftSource != null && savedDrafts[currentDraftKey] ==
            PhoneDraft(requireNotNull(draftSource), drafts[currentDraftKey].orEmpty(), draftContexts[currentDraftKey].orEmpty())
        sendButton.visibility = if (showComposer && !readOnly) View.VISIBLE else View.GONE
        draftContextView.visibility = if (showComposer) View.VISIBLE else View.GONE
        draftDiscardButton.visibility = if (showComposer && draftReceiver != null && draftTarget != null && (draftReceiver to draftTarget) in drafts) View.VISIBLE else View.GONE
        draftDiscardButton.removalLabel(discardingDraft != null, R.string.phone_draft_discard)
        draftDiscardButton.isEnabled = !activity.busy && !voice.recording && !voice.voicePreparing && !voice.voiceSaving
        closeReplyButton.visibility = if (showComposer && !local) View.VISIBLE else View.GONE
        closeReplyButton.isEnabled = sessionScreen.canCloseReply
        draftDestinationButton.visibility = if (showComposer && showingDrafts && selectedDraft != null && (unlocked || activity.canOpenSessions())) View.VISIBLE else View.GONE
        draftDestinationButton.isEnabled = !activity.busy && saved && !savingDraft && dirtyDrafts.isEmpty() && draftSaveNotice == null
        renderDraftContext(currentDraftKey)
        val related = relatedPendingActions()
        val sends = related.filter { it.action == 3 }
        // Action 10 records cancellation; action 11 independently records the
        // replacement. Display the latter even if the original is completed.
        val replacement = latestReplacement(related)
        val record = replacement?.let { reconciliation.evidence[it.operationId] }
        val reservation = sessionScreen.sessionPage?.queue?.replacement
        val uncertainReplacement = replacement != null && matchesSelectedSession(replacement) && reservation?.status == "uncertain" &&
            reservation.phoneOperationId != null && reservation.phoneOperationId == record?.replacement?.originalOperationId
        // Once a submitted version has its own card, its state belongs there,
        // not to the next editable instruction.
        val replacementMessage = if (replacement?.draft in submissions) null else when (replacement?.action) {
            10 -> when (record?.state) {
                PhoneActionState.COMPLETED -> R.string.phone_replacement_cancel_acknowledged
                PhoneActionState.ACCEPTED -> R.string.phone_replacement_cancel_pending
                PhoneActionState.FENCED_NO_EFFECT -> null
                else -> R.string.phone_replacement_cancel_unknown
            }
            11 -> when (record?.state) {
                PhoneActionState.COMPLETED -> R.string.phone_replacement_completed
                PhoneActionState.INTERRUPTED -> R.string.phone_send_interrupted
                PhoneActionState.DISPATCHED -> if (uncertainReplacement) R.string.phone_replacement_dispatched_unknown
                    else R.string.phone_replacement_dispatched
                PhoneActionState.ACCEPTED -> R.string.phone_replacement_dispatch_pending
                PhoneActionState.FENCED_NO_EFFECT -> R.string.phone_replacement_dispatch_fenced
                else -> if (record?.dispatchedEvidence?.isNotEmpty() == true) R.string.phone_replacement_dispatched_unknown
                    else R.string.phone_replacement_delivery_unknown
            }
            else -> null
        }
        val earlierSends = sends.filter { it.draft !in submissions }
        val earlierMessage = replacementMessage ?: when {
            // The conversation and the waiting list already show normal progress.
            earlierSends.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.REMOVED } -> R.string.phone_submission_removed
            else -> null
        }
        replacementStatus.visibility = if (showComposer && earlierMessage != null) View.VISIBLE else View.GONE
        if (earlierMessage != null) replacementStatus.setText(earlierMessage) else replacementStatus.text = ""

        val evidenceBlock = previousSendBlockReason(related)
        val choices = sendChoices(related, evidenceBlock)
        val sourceId = draftSource?.let { activity.draftStore.id(it) }
        // The editor's durable state and the reason Send cannot act are different
        // facts. In particular, saving the next text must not hide an older unknown.
        val hasNextText = sendInput.text.isNotEmpty() || draftContexts[currentDraftKey].orEmpty().isNotEmpty()
        val savedLabel = if (related.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.INTERRUPTED })
            R.string.phone_send_saved_for_review else R.string.phone_next_draft_saved
        // Each letter starts a save. It must not hide or move the other notices around the editor.
        val saving = choices.ordinaryBlocked == R.string.phone_draft_saving
        val localMessage = sendNotice.takeIf { it == R.string.phone_draft_limit } ?: draftSaveNotice ?:
            choices.ordinaryBlocked.takeIf { saving } ?: savedLabel.takeIf {
            hasNextText && saved && !activity.busy && (reconciliation.reconciliationLoaded || !unlocked)
        }
        val recovery = evidenceBlock != null && evidenceBlock != R.string.phone_send_wait && evidenceBlock != R.string.phone_send_sending
        val reading = selected && unlocked && sessionScreen.sessionPage != null
        checkPreviousSendButton.visibility = if ((reading || showComposer) && recovery) View.VISIBLE else View.GONE
        checkPreviousSendButton.isEnabled = unlocked && !activity.busy && reconciliation.reconciliationLoaded
        renderSubmittedCards((reading || showComposer) && draftAvailable, related, currentDraftKey)
        val pinned = showComposer && !local
        val parent = if (pinned) writingScroll else composerPanel
        if (writingPanel.parent !== parent) {
            (writingPanel.parent as? ViewGroup)?.removeView(writingPanel)
            parent.addView(writingPanel)
        }
        writingScroll.visibility = if (pinned) View.VISIBLE else View.GONE
        writingPanel.visibility = if (showComposer || reading && recovery) View.VISIBLE else View.GONE
        composerPanel.visibility = if (showComposer && local || reading && (recovery || submittedViews.isNotEmpty() ||
            earlierMessage != null && showComposer)) View.VISIBLE else View.GONE
        composerHeading.visibility = if (recovery || submittedViews.isNotEmpty() || local) View.VISIBLE else View.GONE
        sendInput.pad(16, 12, if (inlineVoice) 56 else 16, 12)
        val reason = when {
            !choices.enabled && choices.requiresChoice && choices.ordinaryBlocked != choices.interruptionBlocked ->
                activity.getString(R.string.phone_send_both_blocked,
                    activity.getString(requireNotNull(choices.ordinaryBlocked)),
                    activity.getString(requireNotNull(choices.interruptionBlocked)))
            !choices.enabled && !saving -> activity.getString(requireNotNull(choices.ordinaryBlocked))
            sourceId in failedDraftCleanup -> activity.getString(R.string.phone_draft_cleanup_failed)
            sendNotice == R.string.phone_send_review_changed -> activity.getString(R.string.phone_send_review_changed)
            !choices.requiresChoice && sessionScreen.sessionPage?.queue?.let { it.paused && !it.uncertain } == true ->
                activity.getString(R.string.phone_send_paused_ready)
            sendNotice != null && sendNotice !in setOf(R.string.phone_send_pending, R.string.phone_send_unknown) ->
                activity.getString(requireNotNull(sendNotice))
            repeatsCompletedSend(related) -> activity.getString(R.string.phone_send_repeat)
            localMessage == null -> activity.getString(R.string.phone_send_ready)
            else -> ""
        }
        val extra = when {
            recovery && !offline.showingOffline && sessionScreen.sessionPage?.status == "error" -> R.string.phone_send_session_not_live
            recovery && !unlocked -> R.string.phone_previous_send_manual
            recovery && !offline.showingOffline && sessionScreen.target != null && sessionScreen.sessionPage == null ->
                R.string.phone_send_session_unavailable
            else -> null
        }
        val blockText = if (extra == null) reason else activity.getString(R.string.phone_status_with_notice, reason, activity.getString(extra))
        val localText = localMessage?.let(activity::getString).orEmpty()
        // At large text sizes the saved label can need more lines than the saving label.
        draftStatus.minHeight = if (saving && draftStatus.isShown) draftStatus.height else 0
        draftStatus.visibility = if (showComposer && localText.isNotEmpty()) View.VISIBLE else View.GONE
        if (draftStatus.text.toString() != localText) draftStatus.text = localText
        sendStatus.visibility = if (blockText.isNotEmpty() && (showComposer && blockText != localText || !showComposer && reading && recovery)) View.VISIBLE else View.GONE
        if (sendStatus.text.toString() != blockText) sendStatus.text = blockText
        choiceHint.visibility = if (showComposer && !local && choices.requiresChoice &&
            (choices.enabled || choices.ordinaryBlocked == R.string.phone_send_empty ||
                choices.ordinaryBlocked == R.string.phone_draft_saving)) View.VISIBLE else View.GONE
        sendButton.isEnabled = showComposer && choices.enabled
        if (showingDrafts && selectedDraft != null) {
            sendButton.visibility = View.GONE
            draftDiscardButton.visibility = View.GONE
            composerHeading.visibility = View.GONE
            sendButton.isEnabled = false
            if (!recovery && submittedViews.isEmpty()) sendStatus.visibility = View.GONE
            if (saved && draftSaveNotice == null) {
                draftStatus.setText(R.string.phone_next_draft_saved)
                draftStatus.visibility = View.VISIBLE
            }
            draftDestinationButton.visibility = View.VISIBLE
        }
        return showComposer
    }

    private fun matchesSelectedSession(action: PendingPhoneAction): Boolean =
        action.receiverIdentity == authority.period?.grant?.receiverIdentity &&
            sessionScreen.target == PhoneControlTarget(action.controllerId, action.subjectId)

    private fun latestReplacement(related: List<PendingPhoneAction>): PendingPhoneAction? {
        val replacements = related.filter { it.action in 10..11 }
        return replacements.filter(::matchesSelectedSession).ifEmpty { replacements }.maxWithOrNull(
            compareBy(PendingPhoneAction::expectedRevision, PendingPhoneAction::action, PendingPhoneAction::operationId))
    }

    private fun requiresSendReview(action: PendingPhoneAction): Boolean =
        reconciliation.evidence[action.operationId]?.state == PhoneActionState.FENCED_NO_EFFECT && action.operationId !in reconciliation.reviewed

    private fun uncertainReservationActions(related: List<PendingPhoneAction>): List<PendingPhoneAction> {
        val queue = sessionScreen.sessionPage?.queue ?: return emptyList()
        val reservation = queue.replacement?.takeIf { queue.uncertain && it.status == "uncertain" } ?: return emptyList()
        return related.filter { it.action == 10 && it.operationId == reservation.phoneOperationId && matchesSelectedSession(it) }
    }

    private fun untrackedSubmissions(related: List<PendingPhoneAction>): List<PhoneSubmittedDraft> {
        val sourceId = draftSource?.let { activity.draftStore.id(it) }
        return submissions.keys.filter { reference -> reference.id == sourceId && related.none { it.draft == reference } }
    }

    private fun hasSendBlock() = draftSource?.let { activity.draftStore.id(it) in blockedSends } == true

    /**
     * No answer yet, either moments after this Send or before the first check on this screen.
     * It still blocks another Send, but it is not a result the operator has to act on.
     */
    private fun awaitingFirstAnswer(action: PendingPhoneAction): Boolean {
        if (action.action != 3) return false
        val record = reconciliation.evidence[action.operationId]
            ?: return !reconciliation.reconciliationLoaded || reconciliation.settling(action.operationId)
        return record.state == PhoneActionState.UNKNOWN && record.acceptedEvidence.isEmpty() &&
            record.dispatchedEvidence.isEmpty() && reconciliation.settling(action.operationId)
    }

    /** Normal progress of a direct Send in a live Session. The conversation shows it, so it needs no card. */
    private fun progressesNormally(reference: PhoneSubmittedDraft, related: List<PendingPhoneAction>): Boolean {
        val page = sessionScreen.sessionPage ?: return false
        if (showingDrafts || offline.showingOffline || page.status != "ready" && page.status !in WORKING_SESSION_STATES ||
            page.queue?.uncertain == true) return false
        val actions = related.filter { it.draft == reference }
        if (actions.isEmpty()) return postingSend && activity.busy
        val action = actions.singleOrNull()?.takeIf { it.action == 3 } ?: return false
        return checkingSend?.first?.operationId == action.operationId || awaitingFirstAnswer(action) ||
            reconciliation.evidence[action.operationId]?.state in
            setOf(PhoneActionState.ACCEPTED, PhoneActionState.QUEUED, PhoneActionState.DISPATCHED)
    }

    private fun previousSendBlockReason(related: List<PendingPhoneAction>): Int? {
        val waiting = related.filter(::awaitingFirstAnswer)
        val states = (related - waiting.toSet()).map { reconciliation.evidence[it.operationId]?.state }
        return when {
            checkingSend != null || postingSend && activity.busy && untrackedSubmissions(related).isNotEmpty() -> R.string.phone_send_sending
            activity.busy && untrackedSubmissions(related).isNotEmpty() -> R.string.phone_send_wait
            hasSendBlock() || untrackedSubmissions(related).isNotEmpty() || states.any { it == null || it == PhoneActionState.UNKNOWN } ||
                uncertainReservationActions(related).isNotEmpty() ->
                R.string.phone_send_blocked_unknown
            PhoneActionState.DETAILS_REMOVED in states -> R.string.phone_send_history_missing
            PhoneActionState.REJECTED in states -> R.string.phone_send_rejected
            related.any(::requiresSendReview) -> R.string.phone_send_review
            waiting.any { reconciliation.settling(it.operationId) } -> R.string.phone_send_sending
            waiting.isNotEmpty() -> R.string.phone_send_wait
            else -> null
        }
    }

    /** A matching payload alone can block Send across Sessions. Describe only the exact Session last read. */
    fun previousSendSessionStatus(action: PendingPhoneAction): Int? {
        val page = sessionScreen.sessionPage ?: return null
        if (offline.showingOffline || !matchesSelectedSession(action) ||
            page.controllerId != action.controllerId || page.subjectId != action.subjectId) return null
        return when (page.status) {
            "error" -> R.string.phone_previous_send_ended
            "ready", in WORKING_SESSION_STATES -> R.string.phone_previous_send_live
            else -> null
        }
    }

    /** Select only blocking identities and their exact linked replacement substeps. */
    private fun checkPreviousSend() {
        if (!checkPreviousSendButton.isEnabled || !checkPreviousSendButton.isShown) return
        val current = authority.period ?: return
        val source = draftSource
        val target = sessionScreen.target
        val related = relatedPendingActions()
        if (previousSendBlockReason(related) == null) return
        val affected = related.filter {
            reconciliation.evidence[it.operationId]?.state !in KNOWN_SEND_STATES || requiresSendReview(it)
        }.toSet() + uncertainReservationActions(related)
        fun linked(start: PendingPhoneAction, dispatch: PendingPhoneAction): Boolean =
            start.action == 10 && dispatch.action == 11 && start.receiverIdentity == dispatch.receiverIdentity &&
                start.controllerId == dispatch.controllerId && start.subjectId == dispatch.subjectId && start.periodId == dispatch.periodId &&
                (reconciliation.evidence[dispatch.operationId]?.replacement?.originalOperationId?.let { it == start.operationId }
                    ?: (start.draft != null && start.draft == dispatch.draft))
        val exact = related.filter { candidate ->
            candidate in affected || affected.any { linked(candidate, it) || linked(it, candidate) }
        }
        activity.withNetwork {
            if (activity.foreground && !activity.busy && authority.period === current &&
                draftSource == source && sessionScreen.target == target) {
                val untracked = untrackedSubmissions(related)
                val copies = (exact.mapNotNull { it.draft } + untracked).distinct().mapNotNull(submissions::get)
                actionHistory.openPreviousSend(exact, copies, hasSendBlock() || untracked.isNotEmpty())
            }
        }
    }

    /**
     * A completed Send whose exact saved copy has left this phone cannot be what is in the
     * box: the operator wrote the same words again, such as a second "yes". Without a
     * saved copy to compare, or while one is still here, equal text stays a duplicate.
     */
    private fun deliveredBeforeThisText(action: PendingPhoneAction): Boolean {
        val sent = action.draft ?: return false
        if (reconciliation.evidence[action.operationId]?.state != PhoneActionState.COMPLETED) return false
        return sent !in submissions && sent.id !in failedDraftCleanup && sent.revision !in loadedRevisions.values
    }

    /** An allowed repeat still says so, in case the operator missed the first result. */
    private fun repeatsCompletedSend(related: List<PendingPhoneAction>): Boolean {
        val digest = sendDigest() ?: return false
        return related.any { it.action == 3 && it.payloadHash == digest && matchesSelectedSession(it) && deliveredBeforeThisText(it) }
    }

    /** The signed revision predates this admission. It cannot identify the new turn. */
    fun awaitingWorkPage(page: PhoneControlReply.SessionPage): Boolean =
        page.status == "ready" && reconciliation.pendingActions.any {
            it.action == 3 && matchesSelectedSession(it) && it.expectedRevision >= page.revision &&
                reconciliation.evidence[it.operationId]?.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.DISPATCHED)
        }

    /** Shared composer guards, then independent ordinary and reserved admission choices. */
    private fun sendChoices(related: List<PendingPhoneAction> = relatedPendingActions(),
        evidenceBlock: Int? = previousSendBlockReason(related)): PhoneSendChoices {
        val source = draftSource
        val currentDraftKey = source?.let { it.receiver to it.target }
        val snapshot = source?.let(::editorSnapshot)
        val saved = snapshot != null && reviewedVersion(snapshot) != null
        val digest = sendDigest()
        val acceptedDraft = related.any { it.action == 3 && reconciliation.evidence[it.operationId]?.state in ACCEPTED_SEND_STATES &&
            reconciliation.evidence[it.operationId]?.state != PhoneActionState.QUEUED && it.payloadHash == digest &&
            !deliveredBeforeThisText(it) }

        val page = sessionScreen.sessionPage
        val reservation = page?.queue?.replacement
        val replacement = latestReplacement(related)
        val record = replacement?.let { reconciliation.evidence[it.operationId] }
        val original = replacement?.let { selected ->
            if (selected.action == 10) selected else related.firstOrNull {
                it.action == 10 && it.operationId == record?.replacement?.originalOperationId &&
                    it.receiverIdentity == selected.receiverIdentity && it.controllerId == selected.controllerId &&
                    it.subjectId == selected.subjectId
            }
        }
        val tracksSubmitted = replacement?.action == 11 && record?.state in ACCEPTED_SEND_STATES ||
            replacement?.action == 10 && (record?.state == PhoneActionState.ACCEPTED ||
                stopControls.replacementOperationId == replacement.operationId ||
                reservation != null && reservation.phoneOperationId == replacement.operationId && reservation.status != "unsent")
        val draftMatchesReplacement = if (tracksSubmitted) matchesReplacementDraft(original, record?.replacement?.targetTurnId) else null
        val onlineReceiver = authority.period?.grant?.receiverIdentity
        val wrongTarget = draftTarget != null && destinationDraft != draftSource &&
            (draftTarget != sessionScreen.target || (onlineReceiver != null && draftReceiver != onlineReceiver))
        val working = page?.status in WORKING_SESSION_STATES
        val awaitingPage = page != null && awaitingWorkPage(page)
        val busy = page != null && (working || awaitingPage || stopControls.replacementPending)
        val liveTarget = sessionScreen.target != null &&
            (page?.status == "ready" || working) &&
            !offline.showingOffline && !actionHistory.showingActionHistory && !showingDrafts &&
            !sessionSelection.showingSelection && !voice.showingVoice
        val duplicate = acceptedDraft || draftMatchesReplacement == true &&
            (replacement?.action != 11 || !deliveredBeforeThisText(replacement))
        val sourceId = source?.let { activity.draftStore.id(it) }
        val common = when {
            evidenceBlock != null -> evidenceBlock
            draftKey?.isAvailable() != true || !draftsReady -> if (localData.loadingLocalData) R.string.phone_draft_loading else R.string.phone_draft_unavailable
            sendNotice == R.string.phone_draft_limit -> R.string.phone_draft_limit
            draftSaveNotice != null -> requireNotNull(draftSaveNotice)
            currentDraftKey != null && currentDraftKey in drafts && !saved -> R.string.phone_draft_save_failed
            settingControls.settingBlocked() -> settingControls.settingStatus()
            page?.operateSessions == false -> R.string.phone_session_read_only
            wrongTarget -> R.string.phone_send_other_session
            sendInput.text.isEmpty() && sourceId in failedDraftCleanup -> R.string.phone_draft_cleanup_failed
            !offline.showingOffline && page?.status == "error" -> R.string.phone_send_session_not_live
            sendInput.text.isEmpty() -> R.string.phone_send_empty
            duplicate -> R.string.phone_send_duplicate
            !activity.foreground || !activity.deviceUsable() || authority.period?.isActive(SystemClock.elapsedRealtime()) != true || !liveTarget ->
                R.string.phone_send_live_required
            activity.busy || !reconciliation.reconciliationLoaded -> R.string.phone_send_wait
            savingDraft || dirtyDrafts.isNotEmpty() -> R.string.phone_draft_saving
            !saved -> R.string.phone_draft_save_failed
            digest == null -> R.string.phone_send_invalid
            // Idle Send retains its existing receiver-support refusal path. In
            // the busy chooser a known lack of support blocks both choices.
            busy && !authority.canRequestSessionActions -> R.string.phone_unsupported
            busy && !reconciliation.answerStorageAvailable -> R.string.phone_send_storage_unavailable
            else -> null
        }
        val queue = page?.queue
        val ordinary = common ?: when {
            busy && queue?.uncertain == true -> R.string.phone_queue_uncertain
            queue != null && queue.entries.size >= 20 && (busy || !queue.uncertain) -> R.string.phone_send_queue_full
            // The native owner may authorize a distinct idle Send during
            // recovery review; the projection does not expose that proof.
            else -> null
        }
        val interrupt = common ?: if (busy && snapshot != null)
            stopControls.replacementBlockReason(page, draftSendText(snapshot)) else R.string.phone_stop_and_send_unavailable
        return PhoneSendChoices(busy, ordinary, interrupt, awaitingPage)
    }

    private fun submissionStatus(reference: PhoneSubmittedDraft, related: List<PendingPhoneAction>): Int {
        val actions = related.filter { it.draft == reference }
        val original = actions.firstOrNull { it.action == 10 }
        val dispatch = actions.firstOrNull {
            it.action == 11 && original != null && it.receiverIdentity == original.receiverIdentity &&
                it.controllerId == original.controllerId && it.subjectId == original.subjectId && it.periodId == original.periodId &&
                reconciliation.evidence[it.operationId]?.replacement?.originalOperationId.let { link ->
                    link == null || link == original.operationId
                }
        }
        val action = dispatch ?: original ?: actions.firstOrNull { it.action == 3 }
        val record = action?.let { reconciliation.evidence[it.operationId] }
        val reservation = sessionScreen.sessionPage?.queue?.replacement?.takeIf {
            original != null && it.phoneOperationId == original.operationId &&
                sessionScreen.target == PhoneControlTarget(original.controllerId, original.subjectId) &&
                authority.period?.grant?.receiverIdentity == original.receiverIdentity
        }
        return when (record?.state) {
            PhoneActionState.COMPLETED -> if (action.action != 10) R.string.phone_submission_completed
                else when (reservation?.status) {
                    "unsent" -> R.string.phone_submission_not_sent
                    "acknowledged" -> R.string.phone_submission_stopped
                    else -> R.string.phone_submission_stopped_unknown
                }
            PhoneActionState.ACCEPTED -> if (action.action == 10) {
                when {
                    reservation?.status == "unsent" -> R.string.phone_submission_not_sent
                    reservation?.status == "acknowledged" -> R.string.phone_submission_stopped
                    reservation?.status == "uncertain" -> R.string.phone_submission_stop_unknown
                    reservation?.status == "cancelling" || stopControls.replacementOperationId == original?.operationId -> R.string.phone_submission_stopping
                    else -> R.string.phone_submission_stop_unknown
                }
            } else R.string.phone_submission_accepted
            PhoneActionState.QUEUED -> R.string.phone_submission_queued
            PhoneActionState.DISPATCHED -> if (reservation?.status == "uncertain") R.string.phone_submission_sent_unknown
                else R.string.phone_submission_sent
            PhoneActionState.INTERRUPTED -> R.string.phone_send_interrupted
            PhoneActionState.REMOVED -> R.string.phone_submission_removed
            PhoneActionState.REJECTED -> R.string.phone_submission_rejected
            PhoneActionState.FENCED_NO_EFFECT -> R.string.phone_submission_fenced
            PhoneActionState.DETAILS_REMOVED -> R.string.phone_submission_history_missing
            else -> when {
                action?.action != 10 && record?.dispatchedEvidence?.isNotEmpty() == true -> R.string.phone_submission_sent_unknown
                record?.acceptedEvidence?.isNotEmpty() == true -> if (action.action == 10) R.string.phone_submission_stop_unknown
                    else R.string.phone_submission_accepted_unknown
                checkingSend?.first?.draft == reference || activity.busy && action == null -> R.string.phone_send_wait
                else -> R.string.phone_submission_unknown
            }
        }
    }

    private fun clearSubmittedViews() {
        submittedViews.values.forEach { it.body.text = "" }
        submittedViews.clear()
        submittedPanel.removeAllViews()
    }

    private fun renderSubmittedCards(show: Boolean, related: List<PendingPhoneAction>, key: Pair<String, PhoneControlTarget>?) {
        val visible = if (show) submissions.filter { (reference, draft) ->
            draft.source.receiver to draft.source.target == key && !progressesNormally(reference, related)
        } else emptyMap()
        val spacing = (8 * activity.resources.displayMetrics.density).toInt()
        if (submittedViews.keys.toList() != visible.keys.toList()) {
            clearSubmittedViews()
            for ((reference, draft) in visible) {
                val direct = related.any { it.draft == reference && it.action == 3 }
                val card = LinearLayout(activity).apply {
                    orientation = LinearLayout.VERTICAL
                    setPadding(spacing, spacing, spacing, spacing)
                    background = shape(PALE, 20)
                }
                submittedPanel.addView(card, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = spacing })
                card.addView(TextView(activity).apply {
                    if (direct) {
                        label(16, true, MUTED)
                        pad(8, 8)
                    }
                    setText(R.string.phone_submission_heading)
                    setTypeface(typeface, Typeface.BOLD)
                    isAccessibilityHeading = true
                })
                val status = TextView(activity).apply {
                    accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
                }
                card.addView(status)
                val guidance = TextView(activity).apply { setTypeface(typeface, Typeface.BOLD) }
                card.addView(guidance)
                val body = TextView(activity).apply {
                    if (direct) {
                        label(18)
                        pad(8, 14)
                    }
                    text = requireNotNull(draft.submitted).text
                    isSaveEnabled = false
                    setTextIsSelectable(true)
                }
                card.addView(body)
                val history = Button(activity).apply {
                    setText(R.string.phone_submission_history)
                    isAllCaps = false
                    minHeight = checkPreviousSendButton.minHeight
                    setOnClickListener { checkPreviousSend() }
                }
                card.addView(history)
                val putBack = Button(activity).apply {
                    setText(R.string.phone_submission_put_back)
                    isAllCaps = false
                    minHeight = (48 * activity.resources.displayMetrics.density).toInt()
                    setOnClickListener { putBackInBox(reference) }
                }
                if (direct) putBack.pill()
                card.addView(putBack)
                val notice = TextView(activity).apply { setText(R.string.phone_submission_box_not_empty) }
                card.addView(notice)
                val discardNotice = TextView(activity).apply { setText(R.string.phone_submission_untracked) }
                card.addView(discardNotice)
                val discard = Button(activity).apply {
                    setText(R.string.phone_submission_discard)
                    isAllCaps = false
                    minHeight = (48 * activity.resources.displayMetrics.density).toInt()
                    setOnClickListener { confirmDiscardSubmission(reference) }
                }
                if (direct) discard.pill(outline = true)
                card.addView(discard, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT).apply { if (direct) topMargin = spacing })
                submittedViews[reference] = SubmittedViews(status, body, guidance, history, putBack, discard, notice, discardNotice)
            }
        }
        val empty = sendInput.text.isEmpty() && draftContexts[key].orEmpty().isEmpty()
        // A card shortcut must never open a group of affected instructions.
        val missing = related.singleOrNull()?.takeIf {
            checkingSend == null && reconciliation.evidence[it.operationId] == null && untrackedSubmissions(related).isEmpty()
        }
        val card = missing?.draft?.let(submittedViews::get)
        if (card != null) {
            val session = previousSendSessionStatus(missing)
            val step = activity.getString(R.string.phone_submission_check_delivery)
            val guidance = if (session == null) step else
                activity.getString(R.string.phone_status_with_notice, step, activity.getString(session))
            if (card.guidance.text.toString() != guidance) {
                val firstNotice = card.guidance.text.isEmpty()
                card.guidance.text = guidance
                // The pinned editor no longer scrolls the conversation to a new delivery warning.
                if (firstNotice && sendInput.hasFocus()) activity.scroll.doOnNextLayout {
                    if (activity.foreground && activity.deviceUsable() && card.guidance.isShown) {
                        val bounds = android.graphics.Rect()
                        card.guidance.getDrawingRect(bounds)
                        activity.scroll.offsetDescendantRectToMyCoords(card.guidance, bounds)
                        activity.scroll.scrollTo(0, bounds.top)
                    }
                }
            }
        }
        for ((reference, views) in submittedViews) {
            views.guidance.visibility = if (views === card) View.VISIBLE else View.GONE
            views.history.visibility = views.guidance.visibility
            views.history.isEnabled = checkPreviousSendButton.isEnabled
            val status = submissionStatus(reference, related)
            val interrupted = status == R.string.phone_send_interrupted
            val uncertain = related.any { it.draft == reference && it.action == 3 && reconciliation.evidence[it.operationId]?.state == PhoneActionState.UNKNOWN }
            val message = activity.getString(status)
            if (related.any { it.draft == reference && it.action == 3 }) {
                views.status.label(16, true, if (uncertain || interrupted) 0xAD061A else INK)
                views.status.pad(8, 8)
            }
            views.status.background = if (uncertain || interrupted) views.status.shape(0xFFDDDD, 14) else null
            if (uncertain || interrupted) {
                views.guidance.visibility = View.VISIBLE
                views.guidance.label(16)
                views.guidance.pad(8, 6)
                views.guidance.setText(when (status) {
                    R.string.phone_send_interrupted -> R.string.phone_send_again_review
                    R.string.phone_submission_sent_unknown -> R.string.phone_send_check_changes
                    else -> R.string.phone_send_still_possible
                })
            }
            views.copy.setText(if (interrupted) R.string.phone_send_again else R.string.phone_submission_put_back)
            views.discard.removalLabel(activity.localData.removingSubmission == reference,
                if (interrupted) R.string.phone_drop_send else R.string.phone_submission_discard)
            if (views.status.text.toString() != message) views.status.text = message
            val reviewing = interrupted && key != null && visible[reference]?.let { matchesDraft(key, it) } == true
            views.copy.visibility = if (reviewing) View.GONE else sendInput.visibility
            views.copy.isEnabled = empty && sendInput.isEnabled && !activity.busy && writesSettled
            views.copyNotice.visibility = if (empty || reviewing) View.GONE else View.VISIBLE
            val failed = activity.localData.failedRemoval == reference
            views.discardNotice.accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
            views.discardNotice.setText(if (failed) R.string.phone_submission_discard_unavailable else R.string.phone_submission_untracked)
            views.discardNotice.visibility = if (failed || missingIdentity(reference, related)) View.VISIBLE else View.GONE
            views.discard.isEnabled = !activity.busy && writesSettled
        }
    }

    private fun missingIdentity(reference: PhoneSubmittedDraft, related: List<PendingPhoneAction>) =
        !reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable || related.none { it.draft == reference }

    private fun putBackInBox(reference: PhoneSubmittedDraft) {
        val draft = submissions[reference] ?: return
        val key = draft.source.receiver to draft.source.target
        if (!activity.foreground || !activity.deviceUsable() || !sendInput.isEnabled || activity.busy || !writesSettled ||
            key != (draftReceiver to draftTarget) || sendInput.text.isNotEmpty() || draftContexts[key].orEmpty().isNotEmpty()) return
        // Copy locally, preserving the original outcome and any pending action identity.
        draftSources[key] = draft.source
        drafts[key] = draft.text
        draftContexts[key] = draft.context
        changingDraft = true
        sendInput.setText(draft.text)
        changingDraft = false
        queueDraftSave(key)
        activity.render()
    }

    private fun confirmDiscardSubmission(reference: PhoneSubmittedDraft) {
        val local = draftKey ?: return
        if (reference !in submissions || submittedViews[reference]?.discard?.isEnabled != true || activity.busy || !writesSettled) return
        val related = relatedPendingActions()
        val missing = missingIdentity(reference, related)
        val interrupted = submissionStatus(reference, related) == R.string.phone_send_interrupted
        val title = if (interrupted) R.string.phone_drop_send else R.string.phone_submission_discard
        val dialog = AlertDialog.Builder(activity).setTitle(title)
            .setMessage(when {
                missing -> R.string.phone_submission_untracked
                interrupted -> R.string.phone_drop_send_warning
                else -> R.string.phone_submission_discard_warning
            })
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(title) { _, _ ->
                if (reference !in submissions || !writesSettled) return@setPositiveButton
                activity.localData.removeSubmission(reference, local, allowUntracked = missing) { blocked ->
                    if (blocked) blockedSends.add(reference.id)
                    submissions.remove(reference)
                }
            }.create()
        activity.showReview(dialog)
    }

    fun installDrafts(data: LocalDraftData) {
        draftKey = data.key
        activity.textDrafts.install(data.listing)
        drafts.clear()
        draftSources.clear()
        draftContexts.clear()
        savedDrafts.clear()
        for (draft in data.listing.drafts.filter { it.editor == null }) {
            val key = draft.source.receiver to draft.source.target
            drafts[key] = draft.text
            draftSources[key] = draft.source
            draftContexts[key] = draft.context
            savedDrafts[key] = draft
        }
        blockedSends.clear()
        submissions.clear()
        loadedRevisions.clear()
        loadedRevisions.putAll(data.listing.revisions)
        blockedSends.addAll(data.listing.blockedSends)
        submissions.putAll(data.listing.submissions.filterValues { it.editor == null })
        draftsReady = true
        draftsDamaged = data.listing.damaged.isNotEmpty()
        draftTarget = null
        draftReceiver = null
        if (activity.sealedDraftSaveFailed.getAndSet(false)) {
            draftSaveNotice = R.string.phone_draft_save_failed
        }
    }

    private fun queueDraftSave(key: Pair<String, PhoneControlTarget>) {
        draftMutation.incrementAndGet()
        val source = draftSources[key] ?: return
        dirtyDrafts[key] = PhoneDraft(source, drafts[key].orEmpty(), draftContexts[key].orEmpty().toList())
        draftSaveNotice = R.string.phone_draft_saving
        saveNextDraft()
    }

    private fun saveNextDraft() {
        if (savingDraft || dirtyDrafts.isEmpty()) return
        val current = draftKey ?: return
        val item = dirtyDrafts.entries.first()
        val key = item.key
        val request = AtomicReference<PhoneDraft?>(item.value)
        val published = AtomicBoolean()
        dirtyDrafts.remove(key)
        pendingDraftSave = request
        pendingDraftPublished = published
        savingDraft = true
        val token = draftGeneration.get()
        activity.networkExecutor.execute {
            val snapshot = request.get() ?: return@execute
            val result = offlineResult {
                val secret = current.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                PhoneControlResult.Value(activity.draftStore.save(snapshot, secret) {
                    request.get() != null && draftGeneration.get() == token && current.isAvailable()
                })
            }
            published.set(result is PhoneControlResult.Value && result.value == PhoneDraftSave.SAVED)
            activity.runOnUiThread {
                if (draftGeneration.get() != token || draftKey !== current || activity.isDestroyed || activity.isFinishing) {
                    request.set(null)
                    return@runOnUiThread
                }
                if (!activity.deviceUsable()) {
                    activity.suspendScreen()
                    return@runOnUiThread
                }
                if (!current.isAvailable()) {
                    activity.lockWorkspace()
                    return@runOnUiThread
                }
                val completed = request.getAndSet(null) ?: return@runOnUiThread
                pendingDraftSave = null
                pendingDraftPublished = null
                savingDraft = false
                draftSaveNotice = if (result is PhoneControlResult.Value && result.value == PhoneDraftSave.SAVED) {
                    savedDrafts[key] = completed
                    loadedRevisions.remove(activity.draftStore.id(completed.source))
                    if (dirtyDrafts.isEmpty()) null else R.string.phone_draft_saving
                } else if (result is PhoneControlResult.Value && result.value in setOf(PhoneDraftSave.BYTE_LIMIT, PhoneDraftSave.COUNT_LIMIT)) {
                    if (dirtyDrafts[key] == null && drafts[key] == completed.text && draftContexts[key].orEmpty() == completed.context) {
                        val previous = savedDrafts[key]
                        if (previous == null) {
                            drafts.remove(key)
                            draftSources.remove(key)
                            draftContexts.remove(key)
                        } else {
                            drafts[key] = previous.text
                            draftContexts[key] = previous.context
                        }
                        if (draftReceiver == key.first && draftTarget == key.second) {
                            changingDraft = true
                            sendInput.setText(previous?.text.orEmpty())
                            changingDraft = false
                        }
                    }
                    R.string.phone_draft_limit
                } else R.string.phone_draft_save_failed
                saveNextDraft()
                if (activity.foreground) activity.render(preserveStatus = true)
            }
        }
    }

    /**
     * Seal the latest edit for each dirty composer before clearing its views and local key.
     * The shared executor publishes only ciphertext, in front of any subsequent unlock/load.
     */
    fun sealPendingDrafts() {
        val current = draftKey ?: return
        draftGeneration.incrementAndGet()
        draftMutation.incrementAndGet()
        val inFlight = pendingDraftSave?.get()
        val inFlightKey = inFlight?.source?.let { it.receiver to it.target }
        val published = pendingDraftPublished
        val unsaved = linkedMapOf<Pair<String, PhoneControlTarget>, PhoneDraft>()
        if (inFlight != null && inFlightKey != null) unsaved[inFlightKey] = inFlight
        for ((key, text) in drafts) {
            val source = draftSources[key] ?: continue
            val snapshot = PhoneDraft(source, text, draftContexts[key].orEmpty())
            if (snapshot != savedDrafts[key]) unsaved[key] = snapshot
        }
        unsaved.putAll(dirtyDrafts)
        discardingDraft?.let(unsaved::remove)
        val onlyInFlight = inFlightKey != null && inFlightKey !in dirtyDrafts && unsaved[inFlightKey] == inFlight
        val snapshots = unsaved.values.toList()
        val writes = current.sealDraftsAndClose(activity.draftStore, snapshots)
        // Never capture snapshots or the key in the executor: all of the queued data is sealed.
        val skipIndex = if (onlyInFlight) unsaved.keys.indexOf(inFlightKey) else -1
        if (writes.isEmpty()) return
        activity.networkExecutor.execute {
            for ((index, write) in writes.withIndex()) {
                if (index == skipIndex && published?.get() == true) continue
                val result = if (write == null) null else offlineResult {
                    PhoneControlResult.Value(activity.draftStore.saveSealed(write))
                }
                if (result !is PhoneControlResult.Value || result.value != PhoneDraftSave.SAVED) activity.sealedDraftSaveFailed.set(true)
            }
        }
    }

    fun rememberForUnlock() {
        if (showingDrafts && lockedDraft == null) {
            lockedDraft = LockedDraft(selectedDraft?.let { it.receiver to it.target })
        }
    }

    fun forgetUnlockPosition() {
        lockedDraft = null
    }

    fun restoreAfterUnlock() {
        val position = lockedDraft ?: return
        if (!activity.foreground || !activity.deviceUsable() || !localData.localLoadAttempted) return
        if (position.identity != null && !draftsReady) return
        forgetUnlockPosition()
        val source = position.identity?.let { draftSources[it] ?: submissions.values.firstOrNull { draft ->
            draft.source.receiver to draft.source.target == it
        }?.source }
        activity.saved.show(restoring = true, reopen = source)
    }

    fun openDraftList() {
        destinationDraft = null
        showingDrafts = true
        selectedDraft = null
    }

    fun refreshDraftRows() {
        activity.saved.refreshList()
    }

    fun addDraftContext(source: PhoneOfflineSource, page: PhoneControlReply.SessionPage, entry: PhoneControlEntry) {
        if (entry is PhoneControlEntry.Thinking) return
        val receiver = draftReceiver ?: return
        val target = draftTarget ?: return
        val draft = draftSource ?: return
        val key = receiver to target
        if (discardingDraft == key) return
        if (key !in drafts && drafts.size >= MAX_DRAFTS) {
            sendNotice = R.string.phone_draft_limit
            activity.render()
            return
        }
        draftSources[key] = draft
        drafts.putIfAbsent(key, "")
        val selectedPage = page.offlineCopy().copy(entries = listOf(entry), nextBefore = 0, exchangeUser = null)
        draftContexts[key] = draftContexts[key].orEmpty() + PhoneDraftSelection(source, selectedPage)
        draftContextOffset = ((draftContexts[key].orEmpty().size - 1) / DRAFT_CONTEXT_PAGE_SIZE) * DRAFT_CONTEXT_PAGE_SIZE
        queueDraftSave(key)
        activity.render()
    }

    private fun renderDraftContext(key: Pair<String, PhoneControlTarget>?) {
        if (key == null) {
            displayedContext = null
            draftContextView.removeAllViews()
            return
        }
        val selections = draftContexts[key].orEmpty()
        val lastOffset = ((selections.size - 1).coerceAtLeast(0) / DRAFT_CONTEXT_PAGE_SIZE) * DRAFT_CONTEXT_PAGE_SIZE
        draftContextOffset = minOf(draftContextOffset, lastOffset)
        val detached = offline.showingOffline || showingDrafts || authority.period == null ||
            sessionScreen.sessionPage == null || destinationDraft != null
        val context = DisplayedContext(key, selections, draftContextOffset, detached, discardingDraft == key)
        if (displayedContext == context) return
        displayedContext = context
        draftContextView.removeAllViews()
        if (detached && (!showingDrafts || selections.isNotEmpty())) draftContextView.addView(TextView(activity).apply { text = activity.getString(R.string.phone_draft_detached) })
        if (detached && !showingDrafts || selections.isNotEmpty()) draftContextView.addView(TextView(activity).apply { setText(R.string.phone_offline_copy_notice) })
        val end = minOf(draftContextOffset + DRAFT_CONTEXT_PAGE_SIZE, selections.size)
        if (selections.isNotEmpty()) draftContextView.addView(TextView(activity).apply {
            text = activity.getString(R.string.phone_draft_context_range, draftContextOffset + 1, end, selections.size)
        })
        for (index in draftContextOffset until end) {
            val selected = selections[index]
            draftContextView.addView(TextView(activity).apply {
                text = draftContextText(selected)
                setTextIsSelectable(true)
            })
            draftContextView.addView(Button(activity).apply {
                text = activity.getString(R.string.phone_draft_remove_context)
                isEnabled = !context.discarding
                setOnClickListener {
                    draftContexts[key] = draftContexts[key].orEmpty().filterIndexed { number, _ -> number != index }
                    if (draftContextOffset >= draftContexts[key].orEmpty().size && draftContextOffset > 0) draftContextOffset -= DRAFT_CONTEXT_PAGE_SIZE
                    queueDraftSave(key)
                    activity.render()
                }
            })
        }
        if (draftContextOffset > 0) draftContextView.addView(Button(activity).apply {
            text = activity.getString(R.string.phone_draft_context_previous)
            setOnClickListener { draftContextOffset -= DRAFT_CONTEXT_PAGE_SIZE; activity.render() }
        })
        if (end < selections.size) draftContextView.addView(Button(activity).apply {
            text = activity.getString(R.string.phone_draft_context_next)
            setOnClickListener { draftContextOffset += DRAFT_CONTEXT_PAGE_SIZE; activity.render() }
        })
    }

    private fun draftContextText(selected: PhoneDraftSelection): String {
        val entry = selected.page.entries.single()
        val content = when (entry) {
            is PhoneControlEntry.Thinking -> error("Thinking cannot be draft context")
            is PhoneControlEntry.Message -> entry.text
            is PhoneControlEntry.Tool -> "${entry.title}\n${entry.status}\n${entry.content}"
            is PhoneControlEntry.Plan -> entry.text
            is PhoneControlEntry.Question -> entry.question + "\n" + entry.options.joinToString("\n") { "${it.label} ${it.description} ${it.preview}" }
        }
        return activity.getString(R.string.phone_draft_context, selected.source.name, selected.source.receiver,
            selected.source.target.controllerId, selected.source.target.subjectId, selected.page.revision,
            if (entry.truncated) "$content\n${activity.getString(R.string.phone_truncated)}" else content)
    }

    private fun draftSendText(draft: PhoneDraft): String =
        if (draft.context.isEmpty()) draft.text else draft.text + "\n\n" + draft.context.joinToString("\n\n", transform = ::draftContextText)

    private fun confirmDiscardDraft() {
        if (voice.recording || voice.voicePreparing || voice.voiceSaving) return
        val source = draftSource ?: return
        val current = draftKey ?: return
        val key = source.receiver to source.target
        val dialog = AlertDialog.Builder(activity).setTitle(R.string.phone_draft_discard_title).setMessage(R.string.phone_draft_discard_warning)
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_draft_discard) { _, _ ->
                if (activity.busy || !activity.foreground || draftSource != source || draftKey !== current ||
                    !current.isAvailable() || voice.recording || voice.voicePreparing || voice.voiceSaving) return@setPositiveButton
                draftMutation.incrementAndGet()
                dirtyDrafts.remove(key)
                // A queued save must not recreate this edit. A write past its last
                // validity check still holds the store lock and finishes before discard.
                val pending = pendingDraftSave?.get()
                if (pending != null && (pending.source.receiver to pending.source.target) == key) {
                    pendingDraftSave?.set(null)
                    pendingDraftSave = null
                    pendingDraftPublished = null
                    savingDraft = false
                    saveNextDraft()
                }
                discardingDraft = key
                val id = activity.draftStore.id(source)
                authority.task({ active ->
                    (activity.application as CaptureApplication).withDrafts(listOf(id)) {
                        offlineResult {
                            val secret = current.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                            val valid = { active() && activity.foreground && current.isAvailable() }
                            if (!activity.voiceStore.requestCancellationForDraft(source, valid) ||
                                !activity.draftStore.discard(id, secret, valid))
                                return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                            PhoneControlResult.Value(Unit)
                        }
                    }
                }, {
                    discardingDraft = null
                    draftSaveNotice = R.string.saved_failed
                    if (activity.foreground) activity.render()
                }, local = true) { _, _ ->
                    activity.busy = false
                    discardingDraft = null
                    if (draftKey !== current || !current.isAvailable()) return@task
                    drafts.remove(key)
                    draftSources.remove(key)
                    draftContexts.remove(key)
                    savedDrafts.remove(key)
                    failedDraftCleanup.remove(activity.draftStore.id(source))
                    draftTarget = null
                    draftReceiver = null
                    draftSaveNotice = null
                    if (showingDrafts) activity.saved.show(afterRemoval = true) else activity.render()
                    voice.resumeVoiceJobs()
                }
            }.create()
        activity.showSecureDialog(dialog)
    }

    fun clearDrafts() {
        activity.textDrafts.clear()
        activity.dismissReview()
        voice.stopVoicePlayback()
        if (voice.recording) voice.stopVoice(false)
        voice.cancelVoicePreparation()
        activity.clearVoicePermission()
        localData.cancelLocalDataLoad()
        draftGeneration.incrementAndGet()
        draftMutation.incrementAndGet()
        draftKey?.close()
        draftKey = null
        draftsReady = false
        draftsDamaged = false
        savingDraft = false
        pendingDraftSave?.set(null)
        pendingDraftSave = null
        pendingDraftPublished = null
        discardingDraft = null
        dirtyDrafts.clear()
        drafts.clear()
        savedDrafts.clear()
        loadedRevisions.clear()
        blockedSends.clear()
        checkingSend = null
        postingSend = false
        submissions.clear()
        clearSubmittedViews()
        failedDraftCleanup.clear()
        draftSources.clear()
        draftContexts.clear()
        destinationDraft = null
        draftSource = null
        draftContextOffset = 0
        draftTarget = null
        draftReceiver = null
        selectedDraft = null
        showingDrafts = false
        voice.showingVoice = false
        voiceArchive.clearOnDraftLock()
        draftSaveNotice = null
        changingDraft = true
        sendInput.text.clear()
        changingDraft = false
        renderDraftContext(null)
    }

    fun selectDraft() {
        val current = authority.period
        val source = when {
            voice.showingVoice -> null
            showingDrafts -> selectedDraft
            offline.showingOffline -> offline.selectedOffline?.source
            sessionScreen.target != null && !actionHistory.showingActionHistory ->
                destinationDraft ?: (sessionScreen.selectedSource ?: draftSource)?.takeIf {
                    it.target == sessionScreen.target && (current == null || it.receiver == current.grant.receiverIdentity)
                } ?: current?.let {
                    PhoneOfflineSource(it.grant.receiverIdentity, requireNotNull(sessionScreen.target), activity.getString(R.string.phone_open_session), "", "")
                }
            else -> null
        }
        val selected = source?.target
        val receiver = source?.receiver
        draftSource = if (source == null) null else draftSources[source.receiver to source.target] ?: source
        if (draftTarget == selected && draftReceiver == receiver && (selected != null || sendInput.text.isEmpty())) return
        voice.clearIdleStatus()
        draftTarget = selected
        draftReceiver = receiver
        draftContextOffset = 0
        checkingSend = null
        sendNotice = null
        changingDraft = true
        sendInput.setText(if (selected != null && receiver != null) drafts[receiver to selected].orEmpty() else "")
        changingDraft = false
    }

    private fun sendDigest(): String? {
        val source = draftSource ?: return null
        return draftDigest(PhoneDraft(source, sendInput.text.toString(), draftContexts[source.receiver to source.target].orEmpty()))
    }

    fun draftDigest(draft: PhoneDraft): String? = try {
        if (draft.text.isEmpty()) null else phoneControlHex(
            MessageDigest.getInstance("SHA-256").digest(phoneControlSendPayload(draftSendText(draft))),
        )
    } catch (_: IllegalArgumentException) {
        null
    }

    /** Match visible text/context for presentation only; settlement uses the saved ciphertext revision. */
    private fun matchesReplacementDraft(original: PendingPhoneAction?, turn: String?): Boolean? {
        val source = draftSource ?: return null
        if (original == null || turn == null || (original.draft?.id != activity.draftStore.id(source) &&
                (original.receiverIdentity != source.receiver || original.controllerId != source.target.controllerId ||
                    original.subjectId != source.target.subjectId))) return null
        return try {
            val payload = phoneControlReplacementPayload(turn, draftSendText(editorSnapshot(source)))
            phoneControlHex(MessageDigest.getInstance("SHA-256").digest(payload)) == original.payloadHash
        } catch (_: IllegalArgumentException) {
            false
        }
    }

    fun relatedPendingActions(): List<PendingPhoneAction> {
        val selected = sessionScreen.target
        val receiver = authority.period?.grant?.receiverIdentity
        val source = draftSource
        val draftId = source?.let { activity.draftStore.id(it) }
        val digest = sendDigest()
        return reconciliation.pendingActions.filter {
            it.action in setOf(3, 10, 11) && ((draftId != null && it.draft?.id == draftId) ||
                (source != null && it.receiverIdentity == source.receiver && it.controllerId == source.target.controllerId &&
                    it.subjectId == source.target.subjectId) ||
                (selected != null && it.receiverIdentity == receiver && it.controllerId == selected.controllerId && it.subjectId == selected.subjectId) ||
                (it.action == 3 && digest != null && it.payloadHash == digest))
        }
    }

    /**
     * Called on the shared executor only after Act proof. Save a separate immutable
     * version before the client can reserve/transmit; never make a new action here.
     * A local refusal before reservation keeps the original editor.
     */
    fun submitReviewed(
        snapshot: PhoneDraft, text: String, local: PhoneLocalKey, mutation: Long, permitted: () -> Boolean,
        submit: (PhoneSubmittedDraft) -> PhoneControlResult<PhoneActionAttempt>,
    ): PhoneControlResult<PhoneActionAttempt> = activity.submitRetainedDraft(local, activity.draftStore.id(snapshot.source), prepare = { secret ->
        val retained = activity.draftStore.retainSubmission(snapshot, text, secret) {
            permitted() && local.isAvailable() && draftMutation.get() == mutation
        }
        if (retained == null) PhoneControlResult.Failure(
            if (draftMutation.get() != mutation) PhoneControlOutcome.STALE_SUBJECT else PhoneControlOutcome.UNAVAILABLE,
        ) else PhoneControlResult.Value(retained)
    }, onRetained = { reference, retained ->
        submissions[reference] = retained
        val key = snapshot.source.receiver to snapshot.source.target
        // A newer save (even with equal text), dirty edit or queued write
        // belongs to the new message, not this submitted version.
        if (savedDrafts[key] === snapshot) {
            savedDrafts.remove(key)
            if (matchesDraft(key, snapshot) && key !in dirtyDrafts &&
                pendingDraftSave?.get()?.source != snapshot.source) {
                drafts.remove(key)
                draftSources.remove(key)
                draftContexts.remove(key)
                if (draftReceiver == key.first && draftTarget == key.second) clearInput()
            }
        }
        draftMutation.incrementAndGet()
    }, submit = submit)

    private fun sendPrompt() {
        if (!sendButton.isEnabled) return
        val current = authority.period ?: return
        if (!current.isActive(SystemClock.elapsedRealtime())) {
            // Preserve the admission notice for a tap racing read-lease expiry.
            authority.withAct(current) {}
            return
        }
        val requested = sessionScreen.target ?: return
        val page = sessionScreen.sessionPage ?: return
        val source = draftSource ?: return
        val snapshot = reviewedVersion(editorSnapshot(source)) ?: return
        val choices = sendChoices()
        if (!choices.enabled) {
            activity.render()
            return
        }
        val review = PhoneSendReview(current, requested, page, snapshot, draftSendText(snapshot), mutationEpoch,
            sessionScreen.selectedSource, destinationDraft, choices)
        if (choices.awaitingPage) {
            refreshSendReview(review)
            return
        }
        if (choices.requiresChoice) {
            showBusySendReview(review)
            return
        }
        if (snapshot.context.isNotEmpty() || destinationDraft != null) {
            val dialog = AlertDialog.Builder(activity).setTitle(reviewTitle(review)).setMessage(review.text)
                .setNegativeButton(android.R.string.cancel, null)
                .setPositiveButton(R.string.phone_send) { _, _ -> chooseSend(review, interrupt = false) }.create()
            activity.showReview(dialog)
            return
        }
        chooseSend(review, interrupt = false)
    }

    /** A provisional review can only read. Never turn its tap into an idle Send. */
    private fun refreshSendReview(review: PhoneSendReview) {
        val content = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            pad(16, 8)
            addView(TextView(activity).apply { setText(R.string.phone_send_check_work) })
            for (label in listOf(R.string.phone_send_add_to_queue, R.string.phone_stop_and_send)) {
                addView(Button(activity).apply {
                    setText(label)
                    isEnabled = false
                })
            }
        }
        val waiting = AlertDialog.Builder(activity).setTitle(R.string.phone_send_busy_title)
            .setView(content).setNegativeButton(android.R.string.cancel, null).create()
        activity.showReview(waiting, waitingFor = review)
        sessionScreen.readTarget(interaction = false)
    }

    /** The immediate read can still be stale. Let the normal Session poll finish the check. */
    fun refreshWaitingReview(page: PhoneControlReply.SessionPage) {
        val review = activity.waitingReview ?: return
        val choices = sendChoices()
        if (choices.awaitingPage && page.operateSessions && authority.period === review.period &&
            sessionScreen.target == review.target && mutationEpoch == review.mutation) return
        activity.dismissReview()
        if (page.revision > review.page.revision && choices.requiresChoice && !choices.awaitingPage) {
            val fresh = review.copy(page = page, choices = choices)
            if (checkSendReview(fresh)) showBusySendReview(fresh)
        } else {
            noteSendOutcome(R.string.phone_send_review_changed)
            activity.render()
        }
    }

    private fun reviewTitle(review: PhoneSendReview): String {
        val target = review.target
        val name = review.destinationName(activity.getString(R.string.phone_open_session))
            ?: return activity.getString(R.string.phone_session_identity, target.controllerId, target.subjectId)
        return activity.getString(R.string.phone_send_review_title, name, target.controllerId, target.subjectId)
    }

    private fun showBusySendReview(review: PhoneSendReview) {
        val spacing = (16 * activity.resources.displayMetrics.density).toInt()
        val content = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(spacing, 0, spacing, 0)
        }
        fun line(parent: LinearLayout, value: String, heading: Boolean = false) {
            parent.addView(TextView(activity).apply {
                text = value
                if (heading) {
                    setTypeface(typeface, Typeface.BOLD)
                    isAccessibilityHeading = true
                }
                isSaveEnabled = false
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_YES
            })
        }
        // Keep the long, exact reviewed text scrollable without burying either choice.
        val instruction = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL }
        line(instruction, review.draft.text)
        val details = activity.addDetails(instruction)
        content.addView(ScrollView(activity).apply { addView(instruction) },
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        line(details, reviewTitle(review))
        val page = review.page
        line(details, activity.getString(R.string.phone_session_state, sessionScreen.liveState(page)))
        page.stopTurnId?.let { line(details, activity.getString(R.string.phone_send_review_turn, it)) }
        page.queue?.let { queue ->
            queue.active?.let {
                line(details, activity.getString(R.string.phone_send_review_active, it.entry.text))
                if (it.entry.truncated) line(details, activity.getString(R.string.phone_truncated))
            }
            queue.replacement?.let {
                if (it.targetTurnId != null && it.targetTurnId != page.stopTurnId)
                    line(details, activity.getString(R.string.phone_send_review_reserved_turn, it.targetTurnId))
                line(details, activity.getString(R.string.phone_send_review_pending, it.entry.text))
                if (it.entry.truncated) line(details, activity.getString(R.string.phone_truncated))
            }
            line(details, activity.getString(R.string.phone_send_review_waiting, queue.entries.size))
        }
        if (review.draft.context.isNotEmpty()) {
            line(details, activity.getString(R.string.phone_send_review_instruction))
            line(details, review.text)
        }
        val waiting = page.queue?.entries?.size ?: 0
        line(details, activity.getString(R.string.phone_send_add_to_queue), heading = true)
        val appendEffect = if (page.queue?.paused == true) R.string.phone_send_queue_paused_explanation
            else R.string.phone_send_queue_explanation
        line(details, activity.getString(review.choices.ordinaryBlocked ?: appendEffect))
        line(details, activity.getString(R.string.phone_stop_and_send), heading = true)
        val blocked = review.choices.interruptionBlocked
        if (blocked != null) {
            line(details, activity.getString(blocked))
            if (blocked == R.string.phone_stop_and_send_invalid)
                line(details, activity.getString(R.string.phone_stop_and_send_limit))
        } else {
            line(details, activity.getString(R.string.phone_stop_confirm_turn))
            line(details, activity.getString(R.string.phone_stop_recheck))
            line(details, activity.getString(R.string.phone_stop_next))
            line(details, if (waiting == 0) activity.getString(R.string.phone_stop_empty_queue)
                else activity.resources.getQuantityString(R.plurals.phone_stop_paused, waiting))
            line(details, activity.getString(R.string.phone_stop_changes))
        }
        val title = if (review.draft.context.isEmpty()) R.string.phone_send_busy_title else R.string.phone_send_busy_context_title
        val dialog = AlertDialog.Builder(activity).setTitle(title).setView(content)
            .setNegativeButton(android.R.string.cancel, null).create()
        fun choice(label: Int, explanation: String, reason: Int?, interrupt: Boolean) {
            line(content, reason?.let(activity::getString) ?: explanation)
            content.addView(Button(activity).apply {
                setText(label)
                isAllCaps = false
                minHeight = (48 * activity.resources.displayMetrics.density).toInt()
                isEnabled = reason == null
                setOnClickListener {
                    if (reason == null && dialog.isShowing) {
                        dialog.dismiss()
                        chooseSend(review, interrupt)
                    }
                }
            })
        }
        val queueSummary = when {
            page.queue?.paused == true -> activity.getString(R.string.phone_send_queue_paused_summary)
            waiting > 0 -> activity.resources.getQuantityString(R.plurals.phone_send_queue_summary, waiting, waiting)
            else -> activity.getString(R.string.phone_send_queue_after_current)
        }
        choice(R.string.phone_send_add_to_queue, queueSummary, review.choices.ordinaryBlocked, interrupt = false)
        val interruptSummary = if (waiting == 0) activity.getString(R.string.phone_stop_and_send_summary)
            else activity.resources.getQuantityString(R.plurals.phone_stop_and_send_waiting, waiting)
        choice(R.string.phone_stop_and_send, interruptSummary, review.choices.interruptionBlocked, interrupt = true)
        activity.showReview(dialog)
    }

    /** Recheck the observed target, both choices and the exact saved version on the main thread. */
    fun checkSendReview(review: PhoneSendReview): Boolean {
        val page = sessionScreen.sessionPage
        if (activity.foreground && !activity.isDestroyed && !activity.isFinishing && activity.deviceUsable() && !activity.busy &&
            authority.period === review.period && sessionScreen.target == review.target &&
            page != null && review.matchesPage(page) &&
            sessionScreen.selectedSource == review.destination && destinationDraft == review.detached &&
            mutationEpoch == review.mutation && matchesSelectedDraft(review.draft) &&
            reviewedVersion(review.draft) === review.draft && sendChoices() == review.choices) return true
        if (activity.foreground && !activity.isDestroyed && !activity.isFinishing) {
            noteSendOutcome(R.string.phone_send_review_changed)
            activity.render(R.string.phone_send_review_changed)
            sessionScreen.scheduleRefresh()
        }
        return false
    }

    private fun chooseSend(review: PhoneSendReview, interrupt: Boolean) {
        val blocked = if (interrupt) review.choices.interruptionBlocked else review.choices.ordinaryBlocked
        if (blocked != null) return
        if (!checkSendReview(review)) return
        fun act() {
            if (!checkSendReview(review)) return
            if (interrupt) stopControls.submitStopAndSend(review) else submitDraft(review)
        }
        if (authority.canRequestSessionActions) activity.withNetwork(::act) else act()
    }

    private fun submitDraft(review: PhoneSendReview) {
        val current = review.period
        val requested = review.target
        val text = review.text
        val local = draftKey ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: return
        authority.actTask({ act, maySend ->
            val permitted = {
                activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime()) &&
                    local.isAvailable()
            }
            submitReviewed(review.draft, text, local, review.mutation, permitted) { submitted ->
                activity.client.sendPrompt(act, requested, review.page.revision, text, activity.pendingActionsStore,
                    SystemClock.elapsedRealtime(), submitted, permitted)
            }
        }, { outcome ->
            postingSend = false
            if (!activity.foreground) return@actTask
            if (outcome == PhoneControlOutcome.REVOKED || outcome == PhoneControlOutcome.UNAUTHENTICATED ||
                outcome == PhoneControlOutcome.EXPIRED) {
                activity.lockWorkspace()
                activity.showFailure(outcome)
                return@actTask
            }
            sendNotice = when (outcome) {
                PhoneControlOutcome.UNSUPPORTED -> R.string.phone_unsupported
                PhoneControlOutcome.STALE_SUBJECT -> R.string.phone_send_review_changed
                else -> R.string.phone_send_unavailable
            }
            if (authority.actPeriod?.sendSupported != true) {
                reconciliation.reconciliationLoaded = true
                activity.render()
                return@actTask
            }
            activity.render()
            reconciliation.scheduleReconciliation(0)
        }, reviewCurrent = { checkSendReview(review) }, before = {
            reconciliation.reconciliationLoaded = false
            postingSend = true
        }) { attempt, _ ->
            postingSend = false
            activity.busy = false
            if (!activity.foreground || authority.period !== current || pairing.binding() != binding || !current.isActive(SystemClock.elapsedRealtime())) return@actTask
            reconciliation.rememberAttempt(attempt)
            sendNotice = when (attempt.outcome) {
                null -> R.string.phone_send_pending
                else -> R.string.phone_send_unknown
            }
            if (attempt.outcome == PhoneControlOutcome.REVOKED || attempt.outcome == PhoneControlOutcome.UNAUTHENTICATED ||
                attempt.outcome == PhoneControlOutcome.EXPIRED) {
                activity.lockWorkspace()
                activity.showFailure(attempt.outcome)
                return@actTask
            }
            if (attempt.record == null || attempt.record.state == PhoneActionState.FENCED_NO_EFFECT) {
                checkingSend = attempt.pending to (review.mutation + 1)
                if (attempt.record != null) finishSendCheck()
            }
            activity.render()
            reconciliation.scheduleReconciliation(0)
        }
    }

    /** Only the first receipt check may put a refused Send back into an untouched box. */
    fun finishSendCheck() {
        val (pending, mutation) = checkingSend ?: return
        checkingSend = null
        if (!matchesSelectedSession(pending) ||
            reconciliation.evidence[pending.operationId]?.state != PhoneActionState.FENCED_NO_EFFECT) return
        if (mutationEpoch == mutation) pending.draft?.let(::putBackInBox)
        sessionScreen.readTarget(interaction = false) { page ->
            if (page == null || !matchesSelectedSession(pending)) return@readTarget
            reconciliation.markReviewed(pending.operationId)
            sendNotice = if (page.status in WORKING_SESSION_STATES) R.string.phone_send_busy_refusal
                else R.string.phone_submission_fenced
            activity.render()
        }
    }
}

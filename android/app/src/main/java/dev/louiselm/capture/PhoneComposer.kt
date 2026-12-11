package dev.louiselm.capture

import android.app.AlertDialog
import android.graphics.Typeface
import android.os.SystemClock
import android.text.Editable
import android.text.InputFilter
import android.text.InputType
import android.text.TextWatcher
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.view.isVisible
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

private const val MAX_DRAFTS = 128
private const val DRAFT_CONTEXT_PAGE_SIZE = 8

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
    private val runReview get() = activity.runReview
    private val sessionScreen get() = activity.sessionScreen
    private val sessionSelection get() = activity.sessionSelection
    private val settingControls get() = activity.settingControls
    private val stopControls get() = activity.stopControls
    private val voice get() = activity.voice
    private val voiceArchive get() = activity.voiceArchive

    private lateinit var draftListButton: Button
    private lateinit var draftDiscardButton: Button
    private lateinit var draftDestinationButton: Button
    private lateinit var composerPanel: LinearLayout
    private lateinit var draftContextView: LinearLayout
    private lateinit var sendInput: EditText
    private lateinit var sendButton: Button
    private lateinit var replacementStatus: TextView
    private lateinit var sendStatus: TextView
    var draftKey: PhoneLocalKey? = null
        private set
    var draftsReady = false
        private set
    private var draftsDamaged = false
    var showingDrafts = false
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
    private val draftSources = mutableMapOf<Pair<String, PhoneControlTarget>, PhoneOfflineSource>()
    private val draftContexts = mutableMapOf<Pair<String, PhoneControlTarget>, List<PhoneDraftSelection>>()
    private val savedDrafts = mutableMapOf<Pair<String, PhoneControlTarget>, PhoneDraft>()
    private val failedDraftCleanup = mutableSetOf<String>()
    private val dirtyDrafts = linkedMapOf<Pair<String, PhoneControlTarget>, PhoneDraft>()
    private val draftGeneration = AtomicLong()
    private val draftMutation = AtomicLong()
    private var savingDraft = false
    private var pendingDraftSave: AtomicReference<PhoneDraft?>? = null
    private var pendingDraftPublished: AtomicBoolean? = null
    @Volatile private var screenOffSaveFailed = false
    private var discardingDraft: Pair<String, PhoneControlTarget>? = null
    private var draftSaveNotice: Int? = null
    private var sendNotice: Int? = null

    val draftEpoch: Long get() = draftGeneration.get()
    val mutationEpoch: Long get() = draftMutation.get()
    val hasPendingWrites: Boolean get() = savingDraft || dirtyDrafts.isNotEmpty() || discardingDraft != null
    val writesSettled: Boolean get() = !hasPendingWrites && draftSaveNotice == null
    val canInspectDrafts: Boolean get() = draftsReady && !draftsDamaged && writesSettled
    val sendVisible: Boolean get() = sendButton.isVisible
    val sendEnabled: Boolean get() = sendButton.isEnabled

    fun editorSnapshot(source: PhoneOfflineSource): PhoneDraft =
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

    fun matchesSelectedDraft(snapshot: PhoneDraft): Boolean =
        draftSource == snapshot.source && matchesDraft(snapshot.source.receiver to snapshot.source.target, snapshot)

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

    fun savedDraftsForDigest(): List<PhoneDraft> = savedDrafts.values.toList()

    fun applySettlements(
        draftToken: Long, mutation: Long, local: PhoneLocalKey?,
        cleanup: Map<String, Boolean>, consumed: List<Pair<String, PhoneControlTarget>>,
    ) {
        if (draftGeneration.get() == draftToken && draftMutation.get() == mutation && draftKey === local) {
            for ((id, succeeded) in cleanup) {
                if (succeeded) failedDraftCleanup.remove(id) else failedDraftCleanup.add(id)
            }
            for (key in consumed) {
                drafts.remove(key)
                savedDrafts.remove(key)
                draftSources.remove(key)
                draftContexts.remove(key)
                if (draftReceiver == key.first && draftTarget == key.second) clearInput()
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
        composerPanel.visibility = View.GONE
        sendInput.visibility = View.GONE
        sendButton.visibility = View.GONE
        replacementStatus.visibility = View.GONE
        sendStatus.visibility = View.GONE
        draftContextView.visibility = View.GONE
        draftDiscardButton.visibility = View.GONE
        draftDestinationButton.visibility = View.GONE
    }

    fun addDraftTool(addTool: (Button, () -> Unit) -> Unit) {
        draftListButton = Button(activity).apply { text = activity.getString(R.string.phone_draft_list) }
        addTool(draftListButton) { sessionSelection.clearSelection(); showDrafts() }
    }

    fun addComposerControls(addToColumn: (View) -> Unit) {
        val spacing = (16 * activity.resources.displayMetrics.density).toInt()
        composerPanel = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(0, spacing, 0, spacing)
            visibility = View.GONE
        }
        fun add(view: View) = composerPanel.addView(view)
        add(TextView(activity).apply {
            setText(R.string.phone_composer_heading)
            textSize = 18f
            setTypeface(typeface, Typeface.BOLD)
            isAccessibilityHeading = true
        })
        draftContextView = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL }
        add(draftContextView)
        draftDestinationButton = Button(activity).apply {
            setText(R.string.phone_draft_destination)
            setOnClickListener { selectedDraft?.let { source -> activity.withNetwork { sessionScreen.showSessions(source) } } }
        }
        add(draftDestinationButton)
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
            minLines = 3
        }
        add(sendInput)
        replacementStatus = TextView(activity)
        add(replacementStatus)
        sendStatus = TextView(activity)
        add(sendStatus)
        sendButton = Button(activity).apply {
            text = activity.getString(R.string.phone_send)
            setOnClickListener {
                if (authority.canRequestSessionActions) activity.withNetwork { sendPrompt() } else sendPrompt()
            }
        }
        add(sendButton)
        stopControls.addStopAndSend(::add)
        draftDiscardButton = Button(activity).apply { text = activity.getString(R.string.phone_draft_discard); setOnClickListener { confirmDiscardDraft() } }
        add(draftDiscardButton)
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
                if (sendNotice == R.string.phone_send_invalid && sendDigest() != null) sendNotice = null
                if (sendNotice == R.string.phone_draft_limit && !s.isNullOrEmpty()) sendNotice = null
                activity.render()
            }
        })
        addToColumn(composerPanel)
    }

    fun renderComposer(unlocked: Boolean, draftAvailable: Boolean): Boolean {
        val showComposer = activity.foreground && activity.deviceUsable() && !sessionSelection.showingSelection && draftSource != null
        composerPanel.visibility = if (showComposer) View.VISIBLE else View.GONE
        sendInput.visibility = if (showComposer) View.VISIBLE else View.GONE
        val currentDraftKey = if (draftReceiver != null && draftTarget != null) requireNotNull(draftReceiver) to requireNotNull(draftTarget) else null
        sendInput.isEnabled = draftAvailable && !voice.voicePreparing && !voiceArchive.voiceApplying && (currentDraftKey == null || currentDraftKey != discardingDraft)
        val saved = currentDraftKey != null && draftSource != null && savedDrafts[currentDraftKey] ==
            PhoneDraft(requireNotNull(draftSource), drafts[currentDraftKey].orEmpty(), draftContexts[currentDraftKey].orEmpty())
        sendButton.visibility = if (showComposer) View.VISIBLE else View.GONE
        sendStatus.visibility = if (showComposer) View.VISIBLE else View.GONE
        draftContextView.visibility = if (showComposer) View.VISIBLE else View.GONE
        draftDiscardButton.visibility = if (showComposer && draftReceiver != null && draftTarget != null && (draftReceiver to draftTarget) in drafts) View.VISIBLE else View.GONE
        draftDiscardButton.isEnabled = !activity.busy && !voice.recording && !voice.voicePreparing && !voice.voiceSaving
        draftDestinationButton.visibility = if (showComposer && showingDrafts && selectedDraft != null && (unlocked || activity.canOpenSessions())) View.VISIBLE else View.GONE
        draftDestinationButton.isEnabled = !activity.busy && saved && !savingDraft && dirtyDrafts.isEmpty() && draftSaveNotice == null
        renderDraftContext()
        val related = relatedPendingActions()
        val sends = related.filter { it.action == 3 }
        val acceptedStates = setOf(PhoneActionState.ACCEPTED, PhoneActionState.QUEUED, PhoneActionState.DISPATCHED, PhoneActionState.COMPLETED)
        val resolvedStates = acceptedStates + setOf(PhoneActionState.FENCED_NO_EFFECT, PhoneActionState.REMOVED)
        val unresolved = related.any { reconciliation.evidence[it.operationId]?.state !in resolvedStates }
        val reviewNeeded = related.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.FENCED_NO_EFFECT && it.operationId !in reconciliation.reviewed }
        val acceptedDraft = sends.any { reconciliation.evidence[it.operationId]?.state in acceptedStates &&
            reconciliation.evidence[it.operationId]?.state != PhoneActionState.QUEUED && it.payloadHash == sendDigest() }
        // Action 10 records cancellation; action 11 independently records the
        // replacement. Display the latter even if the original is completed.
        val replacements = related.filter { it.action in 10..11 }
        val selectedReplacements = replacements.filter {
            it.receiverIdentity == authority.period?.grant?.receiverIdentity &&
                sessionScreen.target == PhoneControlTarget(it.controllerId, it.subjectId)
        }
        val replacement = selectedReplacements.ifEmpty { replacements }.maxWithOrNull(
            compareBy(PendingPhoneAction::expectedRevision, PendingPhoneAction::action, PendingPhoneAction::operationId))
        val record = replacement?.let { reconciliation.evidence[it.operationId] }
        val reservation = sessionScreen.sessionPage?.queue?.replacement
        val uncertainReplacement = replacement in selectedReplacements && reservation?.status == "uncertain" &&
            reservation.phoneOperationId != null && reservation.phoneOperationId == record?.replacement?.originalOperationId
        val replacementMessage = when (replacement?.action) {
            10 -> when (record?.state) {
                PhoneActionState.COMPLETED -> R.string.phone_replacement_cancel_acknowledged
                PhoneActionState.ACCEPTED -> R.string.phone_replacement_cancel_pending
                PhoneActionState.FENCED_NO_EFFECT -> null
                else -> R.string.phone_replacement_cancel_unknown
            }
            11 -> when (record?.state) {
                PhoneActionState.COMPLETED -> R.string.phone_replacement_completed
                PhoneActionState.DISPATCHED -> if (uncertainReplacement) R.string.phone_replacement_dispatched_unknown
                    else R.string.phone_replacement_dispatched
                PhoneActionState.ACCEPTED -> R.string.phone_replacement_dispatch_pending
                PhoneActionState.FENCED_NO_EFFECT -> R.string.phone_replacement_dispatch_fenced
                else -> if (record?.dispatchedEvidence?.isNotEmpty() == true) R.string.phone_replacement_dispatched_unknown
                    else R.string.phone_replacement_delivery_unknown
            }
            else -> null
        }
        replacementStatus.visibility = if (showComposer && replacementMessage != null) View.VISIBLE else View.GONE
        if (replacementMessage != null) replacementStatus.setText(replacementMessage) else replacementStatus.text = ""

        val original = replacement?.let { selected ->
            if (selected.action == 10) selected else replacements.firstOrNull {
                it.action == 10 && it.operationId == record?.replacement?.originalOperationId &&
                    it.receiverIdentity == selected.receiverIdentity && it.controllerId == selected.controllerId &&
                    it.subjectId == selected.subjectId
            }
        }
        val tracksSubmitted = replacement?.action == 11 && record?.state in acceptedStates ||
            replacement?.action == 10 && (record?.state == PhoneActionState.ACCEPTED ||
                stopControls.replacementOperationId == replacement.operationId ||
                reservation != null && reservation.phoneOperationId == replacement.operationId && reservation.status != "unsent")
        val draftMatchesReplacement = if (tracksSubmitted) matchesReplacementDraft(original, record?.replacement?.targetTurnId) else null
        val onlineReceiver = authority.period?.grant?.receiverIdentity
        val wrongTarget = draftTarget != null && destinationDraft != draftSource &&
            (draftTarget != sessionScreen.target || (onlineReceiver != null && draftReceiver != onlineReceiver))
        sendStatus.text = activity.getString(when {
            !draftAvailable -> if (localData.loadingLocalData) R.string.phone_draft_loading else R.string.phone_draft_unavailable
            sendNotice == R.string.phone_draft_limit -> R.string.phone_draft_limit
            draftSaveNotice != null -> requireNotNull(draftSaveNotice)
            currentDraftKey != null && currentDraftKey in drafts && !saved -> R.string.phone_draft_save_failed
            draftSource?.let { activity.draftStore.id(it) } in failedDraftCleanup -> R.string.phone_draft_cleanup_failed
            settingControls.settingBlocked() -> settingControls.settingStatus()
            wrongTarget -> R.string.phone_send_other_session
            reviewNeeded -> R.string.phone_send_review
            unresolved && related.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.REJECTED } -> R.string.phone_send_rejected
            unresolved && related.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.DETAILS_REMOVED } -> R.string.phone_action_removed
            unresolved -> sendNotice ?: R.string.phone_send_unknown
            draftMatchesReplacement == true -> R.string.phone_replacement_matching_draft
            draftMatchesReplacement == false && !acceptedDraft && sendInput.text.isNotEmpty() -> R.string.phone_replacement_new_draft
            sends.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.COMPLETED } -> R.string.phone_action_completed
            sends.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.DISPATCHED } -> R.string.phone_action_dispatched
            sends.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.QUEUED } -> R.string.phone_action_queued
            sends.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.REMOVED } -> R.string.phone_queue_entry_removed
            sends.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.ACCEPTED } -> R.string.phone_action_accepted
            related.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.FENCED_NO_EFFECT } -> R.string.phone_send_fenced
            sendNotice in setOf(R.string.phone_send_pending, R.string.phone_send_unknown, R.string.phone_send_unsupported) -> R.string.phone_send_ready
            else -> sendNotice ?: if (saved) R.string.phone_draft_saved else R.string.phone_send_ready
        })
        sendButton.isEnabled = saved && unlocked && draftAvailable &&
            !showingDrafts && !activity.busy && !savingDraft && dirtyDrafts.isEmpty() && draftSaveNotice == null &&
            reconciliation.reconciliationLoaded && !wrongTarget && !unresolved && !reviewNeeded && !acceptedDraft &&
            draftMatchesReplacement != true &&
            !settingControls.settingBlocked() &&
            runReview.linkedRunSession == null && sendInput.text.isNotEmpty() &&
            sessionScreen.sessionPage?.status in setOf("ready", "admitting", "preparing", "prompting", "running", "waiting_permission", "cancelling") &&
            sessionScreen.target != null && !offline.showingOffline && !actionHistory.showingActionHistory
        return showComposer
    }

    fun renderDraftTool(draftAvailable: Boolean) {
        draftListButton.visibility = if (draftAvailable) View.VISIBLE else View.GONE
        draftListButton.isEnabled = !activity.busy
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
        draftsReady = true
        draftsDamaged = data.listing.damaged.isNotEmpty()
        draftTarget = null
        draftReceiver = null
        if (screenOffSaveFailed) {
            draftSaveNotice = R.string.phone_draft_save_failed
            screenOffSaveFailed = false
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
                    draftGeneration.get() == token && current.isAvailable()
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
                if (activity.foreground) activity.render()
            }
        }
    }

    /**
     * Seal the latest edit for each dirty composer before clearing its views and local key.
     * The shared executor publishes only ciphertext, in front of any subsequent unlock/load.
     */
    fun saveBeforeScreenOff() {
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
                if (result !is PhoneControlResult.Value || result.value != PhoneDraftSave.SAVED) screenOffSaveFailed = true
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
        if (!activity.foreground || !activity.deviceUsable() || !draftsReady) return
        forgetUnlockPosition()
        showDrafts()
        val source = position.identity?.let(draftSources::get)
        if (source != null) {
            selectedDraft = source
            activity.conversation.removeAllViews()
            activity.render()
        }
        activity.restoreScrollAfterLayout()
    }

    private fun showDrafts() {
        if (!draftsReady) return
        destinationDraft = null
        voice.stopVoicePlayback()
        voice.showingVoice = false
        showingDrafts = true
        offline.showingOffline = false
        offline.clearOfflinePage()
        selectedDraft = null
        activity.conversation.removeAllViews()
        activity.conversation.visibility = View.VISIBLE
        if (drafts.isEmpty() && activity.textDrafts.isEmpty) activity.conversation.addView(TextView(activity).apply { text = activity.getString(R.string.phone_draft_empty) })
        if (draftsDamaged) activity.conversation.addView(TextView(activity).apply { text = activity.getString(R.string.phone_draft_damaged) })
        for ((key, _) in drafts) {
            val source = draftSources[key] ?: continue
            activity.conversation.addView(Button(activity).apply {
                text = activity.getString(R.string.phone_draft_row, source.name, source.agent, source.project,
                    source.receiver, source.target.controllerId, source.target.subjectId)
                setOnClickListener {
                    selectedDraft = source
                    activity.conversation.removeAllViews()
                    activity.render()
                }
            })
        }
        activity.textDrafts.addRows()
        activity.render()
    }

    fun refreshDraftRows() {
        if (showingDrafts && selectedDraft == null) showDrafts()
    }

    fun addDraftContext(source: PhoneOfflineSource, page: PhoneControlReply.SessionPage, entry: PhoneControlEntry) {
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
        val selectedPage = page.copy(entries = listOf(entry), nextBefore = 0, settings = PhoneSessionSettings(),
            currentPermission = null, currentInteractions = null, queue = null, stopTurnId = null)
        draftContexts[key] = draftContexts[key].orEmpty() + PhoneDraftSelection(source, selectedPage)
        draftContextOffset = ((draftContexts[key].orEmpty().size - 1) / DRAFT_CONTEXT_PAGE_SIZE) * DRAFT_CONTEXT_PAGE_SIZE
        queueDraftSave(key)
        activity.render()
    }

    private fun renderDraftContext() {
        draftContextView.removeAllViews()
        val receiver = draftReceiver ?: return
        val target = draftTarget ?: return
        val key = receiver to target
        if (offline.showingOffline || showingDrafts || authority.period == null || sessionScreen.sessionPage == null || destinationDraft != null) {
            draftContextView.addView(TextView(activity).apply { text = activity.getString(R.string.phone_draft_detached) })
        }
        draftContextView.addView(TextView(activity).apply { text = activity.getString(R.string.phone_offline_copy_notice) })
        val selections = draftContexts[key].orEmpty()
        val lastOffset = ((selections.size - 1).coerceAtLeast(0) / DRAFT_CONTEXT_PAGE_SIZE) * DRAFT_CONTEXT_PAGE_SIZE
        draftContextOffset = minOf(draftContextOffset, lastOffset)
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
                isEnabled = discardingDraft != key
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
            is PhoneControlEntry.Message -> entry.text
            is PhoneControlEntry.Tool -> "${entry.title}\n${entry.status}\n${entry.content}"
            is PhoneControlEntry.Plan -> entry.text
            is PhoneControlEntry.Question -> entry.question + "\n" + entry.options.joinToString("\n") { "${it.label} ${it.description} ${it.preview}" }
        }
        return activity.getString(R.string.phone_draft_context, selected.source.name, selected.source.receiver,
            selected.source.target.controllerId, selected.source.target.subjectId, selected.page.revision,
            if (entry.truncated) "$content\n${activity.getString(R.string.phone_truncated)}" else content)
    }

    fun draftSendText(draft: PhoneDraft): String =
        if (draft.context.isEmpty()) draft.text else draft.text + "\n\n" + draft.context.joinToString("\n\n", transform = ::draftContextText)

    private fun confirmDiscardDraft() {
        if (voice.recording || voice.voicePreparing || voice.voiceSaving) return
        val source = draftSource ?: return
        val current = draftKey ?: return
        val key = source.receiver to source.target
        val dialog = AlertDialog.Builder(activity).setTitle(R.string.phone_draft_discard_title).setMessage(R.string.phone_draft_discard_warning)
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_draft_discard) { _, _ ->
                draftMutation.incrementAndGet()
                dirtyDrafts.remove(key)
                discardingDraft = key
                authority.task({ mayContinue -> offlineResult {
                    val secret = current.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                    if (!activity.voiceStore.requestCancellationForDraft(source) { mayContinue() && current.isAvailable() })
                        return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                    activity.draftStore.discard(source, secret) { mayContinue() && current.isAvailable() }
                    PhoneControlResult.Value(Unit)
                } }, {
                    discardingDraft = null
                    if (activity.foreground) activity.render(R.string.phone_draft_save_failed)
                }) { _, _ ->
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
                    if (showingDrafts) showDrafts() else activity.render()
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
        voice.showingVoiceArchive = false
        voiceArchive.clearOnDraftLock()
        draftSaveNotice = null
        changingDraft = true
        sendInput.text.clear()
        changingDraft = false
        draftContextView.removeAllViews()
    }

    fun selectDraft() {
        val current = authority.period
        val source = when {
            voice.showingVoice -> null
            showingDrafts -> selectedDraft
            offline.showingOffline -> offline.selectedOffline?.source
            sessionScreen.target != null && runReview.linkedRunSession == null && !actionHistory.showingActionHistory && !runReview.showingPrepared && !runReview.showingRuns ->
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

    private fun sendPrompt() {
        if (runReview.linkedRunSession != null) return
        if (!sendButton.isEnabled) return
        if (sendDigest() == null) {
            sendNotice = R.string.phone_send_invalid
            activity.render()
            return
        }
        val current = authority.period ?: return
        val requested = sessionScreen.target ?: return
        val revision = sessionScreen.sessionPage?.revision ?: return
        val source = draftSource ?: return
        val snapshot = editorSnapshot(source)
        val text = draftSendText(snapshot)
        if (snapshot.context.isNotEmpty() || destinationDraft != null) {
            val destination = sessionScreen.selectedSource
            val title = activity.getString(R.string.phone_send_review_title, destination?.name.orEmpty(), requested.controllerId, requested.subjectId)
            val dialog = AlertDialog.Builder(activity).setTitle(title).setMessage(text)
                .setNegativeButton(android.R.string.cancel, null)
                .setPositiveButton(R.string.phone_send) { _, _ ->
                    if (authority.period === current && sessionScreen.target == requested &&
                        sessionScreen.sessionPage?.revision == revision && sendButton.isEnabled && matchesSelectedDraft(snapshot)) {
                        submitDraft(current, requested, revision, snapshot, text)
                    } else activity.render(R.string.phone_send_review_changed)
                }.create()
            activity.showReview(dialog)
            return
        }
        submitDraft(current, requested, revision, snapshot, text)
    }

    private fun submitDraft(current: PhoneControlPeriod, requested: PhoneControlTarget, revision: Long, snapshot: PhoneDraft, text: String) {
        val local = draftKey ?: return
        val source = snapshot.source
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: return
        authority.actTask({ act, maySend ->
            offlineResult {
                val secret = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                val draftRevision = activity.draftStore.revision(snapshot, secret) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                val submitted = PhoneSubmittedDraft(activity.draftStore.id(source), draftRevision)
                activity.client.sendPrompt(act, requested, revision, text, activity.pendingActionsStore, SystemClock.elapsedRealtime(), submitted) {
                    activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime()) &&
                        local.isAvailable()
                }
            }
        }, { outcome ->
            if (!activity.foreground) return@actTask
            if (outcome == PhoneControlOutcome.REVOKED || outcome == PhoneControlOutcome.UNAUTHENTICATED ||
                outcome == PhoneControlOutcome.EXPIRED) {
                activity.lockWorkspace()
                activity.showFailure(outcome)
                return@actTask
            }
            sendNotice = if (outcome == PhoneControlOutcome.UNSUPPORTED) R.string.phone_unsupported else R.string.phone_send_unavailable
            if (authority.actPeriod?.sendSupported != true) {
                reconciliation.reconciliationLoaded = true
                activity.render()
                return@actTask
            }
            activity.render()
            reconciliation.scheduleReconciliation(0)
        }, before = { reconciliation.reconciliationLoaded = false }) { attempt, _ ->
            activity.busy = false
            if (!activity.foreground || authority.period !== current || pairing.binding() != binding || !current.isActive(SystemClock.elapsedRealtime())) return@actTask
            reconciliation.rememberPending(attempt.pending)
            sendNotice = when (attempt.outcome) {
                PhoneControlOutcome.UNSUPPORTED -> R.string.phone_send_unsupported
                null -> R.string.phone_send_pending
                else -> R.string.phone_send_unknown
            }
            if (attempt.outcome == PhoneControlOutcome.REVOKED || attempt.outcome == PhoneControlOutcome.UNAUTHENTICATED ||
                attempt.outcome == PhoneControlOutcome.EXPIRED) {
                activity.lockWorkspace()
                activity.showFailure(attempt.outcome)
                return@actTask
            }
            activity.render()
            reconciliation.scheduleReconciliation(0)
        }
    }
}

package dev.louiselm.capture

import android.app.AlertDialog
import android.content.DialogInterface
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.text.Editable
import android.text.InputFilter
import android.text.InputType
import android.text.TextWatcher
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

internal data class PhoneTextSnapshot(val draft: PhoneDraft, val reference: PhoneSubmittedDraft)

/** Target-specific authored text, independent of the Session composer and of action authority. */
internal class PhoneTextDrafts(private val activity: PhoneControlActivity) {
    private data class Edit(val draft: PhoneDraft, val version: Long, val notice: Int? = null, val revision: String? = null)
    private data class Field(val template: PhoneDraft, val id: String, val notice: TextView)
    private data class PreviousChangeViews(val status: TextView, val body: TextView, val copy: Button,
        val copyNotice: TextView, val remove: Button, val removeNotice: TextView)

    private val edits = linkedMapOf<String, Edit>()
    private val submissions = linkedMapOf<PhoneSubmittedDraft, PhoneDraft>()
    private val fields = mutableMapOf<EditText, Field>()
    private val generation = AtomicLong()
    private val failedSaves = ConcurrentHashMap<String, Pair<Long, Int>>()
    private val failedCleanup = mutableSetOf<String>()
    private var version = 0L
    private var changing = false
    private var dialog: AlertDialog? = null
    private var dialogInput: EditText? = null
    private var previousChanges: LinearLayout? = null
    private val previousViews = linkedMapOf<PhoneSubmittedDraft, PreviousChangeViews>()
    private var queueNotice: TextView? = null
    private lateinit var saveStatus: TextView

    val available: Boolean get() = activity.deviceUsable() && activity.composer.draftsReady &&
        activity.composer.draftKey?.isAvailable() == true
    val isEmpty: Boolean get() = edits.isEmpty() && submissions.isEmpty()
    val hasQueueEdits: Boolean get() = submissions.isNotEmpty() || edits.values.any { it.draft.editor?.kind == PhoneDraftInput.QUEUE }

    fun install(listing: PhoneDraftListing) {
        edits.clear()
        for (draft in listing.drafts.filter { it.editor != null }) {
            val id = id(draft)
            edits[id] = Edit(draft, ++version, revision = listing.revisions[id])
        }
        submissions.clear()
        submissions.putAll(listing.submissions.filterValues { it.editor?.kind == PhoneDraftInput.QUEUE })
    }

    fun clear() {
        generation.incrementAndGet()
        changing = true
        fields.keys.forEach { it.text.clear() }
        changing = false
        fields.clear()
        edits.clear()
        submissions.clear()
        failedCleanup.clear()
        dismissDialog()
    }

    fun addSaveStatus(add: (View) -> Unit) {
        saveStatus = TextView(activity)
        add(saveStatus)
    }

    fun dismissDialog() {
        clearDialogInput()
        dialog?.dismiss()
        dialog = null
    }

    private fun clearDialogInput() {
        previousChanges?.let { clearPreviousViews(it) }
        previousChanges = null
        queueNotice = null
        val input = dialogInput ?: return
        dialogInput = null
        fields.remove(input)
        changing = true
        input.text.clear()
        changing = false
    }

    private fun id(draft: PhoneDraft) = activity.draftStore.id(draft.source, draft.editor)

    fun template(target: PhoneControlTarget, editor: PhoneDraftEditor): PhoneDraft? {
        val receiver = activity.authority.period?.grant?.receiverIdentity ?: return null
        val source = activity.sessionScreen.selectedSource?.takeIf { it.target == target && it.receiver == receiver }
            ?: PhoneOfflineSource(receiver, target, activity.getString(R.string.phone_open_session), "", "")
        val draft = PhoneDraft(source, "", emptyList(), editor)
        return edits[id(draft)]?.draft ?: draft
    }

    /** Attach to an actual editor; never put authored text in the Android View state Bundle. */
    fun bind(input: EditText, draft: PhoneDraft?, changed: () -> Unit = {}): TextView {
        val notice = TextView(activity)
        input.isSaveEnabled = false
        if (draft == null) {
            input.isEnabled = false
            notice.setText(R.string.phone_draft_unavailable)
            return notice
        }
        val field = Field(draft.copy(text = "", submitted = null), id(draft), notice)
        fields[input] = field
        input.setText(edits[field.id]?.draft?.text.orEmpty())
        input.addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
            override fun onViewAttachedToWindow(view: View) = Unit
            override fun onViewDetachedFromWindow(view: View) { fields.remove(input) }
        })
        input.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
            override fun afterTextChanged(s: Editable?) {
                if (changing || fields[input] !== field) return
                val text = s?.toString().orEmpty()
                if (!available) {
                    render()
                    return
                }
                val previous = edits[field.id]?.draft ?: field.template
                val edit = Edit(previous.copy(text = text), ++version, R.string.phone_draft_saving)
                edits[field.id] = edit
                save(field.id, edit)
                render()
                changed()
            }
        })
        render()
        return notice
    }

    /** Capture the exact displayed text for one explicit action. The worker verifies it is saved. */
    fun snapshot(input: EditText): PhoneTextSnapshot? {
        val field = fields[input] ?: return null
        val edit = edits[field.id] ?: return null
        val revision = edit.revision ?: return null
        if (edit.draft.text != input.text.toString()) return null
        return PhoneTextSnapshot(edit.draft, PhoneSubmittedDraft(field.id, revision))
    }

    fun isCurrent(snapshot: PhoneTextSnapshot): Boolean {
        val edit = edits[snapshot.reference.id] ?: return false
        return available && edit.revision == snapshot.reference.revision && edit.draft == snapshot.draft
    }

    /** Queue Replace retains one exact saved version after Act proof, independently of later edits. */
    fun submitQueueReplacement(snapshot: PhoneTextSnapshot, revision: Long, local: PhoneLocalKey, permitted: () -> Boolean,
        submit: (PhoneSubmittedDraft) -> PhoneControlResult<PhoneActionAttempt>,
    ): PhoneControlResult<PhoneActionAttempt> = activity.submitRetainedDraft(local, prepare = { secret ->
        val retained = activity.draftStore.retainSubmission(snapshot.draft, snapshot.draft.text, secret,
            snapshot.reference, revision) { permitted() && local.isAvailable() }
        if (retained == null) PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE) else PhoneControlResult.Value(retained)
    }, onRetained = { reference, retained ->
        submissions[reference] = retained
        if (edits[reference.id]?.revision == reference.revision) {
            edits.remove(reference.id)
            failedSaves.remove(reference.id)
        }
        activity.composer.refreshDraftRows()
    }, submit = submit)

    /** A prepared copy with no checkable action may itself be the only local uncertainty guard. */
    fun hasUntrackedQueueSubmission(receiver: String, target: PhoneControlTarget, related: List<PendingPhoneAction>): Boolean =
        submissions.any { (reference, draft) ->
            draft.source.receiver == receiver && draft.source.target == target &&
                related.none { draft.matchesQueueSubmission(reference, it) }
        }

    fun references(snapshots: List<PhoneTextSnapshot>, local: PhoneLocalKey?): PhoneControlResult<List<PhoneSubmittedDraft>> = offlineResult {
        if (snapshots.isEmpty()) return@offlineResult PhoneControlResult.Value(emptyList())
        val secret = local?.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        for (snapshot in snapshots) {
            if (snapshot.draft.editor == null || id(snapshot.draft) != snapshot.reference.id ||
                activity.draftStore.revision(snapshot.draft, secret) != snapshot.reference.revision)
                return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        }
        PhoneControlResult.Value(snapshots.map { it.reference })
    }

    private fun save(id: String, edit: Edit) {
        val sealed = offlineResult {
            val key = activity.composer.draftKey?.key()
                ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            PhoneControlResult.Value(activity.draftStore.sealDraft(edit.draft, key))
        }
        val write = (sealed as? PhoneControlResult.Value)?.value
        if (write == null) {
            noteSave(id, edit.version, R.string.phone_draft_save_failed)
            edits[id] = edit.copy(notice = R.string.phone_draft_save_failed)
            return
        }
        val revision = phoneControlHex(MessageDigest.getInstance("SHA-256").digest(write.ciphertext))
        edits[id] = edit.copy(revision = revision)
        val token = generation.get()
        val editVersion = edit.version
        // Seal each change while unlocked. The shared executor publishes only ciphertext;
        // screen-off can drop the key and text immediately without cancelling this write.
        activity.networkExecutor.execute {
            val result = offlineResult { PhoneControlResult.Value(activity.draftStore.saveSealed(write)) }
            val notice = when ((result as? PhoneControlResult.Value)?.value) {
                PhoneDraftSave.SAVED -> null
                PhoneDraftSave.COUNT_LIMIT, PhoneDraftSave.BYTE_LIMIT -> R.string.phone_draft_limit
                else -> R.string.phone_draft_save_failed
            }
            noteSave(id, editVersion, notice)
            activity.runOnUiThread {
                val current = edits[id] ?: return@runOnUiThread
                if (generation.get() != token || activity.isDestroyed || activity.isFinishing || current.version != editVersion) return@runOnUiThread
                edits[id] = current.copy(notice = notice)
                if (activity.foreground && available) activity.render()
            }
        }
    }

    private fun noteSave(id: String, editVersion: Long, notice: Int?) {
        failedSaves.compute(id) { _, previous ->
            if (previous != null && previous.first > editVersion) previous else notice?.let { editVersion to it }
        }
    }

    fun render() {
        val ready = available
        val failures = failedSaves.values.map { it.second }
        val status = when {
            R.string.phone_draft_save_failed in failures -> R.string.phone_draft_save_failed
            failures.isNotEmpty() -> R.string.phone_draft_limit
            failedCleanup.isNotEmpty() -> R.string.phone_draft_cleanup_failed
            else -> null
        }
        saveStatus.visibility = if (activity.foreground && ready && status != null) View.VISIBLE else View.GONE
        saveStatus.text = status?.let(activity::getString).orEmpty()
        changing = true
        try {
            for ((input, field) in fields) {
                val edit = edits[field.id]
                val text = if (ready) edit?.draft?.text.orEmpty() else ""
                if (input.text.toString() != text) input.setText(text)
                field.notice.visibility = if (ready && edit == null) View.GONE else View.VISIBLE
                field.notice.text = when {
                    !ready -> activity.getString(R.string.phone_draft_unavailable)
                    edit != null -> activity.getString(edit.notice ?: if (field.template.editor?.kind == PhoneDraftInput.QUEUE)
                        R.string.phone_next_draft_saved else R.string.phone_draft_saved)
                    else -> ""
                }
            }
        } finally {
            changing = false
        }
        renderPreviousChanges()
    }

    /** Only saved versions may be removed from presentation after a confirmed settlement. */
    fun settlementVersions(): Map<String, Long?>? = if (!available) null else
        edits.mapValues { (_, edit) -> edit.version.takeIf { edit.notice == null } }

    fun applySettlements(local: PhoneLocalKey?, versions: Map<String, Long?>?, dispositions: Map<PhoneSubmittedDraft, PhoneDraftSettlement?>) {
        if (versions == null || local !== activity.composer.draftKey || !available || activity.isDestroyed || activity.isFinishing) return
        var consumed = false
        for ((reference, disposition) in dispositions) {
            val id = reference.id
            if (disposition == null || disposition == PhoneDraftSettlement.CANCELLED) failedCleanup.add(id)
            else failedCleanup.remove(id)
            if (disposition != null && disposition != PhoneDraftSettlement.CANCELLED && submissions.remove(reference) != null) consumed = true
            if (disposition in setOf(PhoneDraftSettlement.CONSUMED, PhoneDraftSettlement.MISSING, PhoneDraftSettlement.SUBMISSION_CONSUMED)) {
                val expected = versions[id] ?: continue
                val edit = edits[id]
                if (edit != null && edit.version == expected && edit.revision == reference.revision) {
                    edits.remove(id)
                    consumed = true
                }
            }
        }
        if (activity.foreground && dispositions.isNotEmpty()) {
            if (consumed) activity.composer.refreshDraftRows()
            activity.render(preserveStatus = true)
        }
    }

    private fun editorSources(): Map<String, PhoneDraft> =
        submissions.entries.associate { (reference, draft) -> reference.id to draft } + edits.mapValues { it.value.draft }

    fun addRows() {
        for ((id, draft) in editorSources()) {
            activity.conversation.addView(Button(activity).apply {
                text = sourceLabel(draft)
                setOnClickListener { editorSources()[id]?.let { showEditor(it) } }
            })
        }
    }

    fun recoverQueue() {
        val items = editorSources().filterValues { it.editor?.kind == PhoneDraftInput.QUEUE }
            .map { (id, draft) -> id to sourceLabel(draft) }
        if (!available || items.isEmpty()) return
        if (items.size == 1) editorSources()[items.single().first]?.let { showEditor(it) }
        else {
            dismissDialog()
            val picker = AlertDialog.Builder(activity).setTitle(R.string.phone_queue_recover)
                .setItems(items.map { it.second }.toTypedArray()) { _, index ->
                    editorSources()[items[index].first]?.let { showEditor(it) }
                }.create()
            showDialog(picker)
        }
    }

    private fun kindLabel(draft: PhoneDraft): String {
        val editor = requireNotNull(draft.editor)
        return activity.getString(when (editor.kind) {
            PhoneDraftInput.QUEUE -> R.string.phone_text_draft_queue
            PhoneDraftInput.PLAN -> R.string.phone_text_draft_plan
            PhoneDraftInput.QUESTION -> R.string.phone_text_draft_question
        }, editor.targetId)
    }

    private fun sourceLabel(draft: PhoneDraft): String {
        val source = draft.source
        return activity.getString(R.string.phone_text_draft_source, kindLabel(draft), source.name, source.agent,
            source.project, source.receiver, source.target.controllerId, source.target.subjectId)
    }

    private fun queueSubmissionStatus(record: PhoneActionRecord?): Int = when (record?.state) {
        PhoneActionState.ACCEPTED -> R.string.phone_queue_submission_accepted
        PhoneActionState.DISPATCHED -> R.string.phone_queue_submission_dispatched
        PhoneActionState.COMPLETED -> R.string.phone_submission_completed
        PhoneActionState.REJECTED -> R.string.phone_queue_submission_rejected
        PhoneActionState.FENCED_NO_EFFECT -> R.string.phone_queue_submission_fenced
        PhoneActionState.DETAILS_REMOVED -> R.string.phone_queue_submission_history_missing
        else -> when {
            record?.dispatchedEvidence?.isNotEmpty() == true -> R.string.phone_queue_submission_dispatched_unknown
            record?.acceptedEvidence?.isNotEmpty() == true -> R.string.phone_queue_submission_accepted_unknown
            else -> R.string.phone_queue_submission_unknown
        }
    }

    private fun clearPreviousViews(panel: LinearLayout) {
        previousViews.values.forEach { it.body.text = "" }
        previousViews.clear()
        panel.removeAllViews()
    }

    private fun renderPreviousChanges() {
        val panel = previousChanges ?: return
        val input = dialogInput ?: return
        val field = fields[input] ?: return
        val visible = if (available) submissions.filterKeys { it.id == field.id } else emptyMap()
        val spacing = (8 * activity.resources.displayMetrics.density).toInt()
        if (previousViews.keys.toList() != visible.keys.toList()) {
            clearPreviousViews(panel)
            for ((reference, draft) in visible) {
                val submitted = requireNotNull(draft.submitted)
                val card = LinearLayout(activity).apply {
                    orientation = LinearLayout.VERTICAL
                    setPadding(spacing, spacing, spacing, spacing)
                    background = GradientDrawable().apply {
                        cornerRadius = spacing.toFloat()
                        setColor(Color.TRANSPARENT)
                        setStroke(maxOf(1, spacing / 8), TextView(activity).currentTextColor)
                    }
                }
                panel.addView(card)
                fun line(value: String) = TextView(activity).apply {
                    text = value
                    isSaveEnabled = false
                    card.addView(this)
                }
                line(activity.getString(R.string.phone_queue_submission_heading)).apply {
                    setTypeface(typeface, Typeface.BOLD)
                    isAccessibilityHeading = true
                    importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_YES
                }
                val status = line("").apply { accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE }
                line(activity.getString(R.string.phone_queue_submission_source, sourceLabel(draft), requireNotNull(submitted.queueRevision)))
                val body = line(submitted.text).apply { setTextIsSelectable(true) }
                val copy = Button(activity).apply {
                    setText(R.string.phone_submission_put_back)
                    isAllCaps = false
                    minHeight = (48 * activity.resources.displayMetrics.density).toInt()
                    setOnClickListener {
                        val previous = submissions[reference] ?: return@setOnClickListener
                        if (dialogInput === input && available && activity.foreground && !activity.busy &&
                            input.text.isEmpty() && edits[field.id]?.notice == null) input.setText(previous.text)
                    }
                }
                card.addView(copy)
                val copyNotice = line(activity.getString(R.string.phone_queue_submission_box_not_empty))
                val removeNotice = line(activity.getString(R.string.phone_queue_submission_discard_unavailable))
                val remove = Button(activity).apply {
                    setText(R.string.phone_submission_discard)
                    isAllCaps = false
                    minHeight = (48 * activity.resources.displayMetrics.density).toInt()
                    setOnClickListener { confirmRemoveSubmission(reference) }
                }
                card.addView(remove)
                previousViews[reference] = PreviousChangeViews(status, body, copy, copyNotice, remove, removeNotice)
            }
        }
        val reconciliation = activity.reconciliation
        val empty = input.text.isEmpty()
        for ((reference, views) in previousViews) {
            val draft = visible.getValue(reference)
            val action = reconciliation.pendingActions.firstOrNull { draft.matchesQueueSubmission(reference, it) }
            val message = activity.getString(queueSubmissionStatus(action?.let { reconciliation.evidence[it.operationId] }))
            if (views.status.text.toString() != message) views.status.text = message
            views.copy.isEnabled = empty && !activity.busy && edits[field.id]?.notice == null
            views.copyNotice.visibility = if (empty) View.GONE else View.VISIBLE
            // Without its exact durable action identity the retained copy may be
            // the only local guard. Do not let removal erase that uncertainty.
            val missingIdentity = reconciliation.reconciliationLoaded && (!reconciliation.answerStorageAvailable || action == null)
            views.removeNotice.visibility = if (missingIdentity) View.VISIBLE else View.GONE
            views.removeNotice.setText(R.string.phone_queue_submission_discard_unavailable)
            views.remove.isEnabled = !missingIdentity && !activity.busy
        }
        val reason = activity.queueControls.queueBlockReasonFor(field.template.source)
        queueNotice?.apply {
            visibility = if (reason != null) View.VISIBLE else View.GONE
            if (reason != null) setText(reason)
        }
        dialog?.getButton(DialogInterface.BUTTON_POSITIVE)?.isEnabled = reason == null
    }

    private fun confirmRemoveSubmission(reference: PhoneSubmittedDraft) {
        val local = activity.composer.draftKey ?: return
        if (reference !in submissions || !available || activity.busy || previousViews[reference]?.remove?.isEnabled != true) return
        val confirmation = AlertDialog.Builder(activity).setTitle(R.string.phone_submission_discard)
            .setMessage(R.string.phone_queue_submission_discard_warning)
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_submission_discard) { _, _ ->
                val draft = submissions[reference] ?: return@setPositiveButton
                if (!available || activity.busy || activity.composer.draftKey !== local) return@setPositiveButton
                activity.authority.task({ mayContinue ->
                    if (!mayContinue() || !local.isAvailable()) return@task PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                    val tracked = try {
                        activity.pendingActionsStore.pendingForAdmission().any { draft.matchesQueueSubmission(reference, it) }
                    } catch (_: PendingPhoneActionStoreException) {
                        false
                    }
                    if (!tracked) PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                    else offlineResult {
                        val secret = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                        if (!activity.draftStore.discardSubmission(reference, secret) { mayContinue() && local.isAvailable() })
                            return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                        PhoneControlResult.Value(Unit)
                    }
                }, {
                    if (activity.foreground) {
                        activity.render()
                        previousViews[reference]?.removeNotice?.apply {
                            setText(R.string.phone_queue_submission_remove_failed)
                            visibility = View.VISIBLE
                        }
                    }
                }) { _, _ ->
                    activity.busy = false
                    if (activity.composer.draftKey !== local || !available) return@task
                    submissions.remove(reference)
                    activity.composer.refreshDraftRows()
                    activity.render()
                }
            }.create()
        activity.showReview(confirmation)
    }

    /** The recovery dialog cannot send. Only an explicit live-target caller supplies [submit]. */
    fun showEditor(draft: PhoneDraft, submit: ((PhoneTextSnapshot) -> Unit)? = null) {
        if (!available) return
        dismissDialog()
        val editor = requireNotNull(draft.editor)
        val queue = editor.kind == PhoneDraftInput.QUEUE
        val input = EditText(activity).apply {
            setHint(when (editor.kind) {
                PhoneDraftInput.QUEUE -> R.string.phone_queue_replace_hint
                PhoneDraftInput.PLAN -> R.string.phone_plan_feedback
                PhoneDraftInput.QUESTION -> R.string.phone_question_notes
            })
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE
            filters = arrayOf(InputFilter.LengthFilter(when (editor.kind) {
                PhoneDraftInput.QUEUE -> 4095
                PhoneDraftInput.PLAN -> 500
                PhoneDraftInput.QUESTION -> 4000
            }))
        }
        val panel = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            if (queue) {
                val cards = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL }
                previousChanges = cards
                addView(cards)
                addView(TextView(activity).apply {
                    setText(R.string.phone_queue_replace_hint)
                    setTypeface(typeface, Typeface.BOLD)
                    isAccessibilityHeading = true
                    importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_YES
                })
            }
            addView(input)
            addView(bind(input, draft))
            if (queue) {
                queueNotice = TextView(activity).apply {
                    setText(R.string.phone_queue_pending)
                    accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
                }
                addView(queueNotice)
            }
        }
        val draftId = id(draft)
        val builder = AlertDialog.Builder(activity).setTitle(kindLabel(draft))
            .setMessage(if (submit == null) activity.getString(R.string.phone_text_draft_recovery, sourceLabel(draft)) else sourceLabel(draft))
            .setView(if (queue) ScrollView(activity).apply {
                val padding = (16 * activity.resources.displayMetrics.density).toInt()
                setPadding(padding, 0, padding, 0)
                addView(panel)
            } else panel)
            .setNegativeButton(if (queue) R.string.phone_draft_discard else R.string.phone_queue_discard) { _, _ -> discard(draftId) }
            .setNeutralButton(R.string.phone_queue_keep, null)
        if (submit != null) builder.setPositiveButton(if (queue) R.string.phone_queue_replace else android.R.string.ok) { _, _ ->
            if (input.text.isNotEmpty()) {
                val snapshot = snapshot(input)
                if (snapshot != null) submit(snapshot) else activity.render(R.string.phone_draft_save_failed)
            }
        }
        dialogInput = input
        showDialog(builder.create())
        render()
    }

    private fun showDialog(value: AlertDialog) {
        dialog = value
        value.setOnDismissListener {
            if (dialog === value) {
                clearDialogInput()
                dialog = null
            }
            if (activity.foreground && !activity.isDestroyed && !activity.isFinishing) activity.render()
        }
        activity.showSecureDialog(value)
    }

    private fun discard(id: String) {
        val local = activity.composer.draftKey ?: return
        val editVersion = edits[id]?.version ?: return
        val token = generation.get()
        activity.networkExecutor.execute {
            val result = offlineResult {
                val secret = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                val permitted = { generation.get() == token && local.isAvailable() }
                if (!permitted()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                if (!activity.draftStore.discard(id, secret, permitted) && !permitted())
                    return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                PhoneControlResult.Value(Unit)
            }
            activity.runOnUiThread {
                val current = edits[id] ?: return@runOnUiThread
                if (generation.get() != token || activity.isDestroyed || activity.isFinishing || current.version != editVersion) return@runOnUiThread
                if (result is PhoneControlResult.Value) {
                    edits.remove(id)
                    failedSaves.remove(id)
                } else {
                    edits[id] = current.copy(notice = R.string.phone_draft_save_failed)
                    noteSave(id, editVersion, R.string.phone_draft_save_failed)
                }
                if (activity.foreground && available) {
                    activity.composer.refreshDraftRows()
                    activity.render()
                }
            }
        }
    }
}

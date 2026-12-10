package dev.louiselm.capture

import android.app.AlertDialog
import android.text.Editable
import android.text.InputFilter
import android.text.InputType
import android.text.TextWatcher
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

internal data class PhoneTextSnapshot(val draft: PhoneDraft, val reference: PhoneSubmittedDraft)

/** Target-specific authored text, independent of the Session composer and of action authority. */
internal class PhoneTextDrafts(private val activity: PhoneControlActivity) {
    private data class Edit(val draft: PhoneDraft, val version: Long, val notice: Int? = null, val revision: String? = null)
    private data class Field(val template: PhoneDraft, val id: String, val notice: TextView)

    private val edits = linkedMapOf<String, Edit>()
    private val fields = mutableMapOf<EditText, Field>()
    private val generation = AtomicLong()
    private val failedSaves = ConcurrentHashMap<String, Pair<Long, Int>>()
    private val failedCleanup = mutableSetOf<String>()
    private var version = 0L
    private var changing = false
    private var dialog: AlertDialog? = null
    private var dialogInput: EditText? = null
    private lateinit var saveStatus: TextView

    val available: Boolean get() = activity.deviceUsable() && activity.composer.draftsReady &&
        activity.composer.draftKey?.isAvailable() == true
    val isEmpty: Boolean get() = edits.isEmpty()
    val hasQueueEdits: Boolean get() = edits.values.any { it.draft.editor?.kind == PhoneDraftInput.QUEUE }

    fun install(listing: PhoneDraftListing) {
        edits.clear()
        for (draft in listing.drafts.filter { it.editor != null }) {
            val id = id(draft)
            edits[id] = Edit(draft, ++version, revision = listing.revisions[id])
        }
    }

    fun clear() {
        generation.incrementAndGet()
        changing = true
        fields.keys.forEach { it.text.clear() }
        changing = false
        fields.clear()
        edits.clear()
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
        val field = Field(draft.copy(text = ""), id(draft), notice)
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
                    edit != null -> activity.getString(edit.notice ?: R.string.phone_draft_saved)
                    else -> ""
                }
            }
        } finally {
            changing = false
        }
    }

    /** Only saved versions may be removed from presentation after a confirmed settlement. */
    fun settlementVersions(): Map<String, Long?>? = if (!available) null else
        edits.mapValues { (_, edit) -> edit.version.takeIf { edit.notice == null } }

    fun applySettlements(local: PhoneLocalKey?, versions: Map<String, Long?>?, dispositions: Map<String, PhoneDraftSettlement?>) {
        if (versions == null || local !== activity.composer.draftKey || !available || activity.isDestroyed || activity.isFinishing) return
        var consumed = false
        for ((id, disposition) in dispositions) {
            if (disposition == null || disposition == PhoneDraftSettlement.CANCELLED) failedCleanup.add(id)
            else failedCleanup.remove(id)
            if (disposition == PhoneDraftSettlement.CONSUMED || disposition == PhoneDraftSettlement.MISSING) {
                val expected = versions[id] ?: continue
                if (edits[id]?.version == expected) {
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

    fun addRows() {
        for ((id, edit) in edits) {
            activity.conversation.addView(Button(activity).apply {
                text = sourceLabel(edit.draft)
                setOnClickListener { edits[id]?.draft?.let { showEditor(it) } }
            })
        }
    }

    fun recoverQueue() {
        val items = edits.filterValues { it.draft.editor?.kind == PhoneDraftInput.QUEUE }
            .map { (id, edit) -> id to sourceLabel(edit.draft) }
        if (!available || items.isEmpty()) return
        if (items.size == 1) edits[items.single().first]?.draft?.let { showEditor(it) }
        else {
            dismissDialog()
            val picker = AlertDialog.Builder(activity).setTitle(R.string.phone_queue_recover)
                .setItems(items.map { it.second }.toTypedArray()) { _, index ->
                    edits[items[index].first]?.draft?.let { showEditor(it) }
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

    /** The recovery dialog cannot send. Only an explicit live-target caller supplies [submit]. */
    fun showEditor(draft: PhoneDraft, submit: ((PhoneTextSnapshot) -> Unit)? = null) {
        if (!available) return
        dismissDialog()
        val editor = requireNotNull(draft.editor)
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
            addView(input)
            addView(bind(input, draft))
        }
        val draftId = id(draft)
        val builder = AlertDialog.Builder(activity).setTitle(kindLabel(draft))
            .setMessage(if (submit == null) activity.getString(R.string.phone_text_draft_recovery, sourceLabel(draft)) else sourceLabel(draft))
            .setView(panel)
            .setNegativeButton(R.string.phone_queue_discard) { _, _ -> discard(draftId) }
            .setNeutralButton(R.string.phone_queue_keep, null)
        if (submit != null) builder.setPositiveButton(android.R.string.ok) { _, _ ->
            if (input.text.isNotEmpty()) {
                val snapshot = snapshot(input)
                if (snapshot != null) submit(snapshot) else activity.render(R.string.phone_draft_save_failed)
            }
        }
        dialogInput = input
        showDialog(builder.create())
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

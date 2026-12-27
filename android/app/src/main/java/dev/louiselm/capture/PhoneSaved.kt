package dev.louiselm.capture

import android.app.AlertDialog
import android.graphics.Color
import android.os.SystemClock
import android.text.format.DateUtils
import android.text.format.Formatter
import android.view.Gravity
import android.view.View
import android.view.accessibility.AccessibilityManager
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import java.text.DateFormat
import java.util.Date

private enum class SavedTab(val label: Int, val empty: Int) {
    DRAFTS(R.string.saved_drafts, R.string.saved_no_drafts),
    OFFLINE(R.string.saved_offline, R.string.saved_no_offline),
    VOICE(R.string.saved_voice, R.string.saved_no_voice),
}

/** Activity-owned Saved browser. Local access never waits for online reconciliation. */
internal class PhoneSaved(private val activity: PhoneControlActivity) {
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val voice get() = activity.voice
    private val store get() = activity.draftStore
    private val content get() = activity.conversation
    private data class Page(
        val copies: PhoneOfflineListing?,
        val recordings: PhoneVoiceListing?,
        val maintenance: PhoneOfflineSave?,
        val budget: Long,
        val drafts: PhoneDraftListing?,
        val pending: Set<PhoneSubmittedDraft>?,
    )

    private var page: Page? = null
    private var tab: SavedTab? = null
    private val selected = linkedSetOf<String>()
    private var detail: PhoneDraft? = null
    private var live: Set<PhoneControlTarget> = emptySet()
    private var livePeriod: PhoneControlPeriod? = null
    private var undo: SavedTab? = null
    private val expire = Runnable { clearUndo() }
    private var footer: View? = null
    private var feedback: TextView? = null
    private val hideFeedback = Runnable {
        feedback?.let(activity.sendDock::removeView)
        feedback = null
    }
    private lateinit var button: Button
    private lateinit var action: Button
    private val sheetCreated = lazy { activity.menuPanel() }
    private val panel by sheetCreated
    var needsRetry = false
        private set

    private fun phrase(id: Int, vararg args: Any) = activity.getString(id, *args)
    private fun joined(vararg fields: String?) = fields.filterNotNull().filter { it.isNotBlank() }
        .joinToString(phrase(R.string.saved_metadata_separator))

    fun addTool(addTool: (Button, () -> Unit) -> Unit) {
        button = Button(activity).apply { setText(R.string.phone_saved) }
        addTool(button) { show() }
    }

    fun addHeader(add: (Button) -> Unit) {
        action = Button(activity).apply { visibility = View.GONE }
        add(action)
    }

    val selecting get() = selected.isNotEmpty()

    fun refreshList(afterRemoval: Boolean = false) {
        if (composer.showingSaved && !activity.busy && !selecting && detail == null && undo == null) show(afterRemoval = afterRemoval)
    }

    val title: String? get() = when {
        composer.showingSaved && selected.isNotEmpty() -> activity.resources.getQuantityString(R.plurals.saved_selected, selected.size, selected.size)
        composer.showingDrafts && detail != null -> phrase(R.string.home_draft)
        voice.showingVoice -> phrase(R.string.saved_history)
        else -> null
    }

    val subtitle: String? get() = if (selected.isNotEmpty()) "" else detail?.source?.let(::name)

    fun renderTool() {
        button.visibility = if (activity.foreground && activity.deviceUsable()) View.VISIBLE else View.GONE
        button.isEnabled = !activity.busy && !activity.localData.loadingLocalData &&
            !voice.recording && !voice.voiceSaving && !voice.voicePreparing
        action.visibility = View.GONE
        if (!activity.foreground || !activity.deviceUsable()) return
        val draft = detail
        footer?.isEnabled = !activity.busy && !composer.hasPendingWrites
        if (composer.showingSaved && draft == null && selected.isEmpty()) {
            action.tool(R.string.saved_menu, R.drawable.ic_more)
            action.setOnClickListener { menu() }
        } else if (composer.showingDrafts && (selected.isNotEmpty() || draft != null && lock(draft) == null)) {
            action.tool(R.string.saved_delete, R.drawable.ic_saved_delete)
            action.buttonGlyph(R.drawable.ic_saved_delete, true, DELETE_RED)
            action.setOnClickListener {
                if (draft != null) {
                    val current = if (draft.editor == null) composer.savedDraft(draft.source.receiver to draft.source.target)
                        else activity.textDrafts.current(draft)
                    if (current != null) deleteDrafts(listOf(current))
                } else delete(selected.toSet())
            }
        } else return
        action.visibility = View.VISIBLE
        action.isEnabled = !activity.busy && !composer.hasPendingWrites
    }

    private fun canOpen(row: View) = composer.showingSaved && activity.foreground && activity.deviceUsable() &&
        !activity.busy && row.isAttachedToWindow && row.isShown

    private fun pending(): Set<PhoneSubmittedDraft>? = try {
        references(activity.pendingActionsStore.pendingForAdmission())
    } catch (_: PendingPhoneActionStoreException) {
        null
    }

    private fun references(actions: List<PendingPhoneAction>) =
        actions.flatMap { it.textDrafts + listOfNotNull(it.draft) }.toSet()

    fun show(restoring: Boolean = false, message: Int? = null, reopen: PhoneOfflineSource? = null, afterRemoval: Boolean = false) {
        if (!activity.foreground || !activity.deviceUsable()) return
        if (tab == null) {
            livePeriod = activity.authority.period
            live = activity.sessionScreen.browsePage?.takeIf { it.state == PhoneListState.CURRENT }?.rows.orEmpty()
                .filter { it.summary.status == "ready" || it.summary.status in WORKING_SESSION_STATES }.map { it.target }.toSet()
        }
        selected.clear()
        detail = null
        if (undo == null) setFooter(null)
        voice.stopVoicePlayback()
        voice.showingVoice = false
        activity.voiceArchive.clearVoiceReview()
        activity.sessionSelection.clearSelection()
        activity.actionHistory.closeHistory()
        activity.sessionScreen.cancelRefresh()
        if (!restoring) {
            activity.sessionScreen.clearBrowseForReview()
            offline.forgetUnlockPosition()
            composer.forgetUnlockPosition()
        }
        offline.showingOffline = false
        offline.clearOfflinePage()
        composer.openDraftList()
        content.removeAllViews()
        content.pad(0, 0)
        content.visibility = View.VISIBLE
        val current = offline.offlineKey
        val local = composer.draftKey
        activity.authority.task({ valid ->
            val budget = offline.offlineBudget()
            val copies = offlineResult {
                val key = current?.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                if (!valid() || !activity.foreground) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                val result = activity.offlineStore.maintainAll(budget, System.currentTimeMillis(), key)
                PhoneControlResult.Value(result to activity.offlineStore.listAll(key))
            }
            if (!valid() || !activity.foreground) return@task PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            val recordings = offlineResult { PhoneControlResult.Value(activity.voiceStore.list()) }
            val drafts = offlineResult { PhoneControlResult.Value(local?.key()?.let(store::list)) }
            val downloads = (copies as? PhoneControlResult.Value)?.value
            PhoneControlResult.Value(Page(downloads?.second, (recordings as? PhoneControlResult.Value)?.value, downloads?.first,
                budget, (drafts as? PhoneControlResult.Value)?.value, pending()))
        }, { activity.busy = false }, local = afterRemoval) { result, _ ->
            activity.busy = false
            if (!activity.foreground || !composer.showingSaved) return@task
            val copies = result.copies?.takeIf { current === offline.offlineKey && current?.isAvailable() == true }
            if (restoring && copies != null && offline.restoreCopy(copies)) {
                tab = SavedTab.OFFLINE
                return@task
            }
            val drafts = result.drafts?.takeIf { local === composer.draftKey && activity.textDrafts.available }
            page = result.copy(copies = copies, drafts = drafts)
            copies?.let(offline::updateListing)
            needsRetry = copies == null || result.recordings == null || drafts == null
            // Pause cancels the poll. Resume it after this load, under existing read access only.
            if (drafts != null && !result.pending.isNullOrEmpty()) activity.reconciliation.scheduleReconciliation(0)
            if (tab == null) tab = SavedTab.entries.firstOrNull { count(it) > 0 } ?: SavedTab.DRAFTS
            val draft = reopen?.let { source -> drafts().firstOrNull { it.editor == null && it.source == source } }
            if (draft != null) {
                tab = SavedTab.DRAFTS
                open(draft)
            } else {
                // A damaged download already has a persistent warning above the tabs.
                val maintenance = result.maintenance?.takeUnless {
                    it == PhoneOfflineSave.DAMAGED && !copies?.damaged.isNullOrEmpty()
                }
                display(message ?: maintenance?.let(offline::offlineSaveMessage))
            }
            activity.restoreScrollAfterLayout()
        }
    }

    private fun drafts(): List<PhoneDraft> {
        val listing = page?.drafts ?: return emptyList()
        val byEditor = listing.submissions.values.associateBy { store.id(it.source, it.editor) } +
            listing.drafts.associateBy { store.id(it.source, it.editor) }
        return byEditor.values.sortedByDescending { listing.modified[store.recordId(it)] }
    }

    private fun count(kind: SavedTab) = when (kind) {
        SavedTab.DRAFTS -> drafts().size + page?.drafts?.damaged.orEmpty().size
        SavedTab.OFFLINE -> page?.copies?.let { it.copies.size + it.damaged.size } ?: 0
        SavedTab.VOICE -> page?.recordings?.total ?: 0
    }

    private fun name(source: PhoneOfflineSource) = source.name.ifBlank { phrase(R.string.phone_voice_unnamed_session) }

    private fun metadata(source: PhoneOfflineSource, time: Long?, extra: String? = null) =
        joined(source.project.trimEnd('/').substringAfterLast('/'), source.agent,
            time?.takeIf { it > 0 }?.let { DateFormat.getDateInstance(DateFormat.MEDIUM).format(Date(it)) }, extra)

    private fun lock(draft: PhoneDraft): Int? {
        val submitted = store.submittedReference(draft)
        val pending = page?.pending ?: return R.string.saved_unavailable
        // Only an instruction leaves a send guard when its action is unknown.
        if (submitted != null) return if (draft.editor == null || submitted in pending) null else R.string.saved_unavailable
        val id = store.recordId(draft)
        val revision = page?.drafts?.revisions?.get(id) ?: return R.string.saved_unavailable
        return if (PhoneSubmittedDraft(id, revision) in pending) R.string.saved_pending else null
    }

    private fun display(message: Int? = null) {
        val data = page ?: return
        val current = tab ?: return
        content.removeAllViews()
        content.pad(4, 6)
        content.addView(LinearLayout(activity).apply {
            background = shape(PALE, 18)
            isBaselineAligned = false
            gravity = Gravity.CENTER_VERTICAL
            pad(4, 4)
            for (kind in SavedTab.entries) {
                val active = current == kind
                addView(Button(context).apply {
                    isAllCaps = false
                    val caption = phrase(kind.label, count(kind))
                    val large = resources.configuration.fontScale > 1.4f
                    text = if (large) caption.replace(' ', '\n') else caption
                    label(if (resources.configuration.screenWidthDp <= 340 && large) 14 else 16,
                        ink = if (active) Color.WHITE else MUTED)
                    isSelected = active
                    minWidth = 0
                    minHeight = dp(48)
                    background = if (active) shape(INK, 15) else null
                    pad(0, 4)
                    setOnClickListener {
                        if (canOpen(this) && !active) {
                            clearUndo()
                            selected.clear()
                            setFooter(null)
                            tab = kind
                            display()
                            activity.scroll.scrollTo(0, 0)
                        }
                    }
                }, LinearLayout.LayoutParams(0, -2, 1f))
            }
        }, LinearLayout.LayoutParams(-1, -2).apply { bottomMargin = content.dp(16) })
        if (data.drafts == null) line(R.string.phone_draft_unavailable)
        if (data.copies == null) line(R.string.phone_offline_failed)
        if (data.recordings == null) line(R.string.phone_voice_load_failed)
        when (current) {
            SavedTab.DRAFTS -> {
                for (draft in drafts()) {
                    val source = draft.source
                    val kind = draft.editor?.let { activity.textDrafts.kindLabel(draft) }
                    val id = store.recordId(draft)
                    row(id, source, draft.text.ifBlank { phrase(if (draft.context.isEmpty()) R.string.saved_no_text else R.string.saved_context) },
                        metadata(source, data.drafts?.modified?.get(id), joined(kind,
                            if (draft.submitted != null) phrase(R.string.saved_submitted) else null)), "", lock(draft), null) { open(draft) }
                }
                if (!data.drafts?.damaged.isNullOrEmpty()) line(R.string.phone_draft_damaged)
            }
            SavedTab.OFFLINE -> data.copies?.let { listing ->
                line(phrase(R.string.saved_space, Formatter.formatShortFileSize(activity, listing.copies.sumOf { it.bytes }),
                    data.budget / 1_048_576))
                if (listing.copies.isNotEmpty()) line(R.string.saved_expiry)
                for (copy in listing.copies.sortedByDescending { it.refreshedAtMs }) {
                    val pin = Button(activity).apply {
                        val bookmark = if (copy.pinned) R.drawable.ic_saved_bookmarked else R.drawable.ic_saved_bookmark
                        tool(if (copy.pinned) R.string.saved_unbookmark else R.string.saved_bookmark, bookmark)
                        buttonGlyph(bookmark, true, if (copy.pinned) 0x004BD0 else MUTED)
                        setOnClickListener { if (canOpen(this)) offline.toggle(copy) }
                    }
                    val status = if (copy.incomplete || copy.refreshFailed) phrase(R.string.phone_offline_incomplete) else null
                    row(copy.version, copy.source, "", metadata(copy.source, copy.refreshedAtMs, status),
                        pin.contentDescription.toString(), null, pin) { offline.openSaved(copy) }
                }
                offline.addDamaged(listing)
            }
            SavedTab.VOICE -> data.recordings?.let { list ->
                for (record in list.records) {
                    val audio = record.audio
                    val play = audio?.let {
                        Button(activity).apply {
                            tool(R.string.phone_voice_play, R.drawable.ic_saved_play)
                            buttonGlyph(R.drawable.ic_saved_play, true, Color.WHITE)
                            background = shape(INK, 24)
                            setOnClickListener { if (canOpen(this)) voice.playVoice(record.id) }
                        }
                    }
                    val state = if (!record.sendable) R.string.phone_voice_no_session else when (record.intent) {
                        PhoneVoiceIntent.KEPT, PhoneVoiceIntent.UNDECIDED -> R.string.saved_voice_local
                        PhoneVoiceIntent.REQUESTED -> R.string.phone_voice_unavailable
                        PhoneVoiceIntent.READY -> R.string.saved_voice_ready
                        PhoneVoiceIntent.CANCELLED -> R.string.phone_voice_job_cancelled
                        PhoneVoiceIntent.FAILED -> R.string.phone_voice_state_failed
                        PhoneVoiceIntent.REFUSED -> R.string.phone_voice_refused
                        PhoneVoiceIntent.SESSION_GONE -> R.string.phone_voice_session_gone
                        else -> R.string.saved_voice_pending
                    }
                    val reason = when {
                        record.jobActive -> R.string.saved_voice_busy
                        audio == null -> R.string.saved_voice_recovery
                        else -> null
                    }
                    val duration = audio?.let { DateUtils.formatElapsedTime(it.durationMs / 1000) }
                    row(record.id, record.source, record.preview ?: phrase(if (audio == null) R.string.phone_voice_incomplete else state),
                        metadata(record.source, audio?.recordedAtMs, joined(duration, record.preview?.let { phrase(state) })),
                        record.id.take(8), reason, play) { recording(record) }
                }
                list.next?.let { cursor ->
                    content.addView(Button(activity).apply {
                        setText(R.string.phone_voice_next)
                        pill(outline = true)
                        setOnClickListener { if (canOpen(this)) loadMore(list, cursor) }
                    })
                }
                if (list.damaged > 0) line(R.string.phone_voice_damaged)
            }
        }
        if (count(current) == 0) line(current.empty)
        if (selected.isNotEmpty()) deleteFooter()
        activity.render(message)
        if (message == R.string.saved_failed || message == R.string.saved_voice_busy) explainLock(message)
    }

    private fun loadMore(list: PhoneVoiceListing, cursor: String) {
        activity.authority.task({ offlineResult { PhoneControlResult.Value(activity.voiceStore.list(cursor)) } },
            { activity.render(R.string.phone_voice_load_failed) }) { more, _ ->
            activity.busy = false
            if (page?.recordings !== list || !composer.showingSaved || !activity.foreground) return@task
            val records = (list.records + more.records).distinctBy { it.id }.sortedByDescending { it.audio?.recordedAtMs }
            page = page?.copy(recordings = more.copy(records = records, damaged = list.damaged + more.damaged))
            display()
        }
    }

    private fun line(label: Int) = line(phrase(label))

    private fun line(label: String) {
        content.addView(TextView(activity).apply {
            text = label
            this.label(15, ink = MUTED)
            pad(2, 6)
        })
    }

    private fun row(id: String, source: PhoneOfflineSource, preview: String, metadata: String, identity: String,
        reason: Int?, accessory: Button?, open: () -> Unit) {
        lateinit var card: PhoneSavedRow
        val remove = { if (canOpen(card) && reason == null) delete(setOf(id)) }
        card = PhoneSavedRow(activity, source, name(source), preview.take(512), metadata, identity, reason?.let { phrase(it) },
            selected.isNotEmpty(), id in selected, accessory, {
                if (canOpen(card)) {
                    clearUndo()
                    open()
                }
            }, {
                if (canOpen(card) && reason == null) {
                    clearUndo()
                    if (!selected.add(id)) selected.remove(id)
                    if (selected.isEmpty()) setFooter(null)
                    display()
                }
            }, remove)
        card.tag = id
        val view = when {
            selected.isNotEmpty() -> card
            reason == null -> card.swipe(remove)
            else -> PhoneSwipeRow(card, null) { if (canOpen(card)) explainLock(reason) }
        }
        content.addView(view, LinearLayout.LayoutParams(-1, -2).apply { bottomMargin = content.dp(10) })
    }

    private fun explainLock(reason: Int) {
        clearFeedback()
        val message = TextView(activity).apply {
            label(17, ink = Color.WHITE)
            background = shape(INK, 18)
            pad(16, 12)
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        feedback = message
        activity.sendDock.addView(message, -1, -2)
        message.setText(reason)
        val manager = activity.getSystemService(AccessibilityManager::class.java)
        activity.handler.postDelayed(hideFeedback, manager.getRecommendedTimeoutMillis(4000,
            AccessibilityManager.FLAG_CONTENT_TEXT).toLong())
    }

    private fun clearFeedback() {
        activity.handler.removeCallbacks(hideFeedback)
        hideFeedback.run()
    }

    private fun open(draft: PhoneDraft) {
        if (!activity.textDrafts.available) return
        voice.stopVoicePlayback()
        if (draft.editor != null && activity.textDrafts.hasPrevious(draft)) {
            activity.textDrafts.showEditor(draft)
            return
        }
        detail = draft
        activity.scroll.scrollTo(0, 0)
        if (draft.editor == null) composer.openDetachedDraft(draft.source)
        content.removeAllViews()
        content.pad(4, 0)
        val source = draft.source
        val editor = draft.editor
        if (editor != null) {
            val input = EditText(activity).apply {
                hint = activity.textDrafts.kindLabel(draft)
                label(18)
                background = shape(PAPER, 20, 0x78838D)
                pad(16, 12)
                minLines = 3
                inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_FLAG_MULTI_LINE
                filters = arrayOf(android.text.InputFilter.LengthFilter(editor.kind.textLimit))
            }
            content.addView(activity.textDrafts.bind(input, draft))
            content.addView(Button(activity).apply {
                setText(R.string.saved_other)
                label(17, ink = 0x004BD0)
                background = null
                gravity = Gravity.START or Gravity.CENTER_VERTICAL
                setOnClickListener { if (isShown && detail == draft) chooseText(draft) }
            })
            line(when (editor.kind) {
                PhoneDraftInput.QUEUE -> R.string.phone_queue_recovery
                PhoneDraftInput.PLAN -> R.string.phone_plan_recovery
                PhoneDraftInput.QUESTION -> R.string.phone_question_recovery
            })
        }
        if (editor != null) {
            activity.addDetails(content).addView(TextView(activity).apply { text = activity.textDrafts.sourceLabel(draft) })
        }
        val period = livePeriod
        fun exact() = period != null && period === activity.authority.period && period.isActive(SystemClock.elapsedRealtime()) &&
            source.receiver == period.grant.receiverIdentity && source.target in live
        setFooter(Button(activity).apply {
            pill()
            setText(if (exact()) R.string.saved_open else R.string.saved_choose)
            setOnClickListener {
                if (!activity.busy && !composer.hasPendingWrites && detail == draft && isShown && activity.deviceUsable()) activity.withNetwork {
                    val direct = exact()
                    if (!direct && editor != null) {
                        chooseText(draft)
                        return@withNetwork
                    }
                    leave()
                    if (direct) {
                        composer.closeDraftList()
                        activity.sessionScreen.selectTarget(source.target, source)
                        activity.sessionScreen.readTarget()
                    } else activity.sessionScreen.showSessions(source)
                }
            }
        })
        activity.render()
    }

    /** Reusing an answer as an instruction must never replace a separate draft. */
    private fun chooseText(draft: PhoneDraft) {
        if (activity.busy || !activity.foreground || !activity.deviceUsable()) return
        val current = activity.textDrafts.current(draft) ?: return activity.render(R.string.phone_draft_saving)
        val local = composer.draftKey ?: return
        val copy = PhoneDraft(current.source, current.text, emptyList())
        activity.authority.task({ valid -> offlineResult {
            val key = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            PhoneControlResult.Value(store.save(copy, key, onlyIfAbsentOrSame = true) {
                valid() && activity.foreground && local.isAvailable()
            })
        } }, { activity.render(R.string.saved_failed) }) { result, _ ->
            activity.busy = false
            if (detail != draft || !activity.foreground || !local.isAvailable()) return@task
            if (result != PhoneDraftSave.SAVED) {
                activity.render(if (result == PhoneDraftSave.CONFLICT) R.string.saved_conflict else R.string.saved_failed)
            } else {
                composer.rememberVoiceEdit(copy)
                activity.withNetwork {
                    leave()
                    activity.sessionScreen.showSessions(copy.source)
                }
            }
        }
    }

    private fun setFooter(view: View?) {
        footer?.let(activity.sendDock::removeView)
        footer = view
        if (view != null) activity.sendDock.addView(view, LinearLayout.LayoutParams(-1, -2).apply {
            setMargins(view.dp(20), view.dp(8), view.dp(20), view.dp(16))
        })
    }

    private fun deleteFooter() {
        setFooter(Button(activity).apply {
            pill()
            background = shape(DELETE_RED, 32)
            text = if (tab == SavedTab.DRAFTS)
                resources.getQuantityString(R.plurals.saved_delete_drafts, selected.size, selected.size)
            else phrase(R.string.saved_delete_count, selected.size)
            setOnClickListener { if (isShown && !activity.busy) delete(selected.toSet()) }
        })
    }

    private fun menu() {
        if (!composer.showingSaved || activity.busy) return
        panel.removeAllViews()
        val available = activity.authority.period?.isActive(SystemClock.elapsedRealtime()) == true && activity.textDrafts.available
        panel.addView(Button(activity).apply {
            setText(R.string.saved_history)
            menuRow(R.drawable.ic_history)
            isEnabled = available
            setOnClickListener {
                activity.closeMenu()
                clearUndo()
                activity.withNetwork { activity.voiceArchive.showVoiceArchive() }
            }
        })
        if (!available) panel.addView(TextView(activity).apply {
            setText(R.string.saved_history_offline)
            label(16, ink = MUTED)
        })
        panel.visibility = View.VISIBLE
        activity.showSheet(panel)
        panel.accessibilityPaneTitle = phrase(R.string.phone_saved)
    }

    private fun recording(record: PhoneVoiceRecord) {
        panel.removeAllViews()
        panel.addView(voice.voiceRow(record))
        if (!record.jobActive) {
            panel.addView(Button(activity).apply {
                setText(R.string.saved_delete)
                menuRow(R.drawable.ic_saved_delete, destructive = true)
                setOnClickListener { activity.closeMenu(); confirmVoice(setOf(record.id)) }
            })
        }
        panel.visibility = View.VISIBLE
        activity.showSheet(panel)
        panel.accessibilityPaneTitle = phrase(R.string.phone_saved)
    }

    fun back(): Boolean {
        if (tab == null) return false
        if (selected.isNotEmpty()) {
            selected.clear()
            setFooter(null)
            display()
        } else if (detail != null || offline.showingOffline || voice.showingVoice) {
            // Back after removing a previous instruction must not queue behind its
            // history check. Pending editor writes still need their original FIFO.
            show(afterRemoval = detail != null && !composer.hasPendingWrites && !activity.textDrafts.hasUnsavedEdits)
        } else {
            leave()
            return false
        }
        return true
    }

    fun pause() {
        clearUndo()
        clearPanel()
    }

    fun leave() {
        clearUndo()
        setFooter(null)
        selected.clear()
        if (activity.hasConversation()) content.pad(0, 0)
        page = null
        tab = null
        detail = null
        livePeriod = null
        live = emptySet()
    }

    fun clearPanel() {
        if (sheetCreated.isInitialized()) {
            panel.visibility = View.GONE
            panel.removeAllViews()
        }
    }

    private fun delete(ids: Set<String>) {
        if (ids.isEmpty() || activity.busy || !activity.deviceUsable()) return
        when (tab) {
            SavedTab.DRAFTS -> deleteDrafts(drafts().filter { store.recordId(it) in ids })
            SavedTab.OFFLINE -> deleteCopies(page?.copies?.copies.orEmpty().filter { it.version in ids })
            SavedTab.VOICE -> confirmVoice(ids)
            null -> return
        }
    }

    /**
     * A storage error can also prevent a fresh listing. Keep the last unlocked
     * rows available for review. A retry must pass the same store checks again.
     */
    fun removalFailed() {
        if (!activity.foreground || !activity.deviceUsable()) return
        if (!composer.showingSaved || detail != null) {
            show(message = R.string.saved_failed, afterRemoval = true)
            return
        }
        selected.clear()
        setFooter(null)
        needsRetry = true
        display(R.string.saved_failed)
    }

    private fun markRemoving(ids: Collection<String>) {
        for (id in ids) content.findViewWithTag<PhoneSavedRow>(id)?.removing()
    }

    private fun confirmVoice(ids: Set<String>) {
        activity.showReview(AlertDialog.Builder(activity)
            .setTitle(R.string.saved_voice_confirm)
            .setMessage(R.string.saved_voice_warning)
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.saved_delete) { _, _ ->
                if (!activity.foreground || !activity.deviceUsable() || tab != SavedTab.VOICE || activity.busy)
                    return@setPositiveButton
                voice.stopVoicePlayback()
                markRemoving(ids)
                activity.authority.task({ valid -> offlineResult {
                    PhoneControlResult.Value(activity.voiceStore.deleteSaved(ids.toList()) { valid() && activity.foreground })
                } }, { removalFailed() }, local = true) { removed, _ ->
                    activity.busy = false
                    show(message = if (removed) null else R.string.saved_voice_busy, afterRemoval = true)
                }
            }.create())
    }

    private fun deleteDrafts(items: List<PhoneDraft>) {
        fun deletable() = items.isNotEmpty() && items.none { lock(it) != null } && !composer.hasPendingWrites
        if (!deletable()) return
        val copies = items.mapNotNull(store::submittedReference)
        if (copies.isEmpty()) return removeDrafts(items, emptySet())
        val untracked = copies.toSet() - page?.pending.orEmpty()
        activity.showReview(AlertDialog.Builder(activity)
            .setTitle(R.string.saved_voice_confirm)
            .setMessage(if (untracked.isEmpty()) phrase(R.string.saved_submitted_warning)
                else phrase(R.string.saved_submitted_warning) + "\n\n" + phrase(R.string.saved_untracked))
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.saved_delete) { _, _ ->
                if (activity.foreground && activity.deviceUsable() && tab == SavedTab.DRAFTS && !activity.busy && deletable())
                    removeDrafts(items, untracked)
            }.create())
    }

    /** Undo covers unsent drafts only. [untracked] copies were reviewed as such and leave Send locked. */
    private fun removeDrafts(items: List<PhoneDraft>, untracked: Set<PhoneSubmittedDraft>) {
        val (copies, unsent) = items.partition { it.submitted != null }
        mutate(SavedTab.DRAFTS, items.map(store::recordId), undoable = unsent.size,
            locks = unsent.map(store::recordId) + copies.map { requireNotNull(store.submittedReference(it)).id }) { key, valid ->
            val actions = try { activity.pendingActionsStore.pendingForAdmission() } catch (_: PendingPhoneActionStoreException) { null }
            actions != null && copies.all { copy ->
                val reference = requireNotNull(store.submittedReference(copy))
                val tracked = actions.any { if (copy.editor == null) it.draft == reference else copy.matchesTextSubmission(reference, it) }
                (tracked || reference in untracked) && store.discardSubmission(reference, key, keepSendBlock = !tracked, mayCommit = valid)
            } && (unsent.isEmpty() || store.deleteSaved(unsent, key, references(actions), valid))
        }
    }

    fun deleteCopies(items: List<PhoneOfflineCopy>) {
        mutate(SavedTab.OFFLINE, items.map { it.version }) { key, valid -> activity.offlineStore.deleteSaved(items, key, valid) }
    }

    private fun mutate(kind: SavedTab, ids: List<String>, undoable: Int = ids.size, locks: List<String> = ids, change: (javax.crypto.SecretKey, () -> Boolean) -> Boolean) {
        val drafts = kind == SavedTab.DRAFTS
        val local = (if (drafts) composer.draftKey else offline.offlineKey) ?: return
        if (activity.busy || !activity.foreground || !local.isAvailable()) return
        if (drafts && (!composer.writesSettled || activity.textDrafts.hasUnsavedEdits)) {
            activity.render(R.string.phone_draft_saving)
            return
        }
        if (ids.isNotEmpty()) {
            clearUndo()
            markRemoving(ids)
        } else {
            activity.handler.removeCallbacks(expire)
            undo = null
            setFooter(null)
        }
        if (drafts && detail != null) {
            composer.openDraftList()
            content.removeAllViews()
            content.addView(TextView(activity).apply {
                accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
                setText(R.string.saved_removing)
            })
        }
        activity.authority.task({ active ->
            fun applyChange() = offlineResult {
                val key = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                val valid = { active() && activity.foreground && local.isAvailable() }
                val changed = change(key, valid)
                PhoneControlResult.Value(changed to if (drafts && local.isAvailable()) store.list(key) else null)
            }
            if (drafts) (activity.application as CaptureApplication).withDrafts(locks, ::applyChange) else applyChange()
        }, { removalFailed() }, local = true) { result, _ ->
            activity.busy = false
            if (!local.isAvailable()) return@task
            result.second?.let { composer.installDrafts(LocalDraftData(local, it)) }
            if (!activity.foreground) return@task
            if (result.first && undoable > 0) undoBar(kind, undoable)
            show(message = if (result.first) null else R.string.saved_failed, afterRemoval = true)
        }
    }

    private fun clearUndo() {
        clearFeedback()
        val kind = undo ?: return
        activity.handler.removeCallbacks(expire)
        undo = null
        setFooter(null)
        activity.removalExecutor.execute {
            // Cleanup can be retried on the next delete or store restart. No live item changes.
            offlineResult {
                if (kind == SavedTab.DRAFTS) store.forgetDeleted() else activity.offlineStore.forgetDeleted()
                PhoneControlResult.Value(Unit)
            }
        }
    }

    private fun undoBar(kind: SavedTab, count: Int) {
        undo = kind
        val bar = LinearLayout(activity).apply {
            gravity = Gravity.CENTER_VERTICAL
            background = shape(INK, 18)
            pad(16, 5, 6, 5)
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
            addView(TextView(context).apply {
                label(17, ink = Color.WHITE)
                text = when {
                    count > 1 -> activity.resources.getQuantityString(R.plurals.saved_removed, count, count)
                    kind == SavedTab.DRAFTS -> phrase(R.string.saved_draft_removed)
                    else -> phrase(R.string.saved_copy_removed)
                }
            }, LinearLayout.LayoutParams(0, -2, 1f))
            addView(Button(context).apply {
                setText(R.string.saved_undo)
                label(17, true, 0xFFD166)
                isAllCaps = false
                minHeight = dp(48)
                background = null
                setOnClickListener {
                    if (isShown && undo == kind && composer.showingSaved && !activity.busy) mutate(kind, emptyList()) { key, valid ->
                        if (kind == SavedTab.DRAFTS) store.undoSaved(key, valid) else activity.offlineStore.undoSaved(key, valid)
                    }
                }
            })
        }
        setFooter(bar)
        val manager = activity.getSystemService(AccessibilityManager::class.java)
        val duration = manager.getRecommendedTimeoutMillis(8000,
            AccessibilityManager.FLAG_CONTENT_TEXT or AccessibilityManager.FLAG_CONTENT_CONTROLS)
        activity.handler.postDelayed(expire, duration.toLong())
    }
}

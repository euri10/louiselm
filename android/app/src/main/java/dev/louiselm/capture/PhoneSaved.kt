package dev.louiselm.capture

import android.os.SystemClock
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView

/** One Activity's local Session index. Only the detail actions open content or contact the receiver. */
internal class PhoneSaved(private val activity: PhoneControlActivity) {
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val voice get() = activity.voice
    private data class Page(
        val copies: PhoneOfflineListing?,
        val recordings: PhoneVoiceListing?,
        val maintenance: PhoneOfflineSave?,
    )

    private lateinit var button: Button
    var needsRetry = false
        private set

    fun addTool(addTool: (Button, () -> Unit) -> Unit) {
        button = Button(activity).apply { setText(R.string.phone_saved) }
        addTool(button) { show() }
    }

    fun renderTool() {
        button.visibility = if (activity.foreground && activity.deviceUsable()) View.VISIBLE else View.GONE
        button.isEnabled = !activity.busy && !activity.localData.loadingLocalData &&
            !voice.recording && !voice.voiceSaving && !voice.voicePreparing
    }

    fun canOpen(row: View): Boolean = composer.showingSaved && activity.foreground && activity.deviceUsable() &&
        !activity.busy && (row.parent === activity.conversation || (row.parent as? View)?.parent === activity.conversation)

    /** Read one bounded recording page alongside the retained copies. Drafts already belong to the composer. */
    fun show(after: String? = null, restoring: Boolean = false, message: Int? = null) {
        if (!activity.foreground || !activity.deviceUsable()) return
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
        activity.conversation.removeAllViews()
        activity.conversation.visibility = View.VISIBLE
        val current = offline.offlineKey
        activity.authority.task({ valid ->
            val copies = offlineResult {
                val key = current?.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                if (!valid() || !activity.foreground) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                val result = activity.offlineStore.maintainAll(offline.offlineBudget(), System.currentTimeMillis(), key)
                PhoneControlResult.Value(result to activity.offlineStore.listAll(key))
            }
            if (!valid() || !activity.foreground) return@task PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            val recordings = offlineResult { PhoneControlResult.Value(activity.voiceStore.list(after)) }
            val downloads = (copies as? PhoneControlResult.Value)?.value
            PhoneControlResult.Value(Page(downloads?.second, (recordings as? PhoneControlResult.Value)?.value, downloads?.first))
        }, { activity.busy = false }) { page, _ ->
            activity.busy = false
            if (!activity.foreground || !composer.showingSaved) return@task
            val copies = page.copies?.takeIf { current === offline.offlineKey && current?.isAvailable() == true }
            if (restoring && copies != null && offline.restoreCopy(copies)) return@task
            needsRetry = copies == null || page.recordings == null
            activity.render(message ?: page.maintenance?.let(offline::offlineSaveMessage))
            display(copies, page.recordings, after)
            activity.restoreScrollAfterLayout()
        }
    }

    private fun display(copies: PhoneOfflineListing?, recordings: PhoneVoiceListing?, after: String?) {
        val content = activity.conversation
        fun line(label: Int) = content.addView(TextView(activity).apply { setText(label) })
        fun action(label: Int, click: () -> Unit) = content.addView(Button(activity).apply {
            setText(label)
            setOnClickListener { if (canOpen(this)) click() }
        })
        line(R.string.phone_saved_title)
        if (activity.authority.period?.isActive(SystemClock.elapsedRealtime()) == true && activity.textDrafts.available) {
            action(R.string.phone_voice_archive) { activity.withNetwork { activity.voiceArchive.showVoiceArchive() } }
        }

        val groups = mutableMapOf<Pair<String, PhoneControlTarget>, LinearLayout>()
        fun add(source: PhoneOfflineSource, row: View) {
            val key = source.receiver to source.target
            // The stores validate hex lengths. Never use a missing identity as a shared bucket.
            val complete = source.receiver.any { it != '0' } && source.target.controllerId.any { it != '0' } &&
                source.target.subjectId.any { it != '0' }
            val group = groups[key] ?: LinearLayout(activity).apply {
                orientation = LinearLayout.VERTICAL
                val spacing = (12 * resources.displayMetrics.density).toInt()
                setPadding(0, spacing, 0, spacing)
                addView(TextView(activity).apply {
                    text = source.name.ifBlank { activity.getString(R.string.phone_voice_unnamed_session) }
                    label(21, true)
                    isAccessibilityHeading = true
                })
                addView(TextView(activity).apply {
                    text = activity.getString(R.string.phone_session_project, source.project.substringAfterLast('/'), source.agent.agentLabel())
                    label(16, ink = MUTED)
                    pad(0, 5, 0, 10)
                })
                content.addView(this)
                if (complete) groups[key] = this
            }
            if (row is Button) {
                row.gravity = android.view.Gravity.START or android.view.Gravity.CENTER_VERTICAL
                row.pad(16, 14)
            }
            group.addView(row)
            if (row is Button && row.text == activity.getString(R.string.home_draft)) {
                activity.addDetails(group, label = R.string.home_source).addView(TextView(activity).apply {
                    text = row.contentDescription
                    label(16, ink = MUTED)
                    pad(12, 8)
                    setTextIsSelectable(true)
                })
            }
        }
        val start = content.childCount
        if (activity.textDrafts.available) composer.addDraftRows(::add) else line(R.string.phone_draft_unavailable)
        if (copies != null) offline.addCopyRows(copies, ::add) else line(R.string.phone_offline_failed)
        if (recordings == null) line(R.string.phone_voice_load_failed)
        else {
            if (recordings.damaged > 0) line(R.string.phone_voice_damaged)
            for (record in recordings.records) add(record.source, voice.voiceRow(record))
            if (after != null) action(R.string.phone_voice_first) { show() }
            recordings.next?.let { cursor -> action(R.string.phone_voice_next) { show(cursor) } }
        }
        if (content.childCount == start) line(R.string.phone_saved_empty)
    }
}

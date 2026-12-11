package dev.louiselm.capture

import android.os.SystemClock
import android.view.View
import android.widget.Button
import android.widget.TextView

/** Owns Run navigation, linked live Session targets, prepared Runs and saved-result review for one screen. */
internal class PhoneRunReview(private val activity: PhoneControlActivity) {
    private val actionHistory get() = activity.actionHistory
    private val attention get() = activity.attention
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val sessionScreen get() = activity.sessionScreen
    private val sessionSelection get() = activity.sessionSelection
    private val voice get() = activity.voice

    private lateinit var runsButton: Button
    private lateinit var moreRunsButton: Button
    private lateinit var preparedButton: Button
    private lateinit var morePreparedButton: Button
    var showingPrepared = false
    private var preparedPage: PhoneControlReply.PreparedPage? = null
    private var preparedAfter: String? = null
    private var selectedPrepared: PhonePreparedSummary? = null
    var showingRuns = false
    private var runPage: PhoneControlReply.RunPage? = null
    private var runAfter: String? = null
    var selectedRunId: String? = null
        private set
    var selectedSavedResult: String? = null
        private set
    var linkedRunSession: PhoneRunSessionTarget? = null
        private set

    fun disposeRunReview() {
        selectedPrepared = null
        preparedPage = null
        selectedRunId = null
        selectedSavedResult = null
        linkedRunSession = null
        runPage = null
    }

    fun addRunTools(addTool: (Button, () -> Unit) -> Unit) {
        runsButton = Button(activity).apply { text = activity.getString(R.string.phone_runs) }
        addTool(runsButton) { activity.withNetwork { sessionSelection.clearSelection(); showRuns() } }
        preparedButton = Button(activity).apply { text = activity.getString(R.string.phone_prepared) }
        addTool(preparedButton) { activity.withNetwork { sessionSelection.clearSelection(); showPrepared() } }
    }

    fun addRunPaging(add: (View) -> Unit) {
        moreRunsButton = Button(activity).apply {
            text = activity.getString(R.string.phone_more_runs)
            setOnClickListener { activity.withNetwork { readRunPage(runPage?.nextAfter) } }
        }
        add(moreRunsButton)
        morePreparedButton = Button(activity).apply {
            text = activity.getString(R.string.phone_more_prepared)
            setOnClickListener { activity.withNetwork { readPreparedPage(preparedPage?.nextAfter) } }
        }
        add(morePreparedButton)
    }

    fun renderRunTools(unlocked: Boolean) {
        runsButton.visibility = if (unlocked && !offline.showingOffline) View.VISIBLE else View.GONE
        runsButton.isEnabled = !activity.busy
        preparedButton.visibility = if (unlocked && !offline.showingOffline) View.VISIBLE else View.GONE
        preparedButton.isEnabled = !activity.busy
    }

    fun renderRunPaging(unlocked: Boolean) {
        moreRunsButton.visibility = if (unlocked && showingRuns && selectedRunId == null && !runPage?.nextAfter.isNullOrEmpty()) View.VISIBLE else View.GONE
        moreRunsButton.isEnabled = !activity.busy
        morePreparedButton.visibility = if (unlocked && showingPrepared && selectedPrepared == null && !preparedPage?.nextAfter.isNullOrEmpty()) View.VISIBLE else View.GONE
        morePreparedButton.isEnabled = !activity.busy
    }

    fun clearRunSession() {
        if (linkedRunSession != null) sessionScreen.target = null
        linkedRunSession = null
    }

    fun restoreLinkedRunSession(linked: PhoneRunSessionTarget?) {
        linkedRunSession = linked
    }

    fun clearRuns() {
        if (showingRuns) activity.conversation.removeAllViews()
        showingRuns = false
        runPage = null
        runAfter = null
        selectedRunId = null
        selectedSavedResult = null
    }

    fun restoreAttentionTarget(runId: String?, resultId: String?) {
        showingRuns = runId != null
        selectedRunId = runId
        selectedSavedResult = resultId
    }

    fun refreshPrepared(interaction: Boolean = true) {
        val selected = selectedPrepared
        if (selected == null) readPreparedPage(if (interaction) null else preparedAfter, interaction)
        else readPreparedDetail(selected, interaction)
    }

    fun clearPagesOnFailure() {
        preparedPage = null
        runPage = null
    }

    fun clearRunsForLock() {
        clearRuns()
        attention.attentionRunId?.let { restoreAttentionTarget(it, attention.attentionResultId) }
    }

    private fun showRuns() {
        voice.stopVoicePlayback()
        voice.showingVoice = false
        clearRunSession()
        sessionScreen.cancelRefresh()
        attention.clearRunTarget()
        clearPrepared()
        offline.showingOffline = false
        actionHistory.closeHistory()
        sessionScreen.clearBrowseForReview()
        composer.closeDraftList()
        showingRuns = true
        runPage = null
        runAfter = null
        selectedRunId = null
        selectedSavedResult = null
        activity.conversation.removeAllViews()
        readRunPage()
    }

    fun readSelectedRun(interaction: Boolean = true) {
        val run = selectedRunId
        val result = selectedSavedResult
        if (run == null) readRunPage(runAfter, interaction)
        else if (result == null) readRun(run, interaction = interaction)
        else readSavedReview(run, result, interaction = interaction)
    }

    private fun readRunPage(after: String? = null, interaction: Boolean = true) {
        val current = authority.period ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            activity.lockWorkspace(preserveAct = false)
            activity.render(R.string.phone_unavailable)
            return
        }
        authority.task({ maySend ->
            activity.client.listRuns(current, SystemClock.elapsedRealtime(), after, interaction) {
                activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (activity.foreground) activity.showFailure(outcome) }) { page, _ ->
            activity.busy = false
            if (!activity.foreground) return@task
            val now = SystemClock.elapsedRealtime()
            val bindingChanged = pairing.binding() != binding
            if (bindingChanged || authority.period !== current ||
                !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                if (bindingChanged) activity.lockWorkspace(preserveAct = false)
                else activity.renewReadWorkspace()
                return@task
            }
            runPage = page
            runAfter = after
            selectedRunId = null
            selectedSavedResult = null
            authority.scheduleExpiry()
            activity.render()
            activity.conversation.removeAllViews()
            activity.conversation.visibility = View.VISIBLE
            if (page.items.isEmpty()) activity.conversation.addView(TextView(activity).apply { text = activity.getString(R.string.phone_no_runs) })
            for (item in page.items) {
                activity.conversation.addView(Button(activity).apply {
                    text = activity.getString(R.string.phone_run_row, item.runId, item.revision, phoneRunState(activity, item.state))
                    setOnClickListener {
                        selectedRunId = item.runId
                        runPage = null
                        activity.conversation.removeAllViews()
                        activity.withNetwork { readRun(item.runId, item.revision) }
                    }
                })
            }
        }
    }

    private fun readRun(runId: String, expectedRevision: Long = 0, interaction: Boolean = true) {
        val current = authority.period ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            activity.lockWorkspace(preserveAct = false)
            activity.render(R.string.phone_unavailable)
            return
        }
        authority.task({ maySend ->
            val permitted = { activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime()) }
            when (val detail = activity.client.readRun(current, runId, expectedRevision, SystemClock.elapsedRealtime(), interaction, permitted)) {
                is PhoneControlResult.Failure -> detail
                is PhoneControlResult.Value -> {
                    when (val live = activity.client.readRunLive(current, runId, detail.value.run.summary.revision,
                        SystemClock.elapsedRealtime(), false, permitted)) {
                        is PhoneControlResult.Value -> PhoneControlResult.Value(detail.value to live.value)
                        is PhoneControlResult.Failure -> if (live.outcome == PhoneControlOutcome.UNAVAILABLE)
                            PhoneControlResult.Value(detail.value to null) else live
                    }
                }
            }
        }, { outcome -> if (activity.foreground) activity.showFailure(outcome) }) { result, _ ->
            activity.busy = false
            if (!activity.foreground || !showingRuns || selectedRunId != runId) return@task
            val now = SystemClock.elapsedRealtime()
            val bindingChanged = pairing.binding() != binding
            if (bindingChanged || authority.period !== current ||
                !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                if (bindingChanged) activity.lockWorkspace(preserveAct = false)
                else activity.renewReadWorkspace()
                return@task
            }
            authority.scheduleExpiry()
            activity.render()
            activity.conversation.removeAllViews()
            for (view in phoneRunDetailViews(activity, result.first.run)) activity.conversation.addView(view)
            for (view in phoneRunLiveViews(activity, result.second) { openRunSession(it) }) activity.conversation.addView(view)
            activity.conversation.visibility = View.VISIBLE
        }
    }

    private fun readSavedReview(runId: String, resultId: String, revision: String? = null,
        cursor: PhoneSavedCursor? = null, interaction: Boolean = true) {
        val current = authority.period ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            activity.lockWorkspace(preserveAct = false)
            activity.render(R.string.phone_unavailable)
            return
        }
        activity.conversation.removeAllViews()
        authority.task({ maySend ->
            activity.client.readSavedReview(current, runId, resultId, revision, cursor, SystemClock.elapsedRealtime(), interaction) {
                activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (activity.foreground) activity.showFailure(outcome) }) { reply, _ ->
            activity.busy = false
            if (!activity.foreground || !showingRuns || selectedRunId != runId || selectedSavedResult != resultId) return@task
            val now = SystemClock.elapsedRealtime()
            val bindingChanged = pairing.binding() != binding
            if (bindingChanged || authority.period !== current ||
                !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                if (bindingChanged) activity.lockWorkspace(preserveAct = false)
                else activity.renewReadWorkspace()
                return@task
            }
            authority.scheduleExpiry()
            activity.render()
            activity.conversation.removeAllViews()
            for (view in phoneSavedReviewViews(activity, reply.review) { next ->
                activity.withNetwork { readSavedReview(runId, resultId, reply.review.revision, next) }
            }) activity.conversation.addView(view)
            activity.conversation.visibility = View.VISIBLE
        }
    }

    private fun openRunSession(selected: PhoneRunSessionTarget) {
        val current = authority.period ?: return
        if (!activity.foreground || !showingRuns || selectedRunId != selected.runId || !current.isActive(SystemClock.elapsedRealtime())) return
        clearRuns()
        linkedRunSession = selected
        sessionScreen.selectTarget(selected.session, null)
        activity.conversation.removeAllViews()
        activity.withNetwork { sessionScreen.readTarget() }
    }

    fun clearPrepared() {
        if (showingPrepared) activity.conversation.removeAllViews()
        showingPrepared = false
        preparedPage = null
        preparedAfter = null
        selectedPrepared = null
    }

    private fun showPrepared() {
        voice.stopVoicePlayback()
        voice.showingVoice = false
        clearRunSession()
        sessionScreen.cancelRefresh()
        attention.clearRunTarget()
        clearRuns()
        offline.showingOffline = false
        actionHistory.closeHistory()
        sessionScreen.clearBrowseForReview()
        composer.closeDraftList()
        showingPrepared = true
        preparedPage = null
        preparedAfter = null
        selectedPrepared = null
        activity.conversation.removeAllViews()
        readPreparedPage()
    }

    private fun readPreparedPage(after: String? = null, interaction: Boolean = true) {
        val current = authority.period ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            activity.lockWorkspace(preserveAct = false)
            activity.render(R.string.phone_unavailable)
            return
        }
        authority.task({ maySend ->
            activity.client.listPrepared(current, SystemClock.elapsedRealtime(), after, interaction) {
                activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (activity.foreground) activity.showFailure(outcome) }) { page, _ ->
            activity.busy = false
            if (!activity.foreground) return@task
            val now = SystemClock.elapsedRealtime()
            val bindingChanged = pairing.binding() != binding
            if (bindingChanged || authority.period !== current ||
                !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                if (bindingChanged) activity.lockWorkspace(preserveAct = false)
                else activity.renewReadWorkspace()
                return@task
            }
            preparedPage = page
            preparedAfter = after
            selectedPrepared = null
            authority.scheduleExpiry()
            activity.render()
            activity.conversation.removeAllViews()
            activity.conversation.visibility = View.VISIBLE
            if (page.items.isEmpty()) activity.conversation.addView(TextView(activity).apply { text = activity.getString(R.string.phone_no_prepared) })
            for (item in page.items) {
                activity.conversation.addView(Button(activity).apply {
                    text = activity.getString(R.string.phone_prepared_row, item.runId, item.revision)
                    setOnClickListener {
                        selectedPrepared = item
                        preparedPage = null
                        activity.conversation.removeAllViews()
                        activity.withNetwork { readPreparedDetail(item) }
                    }
                })
            }
        }
    }

    private fun readPreparedDetail(selected: PhonePreparedSummary, interaction: Boolean = true) {
        val current = authority.period ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            activity.lockWorkspace(preserveAct = false)
            activity.render(R.string.phone_unavailable)
            return
        }
        authority.task({ maySend ->
            activity.client.readPrepared(current, selected, SystemClock.elapsedRealtime(), interaction) {
                activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (activity.foreground) activity.showFailure(outcome) }) { detail, _ ->
            activity.busy = false
            if (!activity.foreground) return@task
            val now = SystemClock.elapsedRealtime()
            val bindingChanged = pairing.binding() != binding
            if (bindingChanged || authority.period !== current ||
                !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                if (bindingChanged) activity.lockWorkspace(preserveAct = false)
                else activity.renewReadWorkspace()
                return@task
            }
            authority.scheduleExpiry()
            activity.render()
            activity.conversation.removeAllViews()
            for (view in phonePreparedDetailViews(activity, selected, detail.detail)) activity.conversation.addView(view)
            activity.conversation.visibility = View.VISIBLE
        }
    }
}

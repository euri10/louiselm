package dev.louiselm.capture

import android.app.AlertDialog
import android.graphics.Typeface
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.os.SystemClock
import android.text.TextUtils
import android.text.format.DateUtils
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import java.io.IOException
import java.text.DateFormat
import java.util.Date
import java.util.concurrent.atomic.AtomicReference

private data class VoicePreparation(val pending: PendingPhoneVoice?, val save: PhoneDraftSave?)

private data class PhoneVoiceScan(val pending: Boolean, val filled: List<PhoneDraft>)

/**
 * Owns recording, playback and durable transcription-job polling for one Activity.
 * Stop and cancellation are forwarded by the Activity lifecycle.
 */
internal class PhoneVoiceControls(private val activity: PhoneControlActivity) {
    private val actionHistory get() = activity.actionHistory
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val sessionScreen get() = activity.sessionScreen

    private val pendingVoicePreparation = AtomicReference<PendingPhoneVoice?>()
    private val pendingVoicePlayer = AtomicReference<MediaPlayer?>()
    private var voiceJobsRunning = false
    private var voiceJobsAgain = false
    private val voiceRetry = Runnable { resumeVoiceJobs() }
    private lateinit var voiceHeading: TextView
    private lateinit var route: TextView
    private lateinit var voicePanel: LinearLayout
    private lateinit var voiceStatus: TextView
    private lateinit var voiceButton: Button
    private lateinit var voicePlaybackStop: Button
    var voicePreparing = false
        private set
    private var voicePreparationEpoch = 0L
    var voiceSaving = false
        private set
    private var voiceRecorder: MediaRecorder? = null
    private var voicePending: PendingPhoneVoice? = null
    private var voiceStartedAt = 0L
    @Volatile var showingVoice = false
    private var voicePlayer: MediaPlayer? = null
    private var voicePlaybackPreparing = false
    private var voicePlaybackEpoch = 0L

    val recording: Boolean get() = voiceRecorder != null

    fun clearIdleStatus() {
        if (!recording) voiceStatus.text = ""
    }

    fun showPermissionDenied() {
        voiceStatus.setText(R.string.phone_voice_permission_denied)
    }

    fun hideVoiceControls() {
        voicePanel.visibility = View.GONE
        voicePlaybackStop.visibility = View.GONE
    }

    fun addPlaybackControl(add: (View) -> Unit) {
        voicePlaybackStop = Button(activity).apply { text = activity.getString(R.string.phone_voice_stop_playback); setOnClickListener { stopVoicePlayback(); activity.render() } }
        add(voicePlaybackStop)
    }

    fun addVoiceControls(add: (View) -> Unit) {
        val spacing = (16 * activity.resources.displayMetrics.density).toInt()
        voicePanel = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(0, spacing, 0, 0)
            visibility = View.GONE
        }
        voiceHeading = TextView(activity).apply {
            setText(R.string.phone_voice_heading)
            label(18, true)
            isAccessibilityHeading = true
        }
        voicePanel.addView(voiceHeading)
        route = TextView(activity).apply { label(15, ink = MUTED) }
        voicePanel.addView(route)
        voiceStatus = TextView(activity)
        voicePanel.addView(voiceStatus)
        voiceButton = Button(activity).apply {
            setCompoundDrawablesRelativeWithIntrinsicBounds(R.drawable.ic_mic, 0, 0, 0)
            setOnClickListener { if (voiceRecorder != null) stopVoice(true) else requestVoiceRecording() }
        }
        voicePanel.addView(voiceButton)
        add(voicePanel)
    }

    fun renderVoiceControls(showComposer: Boolean) {
        voicePlaybackStop.visibility = if (activity.foreground && composer.showingSaved && voicePlayer != null) View.VISIBLE else View.GONE
        val eligibleVoice = voiceEligible()
        val showVoiceControls = activity.foreground && (showComposer && !composer.showingDrafts || voiceRecorder != null)
        voicePanel.visibility = if (showVoiceControls) View.VISIBLE else View.GONE
        val inline = showComposer && composer.inlineVoice && !recording
        voiceHeading.visibility = if (inline) View.GONE else View.VISIBLE
        route.setText(if (inline) R.string.home_voice_route else R.string.phone_voice_route)
        voiceStatus.visibility = if (voiceStatus.text.isEmpty()) View.GONE else View.VISIBLE
        if (inline && voiceButton.parent === voicePanel) {
            voicePanel.removeView(voiceButton)
            voiceButton.setCompoundDrawables(null, null, null, null)
            voiceButton.tool(R.string.phone_voice_start, R.drawable.ic_mic)
            val size = voiceButton.dp(48)
            composer.editorBox.addView(voiceButton, android.widget.FrameLayout.LayoutParams(size, size,
                android.view.Gravity.END or android.view.Gravity.CENTER_VERTICAL).apply { marginEnd = voiceButton.dp(4) })
        } else if (!inline && voiceButton.parent === composer.editorBox) {
            composer.editorBox.removeView(voiceButton)
            voiceButton.transformationMethod = null
            voiceButton.contentDescription = null
            voiceButton.tooltipText = null
            voiceButton.pill(outline = true)
            voiceButton.setCompoundDrawablesRelativeWithIntrinsicBounds(R.drawable.ic_mic, 0, 0, 0)
            voicePanel.addView(voiceButton, -1, -2)
        }
        val label = activity.getString(if (recording) R.string.phone_voice_stop else R.string.phone_voice_start)
        if (voiceButton.text != label) voiceButton.text = label
        voiceButton.isEnabled = voiceRecorder != null || (eligibleVoice && !activity.busy && !voicePreparing && !voiceSaving &&
            composer.writesSettled)
    }

    private fun voiceEligible(): Boolean = activity.foreground && authority.period?.isActive(SystemClock.elapsedRealtime()) == true &&
        composer.draftKey?.isAvailable() == true && composer.draftsReady && !showingVoice && !composer.showingDrafts &&
        !offline.showingOffline && !actionHistory.showingActionHistory &&
        sessionScreen.target != null && sessionScreen.sessionPage != null && composer.draftSource?.target == sessionScreen.target &&
        composer.draftSource?.receiver == authority.period?.grant?.receiverIdentity

    fun requestVoiceRecording() {
        if (!voiceEligible() || activity.busy || voicePreparing || voiceSaving || !composer.writesSettled) return
        val source = composer.draftSource ?: return
        val local = composer.draftKey ?: return
        val online = authority.period ?: return
        if (!activity.requestVoiceMicrophone(source, online, local)) return
        // A draft can be older than the Session's details. The upload needs its Agent and project.
        val recorded = sessionScreen.selectedSource?.takeIf {
            it.receiver == source.receiver && it.target == source.target && it.agent.isNotEmpty() && it.project.isNotEmpty()
        } ?: source
        val key = source.receiver to source.target
        val snapshot = composer.draftSnapshot(source)
        val needsSave = composer.savedDraft(key) != snapshot
        voicePreparing = true
        val preparationEpoch = ++voicePreparationEpoch
        voiceStatus.setText(R.string.phone_voice_preparing)
        authority.task({ mayContinue -> offlineResult {
            val secret = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            val permitted = { activity.foreground && mayContinue() && local.isAvailable() && online.isActive(SystemClock.elapsedRealtime()) }
            if (!permitted()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            if (needsSave) {
                val saved = activity.draftStore.save(snapshot, secret, onlyIfAbsentOrSame = true, mayCommit = permitted)
                if (saved != PhoneDraftSave.SAVED) return@offlineResult PhoneControlResult.Value(VoicePreparation(null, saved))
            }
            val revision = activity.draftStore.revision(snapshot, secret)
                ?: return@offlineResult PhoneControlResult.Value(VoicePreparation(null, PhoneDraftSave.CONFLICT))
            if (!permitted()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            val pending = activity.voiceStore.begin(recorded, activity.draftStore.id(source), revision)
            if (!permitted() || !pendingVoicePreparation.compareAndSet(null, pending)) {
                activity.voiceStore.abort(pending)
                return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            }
            if (!permitted() && pendingVoicePreparation.compareAndSet(pending, null)) {
                activity.voiceStore.abort(pending)
                return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            }
            PhoneControlResult.Value(VoicePreparation(pending, null))
        } }, {
            voicePreparing = false
            activity.busy = false
            if (activity.foreground) {
                voiceStatus.setText(R.string.phone_voice_prepare_failed)
                activity.render()
            }
        }, { result ->
            val pending = (result as? PhoneControlResult.Value)?.value?.pending
            if (pending != null && pendingVoicePreparation.compareAndSet(pending, null)) {
                activity.networkExecutor.execute { activity.voiceStore.abort(pending) }
            }
            if (voicePreparationEpoch == preparationEpoch) voicePreparing = false
        }) { prepared, _ ->
            voicePreparing = false
            activity.busy = false
            val pending = prepared.pending
            if (pending == null) {
                voiceStatus.setText(when (prepared.save) {
                    PhoneDraftSave.BYTE_LIMIT, PhoneDraftSave.COUNT_LIMIT -> R.string.phone_draft_limit
                    PhoneDraftSave.CONFLICT -> R.string.phone_voice_draft_changed
                    else -> R.string.phone_voice_prepare_failed
                })
                activity.render()
                return@task
            }
            if (!pendingVoicePreparation.compareAndSet(pending, null)) return@task
            if (!voiceEligible() || composer.draftKey !== local || authority.period !== online || composer.draftSource != source) {
                activity.networkExecutor.execute { activity.voiceStore.abort(pending) }
                activity.render()
                return@task
            }
            if (needsSave) composer.rememberVoicePreparation(snapshot)
            try {
                voiceRecorder = startCaptureRecorder(pending.recording.file)
                voicePending = pending
                voiceStartedAt = SystemClock.elapsedRealtime()
                voiceStatus.setText(R.string.phone_voice_recording)
            } catch (_: RuntimeException) {
                activity.networkExecutor.execute { activity.voiceStore.abort(pending) }
                voiceStatus.setText(R.string.phone_voice_prepare_failed)
            } catch (_: IOException) {
                activity.networkExecutor.execute { activity.voiceStore.abort(pending) }
                voiceStatus.setText(R.string.phone_voice_prepare_failed)
            }
            activity.render()
        }
    }

    fun cancelVoicePreparation() {
        voicePreparationEpoch++
        if (voicePreparing) {
            activity.generation.incrementAndGet()
            voicePreparing = false
            activity.busy = false
        }
        val pending = pendingVoicePreparation.getAndSet(null) ?: return
        activity.networkExecutor.execute { activity.voiceStore.abort(pending) }
    }

    fun stopVoice(requested: Boolean) {
        val recorder = voiceRecorder ?: return
        val pending = voicePending ?: return
        voiceRecorder = null
        voicePending = null
        val duration = (SystemClock.elapsedRealtime() - voiceStartedAt).coerceAtLeast(1)
        try {
            recorder.stop()
        } catch (_: RuntimeException) {
            recorder.release()
            activity.networkExecutor.execute { pending.lease.close() }
            if (activity.foreground) voiceStatus.setText(R.string.phone_voice_incomplete)
            activity.render()
            return
        }
        recorder.release()
        voiceSaving = true
        val statusToken = activity.generation.get()
        val statusKey = composer.draftKey
        if (activity.foreground) voiceStatus.setText(R.string.phone_voice_saving)
        activity.render()
        activity.networkExecutor.execute {
            val result = offlineResult {
                PhoneControlResult.Value(activity.voiceStore.finish(pending, duration, requested))
            }
            activity.runOnUiThread {
                voiceSaving = false
                if (!activity.foreground || !activity.active(statusToken) || composer.draftKey !== statusKey) return@runOnUiThread
                voiceStatus.setText(when {
                    result !is PhoneControlResult.Value -> R.string.phone_voice_save_failed
                    result.value.bytes > 20L * 1024 * 1024 -> R.string.phone_voice_too_large
                    !requested -> R.string.phone_voice_saved_interrupted
                    else -> R.string.phone_voice_saved
                })
                activity.render()
                if (composer.showingSaved) activity.saved.show()
                if (requested) resumeVoiceJobs()
            }
        }
    }

    /** [absent] holds only recordings that a complete read of the laptop's history did not contain. */
    private class History(val rows: Map<String, PhoneVoiceRow>, val absent: Set<String>)

    /** Keep at most one local page of matches. Missing history never settles an accepted job. */
    private fun history(online: PhoneControlPeriod, records: List<PhoneVoiceRecord>,
        permitted: () -> Boolean): PhoneControlResult<History> {
        val wanted = records.mapTo(mutableSetOf()) { it.id }
        val matches = mutableMapOf<String, PhoneVoiceRow>()
        var cursor: String? = null
        while (wanted.isNotEmpty()) {
            val page = activity.client.voiceHistory(online, SystemClock.elapsedRealtime(), cursor, interaction = false, maySend = permitted)
            val history = when (page) {
                is PhoneControlResult.Value -> page.value
                is PhoneControlResult.Failure -> {
                    // Only the upload itself can establish a refusal. A missing row
                    // leaves an already accepted job protected.
                    if (page.outcome == PhoneControlOutcome.UNSUPPORTED || page.outcome == PhoneControlOutcome.OUT_OF_SCOPE)
                        return PhoneControlResult.Value(History(matches, emptySet()))
                    return page
                }
            }
            for (row in history.records) if (wanted.remove(row.id)) matches[row.id] = row
            cursor = history.nextAfter.takeIf { it.isNotEmpty() } ?: break
            wanted.removeAll { it <= cursor }
        }
        return PhoneControlResult.Value(History(matches, records.map { it.id }.toSet() - matches.keys))
    }

    /** Advance a durable upload, cancellation or retry. True means polling can stop. */
    private fun advanceJob(online: PhoneControlPeriod, record: PhoneVoiceRecord, row: PhoneVoiceRow?, absent: Boolean,
        permitted: () -> Boolean): PhoneControlResult<Boolean> {
        val store = activity.voiceStore
        val operation = when (record.intent) {
            PhoneVoiceIntent.REQUESTED -> {
                // A lost upload reply can outlive the original Session.
                if (row != null) {
                    store.markSubmitted(record.id, permitted)
                    return PhoneControlResult.Value(false)
                }
                if (record.audio == null || record.audio.bytes > 20L * 1024 * 1024) {
                    return PhoneControlResult.Value(store.stopWaiting(record, PhoneVoiceIntent.KEPT, mayCommit = permitted))
                }
                activity.voiceJobs.submit(online, record, permitted)
            }
            PhoneVoiceIntent.CANCEL_PENDING -> activity.voiceJobs.cancel(online, record, permitted)
            PhoneVoiceIntent.RETRY_PENDING -> activity.voiceJobs.retry(online, record, permitted)
            else -> return PhoneControlResult.Value(false)
        }
        if (operation is PhoneControlResult.Failure) {
            // The laptop cannot cancel a recording it never received. Uploads share this executor, so none is under way.
            if (record.intent == PhoneVoiceIntent.CANCEL_PENDING && absent && operation.outcome == PhoneControlOutcome.UNAVAILABLE)
                return PhoneControlResult.Value(store.markCancelled(record.id, permitted))
            val refusal = when (operation.outcome) {
                PhoneControlOutcome.STALE_SUBJECT -> PhoneVoiceIntent.SESSION_GONE
                PhoneControlOutcome.OUT_OF_SCOPE, PhoneControlOutcome.UNSUPPORTED -> PhoneVoiceIntent.REFUSED
                else -> return operation
            }
            val stopped = when {
                record.intent == PhoneVoiceIntent.REQUESTED -> store.stopWaiting(record, refusal, mayCommit = permitted)
                record.intent == PhoneVoiceIntent.RETRY_PENDING && row?.state == "failed" ->
                    store.stopWaiting(record, PhoneVoiceIntent.FAILED, row.failure, permitted)
                else -> false
            }
            return PhoneControlResult.Value(stopped)
        }
        when (record.intent) {
            PhoneVoiceIntent.CANCEL_PENDING -> return PhoneControlResult.Value(store.markCancelled(record.id, permitted))
            PhoneVoiceIntent.REQUESTED -> store.markSubmitted(record.id, permitted)
            PhoneVoiceIntent.RETRY_PENDING -> store.markRetried(record.id, requireNotNull(record.retryOperation), permitted)
        }
        return PhoneControlResult.Value(false)
    }

    /** Resume only durable job intents, under current workspace authority and device-local draft access. */
    fun resumeVoiceJobs() {
        activity.handler.removeCallbacks(voiceRetry)
        if (voiceJobsRunning) { voiceJobsAgain = true; return }
        if (!activity.foreground) return
        val online = authority.period ?: return
        val local = composer.draftKey ?: return
        if (!online.isActive(SystemClock.elapsedRealtime()) || !local.isAvailable()) return
        if (!hasReceiverNetworkAccess(activity)) {
            activity.handler.postDelayed(voiceRetry, 10_000)
            return
        }
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: return
        val token = activity.generation.get()
        val mutation = composer.mutationEpoch
        val draftEpoch = composer.draftEpoch
        val canReview = composer.draftsReady && !composer.hasPendingWrites
        val draftSnapshot = composer.savedDraftSnapshot()
        val permitted = { activity.foreground && activity.active(token) && authority.period === online && composer.draftKey === local &&
            composer.mutationEpoch == mutation && pairing.binding() == binding && hasReceiverNetworkAccess(activity) &&
            online.isActive(SystemClock.elapsedRealtime()) && local.isAvailable() }
        voiceJobsRunning = true
        activity.networkExecutor.execute {
            val result = offlineResult {
                var cursor: String? = null
                var pending = false
                val filled = mutableListOf<PhoneDraft>()
                do {
                    if (!permitted()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                    val page = activity.voiceStore.list(cursor)
                    val active = page.records.filter { it.jobActive && it.source.receiver == online.grant.receiverIdentity }
                    val laptop = when (val history = history(online, active, permitted)) {
                        is PhoneControlResult.Failure -> return@offlineResult history
                        is PhoneControlResult.Value -> history.value
                    }
                    for (record in active) {
                        if (!permitted()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                        // A requested cancellation is always sent, whatever the job did meanwhile.
                        val row = laptop.rows[record.id]?.takeIf { record.intent != PhoneVoiceIntent.CANCEL_PENDING }
                        if (row != null) {
                            if (row.target != record.source.target || row.project != record.source.project || row.agent != record.source.agent) {
                                pending = true
                                continue
                            }
                            if (row.state == "cancelled") {
                                if (!activity.voiceStore.stopWaiting(record, PhoneVoiceIntent.CANCELLED, mayCommit = permitted)) pending = true
                                continue
                            }
                            if (row.state == "failed" && record.intent != PhoneVoiceIntent.RETRY_PENDING) {
                                if (!activity.voiceStore.stopWaiting(record, PhoneVoiceIntent.FAILED, row.failure, permitted)) pending = true
                                continue
                            }
                        }
                        if (record.intent == PhoneVoiceIntent.ACCEPTED) {
                            if (row?.state != "completed" || !row.hasResult || !canReview) { pending = true; continue }
                            when (val result = activity.client.voiceResult(online, row, SystemClock.elapsedRealtime(), interaction = false, maySend = permitted)) {
                                is PhoneControlResult.Failure -> {
                                    if (result.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.EXPIRED,
                                            PhoneControlOutcome.UNAUTHENTICATED)) return@offlineResult result
                                    pending = true
                                }
                                is PhoneControlResult.Value -> {
                                    val transcript = result.value
                                    if (transcript.receiver != record.source.receiver || transcript.draft != record.draftId ||
                                        transcript.revision != record.draftRevision) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED)
                                    val previous = draftSnapshot[record.source.receiver to record.source.target]
                                    val text = transcript.text
                                    // The key names the Session. The draft may still carry older labels for it.
                                    if (text != null && previous?.text?.isEmpty() == true) {
                                        val secret = local.key()
                                            ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                                        val saved = activity.draftStore.fillVoiceTranscript(previous.source, record.draftRevision, text, secret) {
                                            permitted() && composer.draftEpoch == draftEpoch
                                        }
                                        if (saved == PhoneDraftSave.CANCELLED) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                                        if (saved == PhoneDraftSave.SAVED) filled.add(previous.copy(text = text))
                                    }
                                    if (!activity.voiceStore.markReady(record.id, text ?: transcript.firstPage.text, permitted)) pending = true
                                }
                            }
                            continue
                        }
                        when (val progress = advanceJob(online, record, row, record.id in laptop.absent, permitted)) {
                            is PhoneControlResult.Value -> if (!progress.value) pending = true
                            is PhoneControlResult.Failure -> {
                                if (progress.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.EXPIRED,
                                        PhoneControlOutcome.UNAUTHENTICATED)) return@offlineResult progress
                                pending = true
                            }
                        }
                    }
                    cursor = page.next
                } while (cursor != null)
                PhoneControlResult.Value(PhoneVoiceScan(pending, filled))
            }
            activity.runOnUiThread {
                voiceJobsRunning = false
                if (!activity.foreground || authority.period !== online || composer.draftKey !== local) return@runOnUiThread
                if (result is PhoneControlResult.Failure && activity.active(token) && result.outcome in setOf(
                        PhoneControlOutcome.REVOKED, PhoneControlOutcome.EXPIRED, PhoneControlOutcome.UNAUTHENTICATED)) {
                    activity.showFailure(result.outcome)
                    return@runOnUiThread
                }
                if (result is PhoneControlResult.Value && activity.active(token) && composer.mutationEpoch == mutation && composer.draftEpoch == draftEpoch) {
                    for (draft in result.value.filled) composer.rememberVoiceFill(draft, updateEditor = true)
                    if (result.value.filled.isNotEmpty()) activity.render()
                }
                if (voiceJobsAgain) {
                    voiceJobsAgain = false
                    activity.handler.post(voiceRetry)
                } else if (result !is PhoneControlResult.Value || result.value.pending) activity.handler.postDelayed(voiceRetry, 10_000)
                if (activity.active(token)) activity.saved.refreshList()
            }
        }
    }

    fun voiceRow(recording: PhoneVoiceRecord): LinearLayout {
        val source = recording.source
        val sessionName = source.name.ifBlank { activity.getString(R.string.phone_voice_unnamed_session) }
        val shortId = recording.id.take(8)
        val audio = recording.audio
        val status = when {
            audio == null -> R.string.phone_voice_incomplete
            audio.bytes > 20L * 1024 * 1024 -> R.string.phone_voice_too_large
            !recording.sendable -> R.string.phone_voice_no_session
            recording.intent == PhoneVoiceIntent.UNDECIDED -> R.string.phone_voice_choose
            recording.intent == PhoneVoiceIntent.KEPT -> R.string.phone_voice_kept
            recording.intent == PhoneVoiceIntent.ACCEPTED -> R.string.phone_voice_job_accepted
            recording.intent == PhoneVoiceIntent.READY -> R.string.phone_voice_job_ready
            recording.intent == PhoneVoiceIntent.RETRY_PENDING -> R.string.phone_voice_job_retry_pending
            recording.intent == PhoneVoiceIntent.CANCEL_PENDING -> R.string.phone_voice_job_cancel_pending
            recording.intent == PhoneVoiceIntent.CANCELLED -> R.string.phone_voice_job_cancelled
            recording.intent == PhoneVoiceIntent.FAILED -> R.string.phone_voice_state_failed
            recording.intent == PhoneVoiceIntent.REFUSED -> R.string.phone_voice_refused
            recording.intent == PhoneVoiceIntent.SESSION_GONE -> R.string.phone_voice_session_gone
            else -> R.string.phone_voice_unavailable
        }
        val spacing = (8 * activity.resources.displayMetrics.density).toInt()
        val row = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(0, spacing, 0, spacing)
        }
        row.addView(TextView(activity).apply {
            text = sessionName
            label(20, true)
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            isAccessibilityHeading = true
        })
        row.addView(TextView(activity).apply {
            text = if (audio == null) activity.getString(R.string.phone_voice_recording_short, shortId)
            else activity.getString(R.string.phone_voice_recording_timed, shortId,
                DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT).format(Date(audio.recordedAtMs)),
                DateUtils.formatElapsedTime(audio.durationMs / 1000))
        })
        row.addView(TextView(activity).apply {
            setText(status)
            label(16, ink = MUTED)
            pad(0, 12)
        })

        if (audio == null && recording.jobActive) row.addView(TextView(activity).apply { setText(R.string.saved_voice_busy) })
        recording.failure?.takeIf { it.isNotBlank() }?.let { failure ->
            row.addView(TextView(activity).apply {
                text = failure
                label(16, ink = MUTED)
            })
        }

        fun action(label: Int, click: () -> Unit) = Button(activity).apply {
            isAllCaps = false
            pill(outline = true)
            setText(label)
            contentDescription = activity.getString(R.string.phone_voice_row_action, text, sessionName, shortId)
            setOnClickListener {
                if (row.isShown && composer.showingSaved && !activity.busy && activity.deviceUsable()) {
                    activity.closeMenu()
                    click()
                }
            }
        }
        val bar = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL }
        fun addToBar(button: Button) {
            bar.addView(button, LinearLayout.LayoutParams(-1, -2).apply { bottomMargin = bar.dp(8) })
        }
        if (audio != null) addToBar(action(R.string.phone_voice_play) { playVoice(recording.id) })
        if (recording.intent == PhoneVoiceIntent.FAILED && authority.period?.grant?.receiverIdentity == source.receiver) {
            addToBar(action(R.string.phone_voice_try_again) {
                activity.voiceArchive.retryVoice(recording.id, source.target, source.project, source.agent)
            })
        }
        addToBar(action(R.string.phone_voice_details) { showRecordingDetails(recording) })
        row.addView(bar)
        if (audio != null && recording.sendable && recording.intent in setOf(PhoneVoiceIntent.UNDECIDED, PhoneVoiceIntent.KEPT)) {
            row.addView(action(R.string.phone_voice_request) { chooseVoice(recording.id, true) })
            if (recording.intent == PhoneVoiceIntent.UNDECIDED) {
                row.addView(action(R.string.phone_voice_keep) { chooseVoice(recording.id, false) })
            }
        }
        return row
    }

    private fun showRecordingDetails(recording: PhoneVoiceRecord) {
        val source = recording.source
        val dialog = AlertDialog.Builder(activity).setTitle(R.string.phone_voice_details_title)
            .setMessage(activity.getString(R.string.phone_voice_details_text, recording.id, source.name, source.agent,
                source.project, source.receiver, source.target.controllerId, source.target.subjectId))
            .setPositiveButton(android.R.string.ok, null).create()
        activity.showReview(dialog)
    }

    private fun chooseVoice(id: String, transcribe: Boolean) {
        authority.task({ mayContinue -> offlineResult {
            val changed = activity.voiceStore.choose(id, transcribe) {
                activity.foreground && mayContinue()
            }
            if (changed) PhoneControlResult.Value(Unit) else PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        } }, {
            activity.busy = false
            if (activity.foreground) activity.render(R.string.phone_voice_save_failed)
        }) { _, _ ->
            activity.busy = false
            if (activity.foreground && composer.showingSaved) activity.saved.show()
            if (transcribe) resumeVoiceJobs()
        }
    }

    fun playVoice(id: String) {
        stopVoicePlayback()
        val playbackEpoch = voicePlaybackEpoch
        voicePlaybackPreparing = true
        authority.task({ mayContinue -> offlineResult {
            if (!activity.foreground || !mayContinue()) {
                return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            }
            val original = activity.voiceStore.original(id) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            val player = MediaPlayer()
            try {
                player.setDataSource(original.audio.absolutePath)
                player.prepare()
            } catch (error: IOException) {
                player.release()
                throw error
            } catch (error: RuntimeException) {
                player.release()
                throw error
            }
            val permitted = { activity.foreground && mayContinue() }
            if (!permitted() || !pendingVoicePlayer.compareAndSet(null, player)) {
                player.release()
                return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            }
            if (!permitted() && pendingVoicePlayer.compareAndSet(player, null)) {
                player.release()
                return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            }
            PhoneControlResult.Value(player)
        } }, {
            voicePlaybackPreparing = false
            activity.busy = false
            if (activity.foreground) activity.render(R.string.phone_voice_play_failed)
        }, { result ->
            val player = (result as? PhoneControlResult.Value)?.value
            if (player != null && pendingVoicePlayer.compareAndSet(player, null)) player.release()
            if (voicePlaybackEpoch == playbackEpoch) voicePlaybackPreparing = false
        }) { _, _ ->
            voicePlaybackPreparing = false
            activity.busy = false
            val player = pendingVoicePlayer.getAndSet(null) ?: return@task
            if (!activity.foreground || !composer.showingSaved) {
                player.release()
                return@task
            }
            voicePlayer = player
            player.setOnCompletionListener {
                if (voicePlayer === it) {
                    stopVoicePlayback()
                    if (activity.foreground) activity.render()
                }
            }
            player.setOnErrorListener { _, _, _ ->
                stopVoicePlayback()
                if (activity.foreground) activity.render(R.string.phone_voice_play_failed)
                true
            }
            try {
                player.start()
                activity.render(R.string.phone_voice_playing)
            } catch (_: IllegalStateException) {
                stopVoicePlayback()
                activity.render(R.string.phone_voice_play_failed)
            }
        }
    }

    fun stopVoicePlayback() {
        voicePlaybackEpoch++
        if (voicePlaybackPreparing) {
            activity.generation.incrementAndGet()
            voicePlaybackPreparing = false
            activity.busy = false
        }
        pendingVoicePlayer.getAndSet(null)?.release()
        voicePlayer?.release()
        voicePlayer = null
    }
}

package dev.louiselm.capture

import android.app.AlertDialog
import android.graphics.Typeface
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.os.SystemClock
import android.text.TextUtils
import android.text.format.DateUtils
import android.view.View
import android.view.ViewGroup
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
    private val runReview get() = activity.runReview
    private val sessionScreen get() = activity.sessionScreen
    private val sessionSelection get() = activity.sessionSelection
    private val voiceArchive get() = activity.voiceArchive

    private val pendingVoicePreparation = AtomicReference<PendingPhoneVoice?>()
    private val pendingVoicePlayer = AtomicReference<MediaPlayer?>()
    private var voiceJobsRunning = false
    private var voiceJobsAgain = false
    private val voiceRetry = Runnable { resumeVoiceJobs() }
    private lateinit var voicePanel: LinearLayout
    private lateinit var voiceStatus: TextView
    private lateinit var voiceButton: Button
    private lateinit var voiceListButton: Button
    private lateinit var voiceArchiveButton: Button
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
    @Volatile var showingVoiceArchive = false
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
        voiceListButton.visibility = View.GONE
        voiceArchiveButton.visibility = View.GONE
        voicePlaybackStop.visibility = View.GONE
    }

    fun addVoiceTools(addTool: (Button, () -> Unit) -> Unit) {
        voiceListButton = Button(activity).apply { text = activity.getString(R.string.phone_voice_list) }
        addTool(voiceListButton) { sessionSelection.clearSelection(); showVoiceRecordings() }
        voiceArchiveButton = Button(activity).apply { setText(R.string.phone_voice_archive) }
        addTool(voiceArchiveButton) { activity.withNetwork { sessionSelection.clearSelection(); voiceArchive.showVoiceArchive() } }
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
        voicePanel.addView(TextView(activity).apply {
            setText(R.string.phone_voice_heading)
            textSize = 18f
            setTypeface(typeface, Typeface.BOLD)
            isAccessibilityHeading = true
        })
        voicePanel.addView(TextView(activity).apply { setText(R.string.phone_voice_route) })
        voiceStatus = TextView(activity)
        voicePanel.addView(voiceStatus)
        voiceButton = Button(activity).apply {
            setOnClickListener { if (voiceRecorder != null) stopVoice(true) else requestVoiceRecording() }
        }
        voicePanel.addView(voiceButton)
        add(voicePanel)
    }

    fun renderVoiceControls(unlocked: Boolean, draftAvailable: Boolean, showComposer: Boolean) {
        voiceListButton.visibility = if (activity.foreground && activity.deviceUsable()) View.VISIBLE else View.GONE
        voiceListButton.isEnabled = !activity.busy && voiceRecorder == null && !voiceSaving && !voicePreparing
        voiceArchiveButton.visibility = if (activity.foreground && draftAvailable && unlocked) View.VISIBLE else View.GONE
        voiceArchiveButton.isEnabled = !activity.busy && voiceRecorder == null && !voiceSaving && !voicePreparing
        voicePlaybackStop.visibility = if (activity.foreground && showingVoice && voicePlayer != null) View.VISIBLE else View.GONE
        val eligibleVoice = voiceEligible()
        val showVoiceControls = activity.foreground && (showComposer || voiceRecorder != null)
        voicePanel.visibility = if (showVoiceControls) View.VISIBLE else View.GONE
        val label = activity.getString(if (voiceRecorder != null) R.string.phone_voice_stop else R.string.phone_voice_start)
        if (voiceButton.text != label) voiceButton.text = label
        voiceButton.isEnabled = voiceRecorder != null || (eligibleVoice && !activity.busy && !voicePreparing && !voiceSaving &&
            composer.writesSettled)
    }

    private fun voiceEligible(): Boolean = activity.foreground && authority.period?.isActive(SystemClock.elapsedRealtime()) == true &&
        composer.draftKey?.isAvailable() == true && composer.draftsReady && !showingVoice && !composer.showingDrafts &&
        !offline.showingOffline && !actionHistory.showingActionHistory && !runReview.showingPrepared && !runReview.showingRuns && runReview.linkedRunSession == null &&
        sessionScreen.target != null && sessionScreen.sessionPage != null && composer.draftSource?.target == sessionScreen.target &&
        composer.draftSource?.receiver == authority.period?.grant?.receiverIdentity

    fun requestVoiceRecording() {
        if (!voiceEligible() || activity.busy || voicePreparing || voiceSaving || !composer.writesSettled) return
        val source = composer.draftSource ?: return
        val local = composer.draftKey ?: return
        val online = authority.period ?: return
        if (!activity.requestVoiceMicrophone(source, online, local)) return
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
            val pending = activity.voiceStore.begin(source, activity.draftStore.id(source), revision)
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
                if (showingVoice) showVoiceRecordings()
                if (requested) resumeVoiceJobs()
            }
        }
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
                    for (record in page.records) {
                        if (!permitted()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                        if (record.source.receiver != online.grant.receiverIdentity) continue
                        if (record.intent == PhoneVoiceIntent.ACCEPTED) {
                            if (!canReview) { pending = true; continue }
                            val row = PhoneVoiceRow(record.id, record.source.target, record.source.project, record.source.agent, true, "completed", "")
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
                                    if (text != null && previous?.source == record.source && previous.text.isEmpty()) {
                                        val secret = local.key()
                                            ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                                        val saved = activity.draftStore.fillVoiceTranscript(record.source, record.draftRevision, text, secret) {
                                            permitted() && composer.draftEpoch == draftEpoch
                                        }
                                        if (saved == PhoneDraftSave.CANCELLED) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                                        if (saved == PhoneDraftSave.SAVED) filled.add(previous.copy(text = text))
                                    }
                                    if (!activity.voiceStore.markReady(record.id, permitted)) pending = true
                                }
                            }
                            continue
                        }
                        val operation = when (record.intent) {
                            PhoneVoiceIntent.REQUESTED -> {
                                if (record.audio == null || record.audio.bytes > 20L * 1024 * 1024) continue
                                activity.voiceJobs.submit(online, record, permitted)
                            }
                            PhoneVoiceIntent.CANCEL_PENDING -> activity.voiceJobs.cancel(online, record, permitted)
                            PhoneVoiceIntent.RETRY_PENDING -> activity.voiceJobs.retry(online, record, permitted)
                            else -> continue
                        }
                        when (operation) {
                            is PhoneControlResult.Value -> {
                                val stored = when (record.intent) {
                                    PhoneVoiceIntent.REQUESTED -> activity.voiceStore.markSubmitted(record.id, permitted)
                                    PhoneVoiceIntent.CANCEL_PENDING -> activity.voiceStore.markCancelled(record.id, permitted)
                                    PhoneVoiceIntent.RETRY_PENDING -> activity.voiceStore.markRetried(record.id, requireNotNull(record.retryOperation), permitted)
                                    else -> false
                                }
                                if (!stored) pending = true
                                if (record.intent == PhoneVoiceIntent.REQUESTED || record.intent == PhoneVoiceIntent.RETRY_PENDING) pending = true
                            }
                            is PhoneControlResult.Failure -> {
                                if (operation.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.EXPIRED,
                                        PhoneControlOutcome.UNAUTHENTICATED)) return@offlineResult operation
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
                if (activity.active(token) && showingVoice && !showingVoiceArchive) showVoiceRecordings()
            }
        }
    }

    fun showVoiceRecordings(after: String? = null) {
        if (!activity.foreground || !activity.deviceUsable()) return
        stopVoicePlayback()
        showingVoice = true
        showingVoiceArchive = false
        voiceArchive.clearVoiceReview()
        composer.showingDrafts = false
        offline.showingOffline = false
        sessionScreen.cancelRefresh()
        authority.task({ mayContinue -> offlineResult {
            if (!activity.foreground || !mayContinue()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            PhoneControlResult.Value(activity.voiceStore.list(after))
        } }, {
            activity.busy = false
            if (activity.foreground) activity.render(R.string.phone_voice_load_failed)
        }) { listing, _ ->
            activity.busy = false
            if (!activity.foreground || !showingVoice || showingVoiceArchive) return@task
            activity.render()
            activity.conversation.removeAllViews()
            activity.conversation.visibility = View.VISIBLE
            if (listing.records.isEmpty() && listing.damaged == 0) activity.conversation.addView(TextView(activity).apply { setText(R.string.phone_voice_empty) })
            if (listing.damaged > 0) activity.conversation.addView(TextView(activity).apply { setText(R.string.phone_voice_damaged) })
            for (recording in listing.records) activity.conversation.addView(voiceRow(recording))
            if (after != null) activity.conversation.addView(Button(activity).apply {
                setText(R.string.phone_voice_first)
                setOnClickListener { showVoiceRecordings() }
            })
            listing.next?.let { cursor -> activity.conversation.addView(Button(activity).apply {
                setText(R.string.phone_voice_next)
                setOnClickListener { showVoiceRecordings(cursor) }
            }) }
        }
    }

    private fun voiceRow(recording: PhoneVoiceRecord): LinearLayout {
        val source = recording.source
        val sessionName = source.name.ifBlank { activity.getString(R.string.phone_voice_unnamed_session) }
        val shortId = recording.id.take(8)
        val audio = recording.audio
        val status = when {
            audio == null -> R.string.phone_voice_incomplete
            audio.bytes > 20L * 1024 * 1024 -> R.string.phone_voice_too_large
            recording.intent == PhoneVoiceIntent.UNDECIDED -> R.string.phone_voice_choose
            recording.intent == PhoneVoiceIntent.KEPT -> R.string.phone_voice_kept
            recording.intent == PhoneVoiceIntent.ACCEPTED -> R.string.phone_voice_job_accepted
            recording.intent == PhoneVoiceIntent.READY -> R.string.phone_voice_job_ready
            recording.intent == PhoneVoiceIntent.RETRY_PENDING -> R.string.phone_voice_job_retry_pending
            recording.intent == PhoneVoiceIntent.CANCEL_PENDING -> R.string.phone_voice_job_cancel_pending
            recording.intent == PhoneVoiceIntent.CANCELLED -> R.string.phone_voice_job_cancelled
            else -> R.string.phone_voice_unavailable
        }
        val spacing = (8 * activity.resources.displayMetrics.density).toInt()
        val row = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(0, spacing, 0, spacing)
        }
        row.addView(TextView(activity).apply {
            text = sessionName
            textSize = 18f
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
        row.addView(TextView(activity).apply { setText(status) })

        fun action(label: Int, click: () -> Unit) = Button(activity).apply {
            isAllCaps = false
            setText(label)
            contentDescription = activity.getString(R.string.phone_voice_row_action, text, sessionName, shortId)
            setOnClickListener {
                if (activity.foreground && activity.deviceUsable() && showingVoice && !showingVoiceArchive &&
                    row.parent === activity.conversation) click()
            }
        }
        val bar = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }
        fun addToBar(button: Button) {
            bar.addView(button, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        }
        if (audio != null) addToBar(action(R.string.phone_voice_play) { playVoice(recording.id) })
        addToBar(action(R.string.phone_voice_details) { showRecordingDetails(recording) })
        row.addView(bar)
        if (audio != null && recording.intent in setOf(PhoneVoiceIntent.UNDECIDED, PhoneVoiceIntent.KEPT)) {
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
            if (activity.foreground && activity.deviceUsable()) showVoiceRecordings()
            if (transcribe) resumeVoiceJobs()
        }
    }

    private fun playVoice(id: String) {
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
            if (!activity.foreground || !showingVoice) {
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

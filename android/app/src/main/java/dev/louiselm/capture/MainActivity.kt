package dev.louiselm.capture

import android.Manifest
import android.app.AlertDialog
import android.content.pm.PackageManager
import android.media.MediaRecorder
import android.os.Build
import android.os.SystemClock
import android.text.format.DateFormat
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.Button
import android.widget.Chronometer
import android.widget.LinearLayout
import android.widget.TextView
import androidx.lifecycle.LiveData
import androidx.lifecycle.Observer
import androidx.work.WorkInfo
import androidx.work.WorkManager
import java.io.IOException
import java.lang.ref.WeakReference

private data class PairingPlan(
    val offer: PairingOffer,
    val existing: PairingConfig?,
    val transition: PairingTransition,
    val affectedCaptureCount: Int,
)

/** What Settings may claim about alerts. ON needs registration and Android's consent. */
internal enum class PhoneAlerts { OFF, STARTING, ON, BLOCKED, UNCONFIGURED }

/** Exported launcher. Only the private Activity accepts a notification reference. */
class MainActivity : PhoneControlActivity()

/** Home owns this recorder independently of Session access, polling, voice drafts and Act keys. */
internal class HomeCapture(private val activity: PhoneControlActivity) {
    private val app = activity.applicationContext
    private val captureStore by lazy { CaptureStore(app) }
    private val pairingStore = PairingStore(app)
    private val worker get() = activity.captureExecutor
    val statusView = TextView(activity).apply { textSize = 16f }
    private var damaged = emptySet<String>()
    private val damagedText = TextView(activity).apply { label(16) }
    /** Shown on the Uploads page only while a left-over recording cannot be read. */
    val damagedView = LinearLayout(activity).apply {
        orientation = LinearLayout.VERTICAL
        visibility = View.GONE
        addView(damagedText)
        addView(Button(activity).apply {
            setText(R.string.damaged_delete)
            pill(true)
            setOnClickListener { confirmDamaged() }
        })
    }
    private val failures = TextView(activity).apply { visibility = View.GONE }
    private val notice = TextView(activity).apply { visibility = View.GONE }
    private val timer = Chronometer(activity).apply { visibility = View.GONE }
    private val captureButton = Button(activity).apply {
        setText(R.string.start_capture)
        pill()
        buttonGlyph(R.drawable.ic_note, ink = 0xFFFFFF)
        setOnClickListener { toggleRecording() }
    }
    val footer = LinearLayout(activity).apply {
        orientation = LinearLayout.VERTICAL
        pad(20, 10, 20, 16)
        addView(failures)
        addView(notice)
        addView(LinearLayout(activity).apply {
            gravity = Gravity.CENTER_VERTICAL
            isBaselineAligned = false
            background = shape(INK, 32)
            timer.label(18, ink = 0xFFFFFF)
            timer.pad(20, 0, 0)
            timer.setCompoundDrawablesRelative(shape(0xFF7780, 6).apply { setBounds(0, 0, dp(10), dp(10)) }, null, null, null)
            timer.compoundDrawablePadding = dp(8)
            addView(timer, LinearLayout.LayoutParams(-2, -2))
            addView(captureButton, LinearLayout.LayoutParams(0, -2, 1f))
        })
    }
    val notificationStatusView = TextView(activity).apply { label(16) }
    val pairButton = Button(activity).apply {
        setText(R.string.pair_receiver)
        pill()
        buttonGlyph(R.drawable.ic_scan, ink = 0xffffff)
        setOnClickListener { if (isShown && isEnabled && !recording) activity.setup.requestScan() }
    }
    val syncButton = Button(activity).apply {
        setText(R.string.sync_now)
        pill()
        buttonGlyph(R.drawable.ic_refresh, ink = 0xffffff)
        setOnClickListener {
            withReceiverNetworkAccess {
                UploadWorker.enqueue(app, replaceExisting = true)
                statusView.text = activity.getString(R.string.sync_queued)
            }
        }
    }
    val notificationButton = Button(activity).apply {
        setText(R.string.attention_enable)
        pill()
        setOnClickListener { enableNotifications() }
    }
    var uploadSummary = activity.getString(R.string.setup_loading)
        private set
    var address: String? = null
        private set
    var alerts = PhoneAlerts.OFF
        private set
    private var alertsRefused = false
    private var microphoneRequested = false
    @Volatile private var preparation: Any? = null
    private var saving = false
    val recording get() = preparation != null || recorder != null
    private var recorder: MediaRecorder? = null
    private var pendingRecording: PendingRecording? = null
    private var startedAtElapsedMs = 0L
    private var preparingPairing: Any? = null
    private var pendingReceiverAction: (() -> Unit)? = null
    private val uploadObserver = Observer<List<WorkInfo>> { workInfos ->
        // An attempt can upload some notes before WorkManager backs off on the next one.
        val backingOff = workInfos.any { it.state == WorkInfo.State.ENQUEUED && it.runAttemptCount > 0 }
        if (!recording && !saving && (hasFinishedUpload(workInfos) || backingOff)) refreshStatus()
    }
    private var uploadWorkLiveData: LiveData<List<WorkInfo>>? = null
    private val attentionObserver = Observer<List<WorkInfo>> { refreshAlerts() }
    private var attentionWorkLiveData: LiveData<List<WorkInfo>>? = null

    fun start() {
        worker.execute {
            try {
                AttentionWorker.enqueue(app, replaceExisting = true)
            } catch (_: IOException) {
                showNotificationStatus(R.string.attention_notification_failed)
            }
        }
        refreshStatus(reconcileUploads = true)
        if (!WorkManager.isInitialized()) return
        uploadWorkLiveData = WorkManager.getInstance(app)
            .getWorkInfosForUniqueWorkLiveData(UploadWorker.UNIQUE_WORK)
            .also { it.observeForever(uploadObserver) }
        attentionWorkLiveData = WorkManager.getInstance(app)
            .getWorkInfosForUniqueWorkLiveData(AttentionWorker.UNIQUE_WORK)
            .also { it.observeForever(attentionObserver) }
    }

    fun stop() {
        microphoneRequested = false
        if (preparation != null) {
            preparation = null
            resetRecordingUi()
        }
        stopObservingUpload()
        if (recorder != null) stopRecording()
    }

    fun destroy() {
        preparingPairing = null
        pendingReceiverAction = null
        stopObservingUpload()
        worker.shutdown()
    }

    private fun stopObservingUpload() {
        uploadWorkLiveData?.removeObserver(uploadObserver)
        attentionWorkLiveData?.removeObserver(attentionObserver)
        attentionWorkLiveData = null
        uploadWorkLiveData = null
    }

    private fun toggleRecording() {
        if (preparation != null || saving || microphoneRequested || !activity.foreground) return
        if (recorder != null) {
            stopRecording()
            return
        }
        if (activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            microphoneRequested = true
            activity.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), MICROPHONE_PERMISSION_REQUEST)
            return
        }
        startRecording()
    }

    private fun startRecording() {
        val attempt = Any()
        preparation = attempt
        captureButton.isEnabled = false
        pairButton.isEnabled = false
        notice.visibility = View.GONE
        activity.render(preserveStatus = true)
        worker.execute {
            if (preparation !== attempt) return@execute
            var pending: PendingRecording? = null
            try {
                val file = captureStore.begin()
                pending = file
                val active = startCaptureRecorder(file.file)
                val started = SystemClock.elapsedRealtime()
                app.mainExecutor.execute prepared@{
                    if (preparation !== attempt || activity.isDestroyed || activity.isFinishing) {
                        active.release()
                        // A stopped owner never announced recording. Leave any audio for recovery.
                        return@prepared
                    }
                    preparation = null
                    recorder = active
                    pendingRecording = file
                    startedAtElapsedMs = started
                    timer.base = started
                    timer.visibility = View.VISIBLE
                    timer.start()
                    captureButton.isEnabled = true
                    captureButton.setText(R.string.stop_capture)
                    captureButton.buttonGlyph(R.drawable.ic_pause, ink = 0xFFFFFF)
                    activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
            } catch (_: IOException) {
                startFailed(attempt, pending)
            } catch (_: RuntimeException) {
                startFailed(attempt, pending)
            }
        }
    }

    private fun startFailed(attempt: Any, pending: PendingRecording?) {
        if (pending != null) captureStore.abort(pending)
        app.mainExecutor.execute {
            if (preparation !== attempt || activity.isDestroyed || activity.isFinishing) return@execute
            preparation = null
            resetRecordingUi()
            showNotice(activity.getString(R.string.note_start_failed))
        }
    }

    private fun confirmDamaged() {
        val ids = damaged
        if (ids.isEmpty() || recording || saving) return
        activity.showReview(AlertDialog.Builder(activity)
            .setTitle(R.string.damaged_confirm)
            .setMessage(activity.resources.getQuantityString(R.plurals.damaged_warning, ids.size, ids.size))
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.saved_delete) { _, _ ->
                if (!activity.foreground || recording || saving) return@setPositiveButton
                worker.execute {
                    // The next status check shows anything that could not be deleted.
                    runCatching { captureStore.deleteDamaged(ids) }
                }
                refreshStatus()
            }.create())
    }

    private fun showNotice(message: String) {
        notice.text = message
        notice.visibility = View.VISIBLE
    }

    private fun stopRecording() {
        val active = recorder ?: return
        val pending = pendingRecording ?: return
        recorder = null
        pendingRecording = null
        val durationMs = (SystemClock.elapsedRealtime() - startedAtElapsedMs).coerceAtLeast(1)
        try {
            active.stop()
        } catch (_: RuntimeException) {
            active.release()
            resetRecordingUi()
            showNotice(activity.getString(R.string.note_save_failed))
            return
        }
        active.release()
        saving = true
        resetRecordingUi()
        captureButton.isEnabled = false
        statusView.text = activity.getString(R.string.saving_status)
        showNotice(statusView.text.toString())
        val owner = WeakReference(this)
        val context = app
        worker.execute {
            val result = saveRecording(context, pending, durationMs)
            context.mainExecutor.execute { owner.get()?.showCaptureResult(result) }
        }
    }

    private fun showCaptureResult(result: Result<CaptureRecord>) {
        if (activity.isDestroyed || activity.isFinishing) return
        saving = false
        captureButton.isEnabled = true
        result.onSuccess { record ->
            val message = activity.getString(R.string.saved_status, record.id)
            showNotice(message)
            refreshStatus(message)
        }.onFailure { error ->
            statusView.text = activity.getString(R.string.recording_failed, error.message ?: "capture storage failed")
            showNotice(activity.getString(R.string.note_save_failed))
        }
    }

    private fun resetRecordingUi() {
        timer.stop()
        timer.visibility = View.GONE
        captureButton.isEnabled = true
        captureButton.text = activity.getString(R.string.start_capture)
        captureButton.buttonGlyph(R.drawable.ic_note, ink = 0xFFFFFF)
        activity.render(preserveStatus = true)
        pairButton.isEnabled = true
        activity.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    fun cancelScan() {
        if (preparingPairing != null) {
            preparingPairing = null
            setPairingBusy(false)
        }
    }

    fun preparePairing(offer: PairingOffer) {
        val attempt = Any()
        preparingPairing = attempt
        val forgotten = activity.authority.currentStatus as? PhoneControlStatus.Forgotten
        setPairingBusy(true)
        statusView.text = activity.getString(R.string.pairing_in_progress)
        worker.execute {
            val result = runCatching {
                val existing = pairingStore.load()
                val change = pairingTransition(existing?.receiverIdentitySha256, offer.receiverIdentitySha256)
                val transition = if (change == PairingTransition.ENDPOINT_UPDATE && existing != null &&
                    forgotten?.binding == phoneControlPairingBinding(existing)) PairingTransition.CREDENTIAL_RENEWAL else change
                val count = when (transition) {
                    PairingTransition.FIRST_PAIR -> captureStore.unownedPendingCount()
                    PairingTransition.ENDPOINT_UPDATE, PairingTransition.CREDENTIAL_RENEWAL -> 0
                    PairingTransition.RECEIVER_MIGRATION ->
                        captureStore.pendingOwnedBy(checkNotNull(existing).receiverIdentitySha256)
                }
                PairingPlan(offer, existing, transition, count)
            }
            activity.runOnUiThread {
                if (activity.isDestroyed || preparingPairing !== attempt) return@runOnUiThread
                preparingPairing = null
                result.onSuccess { plan ->
                    confirmPairing(plan)
                }.onFailure {
                    setPairingBusy(false)
                    activity.setup.pairingError(pairingFailure(it, scanning = true))
                }
            }
        }
    }

    private fun confirmPairing(plan: PairingPlan) {
        activity.setup.confirmPairing(
            plan.transition, plan.affectedCaptureCount, plan.offer.receiverUrl,
            accept = { if (!activity.isDestroyed && !activity.isFinishing) executePairing(plan.copy(transition = it)) },
            decline = ::cancelPairing,
        )
    }

    private fun executePairing(plan: PairingPlan) {
        statusView.text = activity.getString(R.string.pairing_in_progress)
        worker.execute {
            val result = runCatching {
                requireReceiverNetworkAccess(app)
                when (plan.transition) {
                    PairingTransition.FIRST_PAIR -> {
                        val config = PinnedHttps.pair(plan.offer, deviceName())
                        captureStore.assignUnowned(config.receiverIdentitySha256)
                        pairingStore.save(config)
                    }
                    PairingTransition.ENDPOINT_UPDATE -> {
                        val existing = checkNotNull(plan.existing)
                        PinnedHttps.verifyEndpoint(plan.offer.receiverUrl, existing.receiverIdentitySha256)
                        pairingStore.save(existing.copy(receiverUrl = plan.offer.receiverUrl))
                    }
                    PairingTransition.CREDENTIAL_RENEWAL -> {
                        val config = PinnedHttps.pair(plan.offer, deviceName())
                        pairingStore.save(config)
                    }
                    PairingTransition.RECEIVER_MIGRATION -> {
                        val existing = checkNotNull(plan.existing)
                        val config = PinnedHttps.pair(plan.offer, deviceName())
                        captureStore.migratePending(
                            existing.receiverIdentitySha256,
                            config.receiverIdentitySha256,
                        )
                        pairingStore.save(config)
                        revokePhoneOffline(app, existing.receiverIdentitySha256.lowercase())
                    }
                }
                // Retry the original IDs even if the Activity has gone away or alert setup fails.
                UploadWorker.enqueue(app, replaceExisting = shouldReplaceUploadWorkAfterPairing(plan.transition))
                if (plan.transition == PairingTransition.CREDENTIAL_RENEWAL) PhoneControlStore(app).clear()
                cancelObsoleteNotifications(app)
                AttentionWorker.enqueue(app, replaceExisting = true)
            }
            activity.runOnUiThread {
                if (activity.isDestroyed) return@runOnUiThread
                setPairingBusy(false)
                result.onSuccess {
                    refreshStatus()
                    activity.pairingChanged()
                }.onFailure {
                    activity.setup.pairingError(pairingFailure(it, scanning = false))
                }
            }
        }
    }

    private fun setPairingBusy(busy: Boolean) {
        pairButton.isEnabled = !busy
        captureButton.isEnabled = !busy
    }

    private fun cancelPairing() {
        setPairingBusy(false)
        refreshStatus()
    }

    private fun deviceName(): String = "${Build.MANUFACTURER} ${Build.MODEL}".trim().take(80)

    private data class UploadStatus(val summary: String, val count: Int, val brief: String, val address: String?,
        val damaged: Set<String>)

    private fun refreshAlerts() {
        worker.execute {
            val state = AttentionState(app)
            val current = try {
                val owner = state.owner()
                when {
                    owner == null -> PhoneAlerts.OFF
                    state.isUnconfigured(owner) -> PhoneAlerts.UNCONFIGURED
                    !attentionAllowed(app) -> PhoneAlerts.BLOCKED
                    state.readyOwner() == null -> PhoneAlerts.STARTING
                    else -> PhoneAlerts.ON
                }
            } catch (_: IOException) {
                PhoneAlerts.OFF // Never claim alerts without readable registration state.
            }
            activity.runOnUiThread {
                if (activity.isDestroyed || activity.isFinishing) return@runOnUiThread
                if (attentionAllowed(app)) alertsRefused = false
                alerts = if (current == PhoneAlerts.OFF && alertsRefused) PhoneAlerts.BLOCKED else current
                if (alerts != PhoneAlerts.OFF) notificationStatusView.text = ""
                if (activity.showingSettings) activity.setup.alertsChanged()
            }
        }
    }

    private fun refreshStatus(message: String? = null, reconcileUploads: Boolean = false) {
        refreshAlerts()
        worker.execute {
            val status = runCatching {
                val pairing = pairingStore.load()
                captureStore.recover(pairing?.receiverIdentitySha256)
                if (reconcileUploads && pairing != null) {
                    UploadWorker.reconcile(app, captureStore, pairing.receiverIdentitySha256)
                }
                val pairingText = if (pairing == null) {
                    activity.getString(R.string.unpaired_status)
                } else {
                    activity.getString(R.string.paired_status, pairing.receiverUrl)
                }
                val queue = captureStore.queueStatus()
                val durableStatus = activity.getString(
                    R.string.status_format,
                    pairingText,
                    queue.pending,
                    formatAge(queue.oldestPendingAgeMs),
                    formatSyncTime(queue.lastSyncAtMs),
                    queue.attention,
                    queue.latestFailure ?: activity.getString(R.string.none_status),
                )
                val summary = if (message == null) durableStatus else "$durableStatus\n$message"
                val brief = if (queue.pending > 0) app.resources.getQuantityString(R.plurals.setup_waiting, queue.pending, queue.pending)
                    else app.getString(R.string.setup_sync, formatSyncTime(queue.lastSyncAtMs))
                UploadStatus(summary, queue.attention, brief, pairing?.receiverUrl?.removePrefix("https://"), captureStore.damaged())
            }
            activity.runOnUiThread {
                if (activity.isDestroyed || recording || saving) return@runOnUiThread
                status.onSuccess { (summary, count, brief, receiver, unreadable) ->
                    address = receiver
                    uploadSummary = brief
                    if (activity.showingSettings) activity.setup.refresh(activity.authority.period != null)
                    statusView.text = summary
                    damaged = unreadable
                    damagedView.visibility = if (unreadable.isEmpty()) View.GONE else View.VISIBLE
                    damagedText.text = activity.resources.getQuantityString(R.plurals.damaged_note, unreadable.size, unreadable.size)
                    failures.text = listOfNotNull(
                        count.takeIf { it > 0 }?.let { activity.resources.getQuantityString(R.plurals.upload_failures, it, it) },
                        unreadable.size.takeIf { it > 0 }?.let { activity.resources.getQuantityString(R.plurals.damaged_home, it, it) },
                    ).joinToString("\n")
                    failures.visibility = if (failures.text.isEmpty()) View.GONE else View.VISIBLE
                }.onFailure {
                    statusView.text = activity.getString(R.string.queue_failed, it.message ?: "unknown error")
                    failures.setText(R.string.upload_status_unavailable)
                    failures.visibility = View.VISIBLE
                }
            }
        }
    }

    private fun formatAge(ageMs: Long?): String = when {
        ageMs == null -> activity.getString(R.string.none_status)
        ageMs < 60_000 -> activity.getString(R.string.less_than_minute)
        ageMs < 60 * 60_000 -> activity.getString(R.string.minutes_age, ageMs / 60_000)
        else -> activity.getString(R.string.hours_age, ageMs / (60 * 60_000))
    }

    private fun formatSyncTime(timestampMs: Long?): String =
        timestampMs?.let { DateFormat.format("yyyy-MM-dd HH:mm", it).toString() }
            ?: activity.getString(R.string.never_status)

    fun enableNotifications() {
        if (Build.VERSION.SDK_INT >= 33 &&
            activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATION_PERMISSION_REQUEST)
            return
        }
        withReceiverNetworkAccess {
            worker.execute {
                try {
                    val state = AttentionState(app)
                    if (state.enable()) {
                        AttentionWorker.enqueue(app, state)
                        refreshAlerts()
                    } else {
                        showNotificationStatus(R.string.attention_notification_failed)
                    }
                } catch (_: IOException) {
                    showNotificationStatus(R.string.attention_notification_failed)
                }
            }
        }
    }

    private fun showNotificationStatus(message: Int) = activity.runOnUiThread {
        if (!activity.isDestroyed && !activity.isFinishing) notificationStatusView.text = activity.getString(message)
    }

    private fun withReceiverNetworkAccess(action: () -> Unit) {
        if (hasReceiverNetworkAccess(activity)) {
            action()
        } else if (pendingReceiverAction == null) {
            pendingReceiverAction = action
            activity.requestPermissions(arrayOf(Manifest.permission.ACCESS_LOCAL_NETWORK), LOCAL_NETWORK_PERMISSION_REQUEST)
        }
    }

    fun permissionResult(requestCode: Int, results: IntArray) {
        if (activity.isDestroyed || activity.isFinishing) return
        if (requestCode == NOTIFICATION_PERMISSION_REQUEST) {
            if (results.firstOrNull() == PackageManager.PERMISSION_GRANTED) enableNotifications()
            else {
                // Android will not show its question again, so only its settings can help.
                alertsRefused = Build.VERSION.SDK_INT >= 33 &&
                    !activity.shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS)
                showNotificationStatus(R.string.attention_notification_denied)
                refreshAlerts()
            }
            return
        }
        if (requestCode == LOCAL_NETWORK_PERMISSION_REQUEST) {
            val action = pendingReceiverAction ?: return
            pendingReceiverAction = null
            if (results.firstOrNull() == PackageManager.PERMISSION_GRANTED && hasReceiverNetworkAccess(activity)) {
                action()
            } else {
                statusView.text = activity.getString(R.string.local_network_denied)
            }
            return
        }
        if (requestCode != MICROPHONE_PERMISSION_REQUEST || !microphoneRequested) return
        microphoneRequested = false
        if (!activity.deviceUsable() || !footer.isShown) return
        if (results.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
            startRecording()
        } else {
            showNotice(activity.getString(R.string.microphone_denied))
        }
    }

    companion object {
        private const val MICROPHONE_PERMISSION_REQUEST = 5
        private const val LOCAL_NETWORK_PERMISSION_REQUEST = 3
        private const val NOTIFICATION_PERMISSION_REQUEST = 4
    }
}

internal fun pairingFailure(error: Throwable, scanning: Boolean): Int = when {
    error is ExpiredPairingOffer -> R.string.setup_old_code
    scanning -> R.string.setup_bad_qr
    error is UnsupportedReceiver -> error.explanation
    PinnedHttps.hasCertificateCause(error) || error is SecurityException -> R.string.setup_unverified
    else -> R.string.setup_pair_failed
}

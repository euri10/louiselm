package dev.louiselm.capture

import android.Manifest
import android.app.Activity
import android.content.ClipData
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaRecorder
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import android.provider.MediaStore
import android.text.format.DateFormat
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.Button
import android.widget.Chronometer
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.content.FileProvider
import androidx.lifecycle.LiveData
import androidx.lifecycle.Observer
import androidx.work.WorkInfo
import androidx.work.WorkManager
import com.google.mlkit.vision.barcode.BarcodeScanning
import com.google.mlkit.vision.common.InputImage
import java.io.File
import java.io.IOException
import java.lang.ref.WeakReference

private data class PairingPlan(
    val offer: PairingOffer,
    val existing: PairingConfig?,
    val transition: PairingTransition,
    val affectedCaptureCount: Int,
)

/** Exported launcher. Only the private Activity accepts a notification reference. */
class MainActivity : PhoneControlActivity()

/** Home owns this recorder independently of Session access, polling, voice drafts and Act keys. */
internal class HomeCapture(private val activity: PhoneControlActivity) {
    private val app = activity.applicationContext
    private val captureStore by lazy { CaptureStore(app) }
    private val pairingStore = PairingStore(app)
    private val worker get() = activity.captureExecutor
    private val statusView = TextView(activity).apply { textSize = 16f }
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
    private lateinit var notificationStatusView: TextView
    private lateinit var pairButton: Button
    private var microphoneRequested = false
    @Volatile private var preparation: Any? = null
    private var saving = false
    val recording get() = preparation != null || recorder != null
    private var recorder: MediaRecorder? = null
    private var pendingRecording: PendingRecording? = null
    private var startedAtElapsedMs = 0L
    private var cameraRequest = 0
    private var qrPhoto: File? = null
    private var pendingReceiverAction: (() -> Unit)? = null
    private val uploadObserver = Observer<List<WorkInfo>> { workInfos ->
        if (!recording && !saving && hasFinishedUpload(workInfos)) refreshStatus()
    }
    private var uploadWorkLiveData: LiveData<List<WorkInfo>>? = null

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
        retirePhoto()
        pendingReceiverAction = null
        stopObservingUpload()
        worker.shutdown()
    }

    private fun stopObservingUpload() {
        uploadWorkLiveData?.removeObserver(uploadObserver)
        uploadWorkLiveData = null
    }

    fun addSettings(content: LinearLayout) {
        val padding = (12 * activity.resources.displayMetrics.density).toInt()
        content.addView(statusView, matchWidth())
        pairButton = Button(activity).apply {
            text = activity.getString(R.string.pair_receiver)
            setOnClickListener { withReceiverNetworkAccess { launchQrCamera() } }
        }
        content.addView(pairButton, matchWidth())
        content.addView(Button(activity).apply {
            text = activity.getString(R.string.sync_now)
            setOnClickListener {
                withReceiverNetworkAccess {
                    UploadWorker.enqueue(app, replaceExisting = true)
                    statusView.text = activity.getString(R.string.sync_queued)
                }
            }
        }, matchWidth(topMargin = padding / 2))
        content.addView(Button(activity).apply {
            text = activity.getString(R.string.attention_enable)
            setOnClickListener { enableNotifications() }
        }, matchWidth())
        notificationStatusView = TextView(activity).apply { textSize = 16f }
        content.addView(notificationStatusView, matchWidth())
    }

    private fun matchWidth(topMargin: Int = 0) = LinearLayout.LayoutParams(
        ViewGroup.LayoutParams.MATCH_PARENT,
        ViewGroup.LayoutParams.WRAP_CONTENT,
    ).apply { setMargins(0, topMargin, 0, 0) }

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

    private fun launchQrCamera() {
        if (qrPhoto != null || recording) return
        setPairingBusy(true)
        worker.execute {
            val output = try {
                val directory = File(app.cacheDir, "pairing-qr")
                if (!directory.mkdirs() && !directory.isDirectory) throw IOException()
                // Never grant a URI for a previous output, even after process death or failed cleanup.
                val photo = File(directory, "${java.util.UUID.randomUUID()}.jpg")
                val uri = FileProvider.getUriForFile(app, "${app.packageName}.files", photo)
                Triple(photo, uri, nextCameraRequest(app))
            } catch (_: IOException) {
                null
            } catch (_: RuntimeException) {
                null
            }
            app.mainExecutor.execute launch@{
                if (activity.isDestroyed || activity.isFinishing) return@launch
                if (output == null || !activity.foreground || !activity.deviceUsable()) {
                    cameraFailed()
                    return@launch
                }
                val (photo, uri, request) = output
                qrPhoto = photo
                cameraRequest = request
                try {
                    @Suppress("DEPRECATION")
                    activity.startActivityForResult(
                        Intent(MediaStore.ACTION_IMAGE_CAPTURE).apply {
                            putExtra(MediaStore.EXTRA_OUTPUT, uri)
                            clipData = ClipData.newRawUri("pairing QR", uri)
                            addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                        },
                        cameraRequest,
                    )
                } catch (_: RuntimeException) {
                    retirePhoto()
                    cameraFailed()
                }
            }
        }
    }

    private fun cameraFailed() {
        setPairingBusy(false)
        statusView.setText(R.string.camera_missing)
    }

    private fun retirePhoto() {
        val photo = qrPhoto ?: return
        qrPhoto = null
        worker.execute { removePhoto(photo) }
    }

    fun cameraResult(requestCode: Int, resultCode: Int) {
        if (requestCode != cameraRequest) return
        val photo = qrPhoto ?: return
        qrPhoto = null
        if (resultCode != Activity.RESULT_OK) {
            worker.execute { removePhoto(photo) }
            cancelPairing()
            return
        }
        statusView.setText(R.string.pairing_decode)
        worker.execute {
            val image = try {
                InputImage.fromFilePath(app, Uri.fromFile(photo))
            } catch (_: IOException) {
                null
            } catch (_: RuntimeException) {
                null
            } finally {
                removePhoto(photo)
            }
            if (image == null) {
                app.mainExecutor.execute { decoded(null) }
                return@execute
            }
            try {
                val scanner = BarcodeScanning.getClient()
                try {
                    scanner.process(image).addOnCompleteListener { result ->
                        scanner.close()
                        decoded(if (result.isSuccessful) result.result.firstNotNullOfOrNull { it.rawValue } else null)
                    }
                } catch (failure: RuntimeException) {
                    scanner.close()
                    throw failure
                }
            } catch (_: RuntimeException) {
                app.mainExecutor.execute { decoded(null) }
            }
        }
    }

    private fun decoded(payload: String?) {
        if (activity.isDestroyed || activity.isFinishing) return
        if (payload == null || !activity.foreground || !activity.deviceUsable()) {
            setPairingBusy(false)
            refreshStatus(activity.getString(R.string.qr_not_found))
        } else {
            pair(payload)
        }
    }

    private fun pair(payload: String) {
        setPairingBusy(true)
        statusView.text = activity.getString(R.string.pairing_in_progress)
        worker.execute {
            val result = runCatching {
                val offer = PairingOffer.parse(payload)
                val existing = pairingStore.load()
                val transition = pairingTransition(existing?.receiverIdentitySha256, offer.receiverIdentitySha256)
                val count = when (transition) {
                    PairingTransition.FIRST_PAIR -> captureStore.unownedPendingCount()
                    PairingTransition.ENDPOINT_UPDATE, PairingTransition.CREDENTIAL_RENEWAL -> 0
                    PairingTransition.RECEIVER_MIGRATION ->
                        captureStore.pendingOwnedBy(checkNotNull(existing).receiverIdentitySha256)
                }
                PairingPlan(offer, existing, transition, count)
            }
            activity.runOnUiThread {
                if (activity.isDestroyed) return@runOnUiThread
                result.onSuccess { plan ->
                    confirmPairing(plan)
                }.onFailure { error ->
                    setPairingBusy(false)
                    refreshStatus(activity.getString(R.string.pairing_failed, error.message ?: "receiver unavailable"))
                }
            }
        }
    }

    private fun confirmPairing(plan: PairingPlan) {
        showPairingConfirmation(
            activity, plan.transition, plan.affectedCaptureCount, plan.offer.receiverUrl,
            onConfirm = { if (!activity.isDestroyed && !activity.isFinishing) executePairing(plan.copy(transition = it)) },
            onCancel = ::cancelPairing,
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
                cancelObsoleteNotifications(app)
                AttentionWorker.enqueue(app, replaceExisting = true)
            }
            activity.runOnUiThread {
                if (activity.isDestroyed) return@runOnUiThread
                setPairingBusy(false)
                result.onSuccess {
                    UploadWorker.enqueue(
                        app,
                        replaceExisting = shouldReplaceUploadWorkAfterPairing(plan.transition),
                    )
                    refreshStatus()
                    activity.pairingChanged()
                }.onFailure { error ->
                    refreshStatus(activity.getString(R.string.pairing_failed, error.message ?: "receiver unavailable"))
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

    private fun refreshStatus(message: String? = null, reconcileUploads: Boolean = false) {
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
                summary to queue.attention
            }
            activity.runOnUiThread {
                if (activity.isDestroyed || recording || saving) return@runOnUiThread
                status.onSuccess { (summary, count) ->
                    statusView.text = summary
                    failures.visibility = if (count > 0) View.VISIBLE else View.GONE
                    if (count > 0) failures.text = activity.resources.getQuantityString(R.plurals.upload_failures, count, count)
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

    private fun enableNotifications() {
        if (!BuildConfig.FIREBASE_ENABLED) {
            showNotificationStatus(R.string.attention_not_configured)
            return
        }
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
                        showNotificationStatus(R.string.attention_notification_queued)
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
            else showNotificationStatus(R.string.attention_notification_denied)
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

// A result can outlive the launching Activity and process. Persist only the next request number.
@android.annotation.SuppressLint("UseKtx") // Commit before launching the camera.
private fun nextCameraRequest(context: android.content.Context): Int {
    val preferences = context.getSharedPreferences("camera", android.content.Context.MODE_PRIVATE)
    return synchronized(preferences) {
        val request = preferences.getInt("next", 100)
        val next = if (request == 65535) 100 else request + 1
        if (!preferences.edit().putInt("next", next).commit()) throw IOException()
        request
    }
}

private fun removePhoto(photo: File) {
    // Cleanup is best effort. A leftover is private cache data and its URI is never issued again.
    photo.delete()
}

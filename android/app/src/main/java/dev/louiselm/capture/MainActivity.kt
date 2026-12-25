package dev.louiselm.capture

import android.Manifest
import android.app.Activity
import android.content.ClipData
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaRecorder
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.provider.MediaStore
import android.text.format.DateFormat
import android.view.Gravity
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.core.content.FileProvider
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.lifecycle.LiveData
import androidx.lifecycle.Observer
import androidx.work.WorkInfo
import androidx.work.WorkManager
import com.google.mlkit.vision.barcode.BarcodeScanning
import com.google.mlkit.vision.common.InputImage
import java.util.concurrent.Executors
import java.io.File
import java.io.IOException
import java.lang.ref.WeakReference

private data class PairingPlan(
    val offer: PairingOffer,
    val existing: PairingConfig?,
    val transition: PairingTransition,
    val affectedCaptureCount: Int,
)

class MainActivity : Activity() {
    private lateinit var captureStore: CaptureStore
    private lateinit var pairingStore: PairingStore
    private lateinit var statusView: TextView
    private lateinit var attentionStatusView: TextView
    private lateinit var attentionCards: LinearLayout
    private lateinit var attentionRetryButton: Button
    private lateinit var notificationStatusView: TextView
    private lateinit var page: ScrollView
    private lateinit var captureButton: Button
    private lateinit var pairButton: Button
    private val networkExecutor = Executors.newSingleThreadExecutor()
    private var recorder: MediaRecorder? = null
    private var pendingRecording: PendingRecording? = null
    private var startedAtElapsedMs = 0L
    private var qrPhoto: File? = null
    private var lastAttention: AttentionSnapshot? = null
    private var lastAttentionOwner: String? = null
    private var attentionRefreshing = false
    private var inboxVisible = false
    private var pendingReceiverAction: (() -> Unit)? = null
    private val uploadObserver = Observer<List<WorkInfo>> { workInfos ->
        if (hasFinishedUpload(workInfos)) refreshStatus()
    }
    private var uploadWorkLiveData: LiveData<List<WorkInfo>>? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        captureStore = CaptureStore(applicationContext)
        pairingStore = PairingStore(applicationContext)
        page = contentView()
        WindowCompat.setDecorFitsSystemWindows(window, false)
        ViewCompat.setOnApplyWindowInsetsListener(page) { view, insets ->
            val safe = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            view.setPadding(safe.left, safe.top, safe.right, safe.bottom)
            insets
        }
        setContentView(page)
        if (intent.action == ATTENTION_INBOX_ACTION) focusAttentionInbox()
        refreshStatus(reconcileUploads = true)
        refreshAttention()
    }

    override fun onResume() {
        super.onResume()
        inboxVisible = true
        networkExecutor.execute {
            try {
                AttentionWorker.enqueue(applicationContext, replaceExisting = true)
            } catch (_: IOException) {
                showNotificationStatus(R.string.attention_notification_failed)
            }
        }
        if (recorder == null) {
            refreshStatus()
            refreshAttention()
        }
    }

    override fun onPause() {
        inboxVisible = false
        super.onPause()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (intent.action == ATTENTION_INBOX_ACTION) {
            focusAttentionInbox()
            refreshAttention()
        }
    }

    private fun focusAttentionInbox() {
        page.post {
            if (!isDestroyed && !isFinishing) page.smoothScrollTo(0, attentionStatusView.top)
        }
    }

    override fun onStart() {
        super.onStart()
        uploadWorkLiveData = WorkManager.getInstance(applicationContext)
            .getWorkInfosForUniqueWorkLiveData(UploadWorker.UNIQUE_WORK)
            .also { it.observeForever(uploadObserver) }
    }

    override fun onStop() {
        stopObservingUpload()
        if (recorder != null) stopRecording()
        super.onStop()
    }

    override fun onDestroy() {
        pendingReceiverAction = null
        stopObservingUpload()
        recorder?.release()
        recorder = null
        networkExecutor.shutdown()
        super.onDestroy()
    }

    private fun stopObservingUpload() {
        uploadWorkLiveData?.removeObserver(uploadObserver)
        uploadWorkLiveData = null
    }

    private fun contentView(): ScrollView {
        val padding = (24 * resources.displayMetrics.density).toInt()
        val content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(padding, padding, padding, padding)
        }
        content.addView(TextView(this).apply {
            text = getString(R.string.app_name)
            textSize = 28f
        }, matchWidth())
        content.addView(TextView(this).apply {
            text = getString(R.string.intro)
            textSize = 18f
            setPadding(0, padding / 2, 0, padding)
        }, matchWidth())
        statusView = TextView(this).apply { textSize = 16f }
        content.addView(statusView, matchWidth())
        captureButton = Button(this).apply {
            text = getString(R.string.start_capture)
            setOnClickListener { toggleRecording() }
        }
        content.addView(captureButton, matchWidth())
        content.addView(TextView(this).apply {
            text = getString(R.string.receiver_controls)
            textSize = 14f
            setPadding(0, padding, 0, padding / 2)
        }, matchWidth())
        pairButton = Button(this).apply {
            text = getString(R.string.pair_receiver)
            setOnClickListener { withReceiverNetworkAccess { launchQrCamera() } }
        }
        content.addView(pairButton, matchWidth())
        content.addView(Button(this).apply {
            text = getString(R.string.sync_now)
            setOnClickListener {
                withReceiverNetworkAccess {
                    UploadWorker.enqueue(applicationContext, replaceExisting = true)
                    statusView.text = getString(R.string.sync_queued)
                }
            }
        }, matchWidth(topMargin = padding / 2))
        content.addView(Button(this).apply {
            text = getString(R.string.phone_open)
            setOnClickListener { startActivity(Intent(this@MainActivity, PhoneControlActivity::class.java)) }
        }, matchWidth(topMargin = padding / 2))
        content.addView(TextView(this).apply {
            text = getString(R.string.attention_title)
            textSize = 22f
            setPadding(0, padding, 0, padding / 2)
        }, matchWidth())
        attentionStatusView = TextView(this).apply { textSize = 16f }
        content.addView(attentionStatusView, matchWidth())
        attentionRetryButton = Button(this).apply {
            text = getString(R.string.attention_retry)
            setOnClickListener { withReceiverNetworkAccess { refreshAttention() } }
        }
        content.addView(attentionRetryButton, matchWidth(topMargin = padding / 2))
        content.addView(Button(this).apply {
            text = getString(R.string.attention_enable)
            setOnClickListener { enableNotifications() }
        }, matchWidth())
        notificationStatusView = TextView(this).apply { textSize = 16f }
        content.addView(notificationStatusView, matchWidth())
        attentionCards = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        content.addView(attentionCards, matchWidth())
        return ScrollView(this).apply { addView(content) }
    }

    private fun matchWidth(topMargin: Int = 0) = LinearLayout.LayoutParams(
        ViewGroup.LayoutParams.MATCH_PARENT,
        ViewGroup.LayoutParams.WRAP_CONTENT,
    ).apply { setMargins(0, topMargin, 0, 0) }

    private fun toggleRecording() {
        if (recorder != null) {
            stopRecording()
            return
        }
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), MICROPHONE_PERMISSION_REQUEST)
            return
        }
        startRecording()
    }

    private fun startRecording() {
        val pending = captureStore.begin()
        val newRecorder: MediaRecorder
        try {
            newRecorder = startCaptureRecorder(pending.file)
        } catch (error: RuntimeException) {
            captureStore.abort(pending)
            statusView.text = getString(R.string.recording_failed, error.message ?: "recorder unavailable")
            return
        } catch (error: java.io.IOException) {
            captureStore.abort(pending)
            statusView.text = getString(R.string.recording_failed, error.message ?: "audio file unavailable")
            return
        }
        recorder = newRecorder
        pendingRecording = pending
        startedAtElapsedMs = SystemClock.elapsedRealtime()
        captureButton.text = getString(R.string.stop_capture)
        pairButton.isEnabled = false
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        statusView.text = getString(R.string.recording_status)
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
            statusView.text = getString(R.string.recording_retained, pending.file.absolutePath)
            return
        }
        active.release()
        resetRecordingUi()
        captureButton.isEnabled = false
        statusView.text = getString(R.string.saving_status)
        val app = applicationContext
        val owner = WeakReference(this)
        networkExecutor.execute {
            val result = saveRecording(app, pending, durationMs)
            app.mainExecutor.execute { owner.get()?.showCaptureResult(result) }
        }
    }

    private fun showCaptureResult(result: Result<CaptureRecord>) {
        if (isDestroyed) return
        captureButton.isEnabled = true
        result.onSuccess { record ->
            refreshStatus(getString(R.string.saved_status, record.id))
        }.onFailure { error ->
            statusView.text = getString(R.string.recording_failed, error.message ?: "capture storage failed")
        }
    }

    private fun resetRecordingUi() {
        captureButton.text = getString(R.string.start_capture)
        pairButton.isEnabled = true
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    private fun launchQrCamera() {
        try {
            val directory = File(cacheDir, "pairing-qr")
            check(directory.mkdirs() || directory.isDirectory) { "pairing image directory could not be created" }
            val photo = File(directory, "pairing.jpg")
            val uri = FileProvider.getUriForFile(this, "$packageName.files", photo)
            qrPhoto = photo
            @Suppress("DEPRECATION")
            startActivityForResult(
                Intent(MediaStore.ACTION_IMAGE_CAPTURE).apply {
                    putExtra(MediaStore.EXTRA_OUTPUT, uri)
                    clipData = ClipData.newRawUri("pairing QR", uri)
                    addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                },
                QR_CAMERA_REQUEST,
            )
        } catch (_: ActivityNotFoundException) {
            statusView.text = getString(R.string.camera_missing)
        } catch (error: RuntimeException) {
            statusView.text = getString(R.string.pairing_failed, error.message ?: "camera could not start")
        }
    }

    @Deprecated("Framework callback retained to avoid another UI dependency")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != QR_CAMERA_REQUEST || resultCode != RESULT_OK) return
        statusView.text = getString(R.string.pairing_decode)
        val photo = qrPhoto
        qrPhoto = null
        if (photo == null || !photo.isFile) {
            refreshStatus(getString(R.string.qr_not_found))
            return
        }
        val scanner = BarcodeScanning.getClient()
        val image = runCatching { InputImage.fromFilePath(this, Uri.fromFile(photo)) }.getOrElse {
            photo.delete()
            scanner.close()
            refreshStatus(getString(R.string.qr_not_found))
            return
        }
        scanner.process(image)
            .addOnSuccessListener { barcodes ->
                photo.delete()
                scanner.close()
                if (isDestroyed) return@addOnSuccessListener
                val payload = barcodes.firstNotNullOfOrNull { it.rawValue }
                if (payload == null) {
                    refreshStatus(getString(R.string.qr_not_found))
                } else {
                    pair(payload)
                }
            }
            .addOnFailureListener {
                photo.delete()
                scanner.close()
                if (isDestroyed) return@addOnFailureListener
                refreshStatus(getString(R.string.qr_not_found))
            }
    }

    private fun pair(payload: String) {
        setPairingBusy(true)
        statusView.text = getString(R.string.pairing_in_progress)
        networkExecutor.execute {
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
            runOnUiThread {
                if (isDestroyed) return@runOnUiThread
                result.onSuccess { plan ->
                    confirmPairing(plan)
                }.onFailure { error ->
                    setPairingBusy(false)
                    refreshStatus(getString(R.string.pairing_failed, error.message ?: "receiver unavailable"))
                }
            }
        }
    }

    private fun confirmPairing(plan: PairingPlan) {
        showPairingConfirmation(
            this, plan.transition, plan.affectedCaptureCount, plan.offer.receiverUrl,
            onConfirm = { if (!isDestroyed && !isFinishing) executePairing(plan.copy(transition = it)) },
            onCancel = ::cancelPairing,
        )
    }

    private fun executePairing(plan: PairingPlan) {
        statusView.text = getString(R.string.pairing_in_progress)
        networkExecutor.execute {
            val result = runCatching {
                requireReceiverNetworkAccess(applicationContext)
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
                        revokePhoneOffline(applicationContext, existing.receiverIdentitySha256.lowercase())
                    }
                }
                AttentionWorker.enqueue(applicationContext, replaceExisting = true)
            }
            runOnUiThread {
                if (isDestroyed) return@runOnUiThread
                setPairingBusy(false)
                result.onSuccess {
                    UploadWorker.enqueue(
                        applicationContext,
                        replaceExisting = shouldReplaceUploadWorkAfterPairing(plan.transition),
                    )
                    refreshStatus()
                    refreshAttention()
                }.onFailure { error ->
                    refreshStatus(getString(R.string.pairing_failed, error.message ?: "receiver unavailable"))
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
        networkExecutor.execute {
            val status = runCatching {
                val pairing = pairingStore.load()
                captureStore.recover(pairing?.receiverIdentitySha256)
                if (reconcileUploads && pairing != null) {
                    UploadWorker.reconcile(applicationContext, captureStore, pairing.receiverIdentitySha256)
                }
                val pairingText = if (pairing == null) {
                    getString(R.string.unpaired_status)
                } else {
                    getString(R.string.paired_status, pairing.receiverUrl)
                }
                val queue = captureStore.queueStatus()
                val durableStatus = getString(
                    R.string.status_format,
                    pairingText,
                    queue.pending,
                    formatAge(queue.oldestPendingAgeMs),
                    formatSyncTime(queue.lastSyncAtMs),
                    queue.attention,
                    queue.latestFailure ?: getString(R.string.none_status),
                )
                if (message == null) durableStatus else "$durableStatus\n$message"
            }
            runOnUiThread {
                if (isDestroyed || recorder != null) return@runOnUiThread
                statusView.text = status.getOrElse { getString(R.string.queue_failed, it.message ?: "unknown error") }
            }
        }
    }

    private fun formatAge(ageMs: Long?): String = when {
        ageMs == null -> getString(R.string.none_status)
        ageMs < 60_000 -> getString(R.string.less_than_minute)
        ageMs < 60 * 60_000 -> getString(R.string.minutes_age, ageMs / 60_000)
        else -> getString(R.string.hours_age, ageMs / (60 * 60_000))
    }

    private fun formatSyncTime(timestampMs: Long?): String =
        timestampMs?.let { DateFormat.format("yyyy-MM-dd HH:mm", it).toString() }
            ?: getString(R.string.never_status)

    private fun refreshAttention() {
        if (attentionRefreshing || isDestroyed || isFinishing) return
        if (!hasReceiverNetworkAccess(this)) {
            attentionStatusView.text = getString(R.string.local_network_denied)
            attentionRetryButton.isEnabled = true
            return
        }
        attentionRefreshing = true
        attentionRetryButton.isEnabled = false
        attentionRetryButton.text = getString(R.string.attention_refreshing)
        networkExecutor.execute {
            val owner = pairingStore.binding()
            val state = AttentionState(applicationContext)
            val cached = try {
                owner?.let(state::cached)
            } catch (_: IOException) {
                // A corrupt local cache is not authoritative; replace it only after a valid private fetch.
                null
            }
            val result: AttentionFetch? = try {
                if (owner != null && state.blocked(owner)) {
                    AttentionFetch.OperatorAction(getString(R.string.attention_notification_failed))
                } else if (!hasReceiverNetworkAccess(applicationContext)) {
                    AttentionFetch.OperatorAction(getString(R.string.local_network_denied))
                } else {
                    runCatching { pairingStore.load() }.fold(
                        onSuccess = { pairing ->
                            pairing?.let(PinnedHttps::fetchAttention)?.also {
                                if (it is AttentionFetch.OperatorAction && owner != null) state.block(owner)
                            }
                        },
                        onFailure = { AttentionFetch.OperatorAction("stored pairing configuration needs operator attention") },
                    )
                }
            } catch (_: IOException) {
                AttentionFetch.OperatorAction(getString(R.string.attention_notification_failed))
            }
            runOnUiThread {
                if (isDestroyed || isFinishing) return@runOnUiThread
                attentionRefreshing = false
                attentionRetryButton.text = getString(R.string.attention_retry)
                attentionRetryButton.isEnabled = true
                if (pairingStore.binding() != owner) {
                    refreshAttention()
                    return@runOnUiThread
                }
                if (lastAttentionOwner != owner) {
                    lastAttentionOwner = owner
                    lastAttention = null
                    attentionCards.removeAllViews()
                }
                if (result == null) {
                    lastAttention = null
                    attentionStatusView.text = getString(R.string.attention_unpaired)
                    attentionCards.removeAllViews()
                    attentionRetryButton.isEnabled = false
                    return@runOnUiThread
                }
                when (result) {
                    is AttentionFetch.Success -> {
                        renderAttention(result.snapshot)
                        if (owner != null && inboxVisible) networkExecutor.execute {
                            try {
                                state.cache(owner, result.snapshot)
                                state.seen(owner, result.snapshot.generation)
                            } catch (_: IOException) {
                                showNotificationStatus(R.string.attention_notification_failed)
                            }
                        }
                    }
                    is AttentionFetch.Retry -> {
                        if (cached != null) renderAttention(cached)
                        attentionStatusView.text = getString(
                            if (lastAttention != null) R.string.attention_retry_state else R.string.attention_unavailable_state,
                            result.message,
                        )
                        attentionRetryButton.isEnabled = true
                    }
                    is AttentionFetch.OperatorAction -> {
                        attentionStatusView.text = getString(R.string.attention_operator_state, result.message)
                        attentionRetryButton.isEnabled = !hasReceiverNetworkAccess(this)
                    }
                }
            }
        }
    }

    private fun renderAttention(snapshot: AttentionSnapshot) {
        val previous = lastAttention
        if (previous != null && snapshot.generation < previous.generation) return
        lastAttention = snapshot
        attentionCards.removeAllViews()
        if (snapshot.items.isEmpty()) {
            attentionStatusView.text = getString(R.string.attention_empty)
        } else {
            attentionStatusView.text = resources.getQuantityString(
                R.plurals.attention_count, snapshot.items.size, snapshot.items.size,
            )
            val stopped = snapshot.items.count { it.stopped }
            if (stopped > 0) {
                attentionCards.addView(Button(this).apply {
                    text = getString(R.string.attention_dismiss_all_stopped)
                    setOnClickListener { openAttentionDismiss(snapshot.generation, null, stopped) }
                }, matchWidth())
            }
            if (snapshot.items.any { it.subjectKind == AttentionSubjectKind.SESSION && it.kind == AttentionKind.TURN_READY && !it.stopped }) {
                attentionCards.addView(Button(this).apply {
                    text = getString(R.string.attention_view_recorded)
                    setOnClickListener { openAttentionRecorded(snapshot.generation) }
                }, matchWidth())
            }
            snapshot.items.forEach { item ->
                val card = LinearLayout(this).apply {
                    orientation = LinearLayout.VERTICAL
                    val padding = (12 * resources.displayMetrics.density).toInt()
                    setPadding(0, padding, 0, padding)
                    isScreenReaderFocusable = true
                }
                if (item.subjectKind == AttentionSubjectKind.SESSION) {
                    val open = {
                        val intent = Intent(this@MainActivity, PhoneControlActivity::class.java)
                            .putExtra(PhoneControlActivity.ATTENTION, true)
                        item.phoneControl?.let { target ->
                            intent.putExtra(PhoneControlActivity.CONTROLLER_ID, target.controllerId)
                            intent.putExtra(PhoneControlActivity.SUBJECT_ID, target.subjectId)
                        }
                        startActivity(intent)
                    }
                    card.setOnClickListener { open() }
                    card.addView(Button(this).apply {
                        text = getString(R.string.phone_open_session)
                        setOnClickListener { open() }
                    }, matchWidth())
                } else if (item.subjectKind == AttentionSubjectKind.RUN) {
                    val open = {
                        val intent = Intent(this@MainActivity, PhoneControlActivity::class.java)
                            .putExtra(PhoneControlActivity.ATTENTION, true)
                            .putExtra(PhoneControlActivity.RUN_ID, item.subjectId)
                        item.resultId?.let { intent.putExtra(PhoneControlActivity.RESULT_ID, it) }
                        startActivity(intent)
                    }
                    card.setOnClickListener { open() }
                    card.addView(Button(this).apply {
                        text = getString(if (item.resultId == null) R.string.phone_open_run else R.string.phone_saved_open)
                        setOnClickListener { open() }
                    }, matchWidth())
                }
                card.addView(TextView(this).apply {
                    text = getString(when (item.kind) {
                        AttentionKind.TURN_READY -> R.string.attention_turn_ready
                        AttentionKind.PERMISSION_REQUIRED -> R.string.attention_permission_required
                        AttentionKind.RUN_PARKED -> R.string.attention_run_parked
                        AttentionKind.PROMOTION_PENDING -> R.string.attention_promotion_pending
                        AttentionKind.SESSION_FAILED -> R.string.attention_session_failed
                        AttentionKind.SKILL_APPROVAL_PENDING -> R.string.attention_skill_approval_pending
                        AttentionKind.SKILL_UNVERIFIED -> R.string.attention_skill_unverified
                        AttentionKind.ENDORSEMENT_WITHDRAWN -> R.string.attention_endorsement_withdrawn
                    })
                    textSize = 18f
                    isAccessibilityHeading = true
                }, matchWidth())
                if (item.stopped) {
                    card.addView(TextView(this).apply { text = getString(R.string.attention_stopped) }, matchWidth())
                    card.addView(Button(this).apply {
                        text = getString(R.string.attention_dismiss_stopped)
                        setOnClickListener { openAttentionDismiss(snapshot.generation, item.sourceOperationId) }
                    }, matchWidth())
                }
                item.sessionName?.let { name ->
                    card.addView(TextView(this).apply {
                        text = name
                        textSize = 16f
                    }, matchWidth())
                }
                card.addView(TextView(this).apply {
                    text = when (item.subjectKind) {
                        AttentionSubjectKind.SESSION -> getString(R.string.attention_session, item.subjectId)
                        AttentionSubjectKind.RUN -> getString(R.string.attention_run, item.subjectId)
                        AttentionSubjectKind.SUPPLY -> getString(R.string.attention_supply)
                    }
                }, matchWidth())
                if (item.subjectKind == AttentionSubjectKind.SUPPLY && item.kind == AttentionKind.SKILL_APPROVAL_PENDING) {
                    card.addView(TextView(this).apply {
                        text = getString(R.string.attention_request, item.sourceOperationId)
                    }, matchWidth())
                }
                item.resultId?.let { result ->
                    card.addView(TextView(this).apply {
                        text = getString(R.string.attention_saved_result, result)
                    }, matchWidth())
                    card.addView(TextView(this).apply {
                        text = getString(R.string.phone_saved_pending_note)
                    }, matchWidth())
                }
                item.withdrawal?.let { withdrawal ->
                    card.addView(TextView(this).apply {
                        text = getString(R.string.attention_withdrawal_package, withdrawal.packageDigest)
                    }, matchWidth())
                    card.addView(TextView(this).apply {
                        text = getString(R.string.attention_withdrawal_endorser, withdrawal.endorser)
                    }, matchWidth())
                    card.addView(TextView(this).apply {
                        text = getString(when (withdrawal.urgency) {
                            WithdrawalUrgency.RELIED_ON -> R.string.attention_withdrawal_relied_on
                            WithdrawalUrgency.SUBJECT_ONLY -> R.string.attention_withdrawal_subject_only
                        })
                    }, matchWidth())
                    card.addView(TextView(this).apply {
                        text = getString(R.string.attention_withdrawal_review)
                    }, matchWidth())
                }
                item.linkedRunId?.let { linkedRunId ->
                    card.addView(TextView(this).apply {
                        text = getString(R.string.attention_linked_run, linkedRunId)
                    }, matchWidth())
                }
                item.stage?.let { stage ->
                    card.addView(TextView(this).apply {
                        text = getString(R.string.attention_stage, stage)
                    }, matchWidth())
                }
                if (item.subjectKind != AttentionSubjectKind.SUPPLY || item.kind != AttentionKind.SKILL_APPROVAL_PENDING) {
                    card.addView(TextView(this).apply {
                        text = getString(R.string.attention_age, formatAttentionAge(item.createdAtMs))
                    }, matchWidth())
                }
                attentionCards.addView(card, matchWidth())
            }
        }
        attentionRetryButton.isEnabled = true
    }

    private fun openAttentionDismiss(generation: Long, operationId: String?, count: Int = 1) {
        val intent = Intent(this, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.ATTENTION, true)
            .putExtra(PhoneControlActivity.ATTENTION_DISMISS, if (operationId == null) "all" else "single")
            .putExtra(PhoneControlActivity.ATTENTION_GENERATION, generation)
            .putExtra(PhoneControlActivity.ATTENTION_COUNT, count)
        if (operationId != null) intent.putExtra(PhoneControlActivity.ATTENTION_OPERATION_ID, operationId)
        startActivity(intent)
    }

    private fun openAttentionRecorded(generation: Long) {
        startActivity(Intent(this, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.ATTENTION, true)
            .putExtra(PhoneControlActivity.ATTENTION_RECORDED, true)
            .putExtra(PhoneControlActivity.ATTENTION_GENERATION, generation))
    }

    private fun enableNotifications() {
        if (!BuildConfig.FIREBASE_ENABLED) {
            showNotificationStatus(R.string.attention_not_configured)
            return
        }
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATION_PERMISSION_REQUEST)
            return
        }
        withReceiverNetworkAccess {
            networkExecutor.execute {
                try {
                    val state = AttentionState(applicationContext)
                    if (state.enable()) {
                        AttentionWorker.enqueue(applicationContext, state)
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

    private fun showNotificationStatus(message: Int) = runOnUiThread {
        if (!isDestroyed && !isFinishing) notificationStatusView.text = getString(message)
    }

    private fun formatAttentionAge(createdAtMs: Long): String {
        val ageMs = (System.currentTimeMillis() - createdAtMs).coerceAtLeast(0)
        return when {
            ageMs < 60_000 -> getString(R.string.less_than_minute)
            ageMs < 60 * 60_000 -> getString(R.string.minutes_age, ageMs / 60_000)
            else -> getString(R.string.hours_age, ageMs / (60 * 60_000))
        }
    }

    private fun withReceiverNetworkAccess(action: () -> Unit) {
        if (hasReceiverNetworkAccess(this)) {
            action()
        } else if (pendingReceiverAction == null) {
            pendingReceiverAction = action
            requestPermissions(arrayOf(Manifest.permission.ACCESS_LOCAL_NETWORK), LOCAL_NETWORK_PERMISSION_REQUEST)
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, results)
        if (isDestroyed || isFinishing) return
        if (requestCode == NOTIFICATION_PERMISSION_REQUEST) {
            if (results.firstOrNull() == PackageManager.PERMISSION_GRANTED) enableNotifications()
            else showNotificationStatus(R.string.attention_notification_denied)
            return
        }
        if (requestCode == LOCAL_NETWORK_PERMISSION_REQUEST) {
            val action = pendingReceiverAction ?: return
            pendingReceiverAction = null
            if (results.firstOrNull() == PackageManager.PERMISSION_GRANTED && hasReceiverNetworkAccess(this)) {
                action()
            } else {
                statusView.text = getString(R.string.local_network_denied)
            }
            return
        }
        if (requestCode != MICROPHONE_PERMISSION_REQUEST) return
        if (results.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
            startRecording()
        } else {
            statusView.text = getString(R.string.microphone_denied)
        }
    }

    companion object {
        private const val MICROPHONE_PERMISSION_REQUEST = 1
        private const val QR_CAMERA_REQUEST = 2
        private const val LOCAL_NETWORK_PERMISSION_REQUEST = 3
        private const val NOTIFICATION_PERMISSION_REQUEST = 4
    }
}

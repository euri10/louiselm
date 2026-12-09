package dev.louiselm.capture

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.os.Bundle
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.text.Editable
import android.text.InputFilter
import android.text.InputType
import android.text.TextWatcher
import android.view.View
import android.view.ViewGroup
import android.view.ViewTreeObserver
import android.view.WindowManager
import android.widget.Button
import android.widget.CheckBox
import android.widget.CompoundButton
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.RadioButton
import android.widget.RadioGroup
import android.widget.ScrollView
import android.widget.TextView
import androidx.core.content.ContextCompat
import androidx.core.view.isVisible
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import java.io.File
import java.io.IOException
import java.security.GeneralSecurityException
import java.security.MessageDigest
import java.security.ProviderException
import java.text.DateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import org.json.JSONException
import org.json.JSONArray
import org.json.JSONObject

private data class PendingPreparation(val token: Long, val value: PreparedPhoneControlUnlock)
private data class PendingPeriod(val token: Long, val value: PhoneControlPeriod)
private data class AttentionDismiss(val generation: Long, val operationId: String?)
private data class PendingOfflinePreparation(val token: Long, val value: PreparedPhoneOfflineUnlock)
private data class PendingOfflinePeriod(val token: Long, val value: PhoneOfflinePeriod)
private data class PendingVoicePermission(val source: PhoneOfflineSource, val online: PhoneControlPeriod, val local: PhoneOfflinePeriod)
private data class VoicePreparation(val pending: PendingPhoneVoice?, val save: PhoneDraftSave?)
private data class PhoneTargetRead(val refresh: PhoneSessionRefresh, val pages: List<PhoneControlReply.SessionPage>, val saveMessage: Int?)
private data class PhoneReconciliation(
    val pending: List<PendingPhoneAction>?,
    val records: List<PhoneActionRecord>,
    val nextAfter: String?,
    val failure: PhoneControlOutcome?,
    val consumed: List<Pair<String, PhoneControlTarget>>,
    val cleanup: Map<String, Boolean>,
)
private data class PhoneVoiceScan(val pending: Boolean, val filled: List<PhoneDraft>)
private data class PhoneQuestionInput(
    val question: PhoneControlEntry.Question, val choices: List<CompoundButton>, val notes: EditText, val clear: Button?,
)
private data class PhoneQuestionCard(
    val target: PhoneControlTarget, val revision: Long, val inputs: List<PhoneQuestionInput>,
    val answer: Button, val unanswered: Button, val cancel: Button, val partial: List<Button>, val warning: TextView,
)
private data class PhonePermissionCard(
    val target: PhoneControlTarget, val revision: Long, val permission: PhoneCurrentPermission,
    val choices: RadioGroup, val button: Button,
)
private data class PhonePlanCard(
    val target: PhoneControlTarget, val revision: Long, val plan: PhoneControlEntry.Plan,
    val choices: RadioGroup, val feedback: EditText, val button: Button,
)
private data class PhoneStopCard(
    val target: PhoneControlTarget, val revision: Long, val turnId: String, val button: Button, val status: TextView,
)
private data class PhoneSettingCard(
    val target: PhoneControlTarget, val revision: Long, val button: Button, val status: TextView,
)
private data class PhoneReplacementFlight(
    val target: PhoneControlTarget, val turnId: String, val operationId: String, val period: PhoneControlPeriod,
)
private data class PhoneQueueEdit(
    val receiver: String, val target: PhoneControlTarget, val entryId: String, var text: String,
)
private fun answerableQuestions(questions: List<PhoneControlEntry.Question>, current: PhoneCurrentInteractions): Boolean =
    !current.incomplete && questions.isNotEmpty() && questions.all { question ->
        !question.truncated && question.question.isNotBlank() && question.mode == questions.first().mode &&
            question.options.size <= 50 && question.options.all { it.label.isNotBlank() } &&
            question.options.map { it.label }.distinct().size == question.options.size
    } && questions.map { it.question }.distinct().size == questions.size &&
        questions.zipWithNext().all { (left, right) -> right.seq == left.seq + 1 } &&
        current.entries.none { it is PhoneControlEntry.Plan && it.requestId == questions.first().requestId }

/** Owns the temporary working key and all callbacks that can expose the workspace. */
class PhoneControlActivity : Activity() {
    private val networkExecutor = Executors.newSingleThreadExecutor()
    private val generation = AtomicLong()
    private val pendingPreparation = AtomicReference<PendingPreparation?>()
    private val pendingPeriod = AtomicReference<PendingPeriod?>()
    private val pendingOfflinePreparation = AtomicReference<PendingOfflinePreparation?>()
    private val pendingOfflinePeriod = AtomicReference<PendingOfflinePeriod?>()
    private val pendingVoicePreparation = AtomicReference<PendingPhoneVoice?>()
    private val pendingVoicePlayer = AtomicReference<MediaPlayer?>()
    private val handler = Handler(Looper.getMainLooper())
    private lateinit var client: PhoneControlClient
    private lateinit var voiceJobs: PhoneVoiceJobClient
    private lateinit var pendingActionsStore: PendingPhoneActionStore
    private lateinit var offlineStore: PhoneOfflineStore
    private lateinit var offlineUnlockStore: PhoneOfflineUnlockStore
    private lateinit var draftStore: PhoneDraftStore
    private lateinit var draftUnlockStore: PhoneOfflineUnlockStore
    private lateinit var voiceStore: PhoneVoiceStore
    private var voiceJobsRunning = false
    private var voiceJobsAgain = false
    private val voiceRetry = Runnable { resumeVoiceJobs() }
    private lateinit var statusView: TextView
    private lateinit var enableButton: Button
    private lateinit var checkButton: Button
    private lateinit var unlockButton: Button
    private lateinit var introView: TextView
    private lateinit var workspaceTools: LinearLayout
    private lateinit var workspaceToolsButton: Button
    private var workspaceToolsExpanded = false
    private lateinit var lockButton: Button
    private lateinit var refreshButton: Button
    private lateinit var sessionsButton: Button
    private lateinit var moreSessionsButton: Button
    private lateinit var runsButton: Button
    private lateinit var moreRunsButton: Button
    private lateinit var preparedButton: Button
    private lateinit var morePreparedButton: Button
    private lateinit var olderButton: Button
    private lateinit var actionHistoryButton: Button
    private lateinit var moreActionHistoryButton: Button
    private lateinit var offlineUnlockButton: Button
    private lateinit var draftUnlockButton: Button
    private lateinit var draftListButton: Button
    private lateinit var draftDiscardButton: Button
    private lateinit var draftDestinationButton: Button
    private lateinit var draftContextView: LinearLayout
    private lateinit var voiceDisclosure: TextView
    private lateinit var voiceStatus: TextView
    private lateinit var voiceButton: Button
    private lateinit var voiceListButton: Button
    private lateinit var voiceArchiveButton: Button
    private lateinit var voicePlaybackStop: Button
    private lateinit var offlineCopiesButton: Button
    private lateinit var offlineKeepButton: Button
    private lateinit var offlineOlderButton: Button
    private lateinit var offlineNewerButton: Button
    private lateinit var offlineUnpinButton: Button
    private lateinit var offlineRemoveButton: Button
    private lateinit var offlineBudgetButton: Button
    private lateinit var conversation: LinearLayout
    private lateinit var sendInput: EditText
    private lateinit var sendButton: Button
    private lateinit var stopAndSendButton: Button
    private lateinit var sendStatus: TextView
    private lateinit var answerStatus: TextView
    private lateinit var queueEditButton: Button
    private val questionCards = mutableListOf<PhoneQuestionCard>()
    private val permissionCards = mutableListOf<PhonePermissionCard>()
    private val planCards = mutableListOf<PhonePlanCard>()
    private var stopCard: PhoneStopCard? = null
    private var settingCard: PhoneSettingCard? = null
    private var settingValues: List<TextView> = emptyList()
    private var replacementFlight: PhoneReplacementFlight? = null
    private var queueEdit: PhoneQueueEdit? = null
    private var queueEditDialog: AlertDialog? = null
    private var answerNotice: Int? = null
    private var answerNoticeTarget: PhoneControlTarget? = null
    private var target: PhoneControlTarget? = null
    private var attentionNavigation = false
    private var attentionDismiss: AttentionDismiss? = null
    private var attentionRecordedGeneration: Long? = null
    private var attentionRecordedPage: PhoneControlReply.AttentionRecorded? = null
    private var attentionRecordedAnchor: View? = null
    private var attentionRecordedStatus: TextView? = null
    private var attentionRecordedAttempted = false
    private var attentionRecordedSeen = false
    private var attentionDrawObserver: ViewTreeObserver? = null
    private var attentionDrawListener: ViewTreeObserver.OnDrawListener? = null
    private var attentionRunId: String? = null
    private var attentionResultId: String? = null
    private var currentStatus: PhoneControlStatus = PhoneControlStatus.Disabled
    private var period: PhoneControlPeriod? = null
    private var offlinePeriod: PhoneOfflinePeriod? = null
    private var draftPeriod: PhoneOfflinePeriod? = null
    private var draftsReady = false
    private var draftsDamaged = false
    private var showingDrafts = false
    private var selectedDraft: PhoneOfflineSource? = null
    private var destinationDraft: PhoneOfflineSource? = null
    private var visibleOfflinePage: PhoneControlReply.SessionPage? = null
    private var preparedOfflineUnlock: PreparedPhoneOfflineUnlock? = null
    private var showingOffline = false
    private var selectedOffline: PhoneOfflineCopy? = null
    private var offlinePageIndex = 0
    private var selectedSource: PhoneOfflineSource? = null
    private var openedPages = emptyList<PhoneControlReply.SessionPage>()
    private var sessionOpenedAtMs: Long? = null
    private var preparedUnlock: PreparedPhoneControlUnlock? = null
    private var cancellation: CancellationSignal? = null
    private var pendingNetworkAction: (() -> Unit)? = null
    private var busy = false
    @Volatile private var foreground = false
    private var sessionPage: PhoneControlReply.SessionPage? = null
    private var newerOmitted = false
    private var historyChanged = false
    private var browsePage: PhoneBrowsePage? = null
    private var showingSelection = false
    private var selectionController: String? = null
    private var selectionControllerAfter: String? = null
    private var selectionAfter: String? = null
    private var selectionProject: PhoneSelectionProject? = null
    private var selectionAgent: String? = null
    private var selectionPage: PhoneControlReply.SelectionList? = null
    private var actionHistoryPage: PhoneControlReply.ActionHistoryPage? = null
    private var showingActionHistory = false
    private var showingPrepared = false
    private var preparedPage: PhoneControlReply.PreparedPage? = null
    private var preparedAfter: String? = null
    private var selectedPrepared: PhonePreparedSummary? = null
    private var showingRuns = false
    private var runPage: PhoneControlReply.RunPage? = null
    private var runAfter: String? = null
    private var selectedRunId: String? = null
    private var selectedSavedResult: String? = null
    private var linkedRunSession: PhoneRunSessionTarget? = null
    private val drafts = mutableMapOf<Pair<String, PhoneControlTarget>, String>()
    private var draftTarget: PhoneControlTarget? = null
    private var draftReceiver: String? = null
    private var changingDraft = false
    private var draftSource: PhoneOfflineSource? = null
    private var draftContextOffset = 0
    private val draftSources = mutableMapOf<Pair<String, PhoneControlTarget>, PhoneOfflineSource>()
    private val draftContexts = mutableMapOf<Pair<String, PhoneControlTarget>, List<PhoneDraftSelection>>()
    private val savedDrafts = mutableMapOf<Pair<String, PhoneControlTarget>, PhoneDraft>()
    private val failedDraftCleanup = mutableSetOf<String>()
    private val dirtyDrafts = linkedMapOf<Pair<String, PhoneControlTarget>, PhoneDraft>()
    private val draftGeneration = AtomicLong()
    private val draftMutation = AtomicLong()
    private var savingDraft = false
    private var pendingDraftSave: AtomicReference<PhoneDraft?>? = null
    private var discardingDraft: Pair<String, PhoneControlTarget>? = null
    private var draftSaveNotice: Int? = null
    private var voicePreparing = false
    private var voicePreparationEpoch = 0L
    private var voicePermission: PendingVoicePermission? = null
    private var voiceSaving = false
    private var voiceRecorder: MediaRecorder? = null
    private var voicePending: PendingPhoneVoice? = null
    private var voiceStartedAt = 0L
    @Volatile private var showingVoice = false
    @Volatile private var showingVoiceArchive = false
    private var voiceReview: PhoneVoiceTranscript? = null
    private var voicePage: PhoneVoicePage? = null
    private var voiceDestination: PhoneSessionRow? = null
    private var voiceReviewedDraft: PhoneOfflineSource? = null
    private var voiceApplying = false
    private var voicePlayer: MediaPlayer? = null
    private var voicePlaybackPreparing = false
    private var voicePlaybackEpoch = 0L
    private var pendingActions = emptyList<PendingPhoneAction>()
    private val actionEvidence = mutableMapOf<String, PhoneActionRecord>()
    private val reviewedFences = mutableSetOf<String>()
    private var reconciliationLoaded = false
    private var answerStorageAvailable = false
    private var reconciliationCursor: String? = null
    private var sendNotice: Int? = null
    private var sendReview: AlertDialog? = null
    private var pinRefreshIndex = 0
    private val expiryCheck = Runnable { scheduleExpiry() }
    private val offlineExpiryCheck = Runnable { scheduleOfflineExpiry() }
    private val draftExpiryCheck = Runnable { scheduleDraftExpiry() }
    private val pinRefresh = Runnable { refreshPinnedCopy() }
    private val reconcilePoll = Runnable { reconcilePendingActions() }
    private val refreshPoll = Runnable {
        if (foreground && showingSelection && period != null) {
            if (busy) scheduleRefresh()
            else if (hasReceiverNetworkAccess(this)) refreshSelection(interaction = false)
            else showFailure(PhoneControlOutcome.UNAVAILABLE)
        } else if (foreground && !showingActionHistory && period != null && target != null && hasReceiverNetworkAccess(this)) {
            if (busy) scheduleRefresh() else readTarget(interaction = false)
        }
    }
    private val screenOff = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == Intent.ACTION_SCREEN_OFF || intent?.action == PHONE_OFFLINE_REVOKED) {
                lockWorkspace()
                if (intent.action == PHONE_OFFLINE_REVOKED) render(R.string.phone_revoked)
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        queueEdit = lastNonConfigurationInstance as? PhoneQueueEdit
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        attentionNavigation = intent.getBooleanExtra(ATTENTION, false) || intent.hasExtra(CONTROLLER_ID) ||
            intent.hasExtra(SUBJECT_ID) || intent.hasExtra(RUN_ID) || intent.hasExtra(RESULT_ID)
        target = try {
            val controller = intent.getStringExtra(CONTROLLER_ID)
            val subject = intent.getStringExtra(SUBJECT_ID)
            if (controller != null && subject != null) PhoneControlTarget(controller, subject) else null
        } catch (_: IllegalArgumentException) {
            null
        }
        attentionRunId = try {
            intent.getStringExtra(RUN_ID)?.also { phoneControlRunIdBytes(it) }
        } catch (_: IllegalArgumentException) {
            null
        }
        if (intent.hasExtra(RUN_ID) && (intent.hasExtra(CONTROLLER_ID) || intent.hasExtra(SUBJECT_ID))) {
            target = null
            attentionRunId = null
        }
        attentionResultId = intent.getStringExtra(RESULT_ID)?.takeIf(::validSavedResultId)
        if (intent.hasExtra(RESULT_ID) && (attentionResultId == null || attentionRunId == null)) {
            target = null
            attentionRunId = null
            attentionResultId = null
        }
        val dismissMode = intent.getStringExtra(ATTENTION_DISMISS)
        if (dismissMode != null) {
            attentionNavigation = true
            val generation = intent.getLongExtra(ATTENTION_GENERATION, -1)
            val operation = intent.getStringExtra(ATTENTION_OPERATION_ID)
            val validTarget = when (dismissMode) {
                "all" -> operation == null && !intent.hasExtra(ATTENTION_OPERATION_ID)
                "single" -> operation != null && validCanonicalUuid(operation) &&
                    operation != "00000000-0000-0000-0000-000000000000"
                else -> false
            }
            if (validTarget && generation in 0..9_007_199_254_740_991L && target == null && attentionRunId == null &&
                !intent.hasExtra(CONTROLLER_ID) && !intent.hasExtra(SUBJECT_ID) && !intent.hasExtra(RUN_ID) &&
                !intent.hasExtra(RESULT_ID)) {
                attentionDismiss = AttentionDismiss(generation, operation)
            }
        }
        if (intent.hasExtra(ATTENTION_RECORDED)) {
            attentionNavigation = true
            val generation = intent.getLongExtra(ATTENTION_GENERATION, -1)
            if (intent.getBooleanExtra(ATTENTION_RECORDED, false) && generation in 0..9_007_199_254_740_991L &&
                dismissMode == null && !intent.hasExtra(ATTENTION_OPERATION_ID) && !intent.hasExtra(CONTROLLER_ID) &&
                !intent.hasExtra(SUBJECT_ID) && !intent.hasExtra(RUN_ID) && !intent.hasExtra(RESULT_ID)) {
                attentionRecordedGeneration = generation
            } else {
                attentionDismiss = null
            }
        }
        showingRuns = attentionRunId != null
        selectedRunId = attentionRunId
        selectedSavedResult = attentionResultId
        client = PhoneControlClient(applicationContext)
        voiceJobs = PhoneVoiceJobClient(applicationContext, client)
        pendingActionsStore = PendingPhoneActionStore(applicationContext)
        val downloadRoot = File(filesDir, "phone-offline-v1")
        offlineStore = PhoneOfflineStore(downloadRoot)
        offlineUnlockStore = PhoneOfflineUnlockStore(applicationContext, downloadRoot)
        val draftRoot = File(filesDir, "phone-drafts-v1")
        draftStore = PhoneDraftStore(draftRoot)
        draftUnlockStore = PhoneOfflineUnlockStore(applicationContext, draftRoot, "phone-draft-key-v1", draft = true)
        voiceStore = PhoneVoiceStore(applicationContext)
        val page = contentView()
        WindowCompat.setDecorFitsSystemWindows(window, false)
        ViewCompat.setOnApplyWindowInsetsListener(page) { view, insets ->
            val safe = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            view.setPadding(safe.left, safe.top, safe.right, safe.bottom)
            insets
        }
        setContentView(page)
        val lockEvents = IntentFilter(Intent.ACTION_SCREEN_OFF).apply { addAction(PHONE_OFFLINE_REVOKED) }
        ContextCompat.registerReceiver(this, screenOff, lockEvents, ContextCompat.RECEIVER_NOT_EXPORTED)
        task({ client.status() }) { status, _ ->
            currentStatus = status
            busy = false
            render(if (attentionNavigation && target == null && attentionRunId == null && attentionDismiss == null &&
                attentionRecordedGeneration == null) R.string.phone_stale else null)
        }
    }

    override fun onResume() {
        super.onResume()
        foreground = true
        if (!deviceUsable()) {
            lockWorkspace()
            return
        }
        schedulePinRefresh()
        if (showingVoice && draftPeriod?.isActive(SystemClock.elapsedRealtime()) == true) {
            if (showingVoiceArchive && period?.isActive(SystemClock.elapsedRealtime()) == true) showVoiceArchive()
            else showVoiceRecordings()
            return
        }
        if (showingDrafts && draftPeriod?.isActive(SystemClock.elapsedRealtime()) == true) {
            conversation.visibility = View.VISIBLE
            render()
            return
        }
        if (showingOffline) {
            if (offlinePeriod?.isActive(SystemClock.elapsedRealtime()) == true) {
                conversation.visibility = View.VISIBLE
                scheduleOfflineExpiry()
                scheduleReconciliation(0)
                render()
                return
            }
            lockOffline()
        }
        val current = period ?: run {
            conversation.visibility = View.VISIBLE
            render()
            return
        }
        conversation.visibility = View.GONE
        task({ client.status() }, { outcome ->
            lockWorkspace()
            showFailure(outcome)
        }) { status, _ ->
            busy = false
            currentStatus = status
            if (period !== current || status !is PhoneControlStatus.Granted || status.value != current.grant ||
                !current.isActive(SystemClock.elapsedRealtime())) {
                lockWorkspace()
                showFailure(PhoneControlOutcome.REVOKED)
            } else {
                render()
                val recorded = attentionRecordedPage
                if (recorded != null && attentionRecordedAnchor?.parent === conversation) {
                    showRecordedAttention(recorded, current)
                    return@task
                }
                val recordedGeneration = attentionRecordedGeneration
                if (recordedGeneration != null && recorded == null) {
                    withNetwork { readRecordedAttention(recordedGeneration) }
                    return@task
                }
                val dismissal = attentionDismiss
                if (dismissal != null) {
                    withNetwork { dismissAttention(dismissal) }
                    return@task
                }
                scheduleReconciliation(0)
                if (showingSelection && hasReceiverNetworkAccess(this)) {
                    refreshSelection(interaction = false)
                }
                else if (showingSelection) {
                    conversation.removeAllViews()
                    render(R.string.phone_unavailable)
                }
                else if (showingRuns && hasReceiverNetworkAccess(this)) {
                    readSelectedRun(interaction = false)
                }
                else if (showingRuns) render(R.string.phone_unavailable)
                else if (showingPrepared && hasReceiverNetworkAccess(this)) {
                    val selected = selectedPrepared
                    if (selected == null) readPreparedPage(preparedAfter, interaction = false) else readPreparedDetail(selected, interaction = false)
                }
                else if (showingPrepared) render(R.string.phone_unavailable)
                else if (showingActionHistory && hasReceiverNetworkAccess(this)) readActionHistory()
                else if (target == null && hasReceiverNetworkAccess(this)) readSessions(interaction = false)
                else if (target == null) render(R.string.phone_unavailable)
                else if (hasReceiverNetworkAccess(this)) readTarget(interaction = false)
                else render(R.string.phone_unavailable)
            }
        }
    }

    override fun onPause() {
        removeAttentionDrawListener()
        sendReview?.dismiss()
        sendReview = null
        stopVoicePlayback()
        foreground = false
        queueEditDialog?.dismiss()
        queueEditDialog = null
        reconciliationLoaded = false
        answerStorageAvailable = false
        handler.removeCallbacks(refreshPoll)
        handler.removeCallbacks(pinRefresh)
        handler.removeCallbacks(reconcilePoll)
        conversation.visibility = View.GONE
        if (showingSelection) {
            selectionProject = null
            selectionAgent = null
            selectionPage = null
            conversation.removeAllViews()
        }
        sendInput.visibility = View.GONE
        sendButton.visibility = View.GONE
        stopAndSendButton.visibility = View.GONE
        sendStatus.visibility = View.GONE
        answerStatus.visibility = View.GONE
        draftContextView.visibility = View.GONE
        draftDiscardButton.visibility = View.GONE
        draftDestinationButton.visibility = View.GONE
        voiceDisclosure.visibility = View.GONE
        voiceStatus.visibility = View.GONE
        voiceButton.visibility = View.GONE
        voiceListButton.visibility = View.GONE
        voiceArchiveButton.visibility = View.GONE
        voicePlaybackStop.visibility = View.GONE
        super.onPause()
    }

    override fun onStop() {
        if (voiceRecorder != null) stopVoice(false)
        cancelVoicePreparation()
        super.onStop()
    }

    override fun onUserInteraction() {
        super.onUserInteraction()
        val now = SystemClock.elapsedRealtime()
        offlinePeriod?.let { if (it.confirmInteraction(now)) scheduleOfflineExpiry() else lockOffline() }
        draftPeriod?.let { if (it.confirmInteraction(now)) scheduleDraftExpiry() else lockDrafts() }
    }

    override fun onDestroy() {
        removeAttentionDrawListener()
        attentionRecordedPage = null
        if (voiceRecorder != null) stopVoice(false)
        cancelVoicePreparation()
        generation.incrementAndGet()
        pendingNetworkAction = null
        pendingPreparation.getAndSet(null)?.value?.discard()
        pendingPeriod.getAndSet(null)?.value?.lock()
        pendingOfflinePreparation.getAndSet(null)?.value?.discard()
        pendingOfflinePeriod.getAndSet(null)?.value?.lock()
        preparedUnlock?.discard()
        preparedUnlock = null
        preparedOfflineUnlock?.discard()
        preparedOfflineUnlock = null
        cancellation?.cancel()
        cancellation = null
        period?.lock()
        period = null
        offlinePeriod?.lock()
        offlinePeriod = null
        selectedOffline = null
        visibleOfflinePage = null
        selectedPrepared = null
        preparedPage = null
        selectedRunId = null
        selectedSavedResult = null
        linkedRunSession = null
        runPage = null
        clearDrafts()
        changingDraft = true
        sendInput.text.clear()
        changingDraft = false
        openedPages = emptyList()
        conversation.removeAllViews()
        questionCards.clear()
        planCards.clear()
        stopCard = null
        settingCard = null
        settingValues = emptyList()
        handler.removeCallbacksAndMessages(null)
        unregisterReceiver(screenOff)
        networkExecutor.shutdown()
        super.onDestroy()
    }

    // Keep only process-memory state across a configuration change; never put text in a Bundle.
    override fun onRetainNonConfigurationInstance(): Any? = queueEdit?.takeIf { it.text.isNotEmpty() }

    private fun contentView(): ScrollView {
        val padding = (16 * resources.displayMetrics.density).toInt()
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(padding, padding, padding, padding)
        }
        fun add(view: View) = column.addView(view, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT,
        ))
        add(TextView(this).apply { text = getString(R.string.phone_title); textSize = 24f })
        introView = TextView(this).apply { text = getString(R.string.phone_intro); textSize = 16f }
        add(introView)
        statusView = TextView(this).apply { textSize = 18f; setPadding(0, padding / 2, 0, padding / 2) }
        add(statusView)
        enableButton = Button(this).apply {
            text = getString(R.string.phone_enable)
            setOnClickListener { withNetwork { beginEnrollment() } }
        }
        add(enableButton)
        checkButton = Button(this).apply {
            text = getString(R.string.phone_check)
            setOnClickListener { withNetwork { checkEnrollment() } }
        }
        add(checkButton)
        unlockButton = Button(this).apply {
            text = getString(R.string.phone_unlock)
            setOnClickListener { withNetwork { prepareUnlock() } }
        }
        add(unlockButton)
        val workspaceBar = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        fun addBarButton(view: Button) {
            view.isAllCaps = false
            view.minWidth = 0
            view.setPadding(padding / 4, 0, padding / 4, 0)
            workspaceBar.addView(view, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        }
        lockButton = Button(this).apply { text = getString(R.string.phone_lock); setOnClickListener { lockWorkspace() } }
        addBarButton(lockButton)
        refreshButton = Button(this).apply {
            text = getString(R.string.phone_refresh)
            setOnClickListener {
                if (showingSelection) {
                    selectionProject = null
                    selectionAgent = null
                    conversation.removeAllViews()
                }
                withNetwork {
                    val selected = selectedPrepared
                    if (showingSelection) refreshSelection()
                    else if (showingRuns) readSelectedRun()
                    else if (showingPrepared && selected != null) readPreparedDetail(selected)
                    else if (showingPrepared) readPreparedPage()
                    else if (showingActionHistory) readActionHistory()
                    else if (target == null) readSessions() else readTarget()
                }
            }
        }
        addBarButton(refreshButton)
        workspaceToolsButton = Button(this).apply {
            setOnClickListener {
                workspaceToolsExpanded = !workspaceToolsExpanded
                renderWorkspaceTools(period?.isActive(SystemClock.elapsedRealtime()) == true)
            }
        }
        addBarButton(workspaceToolsButton)
        add(workspaceBar)
        workspaceTools = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        fun addTool(view: Button, action: () -> Unit) {
            view.setOnClickListener {
                workspaceToolsExpanded = false
                renderWorkspaceTools(period?.isActive(SystemClock.elapsedRealtime()) == true)
                action()
            }
            workspaceTools.addView(view, LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT,
            ))
        }
        offlineUnlockButton = Button(this).apply {
            text = getString(R.string.phone_offline_unlock)
        }
        addTool(offlineUnlockButton) { unlockOffline { unlocked -> if (unlocked) showOfflineCopies() } }
        draftUnlockButton = Button(this).apply {
            text = getString(R.string.phone_draft_unlock)
        }
        addTool(draftUnlockButton) { unlockOffline(forDraft = true) { unlocked -> if (unlocked) loadDrafts() } }
        draftListButton = Button(this).apply { text = getString(R.string.phone_draft_list) }
        addTool(draftListButton) { clearSelection(); showDrafts() }
        voiceListButton = Button(this).apply { text = getString(R.string.phone_voice_list) }
        addTool(voiceListButton) { clearSelection(); showVoiceRecordings() }
        voiceArchiveButton = Button(this).apply { setText(R.string.phone_voice_archive) }
        addTool(voiceArchiveButton) { withNetwork { clearSelection(); showVoiceArchive() } }
        offlineCopiesButton = Button(this).apply { text = getString(R.string.phone_offline_copies) }
        addTool(offlineCopiesButton) { showOfflineCopies() }
        runsButton = Button(this).apply { text = getString(R.string.phone_runs) }
        addTool(runsButton) { withNetwork { clearSelection(); showRuns() } }
        preparedButton = Button(this).apply { text = getString(R.string.phone_prepared) }
        addTool(preparedButton) { withNetwork { clearSelection(); showPrepared() } }
        actionHistoryButton = Button(this).apply { text = getString(R.string.phone_action_history) }
        addTool(actionHistoryButton) { withNetwork { clearSelection(); readActionHistory() } }
        add(workspaceTools)
        voicePlaybackStop = Button(this).apply { text = getString(R.string.phone_voice_stop_playback); setOnClickListener { stopVoicePlayback(); render() } }
        add(voicePlaybackStop)
        offlineKeepButton = Button(this).apply {
            text = getString(R.string.phone_offline_keep)
            setOnClickListener { withNetwork { keepOffline() } }
        }
        add(offlineKeepButton)
        offlineOlderButton = Button(this).apply {
            text = getString(R.string.phone_offline_next)
            setOnClickListener { openOfflinePage(offlinePageIndex + 1, false) }
        }
        add(offlineOlderButton)
        offlineNewerButton = Button(this).apply {
            text = getString(R.string.phone_offline_previous)
            setOnClickListener { openOfflinePage(offlinePageIndex - 1, false) }
        }
        add(offlineNewerButton)
        offlineUnpinButton = Button(this).apply {
            text = getString(R.string.phone_offline_unpin)
            setOnClickListener { updateOfflineCopy(remove = false) }
        }
        add(offlineUnpinButton)
        offlineRemoveButton = Button(this).apply {
            text = getString(R.string.phone_offline_remove)
            setOnClickListener { updateOfflineCopy(remove = true) }
        }
        add(offlineRemoveButton)
        offlineBudgetButton = Button(this).apply {
            text = getString(R.string.phone_offline_budget)
            setOnClickListener { changeOfflineBudget() }
        }
        add(offlineBudgetButton)
        sessionsButton = Button(this).apply { text = getString(R.string.phone_sessions); setOnClickListener { withNetwork { showSessions() } } }
        add(sessionsButton)
        moreSessionsButton = Button(this).apply {
            text = getString(R.string.phone_more_sessions)
            setOnClickListener { withNetwork { readSessions(browsePage?.next) } }
        }
        moreRunsButton = Button(this).apply {
            text = getString(R.string.phone_more_runs)
            setOnClickListener { withNetwork { readRunPage(runPage?.nextAfter) } }
        }
        add(moreRunsButton)
        morePreparedButton = Button(this).apply {
            text = getString(R.string.phone_more_prepared)
            setOnClickListener { withNetwork { readPreparedPage(preparedPage?.nextAfter) } }
        }
        add(morePreparedButton)
        olderButton = Button(this).apply { text = getString(R.string.phone_load_older); setOnClickListener { withNetwork { readTarget(older = true) } } }
        add(olderButton)
        moreActionHistoryButton = Button(this).apply {
            text = getString(R.string.phone_more_actions)
            setOnClickListener { withNetwork { readActionHistory(actionHistoryPage?.nextAfter) } }
        }
        add(moreActionHistoryButton)
        conversation = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        add(conversation)
        queueEditButton = Button(this).apply {
            setText(R.string.phone_queue_recover)
            setOnClickListener { queueEdit?.let { showQueueEdit(it) } }
        }
        add(queueEditButton)
        add(moreSessionsButton)
        answerStatus = TextView(this)
        add(answerStatus)
        sendStatus = TextView(this)
        add(sendStatus)
        voiceDisclosure = TextView(this).apply { text = getString(R.string.phone_voice_route) }
        add(voiceDisclosure)
        voiceStatus = TextView(this)
        add(voiceStatus)
        voiceButton = Button(this).apply {
            setOnClickListener { if (voiceRecorder != null) stopVoice(true) else requestVoiceRecording() }
        }
        add(voiceButton)
        sendInput = EditText(this).apply {
            hint = getString(R.string.phone_send_hint)
            isSaveEnabled = false
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE or InputType.TYPE_TEXT_FLAG_CAP_SENTENCES
            filters = arrayOf(InputFilter.LengthFilter(8 * 1024 * 1024), InputFilter { _, start, end, _, _, _ ->
                val receiver = draftReceiver
                val selected = draftTarget
                if (!changingDraft && start < end && receiver != null && selected != null &&
                    drafts.size >= MAX_DRAFTS && (receiver to selected) !in drafts) {
                    sendNotice = R.string.phone_draft_limit
                    render()
                    ""
                } else null
            })
            minLines = 3
        }
        add(sendInput)
        draftContextView = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        add(draftContextView)
        draftDiscardButton = Button(this).apply { text = getString(R.string.phone_draft_discard); setOnClickListener { confirmDiscardDraft() } }
        add(draftDiscardButton)
        draftDestinationButton = Button(this).apply {
            setText(R.string.phone_draft_destination)
            setOnClickListener { selectedDraft?.let { source -> withNetwork { showSessions(source) } } }
        }
        add(draftDestinationButton)
        sendButton = Button(this).apply {
            text = getString(R.string.phone_send)
            setOnClickListener {
                if (period?.sendSupported == true) withNetwork { sendPrompt() } else sendPrompt()
            }
        }
        add(sendButton)
        stopAndSendButton = Button(this).apply {
            setText(R.string.phone_stop_and_send)
            setOnClickListener { reviewStopAndSend() }
        }
        add(stopAndSendButton)
        sendInput.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
            override fun afterTextChanged(s: Editable?) {
                if (changingDraft) return
                val receiver = draftReceiver
                val selected = draftTarget
                if (receiver != null && selected != null) {
                    val key = receiver to selected
                    drafts[key] = s?.toString().orEmpty()
                    draftSource?.let { draftSources[key] = it }
                    queueDraftSave(key)
                }
                if (sendNotice == R.string.phone_send_invalid && sendDigest() != null) sendNotice = null
                if (sendNotice == R.string.phone_draft_limit && !s.isNullOrEmpty()) sendNotice = null
                render()
            }
        })
        add(TextView(this).apply { text = getString(R.string.phone_admin) })
        return ScrollView(this).apply { addView(column) }
    }

    private fun loadDrafts() {
        val current = draftPeriod ?: return
        task({ mayContinue -> offlineResult {
            val key = current.key(SystemClock.elapsedRealtime()) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            if (!mayContinue()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            PhoneControlResult.Value(draftStore.list(key))
        } }, { if (foreground) render(R.string.phone_draft_save_failed) }) { listing, _ ->
            busy = false
            if (!foreground || draftPeriod !== current || !current.isActive(SystemClock.elapsedRealtime())) return@task
            drafts.clear()
            draftSources.clear()
            draftContexts.clear()
            savedDrafts.clear()
            for (draft in listing.drafts) {
                val key = draft.source.receiver to draft.source.target
                drafts[key] = draft.text
                draftSources[key] = draft.source
                draftContexts[key] = draft.context
                savedDrafts[key] = draft
            }
            draftsReady = true
            draftsDamaged = listing.damaged.isNotEmpty()
            draftTarget = null
            draftReceiver = null
            render(if (listing.damaged.isNotEmpty()) R.string.phone_draft_damaged else null)
            if (showingOffline && visibleOfflinePage != null) displayPage(requireNotNull(visibleOfflinePage))
            else if (target == null || period == null) showDrafts()
            else sessionPage?.let { displayPage(it) }
            if (period?.isActive(SystemClock.elapsedRealtime()) == true) scheduleReconciliation(0)
            resumeVoiceJobs()
        }
    }

    private fun queueDraftSave(key: Pair<String, PhoneControlTarget>) {
        draftMutation.incrementAndGet()
        val source = draftSources[key] ?: return
        dirtyDrafts[key] = PhoneDraft(source, drafts[key].orEmpty(), draftContexts[key].orEmpty().toList())
        draftSaveNotice = R.string.phone_draft_saving
        saveNextDraft()
    }

    private fun saveNextDraft() {
        if (savingDraft || dirtyDrafts.isEmpty()) return
        val current = draftPeriod ?: return
        val item = dirtyDrafts.entries.first()
        val key = item.key
        val request = AtomicReference<PhoneDraft?>(item.value)
        dirtyDrafts.remove(key)
        pendingDraftSave = request
        savingDraft = true
        val token = draftGeneration.get()
        networkExecutor.execute {
            val snapshot = request.get() ?: return@execute
            val result = offlineResult {
                val secret = current.key(SystemClock.elapsedRealtime()) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                PhoneControlResult.Value(draftStore.save(snapshot, secret) {
                    draftGeneration.get() == token && current.isActive(SystemClock.elapsedRealtime())
                })
            }
            runOnUiThread {
                if (draftGeneration.get() != token || draftPeriod !== current || isDestroyed || isFinishing) {
                    request.set(null)
                    return@runOnUiThread
                }
                if (!deviceUsable()) {
                    lockWorkspace()
                    return@runOnUiThread
                }
                if (!current.isActive(SystemClock.elapsedRealtime())) {
                    lockDrafts()
                    return@runOnUiThread
                }
                val completed = request.getAndSet(null) ?: return@runOnUiThread
                pendingDraftSave = null
                savingDraft = false
                draftSaveNotice = if (result is PhoneControlResult.Value && result.value == PhoneDraftSave.SAVED) {
                    savedDrafts[key] = completed
                    if (dirtyDrafts.isEmpty()) null else R.string.phone_draft_saving
                } else if (result is PhoneControlResult.Value && result.value in setOf(PhoneDraftSave.BYTE_LIMIT, PhoneDraftSave.COUNT_LIMIT)) {
                    if (dirtyDrafts[key] == null && drafts[key] == completed.text && draftContexts[key].orEmpty() == completed.context) {
                        val previous = savedDrafts[key]
                        if (previous == null) {
                            drafts.remove(key)
                            draftSources.remove(key)
                            draftContexts.remove(key)
                        } else {
                            drafts[key] = previous.text
                            draftContexts[key] = previous.context
                        }
                        if (draftReceiver == key.first && draftTarget == key.second) {
                            changingDraft = true
                            sendInput.setText(previous?.text.orEmpty())
                            changingDraft = false
                        }
                    }
                    R.string.phone_draft_limit
                } else R.string.phone_draft_save_failed
                saveNextDraft()
                if (foreground) render()
            }
        }
    }

    private fun showDrafts() {
        if (!draftsReady) return
        destinationDraft = null
        stopVoicePlayback()
        showingVoice = false
        showingDrafts = true
        showingOffline = false
        selectedOffline = null
        selectedDraft = null
        visibleOfflinePage = null
        conversation.removeAllViews()
        conversation.visibility = View.VISIBLE
        if (drafts.isEmpty()) conversation.addView(TextView(this).apply { text = getString(R.string.phone_draft_empty) })
        if (draftsDamaged) conversation.addView(TextView(this).apply { text = getString(R.string.phone_draft_damaged) })
        for ((key, _) in drafts) {
            val source = draftSources[key] ?: continue
            conversation.addView(Button(this).apply {
                text = getString(R.string.phone_draft_row, source.name, source.agent, source.project,
                    source.receiver, source.target.controllerId, source.target.subjectId)
                setOnClickListener {
                    selectedDraft = source
                    conversation.removeAllViews()
                    render()
                }
            })
        }
        render()
    }

    private fun addDraftContext(source: PhoneOfflineSource, page: PhoneControlReply.SessionPage, entry: PhoneControlEntry) {
        val receiver = draftReceiver ?: return
        val target = draftTarget ?: return
        val draft = draftSource ?: return
        val key = receiver to target
        if (discardingDraft == key) return
        if (key !in drafts && drafts.size >= MAX_DRAFTS) {
            sendNotice = R.string.phone_draft_limit
            render()
            return
        }
        draftSources[key] = draft
        drafts.putIfAbsent(key, "")
        val selectedPage = page.copy(entries = listOf(entry), nextBefore = 0, settings = PhoneSessionSettings(),
            currentPermission = null, currentInteractions = null, queue = null, stopTurnId = null)
        draftContexts[key] = draftContexts[key].orEmpty() + PhoneDraftSelection(source, selectedPage)
        draftContextOffset = ((draftContexts[key].orEmpty().size - 1) / DRAFT_CONTEXT_PAGE_SIZE) * DRAFT_CONTEXT_PAGE_SIZE
        queueDraftSave(key)
        render()
    }

    private fun renderDraftContext() {
        draftContextView.removeAllViews()
        val receiver = draftReceiver ?: return
        val target = draftTarget ?: return
        val key = receiver to target
        if (showingOffline || showingDrafts || period == null || sessionPage == null || destinationDraft != null) {
            draftContextView.addView(TextView(this).apply { text = getString(R.string.phone_draft_detached) })
        }
        draftContextView.addView(TextView(this).apply { text = getString(R.string.phone_offline_copy_notice) })
        val selections = draftContexts[key].orEmpty()
        val lastOffset = ((selections.size - 1).coerceAtLeast(0) / DRAFT_CONTEXT_PAGE_SIZE) * DRAFT_CONTEXT_PAGE_SIZE
        draftContextOffset = minOf(draftContextOffset, lastOffset)
        val end = minOf(draftContextOffset + DRAFT_CONTEXT_PAGE_SIZE, selections.size)
        if (selections.isNotEmpty()) draftContextView.addView(TextView(this).apply {
            text = getString(R.string.phone_draft_context_range, draftContextOffset + 1, end, selections.size)
        })
        for (index in draftContextOffset until end) {
            val selected = selections[index]
            draftContextView.addView(TextView(this).apply {
                text = draftContextText(selected)
                setTextIsSelectable(true)
            })
            draftContextView.addView(Button(this).apply {
                text = getString(R.string.phone_draft_remove_context)
                isEnabled = discardingDraft != key
                setOnClickListener {
                    draftContexts[key] = draftContexts[key].orEmpty().filterIndexed { number, _ -> number != index }
                    if (draftContextOffset >= draftContexts[key].orEmpty().size && draftContextOffset > 0) draftContextOffset -= DRAFT_CONTEXT_PAGE_SIZE
                    queueDraftSave(key)
                    render()
                }
            })
        }
        if (draftContextOffset > 0) draftContextView.addView(Button(this).apply {
            text = getString(R.string.phone_draft_context_previous)
            setOnClickListener { draftContextOffset -= DRAFT_CONTEXT_PAGE_SIZE; render() }
        })
        if (end < selections.size) draftContextView.addView(Button(this).apply {
            text = getString(R.string.phone_draft_context_next)
            setOnClickListener { draftContextOffset += DRAFT_CONTEXT_PAGE_SIZE; render() }
        })
    }

    private fun draftContextText(selected: PhoneDraftSelection): String {
        val entry = selected.page.entries.single()
        val content = when (entry) {
            is PhoneControlEntry.Message -> entry.text
            is PhoneControlEntry.Tool -> "${entry.title}\n${entry.status}\n${entry.content}"
            is PhoneControlEntry.Plan -> entry.text
            is PhoneControlEntry.Question -> entry.question + "\n" + entry.options.joinToString("\n") { "${it.label} ${it.description} ${it.preview}" }
        }
        return getString(R.string.phone_draft_context, selected.source.name, selected.source.receiver,
            selected.source.target.controllerId, selected.source.target.subjectId, selected.page.revision,
            if (entry.truncated) "$content\n${getString(R.string.phone_truncated)}" else content)
    }

    private fun draftSendText(draft: PhoneDraft): String =
        if (draft.context.isEmpty()) draft.text else draft.text + "\n\n" + draft.context.joinToString("\n\n", transform = ::draftContextText)

    private fun confirmDiscardDraft() {
        if (voiceRecorder != null || voicePreparing || voiceSaving) return
        val source = draftSource ?: return
        val current = draftPeriod ?: return
        val key = source.receiver to source.target
        AlertDialog.Builder(this).setTitle(R.string.phone_draft_discard_title).setMessage(R.string.phone_draft_discard_warning)
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_draft_discard) { _, _ ->
                draftMutation.incrementAndGet()
                dirtyDrafts.remove(key)
                discardingDraft = key
                task({ mayContinue -> offlineResult {
                    val secret = current.key(SystemClock.elapsedRealtime()) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                    if (!voiceStore.requestCancellationForDraft(source) { mayContinue() && current.isActive(SystemClock.elapsedRealtime()) })
                        return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                    draftStore.discard(source, secret) { mayContinue() && current.isActive(SystemClock.elapsedRealtime()) }
                    PhoneControlResult.Value(Unit)
                } }, {
                    discardingDraft = null
                    if (foreground) render(R.string.phone_draft_save_failed)
                }) { _, _ ->
                    busy = false
                    discardingDraft = null
                    if (draftPeriod !== current || !current.isActive(SystemClock.elapsedRealtime())) return@task
                    drafts.remove(key)
                    draftSources.remove(key)
                    draftContexts.remove(key)
                    savedDrafts.remove(key)
                    failedDraftCleanup.remove(draftStore.id(source))
                    draftTarget = null
                    draftReceiver = null
                    draftSaveNotice = null
                    if (showingDrafts) showDrafts() else render()
                    resumeVoiceJobs()
                }
            }.show()
    }

    private fun voiceEligible(): Boolean = foreground && period?.isActive(SystemClock.elapsedRealtime()) == true &&
        draftPeriod?.isActive(SystemClock.elapsedRealtime()) == true && draftsReady && !showingVoice && !showingDrafts &&
        !showingOffline && !showingActionHistory && !showingPrepared && !showingRuns && linkedRunSession == null &&
        target != null && sessionPage != null && draftSource?.target == target && draftSource?.receiver == period?.grant?.receiverIdentity

    private fun requestVoiceRecording() {
        if (!voiceEligible() || busy || voicePreparing || voiceSaving || savingDraft || dirtyDrafts.isNotEmpty() ||
            draftSaveNotice != null || discardingDraft != null) return
        val source = draftSource ?: return
        val local = draftPeriod ?: return
        val online = period ?: return
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            voicePermission = PendingVoicePermission(source, online, local)
            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), VOICE_MICROPHONE_REQUEST)
            return
        }
        voicePermission = null
        val key = source.receiver to source.target
        val snapshot = PhoneDraft(source, drafts[key].orEmpty(), draftContexts[key].orEmpty().toList())
        val needsSave = savedDrafts[key] != snapshot
        voicePreparing = true
        val preparationEpoch = ++voicePreparationEpoch
        voiceStatus.setText(R.string.phone_voice_preparing)
        task({ mayContinue -> offlineResult {
            val secret = local.key(SystemClock.elapsedRealtime()) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            val permitted = { foreground && mayContinue() && local.isActive(SystemClock.elapsedRealtime()) && online.isActive(SystemClock.elapsedRealtime()) }
            if (!permitted()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            if (needsSave) {
                val saved = draftStore.save(snapshot, secret, onlyIfAbsentOrSame = true, mayCommit = permitted)
                if (saved != PhoneDraftSave.SAVED) return@offlineResult PhoneControlResult.Value(VoicePreparation(null, saved))
            }
            val revision = draftStore.revision(snapshot, secret)
                ?: return@offlineResult PhoneControlResult.Value(VoicePreparation(null, PhoneDraftSave.CONFLICT))
            if (!permitted()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            val pending = voiceStore.begin(source, draftStore.id(source), revision)
            if (!permitted() || !pendingVoicePreparation.compareAndSet(null, pending)) {
                voiceStore.abort(pending)
                return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            }
            if (!permitted() && pendingVoicePreparation.compareAndSet(pending, null)) {
                voiceStore.abort(pending)
                return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            }
            PhoneControlResult.Value(VoicePreparation(pending, null))
        } }, {
            voicePreparing = false
            busy = false
            if (foreground) {
                voiceStatus.setText(R.string.phone_voice_prepare_failed)
                render()
            }
        }, { result ->
            val pending = (result as? PhoneControlResult.Value)?.value?.pending
            if (pending != null && pendingVoicePreparation.compareAndSet(pending, null)) {
                networkExecutor.execute { voiceStore.abort(pending) }
            }
            if (voicePreparationEpoch == preparationEpoch) voicePreparing = false
        }) { prepared, _ ->
            voicePreparing = false
            busy = false
            val pending = prepared.pending
            if (pending == null) {
                voiceStatus.setText(when (prepared.save) {
                    PhoneDraftSave.BYTE_LIMIT, PhoneDraftSave.COUNT_LIMIT -> R.string.phone_draft_limit
                    PhoneDraftSave.CONFLICT -> R.string.phone_voice_draft_changed
                    else -> R.string.phone_voice_prepare_failed
                })
                render()
                return@task
            }
            if (!pendingVoicePreparation.compareAndSet(pending, null)) return@task
            if (!voiceEligible() || draftPeriod !== local || period !== online || draftSource != source) {
                networkExecutor.execute { voiceStore.abort(pending) }
                render()
                return@task
            }
            if (needsSave) {
                drafts[key] = snapshot.text
                draftSources[key] = source
                savedDrafts[key] = snapshot
            }
            try {
                voiceRecorder = startCaptureRecorder(pending.recording.file)
                voicePending = pending
                voiceStartedAt = SystemClock.elapsedRealtime()
                voiceStatus.setText(R.string.phone_voice_recording)
            } catch (_: RuntimeException) {
                networkExecutor.execute { voiceStore.abort(pending) }
                voiceStatus.setText(R.string.phone_voice_prepare_failed)
            } catch (_: IOException) {
                networkExecutor.execute { voiceStore.abort(pending) }
                voiceStatus.setText(R.string.phone_voice_prepare_failed)
            }
            render()
        }
    }

    private fun cancelVoicePreparation() {
        voicePreparationEpoch++
        if (voicePreparing) {
            generation.incrementAndGet()
            voicePreparing = false
            busy = false
        }
        val pending = pendingVoicePreparation.getAndSet(null) ?: return
        networkExecutor.execute { voiceStore.abort(pending) }
    }

    private fun stopVoice(requested: Boolean) {
        val recorder = voiceRecorder ?: return
        val pending = voicePending ?: return
        voiceRecorder = null
        voicePending = null
        val duration = (SystemClock.elapsedRealtime() - voiceStartedAt).coerceAtLeast(1)
        try {
            recorder.stop()
        } catch (_: RuntimeException) {
            recorder.release()
            networkExecutor.execute { pending.lease.close() }
            if (foreground) voiceStatus.setText(R.string.phone_voice_incomplete)
            render()
            return
        }
        recorder.release()
        voiceSaving = true
        val statusToken = generation.get()
        val statusPeriod = draftPeriod
        if (foreground) voiceStatus.setText(R.string.phone_voice_saving)
        render()
        networkExecutor.execute {
            val result = offlineResult {
                PhoneControlResult.Value(voiceStore.finish(pending, duration, requested))
            }
            runOnUiThread {
                voiceSaving = false
                if (!foreground || !active(statusToken) || draftPeriod !== statusPeriod) return@runOnUiThread
                voiceStatus.setText(when {
                    result !is PhoneControlResult.Value -> R.string.phone_voice_save_failed
                    result.value.bytes > 20L * 1024 * 1024 -> R.string.phone_voice_too_large
                    !requested -> R.string.phone_voice_saved_interrupted
                    else -> R.string.phone_voice_saved
                })
                render()
                if (showingVoice && draftPeriod?.isActive(SystemClock.elapsedRealtime()) == true) showVoiceRecordings()
                if (requested) resumeVoiceJobs()
            }
        }
    }

    /** Resume only durable job intents, under the current workspace and local-draft periods. */
    private fun resumeVoiceJobs() {
        handler.removeCallbacks(voiceRetry)
        if (voiceJobsRunning) { voiceJobsAgain = true; return }
        if (!foreground) return
        val online = period ?: return
        val local = draftPeriod ?: return
        if (!online.isActive(SystemClock.elapsedRealtime()) || !local.isActive(SystemClock.elapsedRealtime())) return
        if (!hasReceiverNetworkAccess(this)) {
            handler.postDelayed(voiceRetry, 10_000)
            return
        }
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: return
        val token = generation.get()
        val mutation = draftMutation.get()
        val draftEpoch = draftGeneration.get()
        val canReview = draftsReady && !savingDraft && dirtyDrafts.isEmpty() && discardingDraft == null
        val draftSnapshot = savedDrafts.toMap()
        val permitted = { foreground && active(token) && period === online && draftPeriod === local &&
            draftMutation.get() == mutation && pairing.binding() == binding && hasReceiverNetworkAccess(this) &&
            online.isActive(SystemClock.elapsedRealtime()) && local.isActive(SystemClock.elapsedRealtime()) }
        voiceJobsRunning = true
        networkExecutor.execute {
            val result = offlineResult {
                var cursor: String? = null
                var pending = false
                val filled = mutableListOf<PhoneDraft>()
                do {
                    if (!permitted()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                    val page = voiceStore.list(cursor)
                    for (record in page.records) {
                        if (!permitted()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                        if (record.source.receiver != online.grant.receiverIdentity) continue
                        if (record.intent == PhoneVoiceIntent.ACCEPTED) {
                            if (!canReview) { pending = true; continue }
                            val row = PhoneVoiceRow(record.id, record.source.target, record.source.project, record.source.agent, true, "completed", "")
                            when (val result = client.voiceResult(online, row, SystemClock.elapsedRealtime(), interaction = false, maySend = permitted)) {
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
                                        val secret = local.key(SystemClock.elapsedRealtime())
                                            ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                                        val saved = draftStore.fillVoiceTranscript(record.source, record.draftRevision, text, secret) {
                                            permitted() && draftGeneration.get() == draftEpoch
                                        }
                                        if (saved == PhoneDraftSave.CANCELLED) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                                        if (saved == PhoneDraftSave.SAVED) filled.add(previous.copy(text = text))
                                    }
                                    if (!voiceStore.markReady(record.id, permitted)) pending = true
                                }
                            }
                            continue
                        }
                        val operation = when (record.intent) {
                            PhoneVoiceIntent.REQUESTED -> {
                                if (record.audio == null || record.audio.bytes > 20L * 1024 * 1024) continue
                                voiceJobs.submit(online, record, permitted)
                            }
                            PhoneVoiceIntent.CANCEL_PENDING -> voiceJobs.cancel(online, record, permitted)
                            PhoneVoiceIntent.RETRY_PENDING -> voiceJobs.retry(online, record, permitted)
                            else -> continue
                        }
                        when (operation) {
                            is PhoneControlResult.Value -> {
                                val stored = when (record.intent) {
                                    PhoneVoiceIntent.REQUESTED -> voiceStore.markSubmitted(record.id, permitted)
                                    PhoneVoiceIntent.CANCEL_PENDING -> voiceStore.markCancelled(record.id, permitted)
                                    PhoneVoiceIntent.RETRY_PENDING -> voiceStore.markRetried(record.id, requireNotNull(record.retryOperation), permitted)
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
            runOnUiThread {
                voiceJobsRunning = false
                if (!foreground || period !== online || draftPeriod !== local) return@runOnUiThread
                if (result is PhoneControlResult.Failure && active(token) && result.outcome in setOf(
                        PhoneControlOutcome.REVOKED, PhoneControlOutcome.EXPIRED, PhoneControlOutcome.UNAUTHENTICATED)) {
                    showFailure(result.outcome)
                    return@runOnUiThread
                }
                if (result is PhoneControlResult.Value && active(token) && draftMutation.get() == mutation && draftGeneration.get() == draftEpoch) {
                    for (draft in result.value.filled) {
                        val key = draft.source.receiver to draft.source.target
                        drafts[key] = draft.text
                        savedDrafts[key] = draft
                        if (draftReceiver == key.first && draftTarget == key.second) {
                            changingDraft = true
                            sendInput.setText(draft.text)
                            changingDraft = false
                        }
                    }
                    if (result.value.filled.isNotEmpty()) render()
                }
                if (voiceJobsAgain) {
                    voiceJobsAgain = false
                    handler.post(voiceRetry)
                } else if (result !is PhoneControlResult.Value || result.value.pending) handler.postDelayed(voiceRetry, 10_000)
                if (active(token) && showingVoice && !showingVoiceArchive) showVoiceRecordings()
            }
        }
    }

    private fun showVoiceRecordings(after: String? = null) {
        val local = draftPeriod ?: return
        stopVoicePlayback()
        showingVoice = true
        showingVoiceArchive = false
        clearVoiceReview()
        showingDrafts = false
        showingOffline = false
        handler.removeCallbacks(refreshPoll)
        task({ mayContinue -> offlineResult {
            if (local.key(SystemClock.elapsedRealtime()) == null) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            if (!foreground || !mayContinue()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            PhoneControlResult.Value(voiceStore.list(after))
        } }, {
            busy = false
            if (foreground) render(R.string.phone_voice_load_failed)
        }) { listing, _ ->
            busy = false
            if (!foreground || draftPeriod !== local || !local.isActive(SystemClock.elapsedRealtime())) return@task
            render()
            conversation.removeAllViews()
            conversation.visibility = View.VISIBLE
            if (listing.records.isEmpty() && listing.damaged == 0) conversation.addView(TextView(this).apply { setText(R.string.phone_voice_empty) })
            if (listing.damaged > 0) conversation.addView(TextView(this).apply { setText(R.string.phone_voice_damaged) })
            for (recording in listing.records) {
                val source = recording.source
                val status = when {
                    recording.audio == null -> R.string.phone_voice_incomplete
                    recording.audio.bytes > 20L * 1024 * 1024 -> R.string.phone_voice_too_large
                    recording.intent == PhoneVoiceIntent.UNDECIDED -> R.string.phone_voice_choose
                    recording.intent == PhoneVoiceIntent.KEPT -> R.string.phone_voice_kept
                    recording.intent == PhoneVoiceIntent.ACCEPTED -> R.string.phone_voice_job_accepted
                    recording.intent == PhoneVoiceIntent.READY -> R.string.phone_voice_job_ready
                    recording.intent == PhoneVoiceIntent.RETRY_PENDING -> R.string.phone_voice_job_retry_pending
                    recording.intent == PhoneVoiceIntent.CANCEL_PENDING -> R.string.phone_voice_job_cancel_pending
                    recording.intent == PhoneVoiceIntent.CANCELLED -> R.string.phone_voice_job_cancelled
                    else -> R.string.phone_voice_unavailable
                }
                conversation.addView(TextView(this).apply {
                    text = getString(R.string.phone_voice_row, source.name, source.agent, source.project,
                        source.receiver, source.target.controllerId, source.target.subjectId, recording.id, getString(status))
                })
                if (recording.audio != null) conversation.addView(Button(this).apply {
                    setText(R.string.phone_voice_play)
                    setOnClickListener { playVoice(recording.id, local) }
                })
                if (recording.audio != null && recording.intent in setOf(PhoneVoiceIntent.UNDECIDED, PhoneVoiceIntent.KEPT)) {
                    conversation.addView(Button(this).apply {
                        setText(R.string.phone_voice_request)
                        setOnClickListener { chooseVoice(recording.id, local, true) }
                    })
                    if (recording.intent == PhoneVoiceIntent.UNDECIDED) conversation.addView(Button(this).apply {
                        setText(R.string.phone_voice_keep)
                        setOnClickListener { chooseVoice(recording.id, local, false) }
                    })
                }
            }
            if (after != null) conversation.addView(Button(this).apply {
                setText(R.string.phone_voice_first)
                setOnClickListener { showVoiceRecordings() }
            })
            listing.next?.let { cursor -> conversation.addView(Button(this).apply {
                setText(R.string.phone_voice_next)
                setOnClickListener { showVoiceRecordings(cursor) }
            }) }
        }
    }

    private fun showVoiceArchive(after: String? = null) {
        val online = period ?: return
        val local = draftPeriod ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: return
        stopVoicePlayback()
        showingVoice = true
        showingVoiceArchive = true
        showingDrafts = false
        showingOffline = false
        showingActionHistory = false
        showingPrepared = false
        showingRuns = false
        clearVoiceReview()
        handler.removeCallbacks(refreshPoll)
        task({ maySend -> client.voiceHistory(online, SystemClock.elapsedRealtime(), after) {
            foreground && maySend() && pairing.binding() == binding && online.isActive(SystemClock.elapsedRealtime()) &&
                local.isActive(SystemClock.elapsedRealtime())
        } }, { outcome -> if (foreground) showFailure(outcome) }) { page, _ ->
            busy = false
            if (!foreground || period !== online || draftPeriod !== local || !online.confirmInteraction(SystemClock.elapsedRealtime()) ||
                !local.isActive(SystemClock.elapsedRealtime()) || pairing.binding() != binding || !showingVoice || !showingVoiceArchive) return@task
            scheduleExpiry()
            render()
            conversation.removeAllViews()
            conversation.visibility = View.VISIBLE
            if (page.records.isEmpty()) conversation.addView(TextView(this).apply { setText(R.string.phone_voice_archive_empty) })
            for (row in page.records) {
                conversation.addView(TextView(this).apply {
                    text = getString(R.string.phone_voice_archive_row, row.agent, row.project,
                        row.target.controllerId, row.target.subjectId, row.id)
                })
                conversation.addView(TextView(this).apply { setText(when (row.state) {
                    "pending", "running" -> R.string.phone_voice_state_pending
                    "retrying" -> R.string.phone_voice_state_retrying
                    "completed" -> R.string.phone_voice_state_completed
                    "failed" -> R.string.phone_voice_state_failed
                    else -> R.string.phone_voice_job_cancelled
                }) })
                if (row.failure.isNotEmpty()) conversation.addView(TextView(this).apply {
                    text = getString(R.string.phone_voice_state_failure_detail, row.failure)
                })
                if (row.hasResult) conversation.addView(Button(this).apply {
                    setText(R.string.phone_voice_archive_review)
                    setOnClickListener { reviewArchivedVoice(row) }
                }) else conversation.addView(TextView(this).apply { setText(R.string.phone_voice_archive_pending) })
                if (row.state == "failed") conversation.addView(Button(this).apply {
                    setText(R.string.phone_voice_job_retry)
                    setOnClickListener { retryArchivedVoice(row) }
                })
            }
            if (page.nextAfter.isNotEmpty()) conversation.addView(Button(this).apply {
                setText(R.string.phone_voice_archive_next)
                setOnClickListener { showVoiceArchive(page.nextAfter) }
            })
        }
    }

    private fun retryArchivedVoice(row: PhoneVoiceRow) {
        val online = period ?: return
        val local = draftPeriod ?: return
        task({ mayContinue -> offlineResult {
            val permitted = { foreground && mayContinue() && online.isActive(SystemClock.elapsedRealtime()) &&
                local.isActive(SystemClock.elapsedRealtime()) }
            if (!permitted()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            var cursor: String? = null
            var match: PhoneVoiceRecord? = null
            do {
                val page = voiceStore.list(cursor)
                match = page.records.firstOrNull { it.id == row.id }
                cursor = page.next
            } while (match == null && cursor != null && permitted())
            val record = match ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            if (record.source.receiver != online.grant.receiverIdentity || record.source.target != row.target ||
                record.source.project != row.project || record.source.agent != row.agent) {
                return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.OUT_OF_SCOPE)
            }
            var retry: String
            do { retry = phoneControlHex(ByteArray(16).also { java.security.SecureRandom().nextBytes(it) }) }
            while (retry == "00".repeat(16))
            if (!voiceStore.requestRetry(record.id, retry, permitted)) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            PhoneControlResult.Value(Unit)
        } }, { outcome -> if (foreground) showFailure(outcome) }) { _, _ ->
            busy = false
            if (foreground && period === online && draftPeriod === local) {
                showVoiceArchive()
                resumeVoiceJobs()
            }
        }
    }

    private fun reviewArchivedVoice(row: PhoneVoiceRow) {
        val online = period ?: return
        val local = draftPeriod ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: return
        task({ maySend -> client.voiceResult(online, row, SystemClock.elapsedRealtime()) {
            foreground && maySend() && pairing.binding() == binding && online.isActive(SystemClock.elapsedRealtime()) &&
                local.isActive(SystemClock.elapsedRealtime())
        } }, { outcome -> if (foreground) showFailure(outcome) }) { result, _ ->
            busy = false
            if (!foreground || period !== online || draftPeriod !== local || !showingVoice || !showingVoiceArchive ||
                !online.confirmInteraction(SystemClock.elapsedRealtime()) || !local.isActive(SystemClock.elapsedRealtime()) ||
                pairing.binding() != binding) return@task
            voiceReview = result
            voicePage = result.firstPage
            voiceDestination = null
            voiceReviewedDraft = null
            val text = result.text
            if (text == null) {
                displayVoiceReview(R.string.phone_voice_archive_limit)
                return@task
            }
            val key = result.receiver to result.row.target
            val source = draftSources[key]
            val saved = savedDrafts[key]
            if (source == null || saved == null || source.project != row.project || source.agent != row.agent ||
                draftStore.id(source) != result.draft || saved.source != source || saved.text.isNotEmpty() ||
                drafts[key] != saved.text || draftContexts[key].orEmpty() != saved.context ||
                savingDraft || dirtyDrafts.isNotEmpty() || discardingDraft != null) {
                displayVoiceReview()
                return@task
            }
            val mutation = draftMutation.get()
            val generationAtStart = draftGeneration.get()
            voiceApplying = true
            task({ mayCommit -> offlineResult {
                val secret = local.key(SystemClock.elapsedRealtime()) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                PhoneControlResult.Value(draftStore.fillVoiceTranscript(source, result.revision, text, secret) {
                    foreground && showingVoice && showingVoiceArchive && mayCommit() && draftMutation.get() == mutation && draftGeneration.get() == generationAtStart &&
                        pairing.binding() == binding && online.isActive(SystemClock.elapsedRealtime()) && local.isActive(SystemClock.elapsedRealtime())
                })
            } }, { outcome ->
                voiceApplying = false
                if (foreground) showFailure(outcome)
            }, { voiceApplying = false }) { outcome, _ ->
                voiceApplying = false
                busy = false
                if (!foreground || !showingVoice || !showingVoiceArchive || voiceReview !== result || period !== online || draftPeriod !== local ||
                    !online.isActive(SystemClock.elapsedRealtime()) || !local.isActive(SystemClock.elapsedRealtime())) return@task
                if (outcome == PhoneDraftSave.SAVED && draftMutation.get() == mutation) {
                    val filled = saved.copy(text = text)
                    drafts[key] = filled.text
                    savedDrafts[key] = filled
                    voiceReviewedDraft = source
                }
                displayVoiceReview(if (outcome == PhoneDraftSave.BYTE_LIMIT || outcome == PhoneDraftSave.COUNT_LIMIT)
                    R.string.phone_voice_archive_limit else null)
            }
        }
    }

    private fun clearVoiceReview() {
        voiceReview = null
        voicePage = null
        voiceDestination = null
        voiceReviewedDraft = null
    }

    private fun displayVoiceReview(message: Int? = null) {
        val result = voiceReview ?: return
        val page = voicePage ?: return
        if (!foreground || !showingVoice || !showingVoiceArchive || period?.isActive(SystemClock.elapsedRealtime()) != true ||
            draftPeriod?.isActive(SystemClock.elapsedRealtime()) != true) return
        render()
        conversation.removeAllViews()
        conversation.visibility = View.VISIBLE
        conversation.addView(TextView(this).apply {
            text = getString(R.string.phone_voice_archive_original, result.row.agent, result.row.project,
                result.row.target.controllerId, result.row.target.subjectId)
        })
        conversation.addView(TextView(this).apply {
            text = getString(R.string.phone_voice_archive_page, page.offset + 1,
                page.offset + page.text.toByteArray(Charsets.UTF_8).size, result.totalBytes)
        })
        conversation.addView(TextView(this).apply { text = page.text; setTextIsSelectable(true) })
        if (page.offset > 0) conversation.addView(Button(this).apply {
            setText(R.string.phone_voice_archive_first_page)
            setOnClickListener { readVoiceReviewPage(0) }
        })
        if (page.nextOffset != 0) conversation.addView(Button(this).apply {
            setText(R.string.phone_voice_archive_next_page)
            setOnClickListener { readVoiceReviewPage(page.nextOffset) }
        })
        conversation.addView(TextView(this).apply {
            setText(message ?: when {
                result.text == null -> R.string.phone_voice_archive_limit
                voiceReviewedDraft != null -> R.string.phone_voice_archive_filled
                else -> R.string.phone_voice_archive_preserved
            })
        })
        voiceReviewedDraft?.let { source -> conversation.addView(Button(this).apply {
            setText(R.string.phone_voice_archive_open)
            setOnClickListener {
                showingVoice = false
                showingVoiceArchive = false
                showingDrafts = true
                selectedDraft = source
                conversation.removeAllViews()
                render()
            }
        }) }
        conversation.addView(Button(this).apply {
            setText(R.string.phone_voice_archive_choose)
            setOnClickListener { chooseVoiceDestination() }
        })
        voiceDestination?.let { destination ->
            conversation.addView(TextView(this).apply {
                text = getString(R.string.phone_voice_archive_destination, destination.summary.name, destination.summary.agent,
                    destination.summary.project, destination.target.controllerId, destination.target.subjectId)
            })
            conversation.addView(Button(this).apply { setText(R.string.phone_voice_archive_insert); setOnClickListener { applyVoiceReview(false) } })
            conversation.addView(Button(this).apply { setText(R.string.phone_voice_archive_replace); setOnClickListener { applyVoiceReview(true) } })
        }
    }

    private fun readVoiceReviewPage(offset: Int) {
        val online = period ?: return
        val local = draftPeriod ?: return
        val result = voiceReview ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: return
        task({ maySend -> client.voiceResultPage(online, result, offset, SystemClock.elapsedRealtime()) {
            foreground && maySend() && pairing.binding() == binding && online.isActive(SystemClock.elapsedRealtime()) &&
                local.isActive(SystemClock.elapsedRealtime())
        } }, { outcome ->
            if (outcome == PhoneControlOutcome.OUT_OF_SCOPE) clearVoiceReview()
            if (foreground) showFailure(outcome)
        }) { page, _ ->
            busy = false
            if (!foreground || !showingVoice || !showingVoiceArchive || voiceReview !== result || period !== online || draftPeriod !== local ||
                !online.confirmInteraction(SystemClock.elapsedRealtime()) || !local.isActive(SystemClock.elapsedRealtime()) ||
                pairing.binding() != binding) return@task
            voicePage = page
            scheduleExpiry()
            displayVoiceReview()
        }
    }

    private fun chooseVoiceDestination(cursor: PhoneBrowseCursor? = null) {
        val online = period ?: return
        val local = draftPeriod ?: return
        val result = voiceReview ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: return
        task({ maySend -> PhoneControlBrowser(client).page(online, cursor, true) {
            foreground && maySend() && pairing.binding() == binding && online.isActive(SystemClock.elapsedRealtime()) &&
                local.isActive(SystemClock.elapsedRealtime())
        } }, { outcome -> if (foreground) showFailure(outcome) }) { page, _ ->
            busy = false
            if (!foreground || !showingVoice || !showingVoiceArchive || period !== online || draftPeriod !== local || voiceReview !== result ||
                !online.confirmInteraction(SystemClock.elapsedRealtime()) || !local.isActive(SystemClock.elapsedRealtime()) ||
                pairing.binding() != binding) return@task
            render()
            conversation.removeAllViews()
            conversation.visibility = View.VISIBLE
            if (page.rows.isEmpty()) conversation.addView(TextView(this).apply { setText(R.string.phone_no_sessions) })
            for (row in page.rows.filterNot { it.summary.truncated }) conversation.addView(Button(this).apply {
                isAllCaps = false
                text = getString(R.string.phone_session_row, row.summary.name, row.summary.agent, row.summary.project,
                    sessionState(row.summary.status))
                contentDescription = getString(R.string.phone_session_row_description, row.summary.name, row.summary.agent, row.summary.project,
                    sessionState(row.summary.status), row.target.controllerId, row.target.subjectId, "")
                setOnClickListener { voiceDestination = row; displayVoiceReview() }
            })
            page.next?.let { next -> conversation.addView(Button(this).apply {
                setText(R.string.phone_more_sessions)
                setOnClickListener { chooseVoiceDestination(next) }
            }) }
        }
    }

    private fun applyVoiceReview(replace: Boolean) {
        val online = period ?: return
        val local = draftPeriod ?: return
        val result = voiceReview ?: return
        val destination = voiceDestination ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: return
        val key = online.grant.receiverIdentity to destination.target
        val source = draftSources[key] ?: PhoneOfflineSource(key.first, key.second, destination.summary.name,
            destination.summary.agent, destination.summary.project)
        val previous = savedDrafts[key]
        if (source.agent != destination.summary.agent || source.project != destination.summary.project ||
            savingDraft || dirtyDrafts.isNotEmpty() || discardingDraft != null ||
            (key in drafts && (previous == null || previous.text != drafts[key] || previous.context != draftContexts[key].orEmpty()))) {
            displayVoiceReview(R.string.phone_voice_archive_conflict)
            return
        }
        val original = result.text
        if (original == null) {
            displayVoiceReview(R.string.phone_voice_archive_limit)
            return
        }
        val text = if (replace) original else (previous?.text ?: "") + original
        val mutation = draftMutation.get()
        val generationAtStart = draftGeneration.get()
        voiceApplying = true
        task({ maySend ->
            val permitted = { foreground && showingVoice && showingVoiceArchive && maySend() && pairing.binding() == binding &&
                online.isActive(SystemClock.elapsedRealtime()) && local.isActive(SystemClock.elapsedRealtime()) &&
                draftMutation.get() == mutation && draftGeneration.get() == generationAtStart }
            when (val read = client.readSession(online, destination.target, SystemClock.elapsedRealtime(), maySend = permitted)) {
                is PhoneControlResult.Failure -> read
                is PhoneControlResult.Value -> offlineResult {
                    val secret = local.key(SystemClock.elapsedRealtime()) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                    PhoneControlResult.Value(draftStore.editVoiceTranscript(source, previous, text, secret, permitted))
                }
            }
        }, { outcome -> voiceApplying = false; if (foreground) showFailure(outcome) }, { voiceApplying = false }) { saved, _ ->
            voiceApplying = false
            busy = false
            if (!foreground || !showingVoice || !showingVoiceArchive || voiceReview !== result || period !== online || draftPeriod !== local ||
                !online.isActive(SystemClock.elapsedRealtime()) || !local.isActive(SystemClock.elapsedRealtime())) return@task
            if (saved == PhoneDraftSave.SAVED && draftMutation.get() == mutation) {
                val draft = PhoneDraft(source, text, previous?.context.orEmpty())
                drafts[key] = text
                draftSources[key] = source
                draftContexts[key] = draft.context
                savedDrafts[key] = draft
                voiceReviewedDraft = source
                displayVoiceReview(R.string.phone_voice_archive_saved)
            } else displayVoiceReview(if (saved == PhoneDraftSave.BYTE_LIMIT || saved == PhoneDraftSave.COUNT_LIMIT)
                R.string.phone_voice_archive_limit else R.string.phone_voice_archive_conflict)
        }
    }

    private fun chooseVoice(id: String, local: PhoneOfflinePeriod, transcribe: Boolean) {
        task({ mayContinue -> offlineResult {
            if (local.key(SystemClock.elapsedRealtime()) == null) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            val changed = voiceStore.choose(id, transcribe) {
                foreground && mayContinue() && local.isActive(SystemClock.elapsedRealtime())
            }
            if (changed) PhoneControlResult.Value(Unit) else PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        } }, {
            busy = false
            if (foreground) render(R.string.phone_voice_save_failed)
        }) { _, _ ->
            busy = false
            if (foreground && draftPeriod === local && local.isActive(SystemClock.elapsedRealtime())) showVoiceRecordings()
            if (transcribe) resumeVoiceJobs()
        }
    }

    private fun playVoice(id: String, local: PhoneOfflinePeriod) {
        stopVoicePlayback()
        val playbackEpoch = voicePlaybackEpoch
        voicePlaybackPreparing = true
        task({ mayContinue -> offlineResult {
            if (!foreground || !mayContinue() || !local.isActive(SystemClock.elapsedRealtime())) {
                return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            }
            val original = voiceStore.original(id) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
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
            val permitted = { foreground && mayContinue() && local.isActive(SystemClock.elapsedRealtime()) }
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
            busy = false
            if (foreground) render(R.string.phone_voice_play_failed)
        }, { result ->
            val player = (result as? PhoneControlResult.Value)?.value
            if (player != null && pendingVoicePlayer.compareAndSet(player, null)) player.release()
            if (voicePlaybackEpoch == playbackEpoch) voicePlaybackPreparing = false
        }) { _, _ ->
            voicePlaybackPreparing = false
            busy = false
            val player = pendingVoicePlayer.getAndSet(null) ?: return@task
            if (!foreground || draftPeriod !== local || !local.isActive(SystemClock.elapsedRealtime()) || !showingVoice) {
                player.release()
                return@task
            }
            voicePlayer = player
            player.setOnCompletionListener {
                if (voicePlayer === it) {
                    stopVoicePlayback()
                    if (foreground) render()
                }
            }
            player.setOnErrorListener { _, _, _ ->
                stopVoicePlayback()
                if (foreground) render(R.string.phone_voice_play_failed)
                true
            }
            try {
                player.start()
                render(R.string.phone_voice_playing)
            } catch (_: IllegalStateException) {
                stopVoicePlayback()
                render(R.string.phone_voice_play_failed)
            }
        }
    }

    private fun stopVoicePlayback() {
        voicePlaybackEpoch++
        if (voicePlaybackPreparing) {
            generation.incrementAndGet()
            voicePlaybackPreparing = false
            busy = false
        }
        pendingVoicePlayer.getAndSet(null)?.release()
        voicePlayer?.release()
        voicePlayer = null
    }

    private fun clearDrafts() {
        sendReview?.dismiss()
        sendReview = null
        stopVoicePlayback()
        if (voiceRecorder != null) stopVoice(false)
        cancelVoicePreparation()
        voicePermission = null
        draftGeneration.incrementAndGet()
        draftMutation.incrementAndGet()
        draftPeriod?.lock()
        draftPeriod = null
        draftsReady = false
        draftsDamaged = false
        savingDraft = false
        pendingDraftSave?.set(null)
        pendingDraftSave = null
        discardingDraft = null
        dirtyDrafts.clear()
        drafts.clear()
        savedDrafts.clear()
        failedDraftCleanup.clear()
        draftSources.clear()
        draftContexts.clear()
        destinationDraft = null
        draftSource = null
        draftContextOffset = 0
        draftTarget = null
        draftReceiver = null
        selectedDraft = null
        showingDrafts = false
        showingVoice = false
        showingVoiceArchive = false
        clearVoiceReview()
        voiceApplying = false
        draftSaveNotice = null
        handler.removeCallbacks(draftExpiryCheck)
        changingDraft = true
        sendInput.text.clear()
        changingDraft = false
        draftContextView.removeAllViews()
    }

    private fun lockDrafts() {
        clearDrafts()
        if (showingOffline && visibleOfflinePage != null) displayPage(requireNotNull(visibleOfflinePage))
        else conversation.removeAllViews()
        render(R.string.phone_locked)
    }

    private fun scheduleDraftExpiry() {
        handler.removeCallbacks(draftExpiryCheck)
        val remaining = draftPeriod?.remainingMs(SystemClock.elapsedRealtime()) ?: return
        if (remaining == 0L) lockDrafts() else handler.postDelayed(draftExpiryCheck, remaining)
    }

    private fun selectDraft() {
        val current = period
        val source = when {
            !draftsReady || draftPeriod?.isActive(SystemClock.elapsedRealtime()) != true -> null
            showingVoice -> null
            showingDrafts -> selectedDraft
            showingOffline -> selectedOffline?.source
            current != null && target != null && linkedRunSession == null && !showingActionHistory && !showingPrepared && !showingRuns ->
                destinationDraft ?: selectedSource?.takeIf { it.target == target && it.receiver == current.grant.receiverIdentity }
                    ?: PhoneOfflineSource(current.grant.receiverIdentity, requireNotNull(target), getString(R.string.phone_open_session), "", "")
            else -> null
        }
        val selected = source?.target
        val receiver = source?.receiver
        draftSource = if (source == null) null else draftSources[source.receiver to source.target] ?: source
        if (draftTarget == selected && draftReceiver == receiver && (selected != null || sendInput.text.isEmpty())) return
        if (voiceRecorder == null) voiceStatus.text = ""
        draftTarget = selected
        draftReceiver = receiver
        draftContextOffset = 0
        sendNotice = null
        changingDraft = true
        sendInput.setText(if (selected != null && receiver != null) drafts[receiver to selected].orEmpty() else "")
        changingDraft = false
    }

    private fun renderWorkspaceTools(unlocked: Boolean) {
        if (!unlocked) workspaceToolsExpanded = false
        workspaceTools.visibility = if (!unlocked || workspaceToolsExpanded) View.VISIBLE else View.GONE
        workspaceToolsButton.visibility = if (unlocked) View.VISIBLE else View.GONE
        workspaceToolsButton.isEnabled = !busy
        workspaceToolsButton.setText(if (workspaceToolsExpanded) R.string.phone_tools_less else R.string.phone_tools_more)
        workspaceToolsButton.contentDescription = getString(if (workspaceToolsExpanded) R.string.phone_tools_hide else R.string.phone_tools_show)
        workspaceToolsButton.stateDescription = getString(if (workspaceToolsExpanded) R.string.phone_tools_expanded else R.string.phone_tools_collapsed)
    }

    private fun render(message: Int? = null) {
        selectDraft()
        statusView.text = when {
            message != null -> getString(message)
            busy -> getString(R.string.phone_busy)
            period?.isActive(SystemClock.elapsedRealtime()) == true -> getString(R.string.phone_unlocked)
            currentStatus is PhoneControlStatus.Pending -> getString(R.string.phone_pending, (currentStatus as PhoneControlStatus.Pending).value.matchingCode)
            offlinePeriod?.isActive(SystemClock.elapsedRealtime()) == true -> getString(R.string.phone_offline_unlocked)
            currentStatus is PhoneControlStatus.Granted -> getString(R.string.phone_locked)
            else -> getString(R.string.phone_disabled)
        }
        val unlocked = period?.isActive(SystemClock.elapsedRealtime()) == true
        val offlineUnlocked = offlinePeriod?.isActive(SystemClock.elapsedRealtime()) == true
        val draftUnlocked = draftPeriod?.isActive(SystemClock.elapsedRealtime()) == true && draftsReady
        queueEditButton.visibility = if (foreground && unlocked && !queueEdit?.text.isNullOrEmpty()) View.VISIBLE else View.GONE
        introView.visibility = if (unlocked) View.GONE else View.VISIBLE
        renderWorkspaceTools(unlocked)
        val showComposer = foreground && !showingSelection && draftUnlocked && draftSource != null
        sendInput.visibility = if (showComposer) View.VISIBLE else View.GONE
        val currentDraftKey = if (draftReceiver != null && draftTarget != null) requireNotNull(draftReceiver) to requireNotNull(draftTarget) else null
        sendInput.isEnabled = !voicePreparing && !voiceApplying && (currentDraftKey == null || currentDraftKey != discardingDraft)
        val saved = currentDraftKey != null && draftSource != null && savedDrafts[currentDraftKey] ==
            PhoneDraft(requireNotNull(draftSource), drafts[currentDraftKey].orEmpty(), draftContexts[currentDraftKey].orEmpty())
        sendButton.visibility = if (showComposer) View.VISIBLE else View.GONE
        sendStatus.visibility = if (showComposer) View.VISIBLE else View.GONE
        draftContextView.visibility = if (showComposer) View.VISIBLE else View.GONE
        draftDiscardButton.visibility = if (showComposer && draftReceiver != null && draftTarget != null && (draftReceiver to draftTarget) in drafts) View.VISIBLE else View.GONE
        draftDiscardButton.isEnabled = !busy && voiceRecorder == null && !voicePreparing && !voiceSaving
        draftDestinationButton.visibility = if (showComposer && showingDrafts && selectedDraft != null && unlocked) View.VISIBLE else View.GONE
        draftDestinationButton.isEnabled = !busy && saved && !savingDraft && dirtyDrafts.isEmpty() && draftSaveNotice == null
        renderDraftContext()
        val related = relatedPendingActions()
        val acceptedStates = setOf(PhoneActionState.ACCEPTED, PhoneActionState.QUEUED, PhoneActionState.DISPATCHED, PhoneActionState.COMPLETED)
        val resolvedStates = acceptedStates + setOf(PhoneActionState.FENCED_NO_EFFECT, PhoneActionState.REMOVED)
        val unresolved = related.any { actionEvidence[it.operationId]?.state !in resolvedStates }
        val reviewNeeded = related.any { actionEvidence[it.operationId]?.state == PhoneActionState.FENCED_NO_EFFECT && it.operationId !in reviewedFences }
        val acceptedDraft = related.any { actionEvidence[it.operationId]?.state in acceptedStates &&
            actionEvidence[it.operationId]?.state != PhoneActionState.QUEUED && it.payloadHash == sendDigest() }
        val wrongTarget = draftTarget != null &&
            destinationDraft != draftSource && (draftTarget != target || draftReceiver != period?.grant?.receiverIdentity)
        sendStatus.text = getString(when {
            sendNotice == R.string.phone_draft_limit -> R.string.phone_draft_limit
            draftSaveNotice != null -> requireNotNull(draftSaveNotice)
            currentDraftKey != null && currentDraftKey in drafts && !saved -> R.string.phone_draft_save_failed
            draftSource?.let { draftStore.id(it) } in failedDraftCleanup -> R.string.phone_draft_cleanup_failed
            settingBlocked() -> settingStatus()
            wrongTarget -> R.string.phone_send_other_session
            reviewNeeded -> R.string.phone_send_review
            unresolved && related.any { actionEvidence[it.operationId]?.state == PhoneActionState.REJECTED } -> R.string.phone_send_rejected
            unresolved && related.any { actionEvidence[it.operationId]?.state == PhoneActionState.DETAILS_REMOVED } -> R.string.phone_action_removed
            unresolved -> sendNotice ?: R.string.phone_send_unknown
            related.any { it.action == 10 && actionEvidence[it.operationId]?.state == PhoneActionState.COMPLETED } -> R.string.phone_replacement_cancel_acknowledged
            related.any { actionEvidence[it.operationId]?.state == PhoneActionState.COMPLETED } -> R.string.phone_action_completed
            related.any { actionEvidence[it.operationId]?.state == PhoneActionState.DISPATCHED } -> R.string.phone_action_dispatched
            related.any { actionEvidence[it.operationId]?.state == PhoneActionState.QUEUED } -> R.string.phone_action_queued
            related.any { actionEvidence[it.operationId]?.state == PhoneActionState.REMOVED } -> R.string.phone_queue_entry_removed
            related.any { actionEvidence[it.operationId]?.state == PhoneActionState.ACCEPTED } -> R.string.phone_action_accepted
            related.any { actionEvidence[it.operationId]?.state == PhoneActionState.FENCED_NO_EFFECT } -> R.string.phone_send_fenced
            sendNotice in setOf(R.string.phone_send_pending, R.string.phone_send_unknown, R.string.phone_send_unsupported) -> R.string.phone_send_ready
            else -> sendNotice ?: if (saved) R.string.phone_draft_saved else R.string.phone_send_ready
        })
        sendButton.isEnabled = saved && unlocked && draftUnlocked && !showingDrafts && !busy && !savingDraft && dirtyDrafts.isEmpty() && draftSaveNotice == null &&
            reconciliationLoaded && !wrongTarget && !unresolved && !reviewNeeded && !acceptedDraft &&
            !settingBlocked() &&
            linkedRunSession == null && sendInput.text.isNotEmpty() &&
            sessionPage?.status in setOf("ready", "admitting", "preparing", "prompting", "running", "waiting_permission", "cancelling") &&
            target != null && !showingOffline && !showingActionHistory
        val answers = relatedAnswers()
        val notice = if (answerNoticeTarget == target) answerNotice else null
        val answerable = sessionPage?.currentInteractions?.let { current ->
            current.entries.filterIsInstance<PhoneControlEntry.Question>().groupBy { it.requestId }.values.any { answerableQuestions(it, current) } ||
                (!current.incomplete && current.entries.any { it is PhoneControlEntry.Plan && !it.truncated })
        } == true && linkedRunSession == null
        val answerMessage = when {
            !answerStorageAvailable && reconciliationLoaded && answerable -> R.string.phone_answer_storage_unavailable
            answers.any { actionEvidence[it.operationId]?.state !in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED, PhoneActionState.FENCED_NO_EFFECT) } ->
                notice ?: R.string.phone_answer_unknown
            answers.any { actionEvidence[it.operationId]?.state == PhoneActionState.FENCED_NO_EFFECT && it.operationId !in reviewedFences } -> R.string.phone_answer_review
            answers.any { actionEvidence[it.operationId]?.state == PhoneActionState.ACCEPTED || actionEvidence[it.operationId]?.state == PhoneActionState.COMPLETED } -> R.string.phone_answer_accepted
            answers.isNotEmpty() -> R.string.phone_answer_fenced
            else -> notice
        }
        answerStatus.visibility = if (foreground && unlocked && target != null && sessionPage != null && !showingOffline &&
            !showingDrafts && !showingSelection && !showingActionHistory && !showingPrepared && !showingRuns && !showingVoice && answerMessage != null) View.VISIBLE else View.GONE
        if (answerMessage != null) answerStatus.setText(answerMessage)
        updateAnswerControls()
        updateStopControl()
        updateStopAndSendControl()
        updateSettingControl()
        updateQueueControls()
        enableButton.visibility = if (currentStatus is PhoneControlStatus.Granted) View.GONE else View.VISIBLE
        checkButton.visibility = if (currentStatus is PhoneControlStatus.Pending) View.VISIBLE else View.GONE
        unlockButton.visibility = if (currentStatus is PhoneControlStatus.Granted && !unlocked) View.VISIBLE else View.GONE
        offlineUnlockButton.visibility = if (!offlineUnlocked) View.VISIBLE else View.GONE
        offlineUnlockButton.isEnabled = !busy
        draftUnlockButton.visibility = if (!draftUnlocked) View.VISIBLE else View.GONE
        draftUnlockButton.isEnabled = !busy
        draftListButton.visibility = if (draftUnlocked) View.VISIBLE else View.GONE
        draftListButton.isEnabled = !busy
        voiceListButton.visibility = if (foreground && draftUnlocked) View.VISIBLE else View.GONE
        voiceListButton.isEnabled = !busy && voiceRecorder == null && !voiceSaving && !voicePreparing
        voiceArchiveButton.visibility = if (foreground && draftUnlocked && unlocked) View.VISIBLE else View.GONE
        voiceArchiveButton.isEnabled = !busy && voiceRecorder == null && !voiceSaving && !voicePreparing
        voicePlaybackStop.visibility = if (foreground && showingVoice && voicePlayer != null) View.VISIBLE else View.GONE
        val eligibleVoice = voiceEligible()
        voiceDisclosure.visibility = if (foreground && (eligibleVoice || voiceRecorder != null)) View.VISIBLE else View.GONE
        voiceStatus.visibility = if (foreground && (eligibleVoice || voiceRecorder != null)) View.VISIBLE else View.GONE
        voiceButton.visibility = if (foreground && (eligibleVoice || voiceRecorder != null)) View.VISIBLE else View.GONE
        voiceButton.text = getString(if (voiceRecorder != null) R.string.phone_voice_stop else R.string.phone_voice_start)
        voiceButton.isEnabled = voiceRecorder != null || (eligibleVoice && !busy && !voicePreparing && !voiceSaving &&
            !savingDraft && dirtyDrafts.isEmpty() && draftSaveNotice == null && discardingDraft == null)
        offlineCopiesButton.visibility = if (offlineUnlocked) View.VISIBLE else View.GONE
        offlineCopiesButton.isEnabled = !busy
        offlineKeepButton.visibility = if (unlocked && offlineUnlocked && linkedRunSession == null && target != null && !showingOffline && !showingActionHistory) View.VISIBLE else View.GONE
        offlineKeepButton.isEnabled = !busy
        offlineOlderButton.visibility = if (offlineUnlocked && showingOffline && selectedOffline != null &&
            offlinePageIndex + 1 < (selectedOffline?.pages ?: 0)) View.VISIBLE else View.GONE
        offlineOlderButton.isEnabled = !busy
        offlineNewerButton.visibility = if (offlineUnlocked && showingOffline && selectedOffline != null && offlinePageIndex > 0) View.VISIBLE else View.GONE
        offlineNewerButton.isEnabled = !busy
        offlineUnpinButton.visibility = if (offlineUnlocked && showingOffline && selectedOffline?.pinned == true) View.VISIBLE else View.GONE
        offlineUnpinButton.isEnabled = !busy
        offlineRemoveButton.visibility = if (offlineUnlocked && showingOffline && selectedOffline != null) View.VISIBLE else View.GONE
        offlineRemoveButton.isEnabled = !busy
        offlineBudgetButton.visibility = if (offlineUnlocked && showingOffline) View.VISIBLE else View.GONE
        offlineBudgetButton.isEnabled = !busy
        lockButton.visibility = if (unlocked || offlineUnlocked || draftUnlocked) View.VISIBLE else View.GONE
        sessionsButton.visibility = if (unlocked && (target != null || showingSelection || showingActionHistory || showingOffline || showingDrafts || showingPrepared || showingRuns)) View.VISIBLE else View.GONE
        sessionsButton.isEnabled = !busy
        runsButton.visibility = if (unlocked && !showingOffline) View.VISIBLE else View.GONE
        runsButton.isEnabled = !busy
        preparedButton.visibility = if (unlocked && !showingOffline) View.VISIBLE else View.GONE
        preparedButton.isEnabled = !busy
        actionHistoryButton.visibility = if (unlocked && !showingOffline) View.VISIBLE else View.GONE
        actionHistoryButton.isEnabled = !busy
        refreshButton.visibility = if (unlocked && !showingOffline) View.VISIBLE else View.GONE
        refreshButton.isEnabled = !busy
        moreSessionsButton.visibility = if (unlocked && !showingSelection && !showingOffline && !showingActionHistory && !showingPrepared && !showingRuns && target == null && browsePage?.next != null) View.VISIBLE else View.GONE
        moreSessionsButton.isEnabled = !busy
        moreRunsButton.visibility = if (unlocked && showingRuns && selectedRunId == null && !runPage?.nextAfter.isNullOrEmpty()) View.VISIBLE else View.GONE
        moreRunsButton.isEnabled = !busy
        morePreparedButton.visibility = if (unlocked && showingPrepared && selectedPrepared == null && !preparedPage?.nextAfter.isNullOrEmpty()) View.VISIBLE else View.GONE
        morePreparedButton.isEnabled = !busy
        olderButton.visibility = if (unlocked && !showingOffline && !showingActionHistory && (sessionPage?.nextBefore ?: 0) != 0L) View.VISIBLE else View.GONE
        olderButton.isEnabled = !busy
        moreActionHistoryButton.visibility = if (unlocked && !showingOffline && showingActionHistory && !actionHistoryPage?.nextAfter.isNullOrEmpty()) View.VISIBLE else View.GONE
        moreActionHistoryButton.isEnabled = !busy
        enableButton.isEnabled = !busy
        checkButton.isEnabled = !busy
        unlockButton.isEnabled = !busy
    }

    private fun unlockOffline(forDraft: Boolean = false, after: (Boolean) -> Unit) {
        val store = if (forDraft) draftUnlockStore else offlineUnlockStore
        val token = generation.incrementAndGet()
        busy = true
        render()
        networkExecutor.execute {
            val result = offlineResult { PhoneControlResult.Value(store.prepare()) }
            if (result is PhoneControlResult.Value) {
                val pending = PendingOfflinePreparation(token, result.value)
                if (!active(token) || !pendingOfflinePreparation.compareAndSet(null, pending)) result.value.discard()
                else if (!active(token) && pendingOfflinePreparation.compareAndSet(pending, null)) result.value.discard()
            }
            runOnUiThread {
                val pending = pendingOfflinePreparation.get()
                val prepared = if (pending?.token == token && pendingOfflinePreparation.compareAndSet(pending, null)) pending.value else null
                if (!active(token)) {
                    prepared?.discard()
                    return@runOnUiThread
                }
                if (result is PhoneControlResult.Failure || prepared == null) {
                    busy = false
                    render(R.string.phone_offline_failed)
                    if (foreground && forDraft && store.hasProvenDraftKeyLoss()) confirmLostDraftKey()
                    if (foreground) after(false)
                    return@runOnUiThread
                }
                preparedOfflineUnlock = prepared
                try {
                    cancellation = PhoneOfflineAuthenticator(this).start(prepared.operation, { cipher ->
                        if (!active(token)) return@start
                        cancellation = null
                        if (cipher == null || cipher !== prepared.operation) {
                            prepared.discard()
                            preparedOfflineUnlock = null
                            busy = false
                            render(R.string.phone_offline_failed)
                            if (foreground) after(false)
                        } else finishOfflineUnlock(prepared, cipher, token, after, forDraft)
                    }, {
                        if (!active(token)) return@start
                        cancellation = null
                        prepared.discard()
                        preparedOfflineUnlock = null
                        busy = false
                        render(R.string.phone_offline_not_saved)
                        if (foreground) after(false)
                    })
                } catch (_: IllegalArgumentException) {
                    prepared.discard()
                    preparedOfflineUnlock = null
                    busy = false
                    render(R.string.phone_offline_failed)
                    if (foreground) after(false)
                } catch (_: SecurityException) {
                    prepared.discard()
                    preparedOfflineUnlock = null
                    busy = false
                    render(R.string.phone_offline_failed)
                    if (foreground) after(false)
                }
            }
        }
    }

    private fun finishOfflineUnlock(prepared: PreparedPhoneOfflineUnlock, cipher: javax.crypto.Cipher, token: Long, after: (Boolean) -> Unit, forDraft: Boolean) {
        val store = if (forDraft) draftUnlockStore else offlineUnlockStore
        networkExecutor.execute {
            val result = offlineResult {
                if (!active(token)) PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                else PhoneControlResult.Value(store.finish(prepared, cipher, SystemClock.elapsedRealtime()))
            }
            if (result is PhoneControlResult.Value) {
                val pending = PendingOfflinePeriod(token, result.value)
                if (!active(token) || !pendingOfflinePeriod.compareAndSet(null, pending)) result.value.lock()
                else if (!active(token) && pendingOfflinePeriod.compareAndSet(pending, null)) result.value.lock()
            }
            runOnUiThread {
                val pending = pendingOfflinePeriod.get()
                val unlocked = if (pending?.token == token && pendingOfflinePeriod.compareAndSet(pending, null)) pending.value else null
                if (!active(token)) {
                    unlocked?.lock()
                    return@runOnUiThread
                }
                preparedOfflineUnlock = null
                busy = false
                if (result is PhoneControlResult.Failure || unlocked == null) {
                    render(R.string.phone_offline_failed)
                    if (foreground && forDraft && store.hasProvenDraftKeyLoss()) confirmLostDraftKey()
                    if (foreground) after(false)
                    return@runOnUiThread
                }
                if (forDraft) {
                    draftPeriod?.lock()
                    draftPeriod = unlocked
                    scheduleDraftExpiry()
                } else {
                    offlinePeriod?.lock()
                    offlinePeriod = unlocked
                    scheduleOfflineExpiry()
                    schedulePinRefresh()
                }
                render()
                if (foreground) after(true)
                if (forDraft) resumeVoiceJobs()
            }
        }
    }

    private fun confirmLostDraftKey() {
        AlertDialog.Builder(this).setTitle(R.string.phone_draft_key_lost_title).setMessage(R.string.phone_draft_key_lost_message)
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_draft_key_delete) { _, _ ->
                task({ mayContinue -> offlineResult {
                    if (!mayContinue()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                    draftUnlockStore.resetLostDraftKey()
                    PhoneControlResult.Value(Unit)
                } }, { if (foreground) render(R.string.phone_draft_save_failed) }) { _, _ ->
                    busy = false
                    if (foreground) render(R.string.phone_draft_key_reset)
                }
            }.show()
    }

    private fun showOfflineCopies() {
        clearSelection()
        val current = offlinePeriod ?: return
        stopVoicePlayback()
        showingVoice = false
        clearRunSession()
        attentionRunId = null
        attentionResultId = null
        clearRuns()
        clearPrepared()
        showingOffline = true
        showingDrafts = false
        selectedDraft = null
        selectedOffline = null
        handler.removeCallbacks(refreshPoll)
        task({ mayContinue -> offlineResult {
            val key = current.key(SystemClock.elapsedRealtime()) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            if (!foreground || !mayContinue()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            val maintenance = offlineStore.maintainAll(offlineBudget(), System.currentTimeMillis(), key)
            val listing = offlineStore.listAll(key)
            PhoneControlResult.Value(maintenance to listing)
        } }, { if (foreground) render(R.string.phone_offline_failed) }) { result, _ ->
            busy = false
            if (!foreground || offlinePeriod !== current || !current.isActive(SystemClock.elapsedRealtime())) return@task
            val (maintenance, listing) = result
            render(if (listing.damaged.isNotEmpty()) R.string.phone_offline_failed else offlineSaveMessage(maintenance))
            conversation.removeAllViews()
            conversation.visibility = View.VISIBLE
            if (listing.copies.isEmpty()) conversation.addView(TextView(this).apply { text = getString(R.string.phone_offline_empty) })
            for (copy in listing.copies) {
                conversation.addView(Button(this).apply {
                    text = getString(R.string.phone_offline_row, copy.source.name, copy.source.agent, copy.source.project,
                        DateFormat.getDateTimeInstance().format(Date(copy.refreshedAtMs)),
                        if (copy.pinned) getString(R.string.phone_offline_pinned) else "",
                        if (copy.incomplete || copy.refreshFailed) getString(R.string.phone_offline_incomplete) else "")
                    setOnClickListener {
                        selectedOffline = copy
                        offlinePageIndex = 0
                        openOfflinePage(0, true)
                    }
                })
            }
            for (id in listing.damaged.distinct()) {
                conversation.addView(Button(this).apply {
                    text = getString(R.string.phone_offline_remove_damaged, id.take(12))
                    setOnClickListener { confirmRemoveDamaged(id) }
                })
            }
            conversation.addView(TextView(this).apply { text = getString(R.string.phone_offline_unsupported) })
        }
    }

    private fun confirmRemoveDamaged(id: String) {
        AlertDialog.Builder(this).setTitle(R.string.phone_offline_remove_damaged_title)
            .setMessage(R.string.phone_offline_remove_damaged_warning)
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_offline_remove) { _, _ ->
                val current = offlinePeriod ?: return@setPositiveButton
                task({ mayContinue -> offlineResult {
                    val key = current.key(SystemClock.elapsedRealtime())
                        ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                    if (!foreground || !mayContinue()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                    offlineStore.removeDamaged(id, key)
                    PhoneControlResult.Value(Unit)
                } }, { if (foreground) render(R.string.phone_offline_failed) }) { _, _ ->
                    busy = false
                    if (foreground && offlinePeriod === current) showOfflineCopies()
                }
            }.show()
    }

    private fun openOfflinePage(index: Int, markOpened: Boolean) {
        val current = offlinePeriod ?: return
        val copy = selectedOffline ?: return
        if (index !in 0 until copy.pages) return
        task({ mayContinue -> offlineResult {
            val key = current.key(SystemClock.elapsedRealtime()) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            if (!foreground || !mayContinue()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            val page = offlineStore.readPage(copy.source, index, key)
            if (!foreground || !mayContinue() || !current.isActive(SystemClock.elapsedRealtime())) {
                return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            }
            if (markOpened) offlineStore.markOpened(copy.source, System.currentTimeMillis(), key)
            PhoneControlResult.Value(page)
        } }, { if (foreground) render(R.string.phone_offline_failed) }) { page, _ ->
            busy = false
            if (!foreground || offlinePeriod !== current || !current.isActive(SystemClock.elapsedRealtime())) return@task
            offlinePageIndex = index
            visibleOfflinePage = page
            render()
            displayPage(page)
            conversation.addView(TextView(this).apply { text = getString(R.string.phone_offline_stale) }, 0)
            conversation.addView(TextView(this).apply {
                text = getString(R.string.phone_offline_source, copy.source.name, copy.source.agent, copy.source.project,
                    copy.source.receiver, copy.source.target.controllerId, copy.source.target.subjectId,
                    DateFormat.getDateTimeInstance().format(Date(copy.refreshedAtMs)))
            }, 1)
            if (copy.incomplete || copy.refreshFailed) conversation.addView(TextView(this).apply { text = getString(R.string.phone_offline_incomplete) }, 2)
            conversation.addView(TextView(this).apply { text = getString(R.string.phone_offline_copy_notice) })
            conversation.visibility = View.VISIBLE
        }
    }

    private fun updateOfflineCopy(remove: Boolean) {
        val current = offlinePeriod ?: return
        val copy = selectedOffline ?: return
        task({ mayContinue -> offlineResult {
            val key = current.key(SystemClock.elapsedRealtime()) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            if (!foreground || !mayContinue()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            if (remove) offlineStore.remove(copy.source) else offlineStore.setPinned(copy.source, false, key)
            PhoneControlResult.Value(Unit)
        } }, { if (foreground) render(R.string.phone_offline_failed) }) { _, _ ->
            busy = false
            if (foreground && offlinePeriod === current) showOfflineCopies()
        }
    }

    private fun offlineBudget(): Long {
        val budget = getSharedPreferences("phone-offline-settings-v1", MODE_PRIVATE)
            .getLong("budget", PHONE_OFFLINE_DEFAULT_BUDGET)
        require(budget > 0)
        return budget
    }

    private fun changeOfflineBudget() {
        val input = EditText(this).apply {
            inputType = InputType.TYPE_CLASS_NUMBER
            setText(String.format(Locale.ROOT, "%d", offlineBudget() / MEBIBYTE))
        }
        AlertDialog.Builder(this).setTitle(R.string.phone_offline_budget_title).setView(input)
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_offline_budget_apply) { _, _ ->
                val amount = input.text.toString().toLongOrNull()
                if (amount == null || amount <= 0 || amount > Long.MAX_VALUE / MEBIBYTE) {
                    render(R.string.phone_offline_budget_invalid)
                } else saveOfflineBudget(amount * MEBIBYTE)
            }.show()
    }

    @android.annotation.SuppressLint("UseKtx") // A confirmed limit must be durably stored before it is reported.
    private fun saveOfflineBudget(budget: Long) {
        val current = offlinePeriod ?: return
        task({ mayContinue -> offlineResult {
            val key = current.key(SystemClock.elapsedRealtime()) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            if (!foreground || !mayContinue()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            val result = offlineStore.maintainAll(budget, System.currentTimeMillis(), key)
            if (result == PhoneOfflineSave.SAVED &&
                !getSharedPreferences("phone-offline-settings-v1", MODE_PRIVATE).edit().putLong("budget", budget).commit()) {
                throw IOException("offline limit could not be stored")
            }
            PhoneControlResult.Value(result)
        } }, { if (foreground) render(R.string.phone_offline_failed) }) { result, _ ->
            busy = false
            render(offlineSaveMessage(result))
        }
    }

    private fun offlineSaveMessage(result: PhoneOfflineSave): Int? = when (result) {
        PhoneOfflineSave.SAVED -> null
        PhoneOfflineSave.BYTE_LIMIT -> R.string.phone_offline_full
        PhoneOfflineSave.SESSION_LIMIT -> R.string.phone_offline_count
        PhoneOfflineSave.DAMAGED, PhoneOfflineSave.CANCELLED -> R.string.phone_offline_failed
        PhoneOfflineSave.KEEP_EXISTING -> R.string.phone_offline_incomplete
        PhoneOfflineSave.REVOKED -> R.string.phone_revoked
    }

    private fun keepOffline() {
        if (linkedRunSession != null) return
        val online = period ?: return
        val local = offlinePeriod ?: return
        val requested = target ?: return
        val source = selectedSource?.takeIf { it.target == requested && it.receiver == online.grant.receiverIdentity }
            ?: PhoneOfflineSource(online.grant.receiverIdentity, requested, getString(R.string.phone_open_session), "", "")
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: return
        task({ mayContinue -> offlineResult {
            val key = local.key(SystemClock.elapsedRealtime()) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            downloadPhoneOffline(offlineStore, source, key, offlineBudget(), System.currentTimeMillis(), true,
                { foreground && mayContinue() && pairing.binding() == binding && online.isActive(SystemClock.elapsedRealtime()) &&
                    local.isActive(SystemClock.elapsedRealtime()) },
                { count -> runOnUiThread {
                    if (foreground && mayContinue() && local.isActive(SystemClock.elapsedRealtime())) {
                        statusView.text = resources.getQuantityString(R.plurals.phone_offline_progress, count, count)
                    }
                } },
            ) { cursor, revision, interaction ->
                client.readSession(online, requested, SystemClock.elapsedRealtime(), before = cursor, limit = 50,
                    expectedRevision = revision, interaction = interaction) {
                    foreground && mayContinue() && pairing.binding() == binding && online.isActive(SystemClock.elapsedRealtime()) &&
                        local.isActive(SystemClock.elapsedRealtime())
                }
            }
        } }, { outcome -> if (foreground) showFailure(outcome) }) { result, _ ->
            busy = false
            if (!foreground || offlinePeriod !== local || period !== online) return@task
            val message = when {
                result.save != PhoneOfflineSave.SAVED -> offlineSaveMessage(result.save)
                result.interruption != null -> R.string.phone_offline_partial
                else -> R.string.phone_offline_saved
            }
            render(message)
        }
    }

    private inline fun <T> offlineResult(block: () -> PhoneControlResult<T>): PhoneControlResult<T> = try {
        block()
    } catch (_: GeneralSecurityException) {
        PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
    } catch (_: IOException) {
        PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
    } catch (_: SecurityException) {
        PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
    } catch (_: ProviderException) {
        PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
    } catch (_: IllegalArgumentException) {
        PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED)
    } catch (_: IllegalStateException) {
        PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
    } catch (_: JSONException) {
        PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED)
    }

    private fun beginEnrollment() {
        task({ maySend -> client.enroll(maySend) }, { outcome ->
            task({ client.status() }) { status, _ ->
                currentStatus = status
                busy = false
                showFailure(outcome)
            }
        }) { pending, _ ->
            currentStatus = PhoneControlStatus.Pending(pending)
            busy = false
            render()
        }
    }

    private fun checkEnrollment() {
        task({ maySend -> client.checkEnrollment(maySend) }) { grant, _ ->
            if (grant != null) currentStatus = PhoneControlStatus.Granted(grant)
            busy = false
            render()
        }
    }

    private fun prepareUnlock() {
        task({ maySend -> client.prepareUnlock(maySend) }) { prepared, token ->
            try {
                cancellation = PhoneControlAuthenticator(this).start(prepared.signing, { signature ->
                    if (!active(token)) return@start
                    cancellation = null
                    if (signature == null || signature !== prepared.signing) {
                        preparedUnlock?.discard()
                        preparedUnlock = null
                        busy = false
                        render(R.string.phone_auth_denied)
                    } else finishUnlock(prepared, signature, token)
                }, { cancelled ->
                    if (!active(token)) return@start
                    cancellation = null
                    preparedUnlock?.discard()
                    preparedUnlock = null
                    busy = false
                    render(if (cancelled) R.string.phone_auth_cancelled else R.string.phone_auth_denied)
                })
            } catch (_: IllegalArgumentException) {
                preparedUnlock?.discard()
                preparedUnlock = null
                busy = false
                render(R.string.phone_auth_denied)
            } catch (_: SecurityException) {
                preparedUnlock?.discard()
                preparedUnlock = null
                busy = false
                render(R.string.phone_auth_denied)
            }
        }
    }

    private fun finishUnlock(prepared: PreparedPhoneControlUnlock, signature: java.security.Signature, token: Long) {
        networkExecutor.execute {
            val startedAt = SystemClock.elapsedRealtime()
            val result = try {
                if (!active(token)) PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                else {
                    signature.update(prepared.proof.transcript())
                    client.finishUnlock(prepared, signature.sign(), startedAt) { active(token) }
                }
            } catch (_: GeneralSecurityException) {
                PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            }
            if (result is PhoneControlResult.Value) {
                val pending = PendingPeriod(token, result.value)
                if (!active(token) || !pendingPeriod.compareAndSet(null, pending)) result.value.lock()
                else if (!active(token) && pendingPeriod.compareAndSet(pending, null)) result.value.lock()
            } else prepared.discard()
            runOnUiThread {
                if (!active(token)) {
                    takePeriod(token)?.lock()
                    return@runOnUiThread
                }
                preparedUnlock = null
                busy = false
                when (result) {
                    is PhoneControlResult.Value -> {
                        period = takePeriod(token) ?: return@runOnUiThread
                        resetReconciliation()
                        scheduleExpiry()
                        schedulePinRefresh()
                        render()
                        val recordedGeneration = attentionRecordedGeneration
                        val dismissal = attentionDismiss
                        if (recordedGeneration != null) withNetwork { readRecordedAttention(recordedGeneration) }
                        else if (dismissal != null) withNetwork { dismissAttention(dismissal) }
                        else {
                            scheduleReconciliation(0)
                            resumeVoiceJobs()
                            if (showingRuns && selectedRunId != null) withNetwork { readSelectedRun() }
                            else if (target != null) withNetwork { readTarget() }
                            else if (!attentionNavigation) withNetwork { readSessions() }
                        }
                    }
                    is PhoneControlResult.Failure -> showFailure(result.outcome)
                }
            }
        }
    }

    private fun dismissAttention(dismissal: AttentionDismiss) {
        val current = period ?: return
        if (!foreground || attentionDismiss != dismissal || !current.isActive(SystemClock.elapsedRealtime())) return
        task({ maySend ->
            client.dismissStoppedAttention(current, dismissal.generation, dismissal.operationId,
                SystemClock.elapsedRealtime()) { maySend() && foreground && period === current && attentionDismiss == dismissal }
        }, failure = { outcome ->
            busy = false
            attentionDismiss = null
            showFailure(outcome)
        }) { _, _ ->
            if (!foreground || period !== current || attentionDismiss != dismissal) return@task
            attentionDismiss = null
            busy = false
            setResult(Activity.RESULT_OK)
            finish()
        }
    }

    private fun readRecordedAttention(expectedGeneration: Long) {
        val current = period ?: return
        if (!foreground || attentionRecordedGeneration != expectedGeneration || !current.isActive(SystemClock.elapsedRealtime())) return
        task({ maySend -> client.readRecordedAttention(current, expectedGeneration, SystemClock.elapsedRealtime()) {
            maySend() && foreground && period === current && attentionRecordedGeneration == expectedGeneration
        } }) { page, _ ->
            if (!foreground || period !== current || attentionRecordedGeneration != expectedGeneration) return@task
            busy = false
            attentionRecordedPage = page
            attentionRecordedAttempted = false
            attentionRecordedSeen = false
            showRecordedAttention(page, current)
        }
    }

    private fun showRecordedAttention(page: PhoneControlReply.AttentionRecorded, current: PhoneControlPeriod) {
        removeAttentionDrawListener()
        conversation.removeAllViews()
        val anchor = TextView(this).apply { setText(R.string.attention_recorded_title); textSize = 18f; isAccessibilityHeading = true }
        attentionRecordedAnchor = anchor
        conversation.addView(anchor)
        for (item in page.items) {
            conversation.addView(TextView(this).apply {
                text = getString(R.string.attention_recorded_heading, item.agent, item.subjectId)
                isAccessibilityHeading = true
            })
            conversation.addView(TextView(this).apply { text = item.text; setTextIsSelectable(true) })
        }
        val notice = TextView(this).apply {
            setText(when {
                page.items.isEmpty() -> R.string.attention_recorded_empty
                attentionRecordedSeen -> R.string.attention_recorded_seen
                attentionRecordedAttempted -> R.string.attention_recorded_changed
                else -> R.string.attention_recorded_wait
            })
        }
        attentionRecordedStatus = notice
        conversation.addView(notice)
        conversation.visibility = View.VISIBLE
        render()
        if (page.items.isEmpty() || attentionRecordedAttempted || attentionRecordedSeen) return
        val observer = conversation.viewTreeObserver
        if (!observer.isAlive) return
        var posted = false
        val listener = object : ViewTreeObserver.OnDrawListener {
            override fun onDraw() {
                if (posted || !foreground || period !== current || attentionRecordedPage !== page ||
                    anchor.parent !== conversation || !anchor.isShown) return
                posted = true
                conversation.post {
                    removeAttentionDrawListener()
                    if (foreground && period === current && attentionRecordedPage === page && anchor.parent === conversation && anchor.isShown) {
                        markRecordedAttentionSeen(page, current)
                    }
                }
            }
        }
        attentionDrawObserver = observer
        attentionDrawListener = listener
        observer.addOnDrawListener(listener)
        conversation.invalidate()
    }

    private fun removeAttentionDrawListener() {
        val observer = attentionDrawObserver
        val listener = attentionDrawListener
        attentionDrawObserver = null
        attentionDrawListener = null
        if (observer != null && observer.isAlive && listener != null) observer.removeOnDrawListener(listener)
    }

    private fun markRecordedAttentionSeen(page: PhoneControlReply.AttentionRecorded, current: PhoneControlPeriod) {
        if (attentionRecordedAttempted || attentionRecordedSeen || page.items.isEmpty()) return
        attentionRecordedAttempted = true
        task({ maySend -> client.markRecordedAttentionSeen(current, page.generation, page.items, SystemClock.elapsedRealtime()) {
            maySend() && foreground && period === current && attentionRecordedPage === page && attentionRecordedAnchor?.parent === conversation
        } }, failure = {
            if (attentionRecordedPage === page) attentionRecordedStatus?.setText(R.string.attention_recorded_changed)
        }, showBusy = false) { _, _ ->
            if (period === current && attentionRecordedPage === page) {
                attentionRecordedSeen = true
                attentionRecordedStatus?.setText(R.string.attention_recorded_seen)
            }
        }
    }

    private fun <T> task(
        operation: (() -> Boolean) -> PhoneControlResult<T>,
        failure: ((PhoneControlOutcome) -> Unit)? = null,
        stale: ((PhoneControlResult<T>) -> Unit)? = null,
        showBusy: Boolean = true,
        complete: (T, Long) -> Unit,
    ) {
        val token = generation.incrementAndGet()
        if (showBusy) {
            busy = true
            render()
        }
        networkExecutor.execute {
            val result = operation { active(token) }
            val preparation = (result as? PhoneControlResult.Value)?.value as? PreparedPhoneControlUnlock
            if (preparation != null) {
                val pending = PendingPreparation(token, preparation)
                if (!active(token) || !pendingPreparation.compareAndSet(null, pending)) preparation.discard()
                else if (!active(token) && pendingPreparation.compareAndSet(pending, null)) preparation.discard()
            }
            runOnUiThread {
                if (!active(token)) {
                    takePreparation(token)?.discard()
                    stale?.invoke(result)
                    return@runOnUiThread
                }
                if (preparation != null) {
                    preparedUnlock = takePreparation(token) ?: return@runOnUiThread
                }
                when (result) {
                    is PhoneControlResult.Value -> complete(result.value, token)
                    is PhoneControlResult.Failure -> {
                        busy = false
                        if (failure == null) showFailure(result.outcome) else failure(result.outcome)
                    }
                }
            }
        }
    }

    private fun active(token: Long): Boolean = generation.get() == token && !isDestroyed && !isFinishing && deviceUsable()

    private fun sendDigest(): String? {
        val source = draftSource ?: return null
        return draftDigest(PhoneDraft(source, sendInput.text.toString(), draftContexts[source.receiver to source.target].orEmpty()))
    }

    private fun draftDigest(draft: PhoneDraft): String? = try {
        if (draft.text.isEmpty()) null else phoneControlHex(
            MessageDigest.getInstance("SHA-256").digest(phoneControlSendPayload(draftSendText(draft))),
        )
    } catch (_: IllegalArgumentException) {
        null
    }

    private fun relatedPendingActions(): List<PendingPhoneAction> {
        val selected = target
        val receiver = period?.grant?.receiverIdentity
        val source = draftSource
        val draftId = source?.let { draftStore.id(it) }
        val digest = sendDigest()
        return pendingActions.filter {
            it.action in setOf(3, 10) && ((draftId != null && it.draft?.id == draftId) ||
                (source != null && it.receiverIdentity == source.receiver && it.controllerId == source.target.controllerId &&
                    it.subjectId == source.target.subjectId) ||
                (selected != null && it.receiverIdentity == receiver && it.controllerId == selected.controllerId && it.subjectId == selected.subjectId) ||
                (digest != null && it.payloadHash == digest))
        }
    }

    private fun relatedAnswers(): List<PendingPhoneAction> {
        val selected = target ?: return emptyList()
        val receiver = period?.grant?.receiverIdentity ?: return emptyList()
        return pendingActions.filter { it.action == 4 && it.receiverIdentity == receiver &&
            it.controllerId == selected.controllerId && it.subjectId == selected.subjectId }
    }

    private fun relatedStops(): List<PendingPhoneAction> {
        val selected = target ?: return emptyList()
        val receiver = period?.grant?.receiverIdentity ?: return emptyList()
        return pendingActions.filter { it.action == 9 && it.receiverIdentity == receiver &&
            it.controllerId == selected.controllerId && it.subjectId == selected.subjectId }
    }

    private fun relatedSettings(): List<PendingPhoneAction> {
        val selected = target ?: return emptyList()
        val receiver = period?.grant?.receiverIdentity ?: return emptyList()
        return pendingActions.filter { it.action == 13 && it.receiverIdentity == receiver &&
            it.controllerId == selected.controllerId && it.subjectId == selected.subjectId }
    }

    private fun settingBlocked(): Boolean = relatedSettings().any { action ->
        when (actionEvidence[action.operationId]?.state) {
            PhoneActionState.COMPLETED -> false
            PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reviewedFences
            else -> true
        }
    }

    private fun settingAvailable(card: PhoneSettingCard): Boolean = foreground && !busy && !showingOffline &&
        !showingDrafts && !showingSelection && !showingActionHistory && !showingPrepared && !showingRuns && !showingVoice &&
        linkedRunSession == null && target == card.target && sessionPage?.revision == card.revision &&
        sessionPage?.status == "ready" && period?.isActive(SystemClock.elapsedRealtime()) == true &&
        period?.sendSupported == true && reconciliationLoaded && answerStorageAvailable && !settingBlocked()

    private fun updateSettingControl() {
        val settings = sessionPage?.settings
        if (settings != null && settingValues.size == 3) {
            val hidden = !reconciliationLoaded || !answerStorageAvailable || settingBlocked()
            fun value(text: String) = if (hidden || text.isEmpty()) getString(R.string.phone_setting_unavailable) else text
            settingValues[0].text = getString(R.string.phone_setting_model, value(settings.model))
            settingValues[1].text = getString(R.string.phone_setting_effort, value(settings.effort))
            settingValues[2].text = getString(R.string.phone_setting_access, value(settings.mode))
        }
        val card = settingCard ?: return
        card.button.isEnabled = settingAvailable(card)
        card.status.setText(settingStatus())
    }

    private fun viewingSetting(selected: PhoneControlTarget): Boolean = foreground && target == selected &&
        sessionPage != null && !showingOffline && !showingDrafts &&
        !showingSelection && !showingActionHistory && !showingPrepared && !showingRuns && !showingVoice

    private fun refreshConfirmedSetting(selected: PhoneControlTarget) {
        if (!busy && viewingSetting(selected) && hasReceiverNetworkAccess(this)) readTarget(interaction = false)
    }

    private fun settingStatus(): Int {
        val related = relatedSettings()
        return when {
            period?.sendSupported != true -> R.string.phone_setting_read_only
            related.any { actionEvidence[it.operationId]?.state == PhoneActionState.FENCED_NO_EFFECT && it.operationId !in reviewedFences } -> R.string.phone_setting_review
            related.any { actionEvidence[it.operationId]?.state == PhoneActionState.REJECTED } -> R.string.phone_setting_rejected
            related.any { actionEvidence[it.operationId]?.state !in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED, PhoneActionState.FENCED_NO_EFFECT) } -> R.string.phone_setting_unknown
            related.any { actionEvidence[it.operationId]?.state == PhoneActionState.ACCEPTED } -> R.string.phone_setting_pending
            settingBlocked() -> R.string.phone_setting_unknown
            related.any { actionEvidence[it.operationId]?.state == PhoneActionState.COMPLETED } -> R.string.phone_setting_confirmed
            else -> R.string.phone_setting_change
        }
    }

    private fun readSettingChoices(card: PhoneSettingCard) {
        if (!settingAvailable(card)) return
        val current = period ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: run { lockWorkspace(); return }
        task({ maySend ->
            client.readSettings(current, card.target, card.revision, SystemClock.elapsedRealtime()) {
                foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (foreground) showFailure(outcome) }) { settings, _ ->
            busy = false
            if (!foreground || period !== current || pairing.binding() != binding) return@task
            if (!current.confirmInteraction(SystemClock.elapsedRealtime())) { lockWorkspace(); return@task }
            if (!settingAvailable(card)) return@task
            if (settings.options.isEmpty()) { render(R.string.phone_setting_unavailable); return@task }
            val dialog = AlertDialog.Builder(this).setTitle(R.string.phone_setting_change)
                .setItems(settings.options.map { it.name }.toTypedArray()) { _, option ->
                    showSettingChoices(card, settings, option)
                }.setNegativeButton(android.R.string.cancel, null).create()
            sendReview?.dismiss()
            sendReview = dialog
            dialog.setOnDismissListener { if (sendReview === dialog) sendReview = null }
            dialog.show()
        }
    }

    private fun readTurnSettings(selected: PhoneControlTarget, revision: Long, activeTurn: String?) {
        val current = period ?: return
        if (!foreground || busy || showingOffline || linkedRunSession != null || target != selected ||
            sessionPage?.revision != revision || sessionPage?.stopTurnId != activeTurn ||
            !current.isActive(SystemClock.elapsedRealtime())) return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: run { lockWorkspace(); return }
        task({ maySend ->
            client.readSettings(current, selected, revision, SystemClock.elapsedRealtime()) {
                foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (foreground) showFailure(outcome) }) { reply, _ ->
            busy = false
            if (!foreground || period !== current || pairing.binding() != binding || target != selected ||
                sessionPage?.revision != revision || sessionPage?.stopTurnId != activeTurn || linkedRunSession != null) return@task
            if (!current.confirmInteraction(SystemClock.elapsedRealtime())) { lockWorkspace(); return@task }
            val turn = reply.turn
            if (turn == null || (activeTurn != null && turn.id != activeTurn)) {
                render(R.string.phone_setting_unavailable)
                return@task
            }
            fun value(text: String) = text.ifEmpty { getString(R.string.phone_setting_unavailable) }
            val labels = listOf(
                getString(R.string.phone_setting_model, value(turn.settings.model)),
                getString(R.string.phone_setting_effort, value(turn.settings.effort)),
                getString(R.string.phone_setting_access, value(turn.settings.mode)),
            )
            sendReview = AlertDialog.Builder(this).setTitle(R.string.phone_setting_turn)
                .setMessage(labels.joinToString("\n"))
                .setPositiveButton(android.R.string.ok, null).show()
        }
    }

    private fun showSettingChoices(card: PhoneSettingCard, settings: PhoneControlReply.SessionSettings, index: Int) {
        if (!settingAvailable(card) || settings.revision != card.revision) return
        val option = settings.options.getOrNull(index) ?: return
        var choice = option.selected - 1
        val dialog = AlertDialog.Builder(this).setTitle(option.name)
            .setSingleChoiceItems(option.choices.toTypedArray(), choice) { _, selected -> choice = selected }
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_setting_apply) { _, _ ->
                if (choice + 1 != option.selected) submitSetting(card, index + 1, choice + 1)
            }.create()
        sendReview?.dismiss()
        sendReview = dialog
        dialog.setOnDismissListener { if (sendReview === dialog) sendReview = null }
        dialog.show()
    }

    private fun submitSetting(card: PhoneSettingCard, option: Int, choice: Int) {
        if (!settingAvailable(card)) return
        val current = period ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: run { lockWorkspace(); return }
        reconciliationLoaded = false
        answerStorageAvailable = false
        task({ maySend ->
            client.changeSetting(current, card.target, card.revision, option, choice, pendingActionsStore,
                SystemClock.elapsedRealtime()) {
                foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome ->
            if (foreground) showFailure(outcome)
            scheduleReconciliation(0)
        }) { attempt, _ ->
            busy = false
            if (!foreground || period !== current || pairing.binding() != binding || !current.isActive(SystemClock.elapsedRealtime())) return@task
            pendingActions = pendingActions.filterNot { it.operationId == attempt.pending.operationId } + attempt.pending
            attempt.record?.let { actionEvidence[it.operationId] = it }
            if (attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                lockWorkspace()
                showFailure(requireNotNull(attempt.outcome))
                return@task
            }
            render()
            scheduleReconciliation(0)
            scheduleRefresh()
            if (attempt.record?.state == PhoneActionState.COMPLETED) refreshConfirmedSetting(card.target)
        }
    }

    private fun stopDigest(turn: String): String = phoneControlHex(
        MessageDigest.getInstance("SHA-256").digest(byteArrayOf(1) + phoneControlHex(turn, 16)),
    )

    private fun stopAvailable(card: PhoneStopCard): Boolean {
        val page = sessionPage ?: return false
        val pending = page.queue?.replacement?.takeIf { it.status == "acknowledged" && it.cancellation == "acknowledged" }
        if (!foreground || busy || showingOffline || showingDrafts || showingSelection || showingActionHistory ||
            showingPrepared || showingRuns || showingVoice || linkedRunSession != null || target != card.target ||
            page.revision != card.revision || (page.stopTurnId != card.turnId && pending?.targetTurnId != card.turnId) ||
            period?.isActive(SystemClock.elapsedRealtime()) != true || period?.sendSupported != true ||
            !reconciliationLoaded || !answerStorageAvailable) return false
        val digest = stopDigest(card.turnId)
        return relatedStops().none { action ->
            when (actionEvidence[action.operationId]?.state) {
                PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reviewedFences
                PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED -> action.payloadHash == digest
                else -> true
            }
        }
    }

    private fun updateStopControl() {
        val card = stopCard ?: return
        card.button.isEnabled = stopAvailable(card)
        val related = relatedStops()
        card.status.setText(when {
            related.any { actionEvidence[it.operationId]?.state !in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED, PhoneActionState.FENCED_NO_EFFECT) } -> R.string.phone_stop_unknown
            related.any { it.payloadHash == stopDigest(card.turnId) &&
                actionEvidence[it.operationId]?.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED) } -> R.string.phone_stop_requested
            else -> R.string.phone_stop_ready
        })
    }

    private fun updateStopAndSendControl() {
        val card = stopCard
        stopAndSendButton.visibility = if (sendButton.isVisible && card != null) View.VISIBLE else View.GONE
        stopAndSendButton.isEnabled = card != null && stopAvailable(card) && sendButton.isEnabled &&
            replacementFlight == null && sessionPage?.queue?.replacement == null && sessionPage?.queue?.uncertain != true
    }

    private fun reviewStopAndSend() {
        val card = stopCard ?: return
        if (!stopAndSendButton.isEnabled || !stopAvailable(card)) return
        val current = period ?: return
        val source = draftSource ?: return
        val snapshot = PhoneDraft(source, sendInput.text.toString(), draftContexts[source.receiver to source.target].orEmpty().toList())
        val text = draftSendText(snapshot)
        try {
            phoneControlReplacementPayload(card.turnId, text)
        } catch (_: IllegalArgumentException) {
            sendNotice = R.string.phone_send_invalid
            render()
            return
        }
        val dialog = AlertDialog.Builder(this).setTitle(R.string.phone_stop_and_send)
            .setMessage(getString(R.string.phone_stop_and_send_review, text))
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_stop_and_send) { _, _ ->
                val key = source.receiver to source.target
                if (period === current && stopAndSendButton.isEnabled && stopAvailable(card) && draftSource == source &&
                    drafts[key] == snapshot.text && draftContexts[key].orEmpty() == snapshot.context) {
                    withNetwork { submitStopAndSend(current, card, text) }
                } else render(R.string.phone_send_review_changed)
            }.create()
        sendReview?.dismiss()
        sendReview = dialog
        dialog.setOnDismissListener { if (sendReview === dialog) sendReview = null }
        dialog.show()
    }

    private fun submitStopAndSend(current: PhoneControlPeriod, card: PhoneStopCard, text: String) {
        if (period !== current || !stopAvailable(card) || !stopAndSendButton.isEnabled) return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: return
        reconciliationLoaded = false
        // A transient pause may delay the reply; retaining its identity is not dispatch authority.
        fun remember(attempt: PhoneActionAttempt): Boolean {
            if (isDestroyed || isFinishing || !deviceUsable() || period !== current || target != card.target ||
                pairing.binding() != binding || !current.isActive(SystemClock.elapsedRealtime()) ||
                attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) return false
            val known = actionEvidence[attempt.pending.operationId]
            if (replacementFlight?.let { it.operationId != attempt.pending.operationId } == true ||
                known?.state in setOf(PhoneActionState.FENCED_NO_EFFECT, PhoneActionState.REJECTED, PhoneActionState.DETAILS_REMOVED)) return false
            pendingActions = pendingActions.filterNot { it.operationId == attempt.pending.operationId } + attempt.pending
            if (known == null) attempt.record?.let { actionEvidence[it.operationId] = it }
            if (attempt.record?.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED) ||
                attempt.record == null && attempt.outcome == PhoneControlOutcome.UNAVAILABLE) {
                replacementFlight = PhoneReplacementFlight(card.target, card.turnId, attempt.pending.operationId, current)
            }
            if (attempt.record?.state !in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED)) {
                sendNotice = R.string.phone_send_unknown
            }
            return true
        }
        task({ maySend ->
            client.stopAndSend(current, card.target, card.revision, card.turnId, text, pendingActionsStore,
                SystemClock.elapsedRealtime()) {
                foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome ->
            if (!foreground) return@task
            if (outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                lockWorkspace()
                showFailure(outcome)
            } else {
                render(R.string.phone_send_unknown)
                scheduleReconciliation(0)
            }
        }, stale = { result ->
            if (result is PhoneControlResult.Value && remember(result.value) && foreground) {
                scheduleReconciliation(0)
                scheduleRefresh()
            }
        }) { attempt, _ ->
            busy = false
            if (attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                if (foreground && period === current && pairing.binding() == binding) {
                    lockWorkspace()
                    showFailure(requireNotNull(attempt.outcome))
                }
                return@task
            }
            if (!remember(attempt) || !foreground) return@task
            render()
            scheduleReconciliation(0)
            scheduleRefresh()
        }
    }

    private fun maybeDispatchReplacement(page: PhoneControlReply.SessionPage) {
        val flight = replacementFlight ?: return
        val current = period
        if (!foreground || current !== flight.period || target != flight.target || !flight.period.isActive(SystemClock.elapsedRealtime())) {
            replacementFlight = null
            return
        }
        val evidence = actionEvidence[flight.operationId]?.state
        if (evidence in setOf(PhoneActionState.FENCED_NO_EFFECT, PhoneActionState.REJECTED, PhoneActionState.DETAILS_REMOVED)) {
            replacementFlight = null
            return
        }
        if (evidence !in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED)) return
        val queue = page.queue ?: return
        val replacement = queue.replacement ?: return
        if (replacement.phoneOperationId != flight.operationId || replacement.targetTurnId != flight.turnId ||
            replacement.status in setOf("unsent", "uncertain")) {
            replacementFlight = null
            return
        }
        if (busy || !reconciliationLoaded || !answerStorageAvailable || queue.uncertain || page.status != "ready" ||
            replacement.status != "acknowledged" || replacement.cancellation != "acknowledged") return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: return
        replacementFlight = null
        task({ maySend ->
            client.dispatchReplacement(flight.period, flight.target, page.revision, flight.turnId, replacement.entry.id,
                flight.operationId, pendingActionsStore, SystemClock.elapsedRealtime()) {
                foreground && maySend() && pairing.binding() == binding && flight.period.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome ->
            if (!foreground) return@task
            if (outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                lockWorkspace()
                showFailure(outcome)
            } else render(R.string.phone_send_unknown)
            scheduleReconciliation(0)
        }) { attempt, _ ->
            busy = false
            if (!foreground || period !== flight.period || pairing.binding() != binding || !flight.period.isActive(SystemClock.elapsedRealtime())) return@task
            pendingActions = pendingActions.filterNot { it.operationId == attempt.pending.operationId } + attempt.pending
            attempt.record?.let { actionEvidence[it.operationId] = it }
            if (attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                lockWorkspace()
                showFailure(requireNotNull(attempt.outcome))
                return@task
            }
            if (attempt.record?.state != PhoneActionState.DISPATCHED) sendNotice = R.string.phone_send_unknown
            render()
            scheduleReconciliation(0)
            scheduleRefresh()
        }
    }

    private fun reviewStop(card: PhoneStopCard) {
        if (!stopAvailable(card)) return
        val dialog = AlertDialog.Builder(this).setTitle(R.string.phone_stop)
            .setMessage(if (sessionPage?.stopTurnId == card.turnId) R.string.phone_stop_review else R.string.phone_stop_replacement_review)
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_stop) { _, _ ->
                if (stopAvailable(card)) withNetwork { submitStop(card) } else render(R.string.phone_send_review_changed)
            }.create()
        sendReview?.dismiss()
        sendReview = dialog
        dialog.setOnDismissListener { if (sendReview === dialog) sendReview = null }
        dialog.show()
    }

    private fun submitStop(card: PhoneStopCard) {
        if (!stopAvailable(card)) return
        val current = period ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: return
        reconciliationLoaded = false
        task({ maySend ->
            client.stopTurn(current, card.target, card.revision, card.turnId, pendingActionsStore,
                SystemClock.elapsedRealtime()) {
                foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome ->
            if (!foreground) return@task
            if (outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                lockWorkspace()
                showFailure(outcome)
            } else {
                render()
                scheduleReconciliation(0)
            }
        }) { attempt, _ ->
            busy = false
            if (!foreground || period !== current || pairing.binding() != binding || !current.isActive(SystemClock.elapsedRealtime())) return@task
            pendingActions = pendingActions.filterNot { it.operationId == attempt.pending.operationId } + attempt.pending
            attempt.record?.let { actionEvidence[it.operationId] = it }
            if (attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                lockWorkspace()
                showFailure(requireNotNull(attempt.outcome))
            } else {
                render()
                scheduleReconciliation(0)
                scheduleRefresh()
            }
        }
    }

    private fun questionAvailable(card: PhoneQuestionCard): Boolean {
        val page = sessionPage ?: return false
        if (!foreground || busy || showingOffline || showingDrafts || showingSelection || showingActionHistory ||
            showingPrepared || showingRuns || showingVoice || linkedRunSession != null || target != card.target ||
            page.revision != card.revision || page.currentInteractions?.let { current ->
                val questions = card.inputs.map { it.question }
                current.entries.filterIsInstance<PhoneControlEntry.Question>().filter { it.requestId == questions.first().requestId } == questions &&
                    answerableQuestions(questions, current)
            } != true ||
            period?.isActive(SystemClock.elapsedRealtime()) != true || !reconciliationLoaded || !answerStorageAvailable) return false
        return relatedAnswers().none { action ->
            when (actionEvidence[action.operationId]?.state) {
                PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reviewedFences
                PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED -> action.expectedRevision == card.revision
                else -> true
            }
        }
    }

    private fun updateAnswerControls() {
        for (card in questionCards) {
            val available = questionAvailable(card)
            val answered = card.inputs.any { input -> input.notes.text.isNotEmpty() || input.choices.any { it.isChecked } }
            val fits = try {
                phoneControlInteractionPayload(card.inputs.first().question.seq, questionResponse(card, "accepted"))
                true
            } catch (_: IllegalArgumentException) { false }
            for (input in card.inputs) {
                input.notes.isEnabled = available
                input.choices.forEach { it.isEnabled = available }
                input.clear?.isEnabled = available && input.choices.any { it.isChecked }
            }
            card.warning.visibility = if (available && !fits) View.VISIBLE else View.GONE
            card.answer.isEnabled = available && answered && fits
            card.unanswered.isEnabled = available && !answered
            card.cancel.isEnabled = available
            card.partial.forEach { it.isEnabled = available && fits }
        }
        for (card in permissionCards) {
            val available = permissionAvailable(card)
            for (index in 0 until card.choices.childCount) card.choices.getChildAt(index).isEnabled = available
            card.button.isEnabled = available && card.choices.checkedRadioButtonId != View.NO_ID
        }
        for (card in planCards) {
            val available = planAvailable(card)
            for (index in 0 until card.choices.childCount) card.choices.getChildAt(index).isEnabled = available
            card.feedback.isEnabled = available && card.choices.checkedRadioButtonId == card.choices.getChildAt(1).id
            card.button.isEnabled = available && card.choices.checkedRadioButtonId != View.NO_ID
        }
    }

    private fun planAvailable(card: PhonePlanCard): Boolean {
        val page = sessionPage ?: return false
        if (!foreground || busy || showingOffline || showingDrafts || showingSelection || showingActionHistory ||
            showingPrepared || showingRuns || showingVoice || linkedRunSession != null || target != card.target ||
            page.revision != card.revision || page.currentInteractions?.let {
                !it.incomplete && !card.plan.truncated && card.plan in it.entries
            } != true || period?.isActive(SystemClock.elapsedRealtime()) != true ||
            !reconciliationLoaded || !answerStorageAvailable) return false
        return relatedAnswers().none { action ->
            when (actionEvidence[action.operationId]?.state) {
                PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reviewedFences
                PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED -> action.expectedRevision == card.revision
                else -> true
            }
        }
    }

    private fun answerPlan(card: PhonePlanCard) {
        if (!card.button.isEnabled || !planAvailable(card)) return
        val selected = (0 until card.choices.childCount).firstOrNull {
            card.choices.getChildAt(it).id == card.choices.checkedRadioButtonId
        } ?: return
        val response = JSONObject().put("outcome", listOf("approved", "cancelled", "abandoned")[selected])
        if (selected == 1 && card.feedback.text.isNotEmpty()) response.put("feedback", card.feedback.text.toString())
        submitInteraction(card.target, card.revision, card.plan.seq, response)
    }

    private fun submitInteraction(requested: PhoneControlTarget, revision: Long, sequence: Long, response: JSONObject) {
        val current = period ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: run {
            lockWorkspace()
            render(R.string.phone_unavailable)
            return
        }
        answerNoticeTarget = requested
        answerNotice = R.string.phone_answer_checking
        reconciliationLoaded = false
        answerStorageAvailable = false
        task({ maySend ->
            client.answerInteraction(current, requested, revision, sequence, response, pendingActionsStore,
                SystemClock.elapsedRealtime()) {
                foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome ->
            if (!foreground) return@task
            if (outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                lockWorkspace()
                showFailure(outcome)
                return@task
            }
            answerNotice = when (outcome) {
                PhoneControlOutcome.STALE_SUBJECT -> R.string.phone_answer_retired
                PhoneControlOutcome.OUT_OF_SCOPE -> R.string.phone_answer_out_of_scope
                else -> R.string.phone_answer_unknown
            }
            render()
            scheduleReconciliation(0)
        }) { attempt, _ ->
            busy = false
            if (!foreground || period !== current || pairing.binding() != binding || !current.isActive(SystemClock.elapsedRealtime())) return@task
            pendingActions = pendingActions.filterNot { it.operationId == attempt.pending.operationId } + attempt.pending
            answerNotice = when (attempt.outcome) {
                null -> R.string.phone_answer_checking
                PhoneControlOutcome.STALE_SUBJECT -> R.string.phone_answer_retired
                PhoneControlOutcome.OUT_OF_SCOPE -> R.string.phone_answer_out_of_scope
                else -> R.string.phone_answer_unknown
            }
            if (attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                lockWorkspace()
                showFailure(requireNotNull(attempt.outcome))
                return@task
            }
            render()
            scheduleReconciliation(0)
        }
    }

    private fun permissionAvailable(card: PhonePermissionCard): Boolean {
        val page = sessionPage ?: return false
        if (!foreground || busy || showingOffline || showingDrafts || showingSelection || showingActionHistory ||
            showingPrepared || showingRuns || showingVoice || linkedRunSession != null || target != card.target ||
            page.revision != card.revision || page.currentPermission != card.permission ||
            card.permission.incomplete || card.permission.options.size !in 1..50 ||
            period?.isActive(SystemClock.elapsedRealtime()) != true || !reconciliationLoaded || !answerStorageAvailable) return false
        return relatedAnswers().none { action ->
            when (actionEvidence[action.operationId]?.state) {
                PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reviewedFences
                PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED -> action.expectedRevision == card.revision
                else -> true
            }
        }
    }

    private fun answerPermission(card: PhonePermissionCard) {
        if (!card.button.isEnabled || !permissionAvailable(card)) return
        val current = period ?: return
        val requested = card.target
        val revision = card.revision
        val option = (0 until card.choices.childCount).firstOrNull {
            card.choices.getChildAt(it).id == card.choices.checkedRadioButtonId
        }?.plus(1) ?: return
        val pairing = PairingStore(applicationContext)
        answerNoticeTarget = requested
        answerNotice = R.string.phone_answer_checking
        reconciliationLoaded = false
        answerStorageAvailable = false
        task({ maySend ->
            client.answerQuestion(current, requested, revision, revision, option, pendingActionsStore,
                SystemClock.elapsedRealtime()) {
                foreground && maySend() && pairing.binding() != null && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome ->
            if (!foreground) return@task
            if (outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                lockWorkspace()
                showFailure(outcome)
                return@task
            }
            answerNotice = when (outcome) {
                PhoneControlOutcome.STALE_SUBJECT -> R.string.phone_answer_retired
                PhoneControlOutcome.OUT_OF_SCOPE -> R.string.phone_answer_out_of_scope
                else -> R.string.phone_answer_unknown
            }
            render()
            scheduleReconciliation(0)
        }) { attempt, _ ->
            busy = false
            if (!foreground || period !== current || !current.isActive(SystemClock.elapsedRealtime())) return@task
            pendingActions = pendingActions.filterNot { it.operationId == attempt.pending.operationId } + attempt.pending
            answerNotice = when (attempt.outcome) {
                null -> R.string.phone_answer_checking
                PhoneControlOutcome.STALE_SUBJECT -> R.string.phone_answer_retired
                PhoneControlOutcome.OUT_OF_SCOPE -> R.string.phone_answer_out_of_scope
                else -> R.string.phone_answer_unknown
            }
            render()
            scheduleReconciliation(0)
        }
    }

    private fun questionResponse(card: PhoneQuestionCard, outcome: String): JSONObject {
        val result = JSONObject().put("outcome", outcome)
        if (outcome != "cancelled") {
            val selections = JSONArray()
            for (input in card.inputs) {
                val options = JSONArray()
                input.choices.forEachIndexed { index, choice -> if (choice.isChecked) options.put(index + 1) }
                val selection = JSONObject().put("options", options)
                if (input.notes.text.isNotEmpty()) selection.put("notes", input.notes.text.toString())
                selections.put(selection)
            }
            result.put("selections", selections)
        }
        return result
    }

    private fun answerQuestions(card: PhoneQuestionCard, button: Button, outcome: String) {
        if (!button.isEnabled || !questionAvailable(card)) return
        submitInteraction(card.target, card.revision, card.inputs.first().question.seq, questionResponse(card, outcome))
    }

    private fun sendPrompt() {
        if (linkedRunSession != null) return
        if (!sendButton.isEnabled) return
        if (sendDigest() == null) {
            sendNotice = R.string.phone_send_invalid
            render()
            return
        }
        val current = period ?: return
        val requested = target ?: return
        val revision = sessionPage?.revision ?: return
        val source = draftSource ?: return
        val snapshot = PhoneDraft(source, sendInput.text.toString(), draftContexts[source.receiver to source.target].orEmpty().toList())
        val text = draftSendText(snapshot)
        if (snapshot.context.isNotEmpty() || destinationDraft != null) {
            val destination = selectedSource
            val title = getString(R.string.phone_send_review_title, destination?.name.orEmpty(), requested.controllerId, requested.subjectId)
            val dialog = AlertDialog.Builder(this).setTitle(title).setMessage(text)
                .setNegativeButton(android.R.string.cancel, null)
                .setPositiveButton(R.string.phone_send) { _, _ ->
                    val key = source.receiver to source.target
                    if (period === current && target == requested && sessionPage?.revision == revision && sendButton.isEnabled &&
                        draftSource == source && drafts[key] == snapshot.text && draftContexts[key].orEmpty() == snapshot.context) {
                        submitDraft(current, requested, revision, snapshot, text)
                    } else render(R.string.phone_send_review_changed)
                }.create()
            sendReview?.dismiss()
            sendReview = dialog
            dialog.setOnDismissListener { if (sendReview === dialog) sendReview = null }
            dialog.show()
            return
        }
        submitDraft(current, requested, revision, snapshot, text)
    }

    private fun submitDraft(current: PhoneControlPeriod, requested: PhoneControlTarget, revision: Long, snapshot: PhoneDraft, text: String) {
        val local = draftPeriod ?: return
        val source = snapshot.source
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: return
        reconciliationLoaded = false
        task({ maySend ->
            offlineResult {
                val secret = local.key(SystemClock.elapsedRealtime()) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                val draftRevision = draftStore.revision(snapshot, secret) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                val submitted = PhoneSubmittedDraft(draftStore.id(source), draftRevision)
                client.sendPrompt(current, requested, revision, text, pendingActionsStore, SystemClock.elapsedRealtime(), submitted) {
                    foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime()) &&
                        local.isActive(SystemClock.elapsedRealtime())
                }
            }
        }, { outcome ->
            if (!foreground) return@task
            if (outcome == PhoneControlOutcome.REVOKED || outcome == PhoneControlOutcome.UNAUTHENTICATED ||
                outcome == PhoneControlOutcome.EXPIRED) {
                lockWorkspace()
                showFailure(outcome)
                return@task
            }
            sendNotice = if (outcome == PhoneControlOutcome.UNSUPPORTED) R.string.phone_unsupported else R.string.phone_send_unavailable
            if (current.sendSupported != true) {
                reconciliationLoaded = true
                render()
                return@task
            }
            render()
            scheduleReconciliation(0)
        }) { attempt, _ ->
            busy = false
            if (!foreground || period !== current || pairing.binding() != binding || !current.isActive(SystemClock.elapsedRealtime())) return@task
            pendingActions = (pendingActions.filterNot { it.operationId == attempt.pending.operationId } + attempt.pending)
            sendNotice = when (attempt.outcome) {
                PhoneControlOutcome.UNSUPPORTED -> R.string.phone_send_unsupported
                null -> R.string.phone_send_pending
                else -> R.string.phone_send_unknown
            }
            if (attempt.outcome == PhoneControlOutcome.REVOKED || attempt.outcome == PhoneControlOutcome.UNAUTHENTICATED ||
                attempt.outcome == PhoneControlOutcome.EXPIRED) {
                lockWorkspace()
                showFailure(attempt.outcome)
                return@task
            }
            render()
            scheduleReconciliation(0)
        }
    }

    private fun scheduleReconciliation(delay: Long? = null) {
        handler.removeCallbacks(reconcilePoll)
        if (foreground && period?.isActive(SystemClock.elapsedRealtime()) == true) {
            val selected = target
            val waitingForSetting = selected != null && viewingSetting(selected) && relatedSettings().any {
                actionEvidence[it.operationId]?.state == PhoneActionState.ACCEPTED
            }
            handler.postDelayed(reconcilePoll, delay ?: if (waitingForSetting) SETTING_RECONCILE_INTERVAL_MS else RECONCILE_INTERVAL_MS)
        }
    }

    private fun resetReconciliation() {
        pendingActions = emptyList()
        actionEvidence.clear()
        reviewedFences.clear()
        reconciliationLoaded = false
        answerStorageAvailable = false
        reconciliationCursor = null
    }

    /** Check a bounded rotating batch; it observes history and never transmits a Send. */
    private fun reconcilePendingActions() {
        val current = period ?: return
        if (!foreground || !current.isActive(SystemClock.elapsedRealtime())) return
        if (busy || !hasReceiverNetworkAccess(this)) {
            scheduleReconciliation()
            return
        }
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: return
        val token = generation.get()
        val prior = actionEvidence.toMap()
        val reviewed = reviewedFences.toSet()
        val cursor = reconciliationCursor
        val selectedTarget = target
        val viewedPage = sessionPage.takeUnless { showingOffline }
        val activeReplacement = replacementFlight?.operationId
        val waitingSetting = if (selectedTarget != null && viewingSetting(selectedTarget)) {
            relatedSettings().firstOrNull { prior[it.operationId]?.state == PhoneActionState.ACCEPTED }?.operationId
        } else null
        val local = draftPeriod
        val draftToken = draftGeneration.get()
        val mutation = draftMutation.get()
        val inspectDrafts = local != null && draftsReady && !draftsDamaged && !savingDraft && draftSaveNotice == null &&
            dirtyDrafts.isEmpty() && discardingDraft == null
        val eligible = if (inspectDrafts) {
            savedDrafts.filter { (key, value) -> drafts[key] == value.text && draftContexts[key].orEmpty() == value.context }
                .mapKeys { (_, value) -> draftStore.id(value.source) }.mapValues { it.value.source.receiver to it.value.source.target }
        } else emptyMap()
        val presentDraftIds = if (inspectDrafts) {
            (savedDrafts.values.map { it.source } + draftSources.values).map(draftStore::id).toSet()
        } else emptySet()
        val savedWork = if (inspectDrafts) savedDrafts.values.toList() else emptyList()
        networkExecutor.execute {
            val savedDigests = savedWork.mapNotNull(::draftDigest).toSet()
            val mayContinue = {
                foreground && active(token) && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
            val pending = try {
                if (mayContinue()) pendingActionsStore.pendingForAdmission().sortedBy { it.operationId } else null
            } catch (_: PendingPhoneActionStoreException) {
                null
            }
            val candidates = pending.orEmpty().filter {
                it.receiverIdentity == current.grant.receiverIdentity && prior[it.operationId]?.state != PhoneActionState.FENCED_NO_EFFECT
            }
            val rotated = candidates.filter { cursor == null || it.operationId > cursor } +
                candidates.filter { cursor != null && it.operationId <= cursor }
            // Reserve one slot for the displayed pending setting; the rest still rotate fairly.
            val selected = (listOfNotNull(candidates.firstOrNull { it.operationId == waitingSetting }) +
                rotated.filter { it.operationId != waitingSetting }).take(RECONCILE_BATCH)
            val records = mutableListOf<PhoneActionRecord>()
            var failure: PhoneControlOutcome? = null
            for (item in selected) {
                if (!mayContinue()) break
                when (val result = client.readActionHistory(current, item, SystemClock.elapsedRealtime(), mayContinue)) {
                    is PhoneControlResult.Value -> records.add(result.value)
                    is PhoneControlResult.Failure -> if (result.outcome in setOf(
                            PhoneControlOutcome.EXPIRED, PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED,
                        )) {
                        failure = result.outcome
                        break
                    }
                }
            }
            val consumed = mutableListOf<Pair<String, PhoneControlTarget>>()
            val cleanup = mutableMapOf<String, Boolean>()
            val resolved = mutableListOf<Pair<PendingPhoneAction, PhoneActionRecord>>()
            val known = prior.toMutableMap().apply { records.forEach { put(it.operationId, it) } }
            fun newerOutcome(action: PendingPhoneAction, record: PhoneActionRecord, state: PhoneActionState,
                matches: (PendingPhoneAction) -> Boolean): Boolean =
                pending.orEmpty().any { other ->
                    val later = known[other.operationId]
                    other.operationId != action.operationId && matches(other) && later?.state == state &&
                        (later.updatedAtMs > record.updatedAtMs || later.updatedAtMs == record.updatedAtMs && other.operationId > action.operationId)
                }
            if (failure == null && local != null && inspectDrafts) {
                for (record in records) {
                    if (record.state != PhoneActionState.COMPLETED || record.completedEvidence.isEmpty()) continue
                    val action = pending.orEmpty().firstOrNull { it.operationId == record.operationId } ?: continue
                    val submitted = action.draft ?: continue
                    val key = eligible[submitted.id]
                    if (key == null && submitted.id in presentDraftIds) continue
                    val result = offlineResult {
                        val secret = local.key(SystemClock.elapsedRealtime()) ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                        PhoneControlResult.Value(draftStore.settle(submitted, secret) {
                            mayContinue() && local.isActive(SystemClock.elapsedRealtime()) && draftGeneration.get() == draftToken &&
                                draftMutation.get() == mutation
                        })
                    }
                    when (result) {
                        is PhoneControlResult.Value -> {
                            cleanup[submitted.id] = true
                            if (result.value in setOf(PhoneDraftSettlement.CONSUMED, PhoneDraftSettlement.MISSING)) {
                                if (key != null) consumed.add(key)
                            }
                            // Keep the latest confirmation for the Send UI and its matching-text guard.
                            // Older confirmed Sends can be retired once no saved draft matches them.
                            if (result.value in setOf(PhoneDraftSettlement.CONSUMED, PhoneDraftSettlement.MISSING, PhoneDraftSettlement.DIFFERENT) &&
                                action.payloadHash !in savedDigests && newerOutcome(action, record, PhoneActionState.COMPLETED) { other ->
                                    other.action == 3 && other.receiverIdentity == action.receiverIdentity
                                }) {
                                resolved.add(action to record)
                            }
                        }
                        is PhoneControlResult.Failure -> cleanup[submitted.id] = false
                    }
                }
            }
            if (failure == null) {
                for (action in pending.orEmpty()) {
                    val record = prior[action.operationId] ?: continue
                    if (action.operationId in reviewed && record.state == PhoneActionState.FENCED_NO_EFFECT) {
                        resolved.add(action to record)
                    }
                }
                val otherPages = mutableMapOf<PhoneControlTarget, PhoneControlReply.SessionPage?>()
                for (record in records) {
                    if (record.state == PhoneActionState.REMOVED) {
                        val action = pending.orEmpty().firstOrNull { it.operationId == record.operationId } ?: continue
                        if (action.action == 3 && newerOutcome(action, record, PhoneActionState.REMOVED) { other ->
                                other.action == 3 && other.receiverIdentity == action.receiverIdentity
                            }) resolved.add(action to record)
                        continue
                    }
                    if (record.state != PhoneActionState.COMPLETED || record.completedEvidence.isEmpty()) continue
                    val action = pending.orEmpty().firstOrNull { it.operationId == record.operationId } ?: continue
                    if (action.draft != null) continue
                    val actionTarget = PhoneControlTarget(action.controllerId, action.subjectId)
                    val page = if (selectedTarget == actionTarget) viewedPage else if (action.action in 4..11 && mayContinue()) {
                        if (!otherPages.containsKey(actionTarget)) {
                            when (val read = client.readSession(current, actionTarget, SystemClock.elapsedRealtime(),
                                limit = 1, interaction = false, maySend = mayContinue)) {
                                is PhoneControlResult.Value -> otherPages[actionTarget] = read.value
                                is PhoneControlResult.Failure -> {
                                    otherPages[actionTarget] = null
                                    if (read.outcome in setOf(PhoneControlOutcome.EXPIRED, PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED)) {
                                        failure = read.outcome
                                    }
                                }
                            }
                        }
                        otherPages[actionTarget]
                    } else null
                    if (failure != null) break
                    val exactPage = page?.takeIf {
                        it.controllerId == action.controllerId && it.subjectId == action.subjectId
                    }
                    val obsolete = when (action.action) {
                        3 -> inspectDrafts && action.payloadHash !in savedDigests &&
                            newerOutcome(action, record, PhoneActionState.COMPLETED) { other ->
                                other.action == 3 && other.receiverIdentity == action.receiverIdentity
                            }
                        4 -> exactPage != null && exactPage.revision > action.expectedRevision
                        in 5..8 -> exactPage?.queue?.revision?.let { it > action.expectedRevision } == true
                        9 -> exactPage != null && exactPage.revision > action.expectedRevision &&
                            listOfNotNull(exactPage.stopTurnId, exactPage.queue?.replacement?.targetTurnId).none { stopDigest(it) == action.payloadHash }
                        10, 11 -> exactPage != null && exactPage.revision > action.expectedRevision && exactPage.queue != null &&
                            !exactPage.queue.uncertain && exactPage.queue.replacement == null && activeReplacement != action.operationId
                        13 -> selectedTarget != actionTarget || newerOutcome(action, record, PhoneActionState.COMPLETED) { other ->
                            other.action == 13 && other.receiverIdentity == action.receiverIdentity &&
                                other.controllerId == action.controllerId && other.subjectId == action.subjectId
                        }
                        51 -> exactPage != null || newerOutcome(action, record, PhoneActionState.COMPLETED) { other ->
                            other.action == 51 && other.receiverIdentity == action.receiverIdentity && other.controllerId == action.controllerId
                        }
                        else -> false
                    }
                    if (obsolete) resolved.add(action to record)
                }
            }
            val remaining = try {
                if (failure == null && resolved.isNotEmpty()) pendingActionsStore.retireResolved(resolved) else pending
            } catch (_: PendingPhoneActionStoreException) {
                null
            }
            val result = PhoneReconciliation(remaining, records, selected.lastOrNull()?.operationId, failure, consumed, cleanup)
            runOnUiThread {
                if (!foreground || !active(token) || period !== current || pairing.binding() != binding ||
                    !current.isActive(SystemClock.elapsedRealtime())) {
                    scheduleReconciliation()
                    return@runOnUiThread
                }
                if (result.failure != null) {
                    lockWorkspace()
                    return@runOnUiThread
                }
                reconciliationLoaded = true
                answerStorageAvailable = result.pending != null
                if (result.pending != null) {
                    pendingActions = result.pending
                    reconciliationCursor = result.nextAfter
                    val retained = result.pending.map { it.operationId }.toSet()
                    actionEvidence.keys.retainAll(retained)
                    reviewedFences.retainAll(retained)
                    for (record in result.records) if (record.operationId in retained) actionEvidence[record.operationId] = record
                }
                val confirmedSetting = relatedSettings().any {
                    prior[it.operationId]?.state != PhoneActionState.COMPLETED &&
                        actionEvidence[it.operationId]?.state == PhoneActionState.COMPLETED
                }
                if (draftGeneration.get() == draftToken && draftMutation.get() == mutation && draftPeriod === local) {
                    for ((id, succeeded) in result.cleanup) {
                        if (succeeded) failedDraftCleanup.remove(id) else failedDraftCleanup.add(id)
                    }
                    for (key in result.consumed) {
                        drafts.remove(key)
                        savedDrafts.remove(key)
                        draftSources.remove(key)
                        draftContexts.remove(key)
                        if (draftReceiver == key.first && draftTarget == key.second) {
                            changingDraft = true
                            sendInput.text.clear()
                            changingDraft = false
                        }
                    }
                }
                render()
                if (showingSelection) selectionPage?.let { displaySelection(it) }
                if (confirmedSetting) target?.let { refreshConfirmedSetting(it) }
                scheduleReconciliation()
            }
        }
    }

    private fun clearRunSession() {
        if (linkedRunSession != null) target = null
        linkedRunSession = null
    }

    private fun clearRuns() {
        if (showingRuns) conversation.removeAllViews()
        showingRuns = false
        runPage = null
        runAfter = null
        selectedRunId = null
        selectedSavedResult = null
    }

    private fun clearRunsForLock() {
        clearRuns()
        attentionRunId?.let { showingRuns = true; selectedRunId = it; selectedSavedResult = attentionResultId }
    }

    private fun showRuns() {
        stopVoicePlayback()
        showingVoice = false
        clearRunSession()
        handler.removeCallbacks(refreshPoll)
        attentionRunId = null
        attentionResultId = null
        clearPrepared()
        showingOffline = false
        showingActionHistory = false
        actionHistoryPage = null
        target = null
        selectedSource = null
        openedPages = emptyList()
        sessionPage = null
        browsePage = null
        showingDrafts = false
        selectedDraft = null
        showingRuns = true
        runPage = null
        runAfter = null
        selectedRunId = null
        selectedSavedResult = null
        conversation.removeAllViews()
        readRunPage()
    }

    private fun readSelectedRun(interaction: Boolean = true) {
        val run = selectedRunId
        val result = selectedSavedResult
        if (run == null) readRunPage(runAfter, interaction)
        else if (result == null) readRun(run, interaction = interaction)
        else readSavedReview(run, result, interaction = interaction)
    }

    private fun readRunPage(after: String? = null, interaction: Boolean = true) {
        val current = period ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            lockWorkspace()
            render(R.string.phone_unavailable)
            return
        }
        task({ maySend ->
            client.listRuns(current, SystemClock.elapsedRealtime(), after, interaction) {
                foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (foreground) showFailure(outcome) }) { page, _ ->
            busy = false
            if (!foreground) return@task
            val now = SystemClock.elapsedRealtime()
            if (pairing.binding() != binding || period !== current ||
                !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                lockWorkspace()
                return@task
            }
            runPage = page
            runAfter = after
            selectedRunId = null
            selectedSavedResult = null
            scheduleExpiry()
            render()
            conversation.removeAllViews()
            conversation.visibility = View.VISIBLE
            if (page.items.isEmpty()) conversation.addView(TextView(this).apply { text = getString(R.string.phone_no_runs) })
            for (item in page.items) {
                conversation.addView(Button(this).apply {
                    text = getString(R.string.phone_run_row, item.runId, item.revision, phoneRunState(this@PhoneControlActivity, item.state))
                    setOnClickListener {
                        selectedRunId = item.runId
                        runPage = null
                        conversation.removeAllViews()
                        withNetwork { readRun(item.runId, item.revision) }
                    }
                })
            }
        }
    }

    private fun readRun(runId: String, expectedRevision: Long = 0, interaction: Boolean = true) {
        val current = period ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            lockWorkspace()
            render(R.string.phone_unavailable)
            return
        }
        task({ maySend ->
            val permitted = { foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime()) }
            when (val detail = client.readRun(current, runId, expectedRevision, SystemClock.elapsedRealtime(), interaction, permitted)) {
                is PhoneControlResult.Failure -> detail
                is PhoneControlResult.Value -> {
                    when (val live = client.readRunLive(current, runId, detail.value.run.summary.revision,
                        SystemClock.elapsedRealtime(), false, permitted)) {
                        is PhoneControlResult.Value -> PhoneControlResult.Value(detail.value to live.value)
                        is PhoneControlResult.Failure -> if (live.outcome == PhoneControlOutcome.UNAVAILABLE)
                            PhoneControlResult.Value(detail.value to null) else live
                    }
                }
            }
        }, { outcome -> if (foreground) showFailure(outcome) }) { result, _ ->
            busy = false
            if (!foreground || !showingRuns || selectedRunId != runId) return@task
            val now = SystemClock.elapsedRealtime()
            if (pairing.binding() != binding || period !== current ||
                !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                lockWorkspace()
                return@task
            }
            scheduleExpiry()
            render()
            conversation.removeAllViews()
            for (view in phoneRunDetailViews(this, result.first.run)) conversation.addView(view)
            for (view in phoneRunLiveViews(this, result.second) { openRunSession(it) }) conversation.addView(view)
            conversation.visibility = View.VISIBLE
        }
    }

    private fun readSavedReview(runId: String, resultId: String, revision: String? = null,
        cursor: PhoneSavedCursor? = null, interaction: Boolean = true) {
        val current = period ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            lockWorkspace()
            render(R.string.phone_unavailable)
            return
        }
        conversation.removeAllViews()
        task({ maySend ->
            client.readSavedReview(current, runId, resultId, revision, cursor, SystemClock.elapsedRealtime(), interaction) {
                foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (foreground) showFailure(outcome) }) { reply, _ ->
            busy = false
            if (!foreground || !showingRuns || selectedRunId != runId || selectedSavedResult != resultId) return@task
            val now = SystemClock.elapsedRealtime()
            if (pairing.binding() != binding || period !== current ||
                !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                lockWorkspace()
                return@task
            }
            scheduleExpiry()
            render()
            conversation.removeAllViews()
            for (view in phoneSavedReviewViews(this, reply.review) { next ->
                withNetwork { readSavedReview(runId, resultId, reply.review.revision, next) }
            }) conversation.addView(view)
            conversation.visibility = View.VISIBLE
        }
    }

    private fun openRunSession(selected: PhoneRunSessionTarget) {
        val current = period ?: return
        if (!foreground || !showingRuns || selectedRunId != selected.runId || !current.isActive(SystemClock.elapsedRealtime())) return
        clearRuns()
        linkedRunSession = selected
        target = selected.session
        selectedSource = null
        openedPages = emptyList()
        sessionOpenedAtMs = null
        sessionPage = null
        newerOmitted = false
        historyChanged = false
        conversation.removeAllViews()
        withNetwork { readTarget() }
    }

    private fun showSessions(forDraft: PhoneOfflineSource? = null) {
        destinationDraft = forDraft
        clearSelection()
        stopVoicePlayback()
        showingVoice = false
        clearRunSession()
        handler.removeCallbacks(refreshPoll)
        attentionRunId = null
        attentionResultId = null
        clearRuns()
        clearPrepared()
        showingOffline = false
        showingDrafts = false
        selectedDraft = null
        selectedOffline = null
        showingActionHistory = false
        actionHistoryPage = null
        target = null
        selectedSource = null
        openedPages = emptyList()
        sessionOpenedAtMs = null
        sessionPage = null
        newerOmitted = false
        historyChanged = false
        conversation.removeAllViews()
        readSessions()
    }

    private fun clearSelection() {
        showingSelection = false
        selectionController = null
        selectionControllerAfter = null
        selectionAfter = null
        selectionProject = null
        selectionAgent = null
        selectionPage = null
    }

    private fun showSelection() {
        showingSelection = true
        selectionController = null
        selectionControllerAfter = null
        selectionAfter = null
        selectionProject = null
        selectionAgent = null
        selectionPage = null
        browsePage = null
        refreshSelection()
    }

    private fun refreshSelection(interaction: Boolean = true) {
        val controller = selectionController
        if (controller == null) readSelectionControllers(if (interaction) null else selectionControllerAfter, interaction)
        else readSelectionProjects(controller, if (interaction) null else selectionAfter, interaction)
    }

    private fun readSelectionControllers(after: String? = null, interaction: Boolean = true) {
        val current = period ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: run { lockWorkspace(); return }
        selectionProject = null
        selectionAgent = null
        selectionPage = null
        selectionControllerAfter = after
        conversation.removeAllViews()
        task({ maySend -> client.listControllers(current, SystemClock.elapsedRealtime(), after = after,
            interaction = interaction) {
            foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
        } }, { outcome -> if (foreground) showFailure(outcome) }) { page, _ ->
            busy = false
            if (!foreground || !showingSelection || selectionController != null) return@task
            val now = SystemClock.elapsedRealtime()
            if (pairing.binding() != binding || period !== current ||
                !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                lockWorkspace()
                return@task
            }
            scheduleExpiry()
            scheduleRefresh()
            render()
            conversation.removeAllViews()
            conversation.visibility = View.VISIBLE
            for ((index, controller) in page.controllers.withIndex()) conversation.addView(Button(this).apply {
                text = getString(R.string.phone_selection_neovim, index + 1)
                setOnClickListener { withNetwork { readSelectionProjects(controller) } }
            })
            if (page.nextAfter.isNotEmpty()) conversation.addView(Button(this).apply {
                setText(R.string.phone_selection_more)
                setOnClickListener { withNetwork { readSelectionControllers(page.nextAfter) } }
            })
        }
    }

    private fun readSelectionProjects(controller: String, after: String? = null, interaction: Boolean = true) {
        val current = period ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: run { lockWorkspace(); return }
        val previousProject = if (interaction) null else selectionProject
        val previousAgent = if (interaction) null else selectionAgent
        selectionController = controller
        selectionAfter = after
        selectionProject = null
        selectionAgent = null
        selectionPage = null
        conversation.removeAllViews()
        task({ maySend -> client.listSelection(current, SystemClock.elapsedRealtime(), controller, after = after,
            interaction = interaction) {
            foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
        } }, { outcome -> if (foreground) showFailure(outcome) }) { page, _ ->
            busy = false
            if (!foreground || !showingSelection || selectionController != controller) return@task
            val now = SystemClock.elapsedRealtime()
            if (pairing.binding() != binding || period !== current ||
                !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                lockWorkspace()
                return@task
            }
            selectionProject = page.projects.firstOrNull { it == previousProject }
            selectionAgent = previousAgent?.takeIf { selectionProject != null && it in page.agents }
            if (interaction) pendingActions.filter { it.action == 51 &&
                actionEvidence[it.operationId]?.state == PhoneActionState.FENCED_NO_EFFECT
            }.forEach { reviewedFences.add(it.operationId) }
            scheduleExpiry()
            scheduleRefresh()
            render()
            displaySelection(page)
        }
    }

    private fun displaySelection(page: PhoneControlReply.SelectionList) {
        selectionPage = page
        conversation.removeAllViews()
        conversation.visibility = View.VISIBLE
        if (!page.operateSessions) conversation.addView(TextView(this).apply { setText(R.string.phone_selection_read_only) })
        if (page.projects.isEmpty() || page.agents.isEmpty()) {
            conversation.addView(TextView(this).apply { setText(R.string.phone_selection_empty) })
        }
        val selectedProject = selectionProject
        val selectedAgent = selectionAgent
        if (selectedProject != null && selectedAgent != null) conversation.addView(TextView(this).apply {
            text = getString(R.string.phone_selection_selected, selectedProject.path, selectedAgent)
        })
        if (page.projects.isNotEmpty()) conversation.addView(TextView(this).apply { setText(R.string.phone_selection_projects) })
        for (project in page.projects) conversation.addView(Button(this).apply {
            text = project.path
            setOnClickListener {
                selectionProject = project
                selectionAgent = null
                displaySelection(page)
            }
        })
        if (selectedProject != null && page.agents.isNotEmpty()) {
            conversation.addView(TextView(this).apply { setText(R.string.phone_selection_agents) })
            for (agent in page.agents) conversation.addView(Button(this).apply {
                text = agent
                setOnClickListener { selectionAgent = agent; displaySelection(page) }
            })
        }
        if (page.operateSessions && selectedProject != null && selectedAgent != null) {
            val digest = phoneControlHex(MessageDigest.getInstance("SHA-256")
                .digest(phoneControlCreatePayload(selectedProject.id, selectedAgent)))
            val related = pendingActions.filter { it.action == 51 && it.receiverIdentity == period?.grant?.receiverIdentity &&
                it.payloadHash == digest }
            val unresolved = related.any { action -> when (actionEvidence[action.operationId]?.state) {
                PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED, PhoneActionState.REJECTED -> false
                PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reviewedFences
                else -> true
            } }
            if (unresolved || !reconciliationLoaded || !answerStorageAvailable) conversation.addView(TextView(this).apply {
                setText(R.string.phone_selection_create_pending)
            })
            val created = related.lastOrNull { action -> action.controllerId == page.controllerId &&
                actionEvidence[action.operationId]?.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED) }
            if (created != null) conversation.addView(Button(this).apply {
                setText(R.string.phone_selection_open_created)
                setOnClickListener { openCreatedSession(created, selectedProject, selectedAgent) }
            })
            conversation.addView(Button(this).apply {
                setText(R.string.phone_selection_create)
                isEnabled = !busy && !unresolved && reconciliationLoaded && answerStorageAvailable && period?.sendSupported == true
                setOnClickListener { createSelectedSession(page.controllerId, selectedProject, selectedAgent) }
            })
        }
        if (page.nextAfter.isNotEmpty()) conversation.addView(Button(this).apply {
            setText(R.string.phone_selection_more)
            setOnClickListener { withNetwork { readSelectionProjects(page.controllerId, page.nextAfter) } }
        })
    }

    private fun createSelectedSession(controller: String, project: PhoneSelectionProject, agent: String) {
        val current = period ?: return
        val binding = PairingStore(applicationContext).binding() ?: run { lockWorkspace(); return }
        reconciliationLoaded = false
        task({ maySend -> client.createSession(current, controller, project.id, agent, pendingActionsStore, SystemClock.elapsedRealtime()) {
            foreground && maySend() && PairingStore(applicationContext).binding() == binding && current.isActive(SystemClock.elapsedRealtime())
        } }, { outcome -> if (foreground) { showFailure(outcome); scheduleReconciliation(0) } }) { attempt, _ ->
            busy = false
            if (!foreground || period !== current || PairingStore(applicationContext).binding() != binding ||
                !current.isActive(SystemClock.elapsedRealtime())) return@task
            pendingActions = pendingActions.filterNot { it.operationId == attempt.pending.operationId } + attempt.pending
            attempt.record?.let { actionEvidence[it.operationId] = it }
            if (attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                lockWorkspace()
                showFailure(requireNotNull(attempt.outcome))
                return@task
            }
            if (attempt.record?.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED)) {
                openCreatedSession(attempt.pending, project, agent)
            } else {
                render(R.string.phone_selection_create_pending)
                selectionPage?.let { displaySelection(it) }
            }
            scheduleReconciliation(0)
        }
    }

    private fun openCreatedSession(action: PendingPhoneAction, project: PhoneSelectionProject, agent: String) {
        val current = period ?: return
        if (!foreground || !showingSelection || selectionController != action.controllerId ||
            selectionProject != project || selectionAgent != agent || !current.isActive(SystemClock.elapsedRealtime())) return
        clearSelection()
        val createdTarget = PhoneControlTarget(action.controllerId, action.subjectId)
        target = createdTarget
        selectedSource = PhoneOfflineSource(current.grant.receiverIdentity, createdTarget,
            getString(R.string.phone_open_session), agent, project.path)
        sessionPage = null
        openedPages = emptyList()
        readTarget()
    }

    private fun clearPrepared() {
        if (showingPrepared) conversation.removeAllViews()
        showingPrepared = false
        preparedPage = null
        preparedAfter = null
        selectedPrepared = null
    }

    private fun showPrepared() {
        stopVoicePlayback()
        showingVoice = false
        clearRunSession()
        handler.removeCallbacks(refreshPoll)
        attentionRunId = null
        attentionResultId = null
        clearRuns()
        showingOffline = false
        showingActionHistory = false
        actionHistoryPage = null
        target = null
        selectedSource = null
        openedPages = emptyList()
        sessionPage = null
        browsePage = null
        showingDrafts = false
        selectedDraft = null
        showingPrepared = true
        preparedPage = null
        preparedAfter = null
        selectedPrepared = null
        conversation.removeAllViews()
        readPreparedPage()
    }

    private fun readPreparedPage(after: String? = null, interaction: Boolean = true) {
        val current = period ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            lockWorkspace()
            render(R.string.phone_unavailable)
            return
        }
        task({ maySend ->
            client.listPrepared(current, SystemClock.elapsedRealtime(), after, interaction) {
                foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (foreground) showFailure(outcome) }) { page, _ ->
            busy = false
            if (!foreground) return@task
            val now = SystemClock.elapsedRealtime()
            if (pairing.binding() != binding || period !== current ||
                !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                lockWorkspace()
                return@task
            }
            preparedPage = page
            preparedAfter = after
            selectedPrepared = null
            scheduleExpiry()
            render()
            conversation.removeAllViews()
            conversation.visibility = View.VISIBLE
            if (page.items.isEmpty()) conversation.addView(TextView(this).apply { text = getString(R.string.phone_no_prepared) })
            for (item in page.items) {
                conversation.addView(Button(this).apply {
                    text = getString(R.string.phone_prepared_row, item.runId, item.revision)
                    setOnClickListener {
                        selectedPrepared = item
                        preparedPage = null
                        conversation.removeAllViews()
                        withNetwork { readPreparedDetail(item) }
                    }
                })
            }
        }
    }

    private fun readPreparedDetail(selected: PhonePreparedSummary, interaction: Boolean = true) {
        val current = period ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            lockWorkspace()
            render(R.string.phone_unavailable)
            return
        }
        task({ maySend ->
            client.readPrepared(current, selected, SystemClock.elapsedRealtime(), interaction) {
                foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (foreground) showFailure(outcome) }) { detail, _ ->
            busy = false
            if (!foreground) return@task
            val now = SystemClock.elapsedRealtime()
            if (pairing.binding() != binding || period !== current ||
                !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                lockWorkspace()
                return@task
            }
            scheduleExpiry()
            render()
            conversation.removeAllViews()
            for (view in phonePreparedDetailViews(this, selected, detail.detail)) conversation.addView(view)
            conversation.visibility = View.VISIBLE
        }
    }

    private fun readActionHistory(after: String? = null) {
        stopVoicePlayback()
        showingVoice = false
        val current = period ?: return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            lockWorkspace()
            render(R.string.phone_unavailable)
            return
        }
        attentionRunId = null
        attentionResultId = null
        clearRunSession()
        clearRuns()
        clearPrepared()
        showingDrafts = false
        selectedDraft = null
        showingActionHistory = true
        handler.removeCallbacks(refreshPoll)
        task({ maySend ->
            client.readActionHistoryPage(current, SystemClock.elapsedRealtime(), after = after) {
                foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (foreground) showFailure(outcome) }) { page, _ ->
            busy = false
            if (!foreground) return@task
            if (pairing.binding() != binding || period !== current || !current.isActive(SystemClock.elapsedRealtime())) {
                lockWorkspace()
                return@task
            }
            actionHistoryPage = page
            scheduleExpiry()
            render()
            conversation.removeAllViews()
            conversation.visibility = View.VISIBLE
            if (page.records.isEmpty()) {
                conversation.addView(TextView(this).apply { text = getString(R.string.phone_no_actions) })
            }
            for (record in page.records) {
                val state = when (record.state) {
                    PhoneActionState.UNKNOWN -> when {
                        record.dispatchedEvidence.isNotEmpty() -> R.string.phone_action_dispatched_unknown
                        record.acceptedEvidence.isNotEmpty() -> R.string.phone_action_accepted_unknown
                        else -> R.string.phone_action_unknown
                    }
                    PhoneActionState.ACCEPTED -> R.string.phone_action_accepted
                    PhoneActionState.QUEUED -> R.string.phone_action_queued
                    PhoneActionState.DISPATCHED -> R.string.phone_action_dispatched
                    PhoneActionState.COMPLETED -> if (record.action == 10) R.string.phone_replacement_cancel_acknowledged else R.string.phone_action_completed
                    PhoneActionState.REMOVED -> R.string.phone_queue_entry_removed
                    PhoneActionState.REJECTED -> R.string.phone_action_rejected
                    PhoneActionState.FENCED_NO_EFFECT -> R.string.phone_action_fenced
                    PhoneActionState.DETAILS_REMOVED -> R.string.phone_action_removed
                }
                conversation.addView(TextView(this).apply {
                    val link = record.replacement
                    text = when {
                        link?.entryId != null && link.originalOperationId != null -> getString(
                            R.string.phone_action_replacement_dispatch_row, record.action, getString(state), record.operationId,
                            link.targetTurnId, link.entryId, link.originalOperationId,
                        )
                        link != null -> getString(R.string.phone_action_replacement_start_row,
                            record.action, getString(state), record.operationId, link.targetTurnId)
                        else -> getString(R.string.phone_action_row, record.action, getString(state), record.operationId)
                    }
                    textSize = 16f
                })
            }
        }
    }

    private fun readSessions(cursor: PhoneBrowseCursor? = null, interaction: Boolean = true) {
        val current = period ?: return
        showingDrafts = false
        selectedDraft = null
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            lockWorkspace()
            render(R.string.phone_unavailable)
            return
        }
        task({ maySend ->
            PhoneControlBrowser(client).page(current, cursor, interaction) {
                foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (foreground) showFailure(outcome) }) { page, _ ->
            busy = false
            if (!foreground) return@task
            if (pairing.binding() != binding) {
                lockWorkspace()
                render(R.string.phone_unavailable)
                return@task
            }
            val now = SystemClock.elapsedRealtime()
            if (period !== current || !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                lockWorkspace()
                return@task
            }
            browsePage = page
            scheduleExpiry()
            if (!reconciliationLoaded || pendingActions.isNotEmpty()) scheduleReconciliation(0)
            render()
            conversation.removeAllViews()
            conversation.visibility = View.VISIBLE
            conversation.addView(TextView(this).apply { setText(R.string.phone_sessions); textSize = 20f })
            if (page.rows.isEmpty()) {
                conversation.addView(TextView(this).apply { text = getString(R.string.phone_no_sessions) })
            }
            for (row in page.rows) {
                conversation.addView(Button(this).apply {
                    isAllCaps = false
                    text = getString(if (row.summary.truncated) R.string.phone_session_row_truncated else R.string.phone_session_row,
                        row.summary.name, row.summary.agent, row.summary.project, sessionState(row.summary.status))
                    contentDescription = getString(R.string.phone_session_row_description, row.summary.name, row.summary.agent,
                        row.summary.project, sessionState(row.summary.status), row.target.controllerId, row.target.subjectId,
                        if (row.summary.truncated) getString(R.string.phone_truncated) else "")
                    setOnClickListener {
                        clearRunSession()
                        target = row.target
                        selectedSource = PhoneOfflineSource(current.grant.receiverIdentity, row.target,
                            row.summary.name, row.summary.agent, row.summary.project)
                        openedPages = emptyList()
                        sessionOpenedAtMs = null
                        sessionPage = null
                        newerOmitted = false
                        historyChanged = false
                        conversation.removeAllViews()
                        withNetwork { readTarget() }
                    }
                })
            }
            conversation.addView(Button(this).apply {
                setText(R.string.phone_selection)
                setOnClickListener { withNetwork { showSelection() } }
            })
        }
    }

    private fun readTarget(older: Boolean = false, interaction: Boolean = true) {
        val current = period ?: return
        val requested = target ?: return
        val linked = linkedRunSession
        fun stillViewingTarget() = target == requested && linkedRunSession == linked && !showingSelection &&
            !showingDrafts && !showingOffline && !showingActionHistory && !showingPrepared && !showingRuns && !showingVoice
        if (!interaction && !stillViewingTarget()) return
        if (linked != null && linked.session != requested) {
            showFailure(PhoneControlOutcome.STALE_SUBJECT)
            return
        }
        val local = if (linked == null) offlinePeriod else null
        val storedSource = selectedSource?.takeIf { it.target == requested && it.receiver == current.grant.receiverIdentity }
            ?: PhoneOfflineSource(current.grant.receiverIdentity, requested, getString(R.string.phone_open_session), "", "")
        if (interaction && !older) sessionOpenedAtMs = System.currentTimeMillis()
        val openedAt = sessionOpenedAtMs
        val priorPages = openedPages
        val previous = sessionPage
        val before = if (older) previous?.nextBefore ?: 0 else 0
        val rebuild = !older && !interaction && !historyChanged
        val hadGap = historyChanged
        if (older && before == 0L) return
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            lockWorkspace()
            render(R.string.phone_unavailable)
            return
        }
        task({ maySend ->
            val fence = if (interaction && local != null) offlineResult {
                PhoneControlResult.Value(offlineStore.sourceFence(storedSource))
            } else null
            fun read(cursor: Long, revision: Long, limit: Int, userInteraction: Boolean): PhoneControlResult<PhoneControlReply.SessionPage> {
                val permitted = { foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime()) }
                return if (linked == null) client.readSession(current, requested, SystemClock.elapsedRealtime(), before = cursor,
                    limit = limit, expectedRevision = revision, interaction = userInteraction, maySend = permitted)
                else client.readRunSession(current, linked, SystemClock.elapsedRealtime(), before = cursor,
                    limit = limit, expectedRevision = revision, interaction = userInteraction, maySend = permitted)
            }
            when (val first = read(before, if (older) previous?.revision ?: 0 else 0, 50, interaction)) {
                is PhoneControlResult.Failure -> first
                is PhoneControlResult.Value -> {
                    val refresh = if (rebuild) reconcilePhoneSessionPages(first.value, previous, HISTORY_WINDOW,
                        { cursor, revision, limit -> read(cursor, revision, limit, false) },
                        { read(0, 0, 50, false) })
                    else PhoneControlResult.Value(PhoneSessionRefresh(first.value, !interaction && hadGap))
                    when (refresh) {
                        is PhoneControlResult.Failure -> refresh
                        is PhoneControlResult.Value -> {
                            val pages = if (!interaction) priorPages else if (older) (priorPages + first.value).take(HISTORY_WINDOW / 50)
                                else listOf(first.value)
                            var message: Int? = null
                            if (interaction && (!older || priorPages.isNotEmpty())) {
                                if (linked != null) message = R.string.phone_run_session_read_only
                                else if (local == null || openedAt == null) message = R.string.phone_offline_not_saved
                                else {
                                    val save = offlineResult {
                                        val key = local.key(SystemClock.elapsedRealtime())
                                            ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                                        if (!foreground || !maySend() || fence !is PhoneControlResult.Value ||
                                            !offlineStore.allowSource(storedSource, fence.value)) {
                                            return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                                        }
                                        PhoneControlResult.Value(offlineStore.save(storedSource, pages.asSequence(), false, openedAt,
                                            System.currentTimeMillis(), offlineBudget(), key) {
                                            foreground && maySend() && pairing.binding() == binding &&
                                                current.isActive(SystemClock.elapsedRealtime()) && local.isActive(SystemClock.elapsedRealtime())
                                        })
                                    }
                                    message = when (save) {
                                        is PhoneControlResult.Failure -> R.string.phone_offline_failed
                                        is PhoneControlResult.Value -> if (save.value == PhoneOfflineSave.KEEP_EXISTING) null else offlineSaveMessage(save.value)
                                    }
                                }
                            }
                            PhoneControlResult.Value(PhoneTargetRead(refresh.value, pages, message))
                        }
                    }
                }
            }
        }, { outcome ->
            if (!foreground || (!interaction && !stillViewingTarget())) return@task
            if (older && outcome == PhoneControlOutcome.STALE_SUBJECT) {
                historyChanged = true
                readTarget(interaction = false)
            } else {
                showFailure(outcome)
                if (outcome == PhoneControlOutcome.UNAVAILABLE) scheduleRefresh()
            }
        }, stale = {
            if (!interaction && foreground && !isDestroyed && !isFinishing && stillViewingTarget()) scheduleRefresh()
        }, showBusy = interaction) { result, _ ->
            busy = false
            if (!foreground || (!interaction && !stillViewingTarget())) return@task
            if (pairing.binding() != binding) {
                lockWorkspace()
                render(R.string.phone_unavailable)
                return@task
            }
            val now = SystemClock.elapsedRealtime()
            if (period !== current || !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                lockWorkspace()
                return@task
            }
            val refresh = result.refresh
            val page = refresh.page
            if (previous != null && page.revision == previous.revision && (page.settings != previous.settings || page.currentPermission != previous.currentPermission || page.currentInteractions != previous.currentInteractions || page.queue != previous.queue || page.stopTurnId != previous.stopTurnId)) {
                showFailure(PhoneControlOutcome.MALFORMED)
                return@task
            }
            val unchanged = !older && !interaction && !refresh.missingOlder && previous != null && page.revision == previous.revision
            if (older) {
                if (previous == null || page.revision != previous.revision || page.status != previous.status || page.settings != previous.settings || page.currentPermission != previous.currentPermission || page.currentInteractions != previous.currentInteractions || page.queue != previous.queue || page.stopTurnId != previous.stopTurnId ||
                    page.entries.any { it.seq >= before } || (page.nextBefore != 0L && page.nextBefore >= before) ||
                    (page.entries.isNotEmpty() && previous.entries.isNotEmpty() &&
                        page.entries.last().seq >= previous.entries.first().seq)) {
                    showFailure(PhoneControlOutcome.MALFORMED)
                    return@task
                }
                val combined = page.entries + previous.entries
                val source = page.source.merge(previous.source)
                if (source == null) {
                    showFailure(PhoneControlOutcome.MALFORMED)
                    return@task
                }
                newerOmitted = newerOmitted || combined.size > HISTORY_WINDOW
                sessionPage = page.copy(entries = combined.take(HISTORY_WINDOW), complete = page.complete && previous.complete, source = source)
                historyChanged = false
            } else if (interaction || previous == null || refresh.missingOlder || page.revision != previous.revision) {
                historyChanged = if (interaction) false else refresh.missingOlder
                sessionPage = page
                newerOmitted = false
            }
            if (interaction) openedPages = result.pages
            if (interaction) {
                for (action in relatedPendingActions() + relatedAnswers() + relatedSettings() + relatedQueueActions()) {
                    val state = actionEvidence[action.operationId]?.state
                    if (state == PhoneActionState.FENCED_NO_EFFECT ||
                        action.action in 5..8 && state == PhoneActionState.DETAILS_REMOVED) reviewedFences.add(action.operationId)
                }
            }
            scheduleExpiry()
            if (!reconciliationLoaded || pendingActions.isNotEmpty()) scheduleReconciliation(0)
            render(result.saveMessage)
            conversation.visibility = View.VISIBLE
            if (!unchanged) displayPage(requireNotNull(sessionPage))
            maybeDispatchReplacement(page)
            scheduleRefresh()
        }
    }

    private fun displayPage(page: PhoneControlReply.SessionPage) {
        conversation.removeAllViews()
        questionCards.clear()
        permissionCards.clear()
        planCards.clear()
        stopCard = null
        settingCard = null
        settingValues = emptyList()
        fun line(value: String): TextView {
            val view = TextView(this).apply { text = value; textSize = 16f; setTextIsSelectable(true) }
            conversation.addView(view)
            return view
        }
        fun interaction(entry: PhoneControlEntry, current: PhoneCurrentInteractions? = null) {
            when (entry) {
                is PhoneControlEntry.Question -> {
                    line(getString(R.string.phone_question, entry.seq, entry.question))
                    if (entry.multiSelect) line(getString(R.string.phone_question_multiple))
                    for (option in entry.options) line(getString(R.string.phone_option, option.label, option.description, option.preview))
                }
                is PhoneControlEntry.Plan -> {
                    line(getString(R.string.phone_plan, entry.seq, entry.text))
                    val selected = target
                    if (current != null && !current.incomplete && !entry.truncated && selected != null && linkedRunSession == null) {
                        val choices = RadioGroup(this).apply { orientation = LinearLayout.VERTICAL }
                        for (label in listOf(R.string.phone_plan_approve, R.string.phone_plan_changes, R.string.phone_plan_abandon)) {
                            choices.addView(RadioButton(this).apply { id = View.generateViewId(); setText(label) })
                        }
                        val feedback = EditText(this).apply {
                            setHint(R.string.phone_plan_feedback)
                            filters = arrayOf(InputFilter.LengthFilter(500))
                        }
                        val answer = Button(this).apply { setText(R.string.phone_answer) }
                        val card = PhonePlanCard(selected, page.revision, entry, choices, feedback, answer)
                        planCards.add(card)
                        choices.setOnCheckedChangeListener { _, _ -> updateAnswerControls() }
                        answer.setOnClickListener { withNetwork { answerPlan(card) } }
                        conversation.addView(choices)
                        conversation.addView(feedback)
                        conversation.addView(answer)
                    }
                }
                else -> Unit // The validated current-state field admits only questions and plans.
            }
        }
        fun questionSet(questions: List<PhoneControlEntry.Question>, selected: PhoneControlTarget) {
            val panel = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
            val inputs = mutableListOf<PhoneQuestionInput>()
            for (question in questions) {
                panel.addView(TextView(this).apply { text = getString(R.string.phone_question, question.seq, question.question); textSize = 16f })
                if (question.multiSelect) panel.addView(TextView(this).apply { setText(R.string.phone_question_multiple) })
                val choices = mutableListOf<CompoundButton>()
                val group = if (question.multiSelect) null else RadioGroup(this).apply { orientation = LinearLayout.VERTICAL }
                for (option in question.options) {
                    val choice: CompoundButton = if (question.multiSelect) CheckBox(this) else RadioButton(this)
                    choice.id = View.generateViewId()
                    choice.text = getString(R.string.phone_option, option.label, option.description, option.preview)
                    choice.setOnCheckedChangeListener { _, _ -> updateAnswerControls() }
                    choices.add(choice)
                    if (group == null) panel.addView(choice) else group.addView(choice)
                }
                if (group != null) panel.addView(group)
                val clear = if (group != null && choices.isNotEmpty()) Button(this).apply {
                    setText(R.string.phone_question_clear)
                    setOnClickListener { group.clearCheck() }
                    panel.addView(this)
                } else null
                val notes = EditText(this).apply {
                    setHint(R.string.phone_question_notes)
                    filters = arrayOf(InputFilter.LengthFilter(4000))
                    addTextChangedListener(object : TextWatcher {
                        override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
                        override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
                        override fun afterTextChanged(s: Editable?) { updateAnswerControls() }
                    })
                }
                panel.addView(notes)
                inputs.add(PhoneQuestionInput(question, choices, notes, clear))
            }
            val answer = Button(this).apply { setText(R.string.phone_answer) }
            val unanswered = Button(this).apply { setText(R.string.phone_question_unanswered) }
            val cancel = Button(this).apply { setText(R.string.phone_question_cancel) }
            val partial = if (questions.first().mode == "plan") listOf(
                Button(this).apply { setText(R.string.phone_question_discuss) },
                Button(this).apply { setText(R.string.phone_question_skip) },
            ) else emptyList()
            val warning = TextView(this).apply { setText(R.string.phone_question_too_large) }
            val card = PhoneQuestionCard(selected, page.revision, inputs, answer, unanswered, cancel, partial, warning)
            questionCards.add(card)
            answer.setOnClickListener { withNetwork { answerQuestions(card, answer, "accepted") } }
            unanswered.setOnClickListener { withNetwork { answerQuestions(card, unanswered, "accepted") } }
            cancel.setOnClickListener { withNetwork { answerQuestions(card, cancel, "cancelled") } }
            if (partial.isNotEmpty()) {
                partial[0].setOnClickListener { withNetwork { answerQuestions(card, partial[0], "chat_about_this") } }
                partial[1].setOnClickListener { withNetwork { answerQuestions(card, partial[1], "skip_interview") } }
            }
            panel.addView(warning)
            panel.addView(answer)
            panel.addView(unanswered)
            if (partial.isNotEmpty()) panel.addView(TextView(this).apply { setText(R.string.phone_question_partial_notes) })
            partial.forEach { panel.addView(it) }
            panel.addView(cancel)
            conversation.addView(panel)
        }
        if (!showingOffline) line(getString(R.string.phone_session_identity, page.controllerId, page.subjectId))
        line(getString(if (showingOffline) R.string.phone_saved_session_state else R.string.phone_session_state, sessionState(page.status)))
        if (!showingOffline) {
            fun value(text: String) = text.ifEmpty { getString(R.string.phone_setting_unavailable) }
            val selected = target
            val turn = page.stopTurnId ?: page.queue?.replacement?.takeIf {
                it.status == "acknowledged" && it.cancellation == "acknowledged"
            }?.targetTurnId
            if (selected != null && turn != null && linkedRunSession == null) {
                val button = Button(this).apply { setText(R.string.phone_stop) }
                val status = TextView(this)
                val card = PhoneStopCard(selected, page.revision, turn, button, status)
                stopCard = card
                button.setOnClickListener { reviewStop(card) }
                conversation.addView(button)
                conversation.addView(status)
            }
            val model = line(getString(R.string.phone_setting_model, value(page.settings.model)))
            val effort = line(getString(R.string.phone_setting_effort, value(page.settings.effort)))
            val mode = line(getString(R.string.phone_setting_access, value(page.settings.mode)))
            settingValues = listOf(model, effort, mode)
            if (selected != null && linkedRunSession == null) {
                val turnSettings = Button(this).apply { setText(R.string.phone_setting_turn) }
                turnSettings.setOnClickListener { withNetwork { readTurnSettings(selected, page.revision, page.stopTurnId) } }
                conversation.addView(turnSettings)
                val button = Button(this).apply { setText(R.string.phone_setting_change) }
                val status = TextView(this)
                val card = PhoneSettingCard(selected, page.revision, button, status)
                settingCard = card
                button.setOnClickListener { withNetwork { readSettingChoices(card) } }
                conversation.addView(button)
                conversation.addView(status)
            }
            val queue = page.queue
            if (queue != null) {
                fun queueEntry(label: String, entry: PhoneQueueEntry) {
                    line(getString(R.string.phone_queue_entry, label, entry.text))
                    if (entry.truncated) line(getString(R.string.phone_truncated))
                }
                line(getString(R.string.phone_queue_heading))
                line(getString(R.string.phone_queue_pending)).apply { tag = R.string.phone_queue_pending; visibility = View.GONE }
                val queueTarget = target
                if (queue.paused && linkedRunSession == null) {
                    line(getString(R.string.phone_queue_paused))
                    if (queueTarget != null) conversation.addView(Button(this).apply {
                        isAllCaps = false
                        text = getString(R.string.phone_queue_continue)
                        tag = R.string.phone_queue_manage
                        setOnClickListener { mutateQueue(8, queueTarget, queue.revision) }
                    })
                }
                if (queue.uncertain) line(getString(R.string.phone_queue_uncertain))
                queue.stop?.let { stop -> line(getString(R.string.phone_stop_outcome, queueCancellation(stop.status))) }
                queue.active?.let { active ->
                    queueEntry(getString(R.string.phone_queue_active, queueState(active.status)), active.entry)
                }
                if (queue.entries.isEmpty()) line(getString(R.string.phone_queue_empty))
                for ((index, entry) in queue.entries.withIndex()) {
                    queueEntry(getString(R.string.phone_queue_waiting, index + 1), entry)
                    conversation.addView(Button(this).apply {
                        isAllCaps = false
                        text = getString(R.string.phone_queue_manage)
                        tag = R.string.phone_queue_manage
                        setOnClickListener { if (queueTarget != null) manageQueueEntry(entry, index, queue.entries.size, queueTarget, queue.revision) }
                    })
                }
                queue.replacement?.let { replacement ->
                    queueEntry(getString(R.string.phone_queue_replacement, queueState(replacement.status)), replacement.entry)
                    line(getString(R.string.phone_queue_cancellation, queueCancellation(replacement.cancellation)))
                }
            } else line(getString(R.string.phone_queue_unavailable))
            page.currentPermission?.let { permission ->
                line(getString(R.string.phone_current_permission, value(permission.title)))
                val selected = target
                if (selected != null && linkedRunSession == null && !permission.incomplete &&
                    permission.options.size in 1..50) {
                    val choices = RadioGroup(this).apply { orientation = LinearLayout.VERTICAL }
                    for (option in permission.options) choices.addView(RadioButton(this).apply {
                        id = View.generateViewId()
                        text = getString(R.string.phone_permission_option, value(option))
                    })
                    val answer = Button(this).apply { setText(R.string.phone_answer) }
                    val card = PhonePermissionCard(selected, page.revision, permission, choices, answer)
                    permissionCards.add(card)
                    choices.setOnCheckedChangeListener { _, _ -> updateAnswerControls() }
                    answer.setOnClickListener { withNetwork { answerPermission(card) } }
                    conversation.addView(choices)
                    conversation.addView(answer)
                } else for (option in permission.options) line(getString(R.string.phone_permission_option, value(option)))
                if (permission.incomplete) line(getString(R.string.phone_permission_incomplete))
            }
            page.currentInteractions?.let { current ->
                line(getString(R.string.phone_current_interactions))
                val groups = current.entries.filterIsInstance<PhoneControlEntry.Question>().groupBy { it.requestId }
                val seen = mutableSetOf<String>()
                for (entry in current.entries) {
                    if (entry !is PhoneControlEntry.Question) {
                        interaction(entry, current)
                    } else if (seen.add(entry.requestId)) {
                        val questions = requireNotNull(groups[entry.requestId])
                        val selected = target
                        if (selected != null && linkedRunSession == null && answerableQuestions(questions, current)) {
                            questionSet(questions, selected)
                        } else {
                            questions.forEach { interaction(it) }
                            if (!current.incomplete) line(getString(R.string.phone_question_unavailable))
                        }
                    }
                }
                if (current.incomplete) line(getString(R.string.phone_interaction_incomplete))
            }
        }
        if (historyChanged) line(getString(R.string.phone_history_changed))
        if (newerOmitted) line(getString(R.string.phone_newer_omitted))
        if (!page.complete) line(getString(R.string.phone_incomplete))
        if (page.source.archive == "unavailable") line(getString(R.string.phone_archive_unavailable))
        if (page.source.replay == "unverified") line(getString(R.string.phone_replay_unverified))
        if (page.source.redaction == "present") line(getString(R.string.phone_redacted))
        if (page.source.missing) line(getString(R.string.phone_missing))
        if (page.source.truncated && page.entries.none { it.truncated }) line(getString(R.string.phone_truncated))
        if (page.currentInteractions != null && !showingOffline) line(getString(R.string.phone_history_heading))
        for (entry in page.entries) {
            when (entry) {
                is PhoneControlEntry.Message -> line(getString(if (entry.role == "user") R.string.phone_user_message else R.string.phone_agent_message, entry.text))
                is PhoneControlEntry.Tool -> line(getString(R.string.phone_tool, entry.title, entry.status, entry.content))
                is PhoneControlEntry.Question, is PhoneControlEntry.Plan -> interaction(entry)
            }
            if (entry.truncated) line(getString(R.string.phone_truncated))
            val source = if (showingOffline) selectedOffline?.source else selectedSource ?: draftSource
            if (source != null && draftSource != null && draftsReady && draftPeriod?.isActive(SystemClock.elapsedRealtime()) == true) {
                conversation.addView(Button(this).apply {
                    text = getString(R.string.phone_draft_add_context)
                    setOnClickListener { addDraftContext(source, page, entry) }
                })
            }
        }
        updateAnswerControls()
        updateStopControl()
        updateStopAndSendControl()
        updateSettingControl()
        updateQueueControls()
    }

    private fun queueState(status: String): String = getString(when (status) {
        "admitting" -> R.string.phone_queue_state_admitting
        "dispatched" -> R.string.phone_queue_state_dispatched
        "not_sent" -> R.string.phone_queue_state_not_sent
        "uncertain" -> R.string.phone_queue_state_uncertain
        "cancelling" -> R.string.phone_queue_state_cancelling
        "acknowledged" -> R.string.phone_queue_state_acknowledged
        else -> R.string.phone_queue_state_unsent
    })

    private fun queueCancellation(status: String): String = getString(when (status) {
        "requesting" -> R.string.phone_queue_cancel_requesting
        "requested" -> R.string.phone_queue_cancel_requested
        "acknowledged" -> R.string.phone_queue_cancel_acknowledged
        "completed" -> R.string.phone_queue_cancel_completed
        "not_sent" -> R.string.phone_queue_cancel_not_sent
        "failed" -> R.string.phone_stop_failed
        "vetoed" -> R.string.phone_stop_vetoed
        else -> R.string.phone_queue_cancel_unknown
    })

    private fun relatedQueueActions(): List<PendingPhoneAction> {
        val selected = target ?: return emptyList()
        val receiver = period?.grant?.receiverIdentity ?: return emptyList()
        return pendingActions.filter { it.action in 5..8 && it.receiverIdentity == receiver &&
            it.controllerId == selected.controllerId && it.subjectId == selected.subjectId }
    }

    private fun queueBlocked(): Boolean = relatedQueueActions().any { action ->
        when (actionEvidence[action.operationId]?.state) {
            PhoneActionState.COMPLETED -> action.expectedRevision == sessionPage?.queue?.revision
            PhoneActionState.DETAILS_REMOVED -> action.expectedRevision == sessionPage?.queue?.revision && action.operationId !in reviewedFences
            PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reviewedFences
            else -> true
        }
    }

    private fun queueAvailable(): Boolean = foreground && !busy && !showingOffline && !showingDrafts &&
        !showingSelection && !showingActionHistory && !showingPrepared && !showingRuns && !showingVoice &&
        linkedRunSession == null && target != null && sessionPage?.queue?.uncertain == false &&
        period?.isActive(SystemClock.elapsedRealtime()) == true && period?.sendSupported == true &&
        reconciliationLoaded && answerStorageAvailable && !queueBlocked()

    private fun updateQueueControls() {
        if (!::conversation.isInitialized) return
        val review = relatedQueueActions().any { action ->
            val state = actionEvidence[action.operationId]?.state
            action.operationId !in reviewedFences && (state == PhoneActionState.FENCED_NO_EFFECT ||
                state == PhoneActionState.DETAILS_REMOVED && action.expectedRevision == sessionPage?.queue?.revision)
        }
        val waiting = !reconciliationLoaded || !answerStorageAvailable || queueBlocked()
        for (index in 0 until conversation.childCount) {
            val view = conversation.getChildAt(index)
            if (view is Button && view.tag == R.string.phone_queue_manage) view.isEnabled = queueAvailable()
            if (view is TextView && view.tag == R.string.phone_queue_pending) {
                view.visibility = if (waiting) View.VISIBLE else View.GONE
                view.setText(if (review) R.string.phone_queue_review else R.string.phone_queue_pending)
            }
        }
    }

    private fun mutateQueue(action: Int, requested: PhoneControlTarget, revision: Long,
        entry: PhoneQueueEntry? = null, position: Int = 0, text: String = "") {
        if (!queueAvailable() || target != requested || sessionPage?.queue?.revision != revision) {
            render(R.string.phone_queue_changed)
            return
        }
        val current = period ?: return
        val binding = PairingStore(applicationContext).binding() ?: return
        reconciliationLoaded = false
        task({ maySend ->
            client.queueAction(current, requested, revision, action, entry?.id ?: "00".repeat(16), position, text,
                pendingActionsStore, SystemClock.elapsedRealtime()) {
                foreground && maySend() && PairingStore(applicationContext).binding() == binding &&
                    current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome ->
            if (foreground) {
                showFailure(outcome)
                scheduleReconciliation(0)
            }
        }) { attempt, _ ->
            busy = false
            if (!foreground || period !== current || !current.isActive(SystemClock.elapsedRealtime())) return@task
            pendingActions = pendingActions.filterNot { it.operationId == attempt.pending.operationId } + attempt.pending
            attempt.record?.let { actionEvidence[it.operationId] = it }
            if (attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                lockWorkspace()
                showFailure(requireNotNull(attempt.outcome))
            } else {
                render()
                scheduleReconciliation(0)
                if (attempt.record?.state == PhoneActionState.COMPLETED) readTarget(interaction = false) else scheduleRefresh()
            }
        }
    }

    private fun manageQueueEntry(entry: PhoneQueueEntry, index: Int, count: Int, target: PhoneControlTarget, revision: Long) {
        if (!queueAvailable() || this.target != target || sessionPage?.queue?.revision != revision) return
        val actions = mutableListOf<String>().apply {
            add(getString(R.string.phone_queue_cancel))
            if (index > 0) add(getString(R.string.phone_queue_move_earlier))
            if (index + 1 < count) add(getString(R.string.phone_queue_move_later))
            add(getString(R.string.phone_queue_replace))
        }.toTypedArray()
        AlertDialog.Builder(this).setTitle(R.string.phone_queue_manage).setItems(actions) { _, which ->
            when (actions[which]) {
                getString(R.string.phone_queue_cancel) -> mutateQueue(5, target, revision, entry)
                getString(R.string.phone_queue_move_earlier) -> mutateQueue(6, target, revision, entry, index)
                getString(R.string.phone_queue_move_later) -> mutateQueue(6, target, revision, entry, index + 2)
                getString(R.string.phone_queue_replace) -> {
                    val receiver = period?.grant?.receiverIdentity ?: return@setItems
                    val existing = queueEdit
                    if (existing != null && (existing.receiver != receiver || existing.target != target || existing.entryId != entry.id)) {
                        showQueueEdit(existing)
                    } else {
                        val edit = existing ?: PhoneQueueEdit(receiver, target, entry.id, "").also { queueEdit = it }
                        showQueueEdit(edit) { text -> mutateQueue(7, target, revision, entry, text = text) }
                    }
                }
            }
        }.show()
    }

    private fun showQueueEdit(edit: PhoneQueueEdit, submit: ((String) -> Unit)? = null) {
        val input = EditText(this).apply {
            hint = getString(R.string.phone_queue_replace_hint)
            isSaveEnabled = false
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE
            filters = arrayOf(InputFilter.LengthFilter(4095))
            setText(edit.text)
            addTextChangedListener(object : TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
                override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
                override fun afterTextChanged(s: Editable?) {
                    if (!s.isNullOrEmpty()) edit.text = s.toString()
                }
            })
        }
        val builder = AlertDialog.Builder(this).setTitle(R.string.phone_queue_replace)
            .setMessage(R.string.phone_queue_temporary).setView(input)
            .setNegativeButton(R.string.phone_queue_discard) { _, _ -> if (queueEdit === edit) queueEdit = null }
            .setNeutralButton(R.string.phone_queue_keep, null)
        if (submit != null) builder.setPositiveButton(android.R.string.ok) { _, _ ->
            if (input.text.isNotEmpty()) submit(input.text.toString())
        }
        queueEditDialog = builder.create().apply {
            setOnDismissListener {
                queueEditDialog = null
                if (queueEdit === edit && edit.text.isEmpty()) queueEdit = null
                if (foreground && !isDestroyed && !isFinishing) render()
            }
            show()
        }
    }

    private fun sessionState(status: String): String {
        val state = when (status) {
            "starting" -> R.string.phone_state_starting
            "ready" -> R.string.phone_state_ready
            "admitting" -> R.string.phone_state_admitting
            "configuring" -> R.string.phone_state_configuring
            "preparing" -> R.string.phone_state_preparing
            "prompting" -> R.string.phone_state_prompting
            "running" -> R.string.phone_state_running
            "waiting_permission" -> R.string.phone_state_waiting_permission
            "cancelling" -> R.string.phone_state_cancelling
            else -> R.string.phone_state_error
        }
        return getString(state)
    }

    private fun deviceUsable(): Boolean = getSystemService(PowerManager::class.java).isInteractive &&
        !getSystemService(KeyguardManager::class.java).isDeviceLocked

    private fun showFailure(outcome: PhoneControlOutcome) {
        selectionProject = null
        selectionAgent = null
        if (outcome in setOf(PhoneControlOutcome.EXPIRED, PhoneControlOutcome.REVOKED,
                PhoneControlOutcome.UNAUTHENTICATED)) clearVoiceReview()
        if (outcome == PhoneControlOutcome.EXPIRED || outcome == PhoneControlOutcome.REVOKED || outcome == PhoneControlOutcome.UNAUTHENTICATED) {
            if (voiceRecorder != null) stopVoice(false)
            cancelVoicePreparation()
        }
        preparedPage = null
        runPage = null
        browsePage = null
        actionHistoryPage = null
        sessionPage = null
        questionCards.clear()
        planCards.clear()
        stopCard = null
        settingCard = null
        settingValues = emptyList()
        newerOmitted = false
        handler.removeCallbacks(refreshPoll)
        conversation.removeAllViews()
        if (outcome == PhoneControlOutcome.EXPIRED) {
            clearRunsForLock()
            clearPrepared()
            period?.lock()
            period = null
            resetReconciliation()
        }
        if (outcome == PhoneControlOutcome.REVOKED || outcome == PhoneControlOutcome.UNAUTHENTICATED) {
            clearDrafts()
            clearRunsForLock()
            clearPrepared()
            period?.lock()
            period = null
            resetReconciliation()
            currentStatus = PhoneControlStatus.Disabled
        }
        render(when (outcome) {
            PhoneControlOutcome.EXPIRED -> R.string.phone_expired
            PhoneControlOutcome.REVOKED -> R.string.phone_revoked
            PhoneControlOutcome.OUT_OF_SCOPE -> R.string.phone_out_of_scope
            PhoneControlOutcome.UNSUPPORTED -> R.string.phone_unsupported
            PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.MALFORMED -> R.string.phone_invalid
            PhoneControlOutcome.STALE_SUBJECT -> if (selectedSavedResult != null) R.string.phone_saved_unavailable
                else if (showingRuns) R.string.phone_run_stale else R.string.phone_stale
            PhoneControlOutcome.UNAVAILABLE -> if (selectedSavedResult != null) R.string.phone_saved_unavailable else R.string.phone_unavailable
        })
    }

    private fun lockWorkspace() {
        removeAttentionDrawListener()
        attentionRecordedPage = null
        attentionRecordedAnchor = null
        attentionRecordedStatus = null
        attentionRecordedAttempted = false
        attentionRecordedSeen = false
        generation.incrementAndGet()
        replacementFlight = null
        queueEdit = null
        queueEditDialog?.dismiss()
        queueEditDialog = null
        pendingNetworkAction = null
        pendingPreparation.getAndSet(null)?.value?.discard()
        pendingPeriod.getAndSet(null)?.value?.lock()
        pendingOfflinePreparation.getAndSet(null)?.value?.discard()
        pendingOfflinePeriod.getAndSet(null)?.value?.lock()
        preparedUnlock?.discard()
        preparedUnlock = null
        preparedOfflineUnlock?.discard()
        preparedOfflineUnlock = null
        cancellation?.cancel()
        cancellation = null
        period?.lock()
        period = null
        offlinePeriod?.lock()
        offlinePeriod = null
        clearDrafts()
        clearRunSession()
        showingOffline = false
        selectedOffline = null
        visibleOfflinePage = null
        selectedSource = null
        openedPages = emptyList()
        showingActionHistory = false
        actionHistoryPage = null
        clearRunsForLock()
        clearPrepared()
        resetReconciliation()
        sessionPage = null
        questionCards.clear()
        planCards.clear()
        stopCard = null
        answerNotice = null
        settingCard = null
        settingValues = emptyList()
        answerNoticeTarget = null
        newerOmitted = false
        historyChanged = false
        browsePage = null
        clearSelection()
        conversation.removeAllViews()
        conversation.visibility = if (foreground) View.VISIBLE else View.GONE
        handler.removeCallbacksAndMessages(null)
        busy = false
        render(R.string.phone_locked)
    }

    private fun takePreparation(token: Long): PreparedPhoneControlUnlock? {
        val pending = pendingPreparation.get() ?: return null
        return if (pending.token == token && pendingPreparation.compareAndSet(pending, null)) pending.value else null
    }

    private fun takePeriod(token: Long): PhoneControlPeriod? {
        val pending = pendingPeriod.get() ?: return null
        return if (pending.token == token && pendingPeriod.compareAndSet(pending, null)) pending.value else null
    }

    private fun scheduleExpiry() {
        handler.removeCallbacks(expiryCheck)
        val remaining = period?.remainingMs(SystemClock.elapsedRealtime()) ?: return
        if (remaining == 0L) {
            queueEdit = null
            queueEditDialog?.dismiss()
            queueEditDialog = null
            clearVoiceReview()
            if (voiceRecorder != null) stopVoice(false)
            cancelVoicePreparation()
            period?.lock()
            period = null
            resetReconciliation()
            handler.removeCallbacks(refreshPoll)
            handler.removeCallbacks(reconcilePoll)
            if (!showingOffline) {
                clearRunsForLock()
                clearPrepared()
                sessionPage = null
                openedPages = emptyList()
                conversation.removeAllViews()
                render(R.string.phone_expired)
            } else render()
            return
        }
        handler.postDelayed(expiryCheck, remaining)
    }

    private fun scheduleOfflineExpiry() {
        handler.removeCallbacks(offlineExpiryCheck)
        val remaining = offlinePeriod?.remainingMs(SystemClock.elapsedRealtime()) ?: return
        if (remaining == 0L) {
            lockOffline()
            return
        }
        handler.postDelayed(offlineExpiryCheck, remaining)
    }

    private fun lockOffline() {
        generation.incrementAndGet()
        offlinePeriod?.lock()
        offlinePeriod = null
        selectedOffline = null
        visibleOfflinePage = null
        if (showingOffline) {
            showingOffline = false
            conversation.removeAllViews()
        }
        handler.removeCallbacks(offlineExpiryCheck)
        busy = false
        render(R.string.phone_locked)
    }

    private fun scheduleRefresh() {
        handler.removeCallbacks(refreshPoll)
        if (foreground && period?.isActive(SystemClock.elapsedRealtime()) == true && (target != null || showingSelection)) {
            handler.postDelayed(refreshPoll, REFRESH_INTERVAL_MS)
        }
    }

    private fun schedulePinRefresh() {
        handler.removeCallbacks(pinRefresh)
        val now = SystemClock.elapsedRealtime()
        if (foreground && period?.isActive(now) == true && offlinePeriod?.isActive(now) == true) {
            handler.postDelayed(pinRefresh, PIN_REFRESH_INTERVAL_MS)
        }
    }

    /** Refresh one pin per tick without renewing either authority or its actual-open timestamp. */
    private fun refreshPinnedCopy() {
        val online = period ?: return
        val local = offlinePeriod ?: return
        if (!foreground || busy || !hasReceiverNetworkAccess(this)) {
            schedulePinRefresh()
            return
        }
        val pairing = PairingStore(applicationContext)
        val binding = pairing.binding() ?: return
        val token = generation.get()
        val index = pinRefreshIndex
        pinRefreshIndex = (pinRefreshIndex + 1) % PHONE_OFFLINE_SESSION_LIMIT
        networkExecutor.execute {
            val result = offlineResult {
                val key = local.key(SystemClock.elapsedRealtime())
                    ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                val mayContinue = {
                    foreground && active(token) && pairing.binding() == binding &&
                        online.isActive(SystemClock.elapsedRealtime()) && local.isActive(SystemClock.elapsedRealtime())
                }
                if (!mayContinue()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                val pins = offlineStore.list(online.grant.receiverIdentity, key).copies.filter { it.pinned }
                if (pins.isEmpty()) return@offlineResult PhoneControlResult.Value(null)
                val copy = pins[index % pins.size]
                val refresh = downloadPhoneOffline(offlineStore, copy.source, key, offlineBudget(), System.currentTimeMillis(),
                    false, mayContinue, {}) { cursor, revision, interaction ->
                    client.readSession(online, copy.source.target, SystemClock.elapsedRealtime(), before = cursor,
                        expectedRevision = revision, interaction = interaction, maySend = mayContinue)
                }
                PhoneControlResult.Value(copy.source to refresh)
            }
            runOnUiThread {
                if (foreground && period === online && offlinePeriod === local && !isDestroyed && !isFinishing) {
                    if (active(token)) {
                        val refreshed = (result as? PhoneControlResult.Value)?.value?.second
                        val failed = result is PhoneControlResult.Failure || refreshed is PhoneControlResult.Failure ||
                            refreshed is PhoneControlResult.Value &&
                            (refreshed.value.save != PhoneOfflineSave.SAVED || refreshed.value.interruption != null)
                        if (failed) render(R.string.phone_offline_incomplete)
                    }
                    schedulePinRefresh()
                }
            }
        }
    }

    private fun withNetwork(action: () -> Unit) {
        if (hasReceiverNetworkAccess(this)) {
            action()
        } else {
            pendingNetworkAction = action
            requestPermissions(arrayOf(Manifest.permission.ACCESS_LOCAL_NETWORK), LOCAL_NETWORK_REQUEST)
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == VOICE_MICROPHONE_REQUEST) {
            val pending = voicePermission
            voicePermission = null
            if (isDestroyed || isFinishing || !deviceUsable()) return
            if (pending == null || pending.source != draftSource || pending.online !== period || pending.local !== draftPeriod) return
            if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) requestVoiceRecording()
            else if (foreground) voiceStatus.setText(R.string.phone_voice_permission_denied)
            return
        }
        if (requestCode == LOCAL_NETWORK_REQUEST) {
            val action = pendingNetworkAction
            pendingNetworkAction = null
            if (action == null || isDestroyed || isFinishing || !deviceUsable()) return
            if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED && hasReceiverNetworkAccess(this)) action()
            else render(R.string.local_network_denied)
        }
    }

    companion object {
        internal const val ATTENTION = "dev.louiselm.capture.ATTENTION_TARGET"
        internal const val CONTROLLER_ID = "dev.louiselm.capture.CONTROLLER_ID"
        internal const val SUBJECT_ID = "dev.louiselm.capture.SUBJECT_ID"
        internal const val RUN_ID = "dev.louiselm.capture.RUN_ID"
        internal const val RESULT_ID = "dev.louiselm.capture.RESULT_ID"
        internal const val ATTENTION_DISMISS = "dev.louiselm.capture.ATTENTION_DISMISS"
        internal const val ATTENTION_GENERATION = "dev.louiselm.capture.ATTENTION_GENERATION"
        internal const val ATTENTION_OPERATION_ID = "dev.louiselm.capture.ATTENTION_OPERATION_ID"
        internal const val ATTENTION_RECORDED = "dev.louiselm.capture.ATTENTION_RECORDED"
        private const val LOCAL_NETWORK_REQUEST = 1
        private const val VOICE_MICROPHONE_REQUEST = 2
        private const val HISTORY_WINDOW = 500
        private const val REFRESH_INTERVAL_MS = 5_000L
        private const val PIN_REFRESH_INTERVAL_MS = 10_000L
        private const val RECONCILE_INTERVAL_MS = 10_000L
        private const val SETTING_RECONCILE_INTERVAL_MS = 500L
        private const val RECONCILE_BATCH = 4
        private const val MAX_DRAFTS = 128
        private const val DRAFT_CONTEXT_PAGE_SIZE = 8
        private const val MEBIBYTE = 1024L * 1024
    }
}

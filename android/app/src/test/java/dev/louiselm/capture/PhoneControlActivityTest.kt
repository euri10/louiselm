package dev.louiselm.capture

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.app.Application
import android.app.KeyguardManager
import android.app.NotificationManager
import android.content.ClipboardManager
import android.content.Intent
import android.content.DialogInterface
import android.content.res.Configuration
import android.graphics.Rect
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.LayerDrawable
import android.graphics.drawable.RippleDrawable
import android.os.Bundle
import android.os.CancellationSignal
import android.os.Looper
import android.os.Parcel
import android.os.PowerManager
import android.os.SystemClock
import android.text.Spanned
import android.text.style.ForegroundColorSpan
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.view.accessibility.AccessibilityManager
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.ImageButton
import android.widget.RadioButton
import android.widget.ScrollView
import android.widget.TextView
import androidx.core.graphics.ColorUtils
import androidx.core.graphics.Insets
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.widget.doAfterTextChanged
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.security.MessageDigest
import java.security.Signature
import java.time.Duration
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.TimeUnit
import javax.crypto.spec.SecretKeySpec
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.shadows.ShadowAlertDialog
import org.robolectric.shadows.ShadowChoreographer
import org.robolectric.shadows.ShadowSystemClock
import org.robolectric.android.controller.ActivityController
import org.robolectric.android.util.concurrent.PausedExecutorService
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.annotation.LooperMode
import org.robolectric.util.ReflectionHelpers

internal object PhoneScreenFixture {
    var grant = PhoneControlGrant("11".repeat(16), 1, "aa".repeat(32), "22".repeat(32), "33".repeat(32), TEST_PHONE_READ_KEY_HASH)
    val key = phoneControlWorkingKey()
    val offlineMaterial = ByteArray(32) { 7 }
    var status: PhoneControlStatus = PhoneControlStatus.Disabled
    var prompt: ((Signature?) -> Unit)? = null
    var error: ((Boolean) -> Unit)? = null
    var sends = 0
    var promptCancelled = false
    var prompts = 0
    var endReason: EnrollmentEnd? = null
    var enrollmentFailure: PhoneControlOutcome? = null
    var offerLifetimeMs = 120_000L
    var enrollments = 0
    var loseEnrollmentReply = false
    var lastPeriod: PhoneControlPeriod? = null
    var lastActPeriod: PhoneControlPeriod? = null
    var reads = 0
    var lastTarget: PhoneControlTarget? = null
    val sessionReadTargets = mutableListOf<Triple<PhoneControlTarget, Int, Boolean>>()
    val unavailableReadTargets = mutableSetOf<PhoneControlTarget>()
    var editorState = PhoneEditorState.RUNNING
    var listFailure: PhoneControlOutcome? = null
    val discovery = mutableListOf<Boolean>()
    var pageSize = 50
    var unchecked = false
    var hiddenCount = 0
    var sessionRows = emptyList<PhoneControlSessionSummary>()
    var controllerId = "aa".repeat(16)
    var anotherWindow = false
    var otherRows = emptyList<PhoneControlSessionSummary>()
    var selectionLimit = 50
    var selectionProjects = emptyList<PhoneSelectionProject>()
    var selectionAgents = emptyList<String>()
    val selectionInteractions = mutableListOf<Boolean>()
    var staleRead = false
    var historyFailure: PhoneControlOutcome? = null
    var actionHistoryReads = 0
    var moreActionHistory = false
    var replacementCancellationHistory = false
    val actionHistoryCursors = mutableListOf<String?>()
    var revision = 1L
    var liveSettings = PhoneSessionSettings()
    var exchangeUser: PhoneControlEntry.Message? = null
    var latest = listOf<PhoneControlEntry>(PhoneControlEntry.Message(1, "assistant", "private session text", false))
    var currentInteractions: PhoneCurrentInteractions? = null
    var facts: PhoneControlReply.SessionPage? = null
    var permission: PhoneCurrentPermission? = null
    var failure: String? = null
    var failureResetsAt: Long? = null
    var answerSeq: Long? = null
    var unreadTurn = "ab".repeat(16)
    var operateSessions = true
    var loseReceipt = false
    val receipts = mutableListOf<PhoneControlReply.SessionPage>()
    var sessionStatus = "ready"
    var sessionQueue: PhoneSessionQueue? = null
    var stopTurnId: String? = null
    var stoppedTurnId: String? = null
    var stopCalls = 0
    var queueCalls = 0
    var queueRevision: Long? = null
    var queueOnMain = false
    var queueFailure: PhoneControlOutcome? = null
    var stopOnMain = false
    var replacementCalls = 0
    var replacementDispatches = 0
    var replacementText: String? = null
    var replacementOriginalTurn: String? = null
    var replacementTarget: Triple<String, String, String>? = null
    var replacementDestination: PhoneControlTarget? = null
    var replacementOperationId = "13".repeat(16)
    var loseReplacementReply = false
    var sendSupported: Boolean? = null
    var older = emptyList<PhoneControlEntry>()
    var latestSource = PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false)
    var olderSource = latestSource
    var nextBefore = 0L
    var olderNextBefore = 0L
    var staleOlder = false
    var olderOutcome: PhoneControlOutcome? = null
    val readRequests = mutableListOf<Triple<Long, Long, Boolean>>()
    var clearedAlerts = emptyMap<WakeReference, PhoneControlTarget>()
    var duringCheck: () -> Unit = {}
    var notificationBatch: PhoneControlResult<List<WakeReference>> =
        PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
    var pairingBinding: String? = "fixture"
    var returnSendRecord = false
    var sendCalls = 0
    var answerCalls = 0
    var answered: Pair<Long, Int>? = null
    var reviewedPlan: Pair<Long, String>? = null
    var answerOnMain = false
    var answerOutcome = PhoneControlOutcome.UNAVAILABLE
    var sentText: String? = null
    var sendOutcome = PhoneControlOutcome.UNSUPPORTED
    var sendFailure: PhoneControlOutcome? = null
    var evidenceState: PhoneActionState? = null
    val evidenceStates = mutableMapOf<String, PhoneActionState>()
    val previouslyDispatched = mutableSetOf<String>()
    val evidenceUpdatedAt = mutableMapOf<String, Long>()
    var onEvidenceRead: (() -> Unit)? = null
    var evidenceReads = 0
    var evidenceReadOnMain = false
    val evidenceOperationIds = mutableListOf<String>()
    val evidenceRequests = mutableListOf<Pair<PendingPhoneAction, Boolean>>()
    val evidenceFailures = mutableMapOf<String, PhoneControlOutcome>()
    var dismissed = 1L
    var dismissalFailure: PhoneControlOutcome? = null
    val attentionDismissals = mutableListOf<Pair<Long, String?>>()
    val attentionRecordedReads = mutableListOf<Long>()
    val attentionSeen = mutableListOf<Pair<Long, List<PhoneRecordedAttention>>>()
    val recordedAttention = PhoneRecordedAttention("11111111-2222-4333-8444-555555555555",
        "8ffc0e0c-2d0b-41c2-acc5-3adb34f2efce", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
        "codex", "02".repeat(32), "The recorded answer.")
    fun reset() {
        grant = PhoneControlGrant("11".repeat(16), 1, "aa".repeat(32), "22".repeat(32), "33".repeat(32), TEST_PHONE_READ_KEY_HASH)
        promptCancelled = false
        status = PhoneControlStatus.Disabled; prompt = null; error = null; sends = 0; prompts = 0
        editorState = PhoneEditorState.RUNNING; listFailure = null; discovery.clear(); pageSize = 50
        endReason = null; enrollmentFailure = null; enrollments = 0; offerLifetimeMs = 120_000L
        loseEnrollmentReply = false; lastPeriod = null; lastActPeriod = null; reads = 0; lastTarget = null; sessionRows = emptyList(); unchecked = false; hiddenCount = 0; staleRead = false; pairingBinding = "fixture"
        facts = null; permission = null; failure = null; failureResetsAt = null; answerSeq = null
        unreadTurn = "ab".repeat(16); operateSessions = true; loseReceipt = false; receipts.clear()
        sessionReadTargets.clear(); unavailableReadTargets.clear()
        controllerId = "aa".repeat(16)
        anotherWindow = false
        otherRows = emptyList()
        selectionLimit = 50
        selectionProjects = emptyList(); selectionAgents = emptyList()
        selectionInteractions.clear()
        returnSendRecord = false
        sendCalls = 0; answerCalls = 0; answered = null; reviewedPlan = null; answerOnMain = false; answerOutcome = PhoneControlOutcome.UNAVAILABLE
        sentText = null; sendOutcome = PhoneControlOutcome.UNSUPPORTED; sendFailure = null; evidenceState = null; evidenceReads = 0; evidenceReadOnMain = false
        evidenceOperationIds.clear(); evidenceRequests.clear(); evidenceFailures.clear()
        evidenceStates.clear(); evidenceUpdatedAt.clear(); previouslyDispatched.clear()
        clearedAlerts = emptyMap(); duringCheck = {}
        notificationBatch = PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        historyFailure = null; attentionDismissals.clear()
        dismissed = 1L
        dismissalFailure = null
        attentionRecordedReads.clear(); attentionSeen.clear()
        actionHistoryReads = 0; moreActionHistory = false; replacementCancellationHistory = false; actionHistoryCursors.clear()
        exchangeUser = null
        revision = 1; liveSettings = PhoneSessionSettings(); latest = listOf(PhoneControlEntry.Message(1, "assistant", "private session text", false))
        currentInteractions = null; sessionStatus = "ready"; sessionQueue = null; stopTurnId = null; stoppedTurnId = null; stopCalls = 0; stopOnMain = false; sendSupported = null
        queueCalls = 0; queueRevision = null; queueOnMain = false; queueFailure = null
        replacementCalls = 0; replacementDispatches = 0; replacementText = null; replacementTarget = null; replacementOriginalTurn = null
        replacementDestination = null; replacementOperationId = "13".repeat(16); loseReplacementReply = false
        older = emptyList(); nextBefore = 0; olderNextBefore = 0; staleOlder = false; olderOutcome = null; readRequests.clear()
        latestSource = PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false); olderSource = latestSource
    }
}

@Implements(PairingStore::class, isInAndroidSdk = false)
class PhoneScreenPairingFixture {
    @Implementation
    fun binding(): String? = PhoneScreenFixture.pairingBinding

    @Implementation(methodName = "load")
    internal fun load() = PairingConfig("https://example.invalid", PhoneScreenFixture.grant.receiverIdentity, "device", "credential")
}

@Implements(PhoneControlClient::class, isInAndroidSdk = false)
class PhoneScreenClientFixture {
    @Implementation(methodName = "notificationReferences")
    internal fun notificationReferences(generation: Long): PhoneControlResult<List<WakeReference>> {
        assertEquals(42L, generation)
        return PhoneScreenFixture.notificationBatch
    }

    @Implementation(methodName = "checkNotifications")
    internal fun checkNotifications(period: PhoneControlPeriod, references: List<String>, now: Long,
        maySend: () -> Boolean): PhoneControlResult<Map<WakeReference, PhoneControlTarget>> {
        assertFalse(Looper.getMainLooper().isCurrentThread)
        assertTrue(period.readOnly && maySend() && period.isActive(now))
        PhoneScreenFixture.duringCheck()
        return PhoneControlResult.Value(PhoneScreenFixture.clearedAlerts.filterKeys { it.reference in references })
    }

    @Implementation(methodName = "resolveNotification")
    internal fun resolveNotification(period: PhoneControlPeriod, reference: String, generation: Long, now: Long,
        maySend: () -> Boolean): PhoneControlResult<PhoneControlTarget> {
        assertTrue(period.readOnly)
        assertTrue(maySend() && period.isActive(now))
        assertEquals(42L, generation)
        assertEquals("12".repeat(16), reference)
        return PhoneControlResult.Value(PhoneControlTarget("ab".repeat(16), "cd".repeat(16)))
    }

    @Implementation(methodName = "readRecordedAttention")
    internal fun readRecordedAttention(period: PhoneControlPeriod, generation: Long, now: Long,
        maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.AttentionRecorded> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.attentionRecordedReads += generation
        return PhoneControlResult.Value(PhoneControlReply.AttentionRecorded("88".repeat(16), generation,
            listOf(PhoneScreenFixture.recordedAttention)))
    }

    @Implementation(methodName = "markRecordedAttentionSeen")
    internal fun markRecordedAttentionSeen(period: PhoneControlPeriod, generation: Long, items: List<PhoneRecordedAttention>,
        now: Long, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.AttentionSeen> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.attentionSeen += generation to items
        return PhoneControlResult.Value(PhoneControlReply.AttentionSeen("88".repeat(16), generation + 1, items.size.toLong()))
    }
    @Implementation(methodName = "dismissStoppedAttention")
    internal fun dismissStoppedAttention(period: PhoneControlPeriod, generation: Long, operationId: String?, now: Long,
        maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.AttentionDismissed> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.attentionDismissals += generation to operationId
        PhoneScreenFixture.dismissalFailure?.let { return PhoneControlResult.Failure(it) }
        val count = PhoneScreenFixture.dismissed
        return PhoneControlResult.Value(PhoneControlReply.AttentionDismissed("88".repeat(16), generation + minOf(count, 1L), count))
    }
    @Implementation(methodName = "status")
    internal fun status(): PhoneControlResult<PhoneControlStatus> = PhoneControlResult.Value(PhoneScreenFixture.status)

    @Implementation(methodName = "enroll")
    internal fun enroll(maySend: () -> Boolean): PhoneControlResult<PhoneControlPending> {
        if (!maySend()) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.enrollments++
        val pending = PhoneControlPending("44".repeat(16), "00123456", "aa".repeat(32), "22".repeat(32), "33".repeat(32), TEST_PHONE_READ_KEY_HASH, System.currentTimeMillis() + PhoneScreenFixture.offerLifetimeMs)
        PhoneScreenFixture.status = PhoneControlStatus.Pending(pending.copy(matchingCode = null))
        if (PhoneScreenFixture.loseEnrollmentReply) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        return PhoneControlResult.Value(pending)
    }

    @Implementation(methodName = "checkEnrollment")
    internal fun checkEnrollment(maySend: () -> Boolean): PhoneControlResult<PhoneControlStatus> {
        if (!maySend()) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.enrollmentFailure?.let { return PhoneControlResult.Failure(it) }
        PhoneScreenFixture.endReason?.let { return PhoneControlResult.Value(PhoneControlStatus.Ended(it)) }
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        return PhoneControlResult.Value(PhoneScreenFixture.status)
    }

    @Implementation(methodName = "openRead")
    internal fun openRead(maySend: () -> Boolean): PhoneControlResult<PhoneControlPeriod> {
        if (!maySend()) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val period = PhoneControlPeriod(PhoneScreenFixture.grant, "66".repeat(16), PhoneScreenFixture.key.private,
            SystemClock.elapsedRealtime(), false, readOnly = true)
        PhoneScreenFixture.lastPeriod = period
        return PhoneControlResult.Value(period)
    }

    @Implementation(methodName = "endAct")
    internal fun endAct(grant: PhoneControlGrant, periodId: String): PhoneControlResult<Unit> {
        assertEquals(PhoneScreenFixture.grant, grant)
        assertEquals(PhoneScreenFixture.lastActPeriod?.periodId, periodId)
        return PhoneControlResult.Value(Unit)
    }

    @Implementation(methodName = "prepareUnlock")
    internal fun prepareUnlock(maySend: () -> Boolean): PhoneControlResult<PreparedPhoneControlUnlock> {
        if (!maySend()) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val grant = PhoneScreenFixture.grant
        val proof = PhoneControlProof(grant.grantId, 1, grant.keyHash, grant.receiverIdentity,
            "55".repeat(16), "66".repeat(32), phoneControlHex(phoneControlPublicKey(PhoneScreenFixture.key.public)))
        val signature = AuthGatedSignature().apply { initSign(PhoneScreenFixture.key.private) }
        return PhoneControlResult.Value(PreparedPhoneControlUnlock(grant, proof, PhoneScreenFixture.key, signature))
    }

    @Implementation(methodName = "finishUnlock")
    internal fun finishUnlock(
        prepared: PreparedPhoneControlUnlock, signature: ByteArray, startedAtMs: Long, maySend: () -> Boolean,
    ): PhoneControlResult<PhoneControlPeriod> {
        if (!maySend()) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        assertTrue(Signature.getInstance("SHA256withECDSA").run {
            initVerify(PhoneScreenFixture.key.public)
            update(prepared.proof.transcript())
            verify(signature)
        })
        PhoneScreenFixture.sends++
        val key = prepared.takeWorkingKey() ?: return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val period = PhoneControlPeriod(prepared.grant, "77".repeat(16), key, startedAtMs, PhoneScreenFixture.sendSupported)
        PhoneScreenFixture.lastActPeriod = period
        return PhoneControlResult.Value(period)
    }

    @Implementation(methodName = "markAnswerSeen")
    internal fun markAnswerSeen(period: PhoneControlPeriod, page: PhoneControlReply.SessionPage, now: Long,
        maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.AnswerSeen> {
        assertFalse(Looper.getMainLooper().isCurrentThread)
        assertTrue(period.readOnly)
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.receipts += page
        if (PhoneScreenFixture.loseReceipt) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        return PhoneControlResult.Value(PhoneControlReply.AnswerSeen(page.controllerId, page.subjectId,
            "12".repeat(16), requireNotNull(page.unreadTurnId), page.revision + 1))
    }

    @Implementation(methodName = "readSession")
    internal fun readSession(period: PhoneControlPeriod, target: PhoneControlTarget, now: Long, before: Long,
        limit: Int, expectedRevision: Long, interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.SessionPage> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.reads++
        PhoneScreenFixture.lastTarget = target
        PhoneScreenFixture.sessionReadTargets.add(Triple(target, limit, interaction))
        if (target in PhoneScreenFixture.unavailableReadTargets) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        if (PhoneScreenFixture.staleRead) return PhoneControlResult.Failure(PhoneControlOutcome.STALE_SUBJECT)
        PhoneScreenFixture.readRequests += Triple(before, expectedRevision, interaction)
        if (before != 0L && PhoneScreenFixture.staleOlder) return PhoneControlResult.Failure(PhoneControlOutcome.STALE_SUBJECT)
        if (before != 0L && PhoneScreenFixture.olderOutcome != null) return PhoneControlResult.Failure(requireNotNull(PhoneScreenFixture.olderOutcome))
        val source = if (before == 0L) PhoneScreenFixture.latestSource else PhoneScreenFixture.olderSource
        val complete = source.replay == "not_applicable" && source.redaction == "unknown" && !source.missing && !source.truncated
        val operationId = PhoneScreenFixture.reads.toString(16).padStart(32, '0')
        return PhoneControlResult.Value(PhoneControlReply.SessionPage(target.controllerId, target.subjectId, operationId,
            PhoneScreenFixture.revision, PhoneScreenFixture.sessionStatus, if (before == 0L) PhoneScreenFixture.latest else PhoneScreenFixture.older,
            if (before == 0L) PhoneScreenFixture.nextBefore else PhoneScreenFixture.olderNextBefore, complete, source,
            settings = PhoneScreenFixture.liveSettings, currentInteractions = PhoneScreenFixture.currentInteractions, queue = PhoneScreenFixture.sessionQueue,
            stopTurnId = PhoneScreenFixture.stopTurnId, operateSessions = PhoneScreenFixture.operateSessions,
            context = PhoneScreenFixture.facts?.context, limits = PhoneScreenFixture.facts?.limits,
            projectPath = PhoneScreenFixture.facts?.projectPath,
            currentPermission = PhoneScreenFixture.permission, failure = PhoneScreenFixture.failure,
            failureResetsAt = PhoneScreenFixture.failureResetsAt,
            unreadTurnId = PhoneScreenFixture.answerSeq?.let { PhoneScreenFixture.unreadTurn },
            exchangeUser = PhoneScreenFixture.exchangeUser.takeIf { before == 0L },
            answerSeq = PhoneScreenFixture.answerSeq.takeIf { before == 0L }))
    }

    @Implementation(methodName = "listControllers")
    internal fun listControllers(period: PhoneControlPeriod, now: Long, after: String?, limit: Int,
        interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.ControllerList> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.discovery.add(interaction)
        val state = PhoneScreenFixture.editorState
        val ids = if (state != PhoneEditorState.RUNNING) emptyList()
            else if (PhoneScreenFixture.anotherWindow) listOf(PhoneScreenFixture.controllerId, "bb".repeat(16))
            else listOf(PhoneScreenFixture.controllerId)
        return PhoneControlResult.Value(PhoneControlReply.ControllerList("88".repeat(16), ids, "", state, "ab".repeat(16)))
    }

    @Implementation(methodName = "listSessions")
    internal fun listSessions(period: PhoneControlPeriod, now: Long, controllerId: String, after: String?, limit: Int,
        interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.SessionList> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.discovery.add(interaction)
        PhoneScreenFixture.listFailure?.let { return PhoneControlResult.Failure(it, transportFailure = it == PhoneControlOutcome.UNAVAILABLE) }
        val editor = if (PhoneScreenFixture.anotherWindow && controllerId != PhoneScreenFixture.controllerId)
            PhoneScreenFixture.otherRows else PhoneScreenFixture.sessionRows
        val remaining = editor.filter { after == null || it.subjectId > after }
        val rows = remaining.take(minOf(limit, PhoneScreenFixture.pageSize))
        val next = if (remaining.size > rows.size) rows.last().subjectId else ""
        return PhoneControlResult.Value(PhoneControlReply.SessionList(controllerId, "88".repeat(16), rows, next, 1, PhoneScreenFixture.unchecked, PhoneScreenFixture.hiddenCount))
    }

    @Implementation(methodName = "listSelection")
    internal fun listSelection(period: PhoneControlPeriod, now: Long, controllerId: String, after: String?, limit: Int,
        interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.SelectionList> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.selectionInteractions += interaction
        if (controllerId != PhoneScreenFixture.controllerId && !PhoneScreenFixture.anotherWindow) return PhoneControlResult.Failure(PhoneControlOutcome.STALE_SUBJECT)
        val remaining = PhoneScreenFixture.selectionProjects.filter { after == null || it.id > after }
        val rows = remaining.take(minOf(limit, PhoneScreenFixture.selectionLimit))
        val next = if (remaining.size > rows.size) rows.last().id else ""
        return PhoneControlResult.Value(PhoneControlReply.SelectionList(controllerId, "88".repeat(16),
            PhoneScreenFixture.selectionAgents, rows, next, PhoneScreenFixture.operateSessions))
    }

    @Implementation(methodName = "createSession")
    internal fun createSession(period: PhoneControlPeriod, controller: String, project: String, agent: String,
        store: PendingPhoneActionStore, now: Long, maySend: () -> Boolean): PhoneControlResult<PhoneActionAttempt> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, controller, "bb".repeat(16), phoneControlCreatePayload(project, agent),
            "98".repeat(16), 0, true, 51)
        assertEquals(PendingReservation.NEW, store.reserve(request))
        val pending = store.pending().single()
        val record = readActionHistory(period, pending, now, maySend)
        return PhoneControlResult.Value(PhoneActionAttempt(pending, null, (record as? PhoneControlResult.Value)?.value))
    }

    @Implementation(methodName = "readActionHistoryPage")
    internal fun readActionHistoryPage(period: PhoneControlPeriod, now: Long, after: String?, limit: Int,
        maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.ActionHistoryPage> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.historyFailure?.let { return PhoneControlResult.Failure(it) }
        PhoneScreenFixture.actionHistoryReads++
        PhoneScreenFixture.actionHistoryCursors += after
        val original = PhoneActionRecord((if (after == null) "12" else "34").repeat(16), "aa".repeat(32), "ab".repeat(16), "cd".repeat(16),
            3, "23".repeat(32), "34".repeat(16), 1, "77".repeat(16), 2, 100, 101, PhoneActionState.UNKNOWN, "", "", "", "")
        val record = if (PhoneScreenFixture.replacementCancellationHistory) original.copy(
            action = 10, state = PhoneActionState.COMPLETED, evidence = "56".repeat(32),
            acceptedEvidence = "78".repeat(32), completedEvidence = "56".repeat(32),
            replacement = PhoneReplacementLink("9a".repeat(16), null, null),
        ) else original
        val next = if (after == null && PhoneScreenFixture.moreActionHistory) record.operationId else ""
        return PhoneControlResult.Value(PhoneControlReply.ActionHistoryPage("88".repeat(16), listOf(record), next))
    }

    @Implementation(methodName = "sendPrompt")
    internal fun sendPrompt(period: PhoneControlPeriod, target: PhoneControlTarget, revision: Long, text: String,
        store: PendingPhoneActionStore, now: Long, draft: PhoneSubmittedDraft?, maySend: () -> Boolean): PhoneControlResult<PhoneActionAttempt> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.sendFailure?.let { return PhoneControlResult.Failure(it) }
        val operationId = "%02x".format(0x99 + PhoneScreenFixture.sendCalls).repeat(16)
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, target.controllerId, target.subjectId, phoneControlSendPayload(text),
            operationId, revision, true, 3)
        assertEquals(PendingReservation.NEW, store.reserve(request, draft))
        PhoneScreenFixture.sendCalls++
        PhoneScreenFixture.sentText = text
        val pending = store.pending().single { it.operationId == operationId }
        if (PhoneScreenFixture.returnSendRecord) {
            val result = readActionHistory(period, pending, now, maySend)
            return PhoneControlResult.Value(PhoneActionAttempt(pending, null, (result as PhoneControlResult.Value).value))
        }
        return PhoneControlResult.Value(PhoneActionAttempt(pending, PhoneScreenFixture.sendOutcome))
    }

    @Implementation(methodName = "stopTurn")
    internal fun stopTurn(period: PhoneControlPeriod, target: PhoneControlTarget, revision: Long, turnId: String,
        store: PendingPhoneActionStore, now: Long, maySend: () -> Boolean): PhoneControlResult<PhoneActionAttempt> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, target.controllerId, target.subjectId, byteArrayOf(1) + phoneControlHex(turnId, 16),
            "97".repeat(16), revision, true, 9)
        assertEquals(PendingReservation.NEW, store.reserve(request))
        PhoneScreenFixture.stopOnMain = Looper.myLooper() == Looper.getMainLooper()
        PhoneScreenFixture.stopCalls++
        PhoneScreenFixture.stoppedTurnId = turnId
        return PhoneControlResult.Value(PhoneActionAttempt(store.pending().single(), PhoneControlOutcome.UNAVAILABLE))
    }

    @Implementation(methodName = "queueAction")
    internal fun queueAction(period: PhoneControlPeriod, target: PhoneControlTarget, revision: Long, action: Int,
        entry: String, position: Int, text: String, store: PendingPhoneActionStore, now: Long,
        textDrafts: List<PhoneSubmittedDraft>, maySend: () -> Boolean): PhoneControlResult<PhoneActionAttempt> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.queueFailure?.let { return PhoneControlResult.Failure(it) }
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, target.controllerId, target.subjectId, phoneControlQueuePayload(action, entry, position, text),
            "96".repeat(16), revision, true, action)
        assertEquals(PendingReservation.NEW, store.reserve(request, textDrafts = textDrafts))
        PhoneScreenFixture.queueCalls++
        PhoneScreenFixture.queueRevision = revision
        PhoneScreenFixture.queueOnMain = Looper.myLooper() == Looper.getMainLooper()
        return PhoneControlResult.Value(PhoneActionAttempt(store.pending().single { it.operationId == request.operationId }, PhoneControlOutcome.UNAVAILABLE))
    }

    @Implementation(methodName = "stopAndSend")
    internal fun stopAndSend(period: PhoneControlPeriod, target: PhoneControlTarget, revision: Long, turnId: String, text: String,
        store: PendingPhoneActionStore, now: Long, draft: PhoneSubmittedDraft?, maySend: () -> Boolean): PhoneControlResult<PhoneActionAttempt> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, target.controllerId, target.subjectId, phoneControlReplacementPayload(turnId, text),
            PhoneScreenFixture.replacementOperationId, revision, true, 10)
        assertEquals(PendingReservation.NEW, store.reserve(request, draft))
        PhoneScreenFixture.replacementCalls++
        PhoneScreenFixture.replacementText = text
        PhoneScreenFixture.replacementOriginalTurn = turnId
        val pending = store.pending().single { it.operationId == request.operationId }
        if (PhoneScreenFixture.loseReplacementReply) return PhoneControlResult.Value(PhoneActionAttempt(pending, PhoneControlOutcome.UNAVAILABLE))
        val record = PhoneActionRecord(pending.operationId, pending.receiverIdentity, pending.controllerId, pending.subjectId,
            10, pending.payloadHash, pending.grantId, pending.grantRevision, pending.periodId, pending.expectedRevision, 1, 2,
            PhoneActionState.ACCEPTED, "66".repeat(32), "66".repeat(32), "", "", PhoneReplacementLink(turnId, null, null))
        return PhoneControlResult.Value(PhoneActionAttempt(pending, null, record))
    }

    @Implementation(methodName = "dispatchReplacement")
    internal fun dispatchReplacement(period: PhoneControlPeriod, target: PhoneControlTarget, revision: Long, turnId: String,
        entryId: String, originalOperationId: String, store: PendingPhoneActionStore, now: Long,
        draft: PhoneSubmittedDraft?, maySend: () -> Boolean): PhoneControlResult<PhoneActionAttempt> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, target.controllerId, target.subjectId,
            phoneControlReplacementDispatchPayload(turnId, entryId, originalOperationId), "14".repeat(16), revision, false, 11)
        assertEquals(PendingReservation.NEW, store.reserve(request, draft))
        PhoneScreenFixture.replacementDispatches++
        PhoneScreenFixture.replacementTarget = Triple(turnId, entryId, originalOperationId)
        PhoneScreenFixture.replacementDestination = target
        return PhoneControlResult.Value(PhoneActionAttempt(store.pending().single { it.operationId == request.operationId }, PhoneControlOutcome.UNAVAILABLE))
    }

    @Implementation(methodName = "readActionHistory")
    internal fun readActionHistory(period: PhoneControlPeriod, pending: PendingPhoneAction, now: Long,
        maySend: () -> Boolean): PhoneControlResult<PhoneActionRecord> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.evidenceReads++
        PhoneScreenFixture.onEvidenceRead?.invoke()
        PhoneScreenFixture.evidenceReadOnMain = PhoneScreenFixture.evidenceReadOnMain || Looper.myLooper() == Looper.getMainLooper()
        PhoneScreenFixture.evidenceOperationIds.add(pending.operationId)
        PhoneScreenFixture.evidenceRequests += pending to period.readOnly
        PhoneScreenFixture.evidenceFailures[pending.operationId]?.let { return PhoneControlResult.Failure(it) }
        val state = PhoneScreenFixture.evidenceStates[pending.operationId] ?: PhoneScreenFixture.evidenceState
            ?: return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val replacement = when (pending.action) {
            10 -> PhoneReplacementLink(requireNotNull(PhoneScreenFixture.replacementOriginalTurn), null, null)
            11 -> requireNotNull(PhoneScreenFixture.replacementTarget).let { PhoneReplacementLink(it.first, it.second, it.third) }
            else -> null
        }
        val dispatched = pending.operationId in PhoneScreenFixture.previouslyDispatched ||
            pending.action != 10 && state in setOf(PhoneActionState.DISPATCHED, PhoneActionState.COMPLETED)
        return PhoneControlResult.Value(PhoneActionRecord(pending.operationId, pending.receiverIdentity, pending.controllerId,
            pending.subjectId, pending.action, pending.payloadHash, pending.grantId, pending.grantRevision, pending.periodId,
            pending.expectedRevision, 1, PhoneScreenFixture.evidenceUpdatedAt[pending.operationId] ?: 2, state,
            if (state in setOf(PhoneActionState.UNKNOWN, PhoneActionState.DETAILS_REMOVED)) "" else "66".repeat(32),
            if (state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.QUEUED) ||
                pending.action != 11 && (dispatched || state in setOf(PhoneActionState.COMPLETED, PhoneActionState.REMOVED)))
                "66".repeat(32) else "",
            if (dispatched) "66".repeat(32) else "",
            if (state == PhoneActionState.COMPLETED) "66".repeat(32) else "", replacement))
    }

    @Implementation(methodName = "answerQuestion")
    internal fun answerQuestion(period: PhoneControlPeriod, target: PhoneControlTarget, revision: Long, sequence: Long,
        option: Int, store: PendingPhoneActionStore, now: Long, maySend: () -> Boolean): PhoneControlResult<PhoneActionAttempt> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, target.controllerId, target.subjectId, phoneControlAnswerPayload(sequence, option),
            "98".repeat(16), revision, true, 4)
        assertEquals(PendingReservation.NEW, store.reserve(request))
        PhoneScreenFixture.answerOnMain = Looper.myLooper() == Looper.getMainLooper()
        PhoneScreenFixture.answerCalls++
        PhoneScreenFixture.answered = sequence to option
        return PhoneControlResult.Value(PhoneActionAttempt(store.pending().single(), PhoneScreenFixture.answerOutcome))
    }

    @Implementation(methodName = "answerInteraction")
    internal fun answerInteraction(period: PhoneControlPeriod, target: PhoneControlTarget, revision: Long, sequence: Long,
        response: JSONObject, store: PendingPhoneActionStore, now: Long, textDrafts: List<PhoneSubmittedDraft>,
        maySend: () -> Boolean): PhoneControlResult<PhoneActionAttempt> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, target.controllerId, target.subjectId, phoneControlInteractionPayload(sequence, response),
            "98".repeat(16), revision, true, 4)
        assertEquals(PendingReservation.NEW, store.reserve(request, textDrafts = textDrafts))
        PhoneScreenFixture.answerCalls++
        PhoneScreenFixture.answerOnMain = Looper.myLooper() == Looper.getMainLooper()
        PhoneScreenFixture.reviewedPlan = sequence to response.toString()
        val selections = response.optJSONArray("selections")
        if (selections?.length() == 1) {
            val options = selections.getJSONObject(0).getJSONArray("options")
            if (options.length() == 1) PhoneScreenFixture.answered = sequence to options.getInt(0)
        }
        return PhoneControlResult.Value(PhoneActionAttempt(store.pending().single(), PhoneScreenFixture.answerOutcome))
    }
}

@Implements(PhoneControlAuthenticator::class, isInAndroidSdk = false)
class PhoneScreenAuthenticatorFixture {
    @Implementation
    fun start(signing: Signature, success: (Signature?) -> Unit, error: (Boolean) -> Unit): CancellationSignal {
        PhoneScreenFixture.prompts++
        PhoneScreenFixture.prompt = { (signing as AuthGatedSignature).authenticated = true; success(signing) }
        PhoneScreenFixture.error = error
        return CancellationSignal().apply { setOnCancelListener { PhoneScreenFixture.promptCancelled = true } }
    }
}

@Implements(PhoneLocalKeyStore::class, isInAndroidSdk = false)
class PhoneScreenLocalKeyFixture {
    @Implementation(methodName = "open")
    internal fun open(): PhoneLocalKey = PhoneLocalKey(RuntimeEnvironment.getApplication(), PhoneScreenFixture.offlineMaterial)
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30, 34], shadows = [PhoneScreenClientFixture::class, PhoneScreenAuthenticatorFixture::class, PhoneScreenPairingFixture::class,
    PhoneScreenLocalKeyFixture::class],
    instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneControlActivityTest {
    private lateinit var controller: ActivityController<PhoneControlActivity>
    private lateinit var activity: PhoneControlActivity
    private lateinit var executor: PausedExecutorService
    private lateinit var removals: PausedExecutorService
    private lateinit var receipts: PausedExecutorService

    private fun controlReceipts(owner: PhoneControlActivity) {
        owner.receiptExecutor.shutdown()
        receipts = PausedExecutorService()
        ReflectionHelpers.setField(owner, "receiptExecutor", receipts)
    }

    private fun finishReceipts() {
        runBackground(receipts)
        shadowOf(Looper.getMainLooper()).idle()
    }

    @Before
    fun setup() {
        PhoneScreenFixture.reset()
        // The merged manifest declares this signature permission; Robolectric 30 does not grant it.
        val application = RuntimeEnvironment.getApplication()
        shadowOf(application).grantPermissions("${application.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        shadowOf(RuntimeEnvironment.getApplication().getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        shadowOf(RuntimeEnvironment.getApplication().getSystemService(PowerManager::class.java)).turnScreenOn(true)
        create()
    }

    private fun create(intent: Intent? = null) {
        controller = if (intent == null) Robolectric.buildActivity(PhoneControlActivity::class.java)
            else Robolectric.buildActivity(PhoneControlActivity::class.java, intent)
        activity = controller.get()
        controlReceipts(activity)
        activity.removalExecutor.shutdown()
        removals = PausedExecutorService()
        ReflectionHelpers.setField(activity, "removalExecutor", removals)
        ReflectionHelpers.getField<ExecutorService>(activity, "networkExecutor").shutdown()
        executor = PausedExecutorService()
        ReflectionHelpers.setField(activity, "networkExecutor", executor)
        controller.setup()
        drain()
    }

    @After
    fun close() {
        if (!activity.isDestroyed) controller.close()
        runBackground(removals)
        executor.runAll()
        shadowOf(Looper.getMainLooper()).idle()
        executor.shutdownNow()
    }

    private fun drain() { runBackground(removals); executor.runAll(); shadowOf(Looper.getMainLooper()).idle() }
    private fun runBackground(worker: PausedExecutorService = executor) {
        var failure: Throwable? = null
        val thread = Thread { try { worker.runAll() } catch (error: Throwable) { failure = error } }
        thread.start()
        thread.join()
        failure?.let { throw AssertionError(it) }
    }
    private fun drainBackground() {
        runBackground(removals)
        runBackground()
        shadowOf(Looper.getMainLooper()).idle()
    }
    private fun openFixtureAccess(act: Boolean = true) {
        val power = shadowOf(activity.getSystemService(PowerManager::class.java))
        if (!activity.deviceUsable()) power.turnScreenOn(true)
        repeat(8) { drainBackground() }
        if (activity.authority.period == null) {
            activity.authority.openReadIfNeeded()
            repeat(8) { drainBackground() }
        }
        if (act && activity.authority.actPeriod == null) {
            beginFixtureAct()
            requireNotNull(PhoneScreenFixture.prompt).invoke(null)
            repeat(6) { drainBackground() }
        }
    }

    private fun beginFixtureAct() {
        openFixtureAccess(act = false)
        activity.authority.withAct(requireNotNull(activity.authority.period)) {}
        drainBackground()
    }

    private fun screenOff() {
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(false)
        shadowOf(Looper.getMainLooper()).idle()
    }
    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(views(view.getChildAt(index)))
    }
    private fun button(id: Int) = views(activity.window.decorView).filterIsInstance<Button>()
        .single { it.text.toString() == activity.getString(id) }
    private fun buttonText(text: String) = views(activity.window.decorView).filterIsInstance<Button>()
        .single { it.text.toString() == text }
    private fun shownButtonText(text: String) = views(activity.window.decorView).filterIsInstance<Button>()
        .single { it.isShown && it.text.toString() == text }
    private fun openWorkspaceTool(text: String) {
        val tool = buttonText(text)
        activity.returnHomeIfNeeded { repeat(4) { drainBackground() } }
        if (!tool.isShown) button(R.string.phone_tools_more).performClick()
        if (text == activity.getString(R.string.phone_action_history)) button(R.string.home_settings).performClick()
        assertTrue(tool.isShown)
        tool.performClick()
    }
    private fun hasText(id: Int) = views(activity.window.decorView).filterIsInstance<TextView>()
        .any { it.text.toString() == activity.getString(id) }

    private fun visibleText(text: String) = views(activity.window.decorView).filterIsInstance<TextView>()
        .any { it.isShown && it.text.toString() == text }

    private fun shownText(text: String) = views(activity.window.decorView).filterIsInstance<TextView>()
        .single { it.isShown && it.text.toString() == text }

    private fun agentMessage(value: String) = views(activity.conversation).filterIsInstance<TextView>().filter {
        it.isShown && it.text.toString() == value && it.contentDescription == activity.getString(R.string.phone_agent_message, value)
    }

    private fun visibleLabels(root: View): List<String> = views(root).filterIsInstance<TextView>()
        .filter { it.isShown }.map { it.text.toString() }.filter { it.isNotBlank() }.toList()

    private fun assertWordBudget(labels: List<String>, maxWords: Int) {
        val words = labels.sumOf { it.trim().split(Regex("\\s+")).size }
        assertTrue("Expected at most $maxWords words, found $words in $labels", words <= maxWords)
    }

    private fun openSendDetails(root: View): Button {
        val toggle = views(root).filterIsInstance<Button>().single { it.isShown && it.text.toString() == "Details" }
        assertTrue(toggle.isClickable)
        assertEquals("Collapsed", toggle.stateDescription.toString())
        toggle.performClick()
        assertEquals("Expanded", toggle.stateDescription.toString())
        return toggle
    }

    private fun openBusySendReview(): AlertDialog {
        val send = button(R.string.phone_send)
        assertTrue(send.isEnabled)
        send.performClick()
        val dialog = requireNotNull(ShadowAlertDialog.getLatestAlertDialog()) { "Busy Send must open a review" }
        assertTrue(dialog.isShowing)
        assertTrue(requireNotNull(dialog.window).attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        val primary = views(activity.window.decorView).filterIsInstance<Button>().filter { it.isShown }.map { it.text.toString() }.toList()
        assertFalse("The composer must not offer a second primary Send", primary.any { it == "Stop and send" || it == "Stop current work and do this next" })
        return dialog
    }

    private fun sendChoice(dialog: AlertDialog, label: String): Button =
        views(requireNotNull(dialog.window).decorView).filterIsInstance<Button>()
            .single { it.isShown && it.text.toString() == label }

    private fun sendChoiceLine(dialog: AlertDialog, choice: Button): TextView {
        val ordered = views(requireNotNull(dialog.window).decorView).filter { it.isShown }.toList()
        return ordered[ordered.indexOf(choice) - 1] as TextView
    }

    private fun assertChoiceReason(dialog: AlertDialog, choice: Button, reason: String) {
        assertFalse(choice.isEnabled)
        assertFalse(choice.createAccessibilityNodeInfo().isEnabled)
        val explanation = sendChoiceLine(dialog, choice).createAccessibilityNodeInfo().text.toString()
        assertTrue(explanation, explanation.contains(reason))
        assertWordBudget(listOf(explanation), 10)
    }

    private fun chooseReplacement() {
        val dialog = openBusySendReview()
        val choice = sendChoice(dialog, "Stop current work and do this next")
        assertTrue(choice.isEnabled)
        choice.performClick()
        assertFalse(dialog.isShowing)
    }

    private fun assertWaitingBlocks(entries: List<PhoneQueueEntry>, paused: Boolean): List<ViewGroup> {
        val queue = activity.conversation.findViewWithTag<ViewGroup>(R.string.phone_queue_heading)
        val manage = views(queue).filterIsInstance<Button>()
            .filter { it.isShown && it.text.toString() == activity.getString(R.string.phone_queue_manage) }.toList()
        assertEquals(entries.size, manage.size)
        assertEquals("Manage controls must belong to separate waiting blocks", entries.size,
            manage.map { it.parent }.distinct().size)
        val waitingHeading = views(queue).filterIsInstance<TextView>().single {
            it.text.startsWith(if (paused) "Paused · " else "Waiting for ") && it.text.endsWith("· ${entries.size}")
        }
        assertSame(queue, waitingHeading.parent)
        assertTrue(waitingHeading.createAccessibilityNodeInfo().isHeading)
        val rows = entries.mapIndexed { index, entry ->
            val instruction = views(queue).filterIsInstance<TextView>().single { it.isShown && it.text.toString() == entry.text }
            val row = instruction.parent.parent as ViewGroup
            assertSame(queue, row.parent)
            assertSame(instruction.parent, row.getChildAt(0))
            assertTrue("Waiting blocks need visible separation", row.background != null && row.paddingTop > 0)
            val status = when (index) {
                0 -> if (paused) "Runs next, when you continue" else "Runs next"
                1 -> "Runs after that"
                else -> "Third"
            }
            val labels = listOf(entry.text) +
                (if (entry.truncated) listOf(activity.getString(R.string.phone_truncated)) else emptyList()) +
                listOf(status, "Manage")
            assertEquals(labels, views(row).filterIsInstance<TextView>().filter { it.isShown }.map { it.text.toString() }.toList())
            val button = views(row).filterIsInstance<Button>().single()
            assertSame(manage[index], button)
            assertEquals(button.dp(48), button.layoutParams.width)
            assertTrue(button.minHeight >= (48 * activity.resources.displayMetrics.density).toInt())
            val node = button.createAccessibilityNodeInfo()
            assertEquals("Manage waiting message ${index + 1}", node.contentDescription.toString())
            assertTrue(node.isClickable)
            assertEquals(button.isEnabled, node.isEnabled)
            row
        }
        assertEquals(rows, (0 until queue.childCount).map(queue::getChildAt).filter { it in rows })
        assertTrue(queue.indexOfChild(waitingHeading) < queue.indexOfChild(rows.first()))
        return rows
    }

    private fun disposablePendingStore(): PendingPhoneActionStore {
        val snapshot = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!snapshot.exists() || snapshot.delete())
        val secret = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        return PendingPhoneActionStore(activity, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        })
    }

    private fun reopenPendingStore(): PendingPhoneActionStore =
        PendingPhoneActionStore(activity, { SecretKeySpec(ByteArray(32) { 7 }, "AES") })

    private fun restartTextDraftSession(intent: Intent): PendingPhoneActionStore {
        // Robolectric recreates Activities in one Application. Simulate process
        // loss at that boundary too: drop the process-owned Act key without
        // sending End, then reopen the same ciphertext with a new store.
        (activity.application as CaptureApplication).phoneAct.lock()
        return openTextDraftSession(intent, reopenPendingStore())
    }

    private fun pendingCiphertext(): ByteArray =
        File(activity.noBackupFilesDir, "phone-action-pending-v1").readBytes()

    private fun capturedQuestions(): List<PhoneControlEntry.Question> {
        // Grok QA: proxy/sessions/01a15350-f134-71f0-bd33-d506e3bb2f50/log.jsonl:80.
        // The projected sequences and the independent request below are synthetic.
        val fixture = generateSequence(File(requireNotNull(System.getProperty("user.dir"))).absoluteFile) { it.parentFile }
            .map { File(it, "tests/fixtures/grok_ask_user_question.json") }.firstOrNull { it.isFile }
            ?: error("Missing tests/fixtures/grok_ask_user_question.json; use a complete repository checkout")
        val request = JSONObject(fixture.readText())
        val questions = request.getJSONObject("params").getJSONArray("questions")
        return (0 until questions.length()).map { index ->
            val question = questions.getJSONObject(index)
            val options = question.getJSONArray("options")
            PhoneControlEntry.Question((index + 1).toLong(), request.get("id").toString(), question.getString("question"),
                (0 until options.length()).map { optionIndex ->
                    val option = options.getJSONObject(optionIndex)
                    PhoneControlOption(option.getString("label"), option.optString("description", ""), option.optString("preview", ""))
                }, question.getBoolean("multiSelect"), false, request.getJSONObject("params").getString("mode"))
        }
    }

    private fun showCards(rows: List<PhoneControlSessionSummary>) {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = rows
        controller.close()
        create()
        openFixtureAccess(act = false)
    }

    private fun cardViews() = views(activity.conversation).filterIsInstance<PhoneSessionCard>().filter { it.isShown }.toList()

    private fun card(name: String) = cardViews().single { name in visibleLabels(it) }

    private fun copies(card: View) = views(card).filterIsInstance<ImageButton>().toList()

    private fun assertTextContrast(label: TextView) {
        val background = generateSequence<View>(label) { it.parent as? View }.firstNotNullOf { it.background }
        val fill = when (background) {
            is RippleDrawable -> background.getDrawable(0).current
            is LayerDrawable -> background.getDrawable(background.numberOfLayers - 1) // Header over its bottom rule.
            else -> background
        }
        val paper = when (fill) {
            is ColorDrawable -> fill.color
            is GradientDrawable -> requireNotNull(fill.color).defaultColor
            else -> error("Unexpected background $fill for ${label.text}")
        }
        val spans = (label.text as? Spanned)?.getSpans(0, label.length(), ForegroundColorSpan::class.java)
        val colours = listOf(label.currentTextColor) + spans.orEmpty().map { it.foregroundColor }
        for (ink in colours) {
            val ratio = ColorUtils.calculateContrast(ink, paper)
            assertTrue("${label.text} contrast $ratio", ratio >= 4.5)
        }
    }

    private fun sessionStates(): JSONArray {
        val fixture = generateSequence(File(requireNotNull(System.getProperty("user.dir"))).absoluteFile) { it.parentFile }
            .map { File(it, "tests/fixtures/session_status.json") }.first { it.isFile }
        return JSONArray(fixture.readText())
    }

    @Test
    fun conversationUsesTheSharedWordsAndColoursUntilTheAnswerIsRead() {
        openRotationSession()
        val page = requireNotNull(activity.sessionScreen.sessionPage)
        val cases = sessionStates()
        for (index in 0 until cases.length()) {
            val case = cases.getJSONObject(index)
            if (case.getString("colour") == "absent") continue
            activity.sessionScreen.displayPage(page.copy(status = case.getString("status"),
                unreadTurnId = case.opt("unread_turn_id") as String?, failure = case.opt("failure") as String?))
            val label = case.getString("label")
            val lines = views(activity.conversation).filterIsInstance<TextView>().filter { it.isShown }.toList()
            val view = requireNotNull(lines.singleOrNull { it.text.toString() == label }) { case.toString() }
            assertEquals(CardColour.valueOf(case.getString("colour").uppercase()).ink, view.currentTextColor)
            assertTrue((view.contentDescription ?: view.text).contains(label))
            if (label != "Your turn") assertFalse(lines.any { it.text.contains("Your turn") })
        }
    }

    @Test
    fun sessionCardsUseSharedColoursAndOrder() {
        val cases = sessionStates()
        val live = (0 until cases.length()).filter { cases.getJSONObject(it).getString("colour") != "absent" }
        showCards(live.map {
            val item = cases.getJSONObject(it)
            PhoneControlSessionSummary("%032x".format(it + 1), "Case $it", "mock", "/demo/notes",
                item.getString("status"), false, false, "mock/id$it", item.opt("unread_turn_id") as String?,
                item.opt("failure") as String?)
        })
        val cards = cardViews()
        assertEquals(live.size, cards.size)
        val labels = live.map { cases.getJSONObject(it).getString("label") }
        val colours = mapOf("red" to "#ffdddd", "yellow" to "#fff0b8", "blue" to "#ddebff", "green" to "#daf5e6")
        val order = listOf(12, 13, 14, 15, 16, 17, 8, 9, 6, 7, 10, 11, 0, 1, 2, 3, 4, 5, 18)
        for ((card, index) in cards.zip(order)) {
            val text = visibleLabels(card)
            assertTrue(text.contains("Case $index"))
            assertEquals(labels[index] + " · notes", text.first())
            val colour = cases.getJSONObject(index).getString("colour")
            val background = card.background as GradientDrawable
            assertEquals(android.graphics.Color.parseColor(colours.getValue(colour)), background.color?.defaultColor)
            views(card).filterIsInstance<TextView>().filter { it.isShown }.forEach(::assertTextContrast)
            val description = card.contentDescription.toString()
            for (part in listOf(labels[index], "Case $index", "/demo/notes", "mock/id$index")) {
                assertTrue(description, description.contains(part))
            }
            assertFalse(description.contains(PhoneScreenFixture.controllerId))
        }
    }

    @Test
    fun sessionCardsShowTheNeovimNameAndStillCopyTheWholeId() {
        val row = PhoneControlSessionSummary("11".repeat(16), "Notes", "codex", "/work", "ready", false, false,
            "codex/01a2b09e-3e99-73b0-bfc1-e31584c45846", localId = "session-5")
        showCards(listOf(row, row.copy(subjectId = "22".repeat(16), sessionId = null, localId = "session-12")))
        val (first, second) = cardViews()
        assertTrue(visibleLabels(first).contains("session-5 · codex/…c45846"))
        assertTrue(first.contentDescription.contains("session-5"))
        copies(first)[1].performClick()
        assertEquals(row.sessionId, activity.getSystemService(ClipboardManager::class.java)
            .primaryClip?.getItemAt(0)?.text?.toString())
        assertTrue(visibleLabels(second).contains("session-12 · codex · ID unavailable"))
    }

    @Test
    fun sessionCardsCopyOnlyExactAvailableFieldsWithoutOpening() {
        val name = "  Notes 🌱  "
        val id = "mock/01234567-abcd-efgh-0000-c0ffee"
        val row = PhoneControlSessionSummary("11".repeat(16), name, "mock", "/work", "ready", true, false,
            id, "44".repeat(16))
        showCards(listOf(row, row.copy(subjectId = "22".repeat(16), nameTruncated = true, sessionId = "mock/x"),
            row.copy(subjectId = "33".repeat(16), name = "", sessionId = null)))
        val cards = cardViews()
        assertEquals(3, cards.size)
        val clipboard = activity.getSystemService(ClipboardManager::class.java)
        fun pasted() = clipboard.primaryClip?.getItemAt(0)?.text?.toString()
        assertTrue(visibleLabels(cards.first()).contains("mock/0123456…c0ffee"))
        val (copyName, copyId) = copies(cards.first())
        assertTrue(copyName.contentDescription.startsWith("Copy Session name"))
        assertTrue(copyId.contentDescription.startsWith("Copy Session ID"))
        copyName.performClick()
        assertEquals(name, pasted())
        copyId.performClick()
        assertEquals(id, pasted())
        assertTrue(cards.first().contentDescription.contains("Unread answer"))
        assertEquals(listOf(false, true), copies(cards[1]).map { it.isEnabled })
        assertEquals(listOf(false, false), copies(cards[2]).map { it.isEnabled })
        copies(cards[1]).last().performClick()
        assertEquals("mock/x", pasted())
        assertNull(PhoneScreenFixture.lastTarget)
        assertEquals(0, PhoneScreenFixture.prompts)
        screenOff()
        copyName.performClick()
        cards.first().performClick()
        drainBackground()
        assertEquals("mock/x", pasted())
        assertNull(PhoneScreenFixture.lastTarget)
    }

    @Test
    @Config(sdk = [30], qualifiers = "en-rUS-w320dp-h640dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun sessionCardsKeepTheReaderAndTapOnTheSameTargetAcrossRefreshAndBack() {
        val rows = (1..15).map {
            PhoneControlSessionSummary("%032x".format(it), "Notes $it", "mock", "/work", "ready", false, false, "mock/$it")
        }
        showCards(rows)
        val scroll = views(activity.window.decorView).filterIsInstance<ScrollView>().single { it.isShown }
        val main = shadowOf(Looper.getMainLooper())
        fun layout() = main.idleFor(Duration.ofMillis(100))
        fun top(view: View): Int {
            val rect = Rect()
            view.getDrawingRect(rect)
            scroll.offsetDescendantRectToMyCoords(view, rect)
            return rect.top
        }
        fun refresh(next: List<PhoneControlSessionSummary>) {
            PhoneScreenFixture.sessionRows = next
            main.idleFor(Duration.ofSeconds(5))
            repeat(4) { drainBackground() }
            layout()
        }
        layout()
        val card = cardViews()[6]
        val copy = copies(card).first()
        scroll.scrollTo(0, top(card) + 8)
        val clipboard = activity.getSystemService(ClipboardManager::class.java)
        val buttonBounds = Rect()
        copy.getDrawingRect(buttonBounds)
        scroll.offsetDescendantRectToMyCoords(copy, buttonBounds)
        buttonBounds.offset(0, -scroll.scrollY)
        val down = SystemClock.uptimeMillis()
        fun touch(action: Int) {
            val event = MotionEvent.obtain(down, SystemClock.uptimeMillis(), action,
                buttonBounds.exactCenterX(), buttonBounds.exactCenterY(), 0)
            try { assertTrue(scroll.dispatchTouchEvent(event)) } finally { event.recycle() }
        }
        touch(MotionEvent.ACTION_DOWN)
        val moved = rows.drop(1).map { if (it == rows.last()) it.copy(failure = "error") else it }
        refresh(moved + rows.last().copy(subjectId = "ff".repeat(16), failure = "error"))
        assertSame(card, cardViews()[7])
        assertSame(copy, copies(card).first())
        assertEquals(-8, top(card) - scroll.scrollY)
        touch(MotionEvent.ACTION_UP)
        layout()
        assertEquals("Notes 7", clipboard.primaryClip?.getItemAt(0)?.text)
        assertNull(PhoneScreenFixture.lastTarget)
        scroll.scrollTo(0, top(card) - 4) // The viewport can also start in the gap between cards.
        val renamed = rows.map { if (it == rows[6]) it.copy(name = "Renamed") else it }
        refresh(renamed)
        assertSame(copy, copies(cardViews()[6]).first())
        assertEquals(4, top(card) - scroll.scrollY)
        copy.performClick()
        assertEquals("Renamed", clipboard.primaryClip?.getItemAt(0)?.text)
        card.performClick()
        repeat(5) { drainBackground() }
        assertEquals(rows[6].subjectId, PhoneScreenFixture.lastTarget?.subjectId)
        layout()
        PhoneScreenFixture.sessionRows = renamed.drop(1)
        backFromSession()
        layout()
        assertEquals(4, top(cardViews()[5]) - scroll.scrollY)
        val dead = cardViews()[5]
        val staleCopy = copies(dead).last()
        refresh(rows.filterNot { it == rows[6] } + rows[6].copy(subjectId = "ff".repeat(16)))
        staleCopy.performClick()
        dead.performClick()
        assertNull(activity.sessionScreen.target)
        assertEquals("Renamed", clipboard.primaryClip?.getItemAt(0)?.text)
        val current = cardViews().first()
        PhoneScreenFixture.pairingBinding = "replaced"
        copies(current).first().performClick()
        current.performClick()
        assertNull(activity.sessionScreen.target)
        assertEquals("Renamed", clipboard.primaryClip?.getItemAt(0)?.text)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w320dp-h640dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun sessionCardsWrapLargeTextAndKeepSeparateCopyTargets() {
        RuntimeEnvironment.setFontScale(1.7f)
        try {
            val name = "Long Session name with several words"
            showCards(listOf(PhoneControlSessionSummary("11".repeat(16), name, "mock", "/notes", "ready",
                false, false, "mock/x", failure = "usage_limit")))
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(100))
            val card = cardViews().single()
            assertTrue(shownText(name).lineCount > 1)
            assertTrue(shownText("mock/x").width > 0)
            val (first, second) = copies(card)
            for (button in listOf(first, second)) {
                assertTrue(button.width >= 48 && button.height >= 48 && button.isEnabled)
            }
            assertTrue(first.parent !== second.parent)
            assertTrue(card.isFocusable)
            assertTrue(card.contentDescription.contains("Usage limit reached"))
        } finally {
            RuntimeEnvironment.setFontScale(1f)
        }
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun sessionCardsRetainAccessibilityFocusWhenTheFocusedRowMoves() {
        val manager = shadowOf(activity.getSystemService(AccessibilityManager::class.java))
        manager.setEnabled(true)
        manager.setTouchExplorationEnabled(true)
        val rows = (1..10).map {
            PhoneControlSessionSummary("%032x".format(it), "Notes $it", "mock", "/work", "ready", false, false, "mock/$it")
        }
        showCards(rows)
        // Supply the window manager event missing from Robolectric's visible() on API 34.
        // ViewRootImpl clears accessibility focus on every traversal of a hidden window.
        ShadowChoreographer.setPaused(true)
        ReflectionHelpers.callInstanceMethod<Unit>(activity.window.decorView.parent, "dispatchAppVisibility",
            ReflectionHelpers.ClassParameter.from(Boolean::class.javaPrimitiveType, true))
        controller.windowFocusChanged(true)
        val main = shadowOf(Looper.getMainLooper())
        main.idleFor(ShadowChoreographer.getFrameDelay())
        val focused = copies(card("Notes 2")).last()
        assertEquals(View.VISIBLE, focused.windowVisibility)
        assertTrue(focused.performAccessibilityAction(AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS, null))
        assertTrue(focused.isAccessibilityFocused)
        val location = IntArray(2)
        focused.getLocationOnScreen(location)
        val before = location[1]
        PhoneScreenFixture.sessionRows = rows.map { if (it == rows.last()) it.copy(failure = "usage_limit") else it }
        ShadowSystemClock.advanceBy(Duration.ofSeconds(5))
        main.idle()
        assertTrue("Focus before delivery", focused.isAccessibilityFocused)
        repeat(4) { drainBackground() }
        assertTrue("Focus immediately after delivery", focused.isAccessibilityFocused)
        main.idleFor(ShadowChoreographer.getFrameDelay())
        assertSame(focused, copies(cardViews()[2]).last())
        assertTrue(focused.isAccessibilityFocused)
        focused.getLocationOnScreen(location)
        assertEquals(before, location[1])
    }

    @Test
    fun unlockedWorkspaceShowsSessionsBeforeSecondaryTools() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "Aster", "mock", "/demo/notes", "ready", false, nameTruncated = false),
            PhoneControlSessionSummary("02".repeat(16), "Birch", "mock", "/demo/notes", "running", false, nameTruncated = false),
        )
        controller.close()
        create()
        assertFalse(button(R.string.phone_saved).isShown)
        openFixtureAccess()

        val visibleButtons = views(activity.window.decorView).filter { it.isShown && it.isClickable }.toList()
        val first = card("Aster")
        val second = card("Birch")
        assertFalse(button(R.string.phone_selection).isShown)
        assertEquals(listOf("Your turn · notes", "Aster", "mock · ID unavailable"), visibleLabels(first))
        assertEquals(listOf("Model responding · notes", "Birch", "mock · ID unavailable"), visibleLabels(second))
        assertTrue(second.contentDescription.contains("/demo/notes"))
        assertFalse(second.contentDescription.contains("aa".repeat(16)))
        assertFalse(second.contentDescription.contains("02".repeat(16)))
        assertTrue(visibleButtons.indexOf(second) < visibleButtons.indexOf(first))
        assertTrue(button(R.string.phone_refresh).isShown)
        assertTrue(button(R.string.phone_lock).isShown)
        assertFalse(button(R.string.phone_saved).isShown)
        assertFalse(button(R.string.phone_action_history).isShown)
        assertEquals(1, PhoneScreenFixture.prompts)

        val more = button(R.string.phone_tools_more)
        assertTrue(more.isShown)
        assertEquals(activity.getString(R.string.phone_tools_show), more.contentDescription)
        assertEquals(activity.getString(R.string.phone_tools_collapsed), more.stateDescription)
        more.performClick()
        assertEquals(activity.getString(R.string.phone_tools_expanded), more.stateDescription)
        assertTrue(button(R.string.phone_saved).isShown)
        assertFalse(button(R.string.phone_action_history).isShown)
        button(R.string.home_settings).performClick()
        assertTrue(button(R.string.phone_action_history).isShown)
        button(R.string.phone_action_history).performClick()
        repeat(3) { drainBackground() }
        assertFalse("Opening a tool closes the menu", button(R.string.phone_action_history).isShown)
        button(R.string.phone_sessions).performClick()
        repeat(3) { drainBackground() }
        card("Birch").performClick()
        repeat(3) { drainBackground() }
        assertEquals(PhoneControlTarget("aa".repeat(16), "02".repeat(16)), PhoneScreenFixture.lastTarget)
        shownButtonText("Session menu").performClick()
        shownButtonText("Details and settings").performClick()
        assertTrue(visibleText("Session ID\nUnavailable"))
        assertFalse(shownButtonText("Copy Session ID").isEnabled)
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.isShown && (it.text.contains("aa".repeat(16)) || it.text.contains("02".repeat(16)))
        })
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun twoSessionsAreVisibleWithoutScrollingInShortViewport() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "Aster", "mock", "/demo/notes", "ready", false, nameTruncated = false),
            PhoneControlSessionSummary("02".repeat(16), "Birch", "mock", "/demo/notes", "running", false, nameTruncated = false),
        )
        controller.close()
        create()
        openFixtureAccess()
        val scroll = views(activity.window.decorView).filterIsInstance<android.widget.ScrollView>().single { it.isShown }
        for (name in listOf("Aster", "Birch")) {
            val row = card(name)
            val bounds = android.graphics.Rect()
            row.getDrawingRect(bounds)
            scroll.offsetDescendantRectToMyCoords(row, bounds)
            assertTrue("$name should be visible without scrolling", bounds.top >= scroll.scrollY && bounds.bottom <= scroll.scrollY + scroll.height)
        }
    }

    @Test
    @Config(sdk = [30, 34, 37], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun focusedComposerStaysAboveTheKeyboard() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.latest = (1L..20L).map { PhoneControlEntry.Message(it, "assistant", "Session history", false) }
        shadowOf(RuntimeEnvironment.getApplication()).grantPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess(act = false)
        val content = activity.findViewById<ViewGroup>(android.R.id.content)
        val page = views(content).filterIsInstance<ScrollView>().single { it.isShown }
        page.isSmoothScrollingEnabled = false
        val input = replyInput()
        val baseInsets = WindowInsetsCompat.Builder()
            .setInsets(WindowInsetsCompat.Type.systemBars(), Insets.of(0, 24, 0, 48))
            .setInsets(WindowInsetsCompat.Type.displayCutout(), Insets.of(12, 32, 16, 0))
            .build()
        fun keyboard(bottom: Int) = WindowInsetsCompat.Builder(baseInsets)
            .setInsets(WindowInsetsCompat.Type.ime(), Insets.of(0, 0, 0, bottom))
            .setVisible(WindowInsetsCompat.Type.ime(), true)
            .build()
        fun layout(insets: WindowInsetsCompat) {
            ViewCompat.dispatchApplyWindowInsets(content, insets)
            content.measure(View.MeasureSpec.makeMeasureSpec(360, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(640, View.MeasureSpec.EXACTLY))
            content.layout(0, 0, 360, 640)
        }
        fun bounds(view: View) = Rect().apply {
            view.getDrawingRect(this)
            content.offsetDescendantRectToMyCoords(view, this)
        }
        val safeArea = page.parent as View
        fun viewport() = bounds(safeArea).apply {
            left += safeArea.paddingLeft
            top += safeArea.paddingTop
            right -= safeArea.paddingRight
            bottom -= safeArea.paddingBottom
        }
        layout(baseInsets)
        assertEquals(Rect(12, 32, 344, 592), viewport())
        assertTrue(input.isShown && input.isEnabled && input.requestFocus())
        input.setText("Draft instruction")
        input.setSelection(input.length())
        drainBackground()
        layout(baseInsets)
        val editor = views(activity.sendDock).filterIsInstance<ScrollView>().single { it.isShown }
        assertTrue(bounds(editor).contains(bounds(input)))
        assertTrue(viewport().contains(bounds(input)))
        assertTrue("The original editor position would be covered by the IME", bounds(input).top >= 400)

        // The window stays edge-to-edge; a nonzero IME inset is dispatched to the actual Activity.
        layout(keyboard(240))
        assertTrue(input.hasFocus())
        assertTrue("Focused composer is still behind the keyboard: ${bounds(input)}", bounds(input).bottom <= 400)
        assertEquals(Rect(12, 32, 344, 400), viewport())
        assertTrue(bounds(editor).contains(bounds(input)))
        assertTrue(viewport().contains(bounds(input)))
        assertEquals("Draft instruction", input.text.toString())
        assertEquals(input.length(), input.selectionEnd)

        // Grow past the editor's minimum line count while the IME remains open.
        val typed = "\nSecond line\nThird line\nFourth line"
        input.append(typed)
        drainBackground()
        layout(keyboard(240))
        content.viewTreeObserver.dispatchOnPreDraw()
        // TextView's cursor rectangle request can start a native smooth scroll.
        ShadowSystemClock.advanceBy(Duration.ofMillis(500))
        editor.computeScroll()
        fun caretBounds() = Rect().apply {
            input.getFocusedRect(this)
            content.offsetDescendantRectToMyCoords(input, this)
        }
        assertTrue("Caret is outside the keyboard-safe viewport: ${caretBounds()}", viewport().contains(caretBounds()))
        layout(keyboard(280))
        assertEquals(Rect(12, 32, 344, 360), viewport())
        assertTrue(viewport().contains(caretBounds()))
        assertTrue(bounds(editor).contains(caretBounds()))
        assertEquals("Draft instruction$typed", input.text.toString())
        assertEquals(input.length(), input.selectionEnd)
        assertTrue(input.hasFocus())
        assertEquals(0, PhoneScreenFixture.prompts)
        assertTrue(activity.window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)

        layout(baseInsets)
        assertEquals(Rect(12, 32, 344, 592), viewport())
        val send = button(R.string.phone_send)
        assertTrue(bounds(send).top >= bounds(page).bottom)
        assertTrue(viewport().contains(bounds(send)))
        screenOff()
        layout(keyboard(280))
        assertFalse(input.isShown)
        assertEquals("", input.text.toString())
        assertTrue(activity.window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
    }

    @Test
    fun openingWorkspaceToolsDoesNotDismissAnError() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.historyFailure = PhoneControlOutcome.UNSUPPORTED
        controller.close()
        create()
        openFixtureAccess()
        openWorkspaceTool(activity.getString(R.string.phone_action_history))
        repeat(3) { drainBackground() }
        assertTrue(hasText(R.string.phone_unsupported))
        button(R.string.phone_tools_more).performClick()
        assertTrue("Opening the menu must not hide the error", hasText(R.string.phone_unsupported))
    }

    @Test
    fun shortenedSessionRowStillWarnsWhenItsSummaryIsIncomplete() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "Aster", "mock", "/demo/notes", "ready", true, nameTruncated = false),
        )
        controller.close()
        create()
        openFixtureAccess()
        val row = card("Aster")
        assertTrue(visibleLabels(row).contains(activity.getString(R.string.phone_truncated)))
        assertTrue(row.contentDescription?.toString().orEmpty().contains(activity.getString(R.string.phone_truncated)))
    }

    @Test
    fun selectedSessionOpensSavedDraftWithoutSeparateLocalUnlock() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "QA A", "mock", "/work", "ready", false, nameTruncated = false),
        )
        controller.close()
        val target = PhoneControlTarget("aa".repeat(16), "01".repeat(16))
        val source = PhoneOfflineSource(PhoneScreenFixture.grant.receiverIdentity, target, "QA A", "mock", "/work")
        val key = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
        val draftStore = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val draft = PhoneDraft(source, "existing protected draft", emptyList())
        assertEquals(PhoneDraftSave.SAVED, draftStore.save(draft, key) { true })
        val copyStore = PhoneOfflineStore(File(activity.filesDir, "phone-offline-v1"))
        val page = PhoneControlReply.SessionPage(target.controllerId, target.subjectId, "88".repeat(16), 1, "ready",
            listOf(PhoneControlEntry.Message(1, "assistant", "existing protected copy", false)), 0, true,
            PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false))
        val now = System.currentTimeMillis()
        assertEquals(PhoneOfflineSave.SAVED, copyStore.save(source, sequenceOf(page), true, now, now, 1_000_000, key) { true })
        val draftFile = File(activity.filesDir, "phone-drafts-v1/${draftStore.id(source)}.draft")
        val draftBytes = draftFile.readBytes().toList()
        create()

        openFixtureAccess(act = false)
        card("QA A").performClick()
        repeat(5) { drainBackground() }
        assertEquals(target, PhoneScreenFixture.lastTarget)
        val input = replyInput()
        assertEquals(View.VISIBLE, input.visibility)
        assertEquals(draft.text, input.text.toString())
        assertTrue(input.isEnabled)
        assertTrue(button(R.string.phone_voice_start).isShown)
        assertEquals(draftBytes, draftFile.readBytes().toList())

        openWorkspaceTool(activity.getString(R.string.phone_saved))
        repeat(5) { drainBackground() }
        activity.savedRows("Offline").single().performClick()
        repeat(3) { drainBackground() }
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.isShown && it.text.toString().contains("existing protected copy") })
        assertEquals(draft.text, input.text.toString())
        assertEquals(0, PhoneScreenFixture.prompts)
        assertEquals(draftBytes, draftFile.readBytes().toList())
    }

    private val projects = listOf(
        PhoneSelectionProject("01".repeat(16), "/home/demo/atlas"),
        PhoneSelectionProject("02".repeat(16), "/home/demo/fieldbook"),
        PhoneSelectionProject("03".repeat(16), "/home/demo/experiments/long-folder-for-the-offline-mapping-project/atlas"),
    )
    private val agents = listOf("codex", "claude", "opencode", "copilot", "deepseek", "local",
        "review", "writer", "local-development-assistant-for-long-reviews")

    private fun openNewSession(offered: List<String> = agents, offeredProjects: List<PhoneSelectionProject> = projects,
        act: Boolean = false) {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.selectionProjects = offeredProjects
        PhoneScreenFixture.selectionAgents = offered
        controller.close()
        create()
        ReflectionHelpers.setField(activity, "pendingActionsStore", disposablePendingStore())
        openFixtureAccess(act)
        button(R.string.phone_tools_more).performClick()
        repeat(3) { drainBackground() }
        shownButtonText("New Session").performClick()
        repeat(3) { drainBackground() }
    }

    private fun choice(name: String) = views(activity.window.decorView).filterIsInstance<Button>()
        .single { it.isShown && it.contentDescription == name }

    @Test
    @Suppress("DEPRECATION")
    fun newSessionOffersOneChoiceAtATimeAndBackReturnsToHome() {
        openNewSession()
        assertTrue(activity.sheetVisible)
        assertTrue(visibleText("Sessions"))
        assertFalse(shownButtonText("Create Session").isEnabled)
        assertFalse(visibleText("Neovim window"))
        choice("Project. Choose a project").performClick()
        for (project in projects) {
            val name = project.path.substringAfterLast('/')
            val row = choice("$name. ${project.path}")
            assertTrue(row.isFocusable)
            assertEquals("$name\n${project.path}", row.text.toString())
        }
        choice("atlas. ${projects.last().path}").performClick()
        choice("Agent. Choose an Agent").performClick()
        assertEquals(9, agents.count { visibleText(it) })
        shownButtonText(agents.last()).performClick()
        val values = listOf("Project. atlas. ${projects.last().path}", "Agent. ${agents.last()}")
        for (value in values) {
            val row = choice(value)
            assertTrue(row.isFocusable)
            val node = row.createAccessibilityNodeInfo()
            assertTrue(node.isClickable && node.isEnabled)
            assertEquals(0, node.childCount)
            assertEquals(value, node.contentDescription.toString())
            assertTextContrast(row)
        }
        assertTrue(shownButtonText("Create Session").isEnabled)
        choice("Agent. ${agents.last()}").performClick()
        assertEquals("Selected", shownButtonText(agents.last()).stateDescription)
        activity.onBackPressed()
        assertTrue(choice("Agent. ${agents.last()}").isShown)
        activity.onBackPressed()
        repeat(3) { drainBackground() }
        assertFalse(activity.sheetVisible)
        assertTrue(button(R.string.phone_tools_more).hasFocus())
        assertEquals(0, PhoneScreenFixture.prompts)
    }

    @Test
    fun newSessionLoadsMoreInsideTheChosenWindow() {
        PhoneScreenFixture.anotherWindow = true
        PhoneScreenFixture.selectionLimit = 2
        openNewSession()
        choice("Neovim window. Choose a window").performClick()
        shownButtonText("Neovim 2").performClick()
        repeat(3) { drainBackground() }
        choice("Project. Choose a project").performClick()
        shownButtonText("Load more").performClick()
        repeat(3) { drainBackground() }
        assertFalse(visibleText("Load more"))
        assertTrue(choice("atlas. ${projects.first().path}").isShown)
        assertTrue(choice("atlas. ${projects.last().path}").hasFocus())
        choice("atlas. ${projects.last().path}").performClick()
        assertTrue(choice("Neovim window. Neovim 2").isShown)
        assertTrue(choice("Project. atlas. ${projects.last().path}").isShown)
        assertEquals(0, PhoneScreenFixture.prompts)
    }

    @Test
    fun newSessionSuggestsOnlyTheLastConfirmedPairForThisPairing() {
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        openNewSession(act = true)
        choice("Project. Choose a project").performClick()
        choice("atlas. ${projects.first().path}").performClick()
        choice("Agent. Choose an Agent").performClick()
        shownButtonText("codex").performClick()
        shownButtonText("Create Session").performClick()
        repeat(8) { drainBackground() }
        assertEquals("bb".repeat(16), PhoneScreenFixture.lastTarget?.subjectId)
        openNewSession()
        assertTrue(choice("Project. atlas. ${projects.first().path}").isShown)
        assertTrue(choice("Agent. codex").isShown)
        assertTrue(shownButtonText("Create Session").isEnabled)
        openNewSession(agents.drop(1))
        assertTrue(choice("Project. Choose a project").isShown)
        assertTrue(choice("Agent. Choose an Agent").isShown)
        openNewSession(offeredProjects = projects.drop(1))
        assertTrue(choice("Project. Choose a project").isShown)
        assertTrue(choice("Agent. Choose an Agent").isShown)
        PhoneScreenFixture.pairingBinding = "new pairing"
        openNewSession()
        assertTrue(choice("Project. Choose a project").isShown)
        assertFalse(shownButtonText("Create Session").isEnabled)
        assertEquals(1, PhoneScreenFixture.prompts)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w320dp-h560dp-port-xhdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun newSessionWrapsLongValuesAndPinsCreateAtDoubleTextSize() {
        RuntimeEnvironment.setFontScale(2f)
        openNewSession()
        choice("Project. Choose a project").performClick()
        choice("atlas. ${projects.last().path}").performClick()
        choice("Agent. Choose an Agent").performClick()
        shownButtonText(agents.last()).performClick()
        val root = activity.findViewById<ViewGroup>(android.R.id.content)
        val width = root.dp(320)
        val height = root.dp(560)
        root.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(height, View.MeasureSpec.EXACTLY))
        root.layout(0, 0, width, height)
        val project = choice("Project. atlas. ${projects.last().path}")
        val agent = choice("Agent. ${agents.last()}")
        for (row in listOf(project, agent)) {
            val layout = row.layout
            assertTrue(row.height >= row.dp(48))
            assertTrue(layout.lineCount > 2)
            assertEquals(row.text.length, layout.getLineEnd(layout.lineCount - 1))
            for (line in 0 until layout.lineCount) assertEquals(0, layout.getEllipsisCount(line))
        }
        val viewport = project.parent.parent as android.widget.ScrollView
        fun bounds(view: View) = Rect().apply {
            view.getDrawingRect(this)
            root.offsetDescendantRectToMyCoords(view, this)
        }
        val create = shownButtonText("Create Session")
        val dock = bounds(create)
        assertTrue(dock.top >= bounds(viewport).bottom && dock.bottom <= height && dock.height() >= root.dp(48))
        viewport.scrollTo(0, height * 3)
        assertTrue(viewport.scrollY > 0)
        assertEquals(dock, bounds(create))
    }

    @Test
    fun newSessionRefusesStaleChoicesAndRecoversAfterAnEmptyOrReadOnlyOffer() {
        openNewSession()
        val old = choice("Project. Choose a project")
        PhoneScreenFixture.operateSessions = false
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        repeat(3) { drainBackground() }
        assertTrue(hasText(R.string.phone_selection_read_only))
        assertTrue(activity.sheetVisible)
        old.performClick()
        assertFalse(visibleText("Choose a project"))
        assertFalse(visibleText("Create Session"))
        PhoneScreenFixture.operateSessions = true
        PhoneScreenFixture.selectionProjects = emptyList()
        shownButtonText("Try again").performClick()
        repeat(3) { drainBackground() }
        assertTrue(hasText(R.string.phone_selection_empty))
        assertTrue(activity.sheetVisible)
        PhoneScreenFixture.selectionProjects = projects
        shownButtonText("Try again").performClick()
        repeat(3) { drainBackground() }
        assertTrue(choice("Project. Choose a project").isShown)
        assertFalse(shownButtonText("Create Session").isEnabled)
    }

    @Test
    @Suppress("DEPRECATION")
    fun newSessionBackDuringAuthenticationCannotCreateFromALateProof() {
        PhoneScreenFixture.sendSupported = true
        openNewSession()
        choice("Project. Choose a project").performClick()
        choice("atlas. ${projects.first().path}").performClick()
        choice("Agent. Choose an Agent").performClick()
        shownButtonText("codex").performClick()
        val create = shownButtonText("Create Session")
        create.performClick()
        drainBackground()
        assertEquals(1, PhoneScreenFixture.prompts)
        val confirm = requireNotNull(PhoneScreenFixture.prompt)
        activity.onBackPressed()
        assertTrue(PhoneScreenFixture.promptCancelled)
        confirm(null)
        repeat(5) { drainBackground() }
        create.performClick()
        repeat(3) { drainBackground() }
        assertFalse(activity.sheetVisible)
        assertTrue(activity.pendingActionsStore.pendingForAdmission().isEmpty())
        assertEquals(1, PhoneScreenFixture.prompts)
    }

    @Test
    fun newSessionSaysNothingWasSentWhenTheFingerprintIsCancelled() {
        PhoneScreenFixture.sendSupported = true
        openNewSession()
        choice("Project. Choose a project").performClick()
        choice("atlas. ${projects.first().path}").performClick()
        choice("Agent. Choose an Agent").performClick()
        shownButtonText("codex").performClick()
        shownButtonText("Create Session").performClick()
        repeat(3) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.prompts)
        requireNotNull(PhoneScreenFixture.error).invoke(true)
        repeat(5) { drainBackground() }
        assertTrue(visibleLabels(activity.window.decorView).toString(), visibleText("Authentication cancelled. Action not sent."))
        assertTrue(activity.sheetVisible)
        assertTrue(activity.pendingActionsStore.pendingForAdmission().isEmpty())
        assertTrue(choice("Project. atlas. ${projects.first().path}").isShown)
        assertTrue(choice("Agent. codex").isShown)
        shownButtonText("Create Session").performClick()
        repeat(3) { drainBackground() }
        assertEquals(2, PhoneScreenFixture.prompts)
    }

    @Test
    fun newSessionPauseClearsTheSheet() {
        openNewSession()
        choice("Project. Choose a project").performClick()
        controller.pause()
        assertFalse(activity.sheetVisible)
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.contains(projects.last().path) })
        controller.resume()
        repeat(4) { drainBackground() }
        assertFalse(activity.sheetVisible)
    }

    @Test
    fun selectionUsesCurrentOwnerWithoutLiveSessionsAndClearsOnRefreshOrLock() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.selectionProjects = listOf(PhoneSelectionProject("01".repeat(16), "/fixture/project"))
        PhoneScreenFixture.selectionAgents = listOf("mock")
        controller.close()
        create()
        openFixtureAccess(act = false)
        button(R.string.phone_tools_more).performClick()
        repeat(2) { drainBackground() }
        shownButtonText("New Session").performClick()
        repeat(2) { drainBackground() }
        assertTrue(choice("Project. project. /fixture/project").isShown)
        assertTrue(choice("Agent. mock").isShown)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        PhoneScreenFixture.selectionProjects = emptyList()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        repeat(2) { drainBackground() }
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains("/fixture/project") })
        PhoneScreenFixture.selectionProjects = listOf(PhoneSelectionProject("01".repeat(16), "/fixture/project"))
        shownButtonText("Try again").performClick()
        repeat(2) { drainBackground() }
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        repeat(2) { drainBackground() }
        assertTrue(choice("Project. project. /fixture/project").isShown)
        assertTrue(choice("Agent. mock").isShown)
        assertEquals(false, PhoneScreenFixture.selectionInteractions.last())
        PhoneScreenFixture.controllerId = "bb".repeat(16)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        repeat(2) { drainBackground() }
        assertEquals(false, PhoneScreenFixture.selectionInteractions.last())
        assertTrue(activity.sheetVisible)
        assertTrue(visibleText("Could not load choices."))
        assertTrue(shownButtonText("Try again").isEnabled)
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains("/fixture/project") })
        screenOff()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains("/fixture/project") })
    }

    @Test
    fun removedCreationDetailsDoNotPermitAnotherCreate() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.selectionProjects = listOf(PhoneSelectionProject("01".repeat(16), "/fixture/project"))
        PhoneScreenFixture.selectionAgents = listOf("mock")
        controller.close()
        create()
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val period = requireNotNull(PhoneScreenFixture.lastPeriod)
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, "aa".repeat(16), "bb".repeat(16),
            phoneControlCreatePayload("01".repeat(16), "mock"), "98".repeat(16), 0, true, 51)
        assertEquals(PendingReservation.NEW, store.reserve(request))
        PhoneScreenFixture.evidenceState = PhoneActionState.DETAILS_REMOVED
        controller.close()
        create()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        button(R.string.phone_tools_more).performClick()
        repeat(2) { drainBackground() }
        shownButtonText("New Session").performClick()
        repeat(2) { drainBackground() }
        assertFalse(button(R.string.phone_selection_create).isEnabled)
        assertTrue(hasText(R.string.phone_selection_create_pending))
        assertEquals(1, store.pending().size)
    }

    @Test
    fun completedCreationsCompactAcrossSelections() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        controller.close()
        create()
        val store = disposablePendingStore()
        for ((project, operation) in listOf("01" to "10", "02" to "11", "03" to "12")) {
            store.reserve(PhoneControlRequest(PhoneScreenFixture.grant.grantId, PhoneScreenFixture.grant.revision,
                "77".repeat(16), PhoneScreenFixture.grant.receiverIdentity, "aa".repeat(16), operation.repeat(16),
                phoneControlCreatePayload(project.repeat(16), "mock"), operation.repeat(16), 0, true, 51))
        }
        PhoneScreenFixture.evidenceUpdatedAt["10".repeat(16)] = 3
        PhoneScreenFixture.evidenceStates["12".repeat(16)] = PhoneActionState.UNKNOWN
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        assertEquals(listOf("10".repeat(16), "12".repeat(16)), store.pending().map { it.operationId })
    }

    @Test
    fun selectionResponseQueuedBeforeLockCannotRestoreChoices() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.selectionProjects = listOf(PhoneSelectionProject("01".repeat(16), "/fixture/project"))
        PhoneScreenFixture.selectionAgents = listOf("mock")
        controller.close()
        create()
        openFixtureAccess(act = false)
        button(R.string.phone_tools_more).performClick()
        repeat(2) { drainBackground() }
        shownButtonText("New Session").performClick()
        screenOff()
        repeat(2) { drainBackground() }
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains("/fixture/project") })
    }

    @Test
    fun legacyInboxIntentsCannotDismissOrOpenRecordedResults() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        for (intent in listOf(
            Intent().putExtra(PhoneControlActivity.ATTENTION_DISMISS, "single")
                .putExtra(PhoneControlActivity.ATTENTION_COUNT, 1)
                .putExtra(PhoneControlActivity.ATTENTION_OPERATION_ID, "11111111-2222-4333-8444-555555555555"),
            Intent().putExtra(PhoneControlActivity.ATTENTION_DISMISS, "all").putExtra(PhoneControlActivity.ATTENTION_COUNT, 2),
            Intent().putExtra(PhoneControlActivity.ATTENTION_RECORDED, true),
        )) {
            controller.close()
            create(intent.putExtra(PhoneControlActivity.ATTENTION_GENERATION, 42L))
            openFixtureAccess(act = false)
            controller.pause().resume()
            repeat(5) { drainBackground() }
            assertTrue(PhoneScreenFixture.attentionDismissals.isEmpty())
            assertTrue(PhoneScreenFixture.attentionRecordedReads.isEmpty())
            assertTrue(PhoneScreenFixture.attentionSeen.isEmpty())
            assertEquals(0, PhoneScreenFixture.prompts)
        }
    }

    @Test
    fun newSessionExplainsAnEmptyOfferWithoutPrompting() {
        openNewSession(offeredProjects = emptyList())
        assertTrue(visibleText("No projects yet. Run :LouiselmPhoneProject in the project folder in Neovim."))
        assertFalse(visibleText("Create Session"))
        PhoneScreenFixture.selectionProjects = projects
        PhoneScreenFixture.selectionAgents = emptyList()
        shownButtonText("Try again").performClick()
        repeat(3) { drainBackground() }
        assertTrue(visibleText("No Agents available. Check the approved Agents in :LouiselmPhone."))
        assertFalse(visibleText("Create Session"))
        assertEquals(0, PhoneScreenFixture.prompts)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun homeChecksCreationWithoutActingEvenWithNoSessions() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.selectionProjects = listOf(PhoneSelectionProject("01".repeat(16), "/fixture/project"))
        PhoneScreenFixture.selectionAgents = listOf("mock")
        for (allowed in listOf(false, true)) {
            PhoneScreenFixture.operateSessions = allowed
            controller.close()
            create()
            openFixtureAccess(act = false)
            assertTrue(visibleText("No open Sessions"))
            assertTrue(visibleText("Record a note"))
            button(R.string.phone_tools_more).performClick()
            repeat(4) { drainBackground() }
            assertEquals(allowed, visibleText("New Session"))
            assertTrue(visibleText("Settings"))
            assertTrue(visibleText("Saved"))
            assertFalse(visibleText("Action history"))
            assertEquals(0, PhoneScreenFixture.prompts)
            assertTrue(PhoneScreenFixture.selectionInteractions.none { it })
        }
    }

    private fun notificationIntent(): Intent {
        val state = AttentionState(activity)
        assertTrue(state.enable())
        assertTrue(state.registered("fixture"))
        val nonce = requireNotNull(state.notificationNonce("fixture"))
        return notificationIntent(activity, NotificationTap(nonce, 42, "12".repeat(16)))
    }

    private fun postAlerts(): Pair<NotificationTap, NotificationTap> {
        shadowOf(RuntimeEnvironment.getApplication()).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val a = requireNotNull(notificationTap(notificationIntent()))
        val b = a.copy(generation = 43, reference = "34".repeat(16))
        assertTrue(showAttentionNotification(activity, a))
        assertTrue(showAttentionNotification(activity, b))
        val target = PhoneControlTarget(PhoneScreenFixture.controllerId, "bb".repeat(16))
        PhoneScreenFixture.clearedAlerts = mapOf(
            WakeReference(42, requireNotNull(a.reference)) to target,
            WakeReference(43, requireNotNull(b.reference)) to target.copy(controllerId = "ff".repeat(16)),
        )
        return a to b
    }

    private fun alertTags() = activity.getSystemService(NotificationManager::class.java)
        .activeNotifications.map { it.tag }.toSet()

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun notificationAfterPhoneReadNeedsOwnerRefreshAndKeepsOtherEditor() {
        PhoneScreenFixture.answerSeq = 1
        openRotationSession()
        val (a, b) = postAlerts()
        drawLiveAnswer()
        finishReceipts()
        assertEquals(setOf(a.tag, b.tag), alertTags())
        PhoneScreenFixture.answerSeq = null
        PhoneScreenFixture.revision++
        repeat(4) { drainBackground() }
        finishReceipts()
        assertEquals(setOf(b.tag), alertTags())
        assertEquals(1, PhoneScreenFixture.receipts.size)
        assertTrue(PhoneScreenFixture.attentionSeen.isEmpty())
    }

    @Test
    fun notificationOnReopenNeedsCurrentReadAndProtectsNewerAnswersAndRequests() {
        val (a, b) = postAlerts()
        val row = PhoneControlSessionSummary("bb".repeat(16), "read", "mock", "/work", "ready", false, false)
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(row.copy(unreadTurnId = "99".repeat(16)))
        controller.close()
        create()
        openFixtureAccess(act = false)
        finishReceipts()
        fun poll() {
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
            repeat(4) { drainBackground() }
            finishReceipts()
        }
        assertEquals(setOf(a.tag, b.tag), alertTags())
        PhoneScreenFixture.sessionRows = listOf(row.copy(status = "waiting_permission"))
        poll()
        assertEquals(setOf(a.tag, b.tag), alertTags())
        PhoneScreenFixture.sessionRows = listOf(row)
        PhoneScreenFixture.unchecked = true
        poll()
        assertEquals(setOf(a.tag, b.tag), alertTags())
        PhoneScreenFixture.unchecked = false
        PhoneScreenFixture.listFailure = PhoneControlOutcome.UNAVAILABLE
        poll()
        assertEquals(setOf(a.tag, b.tag), alertTags())
        PhoneScreenFixture.listFailure = null
        poll()
        assertEquals(setOf(b.tag), alertTags())
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
        assertEquals(0, PhoneScreenFixture.answerCalls)
    }

    @Test
    fun notificationStaysForAnOpenQuestionOrUnknownGeneration() {
        openRotationSession()
        val (a, b) = postAlerts()
        fun refresh() {
            PhoneScreenFixture.revision++
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
            repeat(4) { drainBackground() }
            finishReceipts()
        }
        val question = PhoneControlEntry.Question(2, "request", "Which?", emptyList(), false, false, "default")
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(question), false)
        refresh()
        assertEquals(setOf(a.tag, b.tag), alertTags())
        PhoneScreenFixture.currentInteractions = null
        val proof = PhoneScreenFixture.clearedAlerts
        PhoneScreenFixture.clearedAlerts = proof.mapKeys { it.key.copy(generation = 41) }
        refresh()
        assertEquals(setOf(a.tag, b.tag), alertTags())
        PhoneScreenFixture.clearedAlerts = proof
        refresh()
        assertEquals(setOf(b.tag), alertTags())
        assertEquals(0, PhoneScreenFixture.answerCalls)
    }

    @Test
    fun notificationCheckRevalidatesAccessAndCannotCancelARacingReplacement() {
        openRotationSession()
        val (a, b) = postAlerts()
        val period = requireNotNull(activity.authority.period)
        val target = requireNotNull(activity.sessionScreen.target)
        val keyguard = shadowOf(activity.getSystemService(KeyguardManager::class.java))
        fun checkWhile(change: () -> Unit) {
            var checked = false
            PhoneScreenFixture.duringCheck = { checked = true; change() }
            activity.notification.reconcile(period, setOf(target))
            finishReceipts()
            assertTrue(checked)
            assertEquals(setOf(a.tag, b.tag), alertTags())
        }
        activity.notification.reconcile(period, setOf(target))
        controller.pause().resume()
        finishReceipts()
        assertEquals(setOf(a.tag, b.tag), alertTags())
        checkWhile { keyguard.setIsDeviceLocked(true) }
        keyguard.setIsDeviceLocked(false)
        checkWhile { PhoneScreenFixture.pairingBinding = "second" }
        PhoneScreenFixture.pairingBinding = "fixture"
        checkWhile { PhoneControlStore(activity).saveGrant(PhoneScreenFixture.grant) }
        val newer = a.copy(generation = 44)
        PhoneScreenFixture.duringCheck = {
            val state = AttentionState(activity)
            assertTrue(state.deliver("fixture", 44) { true })
            assertTrue(publishWake(activity, state, "fixture", 44, listOf(WakeReference(44, requireNotNull(a.reference)))))
        }
        activity.notification.reconcile(period, setOf(target))
        finishReceipts()
        assertEquals(setOf(newer.tag, b.tag), alertTags())
        PhoneScreenFixture.duringCheck = {}
        PhoneScreenFixture.clearedAlerts = mapOf(
            WakeReference(44, requireNotNull(a.reference)) to target,
            WakeReference(43, requireNotNull(b.reference)) to target.copy(controllerId = "ff".repeat(16)),
        )
        activity.notification.reconcile(period, setOf(target, target.copy(controllerId = "ff".repeat(16))))
        finishReceipts()
        assertTrue(alertTags().isEmpty())
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
    }

    @Test
    fun notificationOpensOnlyTheSignedTargetWhileUnlockedAndNeverActs() {
        PhoneScreenFixture.answerSeq = 1
        val tap = notificationIntent()
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("cd".repeat(16), "From notification", "mock", "/project", "ready", false, false, localId = "session-7"),
        )
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        val keyguard = shadowOf(activity.getSystemService(KeyguardManager::class.java))
        keyguard.setIsDeviceLocked(true)
        create(tap)
        repeat(5) { drainBackground() }
        assertEquals(0, PhoneScreenFixture.reads)
        keyguard.setIsDeviceLocked(false)
        controller.pause().resume()
        openFixtureAccess(act = false)
        assertEquals(PhoneControlTarget("ab".repeat(16), "cd".repeat(16)), PhoneScreenFixture.lastTarget)
        assertEquals(0, PhoneScreenFixture.sends)
        assertTrue(visibleText("session-7 (From notification)"))
        assertTrue(visibleText("Reply"))
        assertTrue(PhoneScreenFixture.attentionSeen.isEmpty())
        finishReceipts()
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
        PhoneScreenFixture.staleRead = true
        button(R.string.phone_refresh).performClick()
        repeat(4) { drainBackground() }
        assertTrue(hasText(R.string.notification_session_ended))
    }

    @Test
    fun notificationRetryWaitsForAccessAndNeverPicksFromCoalescedOrigins() {
        val pending = requireNotNull(notificationTap(notificationIntent())).copy(reference = null)
        controller.close()
        create(notificationIntent(activity, pending))
        repeat(5) { drainBackground() }
        assertEquals(0, PhoneScreenFixture.reads)
        assertTrue(hasText(R.string.phone_disabled))
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create(notificationIntent(activity, pending))
        openFixtureAccess(act = false)
        assertTrue(hasText(R.string.notification_offline))
        assertEquals(0, PhoneScreenFixture.reads)
        val current = WakeReference(42, "12".repeat(16))
        PhoneScreenFixture.notificationBatch = PhoneControlResult.Value(listOf(WakeReference(41, "34".repeat(16)), current))
        button(R.string.phone_refresh).performClick()
        repeat(3) { drainBackground() }
        assertTrue(hasText(R.string.notification_multiple))
        assertEquals(0, PhoneScreenFixture.reads)
        PhoneScreenFixture.notificationBatch = PhoneControlResult.Value(listOf(current))
        button(R.string.phone_refresh).performClick()
        repeat(4) { drainBackground() }
        assertEquals(PhoneControlTarget("ab".repeat(16), "cd".repeat(16)), PhoneScreenFixture.lastTarget)
    }

    @Test
    fun notificationCannotFollowAReplacementPairing() {
        val tap = notificationIntent()
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        PhoneScreenFixture.pairingBinding = "different"
        create(tap)
        openFixtureAccess(act = false)
        assertEquals(0, PhoneScreenFixture.reads)
        assertTrue(hasText(R.string.notification_expired))
    }

    @Test
    fun currentSingleChoiceRequiresSelectionAndRefreshClearsStaleChoice() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val question = PhoneControlEntry.Question(1, "request-1", "Which color?", listOf(
            PhoneControlOption("Red", "warm", ""), PhoneControlOption("Blue", "cool", "preview"),
        ), false, false, "default")
        PhoneScreenFixture.latest = listOf(question)
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(question), false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", disposablePendingStore())
        openFixtureAccess()
        fun choices() = views(activity.window.decorView).filterIsInstance<RadioButton>().filter { it.isShown }.toList()
        val answer = buttonText("Answer")
        assertEquals(1, visibleLabels(activity.conversation).count { it.contains("Which color?") })
        assertTrue(visibleText("Waiting for your answer"))
        assertFalse(visibleText("Model responding"))
        assertFalse(answer.isEnabled)
        assertEquals(2, choices().size)
        choices().single { it.text.toString().contains("Blue") }.performClick()
        assertTrue(answer.isEnabled)
        assertEquals(0, PhoneScreenFixture.sendCalls)

        PhoneScreenFixture.revision++
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(
            listOf(question.copy(requestId = "request-2", question = "Which replacement color?")), false)
        button(R.string.phone_refresh).performClick()
        repeat(3) { drainBackground() }
        assertFalse(buttonText("Answer").isEnabled)
        assertEquals(1, visibleLabels(activity.conversation).count { it.contains("Which color?") })
        assertEquals(1, visibleLabels(activity.conversation).count { it.contains("Which replacement color?") })
        assertTrue(choices().none { it.isChecked })
        answer.performClick()
        repeat(3) { drainBackground() }
        assertEquals(0, PhoneScreenFixture.answerCalls)

        PhoneScreenFixture.currentInteractions = null
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(3) { drainBackground() }
        assertTrue(choices().isEmpty())
        assertFalse(views(activity.window.decorView).filterIsInstance<Button>().any { it.isShown && it.text.toString() == "Answer" })
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.isShown && it.text.toString().contains("Which color?") })
    }

    @Test
    fun incompleteTruncatedAndAmbiguousQuestionsRemainReadOnly() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val question = PhoneControlEntry.Question(1, "request-1", "Which color?", listOf(
            PhoneControlOption("Red", "", ""), PhoneControlOption("Blue", "", ""),
        ), true, false, "default")
        PhoneScreenFixture.latest = listOf(question)
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(question), true)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", disposablePendingStore())
        openFixtureAccess()
        fun assertReadOnly() {
            assertTrue(views(activity.window.decorView).filterIsInstance<RadioButton>().none { it.isShown })
            assertTrue(views(activity.window.decorView).filterIsInstance<CheckBox>().none { it.isShown })
            assertTrue(views(activity.window.decorView).filterIsInstance<Button>().none { it.isShown && it.text.toString() == "Answer" })
        }
        assertReadOnly()
        val single = question.copy(multiSelect = false, truncated = true)
        PhoneScreenFixture.latest = listOf(single)
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(single), true)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(3) { drainBackground() }
        assertReadOnly()
        assertTrue(hasText(R.string.phone_interaction_incomplete))
        val ambiguous = single.copy(truncated = false, options = listOf(PhoneControlOption("Blue", "first", ""), PhoneControlOption("Blue", "second", "")))
        PhoneScreenFixture.latest = listOf(ambiguous)
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(ambiguous), false)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(3) { drainBackground() }
        assertReadOnly()
    }

    @Test
    fun bundledAndIndependentQuestionsRemainSeparate() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val bundled = capturedQuestions()
        assertEquals(listOf(false, true, false), bundled.map { it.multiSelect })
        val independent = bundled.first().copy(seq = 4, requestId = "independent")
        val entries = bundled + independent
        PhoneScreenFixture.latest = entries
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(entries, false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()

        val current = views(activity.window.decorView)
            .dropWhile { (it as? TextView)?.text.toString() != activity.getString(R.string.phone_current_interactions) }
            .drop(1)
            .takeWhile { (it as? TextView)?.text.toString() != activity.getString(R.string.phone_history_heading) }
            .toList()
        for ((index, question) in bundled.withIndex()) {
            val heading = activity.getString(R.string.phone_question, question.seq, question.question)
            val next = entries[index + 1]
            val nextHeading = activity.getString(R.string.phone_question, next.seq, next.question)
            val questionViews = current.dropWhile { (it as? TextView)?.text.toString() != heading }.drop(1)
                .takeWhile { (it as? TextView)?.text.toString() != nextHeading }
            assertTrue("question $heading", current.any { it is TextView && it.isShown && it.text.toString() == heading })
            for (option in question.options) {
                val text = option.label + (if (option.description.isEmpty()) "" else " – ${option.description}") +
                    if (option.preview.isEmpty()) "" else "\n${option.preview}"
                val label = questionViews.filterIsInstance<TextView>().single { it.isShown && it.text.toString() == text }
                assertTrue(label is android.widget.CompoundButton)
            }
        }
        val answers = current.filterIsInstance<Button>().filter { it.isShown && it.text.toString() == activity.getString(R.string.phone_answer) }
        assertEquals(2, answers.size)
        assertFalse(current.filterIsInstance<TextView>().any {
            it.isShown && it.text.toString() == "Chat about this and Skip interview do not include notes."
        })
        assertTrue(answers.none { it.isEnabled })
        assertEquals(0, PhoneScreenFixture.answerCalls)
        assertTrue(store.pendingForAdmission().isEmpty())

        val independentCard = answers.last().parent as ViewGroup
        views(independentCard).filterIsInstance<RadioButton>().single { it.text.toString().contains("Blue") }.performClick()
        assertTrue(answers.last().isEnabled)
        assertFalse(answers.first().isEnabled)
        assertEquals(0, PhoneScreenFixture.answerCalls)
        answers.last().performClick()
        repeat(4) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.answerCalls)
        assertEquals(independent.seq to 1, PhoneScreenFixture.answered)
        assertEquals(1, store.pendingForAdmission().size)
    }

    @Test
    fun bundledQuestionsShowAnswerStorageWarning() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val bundled = capturedQuestions()
        PhoneScreenFixture.latest = bundled
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(bundled, false)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", PendingPhoneActionStore(activity, { throw IOException("fixture unavailable") }))
        openFixtureAccess()
        assertTrue(hasText(R.string.phone_answer_storage_unavailable))

        val entries = bundled + bundled.first().copy(seq = 4, requestId = "independent")
        PhoneScreenFixture.latest = entries
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(entries, false)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(3) { drainBackground() }
        assertTrue(hasText(R.string.phone_answer_storage_unavailable))
        assertTrue(views(activity.window.decorView).filterIsInstance<Button>().filter { it.isShown && it.text.toString() == "Answer" }.none { it.isEnabled })
    }

    @Test
    fun answerIsDisabledWhenPendingIdentityCannotBeRead() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val question = PhoneControlEntry.Question(1, "request-1", "Which color?", listOf(
            PhoneControlOption("Blue", "", ""),
        ), false, false, "default")
        PhoneScreenFixture.latest = listOf(question)
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(question), false)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", PendingPhoneActionStore(activity, { throw IOException("fixture unavailable") }))
        openFixtureAccess()
        val choice = views(activity.window.decorView).filterIsInstance<RadioButton>().single { it.isShown }
        assertFalse(choice.isEnabled)
        assertFalse(buttonText("Answer").isEnabled)
        assertTrue(visibleText("Answer history unavailable. Refresh to check again."))
    }

    @Test
    fun structuredQuestionSetSendsSelectionsAndFreeformTogether() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val questions = listOf(
            PhoneControlEntry.Question(10, "set", "Color?", listOf(PhoneControlOption("Blue", "cool", "preview")), false, false, "plan"),
            PhoneControlEntry.Question(11, "set", "Features?", listOf(PhoneControlOption("Fast", "", ""), PhoneControlOption("Durable", "", "")), true, false, "plan"),
            PhoneControlEntry.Question(12, "set", "Anything else?", emptyList(), false, false, "plan"),
        )
        PhoneScreenFixture.latest = questions
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(questions, false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.isShown && it.text.toString() == "Chat about this and Skip interview do not include notes."
        })
        val blue = views(activity.window.decorView).filterIsInstance<RadioButton>().single { it.isShown && it.text.toString().contains("Blue") }
        blue.performClick()
        assertTrue(blue.isChecked)
        val checks = views(activity.window.decorView).filterIsInstance<CheckBox>().filter { it.isShown }.toList()
        checks.single { it.text.toString().contains("Fast") }.performClick()
        checks.single { it.text.toString().contains("Durable") }.performClick()
        buttonText("Clear selection").performClick()
        assertFalse(blue.isChecked)
        assertTrue(checks.all { it.isChecked })
        blue.performClick()
        val notes = questionNotes()
        assertEquals(3, notes.size)
        notes[2].setText("Extra")
        buttonText("Answer").performClick()
        repeat(4) { drainBackground() }
        val (sequence, json) = requireNotNull(PhoneScreenFixture.reviewedPlan)
        assertEquals(10L, sequence)
        val response = JSONObject(json)
        assertEquals("accepted", response.getString("outcome"))
        val selections = response.getJSONArray("selections")
        assertEquals(1, selections.getJSONObject(0).getJSONArray("options").getInt(0))
        assertEquals(2, selections.getJSONObject(1).getJSONArray("options").length())
        assertEquals("Extra", selections.getJSONObject(2).getString("notes"))
        assertFalse(store.pending().toString().contains("Extra"))
    }

    @Test
    fun choicesAreSeparatedFromTheirExplanationLiveAndInHistory() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val question = PhoneControlEntry.Question(1, "request-1", "Which road?", listOf(
            PhoneControlOption("North", "Shorter", ""), PhoneControlOption("South", "Dry", "map"),
            PhoneControlOption("West", "", ""),
        ), false, false, "default")
        PhoneScreenFixture.latest = listOf(question)
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(question), false)
        PhoneScreenFixture.sessionStatus = "prompting"
        openTextDraftSession(textDraftIntent())
        val expected = listOf("North – Shorter", "South – Dry\nmap", "West")
        assertEquals(expected, views(activity.window.decorView).filterIsInstance<RadioButton>()
            .filter { it.isShown }.map { it.text.toString() }.toList())
        assertEquals(1, visibleLabels(activity.conversation).count { it == "Your notes" })
        assertNull(questionNotes().single().hint)

        PhoneScreenFixture.currentInteractions = null
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(3) { drainBackground() }
        assertTrue(views(activity.window.decorView).filterIsInstance<RadioButton>().none { it.isShown })
        val history = visibleLabels(activity.conversation).joinToString("\n")
        assertTrue(history, history.contains(expected.joinToString("\n")))
    }

    @Test
    fun oversizedQuestionAnswerExplainsTheLimitAndStillAllowsCancellation() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val questions = (1L..9L).map {
            PhoneControlEntry.Question(it, "set", "Question $it", emptyList(), false, false, "default")
        }
        PhoneScreenFixture.latest = questions
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(questions, false)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", disposablePendingStore())
        openFixtureAccess()
        val notes = questionNotes()
        assertEquals(9, notes.size)
        notes.forEach { it.setText("x".repeat(500)) }
        assertTrue(hasText(R.string.phone_question_too_large))
        assertFalse(buttonText("Answer").isEnabled)
        assertTrue(buttonText("Cancel question").isEnabled)
        buttonText("Cancel question").performClick()
        repeat(4) { drainBackground() }
        assertEquals("cancelled", JSONObject(requireNotNull(PhoneScreenFixture.reviewedPlan).second).getString("outcome"))
    }

    @Test
    fun planReviewRequiresAnExplicitOutcomeAndKeepsFeedbackOutOfTheJournal() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val plan = PhoneControlEntry.Plan(12, "plan-request", "Review this exact plan", false)
        PhoneScreenFixture.latest = listOf(plan)
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(plan), false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess(act = false)
        assertEquals(1, visibleLabels(activity.conversation).count { it.contains(plan.text) })
        assertTrue(visibleText("Waiting for your answer"))
        val answer = buttonText("Answer")
        assertFalse(answer.isEnabled)
        views(activity.window.decorView).filterIsInstance<RadioButton>().single { it.isShown && it.text.toString() == "Request changes" }.performClick()
        draftInput(R.string.phone_plan_feedback).setText("Please revise step two")
        assertTrue(answer.isEnabled)
        assertEquals(0, PhoneScreenFixture.answerCalls)
        answer.performClick()
        repeat(4) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.prompts)
        assertTrue(store.pendingForAdmission().isEmpty())
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(4) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.answerCalls)
        assertFalse(PhoneScreenFixture.answerOnMain)
        val (sequence, json) = requireNotNull(PhoneScreenFixture.reviewedPlan)
        assertEquals(12L, sequence)
        assertEquals("cancelled", JSONObject(json).getString("outcome"))
        assertEquals("Please revise step two", JSONObject(json).getString("feedback"))
        assertFalse(store.pending().toString().contains("Please revise"))
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w320dp-h640dp-port-xhdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun largeReviewChoicesWrapAndCancelDoesNothing() {
        controller.close()
        RuntimeEnvironment.setFontScale(2f)
        create()
        val review = AlertDialog.Builder(activity)
            .setTitle(R.string.phone_stop)
            .setMessage(R.string.phone_stop_review)
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton("Stop current work and do this next") { _, _ -> error("acted") }
            .create()
        activity.showReview(review)
        val stop = review.getButton(DialogInterface.BUTTON_POSITIVE)
        val cancel = review.getButton(DialogInterface.BUTTON_NEGATIVE)
        val root = requireNotNull(review.window).decorView
        root.measure(View.MeasureSpec.makeMeasureSpec(root.dp(320), View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(root.dp(600), View.MeasureSpec.EXACTLY))
        root.layout(0, 0, root.measuredWidth, root.measuredHeight)
        assertTrue("lines=${stop.lineCount} w=${stop.width} size=${stop.textSize}", stop.lineCount > 1)
        assertTrue("clipped ${stop.layout.height} of ${stop.height}",
            stop.layout.height <= stop.height - stop.compoundPaddingTop - stop.compoundPaddingBottom)
        assertTrue("buttons must stack", stop.top >= cancel.bottom || cancel.top >= stop.bottom)
        cancel.performClick()
        drain()
        assertFalse(review.isShowing)
        assertEquals(0, PhoneScreenFixture.prompts)
    }

    @Test
    fun stopRequiresReviewAndLostReplyDoesNotResend() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionStatus = "prompting"
        PhoneScreenFixture.stopTurnId = "ab".repeat(16)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess(act = false)
        buttonText("Stop Session").performClick()
        assertEquals(0, PhoneScreenFixture.stopCalls)
        val review = ShadowAlertDialog.getLatestAlertDialog()
        val stop = review.getButton(DialogInterface.BUTTON_POSITIVE)
        val cancel = review.getButton(DialogInterface.BUTTON_NEGATIVE)
        assertTrue(requireNotNull(review.window).attributes.flags and android.view.WindowManager.LayoutParams.FLAG_SECURE != 0)
        assertTrue(stop.minHeight >= stop.dp(58))
        assertTrue(cancel.minHeight >= cancel.dp(52))
        assertTrue(stop.maxLines > 1 && cancel.maxLines > 1)
        assertEquals(android.graphics.Color.WHITE, stop.currentTextColor)
        assertEquals(android.graphics.Color.BLACK or INK, cancel.currentTextColor)
        stop.performClick()
        repeat(4) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.prompts)
        assertTrue(store.pendingForAdmission().isEmpty())
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(4) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.stopCalls)
        assertEquals(PhoneScreenFixture.stopTurnId, PhoneScreenFixture.stoppedTurnId)
        assertFalse(PhoneScreenFixture.stopOnMain)
        assertEquals(9, store.pending().single().action)
        assertFalse(buttonText("Stop Session").isEnabled)
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        assertEquals(1, PhoneScreenFixture.stopCalls)
        assertTrue(PhoneScreenFixture.evidenceOperationIds.contains(store.pending().single().operationId))
        assertFalse(buttonText("Stop Session").isEnabled)
        PhoneScreenFixture.evidenceState = PhoneActionState.DETAILS_REMOVED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(5) { drainBackground() }
        assertFalse(buttonText("Stop Session").isEnabled)
        buttonText("Stop Session").performClick()
        assertEquals(1, PhoneScreenFixture.stopCalls)
        assertEquals(1, store.pending().size)
    }

    private fun textDraftIntent() = Intent(activity, PhoneControlActivity::class.java)
        .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
        .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))

    private fun openTextDraftSession(intent: Intent, pending: PendingPhoneActionStore? = null): PendingPhoneActionStore {
        controller.close()
        create(intent)
        val store = pending ?: disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess(act = false)
        activity.reconciliation.scheduleReconciliation(0)
        repeat(6) { drainBackground() }
        return store
    }

    private fun replyInput(): EditText {
        if (!button(R.string.phone_send).isShown && visibleText("Reply")) shownButtonText("Reply").performClick()
        return draftInput(R.string.phone_send_hint)
    }

    private fun draftInput(hint: Int): EditText = views(activity.window.decorView).filterIsInstance<EditText>()
        .single { it.isShown && boxName(it) == activity.getString(hint) }

    /** What a screen reader calls this box: the visible label that names it, else its own hint. */
    private fun boxName(input: EditText): String? = views(input.rootView).filterIsInstance<TextView>()
        .singleOrNull { it.isShown && input.id != View.NO_ID && it.labelFor == input.id }?.text?.toString()
        ?: input.hint?.toString()

    private fun replaceEditor(index: Int = 0): EditText {
        views(activity.window.decorView).filterIsInstance<Button>()
            .filter { it.isShown && it.text.toString() == activity.getString(R.string.phone_queue_manage) }.toList()[index].performClick()
        val choices = ShadowAlertDialog.getLatestAlertDialog().listView
        val replace = (0 until choices.count).single { choices.getItemAtPosition(it).toString() == activity.getString(R.string.phone_queue_replace) }
        choices.performItemClick(choices.getChildAt(replace), replace, choices.getItemIdAtPosition(replace))
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        return views(requireNotNull(dialog.window).decorView).filterIsInstance<EditText>().single()
    }

    private fun durableEditorTexts(): Set<String> = durableDraftListing().drafts.map { it.text }.toSet()

    private fun durableDraftListing(): PhoneDraftListing {
        lateinit var listing: PhoneDraftListing
        val thread = Thread {
            listing = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
                .list(SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES"))
        }
        thread.start()
        thread.join()
        assertTrue(listing.damaged.isEmpty())
        return listing
    }

    private fun recoverQueueDialog(): AlertDialog {
        shownButtonText("Recover queue replacement").performClick()
        val dialog = requireNotNull(ShadowAlertDialog.getLatestAlertDialog())
        assertTrue(dialog.isShowing)
        assertTrue(requireNotNull(dialog.window).attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        return dialog
    }

    private fun queueDialogInput(dialog: AlertDialog): EditText =
        views(requireNotNull(dialog.window).decorView).filterIsInstance<EditText>().single()

    private fun queueDialogText(dialog: AlertDialog, text: String): TextView =
        views(requireNotNull(dialog.window).decorView).filterIsInstance<TextView>()
            .single { it.isShown && it.text.toString() == text }

    private fun previousQueueChange(dialog: AlertDialog, text: String, status: String): ViewGroup {
        val heading = queueDialogText(dialog, "Previous change")
        val card = heading.parent as ViewGroup
        // Robolectric's AlertDialog decor is unattached. Check the heading
        // property and reading order directly on the views.
        assertTrue(heading.isAccessibilityHeading)
        assertTrue(card.background != null)
        val body = views(card).filterIsInstance<TextView>().single { it.text.toString() == text }
        assertFalse(body is EditText)
        assertTrue(body.isTextSelectable)
        assertFalse(body.isSaveEnabled)
        val ordered = views(requireNotNull(dialog.window).decorView).filter { it.isShown }.toList()
        assertTrue(ordered.indexOf(heading) < ordered.indexOf(queueDialogText(dialog, status)))
        assertTrue(ordered.indexOf(queueDialogText(dialog, status)) < ordered.indexOf(body))
        assertTrue(ordered.indexOf(body) < ordered.indexOf(queueDialogInput(dialog)))
        return card
    }

    @Test
    fun queuePlanAndQuestionTextSurviveFreshActivityAndGoneTargets() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(7, true, false,
            listOf(PhoneQueueEntry("ab".repeat(16), "waiting", false), PhoneQueueEntry("ac".repeat(16), "other", false)), null, null)
        val plan = PhoneControlEntry.Plan(12, "plan-request", "Review this plan", false)
        val questions = listOf(
            PhoneControlEntry.Question(13, "set", "First?", emptyList(), false, false, "default"),
            PhoneControlEntry.Question(14, "set", "Second?", emptyList(), false, false, "default"),
        )
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(plan) + questions, false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        replyInput().setText("ordinary composer")
        views(activity.window.decorView).filterIsInstance<RadioButton>()
            .single { it.isShown && it.text.toString() == "Request changes" }.performClick()
        draftInput(R.string.phone_plan_feedback).setText("saved plan feedback")
        views(activity.window.decorView).filterIsInstance<EditText>()
            .filter { it.isShown && boxName(it) == activity.getString(R.string.phone_question_notes) }
            .toList().forEachIndexed { index, input -> input.setText("saved question ${index + 1}") }
        for (index in 0..1) {
            replaceEditor(index).setText("saved replace ${index + 1}")
            ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_NEUTRAL).performClick()
            repeat(4) { drainBackground() }
        }
        val expected = setOf("ordinary composer", "saved plan feedback", "saved question 1", "saved question 2", "saved replace 1", "saved replace 2")
        assertEquals(expected, durableEditorTexts())
        assertTrue(store.pendingForAdmission().isEmpty())

        // Construct a fresh Activity, not a retained non-configuration instance.
        openTextDraftSession(intent, store)
        assertEquals("ordinary composer", replyInput().text.toString())
        assertEquals("saved plan feedback", draftInput(R.string.phone_plan_feedback).text.toString())
        val notes = views(activity.window.decorView).filterIsInstance<EditText>()
            .filter { it.isShown && boxName(it) == activity.getString(R.string.phone_question_notes) }.toList()
        assertEquals(listOf("saved question 1", "saved question 2"), notes.map { it.text.toString() })
        for (index in 0..1) {
            assertEquals("saved replace ${index + 1}", replaceEditor(index).text.toString())
            ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_NEUTRAL).performClick()
            shadowOf(Looper.getMainLooper()).idle()
        }
        PhoneScreenFixture.sessionQueue = PhoneScreenFixture.sessionQueue?.copy(revision = 8, entries = emptyList())
        PhoneScreenFixture.currentInteractions = null
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(6) { drainBackground() }
        openWorkspaceTool("Saved")
        repeat(3) { drainBackground() }
        val rows = activity.savedRows("Drafts")
        val detached = rows.single { it.contentDescription.toString().contains("Question notes") && it.contentDescription.toString().contains("13") }
        assertTrue(detached.source.target.subjectId == "bb".repeat(16))
        detached.performClick()
        assertEquals("saved question 1", views(activity.conversation).filterIsInstance<EditText>().single().text.toString())
        assertEquals(expected, durableEditorTexts())
        assertEquals(0, PhoneScreenFixture.queueCalls)
        assertEquals(0, PhoneScreenFixture.answerCalls)
        assertTrue(store.pendingForAdmission().isEmpty())
    }

    private fun submitTextAction(click: () -> Unit) {
        val prompts = PhoneScreenFixture.prompts
        click()
        shadowOf(Looper.getMainLooper()).idle()
        repeat(4) { drainBackground() }
        if (PhoneScreenFixture.prompts > prompts) {
            requireNotNull(PhoneScreenFixture.prompt).invoke(null)
            repeat(6) { drainBackground() }
        }
    }

    private fun reconcileTextActions() {
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(8) { drainBackground() }
    }

    private fun questionNotes(root: View = activity.window.decorView): List<EditText> =
        views(root).filterIsInstance<EditText>()
            .filter { it.isShown && boxName(it) == activity.getString(R.string.phone_question_notes) }.toList()

    private fun previousAnswerText(input: EditText, heading: String, text: String, status: String): ViewGroup {
        val ordered = views(input.parent as ViewGroup).filterIsInstance<TextView>().filter { it.isShown }.toList()
        val title = ordered.single { it.text.toString() == heading }
        val card = title.parent as ViewGroup
        val body = views(card).filterIsInstance<TextView>().single { it.text.toString() == text }
        val state = views(card).filterIsInstance<TextView>().single { it.text.toString() == status }
        assertTrue(title.isAccessibilityHeading)
        assertTrue(card.background != null)
        assertFalse(body is EditText)
        assertTrue(body.isTextSelectable)
        assertFalse(body.isSaveEnabled)
        assertTrue(ordered.indexOf(title) < ordered.indexOf(state))
        assertTrue(ordered.indexOf(state) < ordered.indexOf(body))
        assertTrue(ordered.indexOf(body) < ordered.indexOf(input))
        return card
    }

    private fun assertTypedAnswer(pending: PendingPhoneAction, sequence: Long, response: String,
        references: List<PhoneSubmittedDraft>, revision: Long = PhoneScreenFixture.revision) {
        val reviewed = requireNotNull(PhoneScreenFixture.reviewedPlan)
        assertEquals(sequence, reviewed.first)
        assertEquals(response, reviewed.second)
        assertEquals(phoneControlHex(MessageDigest.getInstance("SHA-256")
            .digest(phoneControlInteractionPayload(sequence, JSONObject(response)))), pending.payloadHash)
        assertEquals(4, pending.action)
        assertEquals("aa".repeat(16), pending.controllerId)
        assertEquals("bb".repeat(16), pending.subjectId)
        assertEquals(revision, pending.expectedRevision)
        assertEquals(PhoneScreenFixture.grant.receiverIdentity, pending.receiverIdentity)
        assertEquals(PhoneScreenFixture.grant.grantId, pending.grantId)
        assertEquals(requireNotNull(PhoneScreenFixture.lastActPeriod).periodId, pending.periodId)
        assertEquals(references, pending.textDrafts)
        assertFalse(PhoneScreenFixture.answerOnMain)
        assertEquals(1, PhoneScreenFixture.answerCalls)
        assertEquals(0, PhoneScreenFixture.sendCalls + PhoneScreenFixture.queueCalls + PhoneScreenFixture.stopCalls)
    }

    private fun PhoneDraftListing.textReference(kind: PhoneDraftInput, sequence: Long): PhoneSubmittedDraft {
        val draft = drafts.single { it.editor == PhoneDraftEditor(kind, sequence.toString()) }
        val id = activity.draftStore.id(draft.source, draft.editor)
        return PhoneSubmittedDraft(id, revisions.getValue(id))
    }

    private fun recoverAnswer(label: String): AlertDialog {
        openWorkspaceTool("Saved")
        repeat(3) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<PhoneSavedRow>().single {
            it.isShown && it.contentDescription.contains(label.substringBefore('\n')) && it.source.target.subjectId == "bb".repeat(16)
        }.performClick()
        return requireNotNull(ShadowAlertDialog.getLatestAlertDialog()).also {
            assertTrue(it.isShowing)
            assertTrue(requireNotNull(it.window).attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
            assertNull(it.getButton(DialogInterface.BUTTON_POSITIVE)?.takeIf { button -> button.isShown })
        }
    }

    private fun assertForwardFocus(dialog: AlertDialog, vararg controls: View) {
        val focusable = arrayListOf<View>()
        requireNotNull(dialog.window).decorView.addFocusables(focusable, View.FOCUS_FORWARD, View.FOCUSABLES_ALL)
        assertEquals(controls.toList(), focusable.filter { it is Button || it is EditText })
    }

    private fun assertTouchControl(control: TextView, label: String) {
        val density = activity.resources.displayMetrics.density
        val widthMode = if (control.layoutParams.width == ViewGroup.LayoutParams.MATCH_PARENT)
            View.MeasureSpec.EXACTLY else View.MeasureSpec.AT_MOST
        control.measure(View.MeasureSpec.makeMeasureSpec((280 * density).toInt(), widthMode), View.MeasureSpec.UNSPECIFIED)
        val minimum = (48 * density).toInt()
        assertTrue("$label ${control.measuredWidth} x ${control.measuredHeight}",
            control.measuredHeight >= minimum && control.measuredWidth >= minimum)
        val node = control.createAccessibilityNodeInfo()
        assertTrue("$label focusable", control.isFocusable)
        assertTrue("$label clickable", control.isShown && control.isClickable)
        assertEquals(label, if (control is EditText) boxName(control) else control.text.toString())
        assertTrue(label, if (control is EditText) node.isEditable else node.text.toString().equals(label, ignoreCase = true))
    }

    private fun assertRecovery(dialog: AlertDialog, source: String, hint: String, effect: String): EditText {
        val close = dialog.getButton(DialogInterface.BUTTON_NEUTRAL)
        assertEquals("Close", close.text.toString())
        assertTouchControl(close, "Close")
        assertFalse(dialog.getButton(DialogInterface.BUTTON_NEGATIVE).isShown)
        assertNull(dialog.getButton(DialogInterface.BUTTON_POSITIVE)?.takeIf { it.isShown })
        val input = queueDialogInput(dialog)
        assertTouchControl(input, hint)
        val ordered = views(requireNotNull(dialog.window).decorView).filterIsInstance<TextView>().filter { it.isShown }.toList()
        val explanation = ordered.single { it.text.startsWith(effect) }
        assertTrue(explanation.isImportantForAccessibility)
        assertTrue(explanation.createAccessibilityNodeInfo().text.contains("Close sends nothing."))
        assertTrue(explanation.text.contains("After editing, check for “Saved on this phone” before closing."))
        val origin = ordered.single { it.text.toString() == source }
        assertTrue(ordered.indexOf(explanation) < ordered.indexOf(origin))
        assertTrue(ordered.indexOf(origin) < ordered.indexOf(input))
        val label = ordered.single { it.isAccessibilityHeading && it.text.toString() == hint }
        assertEquals(input.id, label.labelFor)
        assertTrue(ordered.indexOf(label) < ordered.indexOf(input))
        assertTrue(ordered.indexOf(input) < ordered.indexOf(close))
        val actions = ordered.filter { it is Button && it.isEnabled || it is EditText }
        assertEquals(listOf(input, close), actions.takeLast(2))
        assertForwardFocus(dialog, *actions.toTypedArray())
        return input
    }

    @Test
    @Config(sdk = [30, 34, 37])
    fun detachedPlanFeedbackStaysSeparateAfterClose() = checkDetachedAnswer(plan = true)

    @Test
    @Config(sdk = [30, 34, 37])
    fun detachedQuestionNotesExplainCopyAndStaySeparateAfterClose() = checkDetachedAnswer(plan = false)

    private fun checkDetachedAnswer(plan: Boolean) {
        shadowOf(RuntimeEnvironment.getApplication()).grantPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionStatus = "prompting"
        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        val entries = if (plan) listOf(PhoneControlEntry.Plan(2, "plan", "Review plan", false))
            else capturedQuestions().map { it.copy(seq = it.seq + 1) }
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(entries, false)
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        val original = if (plan) " prior feedback " else " prior note "
        val newer = " newer local text "
        if (plan) {
            buttonText("Request changes").performClick()
            draftInput(R.string.phone_plan_feedback).setText(original)
        } else {
            val checks = views(activity.window.decorView).filterIsInstance<CheckBox>().filter { it.isShown }.toList()
            checks.first().performClick()
            checks.last().performClick()
            questionNotes()[1].setText(original)
        }
        repeat(4) { drainBackground() }
        val listing = durableDraftListing()
        val reference = if (plan) listing.textReference(PhoneDraftInput.PLAN, 2) else listing.textReference(PhoneDraftInput.QUESTION, 3)
        submitTextAction { button(R.string.phone_answer).performClick() }
        val pending = store.pending().single()
        val response = if (plan) """{"outcome":"cancelled","feedback":"$original"}"""
            else """{"outcome":"accepted","selections":[{"options":[]},{"options":[1,3],"notes":"$original"},{"options":[]}]}"""
        assertTypedAnswer(pending, 2, response, listOf(reference))
        PhoneScreenFixture.currentInteractions = null
        PhoneScreenFixture.sessionStatus = "ready"
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(6) { drainBackground() }
        val bytes = pendingCiphertext()
        val prompts = PhoneScreenFixture.prompts
        val title = if (plan) "Plan feedback · Plan #2" else "Question notes · Question #3"
        val source = listing.drafts.single().source
        val label = activity.getString(R.string.phone_text_draft_source, title, source.name, source.agent, source.project,
            pending.receiverIdentity, pending.controllerId, pending.subjectId)
        fun open(expected: String): AlertDialog {
            val dialog = recoverAnswer(label)
            val input = assertRecovery(dialog, label, if (plan) "Your feedback" else "Your notes",
                if (plan) "New feedback is for this phone only, separate from any earlier answer." else "New notes are for this phone only, separate from any earlier answer.")
            assertEquals(expected, input.text.toString())
            val card = previousAnswerText(input, if (plan) "Previous feedback" else "Previous notes", original,
                "Accepted. Delivery not confirmed.")
            val copy = queueDialogText(dialog, "Copy to box") as Button
            val remove = queueDialogText(dialog, "Remove saved copy")
            assertTouchControl(remove, "Remove saved copy")
            assertTrue(copy.parent === card && remove.parent === card)
            assertTrue(card.indexOfChild(copy) < card.indexOfChild(remove))
            assertEquals(expected.isEmpty(), copy.isEnabled)
            if (expected.isEmpty()) {
                assertTouchControl(copy, "Copy to box")
            } else {
                assertFalse(copy.createAccessibilityNodeInfo().isEnabled)
            }
            return dialog
        }
        val first = open("")
        queueDialogInput(first).setText(newer)
        assertTrue(queueDialogText(first, "Saving on this phone…").isShown)
        first.getButton(DialogInterface.BUTTON_NEUTRAL).performClick()
        repeat(5) { drainBackground() }
        assertFalse(first.isShowing)
        assertEquals(listing.drafts.single().copy(text = newer), durableDraftListing().drafts.single())
        val restarted = restartTextDraftSession(intent)
        val second = open(newer)
        val copy = queueDialogText(second, "Copy to box") as Button
        val card = copy.parent as ViewGroup
        val reason = card.getChildAt(card.indexOfChild(copy) - 1) as TextView
        assertTrue(reason.isShown)
        assertEquals("The box already has text. Copy to box needs an empty box. To keep your edits, select and copy the previous text above.",
            reason.createAccessibilityNodeInfo().text.toString())
        copy.performClick()
        val input = queueDialogInput(second)
        assertEquals(newer, input.text.toString())
        input.text.clear()
        assertFalse(copy.isEnabled)
        repeat(4) { drainBackground() }
        assertFalse(reason.isShown)
        assertTrue(copy.isEnabled)
        copy.performClick()
        repeat(4) { drainBackground() }
        assertEquals(original, input.text.toString())
        assertFalse(second.getButton(DialogInterface.BUTTON_NEGATIVE).isShown)
        second.getButton(DialogInterface.BUTTON_NEUTRAL).performClick()
        repeat(5) { drainBackground() }
        val after = durableDraftListing()
        assertEquals(original, after.drafts.single().text)
        assertEquals(listing.drafts.single(), after.submissions.getValue(reference).copy(submitted = null))
        assertEquals(listOf(pending), restarted.pending())
        assertTrue(bytes.contentEquals(pendingCiphertext()))
        assertEquals(prompts, PhoneScreenFixture.prompts)
        assertEquals(1, PhoneScreenFixture.answerCalls)
        assertEquals(0, PhoneScreenFixture.sendCalls + PhoneScreenFixture.queueCalls + PhoneScreenFixture.stopCalls)
    }

    @Test
    @Config(sdk = [30, 34, 37])
    fun detachedThirdQueueReplacementReopensFromTwoSourcesWithoutRetargeting() {
        shadowOf(RuntimeEnvironment.getApplication()).grantPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionStatus = "running"
        PhoneScreenFixture.stopTurnId = "ac".repeat(16)
        val waiting = (1..20).map { PhoneQueueEntry(it.toString(16).padStart(32, '0'), "waiting $it", false) }
        val queue = PhoneSessionQueue(28, false, false, waiting,
            PhoneQueueActive(PhoneQueueEntry("cd".repeat(16), "current work", false), "dispatched"), null)
        PhoneScreenFixture.sessionQueue = queue
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        replyInput().setText("separate composer")
        val text = " review the outline "
        for (index in listOf(0, 2)) {
            replaceEditor(index).setText(if (index == 2) text else "other edit")
            val live = ShadowAlertDialog.getLatestAlertDialog()
            assertEquals("Replace", live.getButton(DialogInterface.BUTTON_POSITIVE).text.toString())
            val keep = live.getButton(DialogInterface.BUTTON_NEUTRAL)
            assertEquals("Keep", keep.text.toString())
            keep.performClick()
            repeat(4) { drainBackground() }
        }
        val original = durableDraftListing()
        val source = original.drafts.single { it.editor?.targetId == waiting[2].id }.source
        val label = activity.getString(R.string.phone_text_draft_source, "Queue replacement · Entry ${waiting[2].id}",
            source.name, source.agent, source.project, PhoneScreenFixture.grant.receiverIdentity, "aa".repeat(16), "bb".repeat(16))
        fun recover() {
            openWorkspaceTool("Saved")
            repeat(3) { drainBackground() }
            views(activity.window.decorView).filterIsInstance<PhoneSavedRow>().single {
                it.isShown && !it.contentDescription?.toString().orEmpty().contains("Queue replacement")
            }.performClick()
            assertTrue(visibleText(activity.getString(R.string.phone_next_draft_saved)))
            val picker = recoverQueueDialog().listView
            assertEquals(2, picker.count)
            val index = (0 until picker.count).single { picker.getItemAtPosition(it).toString() == label }
            picker.performItemClick(picker.getChildAt(index), index, picker.getItemIdAtPosition(index))
            val editor = ShadowAlertDialog.getLatestAlertDialog()
            val input = assertRecovery(editor, label, "New text for waiting message",
                "Edits are for this phone only. No waiting message changes.")
            assertEquals(text, input.text.toString())
            val labels = visibleLabels(requireNotNull(editor.window).decorView)
            assertTrue(labels.any { it.contains("If this entry is still waiting, open its Session, tap the three dots on that message, then Replace. Check the Entry ID and review the saved text. Tap Replace only if both match.") })
            assertFalse("Previous change" in labels || "Replace" in labels)
            editor.getButton(DialogInterface.BUTTON_NEUTRAL).performClick()
            repeat(4) { drainBackground() }
            assertFalse(editor.isShowing)
            assertEquals(original.drafts.toSet(), durableDraftListing().drafts.toSet())
        }
        recover()
        assertEquals(queue, PhoneScreenFixture.sessionQueue)
        fun review(index: Int, entry: PhoneQueueEntry, expected: String) {
            assertEquals(expected, replaceEditor(index).text.toString())
            val live = ShadowAlertDialog.getLatestAlertDialog()
            assertTrue(queueDialogText(live, "Queue replacement · Entry ${entry.id}").isShown)
            assertEquals("Replace", live.getButton(DialogInterface.BUTTON_POSITIVE).text.toString())
            live.cancel()
            shadowOf(Looper.getMainLooper()).idle()
        }
        val reordered = queue.copy(revision = 29, entries = waiting.toMutableList().apply { add(3, removeAt(2)) })
        PhoneScreenFixture.sessionQueue = reordered
        openTextDraftSession(intent, store)
        review(2, waiting[3], "")
        shownButtonText("Show 17 more").performClick()
        review(3, waiting[2], text)
        assertEquals(reordered, PhoneScreenFixture.sessionQueue)
        val changed = queue.copy(revision = 30, entries = waiting.filterIndexed { index, _ -> index != 2 })
        PhoneScreenFixture.sessionQueue = changed
        openTextDraftSession(intent, store)
        review(2, waiting[3], "")
        recover()
        assertEquals(changed, PhoneScreenFixture.sessionQueue)
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.prompts + PhoneScreenFixture.queueCalls + PhoneScreenFixture.sendCalls)
    }

    @Test
    fun screenOffBeforeTextWritesRunRetainsEverySealedEditWithoutPlaintextViews() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(7, true, false,
            listOf(PhoneQueueEntry("ab".repeat(16), "waiting", false)), null, null)
        val plan = PhoneControlEntry.Plan(12, "plan-request", "Review plan", false)
        val question = PhoneControlEntry.Question(13, "question-request", "Anything else?", emptyList(), false, false, "default")
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(plan, question), false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val store = openTextDraftSession(textDraftIntent())
        val prompts = PhoneScreenFixture.prompts
        buttonText("Request changes").performClick()
        val feedback = draftInput(R.string.phone_plan_feedback).apply { setText("latest feedback") }
        val notes = draftInput(R.string.phone_question_notes).apply { setText("latest notes") }
        val replacement = replaceEditor().apply { setText("latest replacement") }
        // The executor has not saved any of these edits at screen-off.
        screenOff()
        assertTrue(listOf(feedback, notes, replacement).all { it.text.isEmpty() })
        assertFalse(activity.textDrafts.available)
        repeat(4) { drainBackground() }
        assertEquals(setOf("latest feedback", "latest notes", "latest replacement"), durableEditorTexts())
        openFixtureAccess(act = false)
        assertEquals("latest feedback", draftInput(R.string.phone_plan_feedback).text.toString())
        assertEquals("latest notes", draftInput(R.string.phone_question_notes).text.toString())
        assertEquals("latest replacement", replaceEditor().text.toString())
        assertEquals(prompts, PhoneScreenFixture.prompts)
        assertTrue(store.pendingForAdmission().isEmpty())
    }

    @Test
    fun editorSaveAtSharedDraftLimitCannotReserveAnAction() {
        val root = File(activity.filesDir, "phone-drafts-v1")
        val secret = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
        var failure: Throwable? = null
        val thread = Thread {
            try {
                val drafts = PhoneDraftStore(root)
                for (index in 1..PhoneDraftStore.MAX_DRAFTS) {
                    val source = PhoneOfflineSource(PhoneScreenFixture.grant.receiverIdentity,
                        PhoneControlTarget("aa".repeat(16), "%032x".format(index)), "", "", "")
                    assertEquals(PhoneDraftSave.SAVED, drafts.save(PhoneDraft(source, "retained", emptyList()), secret) { true })
                }
            } catch (error: Throwable) { failure = error }
        }
        thread.start()
        thread.join()
        failure?.let { throw AssertionError(it) }
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(7, true, false,
            listOf(PhoneQueueEntry("ab".repeat(16), "waiting", false)), null, null)
        val store = openTextDraftSession(textDraftIntent())
        replaceEditor().setText("would exceed quota")
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        submitTextAction { dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick() }
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(setOf("retained"), durableEditorTexts())
        assertEquals(0, PhoneScreenFixture.queueCalls)
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.isShown && it.text.toString() == activity.getString(R.string.phone_draft_limit)
        })
        val recovery = recoverQueueDialog()
        assertEquals("Close", recovery.getButton(DialogInterface.BUTTON_NEUTRAL).text.toString())
        val input = queueDialogInput(recovery)
        input.setText("still over quota")
        assertTrue(queueDialogText(recovery, "Saving on this phone…").isShown)
        repeat(4) { drainBackground() }
        val labels = visibleLabels(requireNotNull(recovery.window).decorView)
        assertTrue(activity.getString(R.string.phone_draft_limit) in labels)
        assertFalse("Not sent yet. Saved on this phone." in labels)
        assertTrue(labels.any { it.startsWith("Edits are for this phone only.") })
        input.setText("close before failure")
        recovery.getButton(DialogInterface.BUTTON_NEUTRAL).performClick()
        repeat(4) { drainBackground() }
        assertFalse(recovery.isShowing)
        assertTrue(visibleText(activity.getString(R.string.phone_draft_limit)))
        assertFalse(visibleText("Not sent yet. Saved on this phone."))
        assertEquals(setOf("retained"), durableEditorTexts())
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.queueCalls)
    }

    @Test
    fun exactCompletedQueueReplaceConsumesOnlyTheSubmittedEditor() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        val entry = PhoneQueueEntry("ab".repeat(16), "waiting", false)
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(7, true, false, listOf(entry), null, null)
        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        replyInput().setText("keep composer")
        val text = "explicit replacement"
        replaceEditor().setText(text)
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        repeat(4) { drainBackground() }
        val original = durableDraftListing().drafts.single { it.editor != null }
        val reference = PhoneSubmittedDraft(activity.draftStore.id(original.source, original.editor),
            durableDraftListing().revisions.getValue(activity.draftStore.id(original.source, original.editor)))
        submitTextAction { dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick() }
        val pending = store.pending().single()
        assertEquals(7, pending.action)
        assertEquals(original.source.target.controllerId, pending.controllerId)
        assertEquals(original.source.target.subjectId, pending.subjectId)
        assertEquals(7L, pending.expectedRevision)
        assertEquals(PhoneScreenFixture.grant.grantId, pending.grantId)
        assertEquals(requireNotNull(PhoneScreenFixture.lastActPeriod).periodId, pending.periodId)
        assertEquals(phoneControlHex(MessageDigest.getInstance("SHA-256")
            .digest(phoneControlQueuePayload(7, entry.id, text = text))), pending.payloadHash)
        assertEquals(listOf(reference), pending.textDrafts)
        assertFalse(pending.toString().contains(text))

        val accepted = recoverQueueDialog()
        assertEquals("", queueDialogInput(accepted).text.toString())
        previousQueueChange(accepted, text, "Accepted. Change not confirmed.")
        assertEquals(setOf("keep composer"), durableEditorTexts())
        assertEquals(original, durableDraftListing().submissions.getValue(reference).copy(submitted = null))
        // A distinct revision is a new edit, even with identical text.
        queueDialogInput(accepted).setText(text)
        repeat(4) { drainBackground() }
        assertFalse(reference.revision == durableDraftListing().revisions[reference.id])
        val bytes = pendingCiphertext()
        accepted.getButton(DialogInterface.BUTTON_NEUTRAL).performClick()
        shadowOf(Looper.getMainLooper()).idle()

        // Neither target disappearance nor a lost history read is completion.
        PhoneScreenFixture.evidenceFailures[pending.operationId] = PhoneControlOutcome.UNAVAILABLE
        PhoneScreenFixture.sessionQueue = PhoneScreenFixture.sessionQueue?.copy(revision = 8, entries = emptyList())
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(6) { drainBackground() }
        reconcileTextActions()
        assertEquals(setOf("keep composer", text), durableEditorTexts())
        assertEquals(setOf(reference), durableDraftListing().submissions.keys)
        assertTrue(bytes.contentEquals(pendingCiphertext()))
        val detached = recoverQueueDialog()
        previousQueueChange(detached, text, "Accepted. Change not confirmed.")
        assertEquals(text, queueDialogInput(detached).text.toString())

        PhoneScreenFixture.evidenceFailures.clear()
        PhoneScreenFixture.previouslyDispatched += pending.operationId
        PhoneScreenFixture.evidenceState = PhoneActionState.UNKNOWN
        reconcileTextActions()
        previousQueueChange(detached, text, "Change requested. Later outcome unknown.")
        assertEquals(setOf(reference), durableDraftListing().submissions.keys)
        assertTrue(bytes.contentEquals(pendingCiphertext()))
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        repeat(2) { reconcileTextActions() }
        assertTrue(durableDraftListing().submissions.isEmpty())
        assertEquals(setOf("keep composer", text), durableEditorTexts())
        assertEquals(text, queueDialogInput(detached).text.toString())
        assertFalse(views(requireNotNull(detached.window).decorView).filterIsInstance<TextView>()
            .any { it.isShown && it.text.toString() == "Previous change" })
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(1, PhoneScreenFixture.queueCalls)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun questionCompletionKeepsNewerNotesEvenWhenTextMatchesTheOldSnapshot() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        val questions = listOf(
            PhoneControlEntry.Question(13, "set", "First?", emptyList(), false, false, "default"),
            PhoneControlEntry.Question(14, "set", "Second?", emptyList(), false, false, "default"),
            PhoneControlEntry.Question(15, "set", "Omitted?", emptyList(), false, false, "default"),
        )
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(questions, false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        questionNotes()[0].setText("first note")
        repeat(4) { drainBackground() }
        val notice = views(questionNotes()[0].parent as View).filterIsInstance<TextView>()
            .single { it.text.toString() == "Not sent yet. Saved on this phone." }
        var rewrites = 0
        notice.doAfterTextChanged { rewrites++ }
        questionNotes()[1].setText("second note")
        repeat(4) { drainBackground() }
        assertEquals(0, rewrites)
        assertEquals(0, PhoneScreenFixture.prompts)
        val original = durableDraftListing()
        val references = listOf(13L, 14L).map { original.textReference(PhoneDraftInput.QUESTION, it) }
        submitTextAction { button(R.string.phone_answer).performClick() }
        val pending = store.pending().single()
        assertTypedAnswer(pending, 13,
            """{"outcome":"accepted","selections":[{"options":[],"notes":"first note"},{"options":[],"notes":"second note"},{"options":[]}]}""",
            references)
        assertFalse(pending.toString().contains("first note"))
        assertEquals(listOf("", "", ""), questionNotes().map { it.text.toString() })
        assertTrue(questionNotes().all { it.hint == null && boxName(it) == "Your notes" })
        previousAnswerText(questionNotes()[0], "Previous notes", "first note", "Accepted. Delivery not confirmed.")
        previousAnswerText(questionNotes()[1], "Previous notes", "second note", "Accepted. Delivery not confirmed.")
        assertFalse(views(questionNotes()[2].parent as View).filterIsInstance<TextView>().any { it.text.toString() == "Previous notes" })
        val retained = durableDraftListing()
        assertEquals(references.toSet(), retained.submissions.keys)
        assertEquals(original.drafts.associateBy { it.editor }, retained.submissions.values.map { it.copy(submitted = null) }.associateBy { it.editor })
        assertTrue(retained.drafts.isEmpty())
        // Even equal content is a different authored version after editing.
        questionNotes()[0].setText("newer text")
        questionNotes()[0].setText("first note")
        repeat(4) { drainBackground() }
        assertTrue(visibleText("Not sent yet. Saved on this phone."))
        assertFalse(references[0].revision == durableDraftListing().revisions[references[0].id])
        val restarted = restartTextDraftSession(intent)
        assertEquals(listOf("first note", "", ""), questionNotes().map { it.text.toString() })
        val lastCard = previousAnswerText(questionNotes()[1], "Previous notes", "second note", "Accepted. Delivery not confirmed.")
        val previousBody = views(lastCard).filterIsInstance<TextView>().single { it.text.toString() == "second note" }
        val nextBox = questionNotes()[0]
        screenOff()
        assertTrue(previousBody.text.isEmpty())
        assertTrue(nextBox.text.isEmpty())
        openFixtureAccess(act = false)
        assertEquals(1, PhoneScreenFixture.answerCalls)
        assertEquals(1, PhoneScreenFixture.prompts)
        assertTrue(activity.window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        PhoneScreenFixture.currentInteractions = null
        PhoneScreenFixture.revision++
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        repeat(2) { reconcileTextActions() }
        assertTrue(durableDraftListing().submissions.isEmpty())
        assertEquals(setOf("first note"), durableEditorTexts())
        assertTrue(restarted.pendingForAdmission().isEmpty())
        assertEquals(1, PhoneScreenFixture.answerCalls)
    }

    @Test
    fun planFeedbackRefusalAndAcceptedWriteDoNotConsumeButCompletionDoes() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val plan = PhoneControlEntry.Plan(12, "plan-request", "Review plan", false)
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(plan), false)
        PhoneScreenFixture.sessionStatus = "prompting"
        PhoneScreenFixture.answerOutcome = PhoneControlOutcome.UNAVAILABLE
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        buttonText("Request changes").performClick()
        draftInput(R.string.phone_plan_feedback).setText("review feedback")
        repeat(4) { drainBackground() }
        val original = durableDraftListing()
        val reference = original.textReference(PhoneDraftInput.PLAN, 12)
        submitTextAction { button(R.string.phone_answer).performClick() }
        val pending = store.pending().single()
        assertTypedAnswer(pending, 12, """{"outcome":"cancelled","feedback":"review feedback"}""", listOf(reference))
        val bytes = pendingCiphertext()
        val input = draftInput(R.string.phone_plan_feedback)
        assertEquals("", input.text.toString())
        assertEquals("Your feedback", boxName(input))
        assertNull(input.hint)
        assertTrue(durableEditorTexts().isEmpty())
        assertEquals(original.drafts.single(), durableDraftListing().submissions.getValue(reference).copy(submitted = null))
        previousAnswerText(input, "Previous feedback", "review feedback", "Not sure if it was sent.")
        assertFalse(button(R.string.phone_answer).isEnabled)
        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        reconcileTextActions()
        previousAnswerText(input, "Previous feedback", "review feedback", "Accepted. Delivery not confirmed.")

        PhoneScreenFixture.evidenceFailures[pending.operationId] = PhoneControlOutcome.UNAVAILABLE
        PhoneScreenFixture.currentInteractions = null
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(6) { drainBackground() }
        assertEquals(setOf(reference), durableDraftListing().submissions.keys)
        val detached = recoverAnswer("Plan feedback · Plan #12")
        val detachedInput = views(requireNotNull(detached.window).decorView).filterIsInstance<EditText>().single()
        previousAnswerText(detachedInput, "Previous feedback", "review feedback", "Accepted. Delivery not confirmed.")
        assertEquals("", detachedInput.text.toString())
        detachedInput.setText("next feedback")
        repeat(4) { drainBackground() }
        assertTrue(bytes.contentEquals(pendingCiphertext()))

        PhoneScreenFixture.evidenceFailures.clear()
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        repeat(2) { reconcileTextActions() }
        assertEquals(setOf("next feedback"), durableEditorTexts())
        assertEquals("next feedback", detachedInput.text.toString())
        assertTrue(durableDraftListing().submissions.isEmpty())
        assertFalse(views(requireNotNull(detached.window).decorView).filterIsInstance<TextView>()
            .any { it.isShown && it.text.toString() == "Previous feedback" })
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(1, PhoneScreenFixture.answerCalls)
    }

    @Test
    fun completingAnswerWithoutFeedbackLeavesUnsubmittedTextDetached() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val plan = PhoneControlEntry.Plan(12, "plan-request", "Review plan", false)
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(plan), false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val store = openTextDraftSession(textDraftIntent())
        buttonText("Request changes").performClick()
        draftInput(R.string.phone_plan_feedback).setText("not included")
        buttonText("Approve").performClick()
        submitTextAction { button(R.string.phone_answer).performClick() }
        assertTypedAnswer(store.pending().single(), 12, """{"outcome":"approved"}""", emptyList())
        assertTrue(durableDraftListing().submissions.isEmpty())
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        PhoneScreenFixture.currentInteractions = null
        PhoneScreenFixture.revision++
        repeat(2) { reconcileTextActions() }
        assertEquals(setOf("not included"), durableEditorTexts())
        assertEquals(1, PhoneScreenFixture.answerCalls)
    }

    @Test
    fun partialQuestionOutcomeNeverConsumesNotesItDoesNotDeliver() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val question = PhoneControlEntry.Question(13, "set", "First?", emptyList(), false, false, "plan")
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(question, question.copy(seq = 14, question = "Second?")), false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val store = openTextDraftSession(textDraftIntent())
        questionNotes()[0].setText("first partial note")
        questionNotes()[1].setText("second partial note")
        submitTextAction { button(R.string.phone_question_discuss).performClick() }
        assertTypedAnswer(store.pending().single(), 13,
            """{"outcome":"chat_about_this","selections":[{"options":[],"notes":"first partial note"},{"options":[],"notes":"second partial note"}]}""",
            emptyList())
        assertTrue(durableDraftListing().submissions.isEmpty())
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        PhoneScreenFixture.currentInteractions = null
        PhoneScreenFixture.revision++
        repeat(2) { reconcileTextActions() }
        assertEquals(setOf("first partial note", "second partial note"), durableEditorTexts())
        assertEquals(1, PhoneScreenFixture.answerCalls)
    }

    @Test
    fun localAnswerCopyAndRemovalKeepUncertainActionAndNewerNotes() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val question = PhoneControlEntry.Question(13, "set", "First?", emptyList(), false, false, "default")
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(question), false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        val text = "previous answer"
        questionNotes().single().setText(text)
        submitTextAction { button(R.string.phone_answer).performClick() }
        val pending = store.pending().single()
        val bytes = pendingCiphertext()
        val prompts = PhoneScreenFixture.prompts
        val input = questionNotes().single()
        val card = previousAnswerText(input, "Previous notes", text, "Not sure if it was sent.")
        val copy = views(card).filterIsInstance<Button>().single { it.text.toString() == "Copy to box" }
        assertTrue(copy.isEnabled)
        copy.performClick()
        repeat(4) { drainBackground() }
        assertEquals(text, input.text.toString())
        assertFalse(copy.isEnabled)
        input.setText("newer notes")
        copy.performClick()
        repeat(4) { drainBackground() }
        assertEquals("newer notes", input.text.toString())
        views(card).filterIsInstance<Button>().single { it.text.toString() == "Remove saved copy" }.performClick()
        val confirm = requireNotNull(ShadowAlertDialog.getLatestAlertDialog())
        assertTrue(requireNotNull(confirm.window).attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        assertTrue(shadowOf(confirm).message.toString().contains("history"))
        confirm.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        shadowOf(Looper.getMainLooper()).idle()
        runBackground(removals)
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(durableDraftListing().submissions.isEmpty())
        repeat(6) { drainBackground() }
        assertEquals(setOf("newer notes"), durableEditorTexts())
        assertFalse(button(R.string.phone_answer).isEnabled)
        assertTrue(visibleText("Previous answer is unresolved. Check action history."))

        val restarted = restartTextDraftSession(intent)
        assertEquals("newer notes", questionNotes().single().text.toString())
        assertFalse(button(R.string.phone_answer).isEnabled)
        assertEquals(pending, restarted.pending().single())
        assertTrue(bytes.contentEquals(pendingCiphertext()))
        assertEquals(prompts, PhoneScreenFixture.prompts)
        assertEquals(1, PhoneScreenFixture.answerCalls)
        assertEquals(0, PhoneScreenFixture.sendCalls + PhoneScreenFixture.queueCalls + PhoneScreenFixture.stopCalls)
    }

    @Test
    fun cancelledFeedbackProofKeepsTextWithoutCreatingAnActionOrPreviousCopy() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val plan = PhoneControlEntry.Plan(12, "plan-request", "Review plan", false)
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(plan), false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val store = openTextDraftSession(textDraftIntent())
        val box = draftInput(R.string.phone_plan_feedback)
        buttonText("Request changes").performClick()
        box.setText("local feedback")
        repeat(4) { drainBackground() }
        assertEquals(0, PhoneScreenFixture.prompts)
        button(R.string.phone_answer).performClick()
        repeat(4) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.prompts)
        assertTrue(store.pendingForAdmission().isEmpty())
        assertTrue(durableDraftListing().submissions.isEmpty())
        requireNotNull(PhoneScreenFixture.error).invoke(true)
        repeat(4) { drainBackground() }
        assertTrue(visibleText("Authentication cancelled. Action not sent."))
        assertEquals("local feedback", box.text.toString())
        assertEquals(setOf("local feedback"), durableEditorTexts())
        assertTrue(store.pendingForAdmission().isEmpty())
        assertTrue(durableDraftListing().submissions.isEmpty())
        assertEquals(0, PhoneScreenFixture.answerCalls)
    }

    @Test
    fun trackedAnswerRejectionReopensThePreviousNotes() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val question = PhoneControlEntry.Question(13, "set", "First?", emptyList(), false, false, "default")
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(question), false)
        PhoneScreenFixture.sessionStatus = "prompting"
        PhoneScreenFixture.evidenceState = PhoneActionState.REJECTED
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        questionNotes().single().setText("refused notes")
        submitTextAction { button(R.string.phone_answer).performClick() }
        val pending = store.pending().single()

        PhoneScreenFixture.currentInteractions = null
        PhoneScreenFixture.revision++
        val restarted = restartTextDraftSession(intent)
        val detached = recoverAnswer("Question notes · Question #13")
        val input = questionNotes(requireNotNull(detached.window).decorView).single()
        assertEquals("", input.text.toString())
        previousAnswerText(input, "Previous notes", "refused notes", "Answer rejected.")
        assertEquals(pending, restarted.pending().single())
        assertEquals(1, PhoneScreenFixture.answerCalls)
    }

    @Test
    fun incompletePreparationAtSharedQuotaKeepsEveryNoteInItsBox() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val question = PhoneControlEntry.Question(13, "set", "First?", emptyList(), false, false, "default")
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(question, question.copy(seq = 14, question = "Second?")), false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val store = openTextDraftSession(textDraftIntent())
        executor.execute {
            val secret = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
            for (index in 1..(PhoneDraftStore.MAX_DRAFTS - 3)) {
                val source = PhoneOfflineSource(PhoneScreenFixture.grant.receiverIdentity,
                    PhoneControlTarget("aa".repeat(16), "%032x".format(index)), "", "", "")
                assertEquals(PhoneDraftSave.SAVED, activity.draftStore.save(PhoneDraft(source, "other draft", emptyList()), secret) { true })
            }
        }
        drainBackground()
        val notes = listOf("first local note", "second local note")
        questionNotes().zip(notes).forEach { (box, text) -> box.setText(text) }
        repeat(4) { drainBackground() }
        val original = durableDraftListing()
        // There is room for the first previous copy. The second cannot be saved.
        assertEquals(PhoneDraftStore.MAX_DRAFTS - 1, original.drafts.size)
        submitTextAction { button(R.string.phone_answer).performClick() }
        assertEquals(notes, questionNotes().map { it.text.toString() })
        assertTrue(visibleText("Answer not sent."))
        assertEquals(original.revisions, durableDraftListing().revisions)
        assertTrue(durableDraftListing().submissions.isEmpty())
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.answerCalls)
    }

    @Test
    fun interruptedAnswerTransferBlocksOnlyItsOriginalSession() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val question = PhoneControlEntry.Question(13, "set", "First?", emptyList(), false, false, "default")
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(question), false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        val text = "interrupted answer"
        questionNotes().single().setText(text)
        repeat(4) { drainBackground() }
        val original = durableDraftListing()
        val reference = original.textReference(PhoneDraftInput.QUESTION, 13)
        executor.execute {
            val secret = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
            val response = JSONObject("""{"outcome":"accepted","selections":[{"options":[],"notes":"interrupted answer"}]}""")
            val hash = phoneControlHex(MessageDigest.getInstance("SHA-256").digest(phoneControlInteractionPayload(13, response)))
            val binding = PhoneDraftAnswerBinding(PhoneScreenFixture.revision, hash)
            // Stop after the copy is durable and before an action identity can be checked.
            requireNotNull(activity.draftStore.retainSubmission(original.drafts.single(), text, secret, reference, answer = binding) { true })
        }
        runBackground()
        openTextDraftSession(intent, store)
        val box = questionNotes().single()
        assertEquals("", box.text.toString())
        val previous = previousAnswerText(box, "Previous notes", text, "Not sure if it was sent.")
        val remove = views(previous).filterIsInstance<Button>().single { it.text.toString() == "Remove saved copy" }
        assertFalse(remove.isEnabled)
        assertTrue(visibleText("Answer record unavailable. Check your computer."))
        remove.performClick()
        views(previous).filterIsInstance<Button>().single { it.text.toString() == "Copy to box" }.performClick()
        repeat(4) { drainBackground() }
        assertEquals(text, box.text.toString())
        assertEquals(reference, durableDraftListing().submissions.keys.single())
        assertFalse(button(R.string.phone_answer).isEnabled)
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.answerCalls)
        assertEquals(0, PhoneScreenFixture.prompts)

        val otherSession = textDraftIntent().putExtra(PhoneControlActivity.SUBJECT_ID, "cc".repeat(16))
        openTextDraftSession(otherSession, store)
        assertTrue(button(R.string.phone_question_unanswered).isEnabled)
        assertEquals("", questionNotes().single().text.toString())
        assertFalse(visibleText("Previous notes"))
    }

    @Test
    fun editedQuestionDuringInlineProofCannotReserveTheOldSnapshot() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val question = PhoneControlEntry.Question(13, "set", "First?", emptyList(), false, false, "default")
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(question), false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val store = openTextDraftSession(textDraftIntent())
        val notes = draftInput(R.string.phone_question_notes)
        notes.setText("reviewed note")
        val prompts = PhoneScreenFixture.prompts
        button(R.string.phone_answer).performClick()
        repeat(4) { drainBackground() }
        assertEquals(prompts + 1, PhoneScreenFixture.prompts)
        assertTrue(store.pendingForAdmission().isEmpty())
        notes.setText("new edit")
        notes.setText("reviewed note")
        repeat(4) { drainBackground() }
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.answerCalls)
        assertEquals(setOf("reviewed note"), durableEditorTexts())
    }

    @Test
    fun refusedQueueReplacementKeepsTextSeparateFromComposer() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(7, true, false,
            listOf(PhoneQueueEntry("ab".repeat(16), "waiting", false)), null, null)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val composer = replyInput()
        composer.setText("composer remains")
        repeat(4) { drainBackground() }
        button(R.string.phone_queue_manage).performClick()
        val choices = ShadowAlertDialog.getLatestAlertDialog().listView
        choices.performItemClick(choices.getChildAt(1), 1, choices.getItemIdAtPosition(1))
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        views(requireNotNull(dialog.window).decorView).filterIsInstance<EditText>().single().setText("replacement to recover")
        PhoneScreenFixture.queueFailure = PhoneControlOutcome.UNAVAILABLE
        dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(5) { drainBackground() }
        assertEquals("composer remains", composer.text.toString())
        assertTrue(store.pendingForAdmission().isEmpty())
        assertTrue(durableDraftListing().submissions.isEmpty())
        buttonText("Recover queue replacement").performClick()
        val recovered = ShadowAlertDialog.getLatestAlertDialog()
        assertEquals("replacement to recover", views(requireNotNull(recovered.window).decorView)
            .filterIsInstance<EditText>().single().text.toString())
        assertEquals(0, PhoneScreenFixture.queueCalls)
        recovered.getButton(DialogInterface.BUTTON_NEUTRAL).performClick()
        shadowOf(Looper.getMainLooper()).idle()
        screenOff()
        openFixtureAccess(act = false)
        assertEquals(setOf("composer remains", "replacement to recover"), durableEditorTexts())
        assertTrue(durableDraftListing().submissions.isEmpty())
        buttonText("Recover queue replacement").performClick()
        val afterLock = ShadowAlertDialog.getLatestAlertDialog()
        assertEquals("replacement to recover", views(requireNotNull(afterLock.window).decorView)
            .filterIsInstance<EditText>().single().text.toString())
        assertEquals(0, PhoneScreenFixture.queueCalls)
    }

    @Test
    fun uncertainQueueReplacementSurvivesRecreationWithoutReplayOrLosingNewerEdits() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        val target = PhoneQueueEntry("ab".repeat(16), "waiting", false)
        val other = PhoneQueueEntry("ac".repeat(16), "other waiting", false)
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(7, true, false, listOf(target, other), null, null)
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        val text = "submitted text"
        replaceEditor().setText(text)
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        submitTextAction { dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick() }
        val pending = store.pending().single()
        assertEquals(1, PhoneScreenFixture.queueCalls)
        assertEquals(7, pending.action)
        assertFalse(pending.toString().contains(text))
        assertEquals(phoneControlHex(MessageDigest.getInstance("SHA-256")
            .digest(phoneControlQueuePayload(7, target.id, text = text))), pending.payloadHash)
        val bytes = pendingCiphertext()
        val prompts = PhoneScreenFixture.prompts
        val recovery = recoverQueueDialog()
        val input = queueDialogInput(recovery)
        assertEquals("", input.text.toString())
        previousQueueChange(recovery, text, "Not sure if the change was made.")
        assertEquals("New text for waiting message", boxName(input))
        assertNull(recovery.getButton(DialogInterface.BUTTON_POSITIVE)?.takeIf { it.isShown })
        val copy = queueDialogText(recovery, "Copy to box") as Button
        assertTrue(copy.isEnabled)
        copy.performClick()
        repeat(5) { drainBackground() }
        assertEquals(text, input.text.toString())
        assertTrue(queueDialogText(recovery, "Not sent yet. Saved on this phone.").isShown)
        assertFalse(copy.isEnabled)
        input.setText("newer edit")
        copy.performClick()
        assertEquals("newer edit", input.text.toString())
        repeat(5) { drainBackground() }
        assertEquals(prompts, PhoneScreenFixture.prompts)
        assertEquals(listOf(pending), store.pending())
        assertTrue(bytes.contentEquals(pendingCiphertext()))

        // The original entry is gone, but the owner has not established the outcome.
        PhoneScreenFixture.sessionQueue = PhoneScreenFixture.sessionQueue?.copy(revision = 8, entries = listOf(other))
        PhoneScreenFixture.revision++
        val queue = requireNotNull(PhoneScreenFixture.sessionQueue)
        val restarted = restartTextDraftSession(intent)
        assertNull(activity.authority.actPeriod)
        assertFalse(button(R.string.phone_queue_manage).isEnabled)
        openWorkspaceTool("Saved")
        repeat(3) { drainBackground() }
        val row = views(activity.window.decorView).filterIsInstance<PhoneSavedRow>().single {
            it.isShown && it.contentDescription.toString().contains("Queue replacement") && it.contentDescription.toString().contains(target.id)
        }
        assertTrue(row.source.target.subjectId == pending.subjectId)
        row.performClick()
        val reopened = ShadowAlertDialog.getLatestAlertDialog()
        val previous = previousQueueChange(reopened, text, "Not sure if the change was made.")
        val next = queueDialogInput(reopened)
        assertEquals("newer edit", next.text.toString())
        val body = views(previous).filterIsInstance<TextView>().single { it.text.toString() == text }
        next.setText("newer edit just before lock")
        screenOff()
        assertTrue(next.text.isEmpty())
        assertTrue(body.text.isEmpty())
        repeat(5) { drainBackground() }
        openFixtureAccess(act = false)
        val afterLock = recoverQueueDialog()
        previousQueueChange(afterLock, text, "Not sure if the change was made.")
        assertEquals("newer edit just before lock", queueDialogInput(afterLock).text.toString())
        (queueDialogText(afterLock, "Remove saved copy") as Button).performClick()
        val confirm = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(shadowOf(confirm).message.toString().contains("does not cancel"))
        assertTrue(shadowOf(confirm).message.toString().contains("history"))
        assertTrue(requireNotNull(confirm.window).attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        confirm.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(View.ACCESSIBILITY_LIVE_REGION_POLITE, queueDialogText(afterLock, "Removing").accessibilityLiveRegion)
        runBackground(removals)
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(durableDraftListing().submissions.isEmpty())
        repeat(6) { drainBackground() }
        assertEquals(setOf("newer edit just before lock"), durableEditorTexts())
        assertEquals("newer edit just before lock", queueDialogInput(afterLock).text.toString())
        assertFalse(afterLock.getButton(DialogInterface.BUTTON_NEGATIVE).isShown)
        afterLock.getButton(DialogInterface.BUTTON_NEUTRAL).performClick()
        repeat(5) { drainBackground() }
        assertEquals(setOf("newer edit just before lock"), durableEditorTexts())

        restartTextDraftSession(intent)
        assertFalse(button(R.string.phone_queue_manage).isEnabled)
        assertTrue(buttonText("Recover queue replacement").isShown)
        assertEquals("newer edit just before lock", queueDialogInput(recoverQueueDialog()).text.toString())
        assertEquals(listOf(pending), restarted.pending())
        assertTrue(bytes.contentEquals(pendingCiphertext()))
        assertEquals(queue, PhoneScreenFixture.sessionQueue)
        assertEquals(prompts, PhoneScreenFixture.prompts)
        assertEquals(1, PhoneScreenFixture.queueCalls)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.stopCalls)
    }

    @Test
    fun cancelledQueueReplaceProofKeepsTextWithoutPreparingOrReservingAnAction() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(7, true, false,
            listOf(PhoneQueueEntry("ab".repeat(16), "waiting", false)), null, null)
        val store = openTextDraftSession(textDraftIntent())
        replaceEditor().setText("not submitted")
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        repeat(4) { drainBackground() }
        assertTrue(queueDialogText(dialog, "Not sent yet. Saved on this phone.").isShown)
        dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(5) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.prompts)
        assertTrue(store.pendingForAdmission().isEmpty())
        assertTrue(durableDraftListing().submissions.isEmpty())
        requireNotNull(PhoneScreenFixture.error).invoke(true)
        repeat(5) { drainBackground() }
        assertTrue(visibleText("Authentication cancelled. Action not sent."))
        assertEquals("not submitted", queueDialogInput(recoverQueueDialog()).text.toString())
        assertTrue(durableDraftListing().submissions.isEmpty())
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.queueCalls)
    }

    @Test
    fun queueReplaceReviewCannotSubmitAnOlderTextRevisionAfterActProof() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(7, true, false,
            listOf(PhoneQueueEntry("ab".repeat(16), "waiting", false)), null, null)
        val store = openTextDraftSession(textDraftIntent())
        replaceEditor().setText("reviewed text")
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(4) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.prompts)
        assertTrue(durableDraftListing().submissions.isEmpty())
        assertTrue(store.pendingForAdmission().isEmpty())
        val recovery = recoverQueueDialog()
        queueDialogInput(recovery).setText("changed")
        queueDialogInput(recovery).setText("reviewed text")
        recovery.getButton(DialogInterface.BUTTON_NEUTRAL).performClick()
        repeat(4) { drainBackground() }
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        assertTrue(visibleText("The text or queue changed. Review it again. Action not sent."))
        assertEquals(setOf("reviewed text"), durableEditorTexts())
        assertTrue(durableDraftListing().submissions.isEmpty())
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.queueCalls)
    }

    @Test
    fun trackedQueueReplaceRejectionRetainsThePreviousChange() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.evidenceState = PhoneActionState.REJECTED
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(7, true, false,
            listOf(PhoneQueueEntry("ab".repeat(16), "waiting", false)), null, null)
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        replaceEditor().setText("refused change")
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        submitTextAction { dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick() }
        val original = store.pending().single()
        val restarted = restartTextDraftSession(intent)
        val recovery = recoverQueueDialog()
        assertEquals("", queueDialogInput(recovery).text.toString())
        previousQueueChange(recovery, "refused change", "Change rejected.")
        assertFalse(button(R.string.phone_queue_manage).isEnabled)
        assertEquals(original, restarted.pending().single())
        assertEquals(1, PhoneScreenFixture.queueCalls)
    }

    @Test
    fun interruptedQueueTransferCannotBeDiscardedToBypassItsMissingIdentity() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        val queue = PhoneSessionQueue(7, true, false,
            listOf(PhoneQueueEntry("ab".repeat(16), "waiting", false)), null, null)
        PhoneScreenFixture.sessionQueue = queue
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        val text = "interrupted queue transfer"
        replaceEditor().setText(text)
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_NEUTRAL).performClick()
        repeat(4) { drainBackground() }
        executor.execute {
            val drafts = activity.draftStore
            val secret = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
            val original = drafts.list(secret).drafts.single()
            val reference = PhoneSubmittedDraft(drafts.id(original.source, original.editor), requireNotNull(drafts.revision(original, secret)))
            // Durable preparation succeeded, but no checkable action identity exists.
            requireNotNull(drafts.retainSubmission(original, text, secret, reference, queue.revision) { true })
        }
        runBackground()
        openTextDraftSession(intent, store)
        assertFalse(button(R.string.phone_queue_manage).isEnabled)
        assertFalse(button(R.string.phone_queue_continue).isEnabled)
        val recovery = recoverQueueDialog()
        assertEquals("", queueDialogInput(recovery).text.toString())
        previousQueueChange(recovery, text, "Not sure if the change was made.")
        val remove = queueDialogText(recovery, "Remove saved copy")
        assertFalse(remove.isEnabled)
        assertTrue(queueDialogText(recovery, "This copy is needed until the previous change can be identified. Check on your computer.").isShown)
        (queueDialogText(recovery, "Copy to box") as Button).performClick()
        repeat(4) { drainBackground() }
        assertEquals(text, queueDialogInput(recovery).text.toString())
        recovery.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        repeat(4) { drainBackground() }
        assertTrue(durableDraftListing().drafts.isEmpty())
        assertEquals(1, durableDraftListing().submissions.size)
        assertFalse(button(R.string.phone_queue_manage).isEnabled)
        assertFalse(button(R.string.phone_queue_continue).isEnabled)
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.queueCalls)
        assertEquals(0, PhoneScreenFixture.prompts)

        // An orphan cannot retarget or block a different Session's queue.
        val independent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "cc".repeat(16))
        openTextDraftSession(independent, store)
        assertTrue(button(R.string.phone_queue_manage).isEnabled)
        assertEquals("", replaceEditor().text.toString())
        assertFalse(views(requireNotNull(ShadowAlertDialog.getLatestAlertDialog().window).decorView)
            .filterIsInstance<TextView>().any { it.isShown && it.text.toString() == "Previous change" })
        assertEquals(queue, PhoneScreenFixture.sessionQueue)
    }

    @Test
    fun reviewedQueueFenceDoesNotRetireEvidenceForSavedPreviousChange() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.evidenceState = PhoneActionState.FENCED_NO_EFFECT
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(7, true, false,
            listOf(PhoneQueueEntry("ab".repeat(16), "waiting", false)), null, null)
        val store = openTextDraftSession(textDraftIntent())
        replaceEditor().setText("fenced change")
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        submitTextAction { dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick() }
        val pending = store.pending().single()
        // Explicit refreshed review is necessary; the saved card is no bypass.
        assertFalse(button(R.string.phone_queue_manage).isEnabled)
        button(R.string.phone_refresh).performClick()
        repeat(5) { drainBackground() }
        reconcileTextActions()
        assertEquals(pending, store.pending().single())
        assertTrue(button(R.string.phone_queue_manage).isEnabled)
        val input = replaceEditor()
        val fresh = ShadowAlertDialog.getLatestAlertDialog()
        assertEquals("", input.text.toString())
        previousQueueChange(fresh, "fenced change", "No change. Earlier attempt cannot run.")
        (queueDialogText(fresh, "Copy to box") as Button).performClick()
        repeat(4) { drainBackground() }
        assertEquals("fenced change", input.text.toString())
        assertEquals(pending, store.pending().single())
        assertEquals(1, PhoneScreenFixture.queueCalls)
    }

    @Test
    fun completedQueueActionRetiresOnlyAfterTheQueueAdvances() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(7, true, false,
            listOf(PhoneQueueEntry("ab".repeat(16), "waiting", false)), null, null)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        button(R.string.phone_queue_manage).performClick()
        val choices = ShadowAlertDialog.getLatestAlertDialog().listView
        choices.performItemClick(choices.getChildAt(0), 0, choices.getItemIdAtPosition(0))
        repeat(4) { drainBackground() }
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(4) { drainBackground() }
        assertEquals(1, store.pending().size)
        assertFalse(button(R.string.phone_queue_manage).isEnabled)
        PhoneScreenFixture.sessionQueue = requireNotNull(PhoneScreenFixture.sessionQueue).copy(revision = 8)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(6) { drainBackground() }
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(4) { drainBackground() }
        assertTrue(store.pending().isEmpty())
        assertTrue(button(R.string.phone_queue_manage).isEnabled)
        assertEquals(1, PhoneScreenFixture.queueCalls)
    }

    @Test
    fun completedQueueActionInAnotherSessionUsesAnAuthorizedFreshRead() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(8, true, false,
            listOf(PhoneQueueEntry("ab".repeat(16), "waiting", false)), null, null)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        val other = PhoneControlTarget("aa".repeat(16), "cc".repeat(16))
        PhoneScreenFixture.unavailableReadTargets.add(other)
        fun request(receiver: String, operation: String) = PhoneControlRequest(
            PhoneScreenFixture.grant.grantId, PhoneScreenFixture.grant.revision, "77".repeat(16), receiver,
            other.controllerId, other.subjectId, phoneControlQueuePayload(5, "ab".repeat(16), 0, ""),
            operation, 7, true, 5,
        )
        store.reserve(request(PhoneScreenFixture.grant.receiverIdentity, "98".repeat(16)))
        store.reserve(PhoneControlRequest(PhoneScreenFixture.grant.grantId, PhoneScreenFixture.grant.revision,
            "77".repeat(16), PhoneScreenFixture.grant.receiverIdentity, other.controllerId, other.subjectId,
            phoneControlSettingPayload(1, 1), "97".repeat(16), 7, true, 13))
        val unknown = request("ff".repeat(32), "99".repeat(16))
        store.reserve(unknown)
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        assertTrue(PhoneScreenFixture.sessionReadTargets.contains(Triple(other, 1, false)))
        assertEquals(setOf("98".repeat(16), unknown.operationId), store.pending().map { it.operationId }.toSet())
        PhoneScreenFixture.unavailableReadTargets.remove(other)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(5) { drainBackground() }
        assertEquals(listOf(unknown.operationId), PendingPhoneActionStore(activity, { _ -> SecretKeySpec(ByteArray(32) { 7 }, "AES") })
            .pending().map { it.operationId })
        assertEquals(0, PhoneScreenFixture.queueCalls)
    }

    @Test
    fun completedSettingsCompactButKeepTheLatestConfirmation() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        for ((operation, revision) in listOf("98" to 1L, "99" to 2L)) {
            store.reserve(PhoneControlRequest(PhoneScreenFixture.grant.grantId, PhoneScreenFixture.grant.revision,
                "77".repeat(16), PhoneScreenFixture.grant.receiverIdentity, "aa".repeat(16), "bb".repeat(16),
                phoneControlSettingPayload(1, 1), operation.repeat(16), revision, true, 13))
        }
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        assertEquals(listOf("99".repeat(16)), store.pending().map { it.operationId })
        assertTrue(hasText(R.string.phone_setting_confirmed))
    }

    @Test
    fun queueAvailabilityMatchesTheDisplayedSessionQueue() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess()
        assertTrue(hasText(R.string.phone_queue_unavailable))

        val waiting = PhoneQueueEntry("ab".repeat(16), "waiting", false)
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(1, false, false, listOf(waiting), null, null)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(5) { drainBackground() }
        assertTrue(visibleLabels(activity.conversation).any { it.startsWith("Waiting for ") && it.endsWith("· 1") })
        assertTrue(visibleText("waiting"))
        assertTrue(visibleText("Runs next"))
        assertFalse(hasText(R.string.phone_queue_unavailable))

        val replacement = PhoneQueueReplacement(PhoneQueueEntry("cd".repeat(16), "replacement", false),
            "acknowledged", "acknowledged", "ef".repeat(16), "13".repeat(16))
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(2, true, false, listOf(waiting), null, replacement)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(5) { drainBackground() }
        assertTrue(visibleText("Paused · 1"))
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("replacement") })
        assertFalse(hasText(R.string.phone_queue_unavailable))
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w392dp-h800dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun queuePictureNewMessage() {
        openQueueExample()
        val input = replyInput()
        input.setText("How much space does the map take?")
        repeat(5) { drainBackground() }
        activity.savedPicture("option-a", bottom = true)
        assertTrue(shownText("New message").createAccessibilityNodeInfo().isHeading)
        assertTrue(visibleText("Not sent yet. Saved on this phone."))
        assertTrue(visibleText("Waiting for Codex · 2"))
        assertTrue(visibleText("Working"))
        assertTrue(views(activity.sendDock).any { it === input })
        assertTrue(views(activity.conversation).any { it === shownText("Runs next") })
    }

    private fun openQueueExample() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        makeSessionBusy()
        PhoneScreenFixture.sessionRows = listOf(PhoneControlSessionSummary("bb".repeat(16), "Offline maps",
            "Codex", "atlas", "running", false, nameTruncated = false))
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(1, "user", "Do the routes work offline?", false),
            PhoneControlEntry.Message(2, "assistant", "I am testing the two routes now.", false))
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(1, false, false, listOf(
            PhoneQueueEntry("01".repeat(16), "Also check the lake loop", false),
            PhoneQueueEntry("02".repeat(16), "Then write the release note", false)), null, null)
        openTextDraftSession(textDraftIntent())
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w340dp-h760dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun queuePictureStates() {
        openQueueExample()
        val queue = requireNotNull(PhoneScreenFixture.sessionQueue)
        val turn = requireNotNull(PhoneScreenFixture.stopTurnId)
        PhoneScreenFixture.latest = PhoneScreenFixture.latest.takeLast(1)
        fun display(name: String, next: PhoneSessionQueue) {
            PhoneScreenFixture.sessionQueue = next.copy(revision = ++PhoneScreenFixture.revision)
            button(R.string.phone_refresh).performClick()
            repeat(8) { drainBackground() }
            activity.savedPicture(name, bottom = true)
        }
        PhoneScreenFixture.stopTurnId = null
        PhoneScreenFixture.sessionStatus = "ready"
        display("paused", queue.copy(paused = true, stop = PhoneQueueStop(turn, "acknowledged")))
        assertTrue(visibleText("Paused · 2"))
        assertTrue(visibleText("Stopped"))
        assertTrue(shownButtonText("Continue").isEnabled)
        PhoneScreenFixture.stopTurnId = turn
        PhoneScreenFixture.sessionStatus = "running"
        val replacement = PhoneQueueReplacement(PhoneQueueEntry("03".repeat(16), "Test only the north trail", false),
            "cancelling", "requested", turn, "13".repeat(16))
        display("stopping", queue.copy(paused = true, entries = queue.entries.take(1), replacement = replacement))
        assertTrue(visibleText("Stopping Codex to send this"))
        assertFalse(shownButtonText("Continue").isEnabled)
        display("uncertain", queue.copy(uncertain = true, entries = queue.entries.drop(1),
            active = PhoneQueueActive(queue.entries.first(), "uncertain")))
        assertTrue(visibleText("We do not know if Codex got it. Check in Neovim before you send it again."))
        assertTrue(visibleText("Cannot be changed until this is checked"))
        assertFalse(views(activity.conversation).any { it.isShown && it.tag == R.string.phone_queue_manage })
        val entries = listOf(queue.entries.first().copy(text = "Also check the lake loop, and compare the walking time with the old paper map before"),
            queue.entries.last(), PhoneQueueEntry("03".repeat(16), "Look at the battery use when the map stays open for a whole day of walking", false)) +
            (4..8).map { PhoneQueueEntry(it.toString().padStart(32, '0'), "Map check $it", false) }
        display("long", queue.copy(entries = entries))
        assertFalse(visibleText("Map check 8"))
        val first = shownText(entries.first().text)
        assertEquals(2, first.maxLines)
        first.performClick()
        assertTrue(first.maxLines > 2)
        shownButtonText("Show 5 more").performClick()
        assertTrue(visibleText("Map check 8"))
        assertEquals(8, views(activity.conversation).count { it.isShown && it is Button && it.tag == R.string.phone_queue_manage })
        refreshWritingSession()
        assertTrue(visibleText("Map check 8"))
        assertTrue(shownText(entries.first().text).maxLines > 2)
        PhoneScreenFixture.operateSessions = false
        display("read-only", queue)
        assertTrue(visibleText("Runs next"))
        assertFalse(views(activity.conversation).any { it.isShown && it.tag == R.string.phone_queue_manage })
        display("empty", queue.copy(entries = emptyList()))
        assertFalse(visibleText("Runs next"))
        assertFalse(visibleLabels(activity.conversation).any { it.contains("Waiting for") || it.contains("No waiting") })
        assertEquals(0, PhoneScreenFixture.queueCalls + PhoneScreenFixture.sendCalls)
    }

    @Test
    fun groupedQueueManagementFollowsTheDisplayedOrderAndRevision() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionStatus = "running"
        val entries = listOf(
            PhoneQueueEntry("01".repeat(16), "first instruction", false),
            PhoneQueueEntry("02".repeat(16), "second instruction", false),
            PhoneQueueEntry("03".repeat(16), "truncated instruction", true),
        )
        val active = PhoneQueueActive(PhoneQueueEntry("04".repeat(16), "active instruction", false), "dispatched")
        PhoneScreenFixture.latestSource = PhoneScreenFixture.latestSource.copy(truncated = true)
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(7, false, false, entries, active, null)
        val store = openTextDraftSession(textDraftIntent())
        openFixtureAccess()
        val initialRows = assertWaitingBlocks(entries, paused = false)
        val activeBlock = shownText("Active · dispatched").parent as ViewGroup
        assertEquals(listOf("Active · dispatched", active.entry.text),
            views(activeBlock).filterIsInstance<TextView>().map { it.text.toString() }.toList())
        val section = activeBlock.parent as ViewGroup
        assertTrue(section.indexOfChild(activeBlock) < section.indexOfChild(initialRows.first()))
        assertFalse(visibleText("Continue"))

        val reordered = listOf(entries[2], entries[0], entries[1])
        PhoneScreenFixture.sessionQueue = requireNotNull(PhoneScreenFixture.sessionQueue)
            .copy(revision = 8, paused = true, entries = reordered)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(8) { drainBackground() }
        val rows = assertWaitingBlocks(reordered, paused = true)
        assertEquals(0, PhoneScreenFixture.queueCalls)
        assertTrue(store.pendingForAdmission().isEmpty())
        val middle = views(rows[1]).filterIsInstance<Button>().single()
        assertTrue(middle.isEnabled)
        middle.performClick()
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(requireNotNull(dialog.window).attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        assertEquals(0, PhoneScreenFixture.queueCalls)
        val choices = dialog.listView
        val move = (0 until choices.count).single { choices.getItemAtPosition(it).toString() == activity.getString(R.string.phone_queue_move_later) }
        choices.performItemClick(choices.getChildAt(move), move, choices.getItemIdAtPosition(move))
        repeat(5) { drainBackground() }
        val pending = store.pending().single()
        assertEquals(6, pending.action)
        assertEquals(8L, pending.expectedRevision)
        assertEquals(phoneControlHex(MessageDigest.getInstance("SHA-256")
            .digest(phoneControlQueuePayload(6, reordered[1].id, 3, ""))), pending.payloadHash)
        assertEquals(1, PhoneScreenFixture.queueCalls)
        assertFalse(PhoneScreenFixture.queueOnMain)
        assertEquals(reordered, requireNotNull(PhoneScreenFixture.sessionQueue).entries)
        assertTrue(requireNotNull(PhoneScreenFixture.sessionQueue).paused)
        assertTrue(visibleText(activity.getString(R.string.phone_queue_pending)))
        val blockedRows = assertWaitingBlocks(reordered, paused = true)
        assertTrue(blockedRows.flatMap { views(it).filterIsInstance<Button>().toList() }.none { it.isEnabled })
        assertFalse(button(R.string.phone_queue_continue).isEnabled)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun queueChangeUsesQueueRevisionAndLostReplyNeverReplays() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.revision = 2
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(7, true, false,
            listOf(PhoneQueueEntry("ab".repeat(16), "waiting", false)), null, null)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        button(R.string.phone_queue_manage).performClick()
        val choices = ShadowAlertDialog.getLatestAlertDialog().listView
        choices.performItemClick(choices.getChildAt(0), 0, choices.getItemIdAtPosition(0))
        repeat(5) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.queueCalls)
        assertEquals(7L, PhoneScreenFixture.queueRevision)
        assertFalse(PhoneScreenFixture.queueOnMain)
        assertEquals(5, store.pending().single().action)
        assertFalse(button(R.string.phone_queue_manage).isEnabled)
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        assertEquals(1, PhoneScreenFixture.queueCalls)
        assertTrue(PhoneScreenFixture.evidenceOperationIds.contains(store.pending().single().operationId))
        assertFalse(button(R.string.phone_queue_manage).isEnabled)
        PhoneScreenFixture.evidenceState = PhoneActionState.DETAILS_REMOVED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(5) { drainBackground() }
        assertFalse(button(R.string.phone_queue_manage).isEnabled)
        button(R.string.phone_refresh).performClick()
        repeat(5) { drainBackground() }
        assertTrue(button(R.string.phone_queue_manage).isEnabled)
        assertEquals(1, PhoneScreenFixture.queueCalls)
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        assertFalse(button(R.string.phone_queue_manage).isEnabled)
        PhoneScreenFixture.sessionQueue = requireNotNull(PhoneScreenFixture.sessionQueue).copy(revision = 8)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(5) { drainBackground() }
        assertTrue(button(R.string.phone_queue_manage).isEnabled)
        assertEquals(1, PhoneScreenFixture.queueCalls)
    }

    @Test
    fun aPriorStopDoesNotDescribeANewerTurnAsAlreadyStopped() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionStatus = "prompting"
        PhoneScreenFixture.stopTurnId = "ab".repeat(16)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", disposablePendingStore())
        openFixtureAccess()
        shownButtonText("Session menu").performClick()
        shownButtonText("Stop Session").performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(4) { drainBackground() }
        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(5) { drainBackground() }
        assertTrue(hasText(R.string.phone_stop_requested))
        PhoneScreenFixture.stopTurnId = "cd".repeat(16)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(5) { drainBackground() }
        assertTrue(button(R.string.phone_stop).isEnabled)
        assertTrue(hasText(R.string.phone_stop_ready))
        assertFalse(hasText(R.string.phone_stop_requested))
    }

    @Test
    fun reviewedReplacementWaitsForAcknowledgementAndNeverReplays() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionStatus = "prompting"
        val turn = "ab".repeat(16)
        val entry = "cd".repeat(16)
        val original = "13".repeat(16)
        PhoneScreenFixture.stopTurnId = turn
        val waiting = (1..20).map { PhoneQueueEntry(it.toString(16).padStart(32, '0'), "waiting $it", false) }
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(1, false, false, waiting, null, null)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val input = replyInput()
        input.setText("reviewed replacement")
        repeat(5) { drainBackground() }
        val dialog = openBusySendReview()
        val add = sendChoice(dialog, "Add to queue")
        val replace = sendChoice(dialog, "Stop current work and do this next")
        assertChoiceReason(dialog, add, "20 waiting messages")
        assertTrue(replace.isEnabled)
        assertTrue(button(R.string.phone_stop).isEnabled)
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.replacementCalls)
        // Even an attempted disabled click cannot reserve the ordinary action.
        add.performClick()
        assertTrue(dialog.isShowing)
        replace.performClick()
        assertFalse(dialog.isShowing)
        repeat(5) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        assertEquals("reviewed replacement", PhoneScreenFixture.replacementText)
        val reserved = store.pending().single()
        assertEquals(10, reserved.action)
        assertEquals(1L, reserved.expectedRevision)
        assertEquals("aa".repeat(16), reserved.controllerId)
        assertEquals("bb".repeat(16), reserved.subjectId)
        assertEquals(phoneControlHex(MessageDigest.getInstance("SHA-256")
            .digest(phoneControlReplacementPayload(turn, "reviewed replacement"))), reserved.payloadHash)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.queueCalls)
        assertEquals(0, PhoneScreenFixture.replacementDispatches)
        PhoneScreenFixture.revision++
        PhoneScreenFixture.sessionStatus = "cancelling"
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(2, true, false, waiting, null,
            PhoneQueueReplacement(PhoneQueueEntry(entry, "reviewed replacement", false), "cancelling", "requested", turn, original))
        button(R.string.phone_refresh).performClick()
        repeat(5) { drainBackground() }
        assertEquals(0, PhoneScreenFixture.replacementDispatches)
        PhoneScreenFixture.revision++
        PhoneScreenFixture.sessionStatus = "ready"
        PhoneScreenFixture.stopTurnId = null
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(3, true, false, waiting, null,
            PhoneQueueReplacement(PhoneQueueEntry(entry, "reviewed replacement", false), "acknowledged", "acknowledged", turn, original))
        button(R.string.phone_refresh).performClick()
        repeat(8) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        assertEquals(Triple(turn, entry, original), PhoneScreenFixture.replacementTarget)
        assertEquals(waiting, requireNotNull(PhoneScreenFixture.sessionQueue).entries)
        assertTrue(requireNotNull(PhoneScreenFixture.sessionQueue).paused)
        assertEquals(listOf(10, 11), store.pending().map { it.action })
        assertEquals(0, PhoneScreenFixture.queueCalls)
        assertEquals("", input.text.toString())
        submittedCard("reviewed replacement")
        button(R.string.phone_refresh).performClick()
        repeat(5) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
    }

    @Test
    fun lostStopAndSendReplyWaitsForOwnerEvidenceAndDispatchesOnce() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionStatus = "prompting"
        PhoneScreenFixture.revision = 19
        PhoneScreenFixture.loseReplacementReply = true
        val target = PhoneControlTarget("0d635ff84b05cea732ce956038cba1c4", "4c5117cd8a8f7f1f1fb4635b063efef8")
        val turn = "d2aec0cbd776a966e305300c1d80ea1f"
        val entry = "3c95639578d41d7eb18695134e28be85"
        val original = "57e35b27a6da0471556f84aa71f813a2"
        val waiting = PhoneQueueEntry("3deb3e7d0f77905d15dda8f844680cd8", "qa keep text", false)
        PhoneScreenFixture.replacementOperationId = original
        PhoneScreenFixture.stopTurnId = turn
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(19, false, false, listOf(waiting), null, null)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, target.controllerId)
            .putExtra(PhoneControlActivity.SUBJECT_ID, target.subjectId)
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", disposablePendingStore())
        openFixtureAccess()
        replyInput().setText("Qa stop replacement")
        repeat(5) { drainBackground() }
        chooseReplacement()
        repeat(5) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.replacementCalls)

        // The observed reservation follows acknowledgement; loss of the reply is a test hypothesis.
        PhoneScreenFixture.revision++
        PhoneScreenFixture.sessionStatus = "ready"
        PhoneScreenFixture.stopTurnId = null
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(26, true, false, listOf(waiting), null,
            PhoneQueueReplacement(PhoneQueueEntry(entry, "Qa stop replacement", false), "acknowledged", "acknowledged", turn, original))
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        repeat(6) { drainBackground() }
        assertTrue(visibleText("Paused · 1"))
        assertEquals(0, PhoneScreenFixture.replacementDispatches)

        PhoneScreenFixture.sessionQueue = requireNotNull(PhoneScreenFixture.sessionQueue).copy(uncertain = true)
        PhoneScreenFixture.revision++
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(8) { drainBackground() }
        submittedCard("Qa stop replacement")
        assertTrue(visibleText("Stopped. Message not sent yet."))
        assertEquals(0, PhoneScreenFixture.replacementDispatches)
        PhoneScreenFixture.sessionQueue = requireNotNull(PhoneScreenFixture.sessionQueue).copy(uncertain = false)
        PhoneScreenFixture.revision++
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        repeat(8) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        assertEquals(target, PhoneScreenFixture.replacementDestination)
        assertEquals(Triple(turn, entry, original), PhoneScreenFixture.replacementTarget)
        assertTrue(visibleText("Paused · 1"))
        assertTrue(visibleText(waiting.text))
        assertTrue(visibleText("Runs next, when you continue"))
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(20))
        repeat(8) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
    }

    // 2026-12-11 Pixel case 2, codex/01a263a6-3f46-7fc3-9c06-1e0d462f3bec
    // (case2-verdict.json): action 10 reply lost, cancellation completed,
    // separate action 11 dispatched, same paused waiting entry. Follow-up
    // codex/01a263e9-a23d-7a62-8fbd-be01b35df7a1 (step5-queue-layout.json,
    // step6-composer-layout.json): two paused entries, dispatched replacement,
    // then a newer edit. IDs/text here are synthetic; terminal completion
    // and edits before dispatch were not observed.
    private fun beginHeldReplacement(): PendingPhoneActionStore {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionStatus = "prompting"
        PhoneScreenFixture.loseReplacementReply = true
        PhoneScreenFixture.stopTurnId = "ab".repeat(16)
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(1, false, false, listOf(
            PhoneQueueEntry("01".repeat(16), "keep waiting", false),
            PhoneQueueEntry("02".repeat(16), "keep waiting second", false),
        ), null, null)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val input = replyInput()
        input.setText("reviewed replacement")
        repeat(5) { drainBackground() }
        chooseReplacement()
        repeat(5) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        assertEquals(0, PhoneScreenFixture.replacementDispatches)
        return store
    }

    private fun acknowledgeHeldReplacement() {
        val queue = requireNotNull(PhoneScreenFixture.sessionQueue)
        PhoneScreenFixture.revision++
        PhoneScreenFixture.sessionStatus = "ready"
        PhoneScreenFixture.stopTurnId = null
        PhoneScreenFixture.sessionQueue = queue.copy(revision = 2, paused = true, replacement =
            PhoneQueueReplacement(PhoneQueueEntry("cd".repeat(16), "reviewed replacement", false),
                "acknowledged", "acknowledged", "ab".repeat(16), "13".repeat(16)))
        PhoneScreenFixture.evidenceStates["13".repeat(16)] = PhoneActionState.COMPLETED
        repeat(3) {
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
            repeat(8) { drainBackground() }
        }
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        assertEquals(Triple("ab".repeat(16), "cd".repeat(16), "13".repeat(16)), PhoneScreenFixture.replacementTarget)
    }

    private fun observeHeldReplacementDispatch() {
        val queue = requireNotNull(PhoneScreenFixture.sessionQueue)
        PhoneScreenFixture.revision++
        PhoneScreenFixture.sessionStatus = "running"
        PhoneScreenFixture.stopTurnId = "ef".repeat(16)
        PhoneScreenFixture.evidenceStates["14".repeat(16)] = PhoneActionState.DISPATCHED
        PhoneScreenFixture.previouslyDispatched += "14".repeat(16)
        PhoneScreenFixture.sessionQueue = queue.copy(revision = 3, stop = PhoneQueueStop("ab".repeat(16), "acknowledged"),
            replacement = requireNotNull(queue.replacement).copy(status = "dispatched"))
        button(R.string.phone_refresh).performClick()
        repeat(8) { drainBackground() }
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(8) { drainBackground() }
    }

    private fun removeHeldReplacementFromPage() {
        PhoneScreenFixture.revision++
        PhoneScreenFixture.sessionStatus = "ready"
        PhoneScreenFixture.stopTurnId = null
        PhoneScreenFixture.sessionQueue = requireNotNull(PhoneScreenFixture.sessionQueue).copy(revision = 4, replacement = null)
        button(R.string.phone_refresh).performClick()
        repeat(8) { drainBackground() }
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(8) { drainBackground() }
    }

    private fun completeHeldReplacement() {
        // Only the dispatch operation's own history can prove completion.
        PhoneScreenFixture.evidenceStates["14".repeat(16)] = PhoneActionState.COMPLETED
        removeHeldReplacementFromPage()
    }

    @Test
    @Config(sdk = [34])
    fun interruptedReplacementRetainsTextWithoutRepeatingEitherAction() {
        val store = beginHeldReplacement()
        acknowledgeHeldReplacement()
        observeHeldReplacementDispatch()
        PhoneScreenFixture.evidenceStates["14".repeat(16)] = PhoneActionState.INTERRUPTED
        removeHeldReplacementFromPage()
        submittedCard("reviewed replacement")
        shownButtonText("Send again").performClick()
        repeat(6) { drainBackground() }
        assertEquals("reviewed replacement", replyInput().text.toString())
        assertTrue(button(R.string.phone_send).isEnabled)
        assertFalse(visibleText("Not sent yet. Saved on this phone."))
        shownButtonText("Drop it").performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(6) { drainBackground() }
        reconcileTextActions()
        assertTrue(store.pending().none { it.action == 11 })
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    @Config(sdk = [34])
    fun interruptedQueuedSendAllowsNewTextAndOffersTheOldTextForReview() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.evidenceState = PhoneActionState.QUEUED
        val store = openTextDraftSession(textDraftIntent())
        val input = replyInput()
        input.setText("queued instruction")
        repeat(5) { drainBackground() }
        submitTextAction { button(R.string.phone_send).performClick() }
        val operation = store.pending().single().operationId
        PhoneScreenFixture.previouslyDispatched += operation
        PhoneScreenFixture.evidenceStates[operation] = PhoneActionState.DISPATCHED
        reconcileTextActions()
        PhoneScreenFixture.evidenceStates[operation] = PhoneActionState.INTERRUPTED
        reconcileTextActions()
        submittedCard("queued instruction")
        input.setText("new instruction")
        repeat(5) { drainBackground() }
        assertTrue(button(R.string.phone_send).isEnabled)
        assertFalse(shownButtonText("Send again").isEnabled)
        input.setText("")
        repeat(5) { drainBackground() }
        shownButtonText("Send again").performClick()
        repeat(5) { drainBackground() }
        assertEquals("queued instruction", input.text.toString())
        assertTrue(button(R.string.phone_send).isEnabled)
        assertEquals(1, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun submittedReplacementLeavesTheBoxAndSurvivesNewTyping() {
        val store = beginHeldReplacement()
        acknowledgeHeldReplacement()
        observeHeldReplacementDispatch()
        val input = replyInput()
        assertEquals("", input.text.toString())
        val card = submittedCard("reviewed replacement")
        assertTrue(views(card).filterIsInstance<TextView>().any {
            it.text.toString() == "Sent to Agent. Result not known yet."
        })
        assertTrue(buttonText("Copy to box").isEnabled)
        assertFalse(button(R.string.phone_send).isEnabled)
        val pending = store.pending()
        input.setText("next instruction")
        repeat(5) { drainBackground() }
        assertTrue(visibleText("Not sent yet. Saved on this phone."))
        assertFalse(buttonText("Copy to box").isEnabled)
        assertFalse(visibleText("Check previous send"))
        assertTrue(button(R.string.phone_send).isEnabled)
        val queue = PhoneScreenFixture.sessionQueue
        val prompts = PhoneScreenFixture.prompts
        val bytes = pendingCiphertext()
        val dialog = openBusySendReview()
        val root = requireNotNull(dialog.window).decorView
        assertWordBudget(visibleLabels(root).filterNot { it == "next instruction" }, 32)
        val add = sendChoice(dialog, "Add to queue")
        assertTrue(add.isEnabled)
        assertEquals("Goes last. Waits for Continue.", sendChoiceLine(dialog, add).createAccessibilityNodeInfo().text.toString())
        assertChoiceReason(dialog, sendChoice(dialog, "Stop current work and do this next"),
            "The earlier stop-and-send is still in progress.")
        val toggle = openSendDetails(root)
        assertForwardFocus(dialog, toggle, add, dialog.getButton(DialogInterface.BUTTON_NEGATIVE))
        val expanded = visibleLabels(root)
        assertTrue("Earlier stop request target: ${"ab".repeat(16)}" in expanded)
        assertTrue("Current turn: ${"ef".repeat(16)}" in expanded)
        assertTrue("Earlier stop request’s message: reviewed replacement" in expanded)
        assertTrue(expanded.any { it.contains("All wait until you choose Continue") })
        assertFalse(expanded.any { it.contains("must confirm cancellation") })
        assertBlockedInterruptionDetails(root, "The earlier stop-and-send is still in progress.")
        dialog.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse(dialog.isShowing)
        submittedCard("reviewed replacement")
        assertEquals("next instruction", input.text.toString())
        assertEquals(pending, store.pending())
        assertEquals(queue, PhoneScreenFixture.sessionQueue)
        assertEquals(prompts, PhoneScreenFixture.prompts)
        assertTrue(bytes.contentEquals(pendingCiphertext()))

        val intent = activity.intent
        openTextDraftSession(intent, store)
        assertEquals("next instruction", replyInput().text.toString())
        submittedCard("reviewed replacement")
        completeHeldReplacement()
        assertFalse(visibleText("Previous message"))
        assertEquals("next instruction", replyInput().text.toString())
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.queueCalls)
    }

    /** Normal progress keeps the exact copy on this phone and shows no card. */
    private fun quietSubmission(text: String) {
        assertFalse(visibleText("Previous message"))
        val copies = activity.draftStore.list(SecretKeySpec(ByteArray(32) { 7 }, "AES")).submissions.values
        assertTrue(copies.any { it.submitted?.text == text })
    }

    /** A Send without a result stays quiet for a few seconds, then it becomes a warning. */
    private fun endSendWait() {
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(7))
        repeat(6) { drainBackground() }
    }

    private fun assertSendCompleted() = assertTrue(activity.reconciliation.evidence.values.any {
        it.action == 3 && it.state == PhoneActionState.COMPLETED
    })

    private fun submittedCard(text: String): ViewGroup {
        val heading = views(activity.window.decorView).filterIsInstance<TextView>().single { view ->
            view.isShown && view.text.toString() == "Previous message" &&
                views(view.parent as ViewGroup).filterIsInstance<TextView>().any { it.text.toString() == text }
        }
        val card = heading.parent as ViewGroup
        assertTrue(heading.createAccessibilityNodeInfo().isHeading)
        val body = views(card).filterIsInstance<TextView>().single { it.text.toString() == text }
        assertFalse(body is EditText)
        assertFalse(body.createAccessibilityNodeInfo().isEditable)
        assertEquals(text, body.createAccessibilityNodeInfo().text.toString())
        return card
    }

    private fun rotateSession(orientation: Int, pending: PendingPhoneActionStore): Bundle {
        val previous = activity
        val app = previous.application
        val replacementExecutor = PausedExecutorService()
        var saved: Bundle? = null
        val callbacks = object : Application.ActivityLifecycleCallbacks {
            // Inject only the worker and the fixture's encrypted-store key boundary, before
            // the real new Activity schedules its startup work.
            override fun onActivityPreCreated(created: Activity, savedInstanceState: Bundle?) {
                if (created is PhoneControlActivity) {
                    ReflectionHelpers.getField<ExecutorService>(created, "networkExecutor").shutdown()
                    ReflectionHelpers.setField(created, "networkExecutor", replacementExecutor)
                }
            }
            override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) = Unit
            // PhoneControlActivity initializes its store after super.onCreate returns.
            override fun onActivityPostCreated(created: Activity, savedInstanceState: Bundle?) {
                if (created is PhoneControlActivity) ReflectionHelpers.setField(created, "pendingActionsStore", pending)
            }
            override fun onActivityPostSaveInstanceState(created: Activity, outState: Bundle) {
                if (created === previous) saved = Bundle(outState)
            }
            override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit
            override fun onActivityStarted(activity: Activity) = Unit
            override fun onActivityResumed(activity: Activity) = Unit
            override fun onActivityPaused(activity: Activity) = Unit
            override fun onActivityStopped(activity: Activity) = Unit
            override fun onActivityDestroyed(activity: Activity) = Unit
        }
        app.registerActivityLifecycleCallbacks(callbacks)
        try {
            val configuration = Configuration(previous.resources.configuration).apply {
                this.orientation = orientation
                screenWidthDp = if (orientation == Configuration.ORIENTATION_LANDSCAPE) 640 else 360
                screenHeightDp = if (orientation == Configuration.ORIENTATION_LANDSCAPE) 360 else 640
            }
            controller.configurationChange(configuration).visible()
            activity = controller.get()
            controlReceipts(activity)
            executor = ReflectionHelpers.getField(activity, "networkExecutor")
            assertTrue("Rotation must create a new Activity", previous !== activity)
            assertSame(pending, activity.pendingActionsStore)
            assertEquals(orientation, activity.resources.configuration.orientation)
        } finally {
            app.unregisterActivityLifecycleCallbacks(callbacks)
            if (executor !== replacementExecutor) replacementExecutor.shutdownNow()
        }
        return requireNotNull(saved)
    }

    private fun layoutSessionScroll(orientation: Int): ScrollView {
        val scroll = activity.scroll
        val width = if (orientation == Configuration.ORIENTATION_LANDSCAPE) 640 else 360
        val height = if (orientation == Configuration.ORIENTATION_LANDSCAPE) 360 else 640
        scroll.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(height, View.MeasureSpec.EXACTLY))
        scroll.layout(0, 0, width, height)
        return scroll
    }

    private fun assertNoSavedContent(state: Bundle, vararg sensitive: String) {
        val parcel = Parcel.obtain()
        try {
            parcel.writeBundle(state)
            val bytes = parcel.marshall()
            for (marker in sensitive) {
                assertFalse("Phone content must not be serialized into Activity state", bytes.toString(Charsets.UTF_8).contains(marker))
                assertFalse("Phone content must not be serialized into Activity state", bytes.toString(Charsets.UTF_16LE).contains(marker))
            }
        } finally {
            parcel.recycle()
        }
    }

    private fun openRotationSession(): PendingPhoneActionStore {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("ab".repeat(16), "Other Session", "mock", "/other", "ready", false, nameTruncated = false),
            PhoneControlSessionSummary("bb".repeat(16), "Selected Session", "mock", "/work", PhoneScreenFixture.sessionStatus, false, nameTruncated = false),
        )
        shadowOf(RuntimeEnvironment.getApplication()).grantPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        controller.close()
        create()
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess(act = false)
        card("Selected Session").performClick()
        repeat(6) { drainBackground() }
        return store
    }

    // Pixel QA, 2026-12-11, codex/01a264a6-f58b-7c61-abf1-dbe2104bc0bb:
    // a row-selected live Session with a submitted replacement and a newer draft
    // was recreated in landscape and displayed the Sessions list instead.
    @Test
    @Config(sdk = [34, 37], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun rotationRestoresExactSessionHistoryDraftAndSubmittedCardWithoutActing() {
        val target = PhoneControlTarget(PhoneScreenFixture.controllerId, "bb".repeat(16))
        val turn = "cd".repeat(16)
        val submitted = "private reviewed replacement"
        var next = "private next instruction"
        val waiting = PhoneQueueEntry("01".repeat(16), "keep waiting", false)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionStatus = "prompting"
        PhoneScreenFixture.stopTurnId = turn
        PhoneScreenFixture.loseReplacementReply = true
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(1, false, false, listOf(waiting), null, null)
        PhoneScreenFixture.latest = (16L..65L).map { PhoneControlEntry.Message(it, "assistant", "private history $it", false) }
        PhoneScreenFixture.nextBefore = 16L
        PhoneScreenFixture.older = (1L..15L).map { PhoneControlEntry.Message(it, "assistant", "private history $it", false) }
        val store = openRotationSession()
        button(R.string.phone_load_older).performClick()
        repeat(6) { drainBackground() }
        assertTrue(agentMessage("private history 1").any())
        val input = replyInput()
        input.setText(submitted)
        repeat(5) { drainBackground() }
        submitTextAction { chooseReplacement() }
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        submittedCard(submitted)
        assertEquals("", input.text.toString())
        input.setText("saved before the last edits")
        repeat(5) { drainBackground() }
        input.setText("queued edit")
        input.setText(next) // Rotate before the latest editor writes have run.
        val pending = store.pending()
        val prompts = PhoneScreenFixture.prompts
        val act = requireNotNull(activity.authority.actPeriod)
        val deadline = SystemClock.elapsedRealtime() + act.remainingMs(SystemClock.elapsedRealtime())
        layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT).scrollTo(0, 350)
        assertEquals(350, layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT).scrollY)

        // The owner has since acknowledged the stop. Rotation may observe that
        // evidence, but must not continue the old Activity's replacement flight.
        PhoneScreenFixture.revision++
        PhoneScreenFixture.sessionStatus = "ready"
        PhoneScreenFixture.stopTurnId = null
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(2, true, false, listOf(waiting), null,
            PhoneQueueReplacement(PhoneQueueEntry("ef".repeat(16), submitted, false), "acknowledged",
                "acknowledged", turn, PhoneScreenFixture.replacementOperationId))
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        fun assertRestored(orientation: Int, readsBefore: Int, expectedAct: PhoneControlPeriod? = act) {
            val scroll = layoutSessionScroll(orientation)
            assertEquals("Rotation lost the selected Session", target, activity.sessionScreen.target)
            assertTrue("Rotation must display the selected Session, not the list",
                visibleText("Selected Session"))
            assertTrue(agentMessage("private history 1").any())
            assertEquals(350, scroll.scrollY)
            assertEquals(next, replyInput().text.toString())
            submittedCard(submitted)
            assertTrue(visibleText(waiting.text))
            val reads = PhoneScreenFixture.sessionReadTargets.drop(readsBefore)
            assertTrue(reads.isNotEmpty() && reads.all { it.first == target && !it.third })
            assertTrue(requireNotNull(activity.authority.period).readOnly)
            assertSame(expectedAct, activity.authority.actPeriod)
            if (expectedAct != null) assertEquals(deadline, SystemClock.elapsedRealtime() + act.remainingMs(SystemClock.elapsedRealtime()))
            assertTrue(activity.window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
            assertEquals(prompts, PhoneScreenFixture.prompts)
            assertNull(shadowOf(activity).lastRequestedPermission)
            assertEquals(pending, store.pending())
            assertEquals(1, PhoneScreenFixture.replacementCalls)
            assertEquals(0, PhoneScreenFixture.replacementDispatches)
            assertEquals(0, PhoneScreenFixture.sendCalls)
            assertEquals(0, PhoneScreenFixture.queueCalls)
        }
        for (orientation in listOf(Configuration.ORIENTATION_LANDSCAPE, Configuration.ORIENTATION_PORTRAIT)) {
            if (orientation == Configuration.ORIENTATION_PORTRAIT) {
                next = "private edited in landscape"
                replyInput().setText(next)
                runBackground() // The write completed, but its UI callback is still queued.
            }
            val oldRead = requireNotNull(activity.authority.period)
            val oldKey = requireNotNull(activity.composer.draftKey)
            val readsBefore = PhoneScreenFixture.sessionReadTargets.size
            val state = rotateSession(orientation, store)
            assertNoSavedContent(state, submitted, next, "private history")
            repeat(10) { drainBackground() }
            assertFalse(oldRead.isActive(SystemClock.elapsedRealtime()))
            assertFalse(oldKey.isAvailable())
            assertRestored(orientation, readsBefore)
        }

        // A further recreation while locked must not open keys or show any content.
        val oldRead = requireNotNull(activity.authority.period)
        val oldLocal = requireNotNull(activity.composer.draftKey)
        val readsBeforeLock = PhoneScreenFixture.sessionReadTargets.size
        val keyguard = shadowOf(activity.getSystemService(KeyguardManager::class.java))
        keyguard.setIsDeviceLocked(true)
        screenOff()
        val state = rotateSession(Configuration.ORIENTATION_LANDSCAPE, store)
        assertNoSavedContent(state, submitted, next, "private history")
        repeat(10) { drainBackground() }
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        repeat(8) { drainBackground() }
        assertFalse(oldRead.isActive(SystemClock.elapsedRealtime()))
        assertSame(oldRead, PhoneScreenFixture.lastPeriod)
        assertNull(activity.authority.period)
        assertNull(activity.composer.draftKey)
        assertNull(activity.offline.offlineKey)
        assertEquals(readsBeforeLock, PhoneScreenFixture.sessionReadTargets.size)
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.text.toString() in setOf(submitted, next) || it.text.toString().contains("private history")
        })
        assertTrue(activity.window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        keyguard.setIsDeviceLocked(false)
        activity.sendBroadcast(Intent(Intent.ACTION_USER_PRESENT).setPackage(activity.packageName))
        repeat(10) { drainBackground() }
        assertFalse(oldLocal.isAvailable())
        assertRestored(Configuration.ORIENTATION_LANDSCAPE, readsBeforeLock)

        // Expiry of the new read lease also rebuilds the selected history passively.
        val expiringRead = requireNotNull(activity.authority.period)
        val readsBeforeExpiry = PhoneScreenFixture.sessionReadTargets.size
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(expiringRead.remainingMs(SystemClock.elapsedRealtime()) + 1))
        repeat(10) { drainBackground() }
        assertFalse(expiringRead.isActive(SystemClock.elapsedRealtime()))
        assertFalse(act.isActive(SystemClock.elapsedRealtime()))
        assertRestored(Configuration.ORIENTATION_LANDSCAPE, readsBeforeExpiry, expectedAct = null)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun rotationShowsStaleSessionWithoutAnotherSelectionOrAction() {
        val store = openRotationSession()
        val target = requireNotNull(PhoneScreenFixture.lastTarget)
        val readsBefore = PhoneScreenFixture.sessionReadTargets.size
        PhoneScreenFixture.staleRead = true
        rotateSession(Configuration.ORIENTATION_LANDSCAPE, store)
        repeat(8) { drainBackground() }
        assertEquals(listOf(Triple(target, 50, false)), PhoneScreenFixture.sessionReadTargets.drop(readsBefore))
        assertTrue(visibleText(activity.getString(R.string.phone_stale)))
        assertFalse(visibleText("private session text"))
        assertFalse(views(activity.window.decorView).any { it.isShown &&
            it.contentDescription == activity.getString(R.string.phone_agent_message, "private session text") })
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals(0, PhoneScreenFixture.prompts)
        assertTrue(store.pendingForAdmission().isEmpty())
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun rotationDoesNotReadAnOldSelectionUnderADifferentGrant() {
        val store = openRotationSession()
        val readsBefore = PhoneScreenFixture.sessionReadTargets.size
        PhoneScreenFixture.grant = PhoneScreenFixture.grant.copy(receiverIdentity = "bb".repeat(32))
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        rotateSession(Configuration.ORIENTATION_LANDSCAPE, store)
        repeat(8) { drainBackground() }
        assertEquals(readsBefore, PhoneScreenFixture.sessionReadTargets.size)
        assertTrue(visibleText(activity.getString(R.string.phone_stale)))
        assertNull(activity.sessionScreen.target)
        assertFalse(visibleText("private session text"))
        assertFalse(views(activity.window.decorView).any { it.isShown &&
            it.contentDescription == activity.getString(R.string.phone_agent_message, "private session text") })
        assertFalse(button(R.string.phone_send).isShown)
        assertEquals(0, PhoneScreenFixture.prompts)
        assertTrue(store.pendingForAdmission().isEmpty())
    }

    @Test
    fun acceptedSendLeavesTheBoxAndKeepsItsCopyAndNextDraftAfterRestartAndLock() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sendOutcome = PhoneControlOutcome.UNAVAILABLE
        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        val instruction = "exact submitted text\n  with spacing é"
        val input = replyInput()
        input.setText(instruction)
        repeat(4) { drainBackground() }
        submitTextAction { button(R.string.phone_send).performClick() }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals(instruction, PhoneScreenFixture.sentText)
        assertEquals("", input.text.toString())
        quietSubmission(instruction)
        assertFalse(button(R.string.phone_send).isEnabled)
        input.setText("my next instruction")
        repeat(4) { drainBackground() }
        assertTrue(visibleText("Not sent yet. Saved on this phone."))
        assertTrue(button(R.string.phone_send).isEnabled)
        quietSubmission(instruction)
        val pending = store.pending()

        val reopened = restartTextDraftSession(intent)
        quietSubmission(instruction)
        assertEquals("my next instruction", replyInput().text.toString())
        assertTrue(visibleText("Not sent yet. Saved on this phone."))
        screenOff()
        assertFalse(visibleText(instruction))
        assertFalse(visibleText("my next instruction"))
        openFixtureAccess(act = false)
        quietSubmission(instruction)
        assertEquals("my next instruction", replyInput().text.toString())
        assertEquals(pending, reopened.pending())
        assertTrue(visibleText("Not sent yet. Saved on this phone."))
        assertEquals(1, PhoneScreenFixture.sendCalls)
    }

    @Test
    @Config(sdk = [34], qualifiers = "w412dp-h915dp-xhdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun interruptedSendRequiresDeliberateRecovery() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sendOutcome = PhoneControlOutcome.UNAVAILABLE
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(2, "assistant", "The park route is ready.", false))
        val store = openTextDraftSession(textDraftIntent())
        val instruction = "Add the lake loop to my trip."
        val input = replyInput()
        input.setText(instruction)
        repeat(4) { drainBackground() }
        submitTextAction { button(R.string.phone_send).performClick() }
        val operation = store.pending().single().operationId
        PhoneScreenFixture.evidenceState = PhoneActionState.UNKNOWN
        PhoneScreenFixture.previouslyDispatched.add(operation)
        fun checkHistory() {
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(11))
            repeat(6) { drainBackground() }
            submittedCard(instruction)
            assertEquals(1, PhoneScreenFixture.sendCalls)
        }
        checkHistory()
        assertFalse(visibleText("Send again"))
        assertFalse(visibleText("Drop it"))
        assertTrue(visibleText("Check what changed on your laptop. Don’t resend."))
        PhoneScreenFixture.evidenceState = PhoneActionState.valueOf("INTERRUPTED")
        checkHistory()
        assertTrue(visibleText("It may have run. Sending again could repeat the work."))
        shownButtonText("Send again").performClick()
        repeat(6) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals(instruction, input.text.toString())
        assertTrue(button(R.string.phone_send).isEnabled)
        assertFalse(visibleText("Clear the new message before copying this text."))
        assertFalse(visibleText("Not sent yet. Saved on this phone."))
        shownButtonText("Drop it").performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(6) { drainBackground() }
        assertFalse(visibleText("Previous message"))
        assertEquals(instruction, input.text.toString())
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertTrue(store.pending().isEmpty())
        button(R.string.phone_send).performClick()
        repeat(6) { drainBackground() }
        assertEquals(2, PhoneScreenFixture.sendCalls)
        assertTrue(store.pending().single().operationId != operation)
    }

    @Test
    fun theSameWordsCanBeSentAgainOnlyAfterTheFirstSendCompleted() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(2, "assistant", "Question 5?", false))
        val store = openTextDraftSession(textDraftIntent())
        fun check(state: PhoneActionState) {
            PhoneScreenFixture.evidenceState = state
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(11))
            repeat(6) { drainBackground() }
        }
        PhoneScreenFixture.evidenceState = PhoneActionState.DISPATCHED
        val input = replyInput()
        input.setText("yes")
        repeat(4) { drainBackground() }
        submitTextAction { repeat(2) { button(R.string.phone_send).performClick() } }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        val first = store.pending().single().operationId
        input.setText("yes")
        repeat(4) { drainBackground() }
        check(PhoneActionState.DISPATCHED)
        assertFalse("The first yes is still being answered", button(R.string.phone_send).isEnabled)
        assertTrue(hasText(R.string.phone_send_duplicate))
        assertTrue(visibleText("This text matches an earlier submitted message. Check the original Session on your laptop."))
        button(R.string.phone_send).performClick()
        repeat(4) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals("yes", input.text.toString())
        check(PhoneActionState.COMPLETED)
        assertEquals("yes", input.text.toString())
        assertTrue("A second yes answers a new question", button(R.string.phone_send).isEnabled)
        assertTrue(visibleText("You already sent these words. Send repeats them."))
        input.setText("yes please")
        repeat(4) { drainBackground() }
        assertFalse(visibleText("You already sent these words. Send repeats them."))
        input.setText("yes")
        repeat(4) { drainBackground() }
        submitTextAction { button(R.string.phone_send).performClick() }
        assertEquals(2, PhoneScreenFixture.sendCalls)
        assertEquals("", input.text.toString())
        assertTrue(store.pending().any { it.operationId != first })
        check(PhoneActionState.COMPLETED)
        input.setText("no")
        repeat(4) { drainBackground() }
        assertTrue(button(R.string.phone_send).isEnabled)
        assertFalse(hasText(R.string.phone_send_repeat))
        submitTextAction { button(R.string.phone_send).performClick() }
        assertEquals(3, PhoneScreenFixture.sendCalls)
        assertEquals("no", PhoneScreenFixture.sentText)
    }

    @Test
    fun usageLimitTextCountsDownAndNeverInventsATime() {
        fun text(resetsAt: Long?) = usageLimitText(activity, resetsAt, 1_000_000)
        assertEquals("Usage limit reached", text(null))
        assertEquals("Usage limit reached · available in 1 min", text(1_000_001))
        assertEquals("Usage limit reached · available in 1 h 5 min", text(1_000_000 + 65 * 60))
        assertEquals("Usage limit reached · available in 1 d 1 h", text(1_000_000 + 24 * 3600 + 60))
        assertEquals("Usage limit reached earlier · should be available now", text(1_000_000))
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun sessionCardUpdatesTheTimeLeftWithoutAnyOtherChange() {
        // Robolectric starts the app clock near zero. Only that clock changes here.
        showCards(listOf(PhoneControlSessionSummary("11".repeat(16), "Notes", "mock", "/work", "ready",
            false, false, "mock/x", failure = "usage_limit", failureResetsAt = 560)))
        val card = cardViews().single()
        assertTrue(shownText("Usage limit reached · available in 10 min · work").isShown)
        ShadowSystemClock.advanceBy(Duration.ofSeconds(30))
        card.bind(card.tag as PhoneSessionRow, "Ready", 1, 1)
        assertTrue(shownText("Usage limit reached · available in 9 min · work").isShown)
        assertTrue(card.contentDescription.contains("available in 9 min"))
    }

    @Test
    fun liveLimitCountsDownOnCardAndPageWithoutBlockingASavedDraft() {
        // The app sees Robolectric's clock, which starts near zero.
        val reset = 80L
        PhoneScreenFixture.failure = "usage_limit"
        PhoneScreenFixture.failureResetsAt = reset
        PhoneScreenFixture.sendSupported = true
        showCards(listOf(PhoneControlSessionSummary("11".repeat(16), "Notes", "mock", "/work", "ready",
            false, false, "mock/x", failure = "usage_limit", failureResetsAt = reset)))
        val limit = "Usage limit reached · available in 2 min"
        assertEquals("$limit · work", visibleLabels(card("Notes")).first())
        ReflectionHelpers.setField(activity, "pendingActionsStore", disposablePendingStore())
        card("Notes").performClick()
        repeat(6) { drainBackground() }
        assertTrue(visibleText(limit))
        shownButtonText("Session menu").performClick()
        replyInput().setText("try after reset")
        repeat(6) { drainBackground() }
        assertEquals(setOf("try after reset"), durableEditorTexts())
        assertTrue(shownButtonText("Send").isEnabled)

        fun advance(seconds: Long) {
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(seconds))
            repeat(6) { drainBackground() }
        }
        advance(30)
        assertTrue(visibleText("Usage limit reached · available in 1 min"))
        advance(60)
        assertTrue(visibleText("Usage limit reached earlier · should be available now"))
        assertEquals("try after reset", replyInput().text.toString())
        assertTrue(shownButtonText("Send").isEnabled)
        assertEquals(0, PhoneScreenFixture.prompts)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        submitTextAction { shownButtonText("Send").performClick() }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals("try after reset", PhoneScreenFixture.sentText)
    }

    @Test
    fun unknownSendCanBePutBackWithoutAnActionOrHidingTheOutcome() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sendOutcome = PhoneControlOutcome.UNAVAILABLE
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        val instruction = "keep this\n exactly"
        val input = replyInput()
        input.setText(instruction)
        repeat(4) { drainBackground() }
        submitTextAction { button(R.string.phone_send).performClick() }
        assertEquals("", input.text.toString())
        endSendWait()
        submittedCard(instruction)
        assertTrue(visibleText("Not sure if it was sent."))
        val pending = store.pending()
        val ciphertext = pendingCiphertext()
        assertBlockedPreviousSend()
        buttonText("Copy to box").performClick()
        repeat(4) { drainBackground() }
        assertEquals(instruction, input.text.toString())
        submittedCard(instruction)
        assertFalse(button(R.string.phone_send).isEnabled)
        assertTrue(visibleText("Not sent yet. Saved on this phone."))
        assertBlockedPreviousSend()
        assertTrue(ciphertext.contentEquals(pendingCiphertext()))
        assertEquals(pending, store.pending())
        assertEquals(1, PhoneScreenFixture.sendCalls)

        restartTextDraftSession(intent)
        assertEquals(instruction, replyInput().text.toString())
        submittedCard(instruction)
        shownButtonText("Remove saved copy").performClick()
        val discard = ShadowAlertDialog.getLatestAlertDialog()
        assertEquals("Only this copy is removed. Your new message stays. This won’t cancel the send or undo work.", shadowOf(discard).message.toString())
        assertTrue(requireNotNull(discard.window).attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        discard.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(6) { drainBackground() }
        assertFalse(visibleText("Previous message"))
        assertEquals(instruction, replyInput().text.toString())
        assertFalse(button(R.string.phone_send).isEnabled)
        assertBlockedPreviousSend()
        assertTrue(ciphertext.contentEquals(pendingCiphertext()))
        assertEquals(pending, store.pending())
        assertEquals(1, PhoneScreenFixture.sendCalls)
    }

    private fun assertBlockedPreviousSend(nonLive: Boolean = false) {
        val send = button(R.string.phone_send)
        val reason = "Your earlier message may have run. Check on your laptop. Don’t resend." +
            if (nonLive) "\nThis Session is no longer live." else ""
        val label = shownText(reason)
        val check = buttonText("Check previous send")
        val siblings = views(activity.window.decorView).filterIsInstance<TextView>().filter { it.isShown }.toList()
        assertFalse(send.isEnabled)
        assertFalse(send.createAccessibilityNodeInfo().isEnabled)
        val start = if (visibleText("Stop")) shownButtonText("Stop") else send
        assertSame(label, siblings[siblings.indexOf(start) - 1])
        assertSame(check, siblings[siblings.indexOf(start) - 2])
        assertTrue(check.createAccessibilityNodeInfo().isClickable)
        assertEquals(reason, label.createAccessibilityNodeInfo().text.toString())
    }

    // Pixel 2026-12-11 E-crash-after-send / E-exact-history (.11, guide
    // codex/01a26576-d830-7561-bfa3-eb7e38d9e1b5): dispatched then unknown,
    // with an error Session and a removed local copy. Synthetic identities/text.
    @Test
    fun crashedSendRecoveryChecksOriginalUnderReadAuthorityAfterRemovalAndRestart() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("bb".repeat(16), "Crash Session", "mock", "/work", "error", false, nameTruncated = false),
            PhoneControlSessionSummary("cc".repeat(16), "Independent Session", "mock", "/other", "ready", false, nameTruncated = false),
        )
        PhoneScreenFixture.evidenceState = PhoneActionState.DISPATCHED
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        val input = replyInput()
        val text = "exact crash instruction"
        input.setText(text)
        repeat(4) { drainBackground() }
        submitTextAction { button(R.string.phone_send).performClick() }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        val original = store.pending().single()
        quietSubmission(text)
        PhoneScreenFixture.previouslyDispatched += original.operationId
        PhoneScreenFixture.evidenceState = PhoneActionState.UNKNOWN
        PhoneScreenFixture.sessionStatus = "error"
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(6) { drainBackground() }
        reconcileTextActions()
        assertTrue(visibleText("Sent to Agent. Result unknown."))
        assertBlockedPreviousSend(nonLive = true)
        val cipher = pendingCiphertext()
        buttonText("Copy to box").performClick()
        repeat(4) { drainBackground() }
        assertEquals(text, input.text.toString())
        assertBlockedPreviousSend(nonLive = true)
        shownButtonText("Remove saved copy").performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(5) { drainBackground() }
        assertFalse(visibleText("Previous message"))
        assertEquals(text, input.text.toString())
        assertBlockedPreviousSend(nonLive = true)
        buttonText("Clear text").performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(5) { drainBackground() }
        assertEquals("", input.text.toString())
        assertBlockedPreviousSend(nonLive = true)
        input.setText("new unsent work")
        assertBlockedPreviousSend(nonLive = true) // Also while the local save is outstanding.
        repeat(5) { drainBackground() }
        assertTrue(visibleText("Not sent yet. Saved on this phone."))
        assertBlockedPreviousSend(nonLive = true)
        assertTrue(cipher.contentEquals(pendingCiphertext()))

        val restarted = restartTextDraftSession(intent)
        assertNull(activity.authority.actPeriod)
        shownButtonText("Session menu").performClick()
        assertEquals("new unsent work", replyInput().text.toString())
        assertFalse(visibleText("Previous message"))
        assertBlockedPreviousSend(nonLive = true)
        val prompts = PhoneScreenFixture.prompts
        val read = requireNotNull(activity.authority.period)
        val deadline = read.remainingMs(SystemClock.elapsedRealtime()) + SystemClock.elapsedRealtime()
        val checked = PhoneScreenFixture.evidenceRequests.size
        PhoneScreenFixture.evidenceFailures[original.operationId] = PhoneControlOutcome.STALE_SUBJECT
        buttonText("Check previous send").performClick()
        repeat(6) { drainBackground() }
        assertEquals(listOf(original to true), PhoneScreenFixture.evidenceRequests.drop(checked))
        val root = activity.window.decorView
        val collapsed = visibleLabels(root)
        assertWordBudget(collapsed, 25)
        assertEquals(listOf("Message to check", "Saved text is unavailable.", "Send history unavailable.",
            "Session wasn’t live when checked.", "Don’t resend. Check this Session on your computer.", "Details", "Sessions"), collapsed)
        assertTrue(activity.window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        openSendDetails(root)
        assertTrue(visibleLabels(root).any { it.contains(original.operationId) && it.contains("Send history unavailable.") })
        assertEquals(listOf(original to true), PhoneScreenFixture.evidenceRequests.drop(checked))
        assertEquals(0, PhoneScreenFixture.actionHistoryReads)
        PhoneScreenFixture.evidenceFailures.clear()
        shownButtonText("Refresh history").performClick()
        repeat(6) { drainBackground() }
        assertEquals(listOf(original to true, original to true), PhoneScreenFixture.evidenceRequests.drop(checked))
        assertTrue(visibleLabels(root).any { it.contains(original.operationId) && it.contains("Sent to Agent. Result unknown.") })
        shownButtonText("Details").performClick()
        assertEquals(listOf("Previous send", "Saved text is unavailable.", "Sent to Agent. Result unknown.",
            "Check what changed on your laptop. Don’t resend.", "Details", "Sessions"), visibleLabels(root))
        assertEquals(deadline, read.remainingMs(SystemClock.elapsedRealtime()) + SystemClock.elapsedRealtime())
        assertEquals(prompts, PhoneScreenFixture.prompts)
        assertNull(activity.authority.actPeriod)
        assertEquals(listOf(original), restarted.pending())
        assertTrue(cipher.contentEquals(pendingCiphertext()))
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.queueCalls)
        assertEquals(0, PhoneScreenFixture.stopCalls)

        shownButtonText("Sessions").performClick()
        repeat(5) { drainBackground() }
        card("Crash Session").performClick()
        repeat(6) { drainBackground() }
        shownButtonText("Session menu").performClick()
        assertEquals("new unsent work", replyInput().text.toString())
        assertBlockedPreviousSend(nonLive = true)
        button(R.string.phone_sessions).performClick()
        repeat(5) { drainBackground() }
        PhoneScreenFixture.sessionStatus = "ready"
        card("Independent Session").performClick()
        repeat(6) { drainBackground() }
        replyInput().setText("different work for a different Session")
        repeat(5) { drainBackground() }
        assertTrue(button(R.string.phone_send).isEnabled)
        assertFalse(visibleText("Check previous send"))
        assertEquals(listOf(original), restarted.pending())
        assertTrue(cipher.contentEquals(pendingCiphertext()))
        assertEquals(prompts, PhoneScreenFixture.prompts)
        assertEquals(1, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun previousSendHistoryIncludesLinkedStopAndDispatchButNotUnrelatedQueueActions() {
        val store = beginHeldReplacement()
        acknowledgeHeldReplacement()
        observeHeldReplacementDispatch()
        val linked = store.pending()
        val original = linked.single { it.action == 10 }
        val dispatch = linked.single { it.action == 11 }
        val unrelated = "55".repeat(16)
        store.reserve(PhoneControlRequest(original.grantId, original.grantRevision, original.periodId,
            original.receiverIdentity, original.controllerId, original.subjectId,
            phoneControlSendPayload("earlier ordinary queue instruction"), unrelated, 1, true, 3))
        PhoneScreenFixture.evidenceStates[unrelated] = PhoneActionState.QUEUED
        PhoneScreenFixture.evidenceStates[dispatch.operationId] = PhoneActionState.UNKNOWN
        reconcileTextActions()
        replyInput().setText("next text")
        repeat(5) { drainBackground() }
        assertBlockedPreviousSend()
        val queue = PhoneScreenFixture.sessionQueue
        val cipher = pendingCiphertext()
        val before = PhoneScreenFixture.evidenceRequests.size
        val prompts = PhoneScreenFixture.prompts
        buttonText("Check previous send").performClick()
        repeat(6) { drainBackground() }
        assertEquals(setOf(original to true, dispatch to true), PhoneScreenFixture.evidenceRequests.drop(before).toSet())
        assertEquals(2, PhoneScreenFixture.evidenceRequests.size - before)
        val root = activity.window.decorView
        val collapsed = visibleLabels(root)
        val identities = listOf(original.operationId, dispatch.operationId, original.controllerId, original.subjectId,
            requireNotNull(queue?.replacement?.targetTurnId), "Action 10", "Action 11")
        assertFalse("Exact action IDs are visible before Details is opened", collapsed.any { line -> identities.any(line::contains) })
        assertWordBudget(collapsed.filterNot { it == "reviewed replacement" }, 24)
        assertEquals(listOf("Previous send", "reviewed replacement", "Sent to Agent. Result unknown.",
            "Check what changed on your laptop. Don’t resend.", "Details", "Sessions"), collapsed)
        openSendDetails(root)
        val rows = visibleLabels(root)
        val stop = rows.single { it.contains("Action 10") && it.contains(original.operationId) && it.contains("Cancellation acknowledged") }
        val next = rows.single { it.contains("Action 11") && it.contains(dispatch.operationId) && it.contains(original.operationId) }
        assertTrue(rows.indexOf("Details") < rows.indexOf(stop) && rows.indexOf(stop) < rows.indexOf(next))
        assertTrue(identities.all { key -> rows.any { it.contains(key) } })
        assertEquals(next, shownText(next).createAccessibilityNodeInfo().text.toString())
        assertFalse(rows.any { it.contains(unrelated) })
        assertEquals(0, PhoneScreenFixture.actionHistoryReads)
        assertEquals(queue, PhoneScreenFixture.sessionQueue)
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.queueCalls)
        assertEquals(prompts, PhoneScreenFixture.prompts)
        assertTrue(cipher.contentEquals(pendingCiphertext()))
    }

    // Pixel louiselm-em4c9 #8125, #8132, #8137. Simulate a missing reply to
    // retain action 10. The real transport path and viewport at answer time are unknown.
    @Test
    @Config(sdk = [30, 34, 37], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun previousSendWithMissingHistoryShowsRetainedInstructionAndComputerStep() {
        shadowOf(RuntimeEnvironment.getApplication()).grantPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        val store = openBusyFixture()
        PhoneScreenFixture.loseReplacementReply = true
        val instruction = "reviewed while live"
        replyInput().setText(instruction)
        button(R.string.phone_draft_add_context).performClick()
        repeat(5) { drainBackground() }
        val queue = requireNotNull(PhoneScreenFixture.sessionQueue)
        val turn = requireNotNull(PhoneScreenFixture.stopTurnId)
        val scroll = layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        fun bounds(view: View) = Rect().apply {
            view.getDrawingRect(this)
            scroll.offsetDescendantRectToMyCoords(view, this)
        }
        fun assertInViewport(view: View) {
            val viewport = Rect(0, scroll.scrollY, scroll.width, scroll.scrollY + scroll.height)
            assertTrue("${bounds(view)} outside $viewport", viewport.contains(bounds(view)))
        }
        // Start at the composer with Send pinned below the scroll area. No scrolling after submission.
        val send = button(R.string.phone_send)
        scroll.scrollTo(0, scroll.getChildAt(0).height)
        val visible = Rect()
        assertTrue(send.getGlobalVisibleRect(visible))
        assertEquals(send.height, visible.height())
        assertEquals(send.width, visible.width())
        submitTextAction { chooseReplacement() }
        val original = store.pending().single()
        assertEquals(10, original.action)
        val cipher = pendingCiphertext()
        val drafts = durableDraftListing()
        val prompts = PhoneScreenFixture.prompts
        val exact = requireNotNull(PhoneScreenFixture.replacementText)
        assertTrue(exact.contains("private session text"))
        val before = PhoneScreenFixture.evidenceRequests.size
        val root = activity.window.decorView
        layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        assertBlockedPreviousSend()
        val check = shownButtonText("View send history")
        assertInViewport(shownText(exact))
        assertInViewport(check)
        val session = "Session was live when checked."
        val step = "Don’t resend. Check this Session on your computer."
        val card = submittedCard(exact)
        // Pixel QA Garden (cp30n #8620) showed the next step below the text and
        // context. The exact viewport when the operator answered is unknown.
        val guidance = "Open the original Session on your computer. Look for this message. Don’t resend it.\n$session"
        assertInViewport(shownText(guidance))
        assertEquals(guidance, shownText(guidance).createAccessibilityNodeInfo().text.toString())
        assertEquals(listOf("Previous message", "Not sure if it was sent.", guidance, exact,
            "View send history", "Copy to box", "Remove saved copy"), visibleLabels(card))
        assertFalse(send.isEnabled)
        fun assertFocusOrder(group: View, expected: List<View>) {
            // The touch-mode focus search skips buttons. Include keyboard targets.
            val focusable = ArrayList<View>()
            group.addFocusables(focusable, View.FOCUS_FORWARD, View.FOCUSABLES_ALL)
            assertEquals(expected, focusable.filter { it is TextView })
        }
        assertFocusOrder(card, listOf(shownText(exact), check, shownButtonText("Copy to box"),
            shownButtonText("Remove saved copy")))

        fun assertControl(button: Button) {
            val node = button.createAccessibilityNodeInfo()
            assertTrue(node.isEnabled && node.isClickable && node.isFocusable)
            assertEquals(button.text.toString(), node.text.toString())
            assertTrue(button.height >= 48 && button.width >= 48) // mdpi
            assertInViewport(button)
        }
        assertControl(check)
        check.performClick()
        repeat(6) { drainBackground() }
        layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        val expected = listOf("Message to check", instruction, "Send history unavailable. Delivery unknown.",
            session, step, "Details", "Sessions")
        assertEquals(expected, visibleLabels(root))
        assertWordBudget(expected - instruction, 24)
        assertTrue(shownText("Message to check").createAccessibilityNodeInfo().isHeading)
        for (label in expected) {
            val view = shownText(label)
            assertInViewport(view)
            assertEquals(label, view.createAccessibilityNodeInfo().text.toString())
        }
        val details = shownButtonText("Details")
        val sessions = shownButtonText("Sessions")
        assertControl(details)
        assertControl(sessions)
        assertFocusOrder(scroll, expected.drop(1).map(::shownText))
        openSendDetails(root)
        layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        val expanded = visibleLabels(root)
        val row = "Stop request\nAction 10 · Send history unavailable.\nOperation: ${original.operationId}" +
            "\nController: ${original.controllerId}\nSession: ${original.subjectId}"
        assertEquals(row, expanded[expanded.indexOf("Details") + 1])
        assertEquals(row, shownText(row).createAccessibilityNodeInfo().text.toString())
        assertTrue(exact in expanded)
        val controls = views(root).filterIsInstance<Button>().filter { it.isShown }.toList()
        assertEquals(listOf("Details", "Refresh history", "Sessions"), controls.map { it.text.toString() })
        assertFocusOrder(scroll, expanded.drop(1).map(::shownText))
        for (label in expanded.dropWhile { it != "Details" }) {
            val view = shownText(label)
            scroll.scrollTo(0, bounds(view).top)
            if (view is Button) assertControl(view) else assertInViewport(view)
            assertEquals(label, view.createAccessibilityNodeInfo().text.toString())
        }
        assertEquals(listOf(original to true), PhoneScreenFixture.evidenceRequests.drop(before))
        assertEquals(0, PhoneScreenFixture.actionHistoryReads)
        assertEquals(listOf(original), store.pending())
        assertTrue(cipher.contentEquals(pendingCiphertext()))
        assertEquals(drafts, durableDraftListing())
        assertTrue(activity.reconciliation.reviewed.isEmpty())
        assertEquals(queue, PhoneScreenFixture.sessionQueue)
        assertEquals(turn, PhoneScreenFixture.stopTurnId)
        assertEquals(prompts, PhoneScreenFixture.prompts)
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        assertEquals(0, PhoneScreenFixture.replacementDispatches)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.queueCalls)
        assertEquals(0, PhoneScreenFixture.stopCalls)
    }

    private fun renewWhileInspectingHistory() {
        val previous = requireNotNull(activity.authority.period)
        val remaining = previous.remainingMs(SystemClock.elapsedRealtime())
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(remaining + 1))
        repeat(10) { drainBackground() }
        assertFalse(previous.isActive(SystemClock.elapsedRealtime()))
        assertTrue(requireNotNull(activity.authority.period).isActive(SystemClock.elapsedRealtime()))
    }

    private fun recentCopy(): PhoneOfflineCopy {
        val key = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
        return activity.offlineStore.list(PhoneScreenFixture.grant.receiverIdentity, key).copies.single()
    }

    // cp30n #8810–17 observed a new offline version without a reopen.
    // The exact expiry timing was unknown, so exercise both disclosure states.
    @Test
    @Config(sdk = [30, 34, 37])
    fun previousSendStaysCollapsedAcrossRenewal() = checkPreviousSendRenewal(expanded = false)

    @Test
    @Config(sdk = [30, 34, 37])
    fun previousSendKeepsDetailsAcrossTwoRenewals() = checkPreviousSendRenewal(expanded = true)

    private fun checkPreviousSendRenewal(expanded: Boolean) {
        val store = openBusyFixture(fromSessionList = true)
        PhoneScreenFixture.loseReplacementReply = true
        replyInput().setText("reviewed while live")
        repeat(5) { drainBackground() }
        submitTextAction { chooseReplacement() }
        val original = store.pending().single()
        val cipher = pendingCiphertext()
        val drafts = durableDraftListing()
        val copy = recentCopy()
        assertFalse(copy.pinned)
        val queue = PhoneScreenFixture.sessionQueue
        val prompts = PhoneScreenFixture.prompts
        val reads = PhoneScreenFixture.sessionReadTargets.size
        shownButtonText("Check previous send").performClick()
        repeat(6) { drainBackground() }
        val root = activity.window.decorView
        if (expanded) openSendDetails(root)
        val labels = visibleLabels(root)
        assertTrue("reviewed while live" in labels)
        assertEquals(expanded, labels.any { it.contains(original.operationId) })
        repeat(if (expanded) 2 else 1) {
            val before = PhoneScreenFixture.evidenceRequests.size
            renewWhileInspectingHistory()
            assertEquals(copy, recentCopy())
            assertFalse(PhoneScreenFixture.sessionReadTargets.drop(reads).any { it.third })
            assertEquals(setOf(original to true), PhoneScreenFixture.evidenceRequests.drop(before).toSet())
            assertEquals(0, PhoneScreenFixture.actionHistoryReads)
            assertEquals(labels, visibleLabels(root))
            assertEquals(if (expanded) "Expanded" else "Collapsed", shownButtonText("Details").stateDescription)
            assertTrue(cipher.contentEquals(pendingCiphertext()))
            assertEquals(drafts, durableDraftListing())
            assertEquals(queue, PhoneScreenFixture.sessionQueue)
            assertEquals(prompts, PhoneScreenFixture.prompts)
            assertEquals(1, PhoneScreenFixture.replacementCalls)
            assertEquals(0, PhoneScreenFixture.replacementDispatches)
            assertEquals(0, PhoneScreenFixture.sendCalls)
            assertEquals(0, PhoneScreenFixture.queueCalls)
            assertEquals(0, PhoneScreenFixture.stopCalls)
        }
    }

    @Test
    @Config(sdk = [30, 34, 37])
    fun unlockingAfterHistoryDoesNotReopenTheUnderlyingSession() {
        openRotationSession()
        val copy = recentCopy()
        openWorkspaceTool(activity.getString(R.string.phone_action_history))
        repeat(5) { drainBackground() }
        val root = activity.window.decorView
        assertFalse(visibleLabels(root).any { it.contains("12".repeat(16)) })
        shownButtonText("Details").performClick()
        assertTrue(visibleLabels(root).any { it.contains("12".repeat(16)) })
        screenOff()
        assertFalse(visibleLabels(root).any { it.contains("12".repeat(16)) })
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        repeat(10) { drainBackground() }
        assertTrue(requireNotNull(activity.authority.period).isActive(SystemClock.elapsedRealtime()))
        assertEquals(copy, recentCopy())
        assertTrue(visibleLabels(root).any { it == "Selected Session" })
    }

    @Test
    @Config(sdk = [30, 34, 37])
    fun generalHistoryRenewsWithoutVisitingUntilSessionIsSelectedAgain() {
        openRotationSession()
        val copy = recentCopy()
        val reads = PhoneScreenFixture.sessionReadTargets.size
        openWorkspaceTool(activity.getString(R.string.phone_action_history))
        repeat(5) { drainBackground() }
        renewWhileInspectingHistory()
        assertEquals(copy, recentCopy())
        assertEquals(reads, PhoneScreenFixture.sessionReadTargets.size)
        assertEquals(2, PhoneScreenFixture.actionHistoryReads)
        assertFalse(visibleLabels(activity.window.decorView).any { it.contains("12".repeat(16)) })
        shownButtonText("Details").performClick()
        assertTrue(visibleLabels(activity.window.decorView).any { it.contains("12".repeat(16)) })
        shownButtonText("Sessions").performClick()
        repeat(5) { drainBackground() }
        card("Selected Session").performClick()
        repeat(5) { drainBackground() }
        assertEquals(Triple(copy.source.target, 50, true), PhoneScreenFixture.sessionReadTargets.last())
        assertTrue(copy.version != recentCopy().version)
    }

    @Test
    fun previousSendCheckStaysBySendWithLongDraftAndMultipleMissingActions() {
        val store = openBusyFixture()
        PhoneScreenFixture.loseReplacementReply = true
        val previous = "first instruction\n".repeat(80)
        replyInput().setText(previous)
        repeat(5) { drainBackground() }
        submitTextAction { chooseReplacement() }
        val original = store.pending().single()
        val card = submittedCard(previous)
        val guidance = "Open the original Session on your computer. Look for this message. Don’t resend it.\nSession was live when checked."
        assertEquals(listOf(guidance, previous), visibleLabels(card).drop(2).take(2))
        val next = "more work\n".repeat(80)
        replyInput().setText(next)
        repeat(5) { drainBackground() }
        assertBlockedPreviousSend()
        assertTrue(visibleText("View send history"))

        store.reserve(PhoneControlRequest(original.grantId, original.grantRevision, original.periodId,
            original.receiverIdentity, original.controllerId, original.subjectId,
            phoneControlSendPayload("another instruction"), "55".repeat(16), 1, true, 3))
        reconcileTextActions()
        assertFalse(visibleText("View send history"))
        assertFalse(visibleText(guidance))
        assertBlockedPreviousSend()
        val before = PhoneScreenFixture.evidenceRequests.size
        shownButtonText("Check previous send").performClick()
        repeat(6) { drainBackground() }
        assertEquals(store.pending().map { it to true }.toSet(), PhoneScreenFixture.evidenceRequests.drop(before).toSet())
        assertTrue(next in durableEditorTexts())
    }

    @Test
    fun previousSendMissingRefreshKeepsFocusedDispatchForAnotherSession() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        val store = openTextDraftSession(textDraftIntent())
        val grant = PhoneScreenFixture.grant
        val text = "same text in another Session"
        val operation = "11".repeat(16)
        store.reserve(PhoneControlRequest(grant.grantId, grant.revision, "77".repeat(16), grant.receiverIdentity,
            "aa".repeat(16), "cc".repeat(16), phoneControlSendPayload(text), operation, 1, true, 3))
        reconcileTextActions()
        replyInput().setText(text)
        repeat(5) { drainBackground() }
        assertBlockedPreviousSend()
        PhoneScreenFixture.evidenceStates[operation] = PhoneActionState.DISPATCHED
        shownButtonText("Check previous send").performClick()
        repeat(6) { drainBackground() }
        assertTrue(visibleText("Sent to Agent. Result not known yet."))
        openSendDetails(activity.window.decorView)
        PhoneScreenFixture.evidenceFailures[operation] = PhoneControlOutcome.UNAVAILABLE
        shownButtonText("Refresh history").performClick()
        repeat(6) { drainBackground() }
        assertTrue(visibleText("Send history unavailable."))
        assertTrue(visibleText("Last known result\nSent to Agent. Result not known yet."))
        assertFalse(visibleText("Session was live when checked."))
        assertTrue(visibleLabels(activity.window.decorView).any { it.contains(operation) && it.contains("cc".repeat(16)) })
        assertNull(activity.reconciliation.evidence[operation])
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun unknownWithoutSavedCopyStillHasItsExactHistoryLink() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        val store = openTextDraftSession(textDraftIntent())
        val grant = PhoneScreenFixture.grant
        val operation = "11".repeat(16)
        val unrelated = "12".repeat(16)
        for ((id, target) in listOf(operation to "bb", unrelated to "cc")) {
            store.reserve(PhoneControlRequest(grant.grantId, grant.revision, "77".repeat(16), grant.receiverIdentity,
                "aa".repeat(16), target.repeat(16), phoneControlSendPayload("earlier $id"), id, 1, true, 3))
        }
        PhoneScreenFixture.evidenceState = PhoneActionState.UNKNOWN
        reconcileTextActions()
        replyInput().setText("not the previous text")
        repeat(5) { drainBackground() }
        assertFalse(visibleText("Previous message"))
        val check = buttonText("Check previous send")
        assertTrue(check.isEnabled)
        assertBlockedPreviousSend()
        val before = PhoneScreenFixture.evidenceRequests.size
        val bytes = pendingCiphertext()
        val exact = store.pending().single { it.operationId == operation }
        // History can see a new fence before passive reconciliation does. A
        // read of that fence is not a refresh/review or action authorization.
        PhoneScreenFixture.evidenceStates[operation] = PhoneActionState.FENCED_NO_EFFECT
        check.performClick()
        repeat(6) { drainBackground() }
        assertEquals(listOf(exact to true), PhoneScreenFixture.evidenceRequests.drop(before))
        assertTrue(visibleText("Not sent. Earlier attempt cannot run."))
        assertTrue(visibleText("Refresh this Session before reviewing a new message."))
        openSendDetails(activity.window.decorView)
        assertTrue(visibleLabels(activity.window.decorView).any { it.contains(exact.operationId) && it.contains("Not sent. Earlier attempt cannot run.") })
        assertTrue(activity.reconciliation.reviewed.isEmpty())
        assertEquals(PhoneActionState.UNKNOWN, activity.reconciliation.evidence[operation]?.state)
        assertEquals(0, PhoneScreenFixture.actionHistoryReads)
        assertEquals(0, PhoneScreenFixture.prompts)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertTrue(bytes.contentEquals(pendingCiphertext()))
        assertFalse(PhoneScreenFixture.evidenceReadOnMain)

        PhoneScreenFixture.evidenceFailures[operation] = PhoneControlOutcome.UNAVAILABLE
        shownButtonText("Refresh history").performClick()
        repeat(6) { drainBackground() }
        assertTrue(visibleText("Send history unavailable."))
        assertTrue(visibleText("Last known result\nNot sent. Earlier attempt cannot run."))
        assertTrue(activity.reconciliation.reviewed.isEmpty())
        assertEquals(PhoneActionState.UNKNOWN, activity.reconciliation.evidence[operation]?.state)
        PhoneScreenFixture.evidenceFailures.clear()

        // Do not display a focused history reply queued before screen-off.
        shownButtonText("Refresh history").performClick()
        runBackground()
        screenOff()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.isShown && it.text.contains(exact.operationId)
        })
        assertTrue(bytes.contentEquals(pendingCiphertext()))
    }

    @Test
    fun missingActionIdentityCannotBeClearedByRemovingTheOnlySavedCopy() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        val intent = textDraftIntent()
        val pending = openTextDraftSession(intent)
        val text = "interrupted local transfer"
        replyInput().setText(text)
        repeat(5) { drainBackground() }
        val store = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val key = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
        val original = store.list(key).drafts.single()
        // A prepared snapshot with no checkable operation is itself a guard.
        requireNotNull(store.retainSubmission(original, text, key) { true })
        val other = original.source.copy(target = PhoneControlTarget("aa".repeat(16), "cc".repeat(16)))
        val unrelated = PhoneDraft(other, "unrelated queue edit", emptyList(), PhoneDraftEditor(PhoneDraftInput.QUEUE, "11".repeat(16)))
        assertEquals(PhoneDraftSave.SAVED, store.save(unrelated, key) { true })
        openTextDraftSession(intent, pending)
        assertTrue(buttonText("Recover queue replacement").isShown)
        val remove = shownButtonText("Remove saved copy")
        assertTrue(remove.isEnabled)
        assertTrue(visibleText("This send may still run. Removing the copy will keep Send locked for this Session."))
        assertTrue(visibleText("Check previous send"))
        assertFalse(button(R.string.phone_send).isShown)
        shownButtonText("Reply").performClick()
        assertBlockedPreviousSend()
        remove.performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        repeat(5) { drainBackground() }
        assertEquals(1, store.list(key).submissions.size)
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.sendCalls)
        shownButtonText("Check previous send").performClick()
        repeat(4) { drainBackground() }
        assertFalse("Queue recovery belongs outside the focused Send view", buttonText("Recover queue replacement").isShown)
        assertTrue(visibleText(text))
        assertTrue(visibleText("The phone cannot identify this previous send."))
        assertTrue(visibleText("Check this Session on your computer."))
        openSendDetails(activity.window.decorView)
        assertFalse(buttonText("Recover queue replacement").isShown)
        shownButtonText("Sessions").performClick()
        repeat(5) { drainBackground() }
        assertTrue(buttonText("Recover queue replacement").isShown)
        assertTrue(unrelated in store.list(key).drafts)
        assertEquals(0, PhoneScreenFixture.actionHistoryReads)
        assertEquals(0, PhoneScreenFixture.evidenceReads)

        openWorkspaceTool("Saved")
        repeat(5) { drainBackground() }
        fun row() = activity.savedRows("Drafts").single { it.contentDescription.contains(text) }
        // A competing transfer owns the same editor until it has reserved or rolled back.
        val id = store.id(original.source)
        (activity.application as CaptureApplication).withDrafts(listOf(id)) {
            val delete = row().createAccessibilityNodeInfo().actionList.single { it.label == "Delete" }
            assertTrue(row().performAccessibilityAction(delete.id, null))
            val warning = ShadowAlertDialog.getLatestAlertDialog()
            assertTrue(shadowOf(warning).message.contains("Send stays locked"))
            warning.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
            shadowOf(Looper.getMainLooper()).idle()
            runBackground(removals)
            shadowOf(Looper.getMainLooper()).idle()
            assertTrue(visibleText(activity.getString(R.string.saved_failed)))
            assertEquals(1, store.list(key).submissions.size)
            assertTrue(store.list(key).blockedSends.isEmpty())
            PhoneControlResult.Value(Unit)
        }
        repeat(5) { drainBackground() }
        row().performClick()
        repeat(4) { drainBackground() }
        (activity.application as CaptureApplication).withDrafts(listOf(id)) {
            shownButtonText("Remove saved copy").performClick()
            ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
            shadowOf(Looper.getMainLooper()).idle()
            runBackground(removals)
            shadowOf(Looper.getMainLooper()).idle()
            assertTrue(shownButtonText("Remove saved copy").isEnabled)
            assertTrue(visibleText(activity.getString(R.string.phone_submission_discard_unavailable)))
            assertEquals(1, store.list(key).submissions.size)
            assertTrue(store.list(key).blockedSends.isEmpty())
            PhoneControlResult.Value(Unit)
        }
        shownButtonText("Remove saved copy").performClick()
        val confirm = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(shadowOf(confirm).message.contains("may still run"))
        confirm.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(6) { drainBackground() }
        assertTrue(store.list(key).submissions.isEmpty())
        assertEquals(setOf(store.id(original.source)), store.list(key).blockedSends)
        assertTrue(unrelated in store.list(key).drafts)
        assertFalse(visibleText(text))
        openTextDraftSession(intent, pending)
        replyInput().setText(text)
        repeat(6) { drainBackground() }
        assertBlockedPreviousSend()
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    // Pixel 2ca5a255, 14:46:51–56. Both instructions used the same ready page.
    @Test
    fun secondSendBeforeRefreshWaitsForTheExactWorkingTurn() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.revision = 2805
        PhoneScreenFixture.evidenceState = PhoneActionState.DISPATCHED
        val store = openTextDraftSession(textDraftIntent())
        val input = replyInput()
        input.setText("first")
        repeat(5) { drainBackground() }
        submitTextAction { button(R.string.phone_send).performClick() }
        assertEquals(2805L, store.pending().single().expectedRevision)
        input.setText("second")
        repeat(5) { drainBackground() }
        assertEquals(2805L, activity.sessionScreen.sessionPage?.revision)
        assertFalse(shownButtonText("Stop").isEnabled)
        assertTrue(visibleText("Send offers Add to queue or Stop current work."))
        val waiting = openBusySendReview()
        assertFalse(sendChoice(waiting, "Add to queue").isEnabled)
        assertFalse(sendChoice(waiting, "Stop current work and do this next").isEnabled)
        repeat(5) { drainBackground() }
        assertTrue("An unchanged page cannot end the review", waiting.isShowing)
        assertEquals(1, PhoneScreenFixture.sendCalls)
        makeSessionBusy()
        refreshWritingSession()
        val fresh = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(fresh.isShowing)
        assertTrue(sendChoice(fresh, "Add to queue").isEnabled)
        val interrupt = sendChoice(fresh, "Stop current work and do this next")
        assertTrue(interrupt.isEnabled)
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.replacementCalls)
        submitTextAction { interrupt.performClick() }
        assertEquals(2806L, store.pending().single { it.action == 10 }.expectedRevision)
        assertEquals(PhoneScreenFixture.stopTurnId, PhoneScreenFixture.replacementOriginalTurn)
    }

    @Test
    fun provisionalReviewCannotSendWhenTheNewPageIsIdleOrTheDialogIsCancelled() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        PhoneScreenFixture.returnSendRecord = true
        val store = openTextDraftSession(textDraftIntent())
        val input = replyInput()
        input.setText("first")
        repeat(5) { drainBackground() }
        submitTextAction { button(R.string.phone_send).performClick() }
        input.setText("second")
        repeat(5) { drainBackground() }
        openBusySendReview().cancel()
        repeat(6) { drainBackground() }
        assertFalse(ShadowAlertDialog.getLatestAlertDialog().isShowing)
        val waiting = openBusySendReview()
        PhoneScreenFixture.revision++
        repeat(6) { drainBackground() }
        assertFalse(waiting.isShowing)
        assertEquals(1, store.pending().size)
        assertEquals("second", input.text.toString())
        assertTrue(button(R.string.phone_send).isEnabled)
        assertEquals(1, PhoneScreenFixture.sendCalls)
        submitTextAction { button(R.string.phone_send).performClick() }
        assertEquals(2, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun fencedDirectSendRestoresTextAndReadsBusySessionImmediately() = busyRefusal(receipt = true)

    // A failure at prepare can return unavailable while history proves no effect.
    @Test
    fun fencedAtPrepareRestoresTextFromImmediateHistoryCheck() = busyRefusal(receipt = false)

    @Test
    fun busyRefusalKeepsANewerEdit() = busyRefusal(receipt = false, newer = true)

    private fun busyRefusal(receipt: Boolean, newer: Boolean = false) {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.evidenceState = PhoneActionState.FENCED_NO_EFFECT
        PhoneScreenFixture.returnSendRecord = receipt
        PhoneScreenFixture.sendOutcome = PhoneControlOutcome.UNAVAILABLE
        val store = openTextDraftSession(textDraftIntent())
        val input = replyInput()
        input.setText("keep this")
        repeat(5) { drainBackground() }
        makeSessionBusy()
        PhoneScreenFixture.revision++
        if (newer) PhoneScreenFixture.onEvidenceRead = {
            PhoneScreenFixture.onEvidenceRead = null
            activity.runOnUiThread { input.setText("newer edit") }
        }
        try {
            submitTextAction { button(R.string.phone_send).performClick() }
            repeat(6) { drainBackground() }
        } finally {
            PhoneScreenFixture.onEvidenceRead = null
        }
        assertEquals(if (newer) "newer edit" else "keep this", input.text.toString())
        submittedCard("keep this")
        assertEquals("running", activity.sessionScreen.sessionPage?.status)
        assertTrue(visibleText("The Agent started working. Your message was not sent."))
        openBusySendReview().cancel()
        assertEquals(1, store.pending().size)
        assertEquals(1, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun eachQueuedSendKeepsItsOwnExactCopyAndOnlyItsCompletionClearsIt() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.evidenceState = PhoneActionState.QUEUED
        val intent = textDraftIntent()
        val store = openTextDraftSession(intent)
        val input = replyInput()
        for (text in listOf("first queued instruction", "second queued instruction")) {
            input.setText(text)
            repeat(5) { drainBackground() }
            assertTrue(button(R.string.phone_send).isEnabled)
            submitTextAction { button(R.string.phone_send).performClick() }
            assertEquals("", input.text.toString())
            quietSubmission(text)
        }
        quietSubmission("first queued instruction")
        val pending = store.pending()
        val first = requireNotNull(pending[0].draft)
        val second = requireNotNull(pending[1].draft)
        assertFalse(first == second)
        assertEquals(first.id, second.id)
        assertEquals(2, PhoneScreenFixture.sendCalls)

        // The same words typed again are a newly saved editor version, even though
        // they are byte-for-byte the same as the first accepted instruction.
        input.setText("first queued instruction")
        repeat(5) { drainBackground() }
        assertEquals("first queued instruction", input.text.toString())
        assertTrue(visibleText("Not sent yet. Saved on this phone."))
        assertEquals(pending, store.pending())
        PhoneScreenFixture.evidenceStates[pending[0].operationId] = PhoneActionState.COMPLETED
        PhoneScreenFixture.evidenceStates[pending[1].operationId] = PhoneActionState.REJECTED
        reconcileTextActions()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.isShown && it !is EditText && it.text.toString() == "first queued instruction"
        })
        val card = submittedCard("second queued instruction")
        assertTrue(visibleText("Send rejected."))
        assertEquals("first queued instruction", input.text.toString())
        val restore = views(card).filterIsInstance<Button>().single { it.text.toString() == "Copy to box" }
        assertFalse(restore.isEnabled)
        assertTrue(visibleText("Clear the new message before copying this text."))
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals(pending, store.pending())
        assertEquals(2, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun submittedVersionAndLaterEditSurviveScreenOffBeforeTheActionCallback() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sendOutcome = PhoneControlOutcome.UNAVAILABLE
        val store = openTextDraftSession(textDraftIntent())
        openFixtureAccess()
        val input = replyInput()
        input.setText("submitted before lock")
        repeat(4) { drainBackground() }
        button(R.string.phone_send).performClick()
        runBackground() // reserve/transmit, but don't deliver the UI completion yet
        val pending = store.pending()
        assertEquals(1, pending.size)
        assertEquals(1, PhoneScreenFixture.sendCalls)
        input.setText("next typed before lock")
        screenOff()
        repeat(6) { drainBackground() }
        assertFalse(visibleText("submitted before lock"))
        assertFalse(visibleText("next typed before lock"))
        openFixtureAccess(act = false)
        assertEquals("next typed before lock", replyInput().text.toString())
        submittedCard("submitted before lock")
        assertEquals(pending, store.pending())
        assertEquals(1, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun cancellingStopAndSendProofKeepsTheBoxAndCreatesNoCardOrAction() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionStatus = "prompting"
        PhoneScreenFixture.stopTurnId = "ab".repeat(16)
        val store = openTextDraftSession(textDraftIntent())
        val input = replyInput()
        input.setText("not submitted without proof")
        repeat(4) { drainBackground() }
        chooseReplacement()
        repeat(4) { drainBackground() }
        assertTrue(store.pendingForAdmission().isEmpty())
        assertFalse(visibleText("Previous message"))
        requireNotNull(PhoneScreenFixture.error).invoke(true)
        repeat(4) { drainBackground() }
        assertEquals("not submitted without proof", input.text.toString())
        assertTrue(visibleText("Not sent yet. Saved on this phone."))
        assertTrue(hasText(R.string.phone_auth_cancelled))
        assertFalse(visibleText("Previous message"))
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.replacementCalls)
        assertEquals(0, PhoneScreenFixture.replacementDispatches)
    }

    @Test
    fun dispatchedReplacementIsLabelledSubmittedNotUnsent() {
        val store = beginHeldReplacement()
        val input = replyInput()
        acknowledgeHeldReplacement()
        assertEquals("", input.text.toString())
        submittedCard("reviewed replacement")
        assertTrue(visibleText("Not sure if it was sent."))
        assertFalse(button(R.string.phone_send).isEnabled)
        observeHeldReplacementDispatch()

        // A cancelled original turn is not the terminal outcome of this text.
        assertTrue(visibleText("Sent to Agent. Result not known yet."))
        assertFalse(hasText(R.string.phone_replacement_cancel_acknowledged))
        assertEquals("", input.text.toString())
        submittedCard("reviewed replacement")
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals(listOf(10, 11), store.pending().map { it.action })

        val queue = requireNotNull(PhoneScreenFixture.sessionQueue)
        PhoneScreenFixture.sessionQueue = queue.copy(revision = 4, uncertain = true,
            replacement = requireNotNull(queue.replacement).copy(status = "uncertain"))
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(8) { drainBackground() }
        assertTrue(visibleText("Sent to Agent. Result unknown."))
        assertEquals("", input.text.toString())
        submittedCard("reviewed replacement")

        // Queue disappearance is the usual post-turn projection, not terminal
        // replacement evidence. Keep the submitted version and both bindings.
        PhoneScreenFixture.sessionQueue = queue.copy(uncertain = false)
        removeHeldReplacementFromPage()
        assertTrue(visibleText("Sent to Agent. Result not known yet."))
        assertEquals("", input.text.toString())
        submittedCard("reviewed replacement")
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals(listOf(10, 11), store.pending().map { it.action })

        PhoneScreenFixture.evidenceStates["14".repeat(16)] = PhoneActionState.UNKNOWN
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(8) { drainBackground() }
        assertTrue(visibleText("Sent to Agent. Result unknown."))
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals("", input.text.toString())
        submittedCard("reviewed replacement")
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun completedReplacementConsumesItsExactDraftOnlyAfterDispatchCompletion() {
        val store = beginHeldReplacement()
        val input = replyInput()
        val drafts = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        val listing = drafts.list(key)
        assertTrue(listing.drafts.isEmpty())
        val (submitted, original) = listing.submissions.entries.single()
        assertEquals("reviewed replacement", original.submitted?.text)
        assertEquals(submitted, store.pending().single { it.action == 10 }.draft)
        acknowledgeHeldReplacement()
        assertEquals(mapOf(submitted to original), drafts.list(key).submissions)
        assertEquals(submitted, store.pending().single { it.action == 11 }.draft)
        observeHeldReplacementDispatch()
        assertEquals(mapOf(submitted to original), drafts.list(key).submissions)
        assertEquals("", input.text.toString())
        submittedCard("reviewed replacement")

        val intent = activity.intent
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val reopened = replyInput()
        assertEquals("", reopened.text.toString())
        submittedCard("reviewed replacement")
        assertFalse(button(R.string.phone_send).isEnabled)
        completeHeldReplacement()
        assertEquals("", reopened.text.toString())
        assertTrue(drafts.list(key).drafts.isEmpty())
        assertTrue(drafts.list(key).submissions.isEmpty())
        assertFalse(visibleText("Previous message"))
        assertTrue(visibleText("Replacement completed."))
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertTrue(store.pending().any { it.action == 11 })
    }

    @Test
    fun refusedReplacementDispatchKeepsTextAndRequiresReview() {
        val store = beginHeldReplacement()
        acknowledgeHeldReplacement()
        val input = replyInput()
        val draft = store.pending().single { it.action == 11 }.draft
        PhoneScreenFixture.evidenceStates["14".repeat(16)] = PhoneActionState.REJECTED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(8) { drainBackground() }
        assertTrue(visibleText("Send rejected."))
        assertTrue(hasText(R.string.phone_send_rejected))
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals("", input.text.toString())
        submittedCard("reviewed replacement")
        assertEquals(draft, store.pending().single { it.action == 11 }.draft)
        val rejected = store.pending()
        buttonText("Copy to box").performClick()
        repeat(5) { drainBackground() }
        assertEquals("reviewed replacement", input.text.toString())
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals(rejected, store.pending())
        input.setText("")
        repeat(5) { drainBackground() }

        PhoneScreenFixture.evidenceStates["14".repeat(16)] = PhoneActionState.FENCED_NO_EFFECT
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(8) { drainBackground() }
        assertTrue(visibleText("Not sent. Earlier attempt cannot run."))
        assertTrue(hasText(R.string.phone_send_review))
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals("", input.text.toString())
        submittedCard("reviewed replacement")
        val retained = store.pending()
        buttonText("Copy to box").performClick()
        repeat(5) { drainBackground() }
        assertEquals("reviewed replacement", input.text.toString())
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals(retained, store.pending())
        submittedCard("reviewed replacement")
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun replacementCompletionPreservesEditsMadeBeforeItsDispatchAndAcrossReopen() {
        val store = beginHeldReplacement()
        val input = replyInput()
        val submitted = requireNotNull(store.pending().single { it.action == 10 }.draft)
        input.setText("a new instruction")
        repeat(5) { drainBackground() }
        acknowledgeHeldReplacement()
        assertEquals(submitted, store.pending().single { it.action == 11 }.draft)
        observeHeldReplacementDispatch()
        assertEquals("reviewed replacement", PhoneScreenFixture.replacementText)
        assertEquals("a new instruction", input.text.toString())
        assertTrue(visibleText("Sent to Agent. Result not known yet."))
        submittedCard("reviewed replacement")
        assertTrue(button(R.string.phone_send).isEnabled)

        val intent = activity.intent
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val reopened = replyInput()
        assertEquals("a new instruction", reopened.text.toString())
        submittedCard("reviewed replacement")
        completeHeldReplacement()
        assertEquals("a new instruction", reopened.text.toString())
        assertTrue(visibleText("Replacement completed."))
        assertFalse(visibleText("Previous message"))
        val drafts = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        assertEquals("a new instruction", drafts.list(SecretKeySpec(ByteArray(32) { 7 }, "AES")).drafts.single().text)
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun dispatchedReplacementDoesNotMakeOrdinaryWaitingRowsLookRunnable() {
        val store = beginHeldReplacement()
        acknowledgeHeldReplacement()
        observeHeldReplacementDispatch()
        val queue = requireNotNull(PhoneScreenFixture.sessionQueue)
        assertTrue(visibleText("Paused · 2"))
        val rows = assertWaitingBlocks(queue.entries, paused = true)
        assertTrue(rows.all { views(it).filterIsInstance<Button>().single().isEnabled })
        val replacementHeading = shownText("Stop and send replacement · dispatched")
        val replacement = replacementHeading.parent as ViewGroup
        assertTrue(replacementHeading.createAccessibilityNodeInfo().isHeading)
        assertSame(rows.last().parent, replacement.parent)
        assertTrue(replacement !in rows && replacement.background != null)
        val section = replacement.parent as ViewGroup
        assertTrue(section.indexOfChild(replacement) < section.indexOfChild(rows.first()))
        assertEquals(listOf("Stop and send replacement · dispatched", "reviewed replacement", "Target cancellation: acknowledged"),
            views(replacement).filterIsInstance<TextView>().filter { it.isShown }.map { it.text.toString() }.toList())
        assertTrue(visibleText("Stop: acknowledged"))
        assertTrue(queue.paused)
        assertEquals(0, PhoneScreenFixture.queueCalls)
        assertTrue(button(R.string.phone_queue_continue).isEnabled)
        button(R.string.phone_queue_continue).performClick()
        repeat(5) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.queueCalls)
        assertEquals(queue.revision, PhoneScreenFixture.queueRevision)
        assertEquals(8, store.pending().single { it.action in 5..8 }.action)
        assertEquals(queue.entries, requireNotNull(PhoneScreenFixture.sessionQueue).entries)
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
    }

    @Test
    fun dispatchAndDraftStatusStayBesideTheEditorAndSendControls() {
        val store = beginHeldReplacement()
        acknowledgeHeldReplacement()
        observeHeldReplacementDispatch()
        val input = replyInput()
        val send = button(R.string.phone_send)
        val voice = button(R.string.phone_voice_start)
        val panel = input.parent.parent as ViewGroup
        fun assertComposerOrder(draftLabel: String) {
            val card = submittedCard("reviewed replacement")
            val dispatch = shownText("Sent to Agent. Result not known yet.")
            assertSame(card, dispatch.parent)
            assertTrue(views(activity.scroll).any { it === card })
            assertTrue(views(activity.sendDock).any { it === panel })
            val draft = shownText(draftLabel)
            val siblings = views(activity.window.decorView).filterIsInstance<TextView>().filter { it.isShown }.toList()
            val hint = shownText("Send offers Add to queue or Stop current work.")
            assertEquals("Next editor, draft status, choices and buttons must be contiguous",
                listOf(input, voice, draft, hint, shownButtonText("Stop"), send), siblings.drop(siblings.indexOf(input)).take(6))
            assertSame("The microphone stays in the message box", input.parent, voice.parent)
            assertFalse(visibleText("Voice input"))
            val ordered = views(activity.window.decorView).filter { it.isShown }.toList()
            assertTrue(ordered.indexOf(card) < ordered.indexOf(shownText("New message")))
            assertTrue(ordered.indexOf(shownText("New message")) < ordered.indexOf(input))
            assertTrue(shownText("New message").createAccessibilityNodeInfo().isHeading)
            assertTrue(shownText("Messages").createAccessibilityNodeInfo().isHeading)
            assertEquals(draftLabel, draft.createAccessibilityNodeInfo().text.toString())
        }
        assertComposerOrder("Write a new message to send.")
        assertEquals("", input.text.toString())
        assertFalse(send.isEnabled)
        assertTrue(activity.window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        val pending = store.pending()
        assertEquals(listOf(10, 11), pending.map { it.action })
        val queue = PhoneScreenFixture.sessionQueue

        input.append("new draft")
        repeat(5) { drainBackground() }
        assertComposerOrder(activity.getString(R.string.phone_next_draft_saved))
        assertTrue(send.isEnabled)
        val drafts = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        assertEquals("new draft", drafts.list(SecretKeySpec(ByteArray(32) { 7 }, "AES")).drafts.single().text)
        assertEquals(queue, PhoneScreenFixture.sessionQueue)
        assertEquals(pending, store.pending())
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.queueCalls)
    }

    @Test
    fun lostStopAndSendReplyNeverRedirectsAfterControllerChanges() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionStatus = "prompting"
        PhoneScreenFixture.loseReplacementReply = true
        val oldTarget = PhoneControlTarget("0d635ff84b05cea732ce956038cba1c4", "4c5117cd8a8f7f1f1fb4635b063efef8")
        val newTarget = PhoneControlTarget("606e5620c25574c756f24fb7da5ff86e", "40026558d46e2af8c78cc2e7935b11fa")
        val turn = "d2aec0cbd776a966e305300c1d80ea1f"
        val original = "57e35b27a6da0471556f84aa71f813a2"
        val waiting = PhoneQueueEntry("3deb3e7d0f77905d15dda8f844680cd8", "qa keep text", false)
        PhoneScreenFixture.replacementOperationId = original
        PhoneScreenFixture.stopTurnId = turn
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(19, false, false, listOf(waiting), null, null)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, oldTarget.controllerId)
            .putExtra(PhoneControlActivity.SUBJECT_ID, oldTarget.subjectId)
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", disposablePendingStore())
        openFixtureAccess()
        replyInput().setText("Qa stop replacement")
        repeat(5) { drainBackground() }
        chooseReplacement()
        repeat(5) { drainBackground() }

        PhoneScreenFixture.staleRead = true
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        repeat(5) { drainBackground() }
        assertTrue(hasText(R.string.phone_stale))
        assertEquals(0, PhoneScreenFixture.replacementDispatches)

        PhoneScreenFixture.staleRead = false
        PhoneScreenFixture.controllerId = newTarget.controllerId
        PhoneScreenFixture.sessionRows = listOf(PhoneControlSessionSummary(newTarget.subjectId, "QA Pixel B", "mock", "/work", "ready", false, nameTruncated = false))
        PhoneScreenFixture.sessionStatus = "ready"
        PhoneScreenFixture.stopTurnId = null
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(26, true, false, listOf(waiting), null,
            PhoneQueueReplacement(PhoneQueueEntry("3c95639578d41d7eb18695134e28be85", "Qa stop replacement", false),
                "acknowledged", "acknowledged", turn, original))
        button(R.string.phone_sessions).performClick()
        repeat(5) { drainBackground() }
        cardViews().single { it.target.subjectId == newTarget.subjectId }.performClick()
        repeat(8) { drainBackground() }
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(20))
        repeat(8) { drainBackground() }
        assertTrue(PhoneScreenFixture.sessionReadTargets.any { it.first == newTarget })
        assertEquals(0, PhoneScreenFixture.replacementDispatches)
        assertTrue(visibleText("Paused · 1"))
        assertTrue(button(R.string.phone_stop).isEnabled)
    }

    private fun replacementReplyAcrossPause(resumeBeforeCallback: Boolean) {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionStatus = "prompting"
        PhoneScreenFixture.loseReplacementReply = true
        val turn = "ab".repeat(16)
        val entry = "cd".repeat(16)
        val original = "13".repeat(16)
        PhoneScreenFixture.stopTurnId = turn
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(1, false, false, emptyList(), null, null)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", disposablePendingStore())
        openFixtureAccess()
        val period = requireNotNull(PhoneScreenFixture.lastPeriod)
        replyInput().setText("pause replacement")
        repeat(5) { drainBackground() }
        chooseReplacement()
        shadowOf(Looper.getMainLooper()).idle()
        runBackground() // Owner admission and lost reply finish before the UI callback.
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        controller.pause().stop()
        if (!resumeBeforeCallback) shadowOf(Looper.getMainLooper()).idle()
        PhoneScreenFixture.revision++
        PhoneScreenFixture.sessionStatus = "ready"
        PhoneScreenFixture.stopTurnId = null
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(3, true, false, emptyList(), null,
            PhoneQueueReplacement(PhoneQueueEntry(entry, "pause replacement", false), "acknowledged", "acknowledged", turn, original))
        controller.restart().start().resume()
        repeat(8) { drainBackground() }
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(15))
        repeat(8) { drainBackground() }
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        repeat(8) { drainBackground() }
        assertTrue(period === PhoneScreenFixture.lastPeriod)
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        assertEquals(Triple(turn, entry, original), PhoneScreenFixture.replacementTarget)
    }

    @Test
    fun lostReplacementReplyWhilePausedUsesTheSamePeriod() = replacementReplyAcrossPause(false)

    @Test
    fun lostReplacementReplyAfterResumeUsesTheSamePeriod() = replacementReplyAcrossPause(true)

    @Test
    fun lateReplacementReplyAfterScreenLockCannotUseNewPeriod() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionStatus = "prompting"
        PhoneScreenFixture.loseReplacementReply = true
        val turn = "ab".repeat(16)
        PhoneScreenFixture.stopTurnId = turn
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(1, false, false, emptyList(), null, null)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", disposablePendingStore())
        openFixtureAccess()
        val oldPeriod = requireNotNull(PhoneScreenFixture.lastPeriod)
        replyInput().setText("locked replacement")
        repeat(5) { drainBackground() }
        chooseReplacement()
        shadowOf(Looper.getMainLooper()).idle()
        runBackground()
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        screenOff()
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        PhoneScreenFixture.revision++
        PhoneScreenFixture.sessionStatus = "ready"
        PhoneScreenFixture.stopTurnId = null
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(3, true, false, emptyList(), null,
            PhoneQueueReplacement(PhoneQueueEntry("cd".repeat(16), "locked replacement", false),
                "acknowledged", "acknowledged", turn, "13".repeat(16)))
        openFixtureAccess()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(15))
        repeat(8) { drainBackground() }
        assertTrue(oldPeriod !== PhoneScreenFixture.lastPeriod)
        assertEquals(0, PhoneScreenFixture.replacementDispatches)
        assertTrue(button(R.string.phone_stop).isEnabled)
    }

    @Test
    fun lockingBeforeCancellationAcknowledgementNeverDispatchesTheReplacement() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionStatus = "prompting"
        val turn = "ab".repeat(16)
        PhoneScreenFixture.stopTurnId = turn
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", disposablePendingStore())
        openFixtureAccess()
        replyInput().setText("keep this draft")
        repeat(5) { drainBackground() }
        chooseReplacement()
        repeat(5) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        screenOff()
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        PhoneScreenFixture.revision++
        PhoneScreenFixture.sessionStatus = "ready"
        PhoneScreenFixture.stopTurnId = null
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(3, true, false, emptyList(), null,
            PhoneQueueReplacement(PhoneQueueEntry("cd".repeat(16), "keep this draft", false),
                "acknowledged", "acknowledged", turn, "13".repeat(16)))
        openFixtureAccess()
        assertEquals(0, PhoneScreenFixture.replacementDispatches)
        assertTrue(button(R.string.phone_stop).isEnabled)
        assertEquals("", replyInput().text.toString())
        submittedCard("keep this draft")
    }

    @Test
    fun answerIsExplicitAndLostReplyReopensWithoutResending() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val question = PhoneControlEntry.Question(12, "reusable-request", "Which color?", listOf(
            PhoneControlOption("Red", "", ""), PhoneControlOption("Blue", "", ""),
        ), false, false, "default")
        PhoneScreenFixture.latest = listOf(question)
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(question), false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        views(activity.window.decorView).filterIsInstance<RadioButton>().single { it.text.toString().contains("Blue") }.performClick()
        assertEquals(0, PhoneScreenFixture.answerCalls)
        buttonText("Answer").performClick()
        assertFalse(buttonText("Answer").isEnabled)
        repeat(4) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.answerCalls)
        assertEquals(12L to 2, PhoneScreenFixture.answered)
        assertFalse(PhoneScreenFixture.answerOnMain)
        assertEquals(1, PhoneScreenFixture.prompts)
        assertEquals(4, store.pending().single().action)
        assertTrue(hasText(R.string.phone_answer_unknown))
        assertFalse(buttonText("Answer").isEnabled)

        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        assertEquals(1, PhoneScreenFixture.answerCalls)
        assertTrue(PhoneScreenFixture.evidenceOperationIds.contains(store.pending().single().operationId))
        assertFalse(PhoneScreenFixture.evidenceReadOnMain)
        assertTrue(hasText(R.string.phone_answer_unknown))
        assertFalse(buttonText("Answer").isEnabled)

        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(3) { drainBackground() }
        assertTrue(hasText(R.string.phone_answer_accepted))
        assertFalse(buttonText("Answer").isEnabled)
        assertEquals(1, PhoneScreenFixture.answerCalls)
    }

    @Test
    fun removedAnswerDetailsDoNotPermitAnotherAnswer() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val question = PhoneControlEntry.Question(12, "request", "Which color?", listOf(
            PhoneControlOption("Blue", "", ""),
        ), false, false, "default")
        PhoneScreenFixture.latest = listOf(question)
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(question), false)
        PhoneScreenFixture.sessionStatus = "prompting"
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        views(activity.window.decorView).filterIsInstance<RadioButton>().single { it.isShown }.performClick()
        buttonText("Answer").performClick()
        repeat(4) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.answerCalls)
        PhoneScreenFixture.evidenceState = PhoneActionState.DETAILS_REMOVED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(5) { drainBackground() }
        assertFalse(buttonText("Answer").isEnabled)
        assertEquals(1, store.pending().size)
        buttonText("Answer").performClick()
        repeat(3) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.answerCalls)
    }

    @Test
    fun queuedAnswerDoesNotOutliveTheUnlockedScreen() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val question = PhoneControlEntry.Question(1, "request-1", "Which color?", listOf(
            PhoneControlOption("Blue", "", ""),
        ), false, false, "default")
        PhoneScreenFixture.latest = listOf(question)
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(question), false)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        views(activity.window.decorView).filterIsInstance<RadioButton>().single { it.isShown }.performClick()
        buttonText("Answer").performClick()
        screenOff()
        drainBackground()
        assertEquals(0, PhoneScreenFixture.answerCalls)
        assertEquals(emptyList<PendingPhoneAction>(), store.pendingForAdmission())
    }

    @Test
    fun outOfScopeAnswerExplainsAccessAndKeepsOriginalIdentity() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.answerOutcome = PhoneControlOutcome.OUT_OF_SCOPE
        val question = PhoneControlEntry.Question(1, "request-1", "Which color?", listOf(
            PhoneControlOption("Blue", "", ""),
        ), false, false, "default")
        PhoneScreenFixture.latest = listOf(question)
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(listOf(question), false)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        views(activity.window.decorView).filterIsInstance<RadioButton>().single { it.isShown }.performClick()
        buttonText("Answer").performClick()
        repeat(4) { drainBackground() }
        assertTrue(hasText(R.string.phone_answer_out_of_scope))
        assertEquals(1, store.pending().size)
        assertFalse(buttonText("Answer").isEnabled)
        assertEquals(1, PhoneScreenFixture.answerCalls)
    }

    @Test
    fun cancellingSessionAcceptsAnOrdinarySendWhileItsQueueRemainsPaused() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.sessionStatus = "cancelling"
        PhoneScreenFixture.stopTurnId = "cd".repeat(16)
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(4, true, false,
            listOf(PhoneQueueEntry("ab".repeat(16), "waiting on desktop", false)), null, null)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val input = replyInput()
        input.setText("add after cancellation")
        repeat(5) { drainBackground() }
        assertTrue(button(R.string.phone_send).isEnabled)
        val review = openBusySendReview()
        assertChoiceReason(review, sendChoice(review, "Stop current work and do this next"), "already stopping")
        sendChoice(review, "Add to queue").performClick()
        repeat(5) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals("add after cancellation", PhoneScreenFixture.sentText)
        assertEquals("", input.text.toString())
        quietSubmission("add after cancellation")
        assertTrue(requireNotNull(PhoneScreenFixture.sessionQueue).paused)
        assertEquals("waiting on desktop", requireNotNull(PhoneScreenFixture.sessionQueue).entries.single().text)
        assertEquals(3, store.pending().single().action)
        assertEquals(0, PhoneScreenFixture.queueCalls)
        assertEquals(0, PhoneScreenFixture.replacementCalls)
        assertEquals(0, PhoneScreenFixture.stopCalls)
        PhoneScreenFixture.evidenceState = PhoneActionState.QUEUED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(5) { drainBackground() }
        assertEquals(PhoneActionState.QUEUED, activity.reconciliation.evidence.values.single().state)
        quietSubmission("add after cancellation")
        assertFalse(button(R.string.phone_send).isEnabled)
        input.setText("another waiting instruction")
        repeat(4) { drainBackground() }
        assertTrue(button(R.string.phone_send).isEnabled)
    }

    private fun openBusyFixture(fromSessionList: Boolean = false): PendingPhoneActionStore {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        makeSessionBusy()
        return if (fromSessionList) openRotationSession() else openTextDraftSession(textDraftIntent())
    }

    private fun makeSessionBusy() {
        PhoneScreenFixture.sessionStatus = "running"
        PhoneScreenFixture.stopTurnId = "ac".repeat(16)
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(1, false, false, listOf(
            PhoneQueueEntry("01".repeat(16), "first waiting", false),
            PhoneQueueEntry("02".repeat(16), "second waiting", false),
        ), PhoneQueueActive(PhoneQueueEntry("03".repeat(16), "current work", false), "dispatched"), null)
    }

    // cp30n #8790–97: opened idle, desktop became busy before the first edit.
    // Recreation was not observed on Pixel. Exercise that path separately.
    @Test
    fun freshSendChecksBrieflyThenBacksOffWithoutResending() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        openTextDraftSession(textDraftIntent())
        replyInput().setText("Check the trail")
        repeat(4) { drainBackground() }
        submitTextAction { button(R.string.phone_send).performClick() }
        val first = PhoneScreenFixture.evidenceReads
        fun tick() {
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(500))
            repeat(6) { drainBackground() }
        }
        tick()
        assertTrue(PhoneScreenFixture.evidenceReads > first)
        repeat(12) { tick() }
        val afterWindow = PhoneScreenFixture.evidenceReads
        repeat(4) { tick() }
        assertEquals(afterWindow, PhoneScreenFixture.evidenceReads)
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertTrue(PhoneScreenFixture.evidenceRequests.all { it.second })
    }

    @Test
    @Config(sdk = [30, 34, 37])
    fun busySendNamesInitialSelectionAfterPassiveRefresh() {
        PhoneScreenFixture.sendSupported = true
        val store = openRotationSession()
        makeSessionBusy()
        PhoneScreenFixture.revision++
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        repeat(6) { drainBackground() }
        assertFalse(PhoneScreenFixture.sessionReadTargets.last().third)
        checkBusyDestination(store, "Selected Session")
    }

    @Test
    @Config(sdk = [30, 34, 37], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun busySendNamesRestoredSelectionBeforeFirstEdit() {
        PhoneScreenFixture.sendSupported = true
        val store = openRotationSession()
        val copy = recentCopy()
        makeSessionBusy()
        PhoneScreenFixture.revision++
        val state = rotateSession(Configuration.ORIENTATION_LANDSCAPE, store)
        assertNoSavedContent(state, "Selected Session")
        repeat(10) { drainBackground() }
        assertEquals(copy, recentCopy())
        assertTrue(durableDraftListing().drafts.isEmpty())
        checkBusyDestination(store, "Selected Session")
    }

    @Test
    @Config(sdk = [30, 34, 37])
    fun busySendShowsOnlyExactIdsWhenTheDestinationHasNoName() {
        shadowOf(RuntimeEnvironment.getApplication()).grantPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        checkBusyDestination(openBusyFixture(), null)
    }

    private fun checkBusyDestination(store: PendingPhoneActionStore, name: String?) {
        val queue = requireNotNull(PhoneScreenFixture.sessionQueue)
        replyInput().setText("fresh instruction")
        repeat(5) { drainBackground() }
        val draft = durableDraftListing()
        assertEquals("fresh instruction", draft.drafts.single().text)
        val dialog = openBusySendReview()
        val root = requireNotNull(dialog.window).decorView
        openSendDetails(root)
        val ids = "Controller: ${"aa".repeat(16)}\nSession: ${"bb".repeat(16)}"
        val heading = views(root).filterIsInstance<TextView>().single { it.isShown && it.text.endsWith(ids) }
        assertEquals(if (name == null) ids else "Review what will be sent to $name\n$ids",
            heading.createAccessibilityNodeInfo().text.toString())
        dialog.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        repeat(4) { drainBackground() }
        assertFalse(dialog.isShowing)
        assertEquals("fresh instruction", replyInput().text.toString())
        assertEquals(draft, durableDraftListing())
        assertEquals(queue, PhoneScreenFixture.sessionQueue)
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.prompts + PhoneScreenFixture.sendCalls + PhoneScreenFixture.queueCalls +
            PhoneScreenFixture.stopCalls + PhoneScreenFixture.replacementCalls + PhoneScreenFixture.replacementDispatches)
    }

    @Test
    @Config(sdk = [34, 37], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun busySendDetailsNamesTheSelectedSessionAfterRestoringAnEditedDraft() {
        val store = openBusyFixture(fromSessionList = true)
        val queue = requireNotNull(PhoneScreenFixture.sessionQueue)
        replyInput().setText("saved draft")
        repeat(5) { drainBackground() }
        assertEquals(setOf("saved draft"), durableEditorTexts())
        rotateSession(Configuration.ORIENTATION_LANDSCAPE, store)
        repeat(10) { drainBackground() }
        replyInput().append(" plus example")
        repeat(5) { drainBackground() }
        val state = rotateSession(Configuration.ORIENTATION_PORTRAIT, store)
        assertNoSavedContent(state, "Selected Session", "saved draft")
        repeat(10) { drainBackground() }
        val draft = durableDraftListing()
        assertEquals("saved draft plus example", draft.drafts.single().text)
        val dialog = openBusySendReview()
        val root = requireNotNull(dialog.window).decorView
        openSendDetails(root)
        val heading = views(root).filterIsInstance<TextView>().single {
            it.isShown && it.text.startsWith("Review what will be sent to ")
        }
        assertEquals("Review what will be sent to Selected Session\nController: ${"aa".repeat(16)}\nSession: ${"bb".repeat(16)}",
            heading.createAccessibilityNodeInfo().text.toString())
        dialog.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        repeat(4) { drainBackground() }
        assertFalse(dialog.isShowing)
        assertEquals("saved draft plus example", replyInput().text.toString())
        assertEquals(draft, durableDraftListing())
        assertEquals(queue, PhoneScreenFixture.sessionQueue)
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.prompts + PhoneScreenFixture.sendCalls + PhoneScreenFixture.queueCalls +
            PhoneScreenFixture.stopCalls + PhoneScreenFixture.replacementCalls + PhoneScreenFixture.replacementDispatches)
    }

    private fun assertBlockedInterruptionDetails(root: View, reason: String) {
        val lines = views(root).filterIsInstance<TextView>().filter { it.isShown }.toList()
        val heading = lines.single { it.isAccessibilityHeading && it.text.toString() == "Stop current work and do this next" }
        val message = lines[lines.indexOf(heading) + 1]
        assertEquals(reason, message.createAccessibilityNodeInfo().text.toString())
        assertTrue(message.parent === heading.parent)
        assertTrue(lines.indexOf(heading) > lines.indexOfFirst { it.isAccessibilityHeading && it.text.toString() == "Add to queue" })
    }

    private fun assertInterruptionReview(dialog: AlertDialog, waiting: Int) {
        val add = sendChoice(dialog, "Add to queue")
        val stop = sendChoice(dialog, "Stop current work and do this next")
        val summary = when (waiting) {
            0 -> "Only this after cancellation. Changes stay."
            1 -> "Only this after cancellation. One stays paused. Changes stay."
            else -> "Only this after cancellation. Others stay paused. Changes stay."
        }
        assertEquals(summary, sendChoiceLine(dialog, stop).createAccessibilityNodeInfo().text.toString())
        val content = stop.parent as ViewGroup
        assertTrue(add.parent === content && content.indexOfChild(add) < content.indexOfChild(stop))
        assertTouchControl(stop, "Stop current work and do this next")
        if (add.isEnabled) assertTouchControl(add, "Add to queue")
        val root = requireNotNull(dialog.window).decorView
        val toggle = openSendDetails(root)
        assertTouchControl(toggle, "Details")
        if (add.isEnabled) assertForwardFocus(dialog, toggle, add, stop, dialog.getButton(DialogInterface.BUTTON_NEGATIVE))
        else assertForwardFocus(dialog, toggle, stop, dialog.getButton(DialogInterface.BUTTON_NEGATIVE))
        val details = views(root).filterIsInstance<TextView>().filter { it.isShown }.toList()
        val steps = listOf("The Agent must confirm cancellation of the current turn shown above.",
            "The computer checks your permission to act again.",
            "If permission still holds, only this new message goes next.") + when (waiting) {
            0 -> listOf("Nothing is waiting. If this finishes normally and the queue is still empty, it resumes.")
            1 -> listOf("The waiting message stays paused until you choose Continue.")
            else -> listOf("Earlier messages stay paused until you choose Continue.")
        } + "Stopping does not undo changes already made."
        val first = details.indexOfFirst { it.text.toString() == steps.first() }
        assertTrue(first > details.indexOf(toggle))
        val heading = details[first - 1]
        assertEquals(stop.text.toString(), heading.text.toString())
        assertTrue(heading.isAccessibilityHeading)
        val lines = details.subList(first, first + steps.size)
        assertTrue(lines.all { it.isImportantForAccessibility && it.parent === lines.first().parent })
        assertEquals(steps, lines.map { it.createAccessibilityNodeInfo().text.toString() })
        assertTrue(details.indexOf(lines.last()) < details.indexOf(add))
        toggle.performClick()
        assertTrue(lines.none { it.isShown })
    }

    @Test
    @Config(sdk = [30, 34, 37])
    fun busySendReviewDistinguishesWaitingCountsAndDismissesWithoutActing() {
        shadowOf(RuntimeEnvironment.getApplication()).grantPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        val store = openBusyFixture()
        val original = requireNotNull(PhoneScreenFixture.sessionQueue)
        val input = replyInput()
        input.setText("  new instruction  ")
        repeat(5) { drainBackground() }
        for (count in listOf(2, 1, 0, 20)) {
            val entries = (1..count).map { PhoneQueueEntry(it.toString(16).padStart(32, '0'), "waiting $it", false) }
            val queue = original.copy(revision = ++PhoneScreenFixture.revision, entries = entries, paused = count == 1)
            PhoneScreenFixture.sessionQueue = queue
            button(R.string.phone_refresh).performClick()
            repeat(5) { drainBackground() }
            val dialog = openBusySendReview()
            val labels = visibleLabels(requireNotNull(dialog.window).decorView)
            assertTrue("  new instruction  " in labels)
            assertWordBudget(labels.filterNot { it == "  new instruction  " }, 32)
            val add = sendChoice(dialog, "Add to queue")
            when (count) {
                20 -> assertChoiceReason(dialog, add, "20 waiting messages")
                1 -> assertEquals("Goes last. Waits for Continue.", sendChoiceLine(dialog, add).text.toString())
                0 -> assertEquals("After current work.", sendChoiceLine(dialog, add).text.toString())
            }
            assertInterruptionReview(dialog, count)
            dialog.cancel()
            repeat(4) { drainBackground() }
            assertFalse(dialog.isShowing)
            assertEquals("  new instruction  ", input.text.toString())
            assertEquals(queue, PhoneScreenFixture.sessionQueue)
            assertTrue(store.pendingForAdmission().isEmpty())
            assertEquals(0, PhoneScreenFixture.prompts + PhoneScreenFixture.sendCalls + PhoneScreenFixture.queueCalls +
                PhoneScreenFixture.stopCalls + PhoneScreenFixture.replacementCalls + PhoneScreenFixture.replacementDispatches)
        }
    }

    @Test
    fun busySendReviewsExactWorkAndContextBeforeOneOrdinaryAppend() {
        val store = openBusyFixture()
        val old = requireNotNull(PhoneScreenFixture.sessionQueue)
        val input = replyInput()
        input.setText("review this instruction")
        button(R.string.phone_draft_add_context).performClick()
        repeat(5) { drainBackground() }
        val dialog = openBusySendReview()
        val add = sendChoice(dialog, "Add to queue")
        val replace = sendChoice(dialog, "Stop current work and do this next")
        assertTrue(add.isEnabled && replace.isEnabled)
        val root = requireNotNull(dialog.window).decorView
        val labels = visibleLabels(root)
        assertWordBudget(labels.filterNot { it.startsWith("review this instruction") }, 32)
        val identities = listOf("aa".repeat(16), "bb".repeat(16), "ac".repeat(16))
        assertFalse(labels.any { label -> identities.any(label::contains) })
        assertFalse(labels.any { it.contains("Active message:") })
        assertTrue("Review message and context" in labels)
        assertTrue("review this instruction" in labels)
        assertFalse(labels.any { it.contains("private session text") })
        assertEquals("After current work and 2 waiting messages.",
            sendChoiceLine(dialog, add).createAccessibilityNodeInfo().text.toString())
        assertInterruptionReview(dialog, 2)
        val toggle = openSendDetails(root)
        val expanded = visibleLabels(root)
        val reviewed = expanded.single { it.startsWith("review this instruction\n") }
        assertTrue(reviewed.contains("private session text"))
        assertTrue(identities.all { key -> expanded.any { it.contains(key) } })
        val turn = expanded.single { it.contains("Current turn: ${identities.last()}") }
        val turnView = views(root).filterIsInstance<TextView>().single { it.isShown && it.text.toString() == turn }
        assertTrue(turnView.isImportantForAccessibility)
        assertEquals(turn, turnView.createAccessibilityNodeInfo().text.toString())
        assertTrue(expanded.indexOf("Details") < expanded.indexOf(turn))
        assertTrue(expanded.any { it.contains("Active message: current work") })
        assertTrue(expanded.any { it.contains("earlier waiting messages") })
        assertTrue(expanded.any { it.contains("does not undo") })
        toggle.performClick()
        assertEquals(labels, visibleLabels(root))
        assertEquals(0, PhoneScreenFixture.prompts)
        assertTrue(store.pendingForAdmission().isEmpty())
        dialog.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        repeat(4) { drainBackground() }
        assertFalse(dialog.isShowing)
        assertEquals("review this instruction", input.text.toString())
        assertEquals(old, PhoneScreenFixture.sessionQueue)
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.prompts)

        val proofCancelled = openBusySendReview()
        sendChoice(proofCancelled, "Add to queue").performClick()
        repeat(4) { drainBackground() }
        assertFalse(proofCancelled.isShowing)
        assertEquals(1, PhoneScreenFixture.prompts)
        assertTrue(store.pendingForAdmission().isEmpty())
        requireNotNull(PhoneScreenFixture.error).invoke(true)
        repeat(4) { drainBackground() }
        assertTrue(hasText(R.string.phone_auth_cancelled))
        assertEquals("review this instruction", input.text.toString())
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(old, PhoneScreenFixture.sessionQueue)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertFalse(visibleText("Previous message"))
        val confirmed = openBusySendReview()
        sendChoice(confirmed, "Add to queue").performClick()
        repeat(4) { drainBackground() }
        assertEquals(2, PhoneScreenFixture.prompts)
        assertTrue(store.pendingForAdmission().isEmpty())
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        val action = store.pending().single()
        assertEquals(3, action.action)
        assertEquals(1L, action.expectedRevision)
        assertEquals("aa".repeat(16), action.controllerId)
        assertEquals("bb".repeat(16), action.subjectId)
        assertEquals(phoneControlHex(MessageDigest.getInstance("SHA-256").digest(phoneControlSendPayload(reviewed))), action.payloadHash)
        assertEquals(reviewed, PhoneScreenFixture.sentText)
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.replacementCalls)
        assertEquals(0, PhoneScreenFixture.stopCalls)
        assertEquals(0, PhoneScreenFixture.queueCalls)
        assertEquals("", input.text.toString())
        quietSubmission(reviewed)

        val accepted = old.entries + PhoneQueueEntry("04".repeat(16), reviewed, false)
        PhoneScreenFixture.evidenceState = PhoneActionState.QUEUED
        PhoneScreenFixture.sessionQueue = old.copy(revision = 2, entries = accepted)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(6) { drainBackground() }
        assertWaitingBlocks(accepted, paused = false)
        assertEquals(old.active, PhoneScreenFixture.sessionQueue?.active)
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.queueCalls)
    }

    @Test
    fun readyButPausedSendKeepsOlderInstructionsWaitingForContinue() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        val queue = PhoneSessionQueue(1, true, false,
            listOf(PhoneQueueEntry("01".repeat(16), "older paused instruction", false)), null, null)
        PhoneScreenFixture.sessionQueue = queue
        val store = openTextDraftSession(textDraftIntent())
        replyInput().setText("also wait")
        repeat(5) { drainBackground() }
        val send = button(R.string.phone_send)
        assertTrue(send.isEnabled)
        val controls = views(activity.window.decorView).filterIsInstance<TextView>().filter { it.isShown }.toList()
        assertTrue(controls[controls.indexOf(send) - 1].text.toString().contains("Continue"))
        submitTextAction { send.performClick() }
        assertEquals(3, store.pending().single().action)
        assertEquals(queue, PhoneScreenFixture.sessionQueue)
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.queueCalls)
        assertEquals(0, PhoneScreenFixture.replacementCalls)
    }

    @Test
    fun fullOrdinaryQueueAndHeldReplacementDisableSendButNotPlainStop() {
        val store = beginHeldReplacement()
        acknowledgeHeldReplacement()
        observeHeldReplacementDispatch()
        val held = requireNotNull(PhoneScreenFixture.sessionQueue)
        val waiting = (1..20).map { PhoneQueueEntry(it.toString(16).padStart(32, '0'), "waiting $it", false) }
        PhoneScreenFixture.sessionQueue = held.copy(revision = 4, entries = waiting)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(5) { drainBackground() }
        replyInput().setText("a different instruction")
        repeat(5) { drainBackground() }
        val send = button(R.string.phone_send)
        assertFalse(send.isEnabled)
        val controls = views(activity.window.decorView).filterIsInstance<TextView>().filter { it.isShown }.toList()
        val stop = shownButtonText("Stop")
        assertSame(stop, controls[controls.indexOf(send) - 1])
        assertTrue(stop.isEnabled)
        val reason = controls[controls.indexOf(stop) - 1]
        assertTrue(reason.isShown && reason.text.toString().contains("20 waiting messages"))
        assertTrue(reason.text.toString().contains("The earlier stop-and-send is still in progress."))
        assertTrue(button(R.string.phone_stop).isEnabled)
        val pending = store.pending()
        send.performClick()
        assertEquals(pending, store.pending())
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.queueCalls)

        PhoneScreenFixture.sessionQueue = held.copy(revision = 5, uncertain = true)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(5) { drainBackground() }
        assertFalse(send.isEnabled)
        assertEquals(activity.getString(R.string.phone_queue_uncertain), reason.text.toString())
        assertEquals(pending, store.pending())

        PhoneScreenFixture.sessionQueue = held.copy(revision = 6)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(5) { drainBackground() }
        val review = openBusySendReview()
        assertTrue(sendChoice(review, "Add to queue").isEnabled)
        assertChoiceReason(review, sendChoice(review, "Stop current work and do this next"),
            "The earlier stop-and-send is still in progress.")
        sendChoice(review, "Add to queue").performClick()
        repeat(6) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals("a different instruction", PhoneScreenFixture.sentText)
        assertEquals(pending, store.pending().filter { it.action in 10..11 })
        val appended = store.pending().single { it.action == 3 }
        assertEquals(3, appended.action)
        assertEquals(held.entries, PhoneScreenFixture.sessionQueue?.entries)
        assertTrue(requireNotNull(PhoneScreenFixture.sessionQueue).paused)
        val accepted = held.entries + PhoneQueueEntry("22".repeat(16), "a different instruction", false)
        PhoneScreenFixture.evidenceStates[appended.operationId] = PhoneActionState.QUEUED
        PhoneScreenFixture.sessionQueue = held.copy(revision = 7, entries = accepted)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(6) { drainBackground() }
        assertWaitingBlocks(accepted, paused = true)
        assertEquals(held.replacement, PhoneScreenFixture.sessionQueue?.replacement)
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        assertEquals(0, PhoneScreenFixture.queueCalls)
    }

    private fun refreshWritingSession() {
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(1, "assistant", "more output", false))
        PhoneScreenFixture.revision++
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        repeat(6) { drainBackground() }
        val page = requireNotNull(activity.sessionScreen.sessionPage)
        assertEquals(PhoneScreenFixture.revision, page.revision)
        assertEquals(PhoneScreenFixture.latest, page.entries)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w412dp-h860dp-port-night-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun visibleStopOnSessionAndBesideSend() {
        openBusyFixture()
        activity.savedPicture("session", bottom = true)
        val visible = visibleText("Stop")
        replyInput().setText("Review the next change.")
        repeat(5) { drainBackground() }
        activity.savedPicture("composer", bottom = true)
        assertTrue(visible)
        assertTrue(visibleText("Stop"))
    }

    private fun assertTypingKeepsEditorStill(width: Int, height: Int) {
        val root = activity.findViewById<ViewGroup>(android.R.id.content)
        val input = replyInput()
        fun position(): List<Rect> {
            ViewCompat.dispatchApplyWindowInsets(root, WindowInsetsCompat.Builder()
                .setInsets(WindowInsetsCompat.Type.systemBars(), Insets.of(0, 24, 0, 48))
                .setInsets(WindowInsetsCompat.Type.ime(), Insets.of(0, 0, 0, 280))
                .setVisible(WindowInsetsCompat.Type.ime(), true).build())
            root.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(height, View.MeasureSpec.EXACTLY))
            root.layout(0, 0, width, height)
            return listOf(input, shownButtonText("Send")).map { view -> Rect().apply {
                view.getDrawingRect(this)
                root.offsetDescendantRectToMyCoords(view, this)
            } }
        }
        input.append("a")
        repeat(5) { drainBackground() }
        val still = position()
        for (letter in listOf("b", "c", "d")) {
            input.append(letter)
            assertTrue(visibleText(activity.getString(R.string.phone_draft_saving)))
            assertEquals("The editor moved while saving", still, position())
            repeat(5) { drainBackground() }
            assertTrue(visibleText(activity.getString(R.string.phone_next_draft_saved)))
            assertEquals("The editor moved after saving", still, position())
        }
    }

    private fun showIdleQueue(queue: PhoneSessionQueue?) {
        PhoneScreenFixture.sessionStatus = "ready"
        PhoneScreenFixture.stopTurnId = null
        PhoneScreenFixture.sessionQueue = queue
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(6) { drainBackground() }
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w412dp-h860dp-port-night-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun typingKeepsEditorStillWhileEachLetterIsSaved() {
        openBusyFixture()
        assertTypingKeepsEditorStill(412, 860)
        showIdleQueue(null)
        assertTypingKeepsEditorStill(412, 860)
        showIdleQueue(PhoneSessionQueue(9, true, false, listOf(PhoneQueueEntry("11".repeat(16), "waiting", false)), null, null))
        assertTypingKeepsEditorStill(412, 860)
        assertTrue(visibleText(activity.getString(R.string.phone_send_paused_ready)))
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w320dp-h640dp-port-night-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun typingKeepsEditorStillAtDoubleTextSize() {
        RuntimeEnvironment.setFontScale(2f)
        openBusyFixture()
        showIdleQueue(null)
        assertTypingKeepsEditorStill(320, 1200)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w320dp-h640dp-port-night-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun visibleStopKeepsSendStillAboveKeyboardAtDoubleTextSize() {
        RuntimeEnvironment.setFontScale(2f)
        openBusyFixture()
        replyInput().setText("Review this.")
        repeat(5) { drainBackground() }
        activity.savedPicture("composer", bottom = true)
        val root = activity.findViewById<ViewGroup>(android.R.id.content)
        fun layout() {
            ViewCompat.dispatchApplyWindowInsets(root, WindowInsetsCompat.Builder()
                .setInsets(WindowInsetsCompat.Type.systemBars(), Insets.of(0, 24, 0, 48))
                .setInsets(WindowInsetsCompat.Type.ime(), Insets.of(0, 0, 0, 280))
                .setVisible(WindowInsetsCompat.Type.ime(), true).build())
            root.measure(View.MeasureSpec.makeMeasureSpec(320, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(640, View.MeasureSpec.EXACTLY))
            root.layout(0, 0, 320, 640)
        }
        fun bounds(view: View) = Rect().apply {
            view.getDrawingRect(this)
            root.offsetDescendantRectToMyCoords(view, this)
        }
        layout()
        val send = shownButtonText("Send")
        val stop = shownButtonText("Stop")
        val hint = shownText("Send offers Add to queue or Stop current work.")
        val heading = shownText("New message")
        assertTrue(heading.lineCount == 1 || heading.lineCount == 2 && heading.layout.getLineStart(1) == 4)
        assertTrue(shownButtonText("Clear text").isEnabled)
        assertEquals("Stop current work", stop.createAccessibilityNodeInfo().contentDescription)
        assertTrue(stop.createAccessibilityNodeInfo().isClickable)
        val before = bounds(send)
        assertTrue(before.top >= bounds(activity.scroll).bottom && before.bottom <= 360)
        assertTrue(bounds(stop).right < before.left && bounds(stop).height() >= 48)
        assertTrue(stop.lineCount == 1 && send.lineCount == 1)
        val input = replyInput()
        val editor = views(activity.sendDock).filterIsInstance<ScrollView>().single { it.isShown }
        assertTrue("The short editor fits above the keyboard", bounds(editor).contains(bounds(input)))
        input.setText("A long message about offline maps. ".repeat(80))
        input.setSelection(input.length())
        repeat(5) { drainBackground() }
        layout()
        assertTrue(editor.height > 0 && bounds(editor).bottom <= before.top)
        assertTrue(editor.canScrollVertically(-1) || editor.canScrollVertically(1))
        val old = editor.scrollY
        editor.scrollBy(0, if (editor.canScrollVertically(-1)) -48 else 48)
        assertTrue(old != editor.scrollY)
        assertEquals(before, bounds(send))
        assertTrue(send.isEnabled)
        val order = visibleLabels(root)
        assertTrue(order.indexOf(hint.text.toString()) in 0 until order.indexOf("Stop") && order.indexOf("Stop") < order.indexOf("Send"))
        PhoneScreenFixture.sessionStatus = "ready"
        PhoneScreenFixture.stopTurnId = null
        PhoneScreenFixture.sessionQueue = null
        refreshWritingSession()
        layout()
        assertFalse(visibleText("Stop"))
        assertFalse(hint.isShown)
        assertEquals(before, bounds(send))
        RuntimeEnvironment.setFontScale(1f)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w412dp-h860dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun visibleStopUsesConfirmationAndOnlyAnnouncesAcknowledgedCancellation() {
        val store = openBusyFixture()
        val turn = requireNotNull(PhoneScreenFixture.stopTurnId)
        val queue = requireNotNull(PhoneScreenFixture.sessionQueue)
        shownButtonText("Stop").performClick()
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        assertEquals(activity.getString(R.string.phone_stop_review), dialog.findViewById<TextView>(android.R.id.message).text)
        refreshWritingSession()
        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        submitTextAction { dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick() }
        assertEquals(turn, PhoneScreenFixture.stoppedTurnId)
        assertEquals(1L, store.pending().single().expectedRevision)
        assertFalse(shownButtonText("Stop").isEnabled)
        assertEquals(activity.getString(R.string.phone_stop_requested), shownButtonText("Stop").stateDescription)
        assertFalse(visibleText("The Agent stopped."))
        PhoneScreenFixture.sessionStatus = "ready"
        PhoneScreenFixture.stopTurnId = null
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        PhoneScreenFixture.sessionQueue = queue.copy(revision = 2, paused = true, active = null,
            stop = PhoneQueueStop(turn, "acknowledged"))
        PhoneScreenFixture.revision++
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(500))
        repeat(8) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.stopCalls)
        assertFalse(visibleText("Stop"))
        val notice = shownText("Stopped")
        assertEquals("The Agent stopped. Messages are waiting.", notice.createAccessibilityNodeInfo().contentDescription)
        assertEquals(View.ACCESSIBILITY_LIVE_REGION_POLITE, notice.accessibilityLiveRegion)
        assertTrue(views(activity.conversation).any { it === shownButtonText("Continue") })
        activity.savedPicture("waiting", bottom = true)
        assertEquals(0, PhoneScreenFixture.queueCalls)
        PhoneScreenFixture.sessionQueue = PhoneScreenFixture.sessionQueue?.copy(revision = 3, paused = false, entries = emptyList())
        refreshWritingSession()
        assertTrue(visibleText("The Agent stopped."))
        assertFalse(visibleText("Continue"))
        activity.savedPicture("stopped", bottom = true)
        PhoneScreenFixture.sessionQueue = PhoneScreenFixture.sessionQueue?.copy(revision = 4, stop = PhoneQueueStop(turn, "completed"))
        refreshWritingSession()
        assertFalse(visibleText("The Agent stopped."))
    }

    @Test
    fun visibleStopRejectsANewTurnAndDisappearsForReadOnly() {
        val store = openBusyFixture()
        replyInput()
        shownButtonText("Stop").performClick()
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        PhoneScreenFixture.stopTurnId = "fe".repeat(16)
        refreshWritingSession()
        submitTextAction { dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick() }
        assertEquals(0, PhoneScreenFixture.stopCalls + PhoneScreenFixture.prompts)
        assertTrue(store.pendingForAdmission().isEmpty())
        PhoneScreenFixture.operateSessions = false
        refreshWritingSession()
        assertFalse(visibleText("Stop"))
        assertFalse(visibleText("Send"))
    }

    @Test
    fun stopSurvivesOutputBehindConfirmation() {
        val store = openBusyFixture()
        buttonText("Stop Session").performClick()
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        refreshWritingSession()
        submitTextAction { dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick() }
        assertEquals(1, PhoneScreenFixture.stopCalls)
        assertEquals(PhoneScreenFixture.stopTurnId, PhoneScreenFixture.stoppedTurnId)
        assertEquals(1L, store.pending().single().expectedRevision)
    }

    @Test
    fun stopRefusesANewTurnBehindConfirmation() {
        val store = openBusyFixture()
        buttonText("Stop Session").performClick()
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        PhoneScreenFixture.stopTurnId = "ef".repeat(16)
        refreshWritingSession()
        submitTextAction { dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick() }
        assertEquals(0, PhoneScreenFixture.stopCalls)
        assertTrue(store.pendingForAdmission().isEmpty())
    }

    @Test
    fun queueSurvivesOutputBehindConfirmation() = confirmWhileWriting("Add to queue", 3)

    @Test
    fun replacementSurvivesOutputBehindConfirmation() = confirmWhileWriting("Stop current work and do this next", 10)

    private fun confirmWhileWriting(label: String, action: Int) {
        val store = openBusyFixture()
        replyInput().setText("reviewed while writing")
        repeat(4) { drainBackground() }
        val dialog = openBusySendReview()
        refreshWritingSession()
        submitTextAction { sendChoice(dialog, label).performClick() }
        assertEquals(1, PhoneScreenFixture.sendCalls + PhoneScreenFixture.replacementCalls)
        val pending = store.pending().single()
        assertEquals(action, pending.action)
        assertEquals(1L, pending.expectedRevision)
    }

    @Test
    fun busyChoiceRefusesANewRequestBehindConfirmation() {
        val store = openBusyFixture()
        replyInput().setText("still a draft")
        repeat(4) { drainBackground() }
        val dialog = openBusySendReview()
        PhoneScreenFixture.currentInteractions = PhoneCurrentInteractions(emptyList(), true)
        refreshWritingSession()
        submitTextAction { sendChoice(dialog, "Add to queue").performClick() }
        assertTrue(hasText(R.string.phone_send_review_changed))
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.prompts)
    }

    @Test
    fun busyChoiceCannotRetargetAChangedTurnOrQueue() {
        val store = openBusyFixture()
        replyInput().setText("keep this exact text")
        repeat(4) { drainBackground() }
        val old = openBusySendReview()
        PhoneScreenFixture.stopTurnId = "ef".repeat(16)
        PhoneScreenFixture.revision++
        PhoneScreenFixture.sessionQueue = requireNotNull(PhoneScreenFixture.sessionQueue).copy(revision = 2, paused = true)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        repeat(6) { drainBackground() }
        sendChoice(old, "Stop current work and do this next").performClick()
        repeat(4) { drainBackground() }
        assertTrue(hasText(R.string.phone_send_review_changed))
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.prompts)
        assertEquals(0, PhoneScreenFixture.replacementCalls)
        assertEquals("keep this exact text", replyInput().text.toString())

        submitTextAction { chooseReplacement() }
        assertEquals("ef".repeat(16), PhoneScreenFixture.replacementOriginalTurn)
        assertEquals(2L, store.pending().single().expectedRevision)
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    private fun rejectChangedProof(label: String) {
        val store = openBusyFixture()
        val input = replyInput()
        input.setText("original reviewed text")
        repeat(4) { drainBackground() }
        val review = openBusySendReview()
        sendChoice(review, label).performClick()
        repeat(4) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.prompts)
        assertTrue(store.pendingForAdmission().isEmpty())
        input.append(" with newer text")
        button(R.string.phone_draft_add_context).performClick()
        repeat(4) { drainBackground() }
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        assertTrue(hasText(R.string.phone_send_review_changed))
        assertEquals("original reviewed text with newer text", input.text.toString())
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.replacementCalls)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.queueCalls)
        assertFalse(visibleText("Previous message"))
        val fresh = openBusySendReview()
        fresh.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
    }

    @Test
    fun changedDraftDuringAppendProofRequiresNewChoice() = rejectChangedProof("Add to queue")

    @Test
    fun changedDraftDuringInterruptionProofRequiresNewChoice() = rejectChangedProof("Stop current work and do this next")

    @Test
    fun busySendCanUseFreshActProofWhenOldPeriodExpiresDuringReview() {
        val store = openBusyFixture()
        openFixtureAccess()
        val old = requireNotNull(activity.authority.actPeriod)
        ShadowSystemClock.advanceBy(Duration.ofMinutes(4))
        button(R.string.phone_refresh).performClick()
        repeat(6) { drainBackground() }
        val oldPrompts = PhoneScreenFixture.prompts
        replyInput().setText("reviewed with old Act period")
        repeat(4) { drainBackground() }
        val review = openBusySendReview()
        val remaining = old.remainingMs(SystemClock.elapsedRealtime())
        assertTrue(remaining > 0)
        ShadowSystemClock.advanceBy(Duration.ofMillis(remaining + 1))
        assertFalse(old.isActive(SystemClock.elapsedRealtime()))
        assertTrue(requireNotNull(activity.authority.period).isActive(SystemClock.elapsedRealtime()))
        sendChoice(review, "Stop current work and do this next").performClick()
        repeat(5) { drainBackground() }
        assertEquals(oldPrompts + 1, PhoneScreenFixture.prompts)
        assertTrue(store.pendingForAdmission().isEmpty())
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        assertTrue(activity.authority.actPeriod !== old)
        assertEquals(10, store.pending().single().action)
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        assertEquals(0, PhoneScreenFixture.replacementDispatches)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun replacementPayloadLimitDoesNotDisableOrdinaryAppend() {
        val store = openBusyFixture()
        replyInput().setText("a".repeat(4080))
        repeat(4) { drainBackground() }
        val review = openBusySendReview()
        assertTrue(sendChoice(review, "Add to queue").isEnabled)
        assertChoiceReason(review, sendChoice(review, "Stop current work and do this next"), "This message is too long to stop and send.")
        val root = requireNotNull(review.window).decorView
        assertFalse(visibleLabels(root).any { it.contains("4079 UTF-8 bytes") })
        openSendDetails(root)
        assertBlockedInterruptionDetails(root, "This message is too long to stop and send.")
        val expanded = visibleLabels(root)
        assertTrue(expanded.indexOfFirst { it.contains("4079 UTF-8 bytes") } >
            expanded.indexOf("This message is too long to stop and send."))
        review.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        assertTrue(store.pendingForAdmission().isEmpty())
        assertEquals(0, PhoneScreenFixture.prompts)
    }

    @Test
    fun explicitSendRetainsTheCardAndRequiresOwnerFenceBeforeRetry() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val snapshot = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!snapshot.exists() || snapshot.delete())
        val secret = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val store = PendingPhoneActionStore(activity, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        })
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val input = replyInput()
        input.setText("é".repeat(3000))
        repeat(2) { drain() }
        button(R.string.phone_send).performClick()
        assertTrue(hasText(R.string.phone_send_invalid))
        assertEquals(0, PhoneScreenFixture.sendCalls)
        input.setText("retain this instruction")
        repeat(2) { drain() }
        button(R.string.phone_send).performClick()
        drain()
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals("", input.text.toString())
        quietSubmission("retain this instruction")
        assertTrue(input.visibility == View.VISIBLE)
        assertFalse(button(R.string.phone_send).isEnabled)
        assertTrue(visibleText("Sending…"))
        endSendWait()
        submittedCard("retain this instruction")
        assertFalse(button(R.string.phone_send).isEnabled)
        assertTrue(hasText(R.string.phone_send_blocked_unknown))
        button(R.string.phone_send).performClick()
        drain()
        assertEquals(1, PhoneScreenFixture.sendCalls)
        PhoneScreenFixture.evidenceState = PhoneActionState.FENCED_NO_EFFECT
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(2) { drain() }
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals("", input.text.toString())
        submittedCard("retain this instruction")
        assertTrue(visibleText("Not sent. Earlier attempt cannot run."))
        buttonText("Copy to box").performClick()
        repeat(4) { drainBackground() }
        assertEquals("retain this instruction", input.text.toString())
        assertFalse(button(R.string.phone_send).isEnabled)
        button(R.string.phone_refresh).performClick()
        repeat(4) { drainBackground() }
        assertTrue(button(R.string.phone_send).isEnabled)
        // The fence remains attached to the retained card across review.
        assertEquals(1, store.pending().size)
        submittedCard("retain this instruction")
        shownButtonText("Remove saved copy").performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(6) { drainBackground() }
        assertTrue(store.pending().isEmpty())
        assertFalse(visibleText("Previous message"))
        assertEquals("retain this instruction", input.text.toString())
        screenOff()
        assertEquals(View.GONE, input.visibility)
        assertEquals("", input.text.toString())
    }

    @Test
    fun reopeningReloadsPendingIdentityBeforeAllowingAnotherSend() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val snapshot = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!snapshot.exists() || snapshot.delete())
        val secret = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val store = PendingPhoneActionStore(activity, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        })
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val input = replyInput()
        input.setText("still under review")
        repeat(2) { drain() }
        assertTrue(button(R.string.phone_send).isEnabled)
        controller.pause()
        val current = requireNotNull(PhoneScreenFixture.lastPeriod)
        val request = PhoneControlRequest(current.grant.grantId, current.grant.revision, current.periodId,
            current.grant.receiverIdentity, "aa".repeat(16), "bb".repeat(16), phoneControlSendPayload("earlier instruction"),
            "98".repeat(16), 1, true, 3)
        assertEquals(PendingReservation.NEW, store.reserve(request))
        PhoneScreenFixture.evidenceState = PhoneActionState.UNKNOWN
        controller.resume()
        drain()
        drain()
        assertFalse(button(R.string.phone_send).isEnabled)
        drain()
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertTrue(PhoneScreenFixture.evidenceReads > 0)
        val deadline = current.remainingMs(SystemClock.elapsedRealtime()) + SystemClock.elapsedRealtime()
        val reads = PhoneScreenFixture.evidenceReads
        controller.pause()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(20))
        drain()
        assertEquals(reads, PhoneScreenFixture.evidenceReads)
        assertEquals(deadline, current.remainingMs(SystemClock.elapsedRealtime()) + SystemClock.elapsedRealtime())
    }

    @Test
    fun expiredSendEndsOnlyActAuthorityAndPreservesInput() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val snapshot = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!snapshot.exists() || snapshot.delete())
        ReflectionHelpers.setField(activity, "pendingActionsStore", PendingPhoneActionStore(activity, { null }))
        openFixtureAccess()
        val input = replyInput()
        input.setText("do not lose this")
        repeat(2) { drain() }
        PhoneScreenFixture.sendFailure = PhoneControlOutcome.EXPIRED
        button(R.string.phone_send).performClick()
        drain()
        assertEquals(View.VISIBLE, input.visibility)
        assertEquals("do not lose this", input.text.toString())
        assertEquals("do not lose this", PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
            .list(SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")).drafts.single().text)
        assertTrue(hasText(R.string.phone_act_not_sent))
        assertFalse(requireNotNull(PhoneScreenFixture.lastActPeriod).isActive(SystemClock.elapsedRealtime()))
        assertTrue(requireNotNull(PhoneScreenFixture.lastPeriod).isActive(SystemClock.elapsedRealtime()))
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun detachedDraftNeedsAnExplicitCurrentDestination() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(PhoneControlSessionSummary("bb".repeat(16), "Chosen Session", "agent", "project", "ready", false, nameTruncated = false))
        controller.close()
        val source = PhoneOfflineSource("dd".repeat(32), PhoneControlTarget("12".repeat(16), "34".repeat(16)), "Old Session", "agent", "project")
        val secret = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
        val stored = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        assertEquals(PhoneDraftSave.SAVED, stored.save(PhoneDraft(source, "detached work", emptyList()), secret) { true })
        create()
        val pending = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!pending.exists() || pending.delete())
        var initialized = false
        ReflectionHelpers.setField(activity, "pendingActionsStore", PendingPhoneActionStore(activity, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        }))
        openFixtureAccess()
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_saved).performClick()
        repeat(3) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<PhoneSavedRow>().single { it.contentDescription?.toString().orEmpty().contains("Old Session") }.performClick()
        assertEquals("detached work", replyInput().text.toString())
        assertFalse(button(R.string.phone_send).isEnabled)
        buttonText("Use in another Session").performClick()
        repeat(3) { drainBackground() }
        card("Chosen Session").performClick()
        repeat(5) { drainBackground() }
        assertEquals("detached work", replyInput().text.toString())
        assertTrue(button(R.string.phone_send).isEnabled)
        button(R.string.phone_send).performClick()
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        assertEquals("detached work", shadowOf(dialog).message.toString())
        assertEquals(0, PhoneScreenFixture.sendCalls)
        dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(3) { drainBackground() }
        assertEquals("detached work", PhoneScreenFixture.sentText)
        assertEquals(PhoneControlTarget("aa".repeat(16), "bb".repeat(16)), PhoneScreenFixture.lastTarget)
    }

    @Test
    fun detachedEditedDraftCannotBypassAnUnknownForeignSend() = assertDetachedUnknown(true)

    @Test
    fun existingUnknownSendStillBlocksItsDetachedSource() = assertDetachedUnknown(false)

    private fun assertDetachedUnknown(bindDraft: Boolean) {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(PhoneControlSessionSummary("bb".repeat(16), "Chosen Session", "agent", "project", "ready", false, nameTruncated = false))
        controller.close()
        val source = PhoneOfflineSource("dd".repeat(32), PhoneControlTarget("12".repeat(16), "34".repeat(16)), "Old Session", "agent", "project")
        val secret = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
        val drafts = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val original = PhoneDraft(source, "earlier work", emptyList())
        assertEquals(PhoneDraftSave.SAVED, drafts.save(original, secret) { true })
        val reference = PhoneSubmittedDraft(drafts.id(source), requireNotNull(drafts.revision(original, secret)))
        create()
        val pending = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!pending.exists() || pending.delete())
        var initialized = false
        val actions = PendingPhoneActionStore(activity, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        })
        val oldTarget = if (bindDraft) PhoneControlTarget("56".repeat(16), "78".repeat(16)) else source.target
        val request = PhoneControlRequest("11".repeat(16), 1, "77".repeat(16), source.receiver,
            oldTarget.controllerId, oldTarget.subjectId, phoneControlSendPayload(original.text),
            "98".repeat(16), 1, true, 3)
        assertEquals(PendingReservation.NEW, actions.reserve(request, if (bindDraft) reference else null))
        ReflectionHelpers.setField(activity, "pendingActionsStore", actions)
        openFixtureAccess()
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_saved).performClick()
        repeat(3) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<PhoneSavedRow>().single { it.contentDescription?.toString().orEmpty().contains("Old Session") }.performClick()
        replyInput().setText("edited later")
        repeat(3) { drainBackground() }
        buttonText("Use in another Session").performClick()
        repeat(3) { drainBackground() }
        card("Chosen Session").performClick()
        repeat(5) { drainBackground() }
        assertFalse(button(R.string.phone_send).isEnabled)
        assertTrue(hasText(R.string.phone_send_blocked_unknown))
        assertEquals("edited later", replyInput().text.toString())
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun lockDismissesTheSelectedContextReview() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess()
        replyInput().setText("private reviewed draft")
        button(R.string.phone_draft_add_context).performClick()
        repeat(3) { drainBackground() }
        button(R.string.phone_send).performClick()
        val review = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(review.isShowing)
        screenOff()
        assertFalse(review.isShowing)
        review.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        drainBackground()
        assertEquals(0, PhoneScreenFixture.sendCalls)
        val saved = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
            .list(SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")).drafts.single()
        assertEquals("private reviewed draft", saved.text)
        assertEquals(1, saved.context.size)
    }

    @Test
    fun selectedContextIsFrozenAndTheExactSendIsReviewed() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.liveSettings = PhoneSessionSettings("model", "effort", "mode")
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val pending = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!pending.exists() || pending.delete())
        val secret = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        ReflectionHelpers.setField(activity, "pendingActionsStore", PendingPhoneActionStore(activity, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        }))
        openFixtureAccess()
        val input = replyInput()
        input.setText("reviewed instruction")
        button(R.string.phone_draft_add_context).performClick()
        repeat(3) { drainBackground() }
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(1, "assistant", "new source text", false))
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(3) { drainBackground() }
        assertTrue(button(R.string.phone_send).isEnabled)
        button(R.string.phone_send).performClick()
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        val reviewed = shadowOf(dialog).message.toString()
        assertTrue(reviewed.contains("reviewed instruction"))
        assertTrue(reviewed.contains("private session text"))
        assertFalse(reviewed.contains("new source text"))
        assertEquals(0, PhoneScreenFixture.sendCalls)
        dialog.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        assertEquals(0, PhoneScreenFixture.sendCalls)
        button(R.string.phone_send).performClick()
        val confirmed = ShadowAlertDialog.getLatestAlertDialog()
        assertEquals(reviewed, shadowOf(confirmed).message.toString())
        confirmed.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(3) { drainBackground() }
        assertEquals(reviewed, PhoneScreenFixture.sentText)
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals("", input.text.toString())
        endSendWait()
        submittedCard(reviewed)
        assertFalse(views(activity.window.decorView).filterIsInstance<Button>().any {
            it.isShown && it.text == activity.getString(R.string.phone_draft_remove_context)
        })
        buttonText("Copy to box").performClick()
        repeat(4) { drainBackground() }
        assertEquals("reviewed instruction", input.text.toString())
        assertTrue(views(activity.window.decorView).filterIsInstance<Button>().any {
            it.isShown && it.text == activity.getString(R.string.phone_draft_remove_context)
        })
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals(1, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun failedConfirmedDraftCleanupIsVisibleAndRetriedLocally() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendOutcome = PhoneControlOutcome.UNAVAILABLE
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val pending = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!pending.exists() || pending.delete())
        val secret = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val actions = PendingPhoneActionStore(activity, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        })
        ReflectionHelpers.setField(activity, "pendingActionsStore", actions)
        openFixtureAccess()
        val input = replyInput()
        input.setText("keep while cleanup fails")
        repeat(2) { drainBackground() }
        button(R.string.phone_send).performClick()
        repeat(3) { drainBackground() }
        val root = File(activity.filesDir, "phone-drafts-v1")
        val record = requireNotNull(root.listFiles()).single { it.name.endsWith(".draft") }
        val original = record.readBytes()
        record.writeBytes(byteArrayOf(1, 2, 3))
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(4) { drainBackground() }
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString() == "Sent, but the saved copy could not be cleared. LouiseLM will check again." })
        assertEquals("", input.text.toString())
        submittedCard("keep while cleanup fails")
        assertEquals(1, actions.pending().size)
        assertTrue(record.readBytes().contentEquals(byteArrayOf(1, 2, 3)))
        record.writeBytes(original)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(4) { drainBackground() }
        assertEquals("", input.text.toString())
        assertFalse(record.exists())
        assertFalse(visibleText("Previous message"))
        assertEquals(1, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun confirmedSendConsumesOnlyItsSavedSnapshot() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendOutcome = PhoneControlOutcome.UNAVAILABLE
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val snapshot = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!snapshot.exists() || snapshot.delete())
        val secret = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val store = PendingPhoneActionStore(activity, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        })
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val input = replyInput()
        input.setText("reviewed instruction")
        repeat(2) { drainBackground() }
        button(R.string.phone_send).performClick()
        repeat(3) { drainBackground() }
        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(3) { drainBackground() }
        assertEquals("", input.text.toString())
        quietSubmission("reviewed instruction")
        PhoneScreenFixture.evidenceState = PhoneActionState.DISPATCHED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(3) { drainBackground() }
        assertEquals("", input.text.toString())
        quietSubmission("reviewed instruction")
        PhoneScreenFixture.evidenceState = PhoneActionState.UNKNOWN
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(3) { drainBackground() }
        assertEquals("", input.text.toString())
        submittedCard("reviewed instruction")
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(5) { drainBackground() }
        assertEquals("", input.text.toString())
        val listing = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1")).list(secret)
        assertTrue(listing.drafts.isEmpty())
        assertTrue(listing.submissions.isEmpty())
        assertFalse(visibleText("Previous message"))
        assertEquals(1, store.pending().size)
        assertSendCompleted()
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        replyInput().setText("reviewed instruction")
        repeat(4) { drainBackground() }
        assertSendCompleted()
        // A completed instruction can be repeated on purpose, never by itself.
        assertTrue(visibleText("You already sent these words. Send repeats them."))
        assertTrue(button(R.string.phone_send).isEnabled)
        assertEquals(1, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun savedAcrossApprovalsAndRestartsSettlesEndedSessionsByRevision() {
        // .34 Pixel report. Reopen the encrypted stores as an app update would.
        // One conversation, new controller and subject after each editor restart.
        val grant = PhoneScreenFixture.grant
        val key = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
        val store = disposablePendingStore()
        val drafts = activity.draftStore
        val turn = "ca".repeat(16)
        val entry = "cb".repeat(16)
        val start = "80".repeat(16)
        PhoneScreenFixture.replacementOriginalTurn = turn
        PhoneScreenFixture.replacementTarget = Triple(turn, entry, start)
        val retained = mutableSetOf<PhoneSubmittedDraft>()
        for (i in 1..7) {
            val editor = if (i == 4) 3 else i
            val target = PhoneControlTarget("a$editor".repeat(16), "b$editor".repeat(16))
            PhoneScreenFixture.unavailableReadTargets.add(target)
            val source = PhoneOfflineSource(grant.receiverIdentity, target, "Feature reality check", "codex", "project")
            val draft = PhoneDraft(source, "Instruction $i", emptyList())
            assertEquals(PhoneDraftSave.SAVED, drafts.save(draft, key) { true })
            val copy = requireNotNull(drafts.retainSubmission(draft, draft.text, key) { true })
            val reference = requireNotNull(drafts.submittedReference(copy))
            fun reserve(operation: String, action: Int, payload: ByteArray, state: PhoneActionState) {
                val approval = (i + 1) / 2
                val request = PhoneControlRequest("d$approval".repeat(16), approval.toLong(), "e$i".repeat(16),
                    grant.receiverIdentity, target.controllerId, target.subjectId, payload, operation, 1, action != 11, action)
                assertEquals(PendingReservation.NEW, store.reserve(request, reference))
                PhoneScreenFixture.evidenceStates[operation] = state
            }
            if (i == 6) {
                reserve(start, 10, phoneControlReplacementPayload(turn, draft.text), PhoneActionState.COMPLETED)
                reserve("81".repeat(16), 11, phoneControlReplacementDispatchPayload(turn, entry, start), PhoneActionState.DISPATCHED)
            } else {
                reserve("1$i".repeat(16), 3, phoneControlSendPayload(draft.text),
                    when (i) {
                        1 -> PhoneActionState.FENCED_NO_EFFECT
                        7 -> PhoneActionState.UNKNOWN
                        else -> PhoneActionState.COMPLETED
                    })
            }
            assertTrue(drafts.separateSubmission(reference, key) { true })
            if (i == 1 || i >= 6) retained.add(reference)
            if (i == 5) assertEquals(PhoneDraftSave.SAVED, drafts.save(draft.copy(text = "New unsent text"), key) { true })
        }
        controller.close()
        PhoneScreenFixture.status = PhoneControlStatus.Granted(grant)
        create()
        activity.pendingActionsStore = reopenPendingStore()
        openFixtureAccess(act = false)
        openWorkspaceTool("Saved")
        repeat(5) { drainBackground() }
        repeat(3) {
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
            repeat(6) { drainBackground() }
        }
        val listing = activity.draftStore.list(key)
        assertEquals(retained, listing.submissions.keys)
        assertEquals("New unsent text", listing.drafts.single().text)
        val rows = activity.savedRows("Drafts")
        assertEquals(4, rows.size)
        val root = activity.window.decorView
        root.measure(View.MeasureSpec.makeMeasureSpec(800, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(1600, View.MeasureSpec.EXACTLY))
        root.layout(0, 0, 800, 1600)
        for (number in listOf(1, 6, 7)) {
            val row = rows.single { it.contentDescription.contains("Instruction $number") }
            assertTrue(row.contentDescription.contains(activity.getString(R.string.saved_submitted)))
            assertTrue(row.createAccessibilityNodeInfo().actionList.any { it.label == "Delete" })
        }
        assertTrue(rows.single { it.contentDescription.contains("Instruction 6") }.performClick())
        repeat(4) { drainBackground() }
        assertTrue(visibleText(activity.getString(R.string.phone_submission_sent)))
        // A pending history read must not hold up local removal of a dispatched copy.
        val reading = CountDownLatch(1)
        val release = CountDownLatch(1)
        PhoneScreenFixture.onEvidenceRead = {
            reading.countDown()
            check(release.await(30, TimeUnit.SECONDS))
        }
        activity.reconciliation.scheduleReconciliation(0)
        shadowOf(Looper.getMainLooper()).idle()
        val network = java.util.concurrent.FutureTask { executor.runAll() }
        Thread(network).start()
        try {
            assertTrue(reading.await(10, TimeUnit.SECONDS))
            val remove = shownButtonText("Remove saved copy")
            remove.performClick()
            val confirm = ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE)
            confirm.performClick()
            shadowOf(Looper.getMainLooper()).idle()
            val generation = activity.generation.get()
            confirm.performClick()
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(generation, activity.generation.get())
            assertTrue(visibleText("Instruction 6"))
            val progress = remove.text.toString()
            assertFalse(visibleText(activity.getString(R.string.phone_busy)))
            assertTrue(remove.isShown)
            assertFalse(remove.isEnabled)
            assertEquals(3, activity.draftStore.list(key).submissions.size)
            runBackground(removals)
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals("During history read, label was $progress", 2, activity.draftStore.list(key).submissions.size)
            assertEquals("Removing", progress)
            assertEquals(View.ACCESSIBILITY_LIVE_REGION_POLITE, remove.accessibilityLiveRegion)
            assertFalse(visibleText("Instruction 6"))
        } finally {
            release.countDown()
            network.get(10, TimeUnit.SECONDS)
            PhoneScreenFixture.onEvidenceRead = null
        }
        repeat(6) { drainBackground() }
        assertEquals(2, activity.draftStore.list(key).submissions.size)
        assertTrue(activity.pendingActionsStore.pending().any { it.action == 11 })
        backFromSession()
        repeat(6) { drainBackground() }
        val fenced = activity.savedRows("Drafts").single { it.contentDescription.contains("Instruction 1") }
        fenced.performClick()
        repeat(4) { drainBackground() }
        assertTrue(visibleText(activity.getString(R.string.phone_submission_fenced)))
        shownButtonText("Remove saved copy").performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(6) { drainBackground() }
        assertEquals(1, activity.draftStore.list(key).submissions.size)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.replacementDispatches)
        backFromSession()
        repeat(6) { drainBackground() }
        val unknown = activity.savedRows("Drafts").single { it.contentDescription.contains("Instruction 7") }
        unknown.performClick()
        repeat(4) { drainBackground() }
        assertTrue(visibleText(activity.getString(R.string.phone_send_still_possible)))
        assertTrue(shownButtonText("Remove saved copy").isEnabled)
        backFromSession()
        val next = activity.savedRows("Drafts").single { it.contentDescription.contains("New unsent text") }
        assertTrue("An earlier confirmation must not lock a new edit", next.performLongClick())
        val pending = activity.pendingActionsStore.pending()
        button(R.string.saved_delete).performClick()
        repeat(6) { drainBackground() }
        assertTrue(activity.draftStore.list(key).drafts.isEmpty())
        button(R.string.saved_undo).performClick()
        repeat(6) { drainBackground() }
        assertEquals(listing.drafts, activity.draftStore.list(key).drafts)
        assertEquals(pending, activity.pendingActionsStore.pending())
        assertEquals(0, PhoneScreenFixture.sendCalls + PhoneScreenFixture.replacementDispatches)
    }

    @Test
    fun savedAcrossPauseResumesCheckingWithAnActiveReadPeriod() = checkSavedCompletion(separate = true)

    @Test
    fun savedAcrossUpdateRefreshesAnEditorOnlySubmission() = checkSavedCompletion(separate = false)

    private fun checkSavedCompletion(separate: Boolean) {
        val grant = PhoneScreenFixture.grant
        val key = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
        val store = disposablePendingStore()
        val drafts = activity.draftStore
        val target = PhoneControlTarget("aa".repeat(16), "bb".repeat(16))
        val source = PhoneOfflineSource(grant.receiverIdentity, target, "Ended Session", "codex", "project")
        val draft = PhoneDraft(source, "Waiting for proof", emptyList())
        assertEquals(PhoneDraftSave.SAVED, drafts.save(draft, key) { true })
        val reference = PhoneSubmittedDraft(drafts.id(source), requireNotNull(drafts.revision(draft, key)))
        if (separate) requireNotNull(drafts.retainSubmission(draft, draft.text, key) { true })
        val request = PhoneControlRequest(grant.grantId, grant.revision, "77".repeat(16), grant.receiverIdentity,
            target.controllerId, target.subjectId, phoneControlSendPayload(draft.text), "98".repeat(16), 1, true, 3)
        assertEquals(PendingReservation.NEW, store.reserve(request, reference))
        if (separate) assertTrue(drafts.separateSubmission(reference, key) { true })
        PhoneScreenFixture.status = PhoneControlStatus.Granted(grant)
        PhoneScreenFixture.evidenceState = PhoneActionState.UNKNOWN
        controller.close()
        create()
        activity.pendingActionsStore = reopenPendingStore()
        openFixtureAccess(act = false)
        openWorkspaceTool("Saved")
        repeat(5) { drainBackground() }
        assertEquals(1, activity.savedRows("Drafts").size)
        if (separate) controller.pause()
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        if (separate) controller.resume()
        repeat(6) { drainBackground() }
        // Short visits should see current proof on resume without waiting a whole poll interval.
        if (!separate) {
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
            repeat(6) { drainBackground() }
        }
        assertTrue(requireNotNull(activity.authority.period).isActive(SystemClock.elapsedRealtime()))
        val listing = activity.draftStore.list(key)
        assertTrue(listing.submissions.isEmpty())
        assertTrue(listing.drafts.isEmpty())
        assertTrue(activity.savedRows("Drafts").isEmpty())
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun completedOlderSendsCompactWithoutConsumingNewerDraft() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val input = replyInput()
        val drafts = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        for ((text, operation) in listOf("first sent" to "10", "second sent" to "11")) {
            input.setText(text)
            repeat(3) { drainBackground() }
            val saved = drafts.list(key).drafts.single()
            val submitted = PhoneSubmittedDraft(drafts.id(saved.source), requireNotNull(drafts.revision(saved, key)))
            val request = PhoneControlRequest(PhoneScreenFixture.grant.grantId, PhoneScreenFixture.grant.revision,
                "77".repeat(16), PhoneScreenFixture.grant.receiverIdentity, "aa".repeat(16), "bb".repeat(16),
                phoneControlSendPayload(text), operation.repeat(16), 1, true, 3)
            store.reserve(request, submitted)
        }
        input.setText("newer unsent work")
        repeat(3) { drainBackground() }
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(6) { drainBackground() }
        assertEquals("newer unsent work", input.text.toString())
        assertEquals("newer unsent work", drafts.list(key).drafts.single().text)
        assertEquals(listOf("11".repeat(16)), store.pending().map { it.operationId })
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun completedSendsCompactAcrossSessions() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val input = replyInput()
        input.setText("newer unsent work")
        repeat(3) { drainBackground() }
        for ((subject, operation) in listOf("bb" to "10", "cc" to "11")) {
            val request = PhoneControlRequest(PhoneScreenFixture.grant.grantId, PhoneScreenFixture.grant.revision,
                "77".repeat(16), PhoneScreenFixture.grant.receiverIdentity, "aa".repeat(16), subject.repeat(16),
                phoneControlSendPayload("previous $subject"), operation.repeat(16), 1, true, 3)
            store.reserve(request, PhoneSubmittedDraft(operation.repeat(32), "99".repeat(32)))
        }
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(6) { drainBackground() }
        assertEquals("newer unsent work", input.text.toString())
        assertEquals(listOf("11".repeat(16)), store.pending().map { it.operationId })
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun completedSendsWithoutDraftReferencesKeepTheLatestConfirmation() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val input = replyInput()
        input.setText("newer unsent work")
        repeat(3) { drainBackground() }
        for ((text, operation) in listOf("earlier" to "10", "already sent" to "11")) {
            store.reserve(PhoneControlRequest(PhoneScreenFixture.grant.grantId, PhoneScreenFixture.grant.revision,
                "77".repeat(16), PhoneScreenFixture.grant.receiverIdentity, "aa".repeat(16), "bb".repeat(16),
                phoneControlSendPayload(text), operation.repeat(16), 1, true, 3))
        }
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(6) { drainBackground() }
        assertEquals(listOf("11".repeat(16)), store.pending().map { it.operationId })
        assertSendCompleted()
        input.setText("already sent")
        repeat(3) { drainBackground() }
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun failedNewerDraftSaveKeepsTheSubmittedVersionAndIdentity() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val input = replyInput()
        input.setText("submitted version")
        repeat(3) { drainBackground() }
        val root = File(activity.filesDir, "phone-drafts-v1")
        val drafts = PhoneDraftStore(root)
        val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        val saved = drafts.list(key).drafts.single()
        val submitted = PhoneSubmittedDraft(drafts.id(saved.source), requireNotNull(drafts.revision(saved, key)))
        store.reserve(PhoneControlRequest(PhoneScreenFixture.grant.grantId, PhoneScreenFixture.grant.revision,
            "77".repeat(16), PhoneScreenFixture.grant.receiverIdentity, "aa".repeat(16), "bb".repeat(16),
            phoneControlSendPayload(saved.text), "66".repeat(16), 1, true, 3), submitted)
        FileOutputStream(File(root, ".lock"), true).channel.use { channel ->
            channel.lock().use {
                input.setText("newer unsaved edit")
                repeat(3) { drainBackground() }
            }
        }
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(5) { drainBackground() }
        assertEquals("newer unsaved edit", input.text.toString())
        assertEquals("submitted version", drafts.list(key).drafts.single().text)
        assertEquals(1, store.pending().size)
    }

    @Test
    fun removedQueuedSendsCompactWithoutDiscardingTheDraft() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val input = replyInput()
        input.setText("keep this queued draft")
        repeat(3) { drainBackground() }
        val drafts = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        val saved = drafts.list(key).drafts.single()
        val submitted = PhoneSubmittedDraft(drafts.id(saved.source), requireNotNull(drafts.revision(saved, key)))
        for (operation in listOf("10", "11")) {
            store.reserve(PhoneControlRequest(PhoneScreenFixture.grant.grantId, PhoneScreenFixture.grant.revision,
                "77".repeat(16), PhoneScreenFixture.grant.receiverIdentity, "aa".repeat(16), "bb".repeat(16),
                phoneControlSendPayload(saved.text), operation.repeat(16), 1, true, 3), submitted)
        }
        PhoneScreenFixture.evidenceState = PhoneActionState.REMOVED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(6) { drainBackground() }
        assertEquals("keep this queued draft", input.text.toString())
        assertEquals("keep this queued draft", drafts.list(key).drafts.single().text)
        assertEquals(listOf("11".repeat(16)), store.pending().map { it.operationId })
        store.reserve(PhoneControlRequest(PhoneScreenFixture.grant.grantId, PhoneScreenFixture.grant.revision,
            "77".repeat(16), PhoneScreenFixture.grant.receiverIdentity, "aa".repeat(16), "cc".repeat(16),
            phoneControlSendPayload("another queued draft"), "12".repeat(16), 1, true, 3),
            PhoneSubmittedDraft("22".repeat(32), "99".repeat(32)))
        store.reserve(PhoneControlRequest(PhoneScreenFixture.grant.grantId, PhoneScreenFixture.grant.revision,
            "77".repeat(16), PhoneScreenFixture.grant.receiverIdentity, "aa".repeat(16), "dd".repeat(16),
            phoneControlSendPayload("uncertain queued draft"), "13".repeat(16), 1, true, 3),
            PhoneSubmittedDraft("23".repeat(32), "99".repeat(32)))
        PhoneScreenFixture.evidenceStates["13".repeat(16)] = PhoneActionState.UNKNOWN
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(6) { drainBackground() }
        assertEquals("keep this queued draft", drafts.list(key).drafts.single().text)
        assertEquals(listOf("12".repeat(16), "13".repeat(16)), store.pending().map { it.operationId })
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun removedActionDetailsKeepTheDraftAndBlockAnotherSend() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendOutcome = PhoneControlOutcome.UNAVAILABLE
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val snapshot = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!snapshot.exists() || snapshot.delete())
        val secret = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val store = PendingPhoneActionStore(activity, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        })
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val input = replyInput()
        input.setText("retain this instruction")
        repeat(2) { drainBackground() }
        button(R.string.phone_send).performClick()
        repeat(3) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        PhoneScreenFixture.evidenceState = PhoneActionState.DETAILS_REMOVED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(5) { drainBackground() }
        assertTrue(hasText(R.string.phone_send_history_missing))
        assertEquals("", input.text.toString())
        submittedCard("retain this instruction")
        assertTrue(visibleText("History removed. Not sure if it was sent."))
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals(1, store.pending().size)
        assertEquals(1, PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1")).list(secret).submissions.size)
    }

    private fun assertNoSendClutter(step: String) {
        for (text in listOf("Previous message", "Not sure if it was sent.", "Voice input", "Completed",
            "Accepted. Delivery not confirmed.", "Waiting in queue.", "Sent to Agent. Result not known yet.",
            activity.getString(R.string.phone_send_blocked_unknown))) {
            assertFalse("$step shows: $text", visibleText(text))
        }
    }

    private fun nextSendCheck(state: PhoneActionState?, wait: Duration = Duration.ofMillis(500)) {
        PhoneScreenFixture.evidenceState = state
        shadowOf(Looper.getMainLooper()).idleFor(wait)
        repeat(4) { drainBackground() }
    }

    private fun sendNormally(text: String): EditText {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendSupported = true
        openTextDraftSession(textDraftIntent())
        openFixtureAccess()
        val input = replyInput()
        input.setText(text)
        repeat(4) { drainBackground() }
        button(R.string.phone_send).performClick()
        return input
    }

    @Test
    fun normalSendShowsOneQuietLineAndNoCardUntilTheTurnEnds() {
        PhoneScreenFixture.evidenceState = PhoneActionState.UNKNOWN
        val input = sendNormally("say hello")
        repeat(5) {
            assertNoSendClutter("delivery $it")
            drainBackground()
        }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals("", input.text.toString())
        nextSendCheck(PhoneActionState.UNKNOWN)
        assertNoSendClutter("first record")
        assertTrue(visibleText("Sending…"))
        input.setText("the next message")
        repeat(4) { drainBackground() }
        assertTrue(visibleText("Sending…"))
        assertFalse("An unknown result still blocks Send", button(R.string.phone_send).isEnabled)
        for (state in listOf(PhoneActionState.ACCEPTED, PhoneActionState.QUEUED, PhoneActionState.DISPATCHED)) {
            nextSendCheck(state, Duration.ofSeconds(10))
            assertNoSendClutter(state.name)
            assertFalse(visibleText("Sending…"))
            assertTrue(state.name, button(R.string.phone_send).isEnabled)
        }
        nextSendCheck(PhoneActionState.COMPLETED, Duration.ofSeconds(10))
        assertNoSendClutter("completed")
        assertEquals("the next message", input.text.toString())
        assertEquals(1, PhoneScreenFixture.sendCalls)
    }

    private fun assertCardAfterShortWait(state: PhoneActionState?) {
        PhoneScreenFixture.evidenceState = state
        sendNormally("did this arrive")
        repeat(4) { drainBackground() }
        assertNoSendClutter("waiting")
        nextSendCheck(state, Duration.ofSeconds(7))
        submittedCard("did this arrive")
        assertTrue(visibleText("Not sure if it was sent."))
        assertTrue(visibleText(activity.getString(R.string.phone_send_blocked_unknown)))
        assertFalse(visibleText("Voice input"))
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals(1, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun sendWithoutAnAnswerShowsItsCardWhenTheShortWaitEnds() = assertCardAfterShortWait(null)

    @Test
    fun sendThatStaysUnknownShowsItsCardWhenTheShortWaitEnds() = assertCardAfterShortWait(PhoneActionState.UNKNOWN)

    @Test
    fun reopeningDuringTheTurnNeverFlashesTheSentMessage() {
        PhoneScreenFixture.evidenceState = PhoneActionState.DISPATCHED
        sendNormally("a long turn")
        repeat(4) { drainBackground() }
        nextSendCheck(PhoneActionState.DISPATCHED)
        assertNoSendClutter("before lock")
        screenOff()
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        repeat(12) {
            drainBackground()
            assertNoSendClutter("unlock step $it")
        }
        openFixtureAccess(act = false)
        replyInput()
        assertNoSendClutter("reply after unlock")
        assertEquals(1, activity.draftStore.list(SecretKeySpec(ByteArray(32) { 7 }, "AES")).submissions.size)
        // The Session ended: its last message matters again.
        PhoneScreenFixture.sessionStatus = "error"
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(6) { drainBackground() }
        submittedCard("a long turn")
    }

    @Test
    fun lostAcknowledgementReconcilesAfterRestartWithoutResending() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sendOutcome = PhoneControlOutcome.UNAVAILABLE
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val snapshot = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!snapshot.exists() || snapshot.delete())
        val secret = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val store = PendingPhoneActionStore(activity, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        })
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val input = replyInput()
        input.setText("deliver once")
        repeat(2) { drainBackground() }
        button(R.string.phone_send).performClick()
        repeat(3) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals("", input.text.toString())
        endSendWait()
        submittedCard("deliver once")
        assertFalse(button(R.string.phone_send).isEnabled)
        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(4) { drainBackground() }
        quietSubmission("deliver once")
        assertFalse(button(R.string.phone_send).isEnabled)
        assertFalse(PhoneScreenFixture.evidenceReadOnMain)
        input.setText("newer instruction")
        repeat(2) { drainBackground() }
        PhoneScreenFixture.evidenceState = PhoneActionState.DISPATCHED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(4) { drainBackground() }
        assertEquals("newer instruction", input.text.toString())
        quietSubmission("deliver once")
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(4) { drainBackground() }
        assertSendCompleted()
        assertFalse(visibleText("Previous message"))
        assertEquals("newer instruction", input.text.toString())
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        val reopened = replyInput()
        assertEquals("newer instruction", reopened.text.toString())
        assertSendCompleted()
        assertFalse(visibleText("Previous message"))
        assertEquals(1, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun reconciliationRotatesThroughBoundedBatchesAndStopsOnLock() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.evidenceState = PhoneActionState.UNKNOWN
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val snapshot = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!snapshot.exists() || snapshot.delete())
        val secret = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val store = PendingPhoneActionStore(activity, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        })
        val grant = PhoneScreenFixture.grant
        for (index in 1..7) {
            val request = PhoneControlRequest(grant.grantId, grant.revision, "77".repeat(16), grant.receiverIdentity,
                "aa".repeat(16), "bb".repeat(16), phoneControlSendPayload("instruction $index"),
                "%02x".format(index).repeat(16), 1, true, 3)
            assertEquals(PendingReservation.NEW, store.reserve(request))
        }
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        assertEquals(4, PhoneScreenFixture.evidenceReads)
        val current = requireNotNull(PhoneScreenFixture.lastPeriod)
        val deadline = current.remainingMs(SystemClock.elapsedRealtime()) + SystemClock.elapsedRealtime()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        repeat(4) { drainBackground() }
        assertEquals(8, PhoneScreenFixture.evidenceReads)
        assertEquals(7, PhoneScreenFixture.evidenceOperationIds.toSet().size)
        assertEquals(deadline, current.remainingMs(SystemClock.elapsedRealtime()) + SystemClock.elapsedRealtime())
        val reads = PhoneScreenFixture.evidenceReads
        screenOff()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(20))
        repeat(2) { drainBackground() }
        assertEquals(reads, PhoneScreenFixture.evidenceReads)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertFalse(PhoneScreenFixture.evidenceReadOnMain)
    }

    @Test
    fun actionHistoryIsAvailableWithoutALiveSessionAndIsHiddenOnLock() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.moreActionHistory = true
        controller.close()
        create()
        openFixtureAccess()
        val period = requireNotNull(PhoneScreenFixture.lastPeriod)
        val now = SystemClock.elapsedRealtime()
        val remaining = period.remainingMs(now)
        openWorkspaceTool(activity.getString(R.string.phone_action_history))
        drain()
        assertEquals(1, PhoneScreenFixture.actionHistoryReads)
        assertEquals(remaining, period.remainingMs(now))
        assertTrue(visibleLabels(activity.conversation).any { it.startsWith("Send · ") })
        assertTrue(visibleText(activity.getString(R.string.phone_action_unknown)))
        assertFalse(visibleLabels(activity.conversation).any { it.contains("12".repeat(16)) })
        shownButtonText("Details").performClick()
        assertTrue(visibleLabels(activity.conversation).any { it.contains("12".repeat(16)) })
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains("12".repeat(16)) && it.text.toString().contains(activity.getString(R.string.phone_action_unknown)) })
        button(R.string.phone_more_actions).performClick()
        drain()
        assertEquals(listOf(null, "12".repeat(16)), PhoneScreenFixture.actionHistoryCursors)
        assertFalse(visibleLabels(activity.conversation).any { it.contains("12".repeat(16)) })
        assertFalse(visibleLabels(activity.conversation).any { it.contains("34".repeat(16)) })
        shownButtonText("Details").performClick()
        assertTrue(visibleLabels(activity.conversation).any { it.contains("34".repeat(16)) })
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("34".repeat(16)) })
        screenOff()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains("34".repeat(16)) })
    }

    @Test
    fun replacementCancellationHistoryDoesNotClaimReplacementDelivery() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.replacementCancellationHistory = true
        controller.close()
        create()
        openFixtureAccess()
        openWorkspaceTool(activity.getString(R.string.phone_action_history))
        drain()
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains(activity.getString(R.string.phone_replacement_cancel_acknowledged)) })
        assertTrue(visibleLabels(activity.conversation).any { it.startsWith("Stop request · ") })
        assertFalse(visibleLabels(activity.conversation).any { it.contains("9a".repeat(16)) })
        shownButtonText("Details").performClick()
        assertTrue(visibleLabels(activity.conversation).any { it.contains("9a".repeat(16)) })
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains("9a".repeat(16)) })
    }

    @Test
    fun screenLockFencesACompletedActionHistoryRead() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        openFixtureAccess()
        openWorkspaceTool(activity.getString(R.string.phone_action_history))
        executor.runAll()
        assertEquals(1, PhoneScreenFixture.actionHistoryReads)
        screenOff()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("12".repeat(16)) })
    }

    private fun drawLiveAnswer(): TextView {
        layoutSessionScroll(activity.resources.configuration.orientation)
        controller.windowFocusChanged(true)
        val answer = requireNotNull(activity.conversation.findViewWithTag<TextView>(R.string.phone_agent_message))
        answer.draw(android.graphics.Canvas())
        assertSame(activity.sessionScreen.sessionPage, activity.sessionScreen.drawnAnswer())
        shadowOf(Looper.getMainLooper()).idle()
        return answer
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun visibleAnswerUsesReadOnlyWorkerOnceAndRefreshesFromOwner() {
        PhoneScreenFixture.operateSessions = false
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(1, "assistant", "long answer\n".repeat(100), false))
        PhoneScreenFixture.answerSeq = 1
        val pending = openRotationSession()
        val page = requireNotNull(activity.sessionScreen.sessionPage)
        val reads = PhoneScreenFixture.reads
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
        val answer = drawLiveAnswer()
        assertTrue(answer.height > activity.scroll.height)
        answer.draw(android.graphics.Canvas())
        shadowOf(Looper.getMainLooper()).idle()
        finishReceipts()
        assertSame(page, PhoneScreenFixture.receipts.singleOrNull())
        assertSame(page, activity.sessionScreen.sessionPage)
        repeat(3) { drainBackground() }
        assertEquals(reads + 1, PhoneScreenFixture.reads)
        assertEquals(Triple(0L, 0L, false), PhoneScreenFixture.readRequests.last())
        repeat(2) {
            PhoneScreenFixture.revision++
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
            repeat(3) { drainBackground() }
            drawLiveAnswer()
            finishReceipts()
        }
        assertEquals(reads + 3, PhoneScreenFixture.reads)
        val state = rotateSession(Configuration.ORIENTATION_LANDSCAPE, pending)
        assertNoSavedContent(state, PhoneScreenFixture.unreadTurn, "long answer")
        repeat(12) { drainBackground() }
        drawLiveAnswer()
        finishReceipts()
        assertSame(page, PhoneScreenFixture.receipts.singleOrNull())
        assertEquals(0, PhoneScreenFixture.prompts)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun visibleAnswerLostReplyReadsAgainAndOnlyNewTurnCanSend() {
        PhoneScreenFixture.answerSeq = 1
        PhoneScreenFixture.loseReceipt = true
        openRotationSession()
        val first = requireNotNull(activity.sessionScreen.sessionPage)
        drawLiveAnswer()
        val reads = PhoneScreenFixture.reads
        finishReceipts()
        assertSame(first, PhoneScreenFixture.receipts.single())
        assertSame(first, activity.sessionScreen.sessionPage)
        repeat(3) { drainBackground() }
        assertEquals(reads + 1, PhoneScreenFixture.reads)
        assertSame(first, activity.sessionScreen.sessionPage)
        drawLiveAnswer()
        finishReceipts()
        assertEquals(1, PhoneScreenFixture.receipts.size)

        PhoneScreenFixture.revision++
        PhoneScreenFixture.unreadTurn = "cd".repeat(16)
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(2, "assistant", "new answer", false))
        PhoneScreenFixture.answerSeq = 2
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        repeat(3) { drainBackground() }
        val second = requireNotNull(activity.sessionScreen.sessionPage)
        assertEquals(PhoneScreenFixture.unreadTurn, second.unreadTurnId)
        drawLiveAnswer()
        PhoneScreenFixture.answerSeq = null
        PhoneScreenFixture.revision++
        finishReceipts()
        assertSame(second, PhoneScreenFixture.receipts.last())
        assertSame(second, activity.sessionScreen.sessionPage)
        repeat(3) { drainBackground() }
        assertNull(requireNotNull(activity.sessionScreen.sessionPage).unreadTurnId)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.prompts)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun visibleAnswerQueuedWorkCannotOutliveFocusPageOrLock() {
        PhoneScreenFixture.answerSeq = 1
        openRotationSession()
        drawLiveAnswer()
        controller.windowFocusChanged(false)
        finishReceipts()
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
        drawLiveAnswer()
        PhoneScreenFixture.revision++
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        repeat(3) { drainBackground() }
        assertEquals(PhoneScreenFixture.revision, activity.sessionScreen.sessionPage?.revision)
        finishReceipts()
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
        drawLiveAnswer()
        screenOff()
        finishReceipts()
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
        assertNull(activity.sessionScreen.sessionPage)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun visibleAnswerStopsOnPauseAndRejectsReplacementPairing() {
        PhoneScreenFixture.answerSeq = 1
        openRotationSession()
        drawLiveAnswer()
        controller.pause().stop()
        finishReceipts()
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
        controller.restart().start().resume()
        repeat(6) { drainBackground() }
        drawLiveAnswer()
        PhoneScreenFixture.pairingBinding = "changed"
        finishReceipts()
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
        controller.close()
        assertTrue(receipts.isShutdown)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun visibleAnswerDoesNotCancelAPendingPageOrAnswerAPermission() {
        PhoneScreenFixture.permission = PhoneCurrentPermission("Edit file", listOf("Allow", "Reject"), false)
        PhoneScreenFixture.sessionStatus = "waiting_permission"
        PhoneScreenFixture.answerSeq = 1
        openRotationSession()
        drawLiveAnswer()
        val reads = PhoneScreenFixture.reads
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        val generation = activity.generation.get()
        finishReceipts()
        assertEquals(1, PhoneScreenFixture.receipts.size)
        assertEquals(generation, activity.generation.get())
        PhoneScreenFixture.answerSeq = null
        PhoneScreenFixture.revision++
        repeat(3) { drainBackground() }
        assertEquals(reads + 1, PhoneScreenFixture.reads)
        assertNull(requireNotNull(activity.sessionScreen.sessionPage).unreadTurnId)
        assertFalse(shownButtonText("Answer").isEnabled)
        assertEquals(0, PhoneScreenFixture.answerCalls)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun visibleAnswerLateReplyLeavesListAndReplacementControllerAlone() {
        val row = PhoneControlSessionSummary("11".repeat(16), "Same name", "mock", "/work", "ready", false,
            false, "mock/id", PhoneScreenFixture.unreadTurn)
        PhoneScreenFixture.answerSeq = 1
        showCards(listOf(row))
        copies(card(row.name)).forEach { it.performClick() }
        finishReceipts()
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
        card(row.name).performClick()
        repeat(5) { drainBackground() }
        drawLiveAnswer()
        runBackground(receipts)
        assertEquals(PhoneScreenFixture.controllerId, PhoneScreenFixture.receipts.single().controllerId)
        PhoneScreenFixture.controllerId = "cc".repeat(16)
        button(R.string.phone_sessions).performClick()
        val generation = activity.generation.get()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(generation, activity.generation.get())
        repeat(5) { drainBackground() }
        assertTrue(card(row.name).contentDescription.contains("Unread answer"))
        assertEquals(1, PhoneScreenFixture.reads)
        PhoneScreenFixture.sessionRows = listOf(row.copy(unreadTurnId = null))
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        repeat(4) { drainBackground() }
        assertFalse(card(row.name).contentDescription.contains("Unread answer"))
        card(row.name).performClick()
        repeat(5) { drainBackground() }
        drawLiveAnswer()
        finishReceipts()
        assertEquals(2, PhoneScreenFixture.receipts.size)
        assertEquals(PhoneScreenFixture.controllerId, PhoneScreenFixture.receipts.last().controllerId)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun visibleAnswerLateReplyLeavesExplicitInstructionAlone() {
        PhoneScreenFixture.answerSeq = 1
        PhoneScreenFixture.sendSupported = true
        openRotationSession()
        openFixtureAccess()
        drawLiveAnswer()
        replyInput().setText("one saved instruction")
        repeat(5) { drainBackground() }
        runBackground(receipts)
        assertEquals(1, PhoneScreenFixture.receipts.size)
        button(R.string.phone_send).performClick()
        val generation = activity.generation.get()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(generation, activity.generation.get())
        repeat(6) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals("one saved instruction", PhoneScreenFixture.sentText)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun visibleAnswerRequiresIntactCurrentEntryAndSuccessfulLoad() {
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(2, "assistant", "recent", false))
        PhoneScreenFixture.answerSeq = 2
        PhoneScreenFixture.older = listOf(PhoneControlEntry.Message(1, "assistant", "older", false))
        PhoneScreenFixture.nextBefore = 2
        openRotationSession()
        button(R.string.phone_load_older).performClick()
        repeat(4) { drainBackground() }
        controller.windowFocusChanged(true)
        layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        agentMessage("older").single().draw(android.graphics.Canvas())
        assertNull(activity.sessionScreen.drawnAnswer())
        PhoneScreenFixture.revision++
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(2, "assistant", "**partial** and *cut", true))
        button(R.string.phone_refresh).performClick()
        repeat(4) { drainBackground() }
        layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        agentMessage("**partial** and *cut").single().draw(android.graphics.Canvas())
        assertNull(activity.sessionScreen.drawnAnswer())
        PhoneScreenFixture.staleRead = true
        button(R.string.phone_refresh).performClick()
        repeat(4) { drainBackground() }
        assertNull(activity.sessionScreen.sessionPage)
        finishReceipts()
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun visibleAnswerHiddenBeforeDispatchAndSavedCopySendNothing() {
        PhoneScreenFixture.answerSeq = 1
        openRotationSession()
        val answer = drawLiveAnswer()
        answer.visibility = View.GONE
        finishReceipts()
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_saved).performClick()
        repeat(4) { drainBackground() }
        activity.savedRows("Offline").single().performClick()
        repeat(4) { drainBackground() }
        assertTrue(activity.offline.showingOffline)
        layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        agentMessage("private session text").single().draw(android.graphics.Canvas())
        assertNull(activity.sessionScreen.drawnAnswer())
        finishReceipts()
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
    }

    @Test
    @Config(sdk = [30], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun conversationFirstShowsTheWholeAnswerAndReplyIsExplicit() {
        val full = "Opening line\n" + "more lines\n".repeat(100) + "last line"
        PhoneScreenFixture.latest = listOf(
            PhoneControlEntry.Message(1, "user", "earlier\n".repeat(100), false),
            PhoneControlEntry.Message(2, "assistant", "Previous answer", false),
            PhoneControlEntry.Message(3, "user", "Last prompt\n".repeat(100), false),
            PhoneControlEntry.Message(4, "assistant", full, false),
        )
        PhoneScreenFixture.answerSeq = 4
        PhoneScreenFixture.liveSettings = PhoneSessionSettings(mode = "auto-approve")
        PhoneScreenFixture.failure = "usage_limit"
        openRotationSession()
        val scroll = layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        val answer = agentMessage(full).single()
        val bounds = Rect()
        assertTrue("Beginning of the answer must be visible", answer.getLocalVisibleRect(bounds) && bounds.top == 0)
        controller.windowFocusChanged(true)
        answer.draw(android.graphics.Canvas())
        assertSame(activity.sessionScreen.sessionPage, activity.sessionScreen.drawnAnswer())
        assertTrue(shownText("Last prompt\n".repeat(100)).background != null)
        assertFalse(visibleLabels(scroll).any { it.contains("earlier\n") })
        shownButtonText("Earlier messages").performClick()
        assertTrue(visibleLabels(scroll).any { it.contains("earlier\n") })
        layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        scroll.scrollTo(0, 0)
        assertNull(activity.sessionScreen.drawnAnswer())
        shownButtonText("Earlier messages").performClick()
        assertTrue(visibleText("Selected Session"))
        assertTrue(visibleText("work · mock"))
        assertTrue(visibleText("Usage limit reached"))
        assertFalse(button(R.string.phone_send).isShown)
        assertFalse(button(R.string.phone_voice_start).isShown)
        assertFalse(button(R.string.phone_offline_keep).isShown)
        assertFalse(button(R.string.phone_setting_change).isShown)
        assertFalse(activity.currentFocus is EditText)
        shownButtonText("Session menu").performClick()
        assertTrue(button(R.string.phone_offline_keep).isShown)
        shownButtonText("Details and settings").performClick()
        assertTrue(button(R.string.phone_setting_change).isShown)
        assertTrue(visibleLabels(activity.sessionMenu).any { it.contains("auto-approve") })
        assertTrue(visibleText("/work · mock"))
        assertFalse(visibleText("Answer"))
        shownButtonText("Reply").performClick()
        val input = replyInput()
        assertTrue(input.hasFocus())
        assertTrue(button(R.string.phone_voice_start).isShown)
        input.setText("saved for later")
        repeat(5) { drainBackground() }
        shownButtonText("Close reply").performClick()
        backFromSession()
        assertNull(activity.sessionScreen.drawnAnswer())
        // Bound each frame after Back. An orphaned animator can keep idle() spinning on API 30.
        ShadowChoreographer.setPaused(true)
        card("Selected Session").performClick()
        repeat(5) {
            runBackground()
            shadowOf(Looper.getMainLooper()).idleFor(ShadowChoreographer.getFrameDelay())
        }
        assertFalse(input.isShown)
        shownButtonText("Session menu").performClick()
        shownButtonText("Reply").performClick()
        assertEquals("saved for later", replyInput().text.toString())
        assertEquals(0, PhoneScreenFixture.prompts)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Suppress("DEPRECATION") // Exercise the platform Back entry point on API 30.
    private fun backFromSession() {
        activity.onBackPressed()
        repeat(5) { drainBackground() }
        assertNull(activity.sessionScreen.target)
        assertFalse(activity.isFinishing)
    }

    @Test
    fun errorHasOneLabelAndBackNeverReplies() {
        PhoneScreenFixture.failure = "error"
        openRotationSession()
        assertEquals(1, visibleLabels(activity.conversation).count { it.contains("Error", ignoreCase = true) })
        assertFalse(visibleText("Reply"))
        val back = shownButtonText("Back to Sessions")
        assertSame(activity.sessionDock, back.parent)
        shownButtonText("Session menu").performClick()
        assertTrue(shownButtonText("Reply").isEnabled)
        shownButtonText("Session menu").performClick()
        back.performClick()
        repeat(4) { drainBackground() }
        assertTrue(card("Selected Session").isShown)
        assertEquals(0, PhoneScreenFixture.prompts)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    @Config(sdk = [30])
    fun currentRequestNeedsAChoiceAndBackLeavesItPending() {
        PhoneScreenFixture.permission = PhoneCurrentPermission("Edit file", listOf("Allow", "Reject"), false)
        PhoneScreenFixture.sessionStatus = "waiting_permission"
        PhoneScreenFixture.stopTurnId = "ab".repeat(16)
        openRotationSession()
        val answer = shownButtonText("Answer")
        assertFalse(answer.isEnabled)
        assertFalse(button(R.string.phone_stop).isShown)
        shownButtonText("Session menu").performClick()
        assertTrue(button(R.string.phone_stop).isShown)
        @Suppress("DEPRECATION") // Android 30 dispatches Back through Activity.
        activity.onBackPressed()
        assertFalse(activity.sheetVisible)
        assertTrue(answer.isShown)
        shownButtonText("Allow").performClick()
        assertTrue(answer.isEnabled)
        backFromSession()
        assertTrue("Permission needed · work" in visibleLabels(card("Selected Session")))
        assertEquals(0, PhoneScreenFixture.answerCalls)
        assertEquals(0, PhoneScreenFixture.stopCalls)
        assertEquals(0, PhoneScreenFixture.prompts)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w412dp-h860dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun sameFactsNormal() = sameFacts(1f)

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w412dp-h860dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun sameFactsLargest() = sameFacts(2f)

    private fun sameFacts(scale: Float) {
        RuntimeEnvironment.setFontScale(scale)
        val wire = factsPage()
        val page = parsePhoneControlReply(wire.toString().toByteArray()) as PhoneControlReply.SessionPage
        PhoneScreenFixture.facts = page
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(1, "user", "Check my changes.", false))
        PhoneScreenFixture.sessionStatus = "waiting_permission"
        PhoneScreenFixture.permission = page.currentPermission
        openRotationSession()
        PhoneScreenFixture.sessionRows = listOf(PhoneScreenFixture.sessionRows.last().copy(name = "Tests",
            localId = "session-3", sessionId = "codex/example", agent = "codex", project = "/work/tests"))
        fun refresh() {
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
            repeat(6) { drainBackground() }
        }
        refresh()
        val permission = wire.getJSONObject("current_permission")
        assertTrue(visibleText("session-3 (Tests)"))
        assertTrue(visibleText("tests · codex"))
        assertTrue(visibleText("Command\n" + permission.getString("command")))
        assertTrue(visibleText("Reason\n" + permission.getString("reason")))
        assertFalse(shownButtonText("Answer").isEnabled)
        activity.scroll.scrollTo(0, 0)
        activity.savedPicture("conversation")
        activity.savedPicture("permission", bottom = true)
        val context = "Context used 42% · 84,000 of 200,000 tokens"
        val limits = "Account limits\n" + wire.getJSONObject("limits").getString("summary")
        assertFalse(visibleText(context))
        fun details(name: String, usage: String, windows: String) {
            shownButtonText("Session menu").performClick()
            val toggle = shownButtonText("Details and settings")
            if (!visibleText("Copy Session ID")) toggle.performClick()
            assertTrue(visibleText(usage))
            assertTrue(visibleText(windows))
            assertTrue(visibleText("Session ID\ncodex/example"))
            activity.savedPicture(name)
            activity.closeMenu()
        }
        details("details", context, limits)
        PhoneScreenFixture.facts = page.copy(context = page.context?.copy(stale = true),
            limits = page.limits?.copy(status = "stale"))
        refresh()
        details("stale", "$context · Stale", "$limits · Stale")
        PhoneScreenFixture.facts = page.copy(context = null, limits = PhoneAccountLimits("unknown", null))
        refresh()
        details("missing", "Context unavailable", "Account limits\nUnknown")
        PhoneScreenFixture.facts = page.copy(context = PhoneContextUsage(1, 1, 100, false))
        refresh()
        shownButtonText("Session menu").performClick()
        assertTrue(visibleText("Context used 100% · 1 of 1 token"))
        activity.closeMenu()
        PhoneScreenFixture.revision++
        PhoneScreenFixture.permission = requireNotNull(page.currentPermission).copy(command = "[\"echo \\\"done\\\" | cat\"]")
        refresh()
        assertTrue(visibleText("Command\necho \"done\" | cat"))
        PhoneScreenFixture.revision++
        PhoneScreenFixture.permission = requireNotNull(page.currentPermission).copy(command = null, incomplete = true)
        refresh()
        assertTrue(visibleText("This request is incomplete. Decide in Neovim."))
        val answer = shownButtonText("Answer")
        assertFalse(answer.isEnabled)
        activity.savedPicture("incomplete", bottom = true)
        answer.performClick()
        assertEquals(0, PhoneScreenFixture.answerCalls)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun identicalNamesAndSubjectsStayWithTheirEditorAcrossRotation() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.anotherWindow = true
        val first = PhoneControlSessionSummary("cc".repeat(16), "Tests", "claude", "/one/tests", "ready",
            false, false, sessionId = "claude/first", localId = "session-3")
        val second = first.copy(project = "/two/tests", sessionId = "claude/second")
        PhoneScreenFixture.sessionRows = listOf(first)
        PhoneScreenFixture.otherRows = listOf(second)
        PhoneScreenFixture.liveSettings = PhoneSessionSettings("Test Model", "High", "Review")
        controller.close()
        create()
        val store = disposablePendingStore()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess(act = false)
        val chosen = cardViews().single { it.contentDescription.contains("/two/tests") }
        val target = chosen.target
        chosen.performClick()
        repeat(6) { drainBackground() }
        assertTrue(visibleText("session-3 (Tests)"))
        PhoneScreenFixture.otherRows = listOf(first.copy(subjectId = "11".repeat(16)), second.copy(name = "Renamed"))
        rotateSession(Configuration.ORIENTATION_LANDSCAPE, store)
        repeat(10) { drainBackground() }
        assertEquals(target, PhoneScreenFixture.lastTarget)
        assertTrue(visibleText("session-3 (Renamed)"))
        shownButtonText("Session menu").performClick()
        shownButtonText("Details and settings").performClick()
        assertTrue(visibleText("/two/tests · claude"))
        assertTrue(visibleText("Session ID\nclaude/second"))
        assertTrue(visibleText("Model: Test Model"))
        assertTrue(visibleText("Reasoning effort: High"))
        assertTrue(visibleText("Agent access mode: Review"))
    }

    @Test
    fun exactLiveRowFollowsRenameAndForgetsRemovedIds() {
        openRotationSession()
        val chosen = PhoneScreenFixture.sessionRows.last().copy(name = "Tests", localId = "session-3",
            agent = "MyAgent", sessionId = "MyAgent/full-identifier", project = "/one/tests")
        fun refresh(row: PhoneControlSessionSummary) {
            PhoneScreenFixture.sessionRows = listOf(row, row.copy(subjectId = "cc".repeat(16),
                project = "/two/tests", sessionId = "MyAgent/other"))
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
            repeat(6) { drainBackground() }
        }
        refresh(chosen)
        assertEquals("session-3 (Tests)", shownText("session-3 (Tests)").createAccessibilityNodeInfo().text.toString())
        assertTrue(visibleText("tests · MyAgent"))
        shownButtonText("Session menu").performClick()
        shownButtonText("Details and settings").performClick()
        assertTrue(visibleText("/one/tests · MyAgent"))
        val copy = shownButtonText("Copy Session ID")
        copy.performClick()
        assertEquals(chosen.sessionId, activity.getSystemService(ClipboardManager::class.java)
            .primaryClip?.getItemAt(0)?.text?.toString())
        activity.closeMenu()
        refresh(chosen.copy(name = "session-3", sessionId = null))
        assertTrue(visibleText("session-3"))
        shownButtonText("Session menu").performClick()
        assertFalse(shownButtonText("Copy Session ID").isEnabled)
        assertFalse(visibleText("MyAgent/full-identifier"))
        activity.closeMenu()
        val long = "🌱".repeat(128)
        refresh(chosen.copy(name = long, localId = null, nameTruncated = true, truncated = true))
        assertTrue(visibleText("$long…"))
        val path = "/work".repeat(104) + "/nested"
        val response = factsPage().put("project_path", path)
        PhoneScreenFixture.facts = parsePhoneControlReply(response.toString().toByteArray()) as PhoneControlReply.SessionPage
        refresh(chosen.copy(project = path.take(512), truncated = true))
        assertTrue(visibleText("nested · MyAgent"))
        shownButtonText("Session menu").performClick()
        assertTrue(visibleText("$path · MyAgent"))
    }

    @Test
    fun changedRequestCannotBeAnsweredByTheOldChoice() {
        PhoneScreenFixture.sessionStatus = "waiting_permission"
        PhoneScreenFixture.permission = PhoneCurrentPermission("Old request", listOf("Allow", "Reject"), false)
        openRotationSession()
        shownButtonText("Allow").performClick()
        val old = shownButtonText("Answer")
        assertTrue(old.isEnabled)
        PhoneScreenFixture.permission = PhoneCurrentPermission("Replacement", listOf("Allow", "Reject"), false)
        PhoneScreenFixture.revision++
        PhoneScreenFixture.failure = "warning"
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        repeat(5) { drainBackground() }
        assertTrue(visibleText("Replacement"))
        assertFalse(visibleText("Old request"))
        val labels = visibleLabels(activity.conversation)
        assertEquals(1, labels.count { it == activity.getString(R.string.phone_state_waiting_permission) })
        assertEquals(1, labels.count { it == "Temporary warning" })
        assertFalse(shownButtonText("Answer").isEnabled)
        old.performClick()
        repeat(5) { drainBackground() }
        assertEquals(0, PhoneScreenFixture.prompts)
        assertEquals(0, PhoneScreenFixture.answerCalls)
    }

    @Test
    fun browsesSessionsWithoutAttentionAndOpensTheExactIdenticalName() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "same", "mock", "/work", "ready", false, nameTruncated = false),
            PhoneControlSessionSummary("02".repeat(16), "same", "mock", "/work", "running", false, nameTruncated = false),
        )
        controller.close()
        create()
        openFixtureAccess()
        val rows = cardViews().filter { "same" in visibleLabels(it) }
        assertEquals(2, rows.size)
        rows.single { it.target.subjectId == "02".repeat(16) }.performClick()
        drain()
        assertEquals(PhoneControlTarget("aa".repeat(16), "02".repeat(16)), PhoneScreenFixture.lastTarget)
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("private session text") })
        screenOff()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("private session text") })
    }

    @Test
    fun draftsFollowReceiverAndExactTargetAcrossNavigationAndRefresh() {
        val firstGrant = PhoneScreenFixture.grant
        PhoneScreenFixture.status = PhoneControlStatus.Granted(firstGrant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "same", "mock", "/work", "ready", false, nameTruncated = false),
            PhoneControlSessionSummary("02".repeat(16), "same", "mock", "/work", "ready", false, nameTruncated = false),
        )
        controller.close()
        create()
        fun unlock() {
            openFixtureAccess()
        }
        fun open(subject: String) {
            cardViews().single { it.target.subjectId == subject }.performClick()
            repeat(2) { drainBackground() }
            shownButtonText("Reply").performClick()
        }
        fun sessions() {
            button(R.string.phone_sessions).performClick()
            repeat(2) { drainBackground() }
        }
        unlock()
        val sameRows = cardViews().filter { "same" in visibleLabels(it) }
        assertEquals(2, sameRows.size)
        assertEquals(visibleLabels(sameRows[0]), visibleLabels(sameRows[1]))
        assertTrue(sameRows[0].contentDescription?.toString().orEmpty() != sameRows[1].contentDescription?.toString().orEmpty())
        open("01".repeat(16))
        val input = replyInput()
        input.setText("first phone draft")
        button(R.string.phone_refresh).performClick()
        repeat(2) { drainBackground() }
        assertEquals("first phone draft", input.text.toString())
        sessions()
        assertEquals(View.GONE, input.visibility)
        open("02".repeat(16))
        assertEquals("", input.text.toString())
        input.setText("second phone draft")
        sessions()
        open("01".repeat(16))
        assertEquals("first phone draft", input.text.toString())
        sessions()
        open("02".repeat(16))
        assertEquals("second phone draft", input.text.toString())

        sessions()
        PhoneScreenFixture.controllerId = "bb".repeat(16)
        button(R.string.phone_refresh).performClick()
        repeat(2) { drainBackground() }
        open("01".repeat(16))
        assertEquals(PhoneControlTarget("bb".repeat(16), "01".repeat(16)), PhoneScreenFixture.lastTarget)
        assertEquals("", input.text.toString())
        input.setText("replacement controller draft")
        sessions()
        PhoneScreenFixture.controllerId = "aa".repeat(16)
        button(R.string.phone_refresh).performClick()
        repeat(2) { drainBackground() }
        open("01".repeat(16))
        assertEquals("first phone draft", input.text.toString())

        assertTrue(PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
            .list(SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")).drafts.any { it.text == "first phone draft" })
        screenOff()
        assertEquals(View.GONE, input.visibility)
        PhoneScreenFixture.grant = firstGrant.copy(receiverIdentity = "bb".repeat(32))
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        unlock()
        assertEquals("", input.text.toString())
        input.setText("other receiver draft")
        repeat(2) { drainBackground() }
        screenOff()
        PhoneScreenFixture.grant = firstGrant
        PhoneScreenFixture.status = PhoneControlStatus.Granted(firstGrant)
        unlock()
        assertEquals("first phone draft", input.text.toString())
        controller.pause().stop()
        assertEquals(View.GONE, input.visibility)
        controller.restart().start().resume()
        repeat(3) { drainBackground() }
        assertEquals("first phone draft", input.text.toString())
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun navigatingAndEditingCannotBypassAnUnknownAction() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.evidenceState = PhoneActionState.UNKNOWN
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "same", "mock", "/work", "ready", false, nameTruncated = false),
            PhoneControlSessionSummary("02".repeat(16), "same", "mock", "/work", "ready", false, nameTruncated = false),
        )
        controller.close()
        create()
        val snapshot = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!snapshot.exists() || snapshot.delete())
        val secret = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val store = PendingPhoneActionStore(activity, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        })
        val grant = PhoneScreenFixture.grant
        val request = PhoneControlRequest(grant.grantId, grant.revision, "77".repeat(16), grant.receiverIdentity,
            "aa".repeat(16), "01".repeat(16), phoneControlSendPayload("earlier instruction"),
            "98".repeat(16), 1, true, 3)
        assertEquals(PendingReservation.NEW, store.reserve(request))
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        openFixtureAccess()
        fun open(subject: String) {
            cardViews().single { it.target.subjectId == subject }.performClick()
            repeat(3) { drainBackground() }
        }
        open("01".repeat(16))
        val input = replyInput()
        input.setText("newer edit")
        assertFalse(button(R.string.phone_send).isEnabled)
        button(R.string.phone_sessions).performClick()
        repeat(2) { drainBackground() }
        open("02".repeat(16))
        input.setText("different Session")
        button(R.string.phone_sessions).performClick()
        repeat(2) { drainBackground() }
        open("01".repeat(16))
        button(R.string.phone_refresh).performClick()
        repeat(3) { drainBackground() }
        assertEquals("newer edit", input.text.toString())
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals(request.operationId, store.pending().single().operationId)
        assertTrue(PhoneScreenFixture.evidenceOperationIds.contains(request.operationId))
        button(R.string.phone_draft_discard).performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(3) { drainBackground() }
        assertEquals(request.operationId, store.pending().single().operationId)
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun lockingFencesAQueuedRefreshAndDestroyClearsTheEditor() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "01".repeat(16))
        controller.close()
        create(intent)
        fun unlock() {
            openFixtureAccess()
        }
        unlock()
        val input = replyInput()
        input.setText("keep until this Activity ends")
        button(R.string.phone_refresh).performClick()
        var failure: Throwable? = null
        val thread = Thread { try { executor.runAll() } catch (error: Throwable) { failure = error } }
        thread.start()
        thread.join()
        failure?.let { throw AssertionError(it) }
        assertTrue(PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
            .list(SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")).drafts.any { it.text == "keep until this Activity ends" })
        screenOff()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(View.GONE, input.visibility)
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains("private session text") })
        unlock()
        assertEquals("keep until this Activity ends", input.text.toString())
        controller.close()
        assertEquals("", input.text.toString())
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun draftLimitRefusesNewWorkWithoutEvictingExistingWork() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        openFixtureAccess()
        lateinit var input: EditText
        var opened = false
        fun select(index: Int) {
            PhoneScreenFixture.sessionRows = listOf(
                PhoneControlSessionSummary("%032x".format(index), "same", "mock", "/work", "ready", false, nameTruncated = false),
            )
            if (opened) button(R.string.phone_sessions).performClick() else button(R.string.phone_refresh).performClick()
            repeat(2) { drain() }
            cardViews().single { it.target.subjectId == "%032x".format(index) }.performClick()
            repeat(2) { drain() }
            input = replyInput()
            opened = true
        }
        for (index in 1..128) {
            select(index)
            input.setText("draft $index")
        }
        select(129)
        input.setText("must not replace another draft")
        assertEquals("", input.text.toString())
        assertTrue(hasText(R.string.phone_draft_limit))
        select(1)
        assertEquals("draft 1", input.text.toString())
        button(R.string.phone_draft_discard).performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(2) { drain() }
        select(129)
        input.setText("now there is room")
        assertEquals("now there is room", input.text.toString())
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun staleSessionRowExplainsHowToRefreshTheSessionList() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "stale row", "mock", "/work", "ready", false, nameTruncated = false),
        )
        controller.close()
        create()
        openFixtureAccess()
        PhoneScreenFixture.staleRead = true
        card("stale row").performClick()
        drain()
        assertTrue(visibleText(activity.getString(R.string.notification_session_ended)))
        assertTrue(button(R.string.phone_sessions).isShown)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w412dp-h912dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun hiddenNoticeFollowsOnlyTheCurrentUnlockedListBelowTheCards() {
        val one = "1 Session is hidden. Its folder or Agent is not approved for this phone."
        val many = "3 Sessions are hidden. Their folders or Agents are not approved for this phone."
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.hiddenCount = 1
        controller.close()
        create()
        openFixtureAccess(act = false)
        fun refresh() {
            button(R.string.phone_refresh).performClick()
            repeat(3) { drainBackground() }
        }
        assertTrue(hasText(R.string.phone_no_sessions))
        assertTrue(visibleText(one))
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("11".repeat(16), "Trail search", "claude", "/work/atlas", "running", false,
                false, "claude/37be4dc4-a83c-4cce-bb52-41bf775252c6"),
            PhoneControlSessionSummary("22".repeat(16), "Packing list", "codex", "/work/fieldbook", "ready", false,
                false, "codex/019d7697-7567-4332-bb84-f1d822971c00"),
        )
        refresh()
        val footer = shownText(one)
        assertFalse(footer.isClickable)
        assertTrue(activity.conversation.indexOfChild(footer) > activity.conversation.indexOfChild(card("Packing list")))
        PhoneScreenFixture.unchecked = true
        PhoneScreenFixture.hiddenCount = 3
        refresh()
        assertTrue(hasText(R.string.phone_sessions_unchecked))
        assertTrue(visibleText(many))
        assertFalse(visibleText(one))
        PhoneScreenFixture.unchecked = false
        PhoneScreenFixture.hiddenCount = 0
        refresh()
        assertFalse(visibleText(many))
        assertTrue(visibleText("Packing list"))
        PhoneScreenFixture.hiddenCount = 1
        for (failure in listOf(PhoneControlOutcome.MALFORMED, PhoneControlOutcome.UNAVAILABLE)) {
            refresh()
            assertTrue(visibleText(one))
            PhoneScreenFixture.listFailure = failure
            refresh()
            assertFalse(visibleText(one))
            PhoneScreenFixture.listFailure = null
        }
        refresh()
        assertTrue(visibleText(one))
        screenOff()
        assertFalse(visibleText(one))
    }

    @Test
    fun uncheckedProjectWarnsAlongsideValidRowsAndNeverClaimsEmptiness() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.unchecked = true
        controller.close()
        create()
        openFixtureAccess()
        assertTrue(hasText(R.string.phone_sessions_unchecked))
        assertFalse(hasText(R.string.phone_no_sessions))
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "checked project", "mock", "/work", "ready", false, false),
        )
        button(R.string.phone_refresh).performClick()
        drain()
        assertTrue(hasText(R.string.phone_sessions_unchecked))
        assertTrue(visibleText("checked project"))
    }

    @Test
    fun scanYieldsAtTenRequestsThenOrdersAllRowsBeforeOpeningTheExactTarget() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        openFixtureAccess(act = false)
        PhoneScreenFixture.discovery.clear()
        PhoneScreenFixture.pageSize = 6
        PhoneScreenFixture.sessionRows = (1..62).map {
            val state = when (it) {
                58 -> "waiting_permission"
                59 -> "running"
                else -> "ready"
            }
            PhoneControlSessionSummary("%032x".format(it), "same", "mock", "/work", state, false, false,
                unreadTurnId = if (it == 60) "aa".repeat(16) else null, failure = if (it == 61) "usage_limit" else null)
        }
        fun rows() = cardViews().filter { "same" in visibleLabels(it) }
        button(R.string.phone_refresh).performClick()
        drainBackground()
        assertEquals(10, PhoneScreenFixture.discovery.size)
        assertTrue(rows().isEmpty())
        drainBackground()
        assertEquals(62, rows().size)
        for ((i, id) in listOf(61, 58, 60, 59, 1, 2).withIndex()) {
            assertEquals("%032x".format(id), rows()[i].target.subjectId)
        }
        assertEquals(1, PhoneScreenFixture.discovery.count { it })
        rows().first().performClick()
        repeat(2) { drainBackground() }
        assertEquals(PhoneControlTarget("aa".repeat(16), "%032x".format(61)), PhoneScreenFixture.lastTarget)
        PhoneScreenFixture.sessionRows = emptyList()
        button(R.string.phone_sessions).performClick()
        repeat(2) { drainBackground() }
        assertTrue(hasText(R.string.phone_no_sessions))
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertEquals(0, PhoneScreenFixture.prompts)
    }

    @Test
    @Config(sdk = [30])
    fun laterUnreadInAnotherEditorSurvivesBackButNotConnectionLossOrExit() {
        val row = PhoneControlSessionSummary("22".repeat(16), "Notes", "mock", "/work", "ready", false, false)
        val unread = row.copy(unreadTurnId = PhoneScreenFixture.unreadTurn)
        PhoneScreenFixture.anotherWindow = true
        PhoneScreenFixture.pageSize = 1
        PhoneScreenFixture.otherRows = listOf(row.copy(subjectId = "11".repeat(16), name = "Other"), unread)
        PhoneScreenFixture.operateSessions = false
        showCards(listOf(row))
        val second = PhoneControlTarget("bb".repeat(16), row.subjectId)
        val cards = cardViews()
        assertEquals(3, cards.map { it.target }.distinct().size)
        assertEquals(second, cards.first().target)
        assertTrue(cards.first().contentDescription.contains("Unread answer"))
        cards.first().performClick()
        repeat(5) { drainBackground() }
        assertEquals(second, PhoneScreenFixture.lastTarget)
        assertTrue(visibleText("Read only. Reply in Neovim."))
        backFromSession()
        assertEquals(second, cardViews().first().target)

        fun wake() {
            activity.sendBroadcast(Intent("dev.louiselm.capture.SESSIONS_CHANGED").setPackage(activity.packageName))
            shadowOf(Looper.getMainLooper()).idle()
            repeat(5) { drainBackground() }
        }
        PhoneScreenFixture.discovery.clear()
        PhoneScreenFixture.listFailure = PhoneControlOutcome.UNAVAILABLE
        wake()
        assertTrue(visibleText(activity.getString(R.string.notification_offline)))
        assertTrue(cardViews().isEmpty())
        assertFalse(visibleText("Notes"))
        PhoneScreenFixture.listFailure = null
        PhoneScreenFixture.anotherWindow = false
        PhoneScreenFixture.sessionRows = listOf(unread.copy(name = "Restored"))
        wake()
        assertEquals(PhoneControlTarget(PhoneScreenFixture.controllerId, row.subjectId), cardViews().single().target)
        assertTrue(card("Restored").contentDescription.contains("Unread answer"))
        fun colour() = (card("Restored").background as android.graphics.drawable.GradientDrawable).color?.defaultColor
        assertEquals(android.graphics.Color.parseColor("#fff0b8"), colour())
        PhoneScreenFixture.sessionRows = listOf(row.copy(name = "Restored"))
        wake()
        assertFalse(card("Restored").contentDescription.contains("Unread answer"))
        assertEquals(android.graphics.Color.parseColor("#daf5e6"), colour())
        PhoneScreenFixture.editorState = PhoneEditorState.STOPPED
        wake()
        assertTrue(visibleText("Neovim is not running"))
        assertTrue(cardViews().isEmpty())
        assertFalse(visibleText("Restored"))
        assertTrue(PhoneScreenFixture.discovery.none { it })
        assertEquals(0, PhoneScreenFixture.prompts)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun passiveListAndReceiptNeverExtendActAndLockOrRevocationRemovesEveryCard() {
        val row = PhoneControlSessionSummary("11".repeat(16), "Unread", "mock", "/work", "ready",
            false, false, unreadTurnId = PhoneScreenFixture.unreadTurn)
        PhoneScreenFixture.answerSeq = 1
        showCards(listOf(row, row.copy(subjectId = "22".repeat(16), name = "Failed", failure = "error")))
        openFixtureAccess()
        val act = requireNotNull(activity.authority.actPeriod)
        fun deadline(): Long {
            val now = SystemClock.elapsedRealtime()
            return now + act.remainingMs(now)
        }
        val original = deadline()
        val main = shadowOf(Looper.getMainLooper())
        PhoneScreenFixture.discovery.clear()
        main.idleFor(Duration.ofSeconds(5))
        repeat(4) { drainBackground() }
        assertTrue(PhoneScreenFixture.discovery.isNotEmpty())
        assertTrue(PhoneScreenFixture.discovery.none { it })
        card("Unread").performClick()
        repeat(5) { drainBackground() }
        drawLiveAnswer()
        finishReceipts()
        assertEquals(row.unreadTurnId, PhoneScreenFixture.receipts.single().unreadTurnId)
        repeat(4) { drainBackground() }
        button(R.string.phone_sessions).performClick()
        repeat(4) { drainBackground() }
        assertEquals(2, cardViews().size)
        assertSame(act, activity.authority.actPeriod)
        assertEquals(original, deadline())

        main.idleFor(Duration.ofSeconds(5))
        runBackground() // The reply is queued when the phone locks.
        screenOff()
        assertTrue(cardViews().isEmpty())
        assertNull(activity.authority.period)
        openFixtureAccess(act = false)
        assertEquals(2, cardViews().size)
        PhoneScreenFixture.listFailure = PhoneControlOutcome.REVOKED
        main.idleFor(Duration.ofSeconds(5))
        repeat(4) { drainBackground() }
        assertTrue(cardViews().isEmpty())
        assertNull(activity.authority.period)
        assertNull(activity.authority.actPeriod)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertEquals(1, PhoneScreenFixture.prompts)
    }

    @Test
    fun listRefreshStopsOnPauseAndReplacesOldRowsOnWakeExitFailureAndReconnect() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val unread = PhoneControlSessionSummary("11".repeat(16), "before", "mock", "/work", "ready", false, false,
            unreadTurnId = "22".repeat(16))
        PhoneScreenFixture.sessionRows = listOf(unread)
        controller.close()
        create()
        openFixtureAccess(act = false)
        fun shown(name: String) = visibleText(name)
        val main = shadowOf(Looper.getMainLooper())
        fun poll() {
            main.idleFor(Duration.ofSeconds(5))
            repeat(3) { drainBackground() }
        }
        assertTrue(shown("before"))
        PhoneScreenFixture.discovery.clear()
        PhoneScreenFixture.sessionRows = listOf(unread.copy(name = "read", unreadTurnId = null))
        poll()
        assertFalse(shown("before"))
        assertTrue(shown("read"))
        PhoneScreenFixture.editorState = PhoneEditorState.STOPPED
        activity.sendBroadcast(Intent("dev.louiselm.capture.SESSIONS_CHANGED").setPackage(activity.packageName))
        main.idle()
        repeat(2) { drainBackground() }
        assertFalse(shown("read"))
        assertTrue(visibleText("Neovim is not running"))
        PhoneScreenFixture.editorState = PhoneEditorState.UNKNOWN
        poll()
        assertTrue(views(activity.conversation).filterIsInstance<TextView>().any {
            it.text.startsWith("Session list is out of date") && it.text.contains("Last checked")
        })
        assertTrue(button(R.string.phone_refresh).isEnabled)
        PhoneScreenFixture.editorState = PhoneEditorState.RUNNING
        PhoneScreenFixture.listFailure = PhoneControlOutcome.MALFORMED
        poll()
        assertFalse(shown("read"))
        PhoneScreenFixture.listFailure = null
        poll()
        assertTrue(shown("read"))
        assertTrue(PhoneScreenFixture.discovery.none { it })
        PhoneScreenFixture.sessionRows = listOf(unread.copy(name = "late"))
        main.idleFor(Duration.ofSeconds(5))
        runBackground()
        controller.pause().stop()
        val calls = PhoneScreenFixture.discovery.size
        poll()
        assertFalse(shown("late"))
        assertEquals(calls, PhoneScreenFixture.discovery.size)
        PhoneScreenFixture.sessionRows = listOf(unread.copy(name = "resumed"))
        controller.restart().start().resume()
        repeat(6) { drainBackground() }
        assertTrue(shown("resumed"))
        PhoneScreenFixture.listFailure = PhoneControlOutcome.REVOKED
        poll()
        assertFalse(shown("resumed"))
        assertNull(activity.authority.period)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun listDeliveryRejectsSupersededScansRotationAndReplacedPairings() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val row = PhoneControlSessionSummary("11".repeat(16), "old", "mock", "/work", "ready", false, false)
        PhoneScreenFixture.sessionRows = listOf(row)
        controller.close()
        create()
        openFixtureAccess(act = false)
        val main = shadowOf(Looper.getMainLooper())
        fun shown(name: String) = visibleText(name)
        fun queueScan(name: String) {
            PhoneScreenFixture.sessionRows = listOf(row.copy(name = name))
            main.idleFor(Duration.ofSeconds(5))
            runBackground()
        }
        queueScan("superseded")
        PhoneScreenFixture.sessionRows = listOf(row.copy(name = "latest"))
        button(R.string.phone_refresh).performClick()
        main.idle()
        assertFalse(shown("superseded"))
        repeat(3) { drainBackground() }
        assertTrue(shown("latest"))
        queueScan("before rotation")
        PhoneScreenFixture.sessionRows = listOf(row.copy(name = "rotated"))
        val state = rotateSession(Configuration.ORIENTATION_LANDSCAPE, disposablePendingStore())
        assertNoSavedContent(state, "before rotation", "latest")
        repeat(8) { drainBackground() }
        assertTrue(shown("rotated"))
        assertFalse(shown("before rotation"))
        queueScan("old pairing")
        PhoneScreenFixture.pairingBinding = "changed"
        main.idle()
        assertFalse(shown("rotated"))
        assertFalse(shown("old pairing"))
        assertNull(activity.authority.period)
    }

    @Test
    fun listExpiryClearsOldRowsWhileARefreshIsQueued() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("11".repeat(16), "busy project", "mock", "/work", "running", false, false),
        )
        controller.close()
        create()
        openFixtureAccess(act = false)
        val main = shadowOf(Looper.getMainLooper())
        val expired = card("busy project")
        val copy = copies(expired).first()
        main.idleFor(Duration.ofSeconds(5))
        runBackground()
        main.idle()
        main.idleFor(Duration.ofSeconds(16))
        copy.performClick()
        expired.performClick()
        assertNull(activity.sessionScreen.target)
        assertFalse(activity.getSystemService(ClipboardManager::class.java).hasPrimaryClip())
        assertTrue(views(activity.conversation).filterIsInstance<TextView>().any { it.text.startsWith("Session list is out of date") })
        assertFalse(visibleText("busy project"))
        assertTrue(button(R.string.phone_refresh).isEnabled)
        PhoneScreenFixture.sessionRows = emptyList()
        repeat(3) { drainBackground() }
        assertTrue(hasText(R.string.phone_no_sessions))
    }

    @Test
    @Config(sdk = [30])
    fun listDeliveryBackFromASessionFetchesTheNewList() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("11".repeat(16), "opened", "mock", "/work", "ready", false, false),
        )
        controller.close()
        create()
        openFixtureAccess(act = false)
        card("opened").performClick()
        repeat(3) { drainBackground() }
        PhoneScreenFixture.sessionRows = emptyList()
        @Suppress("DEPRECATION") // Android 30 dispatches Back through Activity.
        activity.onBackPressed()
        repeat(3) { drainBackground() }
        assertFalse(activity.isFinishing)
        assertTrue(visibleText(activity.getString(R.string.phone_no_sessions)))
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun listDeliveryDropsRepliesAfterLocalGrantRemoval() {
        val store = PhoneControlStore(activity)
        store.saveGrant(PhoneScreenFixture.grant)
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        openFixtureAccess(act = false)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("11".repeat(16), "revoked project", "mock", "/work", "ready", false, false),
        )
        button(R.string.phone_refresh).performClick()
        runBackground()
        store.clear()
        shadowOf(Looper.getMainLooper()).idle()
        assertNull(activity.authority.period)
        assertFalse(visibleText("revoked project"))
    }

    @Test
    fun listDeliveryDistinguishesPairingApprovalTransportAndDenial() {
        assertTrue(visibleText(activity.getString(R.string.phone_disabled)))
        assertTrue(visibleText("Your notes can upload. Approve access on your laptop to see Sessions."))
        PhoneScreenFixture.status = PhoneControlStatus.Unpaired
        controller.close()
        create()
        repeat(3) { drainBackground() }
        assertTrue(visibleText(activity.getString(R.string.phone_unpaired)))
        assertFalse(button(R.string.phone_enable).isShown)
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.listFailure = PhoneControlOutcome.UNAVAILABLE
        controller.close()
        create()
        openFixtureAccess(act = false)
        assertTrue(visibleText(activity.getString(R.string.notification_offline)))
        assertFalse(hasText(R.string.phone_no_sessions))
        PhoneScreenFixture.listFailure = PhoneControlOutcome.OUT_OF_SCOPE
        button(R.string.phone_refresh).performClick()
        repeat(3) { drainBackground() }
        assertTrue(visibleText(activity.getString(R.string.phone_out_of_scope)))
        assertFalse(hasText(R.string.phone_no_sessions))
    }

    @Test
    fun emptyAndLargeListsStayBoundedAndPageWithoutLosingIdentity() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        openFixtureAccess()
        assertTrue(hasText(R.string.phone_no_sessions))
        PhoneScreenFixture.sessionRows = (1..52).map {
            PhoneControlSessionSummary("%032x".format(it), "same", "mock", "/work", "ready", false, nameTruncated = false)
        }
        button(R.string.phone_refresh).performClick()
        drain()
        val rows = cardViews().filter { "same" in visibleLabels(it) }
        assertEquals(52, rows.size)
        rows.last().performClick()
        drain()
        assertEquals(PhoneControlTarget("aa".repeat(16), "%032x".format(52)), PhoneScreenFixture.lastTarget)
    }

    @Test
    fun attentionTargetUnlocksAndDisplaysCurrentReadOnlySession() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess()
        assertEquals(1, PhoneScreenFixture.reads)
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("private session text") })
        screenOff()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("private session text") })
    }

    @Test
    fun openingAnAuthorizedSessionAutomaticallySavesAnOfflineCopy() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess()
        val store = PhoneOfflineStore(File(activity.filesDir, "phone-offline-v1"))
        val key = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
        val saved = store.list(PhoneScreenFixture.grant.receiverIdentity, key).copies.single()
        assertEquals(PhoneControlTarget("aa".repeat(16), "bb".repeat(16)), saved.source.target)
        assertEquals("private session text", (store.readPage(saved.source, 0, key).entries.single() as PhoneControlEntry.Message).text)
    }

    @Test
    fun unlockedWorkspaceRefreshesPinsWithoutExtendingOnlineAuthority() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        val target = PhoneControlTarget("aa".repeat(16), "bb".repeat(16))
        val source = PhoneOfflineSource(PhoneScreenFixture.grant.receiverIdentity, target, "saved", "agent", "project")
        val old = PhoneControlReply.SessionPage(target.controllerId, target.subjectId, "88".repeat(16), 1, "ready",
            listOf(PhoneControlEntry.Message(1, "assistant", "old", false)), 0, true,
            PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false))
        val store = PhoneOfflineStore(File(activity.filesDir, "phone-offline-v1"))
        val key = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
        assertEquals(PhoneOfflineSave.SAVED, store.save(source, sequenceOf(old), true, 1, 1, 1_000_000, key) { true })
        openFixtureAccess()
        val online = requireNotNull(PhoneScreenFixture.lastPeriod)
        val onlineBefore = online.remainingMs(SystemClock.elapsedRealtime())
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(11))
        repeat(3) { drain() }
        val refreshed = store.list(source.receiver, key).copies.single()
        assertEquals(1, refreshed.openedAtMs)
        assertTrue(refreshed.refreshedAtMs > 1)
        assertEquals(Triple(0L, 0L, false), PhoneScreenFixture.readRequests.last())
        assertTrue(online.remainingMs(SystemClock.elapsedRealtime()) <= onlineBefore - 10_000)
        assertEquals("private session text", (store.readPage(source, 0, key).entries.single() as PhoneControlEntry.Message).text)
        PhoneScreenFixture.staleRead = true
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(11))
        repeat(3) { drain() }
        assertTrue(store.list(source.receiver, key).copies.single().refreshFailed)
        assertEquals("private session text", (store.readPage(source, 0, key).entries.single() as PhoneControlEntry.Message).text)
    }

    @Test
    fun unavailableSavedPinWarningSurvivesPassiveReconciliationOnSessionList() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val liveSubject = "bb".repeat(16)
        PhoneScreenFixture.sessionRows = listOf(PhoneControlSessionSummary(liveSubject, "QA A", "agent", "project", "ready", false, nameTruncated = false))
        val source = PhoneOfflineSource(PhoneScreenFixture.grant.receiverIdentity,
            PhoneControlTarget("dd".repeat(16), "cc".repeat(16)), "old Session", "agent", "project")
        val page = PhoneControlReply.SessionPage(source.target.controllerId, source.target.subjectId, "88".repeat(16), 1, "ready",
            listOf(PhoneControlEntry.Message(1, "assistant", "retained", false)), 0, true,
            PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false))
        val store = PhoneOfflineStore(File(activity.filesDir, "phone-offline-v1"))
        val key = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
        val other = PhoneOfflineSource(source.receiver, PhoneControlTarget(PhoneScreenFixture.controllerId, liveSubject),
            "QA A", "agent", "project")
        val otherPage = page.copy(controllerId = other.target.controllerId, subjectId = other.target.subjectId)
        assertEquals(PhoneOfflineSave.SAVED, store.save(other, sequenceOf(otherPage), true, 1, 1, 1_000_000, key) { true })
        assertEquals(PhoneOfflineSave.SAVED, store.save(source, sequenceOf(page), true, 2, 2, 1_000_000, key) { true })
        fun copyOf(wanted: PhoneOfflineSource) = store.list(wanted.receiver, key).copies.single { it.source == wanted }
        val saved = copyOf(source)
        val otherSaved = copyOf(other)
        PhoneScreenFixture.unavailableReadTargets.add(source.target)
        controller.close()
        create()
        openFixtureAccess(act = false)

        // A retained action makes the independent action-evidence poll observable.
        val pending = disposablePendingStore()
        val grant = PhoneScreenFixture.grant
        assertEquals(PendingReservation.NEW, pending.reserve(PhoneControlRequest(grant.grantId, grant.revision,
            "77".repeat(16), grant.receiverIdentity, PhoneScreenFixture.controllerId, liveSubject,
            phoneControlSendPayload("previous instruction"), "98".repeat(16), 1, true, 3)))
        ReflectionHelpers.setField(activity, "pendingActionsStore", pending)
        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        val row = card("QA A")
        val warning = activity.getString(R.string.phone_offline_incomplete)
        val main = shadowOf(Looper.getMainLooper())
        val online = requireNotNull(PhoneScreenFixture.lastPeriod)
        val before = online.remainingMs(SystemClock.elapsedRealtime())
        val originalPending = pending.pending()
        assertFalse(visibleText(warning))
        assertEquals(0, PhoneScreenFixture.reads)

        // All three timers run in the list. Deliver their actual FIFO worker and UI
        // completions separately rather than inspecting only the end of a tick.
        fun completeOne() {
            val task = java.util.concurrent.FutureTask<Boolean> { executor.runNext() }
            Thread(task).start()
            assertTrue(task.get(5, java.util.concurrent.TimeUnit.SECONDS))
            main.idle()
        }
        fun tick() {
            val requests = PhoneScreenFixture.discovery.size
            main.idleFor(Duration.ofSeconds(10))
            completeOne() // The five-second list poll precedes the pin and action timers.
            assertEquals(List(4) { false }, PhoneScreenFixture.discovery.drop(requests))
        }
        tick()
        completeOne()
        assertEquals(listOf(Triple(source.target, 50, false)), PhoneScreenFixture.sessionReadTargets)
        assertEquals(0, PhoneScreenFixture.evidenceReads)
        assertEquals(saved.copy(refreshFailed = true), copyOf(source))
        assertEquals(otherSaved, copyOf(other))
        assertTrue("Failed pin refresh must be shown", visibleText(warning))
        val notice = shownText(warning)
        var warningChanges = 0
        notice.addTextChangedListener(object : android.text.TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) {}
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) { warningChanges++ }
            override fun afterTextChanged(s: android.text.Editable?) {}
        })

        completeOne()
        assertEquals(1, PhoneScreenFixture.evidenceReads)
        assertFalse(PhoneScreenFixture.evidenceReadOnMain)
        assertEquals(saved.copy(refreshFailed = true), copyOf(source))
        assertEquals(page, store.readPage(source, 0, key))
        assertTrue("Reconciliation must not erase an unchanged failed pin warning", visibleText(warning))
        assertSame(notice, shownText(warning))

        // Keep rotating through both pins. A successful refresh of the other
        // copy and another failure of the stale one are not recovery.
        for (expected in listOf(other, source, other)) {
            tick()
            assertSame(notice, shownText(warning))
            completeOne()
            assertEquals(Triple(expected.target, 50, false), PhoneScreenFixture.sessionReadTargets.last())
            assertEquals(saved.copy(refreshFailed = true), copyOf(source))
            assertEquals(page, store.readPage(source, 0, key))
            assertSame(notice, shownText(warning))
            completeOne()
            assertSame(notice, shownText(warning))
        }
        assertTrue(copyOf(other).refreshedAtMs > otherSaved.refreshedAtMs)
        assertEquals(otherSaved.openedAtMs, copyOf(other).openedAtMs)
        assertFalse(copyOf(other).refreshFailed)
        assertEquals("private session text", (store.readPage(other, 0, key).entries.single() as PhoneControlEntry.Message).text)
        assertEquals("Unchanged warning must not be rebound on each tick", 0, warningChanges)

        PhoneScreenFixture.unavailableReadTargets.remove(source.target)
        tick()
        assertTrue(visibleText(warning)) // Until the saved copy actually changes.
        completeOne()
        val recovered = copyOf(source)
        assertFalse(recovered.incomplete || recovered.refreshFailed)
        assertTrue(recovered.refreshedAtMs > saved.refreshedAtMs)
        assertEquals(saved.openedAtMs, recovered.openedAtMs)
        assertEquals("private session text", (store.readPage(source, 0, key).entries.single() as PhoneControlEntry.Message).text)
        assertFalse("Successful recovery may clear the warning", visibleText(warning))
        assertEquals(1, warningChanges)
        completeOne()
        assertFalse(visibleText(warning))
        assertTrue(row.isShown && row.isEnabled)
        assertEquals(originalPending, pending.pending())
        assertEquals(5, PhoneScreenFixture.evidenceReads)
        assertSame(online, activity.authority.period)
        assertTrue(online.remainingMs(SystemClock.elapsedRealtime()) <= before - 50_000)
        assertEquals(0, PhoneScreenFixture.prompts)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun incompleteKeptCopyWarningSurvivesSessionPollingAndRemainsLocalOnLock() {
        val subject = "bb".repeat(16)
        val source = PhoneOfflineSource(PhoneScreenFixture.grant.receiverIdentity,
            PhoneControlTarget("dd".repeat(16), "cc".repeat(16)), "partial pin", "agent", "project")
        val store = PhoneOfflineStore(File(activity.filesDir, "phone-offline-v1"))
        val key = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
        val page = PhoneControlReply.SessionPage(source.target.controllerId, source.target.subjectId, "88".repeat(16), 1, "ready",
            listOf(PhoneControlEntry.Message(1, "assistant", "partial history", false)), 0, false,
            PhoneHistorySource("not_applicable", "unavailable", "unknown", true, false))
        assertEquals(PhoneOfflineSave.SAVED, store.save(source, sequenceOf(page), true, 1, 1, 1_000_000, key) { true })
        store.markRefreshFailed(source, key)
        val saved = store.list(source.receiver, key).copies.single()
        assertTrue(saved.incomplete && saved.refreshFailed)
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(PhoneControlSessionSummary(subject, "QA A", "agent", "project", "ready", false, nameTruncated = false))
        PhoneScreenFixture.unavailableReadTargets.add(source.target)
        controller.close()
        create()
        openFixtureAccess(act = false)
        val warning = activity.getString(R.string.phone_offline_incomplete)
        assertTrue("Persisted incompleteness is visible before any refresh", visibleText(warning))
        val notice = shownText(warning)
        card("QA A").performClick()
        repeat(5) { drainBackground() }
        assertSame(notice, shownText(warning))
        val input = replyInput()
        input.setText("keep next draft")
        repeat(5) { drainBackground() }
        val draftStore = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val draft = draftStore.list(key).drafts.single()
        val online = requireNotNull(PhoneScreenFixture.lastPeriod)
        val before = online.remainingMs(SystemClock.elapsedRealtime())
        val sendEnabled = button(R.string.phone_send).isEnabled
        val main = shadowOf(Looper.getMainLooper())
        val readsBefore = PhoneScreenFixture.sessionReadTargets.size
        // The live Session reader renders on completion even at an unchanged revision.
        main.idleFor(Duration.ofSeconds(5))
        assertSame(notice, shownText(warning))
        repeat(5) { drainBackground() }
        assertEquals(listOf(Triple(PhoneControlTarget(PhoneScreenFixture.controllerId, subject), 50, false)),
            PhoneScreenFixture.sessionReadTargets.drop(readsBefore))
        assertSame(notice, shownText(warning))
        assertEquals(saved, store.list(source.receiver, key).copies.single { it.source == source })
        assertEquals(page, store.readPage(source, 0, key))
        assertEquals(draft, draftStore.list(key).drafts.single())
        assertEquals("keep next draft", input.text.toString())
        assertEquals(sendEnabled, button(R.string.phone_send).isEnabled)
        assertSame(online, activity.authority.period)
        assertTrue(online.remainingMs(SystemClock.elapsedRealtime()) <= before - 5_000)
        assertEquals(0, PhoneScreenFixture.prompts)
        assertEquals(0, PhoneScreenFixture.sendCalls)

        // An independent operation status can coexist with the saved-copy warning.
        PhoneScreenFixture.historyFailure = PhoneControlOutcome.UNSUPPORTED
        openWorkspaceTool(activity.getString(R.string.phone_action_history))
        repeat(5) { drainBackground() }
        assertTrue(visibleText(activity.getString(R.string.phone_unsupported)))
        assertSame(notice, shownText(warning))

        button(R.string.phone_sessions).performClick()
        repeat(5) { drainBackground() }
        PhoneScreenFixture.unavailableReadTargets.remove(source.target)
        PhoneScreenFixture.latestSource = page.source
        // A successful download can still omit history. Its timestamp may
        // advance, but its incompleteness must not disappear from the workspace.
        main.idleFor(Duration.ofSeconds(10))
        runBackground()
        val refreshed = store.list(source.receiver, key).copies.single { it.source == source }
        assertTrue(refreshed.incomplete)
        assertFalse(refreshed.refreshFailed)
        assertTrue(refreshed.refreshedAtMs > saved.refreshedAtMs)
        assertEquals(saved.openedAtMs, refreshed.openedAtMs)
        assertSame(notice, shownText(warning))
        main.idle()
        assertSame(notice, shownText(warning))

        // Queue another pin completion, then lock before delivering it.
        main.idleFor(Duration.ofSeconds(10))
        runBackground()
        screenOff()
        assertFalse(visibleText(warning))
        assertFalse(hasText(R.string.phone_offline_incomplete))
        assertEquals(draft, draftStore.list(key).drafts.single())
        controller.close()
        create()
        openFixtureAccess(act = false)
        assertTrue(visibleText(warning))

        openWorkspaceTool(activity.getString(R.string.phone_saved))
        repeat(3) { drainBackground() }
        activity.savedRows("Offline").single { it.source == source }.performClick()
        repeat(3) { drainBackground() }
        button(R.string.phone_offline_unpin).performClick()
        repeat(5) { drainBackground() }
        val unpinned = store.list(source.receiver, key).copies.single { it.source == source }
        assertFalse(unpinned.pinned)
        assertTrue(unpinned.incomplete)
        assertFalse("The workspace warning concerns kept copies", visibleText(warning))
        assertTrue("Unpinning must not hide the copy's own incomplete status", activity.savedRows("Offline")
            .any { it.isShown && it.source == source && it.contentDescription.contains(warning) })
        assertEquals(draft, draftStore.list(key).drafts.single())

        button(R.string.phone_sessions).performClick()
        repeat(5) { drainBackground() }
        card("QA A").performClick()
        repeat(5) { drainBackground() }
        assertFalse("An automatic recent-page copy is not a kept download", visibleText(warning))
        shownButtonText("Session menu").performClick()
        shownButtonText("Keep offline").performClick()
        repeat(5) { drainBackground() }
        assertTrue("A newly kept incomplete copy must be reported immediately", visibleText(warning))
        val kept = store.list(source.receiver, key).copies.single { it.source.target.subjectId == subject }
        assertTrue(kept.pinned && kept.incomplete)
        assertEquals(draft, draftStore.list(key).drafts.single())
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    @Config(sdk = [30, 34, 37])
    fun stableSessionPollLeavesButtonsAndFocusedDraftInPlace() {
        openRotationSession()
        val input = replyInput()
        assertTrue(input.requestFocus())
        input.setText("saved draft")
        input.setSelection(3)
        repeat(5) { drainBackground() }
        val main = shadowOf(Looper.getMainLooper())
        fun buttons() = views(activity.window.decorView).filterIsInstance<Button>().filter { it.isShown }.toList()
        val rewrites = mutableListOf<String>()
        buttons().forEach { button -> button.doAfterTextChanged { rewrites.add(it.toString()) } }
        val send = button(R.string.phone_send)
        fun assertStable() {
            assertTrue(send.isShown && send.isEnabled)
            assertTrue(button(R.string.phone_sessions).isEnabled)
            assertTrue(input.hasFocus())
            assertEquals("saved draft", input.text.toString())
            assertEquals(3, input.selectionStart)
            assertEquals(3, input.selectionEnd)
        }
        PhoneScreenFixture.sessionReadTargets.clear()
        val target = PhoneControlTarget(PhoneScreenFixture.controllerId, "bb".repeat(16))
        repeat(3) { cycle ->
            val before = buttons().associateWith { it.isEnabled }
            main.idleFor(Duration.ofSeconds(5))
            assertStable()
            runBackground()
            assertEquals(List(cycle + 1) { Triple(target, 50, false) }, PhoneScreenFixture.sessionReadTargets)
            assertStable()
            main.idle()
            repeat(3) { drainBackground() }
            assertStable()
            assertEquals(before, buttons().associateWith { it.isEnabled })
            if (cycle == 0) {
                button(R.string.phone_draft_add_context).performClick()
                repeat(4) { drainBackground() }
                assertTrue(button(R.string.phone_draft_remove_context).isShown)
            }
        }
        PhoneScreenFixture.revision++
        PhoneScreenFixture.latest = PhoneScreenFixture.latest + PhoneControlEntry.Message(2, "assistant", "new update", false)
        main.idleFor(Duration.ofSeconds(5))
        repeat(4) { drainBackground() }
        assertTrue(views(activity.conversation).filterIsInstance<TextView>().any { it.text.contains("new update") })
        assertStable()
        assertTrue("Unexpected button rewrites: $rewrites", rewrites.isEmpty())
        assertEquals(1, durableDraftListing().drafts.single().context.size)
        button(R.string.phone_draft_remove_context).performClick()
        repeat(4) { drainBackground() }
        assertTrue(durableDraftListing().drafts.single().context.isEmpty())
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun passivePollKeepsSessionButtonsAfterHistoryGap() {
        openRotationSession()
        val main = shadowOf(Looper.getMainLooper())
        PhoneScreenFixture.revision++
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(4, "assistant", "new snapshot", false))
        main.idleFor(Duration.ofSeconds(5))
        repeat(4) { drainBackground() }
        val warning = shownText(activity.getString(R.string.phone_history_changed))
        val change = button(R.string.phone_setting_change)
        val reads = PhoneScreenFixture.reads
        main.idleFor(Duration.ofSeconds(5))
        repeat(4) { drainBackground() }
        assertEquals(reads + 1, PhoneScreenFixture.reads)
        assertSame(change, button(R.string.phone_setting_change))
        assertTrue(warning.isShown)
    }

    @Test
    fun slowPassiveReadPreservesTypingAndFailedReadBlocksSendUntilRecovery() {
        val pending = openRotationSession()
        val input = replyInput()
        assertTrue(input.requestFocus())
        input.setText("saved draft")
        input.setSelection(5)
        repeat(4) { drainBackground() }
        val main = shadowOf(Looper.getMainLooper())
        val send = button(R.string.phone_send)
        val target = requireNotNull(PhoneScreenFixture.lastTarget)
        PhoneScreenFixture.unavailableReadTargets.add(target)
        val reads = PhoneScreenFixture.reads
        main.idleFor(Duration.ofSeconds(11))
        assertTrue(send.isShown && send.isEnabled)
        runBackground()
        assertEquals(reads + 1, PhoneScreenFixture.reads)
        input.text.insert(5, " new")
        assertFalse(send.isEnabled)
        main.idle()
        repeat(4) { drainBackground() }
        assertTrue(visibleText(activity.getString(R.string.phone_unavailable)))
        input.text.insert(9, "er")
        assertTrue(visibleText(activity.getString(R.string.phone_unavailable)))
        repeat(4) { drainBackground() }
        assertFalse(send.isEnabled)
        send.performClick()
        assertEquals(setOf("saved newer draft"), durableEditorTexts())
        PhoneScreenFixture.unavailableReadTargets.clear()
        main.idleFor(Duration.ofSeconds(5))
        repeat(4) { drainBackground() }
        assertEquals(reads + 2, PhoneScreenFixture.reads)
        assertFalse(visibleText(activity.getString(R.string.phone_unavailable)))
        assertTrue(send.isShown && send.isEnabled)
        assertTrue(input.hasFocus())
        assertEquals("saved newer draft", input.text.toString())
        assertEquals(11, input.selectionStart)
        assertEquals(11, input.selectionEnd)
        assertNull(PhoneScreenFixture.prompt)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertTrue(pending.pendingForAdmission().isEmpty())
    }

    @Test
    fun staleOperatorRefreshResumesPollingTheSameSession() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess()
        button(R.string.phone_refresh).performClick()
        runBackground()
        activity.authority.task({ PhoneControlResult.Value(Unit) }) { _, _ -> activity.busy = false }
        repeat(4) { drainBackground() }
        val before = PhoneScreenFixture.reads
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        repeat(4) { drainBackground() }
        assertTrue("lost next refresh", PhoneScreenFixture.reads > before)
    }

    @Test
    fun passiveSessionRefreshKeepsControlsUsableAndDoesNotUndoNavigation() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(PhoneControlSessionSummary("bb".repeat(16), "QA A", "agent", "project", "ready", false, nameTruncated = false))
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess()
        replyInput().setText("saved draft")
        repeat(5) { drainBackground() }
        assertTrue(hasText(R.string.phone_next_draft_saved))
        assertTrue(button(R.string.phone_send).isEnabled)
        assertTrue(button(R.string.phone_sessions).isEnabled)

        // Run the timer, but leave its background read queued until navigation.
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        assertTrue("Send must not flash disabled during passive refresh", button(R.string.phone_send).isEnabled)
        assertTrue("Sessions must remain usable during passive refresh", button(R.string.phone_sessions).isEnabled)
        button(R.string.phone_sessions).performClick()
        repeat(5) { drainBackground() }
        assertTrue(visibleText("QA A"))
        assertEquals("saved draft", PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
            .list(SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")).drafts.single().text)
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun completedPassiveRefreshDoesNotReplaceTheOpenedDraftList() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess()
        replyInput().setText("saved draft")
        repeat(5) { drainBackground() }
        PhoneScreenFixture.revision++
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(2, "assistant", "new update", false))

        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        val work = java.util.concurrent.FutureTask<Unit> { executor.runAll() }
        Thread(work).start()
        work.get(5, java.util.concurrent.TimeUnit.SECONDS)
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_saved).performClick()
        repeat(3) { drainBackground() }
        val row = views(activity.window.decorView).filterIsInstance<PhoneSavedRow>()
            .single { it.contentDescription?.toString().orEmpty().contains(activity.getString(R.string.phone_open_session)) }
        shadowOf(Looper.getMainLooper()).idle()
        assertSame(row, views(activity.window.decorView).filterIsInstance<PhoneSavedRow>()
            .single { it.contentDescription?.toString().orEmpty().contains(activity.getString(R.string.phone_open_session)) })
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("new update") })
    }

    @Test
    fun sendDuringPassiveRefreshUsesTheSavedDraftOnce() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val secret = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        ReflectionHelpers.setField(activity, "pendingActionsStore", PendingPhoneActionStore(activity, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        }))
        openFixtureAccess()
        replyInput().setText("one saved instruction")
        repeat(5) { drainBackground() }

        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        assertTrue(button(R.string.phone_send).isEnabled)
        button(R.string.phone_send).performClick()
        // Deliver the cancelled refresh while Send is still queued, then let its
        // next timer expire before Send completes.
        val cancelledRead = java.util.concurrent.FutureTask<Boolean> { executor.runNext() }
        Thread(cancelledRead).start()
        assertTrue(cancelledRead.get(5, java.util.concurrent.TimeUnit.SECONDS))
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse(button(R.string.phone_send).isEnabled)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        assertFalse(button(R.string.phone_send).isEnabled)
        repeat(5) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals("one saved instruction", PhoneScreenFixture.sentText)
        assertEquals(PhoneControlTarget("aa".repeat(16), "bb".repeat(16)), PhoneScreenFixture.lastTarget)
        PhoneScreenFixture.revision++
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(2, "assistant", "later update", false))
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        repeat(5) { drainBackground() }
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("later update") })
        assertEquals(1, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun historyPagingAndPassiveRefreshKeepOneOrderedSnapshot() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(3, "user", "third", false),
            PhoneControlEntry.Message(4, "assistant", "fourth", false))
        PhoneScreenFixture.older = listOf(PhoneControlEntry.Message(1, "user", "first", false),
            PhoneControlEntry.Message(2, "assistant", "second", false))
        PhoneScreenFixture.nextBefore = 3
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess()
        buttonText("Load older messages").performClick()
        drain()
        val displayed = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }.toList()
        assertTrue(displayed.indexOfFirst { it.contains("first") } < displayed.indexOfFirst { it.contains("second") })
        assertTrue(displayed.indexOfFirst { it.contains("second") } < displayed.indexOfFirst { it.contains("third") })
        assertEquals(Triple(3L, 1L, true), PhoneScreenFixture.readRequests.last())

        val period = requireNotNull(PhoneScreenFixture.lastPeriod)
        val remaining = period.remainingMs(android.os.SystemClock.elapsedRealtime())
        val olderView = views(activity.window.decorView).filterIsInstance<TextView>().single { it.text.toString().contains("second") }
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        drain()
        assertSame(olderView, views(activity.window.decorView).filterIsInstance<TextView>()
            .single { it.text.toString().contains("second") })
        PhoneScreenFixture.revision = 2
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(4, "assistant", "updated fourth", false))
        PhoneScreenFixture.nextBefore = 0
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        drain()
        assertEquals(Triple(0L, 0L, false), PhoneScreenFixture.readRequests.last())
        assertTrue(period.remainingMs(android.os.SystemClock.elapsedRealtime()) <= remaining - 5000)
        val refreshed = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }.toList()
        assertTrue(refreshed.any { it.contains("updated fourth") })
        assertFalse(refreshed.any { it.contains("first") })
        assertTrue(refreshed.any { it.contains("updated") && it.contains("older") })
    }

    @Test
    fun historyShowsSourceGapsFromOlderPages() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(2, "assistant", "recent", false))
        PhoneScreenFixture.older = listOf(PhoneControlEntry.Message(1, "user", "shortened", true))
        PhoneScreenFixture.nextBefore = 2
        PhoneScreenFixture.latestSource = PhoneHistorySource("unverified", "unavailable", "unknown", false, false)
        PhoneScreenFixture.olderSource = PhoneHistorySource("unverified", "unavailable", "present", true, true)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess()
        buttonText("Load older messages").performClick()
        drain()
        val displayed = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }.toList()
        for (id in listOf(R.string.phone_incomplete, R.string.phone_archive_unavailable, R.string.phone_replay_unverified,
            R.string.phone_redacted, R.string.phone_missing, R.string.phone_truncated)) {
            assertTrue(displayed.contains(activity.getString(id)))
        }
    }

    @Test
    fun historyCanLoadPastAnEmptyPage() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(4, "assistant", "recent", false))
        PhoneScreenFixture.nextBefore = 4
        PhoneScreenFixture.olderNextBefore = 3
        PhoneScreenFixture.olderSource = PhoneHistorySource("not_applicable", "unavailable", "unknown", true, false)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess()
        buttonText("Load older messages").performClick()
        drain()
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("recent") })
        PhoneScreenFixture.older = listOf(PhoneControlEntry.Message(2, "user", "earlier", false))
        PhoneScreenFixture.olderNextBefore = 0
        buttonText("Load older messages").performClick()
        drain()
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("earlier") })
        assertEquals(listOf(4L, 3L), PhoneScreenFixture.readRequests.takeLast(2).map { it.first })
    }

    @Test
    fun anOverlappingUpdateRestartsTheSnapshotInsteadOfJoiningDifferentRevisions() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(3, "assistant", "old snapshot", false))
        PhoneScreenFixture.nextBefore = 3
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess()
        PhoneScreenFixture.staleOlder = true
        PhoneScreenFixture.revision = 2
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(4, "assistant", "fresh snapshot", false))
        PhoneScreenFixture.nextBefore = 0
        buttonText("Load older messages").performClick()
        drain()
        drain()
        assertEquals(listOf(Triple(3L, 1L, true), Triple(0L, 0L, false)), PhoneScreenFixture.readRequests.takeLast(2))
        val displayed = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }.toList()
        assertTrue(displayed.any { it.contains("fresh snapshot") })
        assertFalse(displayed.any { it.contains("old snapshot") })
        assertTrue(displayed.any { it.contains("updated") && it.contains("older") })
    }

    @Test
    fun passiveRefreshReconcilesMessagesBetweenTheOldAndNewPages() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(1, "user", "history first", false),
            PhoneControlEntry.Message(2, "assistant", "history second", false))
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess()

        PhoneScreenFixture.revision = 2
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(5, "user", "history fifth", false),
            PhoneControlEntry.Message(6, "assistant", "history sixth", false))
        PhoneScreenFixture.older = listOf(PhoneControlEntry.Message(1, "user", "history first", false),
            PhoneControlEntry.Message(2, "assistant", "history second", false),
            PhoneControlEntry.Message(3, "user", "history third", false),
            PhoneControlEntry.Message(4, "assistant", "history fourth", false))
        PhoneScreenFixture.nextBefore = 5
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        drain()
        val displayed = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }.toList()
        val positions = listOf("first", "second", "third", "fourth", "fifth", "sixth").map { word ->
            displayed.indexOfFirst { it.contains("history $word") }
        }
        assertTrue(positions.toString(), positions.all { it >= 0 } && positions.zipWithNext().all { (a, b) -> a < b })
        assertEquals(listOf(Triple(0L, 0L, false), Triple(5L, 2L, false)), PhoneScreenFixture.readRequests.takeLast(2))
    }

    @Test
    fun revocationDuringRefreshRemovesAllProtectedContent() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(1, "user", "old private text", false))
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess()
        PhoneScreenFixture.revision = 2
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(5, "assistant", "new private text", false))
        PhoneScreenFixture.nextBefore = 5
        PhoneScreenFixture.olderOutcome = PhoneControlOutcome.REVOKED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        drain()
        assertTrue(hasText(R.string.phone_revoked))
        assertFalse(requireNotNull(PhoneScreenFixture.lastPeriod).isActive(android.os.SystemClock.elapsedRealtime()))
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("private text") })
    }

    @Test
    fun destroyingTheActivityFencesACompletedReadBeforeItsUiCallback() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess(act = false)
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(1, "assistant", "late read", false))
        button(R.string.phone_refresh).performClick()
        executor.runAll() // The protected response is queued to the main loop.
        assertEquals(2, PhoneScreenFixture.reads)
        controller.close()
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("late read") })
    }

    @Test
    fun screenLockFencesACompletedReadBeforeItsUiCallback() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess(act = false)
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(1, "assistant", "late read", false))
        button(R.string.phone_refresh).performClick()
        executor.runAll()
        assertEquals(2, PhoneScreenFixture.reads)
        screenOff()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("late read") })
    }

    @Test
    fun pairingChangeFencesACompletedReadBeforeItsUiCallback() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        openFixtureAccess(act = false)
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(1, "assistant", "late read", false))
        button(R.string.phone_refresh).performClick()
        executor.runAll()
        assertEquals(2, PhoneScreenFixture.reads)
        PhoneScreenFixture.pairingBinding = "replacement"
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("late read") })
    }

    @Test
    fun setupRotationRestartAndNetworkLossRecoverOnlyTheSavedRequest() {
        button(R.string.home_setup).performClick()
        shownButtonText("Continue").performClick()
        drainBackground()
        assertTrue(visibleText("0012 3456"))
        PhoneScreenFixture.enrollmentFailure = PhoneControlOutcome.UNAVAILABLE
        val saved = rotateSession(Configuration.ORIENTATION_LANDSCAPE, activity.pendingActionsStore)
        assertFalse(saved.toString().contains("0012"))
        repeat(3) { drainBackground() }
        assertTrue(visibleText("Connection lost"))
        assertFalse(visibleText("0012 3456"))
        controller.close()
        create()
        button(R.string.home_setup).performClick()
        drainBackground()
        assertTrue(visibleText("Connection lost"))
        PhoneScreenFixture.enrollmentFailure = null
        shownButtonText("Try again").performClick()
        repeat(3) { drainBackground() }
        assertTrue(visibleText("Ready"))
        controller.pause().stop().restart().start().resume()
        repeat(3) { drainBackground() }
        assertTrue(visibleText("Ready"))
        assertEquals(1, PhoneScreenFixture.enrollments)
        assertEquals(0, PhoneScreenFixture.sends)
    }

    @Test
    fun setupOnlyNamesReceiverDecisionsAndNeverResubmits() {
        button(R.string.home_setup).performClick()
        shownButtonText("Continue").performClick()
        drainBackground()
        shownButtonText("Codes differ").performClick()
        assertTrue(visibleText("Type refuse on your laptop now."))
        PhoneScreenFixture.enrollmentFailure = PhoneControlOutcome.UNAUTHENTICATED
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(2))
        drainBackground()
        assertTrue(visibleText("Couldn’t confirm access"))
        PhoneScreenFixture.enrollmentFailure = null
        for ((reason, label) in listOf(EnrollmentEnd.EXPIRED to "Time is up",
            EnrollmentEnd.CANCELLED to "Approval cancelled", EnrollmentEnd.REFUSED to "Approval refused")) {
            PhoneScreenFixture.endReason = reason
            controller.pause().stop().restart().start().resume()
            repeat(3) { drainBackground() }
            assertTrue(label, visibleText(label))
            assertFalse(visibleText("0012 3456"))
            assertNull(activity.authority.period)
        }
        assertEquals(1, PhoneScreenFixture.enrollments)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w320dp-h568dp-port-xhdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun setupStepsFitAtLargestTextAndReadDigitsIndividually() {
        controller.close()
        RuntimeEnvironment.setFontScale(2f)
        PhoneScreenFixture.status = PhoneControlStatus.Unpaired
        create()
        val root = activity.findViewById<ViewGroup>(android.R.id.content)
        fun checkStep(step: Int, heading: String, label: String) {
            root.measure(View.MeasureSpec.makeMeasureSpec(root.dp(320), View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(root.dp(512), View.MeasureSpec.EXACTLY))
            root.layout(0, 0, root.measuredWidth, root.measuredHeight)
            assertTrue(visibleText("Step $step of 4"))
            val labels = views(activity.setup.panel).filterIsInstance<TextView>().filter { it.isShown }.toList()
            val title = labels.single { it.createAccessibilityNodeInfo().isHeading }
            assertEquals(heading, title.createAccessibilityNodeInfo().text.toString())
            assertTextContrast(title)
            assertTrue(labels.indexOf(shownText("Step $step of 4")) < labels.indexOf(title))
            val area = views(activity.setup.panel).filterIsInstance<ScrollView>().single()
            if (step != 2) assertFalse("Step $step needs scrolling", area.canScrollVertically(1))
            else {
                val instructions = views(area).filterIsInstance<TextView>().filter { it.isShown }
                    .joinToString(" ") { it.text }
                var last = -1
                for (line in listOf(":LouiselmPhone", "Choose this phone", "Set up access again", "Folders, Agents and Access",
                    "Choose Continue", "Press s")) {
                    val next = instructions.indexOf(line)
                    assertTrue(line, next > last)
                    last = next
                }
                area.fullScroll(View.FOCUS_DOWN)
            }
            val action = views(activity.setup.panel).filterIsInstance<Button>().single { it.isShown }
            assertEquals(label, action.text.toString())
            assertTrue(action.getGlobalVisibleRect(android.graphics.Rect()))
            assertTrue(action.width >= root.dp(48) && action.height >= root.dp(48))
            assertTrue(labels.indexOf(title) < labels.indexOf(action))
            assertTextContrast(action)
            val node = action.createAccessibilityNodeInfo()
            assertTrue(node.isEnabled && node.isFocusable && node.isClickable)
            // The scan button uses buttonGlyph's inline image before its label.
            assertEquals(label, node.text.toString().removePrefix("\uFFFC  "))
        }
        button(R.string.home_setup).performClick()
        checkStep(1, "Pair phone", "Scan QR code")
        PhoneScreenFixture.status = PhoneControlStatus.Disabled
        activity.pairingChanged()
        repeat(3) { drainBackground() }
        checkStep(2, "Start approval", "Continue")
        shownButtonText("Continue").performClick()
        drainBackground()
        checkStep(3, "Compare codes", "Codes differ")
        val digits = shownText("0012 3456")
        assertEquals("0 0 1 2 3 4 5 6", digits.contentDescription)
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(2))
        repeat(2) { drainBackground() }
        checkStep(4, "Ready", "Open Sessions")
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w412dp-h860dp-port-xhdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun settingsGroupsSixNamedRowsAtBothTextSizes() {
        for (scale in listOf(1f, 2f)) {
            controller.close()
            RuntimeEnvironment.setFontScale(scale)
            create()
            openWorkspaceTool("Settings")
            repeat(3) { drainBackground() }
            val labels = listOf("Pairing", "Recording uploads", "Notifications", "Phone access",
                "Action history", "Offline storage")
            val rows = views(activity.setup.panel).filterIsInstance<Button>().filter { it.isShown }.toList()
            assertEquals(labels, rows.map { it.text.toString() })
            for (button in rows) {
                val row = button.parent as View
                assertTrue(row.isFocusable && row.isClickable)
                assertTrue(row.contentDescription.startsWith(button.text))
                assertTrue(row.contentDescription.length > button.text.length + 2)
                assertTrue(button.compoundDrawablesRelative[2] != null)
            }
            activity.savedPicture("settings")
            activity.savedPicture("settings-end", bottom = true)
        }
    }

    @Test
    fun setupStorageShowsTheCurrentLimitAndLinksToSavedCopies() {
        openWorkspaceTool("Settings")
        button(R.string.setup_storage).performClick()
        repeat(3) { drainBackground() }
        assertTrue(visibleText("Storage limit"))
        assertTrue(visibleText("512 MiB"))
        shownButtonText("Saved copies").performClick()
        drainBackground()
        assertTrue(activity.composer.showingSaved)
        assertFalse(activity.showingSettings)
    }

    @Test
    fun setupChecksOnceAtZeroBeforeConcludingTheOfferEnded() {
        PhoneScreenFixture.offerLifetimeMs = 0
        button(R.string.home_setup).performClick()
        shownButtonText("Continue").performClick()
        drainBackground()
        assertFalse(visibleText("0012 3456"))
        assertFalse(visibleText("Time is up"))
        repeat(2) { drainBackground() }
        assertTrue(visibleText("Ready"))
        assertEquals(1, PhoneScreenFixture.enrollments)
        assertEquals(0, PhoneScreenFixture.sends)
    }

    @Test
    fun setupChecksAutomaticallyAndOnlyShowsReadyAfterReadUnlock() {
        button(R.string.home_setup).performClick()
        assertTrue(visibleText("Step 2 of 4"))
        shownButtonText("Continue").performClick()
        drainBackground()
        assertTrue(visibleText("Step 3 of 4"))
        assertTrue(visibleText("0012 3456"))
        assertFalse(visibleText("Check approval"))
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(2))
        drainBackground()
        assertFalse(visibleText("Ready"))
        drainBackground()
        assertTrue(visibleText("Ready"))
        assertEquals(0, PhoneScreenFixture.prompts)
        assertEquals(0, PhoneScreenFixture.sends)
        shownButtonText("Open Sessions").performClick()
        assertFalse(activity.showingSettings)
    }

    @Test
    fun setupBackAndLockRemoveComparisonAndFenceAQueuedDecision() {
        button(R.string.home_setup).performClick()
        shownButtonText("Continue").performClick()
        drainBackground()
        assertTrue(visibleText("0012 3456"))
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(2))
        button(R.string.phone_sessions).performClick()
        drainBackground()
        assertFalse(visibleText("0012 3456"))
        assertNull(activity.authority.period)
        assertTrue(PhoneScreenFixture.status is PhoneControlStatus.Pending)
        button(R.string.home_setup).performClick()
        screenOff()
        drainBackground()
        assertFalse(visibleText("0012 3456"))
        assertFalse(visibleText("Ready"))
    }

    @Test
    fun enrollmentAndActPeriodSurviveAppSwitchScreenOffAndActivityRecreation() {
        openWorkspaceTool(activity.getString(R.string.home_settings))
        assertTrue(button(R.string.phone_enable).isShown)
        button(R.string.phone_enable).performClick()
        shownButtonText("Continue").performClick()
        drain()
        assertTrue(visibleText("0012 3456"))
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(2))
        repeat(3) { drainBackground() }
        shownButtonText("Open Sessions").performClick()
        openFixtureAccess()
        assertTrue(activity.authority.actPeriod != null)
        assertEquals(1, PhoneScreenFixture.sends)
        controller.pause().stop().restart().start().resume()
        repeat(2) { drain() } // Revalidate pairing, then refresh protected content on return.
        assertTrue(activity.authority.actPeriod != null)
        screenOff()
        assertEquals("Reading paused.", activity.statusView.text.toString())
        controller.close()
        shadowOf(RuntimeEnvironment.getApplication().getSystemService(PowerManager::class.java)).turnScreenOn(true)
        create()
        openFixtureAccess(act = false)
        assertTrue(activity.authority.actPeriod != null)
        assertEquals(1, PhoneScreenFixture.prompts)
    }

    @Test
    fun aLostEnrollmentReplyLeavesTheStoredApprovalCheckReachable() {
        PhoneScreenFixture.loseEnrollmentReply = true
        openWorkspaceTool(activity.getString(R.string.home_settings))
        assertTrue(button(R.string.phone_enable).isShown)
        button(R.string.phone_enable).performClick()
        shownButtonText("Continue").performClick()
        drain()
        drain()
        assertFalse(visibleText("0012 3456"))
        repeat(3) { drainBackground() }
        assertTrue(visibleText("Ready"))
    }

    @Test
    fun cancellationAndLateCallbacksCannotSendOrUnlock() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        beginFixtureAct()
        requireNotNull(PhoneScreenFixture.error).invoke(true)
        assertTrue(hasText(R.string.phone_auth_cancelled))
        beginFixtureAct()
        requireNotNull(PhoneScreenFixture.error).invoke(false)
        assertTrue(hasText(R.string.phone_auth_denied))
        beginFixtureAct()
        val late = requireNotNull(PhoneScreenFixture.prompt)
        screenOff()
        late.invoke(null)
        drain()
        assertEquals(0, PhoneScreenFixture.sends)
        assertTrue(activity.authority.actPeriod == null)
    }

    @Test
    fun screenLockStopsAuthenticatedWorkAlreadyQueuedOnTheExecutor() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        beginFixtureAct()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null) // Signing and the unlock POST are queued.
        screenOff()
        drain()
        assertEquals(0, PhoneScreenFixture.sends)
        assertTrue(activity.authority.actPeriod == null)
    }

    @Test
    fun screenLockDiscardsAnUnlockResponseQueuedForTheMainThread() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        beginFixtureAct()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        executor.runAll() // Server replied, but the main-thread delivery has not run.
        assertEquals(1, PhoneScreenFixture.sends)
        screenOff()
        assertTrue(activity.authority.actPeriod == null)
        assertFalse(requireNotNull(PhoneScreenFixture.lastActPeriod).isActive(android.os.SystemClock.elapsedRealtime()))
    }

    @Test
    fun destroyedActivityDiscardsQueuedChallengeResult() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        openFixtureAccess(act = false)
        activity.authority.withAct(requireNotNull(activity.authority.period)) {}
        executor.runAll() // Challenge completed off-main, but its callback is still queued.
        controller.close()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(0, PhoneScreenFixture.prompts)
        assertEquals(0, PhoneScreenFixture.sends)
    }

    @Test
    @Config(sdk = [37])
    fun deniedOrLateNetworkPermissionCannotStartEnrollment() {
        shadowOf(activity).denyPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        openWorkspaceTool(activity.getString(R.string.home_settings))
        assertTrue(button(R.string.phone_enable).isShown)
        button(R.string.phone_enable).performClick()
        shownButtonText("Continue").performClick()
        val request = requireNotNull(shadowOf(activity).lastRequestedPermission)
        assertEquals(listOf(Manifest.permission.ACCESS_LOCAL_NETWORK), request.requestedPermissions.toList())
        activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(-1))
        assertTrue(visibleText("Local network blocked"))
        shownButtonText("Open app settings").performClick()
        val intent = shadowOf(activity).nextStartedActivity
        assertEquals(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS, intent.action)
        assertEquals("package:${activity.packageName}", intent.dataString)
        assertEquals(0, PhoneScreenFixture.enrollments)
        controller.pause().stop().restart().start().resume()
        drainBackground()
        shownButtonText("Continue").performClick()
        val status = shownText("Start approval")
        status.text = "unchanged after destruction"
        val before = status.text.toString()
        controller.close()
        activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(-1))
        assertEquals(before, status.text.toString())
        assertEquals(PhoneControlStatus.Disabled, PhoneScreenFixture.status)
    }
    @Test
    fun selectedDraftRemainsEditableWhenOnlyOnlineAuthorityExpires() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        repeat(4) { drainBackground() }
        openFixtureAccess()
        val input = replyInput()
        input.setText("local text outlives online authority")
        repeat(4) { drainBackground() }
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(6))
        repeat(8) { drainBackground() }
        assertTrue(input.isShown && input.isEnabled)
        assertEquals("local text outlives online authority", input.text.toString())
        assertTrue(button(R.string.phone_send).isEnabled)
        assertTrue(activity.authority.actPeriod == null)
        assertEquals(1, PhoneScreenFixture.prompts)
    }

    @Test
    fun onlineReplyOpensEditorWithoutSeparateLocalUnlocks() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "saved", "mock", "/work", "ready", false, nameTruncated = false),
        )
        controller.close()
        create()
        openFixtureAccess()
        cardViews().single { it.target.subjectId == "01".repeat(16) }.performClick()
        repeat(3) { drainBackground() }
        val input = replyInput()
        assertEquals(View.VISIBLE, input.visibility)
        input.setText("author without a local prompt")
        repeat(2) { drainBackground() }
        assertEquals("author without a local prompt", input.text.toString())
    }


    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w412dp-h912dp-port-night-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun pixelConversationShowsBothSpeakersAndPinsActions() {
        val answer = "First paragraph.\n\n```\n" + "unbroken".repeat(120) + "\n```"
        PhoneScreenFixture.latest = listOf(
            PhoneControlEntry.Message(1, "user", "Which maps?", false),
            PhoneControlEntry.Message(2, "assistant", answer, false),
        )
        PhoneScreenFixture.answerSeq = 2
        openRotationSession()
        val user = shownText("Which maps?")
        assertTrue(user.isTextSelectable && user.background != null)
        assertTextContrast(user)
        assertEquals("You: Which maps?", user.contentDescription)
        val rendered = "First paragraph.\n\n" + "unbroken".repeat(120)
        val message = shownText(rendered)
        assertTrue(message.isTextSelectable)
        assertTextContrast(message)
        assertEquals("Agent: $rendered", message.contentDescription)
        assertTrue(shownText("mock").typeface.isBold)
        val root = activity.findViewById<ViewGroup>(android.R.id.content)
        fun bounds(view: View) = Rect().apply {
            view.getDrawingRect(this)
            root.offsetDescendantRectToMyCoords(view, this)
        }
        fun checkDock(action: Button) {
            root.measure(View.MeasureSpec.makeMeasureSpec(412, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(912, View.MeasureSpec.EXACTLY))
            root.layout(0, 0, 412, 912)
            val button = bounds(action)
            assertTrue(button.height() >= 48 && button.bottom <= 912 && button.top >= bounds(activity.scroll).bottom)
            assertTextContrast(action)
            activity.scroll.scrollTo(0, 2000)
            assertEquals(button, bounds(action))
        }
        val reply = shownButtonText("Reply")
        checkDock(reply)
        assertFalse(visibleText("Add to draft"))
        assertFalse(visibleText("Waiting messages unavailable."))
        assertFalse(visibleText("Desktop archive history is unavailable."))
        assertTrue(bounds(user).right > bounds(user).left + 48)
        assertEquals(bounds(message).right, bounds(user).right)
        reply.performClick()
        checkDock(shownButtonText("Send"))
        assertTextContrast(replyInput())
        assertTrue(visibleText("Add to draft"))
        assertSame(replyInput().parent, shownButtonText("Record voice instruction").parent)
        screenOff()
        assertFalse(visibleText("Selected Session"))
        assertFalse(visibleText("Send"))
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w320dp-h560dp-port-night-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun pixelPermissionKeepsAnswerBelowChoicesAndAboveInsets() {
        RuntimeEnvironment.setFontScale(1.6f)
        PhoneScreenFixture.permission = PhoneCurrentPermission("Rename photos?", listOf("Allow once", "Deny"), false)
        PhoneScreenFixture.sessionStatus = "waiting_permission"
        openRotationSession()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(100))
        val answer = shownButtonText("Answer")
        val choice = shownButtonText("Allow once")
        assertEquals("Offered choice: Allow once", choice.contentDescription)
        assertFalse(visibleText("Reply"))
        assertFalse(views(choice.parent.parent as ViewGroup).any { it is TextView && it.text == "Choose an option to answer." })
        assertTrue(choice.height >= 48 && choice.background != null)
        assertTextContrast(choice)
        assertTrue(answer.top >= 0 && answer.height >= 48)
        assertFalse(answer.isEnabled)
        assertTrue(answer.getGlobalVisibleRect(Rect()))
        assertFalse(views(activity.scroll).contains(answer))
        choice.performClick()
        assertTrue(answer.isEnabled)
        assertTextContrast(answer)
        shownButtonText("Session menu").performClick()
        shownButtonText("Reply").performClick()
        assertFalse(activity.sheetVisible)
        assertTrue(answer.isShown && answer.isEnabled)
        assertTrue(shownButtonText("Send").isShown)
        shownButtonText("Close reply").performClick()
        assertFalse(visibleText("Send"))
        assertTrue(answer.isShown && answer.isEnabled)
        assertFalse(views(activity.scroll).contains(answer))
        assertEquals(0, PhoneScreenFixture.answerCalls)
    }

    @Test
    @Config(sdk = [30])
    @Suppress("DEPRECATION") // Android 30 dispatches Back through Activity.
    fun closingTheReplyKeepsTheDraftAndTheSession() {
        openRotationSession()
        val target = activity.sessionScreen.target
        for (close in listOf<() -> Unit>({ shownButtonText("Close reply").performClick() }, { activity.onBackPressed() })) {
            val input = replyInput()
            if (input.text.isEmpty()) input.setText("keep this")
            assertEquals("keep this", input.text.toString())
            repeat(3) { drainBackground() }
            assertTrue(visibleText("Clear text") && visibleText("Add to draft"))
            close()
            repeat(3) { drainBackground() }
            assertFalse(input.isShown || visibleText("Send") || visibleText("Add to draft") || visibleText("Clear text"))
            assertTrue(shownButtonText("Reply").isShown)
            assertEquals(target, activity.sessionScreen.target)
        }
        assertEquals("keep this", replyInput().text.toString())
        assertEquals(0, PhoneScreenFixture.sendCalls)
        activity.onBackPressed()
        backFromSession()
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w320dp-h560dp-port-night-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun pixelWideHeaderLeavesControlsAndHidesTheAnswerUnderTheMenu() {
        RuntimeEnvironment.setFontScale(1.6f)
        val name = "Wide Session name ".repeat(10)
        PhoneScreenFixture.answerSeq = 1
        showCards(listOf(PhoneControlSessionSummary("11".repeat(16), name, "mock", "/demo", "ready", false, false)))
        card(name).performClick()
        repeat(6) { drainBackground() }
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(120))
        for (id in listOf(R.string.phone_sessions, R.string.phone_session_menu, R.string.phone_refresh, R.string.phone_reply)) {
            val visible = Rect()
            assertTrue(button(id).getGlobalVisibleRect(visible))
            assertTrue(visible.width() >= 48 && visible.height() >= 48)
        }
        assertTrue(shownText(name).width > 0)
        assertTextContrast(shownText(name))
        val answer = drawLiveAnswer()
        button(R.string.phone_session_menu).performClick()
        assertNull(activity.sessionScreen.drawnAnswer())
        finishReceipts()
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
        button(R.string.phone_session_menu).performClick()
        answer.draw(android.graphics.Canvas())
        finishReceipts()
        assertEquals(1, PhoneScreenFixture.receipts.size)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w412dp-h912dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun markdownLiveAndSavedKeepOneSelectableAnswerAndOnlyLiveDrawCanAcknowledge() {
        val raw = "## Maps\n- **Download** the *north trail*\n  - Use `offline` mode\n1. Open [Guide](https://example.org)\n2. Go\n" +
            "| Day | Walk | Distance | Notes |\n| --- | --- | --- | --- |\n| Fri | Bay | 3 km | Flat |\n| Sat | Ridge | 12 km | Follow the blue markers past the old mill. |"
        val rendered = "Maps\n• Download the north trail\n  • Use offline mode\n1. Open Guide (https://example.org)\n2. Go\n" +
            "Day: Fri\nWalk: Bay\nDistance: 3 km\nNotes: Flat\n\nDay: Sat\nWalk: Ridge\nDistance: 12 km\nNotes: Follow the blue markers past the old mill."
        PhoneScreenFixture.latest = listOf(
            PhoneControlEntry.Message(1, "user", "How do I **start**?", false),
            PhoneControlEntry.Message(2, "assistant", raw, false),
        )
        PhoneScreenFixture.answerSeq = 2
        openRotationSession()
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
        fun checkAnswer(): TextView {
            val user = shownText("How do I **start**?")
            assertEquals("You: How do I **start**?", user.contentDescription)
            val message = agentMessage(rendered).single()
            assertTrue(message.isTextSelectable)
            assertTrue(message.text is android.text.Spannable)
            assertEquals("Agent: $rendered", message.createAccessibilityNodeInfo().contentDescription.toString())
            assertTrue(message.urls.isEmpty())
            val labels = visibleLabels(activity.conversation)
            assertTrue(labels.indexOf(user.text.toString()) < labels.indexOf(rendered))
            return message
        }
        val answer = checkAnswer()
        assertNull(activity.sessionScreen.drawnAnswer())
        assertSame(answer, drawLiveAnswer())
        finishReceipts()
        assertSame(activity.sessionScreen.sessionPage, PhoneScreenFixture.receipts.single())
        android.text.Selection.selectAll(answer.text as android.text.Spannable)
        assertTrue(answer.onTextContextMenuItem(android.R.id.copy))
        val clipboard = requireNotNull(activity.getSystemService(ClipboardManager::class.java))
        assertEquals(rendered, clipboard.primaryClip?.getItemAt(0)?.text.toString())

        val key = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
        val copy = activity.offlineStore.readPage(recentCopy().source, 0, key)
        assertEquals(raw, (copy.entries.last() as PhoneControlEntry.Message).text)
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_saved).performClick()
        repeat(4) { drainBackground() }
        activity.savedRows("Offline").single().performClick()
        repeat(4) { drainBackground() }
        assertTrue(activity.offline.showingOffline)
        layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        checkAnswer().draw(android.graphics.Canvas())
        assertNull(activity.sessionScreen.drawnAnswer())
        finishReceipts()
        assertEquals(1, PhoneScreenFixture.receipts.size)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w320dp-h640dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun markdownTableWrapsAtLargestTextWithOneRowOrderedLabel() {
        RuntimeEnvironment.setFontScale(2f)
        val note = "Follow the blue markers past the old mill."
        val raw = "Day | Walk | Distance | Notes\n--- | --- | --- | ---\nFri | Bay | 3 km | Flat\nSat | Ridge | 12 km | $note"
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(1, "assistant", raw, false))
        openRotationSession()
        val scroll = activity.scroll
        scroll.measure(View.MeasureSpec.makeMeasureSpec(320, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(640, View.MeasureSpec.EXACTLY))
        scroll.layout(0, 0, 320, 640)
        val expected = "Day: Fri\nWalk: Bay\nDistance: 3 km\nNotes: Flat\n\nDay: Sat\nWalk: Ridge\nDistance: 12 km\nNotes: $note"
        val answer = agentMessage(expected).single()
        assertEquals("Agent: $expected", answer.createAccessibilityNodeInfo().contentDescription.toString())
        assertTrue(answer.textSize > 18f)
        assertTrue(answer.lineCount > expected.lines().size)
        assertEquals(expected.length, answer.layout.getLineEnd(answer.lineCount - 1))
        for (line in 0 until answer.lineCount) {
            assertEquals(0, answer.layout.getEllipsisCount(line))
            assertTrue(answer.layout.getLineWidth(line) <= answer.width)
        }
    }

    @Test
    fun markdownLeavesToolsAndDraftContextLiteral() {
        val raw = "Keep **this** and `that`"
        PhoneScreenFixture.latest = listOf(
            PhoneControlEntry.Tool(1, "map", "Fetch", "completed", "**literal**", false),
            PhoneControlEntry.Message(2, "assistant", raw, false),
        )
        openRotationSession()
        shownButtonText("1 tool").performClick()
        shownButtonText("✓ Fetch · Completed").performClick()
        assertTrue(visibleLabels(activity.conversation).any { it.contains("**literal**") })
        agentMessage("Keep this and that").single()
        replyInput().setText("review")
        views(activity.conversation).filterIsInstance<Button>()
            .last { it.isShown && it.text.toString() == "Add to draft" }.performClick()
        repeat(3) { drainBackground() }
        button(R.string.phone_send).performClick()
        val review = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(shadowOf(review).message.toString().contains(raw))
        review.dismiss()
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun markdownStreamKeepsScrollAndLargeTextWhileAnUnclosedFenceFinishes() {
        RuntimeEnvironment.setFontScale(1.6f)
        val lines = "Read **both** maps.\n".repeat(40)
        val code = "echo '**unchanged**'"
        val partial = lines + "```\n" + code
        PhoneScreenFixture.sessionStatus = "running"
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(1, "assistant", partial, false))
        openRotationSession()
        val visible = lines.replace("**", "")
        agentMessage(visible + "```\n" + code).single()
        val scroll = layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        scroll.scrollTo(0, 350)
        assertEquals(350, scroll.scrollY)
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(1, "assistant", partial + "\n```", false))
        PhoneScreenFixture.revision++
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        repeat(4) { drainBackground() }
        assertEquals(350, layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT).scrollY)
        val message = agentMessage(visible + code).single()
        assertTrue(message.textSize > 18f)
        assertEquals(message.length(), message.layout.getLineEnd(message.lineCount - 1))
        assertNull(activity.sessionScreen.drawnAnswer())
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun markdownMaximumPageWithDeepUnclosedAndDenseMarkupFallsBackWithoutDroppingText() {
        val patterns = listOf("[", "*a ", "_a **b ", "`", "!", "*a* ", "[a](", "**", "x")
        val entries = (1..50).joinToString(",") { seq ->
            val size = if (seq <= 30) 8192 else 560
            val text = patterns[seq % patterns.size].repeat(size).take(size)
            """{"kind":"message","seq":$seq,"role":"assistant","text":"$text","truncated":false}"""
        }
        val id = "01".repeat(16)
        val json = """{"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":"$id","subject_id":"$id","operation_id":"$id",
            "revision":1,"status":"running","entries":[$entries],"next_before":0,"complete":true,
            "source":{"replay":"not_applicable","archive":"unavailable","redaction":"unknown","missing":false,"truncated":false}}"""
        val bytes = json.padEnd(262_144).toByteArray()
        assertEquals(262_144, bytes.size)
        val page = parsePhoneControlReply(bytes) as PhoneControlReply.SessionPage
        assertEquals(50, page.entries.size)
        val expected = page.entries.map { (it as PhoneControlEntry.Message).text }
        PhoneScreenFixture.latest = page.entries
        openRotationSession()
        button(R.string.phone_earlier).performClick()
        layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        val answers = views(activity.conversation).filterIsInstance<TextView>()
            .filter { it.isShown && it.contentDescription?.startsWith("Agent: ") == true }.toList()
        assertEquals(50, answers.size)
        for ((i, answer) in answers.withIndex()) {
            assertEquals(expected[i], answer.text.toString())
            assertEquals(answer.length(), answer.layout.getLineEnd(answer.lineCount - 1))
        }
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w320dp-h640dp-port-xhdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun deniedAndFailedToolsRemainDistinctAtDoubleTextSize() {
        RuntimeEnvironment.setFontScale(2f)
        val data = requireNotNull(javaClass.getResource("/phone-tool-denied.json")).readText()
        val page = factsPage().put("entries", org.json.JSONArray().put(org.json.JSONObject(data)))
        val denied = (parsePhoneControlReply(page.toString().toByteArray()) as PhoneControlReply.SessionPage).entries.single()
        PhoneScreenFixture.latest = listOf(denied,
            PhoneControlEntry.Tool(2, "f", "Build", "failed", "", false),
            PhoneControlEntry.Tool(3, "c", "Test", "cancelled", "", false),
            PhoneControlEntry.Tool(4, "s", "Read", "completed", "", false))
        openRotationSession()
        val group = shownButtonText("4 tools · 1 failed · 1 denied")
        assertEquals("Show 4 tools · 1 failed · 1 denied", group.contentDescription)
        group.performClick()
        val root = activity.findViewById<ViewGroup>(android.R.id.content)
        root.measure(View.MeasureSpec.makeMeasureSpec(root.dp(320), View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(root.dp(640), View.MeasureSpec.EXACTLY))
        root.layout(0, 0, root.measuredWidth, root.measuredHeight)
        fun checkRow(icon: String, title: String, colour: Int) {
            val row = shownButtonText("$icon $title")
            assertEquals(colour, row.currentTextColor)
            assertEquals("Show $title", row.contentDescription)
            assertEquals(row.length(), row.layout.getLineEnd(row.lineCount - 1))
            assertTrue(row.layout.height <= row.height - row.compoundPaddingTop - row.compoundPaddingBottom)
        }
        checkRow("⊘", "Run command · Denied · Permission rule", CardColour.YELLOW.ink)
        checkRow("✗", "Build · Failed", CardColour.RED.ink)
        checkRow("■", "Test · Cancelled", android.graphics.Color.BLACK or MUTED)
        checkRow("✓", "Read · Completed", CardColour.GREEN.ink)
    }

    @Test
    fun multipleDenialsAreCountedWithoutFailures() {
        PhoneScreenFixture.latest = (1L..2L).map { seq ->
            PhoneControlEntry.Tool(seq, "request-$seq", "Run command", "failed", "", false, "Permission rule")
        }
        openRotationSession()
        assertEquals("Show 2 tools · 2 denied", shownButtonText("2 tools · 2 denied").contentDescription)
    }

    @Test
    fun sharedToolLabelsAreReadableInsideAFailedGroup() {
        val tools = sharedFacts().getJSONObject("tools")
        val statuses = tools.keys().asSequence().toList()
        PhoneScreenFixture.latest = statuses.mapIndexed { index, status ->
            PhoneControlEntry.Tool(index + 1L, status, "Action $index", status, "", false)
        }
        openRotationSession()
        views(activity.conversation).filterIsInstance<Button>().single { it.text.startsWith("6 tools · 1 failed") }.performClick()
        statuses.forEachIndexed { index, status ->
            val title = "Action $index · " + tools.getString(status)
            val symbol = when (status) {
                "failed" -> "✗ "
                "completed" -> "✓ "
                "cancelled" -> "■ "
                else -> ""
            }
            assertEquals("Show $title", shownButtonText(symbol + title).contentDescription)
        }
    }

    @Test
    fun lastExchangeKeepsTheBubbleAboveGroupedTools() {
        PhoneScreenFixture.latest = listOf(
            PhoneControlEntry.Message(1, "user", "Check the trail", false),
            PhoneControlEntry.Tool(2, "one", "Read notes", "completed", "Trail notes", false),
            PhoneControlEntry.Tool(3, "two", "Read map", "failed", "No map", false),
            PhoneControlEntry.Message(4, "assistant", "Trail is open", false),
        )
        openRotationSession()
        assertTrue(shownText("Check the trail").background != null)
        assertFalse(visibleText("No map"))
        assertFalse(visibleText("Thinking"))
        val group = shownButtonText("2 tools · 1 failed")
        assertEquals("Show 2 tools · 1 failed", group.contentDescription)
        group.performClick()
        assertFalse(visibleText("No map"))
        shownButtonText("✗ Read map · Failed").performClick()
        assertTrue(shownText("No map").isTextSelectable)
        group.performClick()
        assertFalse(visibleText("No map"))
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun longExchangeRetainsExpandedRowsWithoutReadingThinking() {
        RuntimeEnvironment.setFontScale(1.5f)
        val output = "Pine Ridge on the north east side\n".repeat(90)
        val thought = "Look at the **map**"
        val answer = "Last answer\n".repeat(100)
        PhoneScreenFixture.latest = buildList {
            add(PhoneControlEntry.Message(1, "user", "Previous", false))
            add(PhoneControlEntry.Message(2, "assistant", "Earlier reply", false))
            add(PhoneControlEntry.Message(3, "user", "Latest question", false))
            repeat(12) {
                add(PhoneControlEntry.Tool(4L + it, "t$it", "Trail $it", "completed", output, false))
            }
            add(PhoneControlEntry.Thinking(16, thought, false))
            add(PhoneControlEntry.Tool(17, "weather", "Forecast", "in_progress", "", false))
            add(PhoneControlEntry.Message(18, "assistant", answer, false))
        }
        val pending = openRotationSession()
        val scroll = layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        val bounds = Rect()
        assertTrue(agentMessage(answer).single().getLocalVisibleRect(bounds) && bounds.top == 0)
        assertFalse(visibleText("Previous"))
        val group = shownButtonText("12 tools")
        val thinking = shownButtonText("Thinking")
        assertTrue(group.height >= 48 && thinking.height >= 48)
        assertTrue(shownButtonText("1 tool · Running · Forecast").isShown)
        assertFalse(visibleText(thought))
        thinking.performClick()
        group.performClick()
        shownButtonText("✓ Trail 0 · Completed").performClick()
        layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        fun top(view: View): Int {
            view.getDrawingRect(bounds)
            scroll.offsetDescendantRectToMyCoords(view, bounds)
            return bounds.top
        }
        val note = shownText(thought)
        assertTrue(top(shownText(output)) < top(note) && top(note) < top(agentMessage(answer).single()))
        scroll.scrollTo(0, top(note) + 4)
        note.draw(android.graphics.Canvas())
        finishReceipts()
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
        assertNull(activity.sessionScreen.drawnAnswer())
        val longer = output.repeat(2)
        PhoneScreenFixture.latest = PhoneScreenFixture.latest.map {
            if (it is PhoneControlEntry.Tool && it.seq == 4L) it.copy(content = longer) else it
        }
        PhoneScreenFixture.revision++
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        repeat(5) { drainBackground() }
        layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        assertTrue(shownText(longer).isShown)
        assertEquals(-4, top(shownText(thought)) - scroll.scrollY)
        val saved = rotateSession(Configuration.ORIENTATION_LANDSCAPE, pending)
        assertNoSavedContent(saved, thought, output)
        repeat(12) { drainBackground() }
        layoutSessionScroll(Configuration.ORIENTATION_LANDSCAPE)
        assertTrue(shownText(longer).isShown && shownText(thought).isShown)
        val rotated = activity.scroll
        val visible = Rect()
        shownText(thought).getDrawingRect(visible)
        rotated.offsetDescendantRectToMyCoords(shownText(thought), visible)
        assertEquals(-4, visible.top - rotated.scrollY)
        replyInput()
        assertEquals(3, views(activity.conversation).filterIsInstance<Button>()
            .count { it.isShown && it.text.toString() == "Add to draft" })
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    fun newestPageShowsPromptOnceAndOnlyDrawingItsAnswerCanAcknowledge() {
        val prompt = PhoneControlEntry.Message(2, "user", "Outside this page", false)
        val thought = "Study route\n".repeat(80)
        val answer = "Pine Ridge\n".repeat(80)
        PhoneScreenFixture.latest = listOf(
            PhoneControlEntry.Thinking(252, thought, false),
            PhoneControlEntry.Message(253, "assistant", answer, false),
        )
        PhoneScreenFixture.nextBefore = 252
        PhoneScreenFixture.exchangeUser = prompt
        PhoneScreenFixture.answerSeq = 253
        openRotationSession()
        val scroll = layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        assertTrue(shownText(prompt.text).background != null)
        assertTrue(visibleText(activity.getString(R.string.phone_exchange_gap)))
        shownButtonText("Thinking").performClick()
        layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        scroll.scrollTo(0, 0)
        controller.windowFocusChanged(true)
        shownText(thought).draw(android.graphics.Canvas())
        finishReceipts()
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
        assertNull(activity.sessionScreen.drawnAnswer())
        shownButtonText("Thinking").performClick()
        layoutSessionScroll(Configuration.ORIENTATION_PORTRAIT)
        drawLiveAnswer()
        finishReceipts()
        assertEquals(1, PhoneScreenFixture.receipts.size)
        PhoneScreenFixture.older = listOf(prompt, PhoneControlEntry.Tool(3, "one", "Read", "completed", "OK", false))
        button(R.string.phone_load_older).performClick()
        repeat(5) { drainBackground() }
        assertTrue(shownText(prompt.text).background != null)
        assertFalse(visibleText(activity.getString(R.string.phone_exchange_gap)))
    }

}

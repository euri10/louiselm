package dev.louiselm.capture

import android.Manifest
import android.app.KeyguardManager
import android.content.Intent
import android.content.DialogInterface
import android.os.CancellationSignal
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.RadioButton
import android.widget.TextView
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.security.Signature
import java.time.Duration
import java.util.concurrent.ExecutorService
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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
import org.robolectric.android.controller.ActivityController
import org.robolectric.android.util.concurrent.PausedExecutorService
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.annotation.LooperMode
import org.robolectric.util.ReflectionHelpers

private object PhoneScreenFixture {
    var grant = PhoneControlGrant("11".repeat(16), 1, "aa".repeat(32), "22".repeat(32), "33".repeat(32))
    val key = phoneControlWorkingKey()
    val offlineMaterial = ByteArray(32) { 7 }
    var status: PhoneControlStatus = PhoneControlStatus.Disabled
    var prompt: ((Signature?) -> Unit)? = null
    var error: ((Boolean) -> Unit)? = null
    var sends = 0
    var prompts = 0
    var offlinePrompts = 0
    var autoOfflineAuthentication = true
    var offlinePrompt: (() -> Unit)? = null
    var loseEnrollmentReply = false
    var lastPeriod: PhoneControlPeriod? = null
    var reads = 0
    var lastTarget: PhoneControlTarget? = null
    val sessionReadTargets = mutableListOf<Triple<PhoneControlTarget, Int, Boolean>>()
    val unavailableReadTargets = mutableSetOf<PhoneControlTarget>()
    var sessionRows = emptyList<PhoneControlSessionSummary>()
    var controllerId = "aa".repeat(16)
    var selectionProjects = emptyList<PhoneSelectionProject>()
    var selectionAgents = emptyList<String>()
    val selectionInteractions = mutableListOf<Boolean>()
    var staleRead = false
    var actionHistoryReads = 0
    var moreActionHistory = false
    var replacementCancellationHistory = false
    val actionHistoryCursors = mutableListOf<String?>()
    var revision = 1L
    var liveSettings = PhoneSessionSettings()
    var latest = listOf<PhoneControlEntry>(PhoneControlEntry.Message(1, "assistant", "private session text", false))
    var currentInteractions: PhoneCurrentInteractions? = null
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
    var pairingBinding: String? = "fixture"
    var preUnlockOffline = true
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
    val evidenceUpdatedAt = mutableMapOf<String, Long>()
    var evidenceReads = 0
    var evidenceReadOnMain = false
    val evidenceOperationIds = mutableListOf<String>()
    val preparedSummary = PhonePreparedSummary("33".repeat(16), "11111111-1111-4111-8111-111111111111", 3)
    val preparedDigest = "sha256:" + "01".repeat(32)
    val preparedDraft = PhonePreparedDraft("codex", listOf(PhonePreparedBead("a", "private prepared instruction"),
        PhonePreparedBead("b", "second"), PhonePreparedBead("c", "third")),
        PhonePreparedExecution("duration", 1_800_000), 6, preparedDigest,
        PhonePreparedBeadScope(preparedDigest, listOf("a", "b", "c"), 3),
        PhonePreparedProvider(preparedDigest, "openai", "https://api.openai.com/v1/responses",
            listOf("127.0.0.1"), listOf("gpt-5.6-luna"), "low", 3),
        PhonePreparedSkillScope(false, emptyList(), false, false), PhonePreparedSkills("off", preparedDigest, null), "denied")
    var preparedReads = 0
    var preparedFailure: PhoneControlOutcome? = null
    val preparedInteractions = mutableListOf<Boolean>()
    val runSummary = PhoneRunSummary("11111111-1111-4111-8111-111111111111", 3, PhoneRunState.COLD_PARKED)
    val runView = PhoneRunView(runSummary, true, PhoneRunLoad.UNSUPPORTED, PhoneRunWork(5, 2, 1, 2), 1, 1234, true, false, 0)
    val runReads = mutableListOf<Triple<String, Long, Boolean>>()
    var runFailure: PhoneControlOutcome? = null
    var runController = PhoneRunController.ABSENT
    var runLiveFailure: PhoneControlOutcome? = null
    val runLiveReads = mutableListOf<Triple<String, Long, Boolean>>()
    val runSessionReads = mutableListOf<PhoneRunSessionTarget>()
    val savedReads = mutableListOf<Triple<String, String, PhoneSavedCursor?>>()
    val attentionDismissals = mutableListOf<Pair<Long, String?>>()
    val attentionRecordedReads = mutableListOf<Long>()
    val attentionSeen = mutableListOf<Pair<Long, List<PhoneRecordedAttention>>>()
    val recordedAttention = PhoneRecordedAttention("11111111-2222-4333-8444-555555555555",
        "8ffc0e0c-2d0b-41c2-acc5-3adb34f2efce", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
        "codex", "02".repeat(32), "The recorded answer.")
    var savedReadOnMain = false
    var savedFailure: PhoneControlOutcome? = null
    var savedState: String? = null
    fun reset() {
        grant = PhoneControlGrant("11".repeat(16), 1, "aa".repeat(32), "22".repeat(32), "33".repeat(32))
        status = PhoneControlStatus.Disabled; prompt = null; error = null; sends = 0; prompts = 0; offlinePrompts = 0
        autoOfflineAuthentication = true; offlinePrompt = null
        loseEnrollmentReply = false; lastPeriod = null; reads = 0; lastTarget = null; sessionRows = emptyList(); staleRead = false; pairingBinding = "fixture"
        sessionReadTargets.clear(); unavailableReadTargets.clear()
        controllerId = "aa".repeat(16)
        selectionProjects = emptyList(); selectionAgents = emptyList()
        selectionInteractions.clear()
        preUnlockOffline = true
        sendCalls = 0; answerCalls = 0; answered = null; reviewedPlan = null; answerOnMain = false; answerOutcome = PhoneControlOutcome.UNAVAILABLE
        sentText = null; sendOutcome = PhoneControlOutcome.UNSUPPORTED; sendFailure = null; evidenceState = null; evidenceReads = 0; evidenceReadOnMain = false
        evidenceOperationIds.clear(); evidenceStates.clear(); evidenceUpdatedAt.clear()
        preparedReads = 0; preparedFailure = null; preparedInteractions.clear(); runReads.clear(); runFailure = null
        runController = PhoneRunController.ABSENT; runLiveFailure = null; runLiveReads.clear(); runSessionReads.clear(); savedReads.clear()
        savedReadOnMain = false; savedFailure = null; savedState = null; attentionDismissals.clear()
        attentionRecordedReads.clear(); attentionSeen.clear()
        actionHistoryReads = 0; moreActionHistory = false; replacementCancellationHistory = false; actionHistoryCursors.clear()
        revision = 1; liveSettings = PhoneSessionSettings(); latest = listOf(PhoneControlEntry.Message(1, "assistant", "private session text", false))
        currentInteractions = null; sessionStatus = "ready"; sessionQueue = null; stopTurnId = null; stoppedTurnId = null; stopCalls = 0; stopOnMain = false; sendSupported = null
        queueCalls = 0; queueRevision = null; queueOnMain = false; queueFailure = null
        replacementCalls = 0; replacementDispatches = 0; replacementText = null; replacementTarget = null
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
        return PhoneControlResult.Value(PhoneControlReply.AttentionDismissed("88".repeat(16), generation + 1, 1))
    }
    @Implementation(methodName = "status")
    internal fun status(): PhoneControlResult<PhoneControlStatus> = PhoneControlResult.Value(PhoneScreenFixture.status)

    @Implementation(methodName = "listRuns")
    internal fun listRuns(period: PhoneControlPeriod, now: Long, after: String?, interaction: Boolean,
        maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.RunPage> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val items = if (after == null) listOf(PhoneScreenFixture.runSummary) else emptyList()
        return PhoneControlResult.Value(PhoneControlReply.RunPage("88".repeat(16), items, items.singleOrNull()?.runId ?: ""))
    }

    @Implementation(methodName = "readRun")
    internal fun readRun(period: PhoneControlPeriod, runId: String, expectedRevision: Long, now: Long,
        interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.RunDetail> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.runReads += Triple(runId, expectedRevision, interaction)
        PhoneScreenFixture.runFailure?.let { return PhoneControlResult.Failure(it) }
        if (runId != PhoneScreenFixture.runSummary.runId) return PhoneControlResult.Failure(PhoneControlOutcome.STALE_SUBJECT)
        return PhoneControlResult.Value(PhoneControlReply.RunDetail("88".repeat(16), PhoneScreenFixture.runView))
    }

    @Implementation(methodName = "readSavedReview")
    internal fun readSavedReview(period: PhoneControlPeriod, runId: String, resultId: String, revision: String?,
        cursor: PhoneSavedCursor?, now: Long, interaction: Boolean,
        maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.SavedReview> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.savedReadOnMain = Looper.myLooper() == Looper.getMainLooper()
        PhoneScreenFixture.savedReads += Triple(runId, resultId, cursor)
        PhoneScreenFixture.savedFailure?.let { return PhoneControlResult.Failure(it) }
        PhoneScreenFixture.savedState?.let { state ->
            val status = org.json.JSONObject().put("v", 1).put("type", "saved_review")
                .put("request_id", "88".repeat(16)).put("run_id", runId)
                .put("result_id", resultId).put("state", state)
            val reply = parsePhoneControlReply(status.toString().toByteArray(Charsets.UTF_8))
            return if (reply is PhoneControlReply.SavedReview) PhoneControlResult.Value(reply)
                else PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED)
        }
        val digest = "sha256:" + "44".repeat(32)
        val page = PhoneSavedReview(runId, resultId, revision ?: "33".repeat(32), "codex", listOf("codex"),
            "/checkout", "a".repeat(40), digest, digest, digest, digest, 1, PhoneSavedVerification.MATCHING,
            PhoneSavedProvenance.UNKNOWN, PhoneSavedFile("src/file", PhoneSavedChange.MODIFIED,
                if (cursor == null) PhoneSavedSide.BEFORE else PhoneSavedSide.AFTER, 0,
                if (cursor == null) "private before" else "private after", false, false),
            if (cursor == null) PhoneSavedCursor(0, PhoneSavedSide.AFTER, 0) else null)
        return PhoneControlResult.Value(PhoneControlReply.SavedReview("88".repeat(16), page))
    }

    @Implementation(methodName = "readRunLive")
    internal fun readRunLive(period: PhoneControlPeriod, runId: String, expectedRevision: Long, now: Long,
        interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.RunLive> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.runLiveReads += Triple(runId, expectedRevision, interaction)
        PhoneScreenFixture.runLiveFailure?.let { return PhoneControlResult.Failure(it) }
        val connected = PhoneScreenFixture.runController == PhoneRunController.CONNECTED
        val live = if (connected) PhoneRunLiveView("aa".repeat(16), "bb".repeat(16), PhoneRunOwnerStatus.ACTIVE,
            PhoneRunPhase.WORKING, 1, 2, "b-1", listOf(PhoneRunLiveSession("cc".repeat(16), "codex", "ready")), false)
            else null
        return PhoneControlResult.Value(PhoneControlReply.RunLive("88".repeat(16), runId, expectedRevision,
            PhoneScreenFixture.runController, live))
    }

    @Implementation(methodName = "listPrepared")
    internal fun listPrepared(period: PhoneControlPeriod, now: Long, after: String?, interaction: Boolean,
        maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.PreparedPage> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.preparedFailure?.let { return PhoneControlResult.Failure(it) }
        PhoneScreenFixture.preparedInteractions += interaction
        val items = if (after == null) listOf(PhoneScreenFixture.preparedSummary) else emptyList()
        return PhoneControlResult.Value(PhoneControlReply.PreparedPage("88".repeat(16), items,
            items.singleOrNull()?.registrationId ?: ""))
    }

    @Implementation(methodName = "readPrepared")
    internal fun readPrepared(period: PhoneControlPeriod, target: PhonePreparedSummary, now: Long,
        interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.PreparedDetail> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.preparedFailure?.let { return PhoneControlResult.Failure(it) }
        PhoneScreenFixture.preparedInteractions += interaction
        PhoneScreenFixture.preparedReads++
        return PhoneControlResult.Value(PhoneControlReply.PreparedDetail("88".repeat(16), target.registrationId,
            target.runId, target.revision, PhoneScreenFixture.preparedDraft))
    }

    @Implementation(methodName = "enroll")
    internal fun enroll(maySend: () -> Boolean): PhoneControlResult<PhoneControlPending> {
        if (!maySend()) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val pending = PhoneControlPending("44".repeat(16), "00123456", "aa".repeat(32), "22".repeat(32), "33".repeat(32))
        PhoneScreenFixture.status = PhoneControlStatus.Pending(pending)
        if (PhoneScreenFixture.loseEnrollmentReply) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        return PhoneControlResult.Value(pending)
    }

    @Implementation(methodName = "checkEnrollment")
    internal fun checkEnrollment(maySend: () -> Boolean): PhoneControlResult<PhoneControlGrant?> {
        if (!maySend()) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        return PhoneControlResult.Value(PhoneScreenFixture.grant)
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
        PhoneScreenFixture.lastPeriod = period
        return PhoneControlResult.Value(period)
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
        return PhoneControlResult.Value(PhoneControlReply.SessionPage(target.controllerId, target.subjectId, "88".repeat(16),
            PhoneScreenFixture.revision, PhoneScreenFixture.sessionStatus, if (before == 0L) PhoneScreenFixture.latest else PhoneScreenFixture.older,
            if (before == 0L) PhoneScreenFixture.nextBefore else PhoneScreenFixture.olderNextBefore, complete, source,
            settings = PhoneScreenFixture.liveSettings, currentInteractions = PhoneScreenFixture.currentInteractions, queue = PhoneScreenFixture.sessionQueue,
            stopTurnId = PhoneScreenFixture.stopTurnId))
    }

    @Implementation(methodName = "readRunSession")
    internal fun readRunSession(period: PhoneControlPeriod, target: PhoneRunSessionTarget, now: Long, before: Long,
        limit: Int, expectedRevision: Long, interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.SessionPage> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.runSessionReads += target
        return readSession(period, target.session, now, before, limit, expectedRevision, interaction, maySend)
    }

    @Implementation(methodName = "listControllers")
    internal fun listControllers(period: PhoneControlPeriod, now: Long, after: String?, limit: Int,
        interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.ControllerList> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        return PhoneControlResult.Value(PhoneControlReply.ControllerList("88".repeat(16), listOf(PhoneScreenFixture.controllerId), ""))
    }

    @Implementation(methodName = "listSessions")
    internal fun listSessions(period: PhoneControlPeriod, now: Long, controllerId: String, after: String?, limit: Int,
        interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.SessionList> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val remaining = PhoneScreenFixture.sessionRows.filter { after == null || it.subjectId > after }
        val rows = remaining.take(limit)
        val next = if (remaining.size > limit) rows.last().subjectId else ""
        return PhoneControlResult.Value(PhoneControlReply.SessionList(controllerId, "88".repeat(16), rows, next))
    }

    @Implementation(methodName = "listSelection")
    internal fun listSelection(period: PhoneControlPeriod, now: Long, controllerId: String, after: String?, limit: Int,
        interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.SelectionList> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.selectionInteractions += interaction
        if (controllerId != PhoneScreenFixture.controllerId) return PhoneControlResult.Failure(PhoneControlOutcome.STALE_SUBJECT)
        val remaining = PhoneScreenFixture.selectionProjects.filter { after == null || it.id > after }
        val rows = remaining.take(limit)
        val next = if (remaining.size > limit) rows.last().id else ""
        return PhoneControlResult.Value(PhoneControlReply.SelectionList(controllerId, "88".repeat(16),
            PhoneScreenFixture.selectionAgents, rows, next, true))
    }

    @Implementation(methodName = "readActionHistoryPage")
    internal fun readActionHistoryPage(period: PhoneControlPeriod, now: Long, after: String?, limit: Int,
        maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.ActionHistoryPage> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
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
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, target.controllerId, target.subjectId, phoneControlSendPayload(text),
            "99".repeat(16), revision, true, 3)
        assertEquals(PendingReservation.NEW, store.reserve(request, draft))
        PhoneScreenFixture.sendCalls++
        PhoneScreenFixture.sentText = text
        return PhoneControlResult.Value(PhoneActionAttempt(store.pending().single(), PhoneScreenFixture.sendOutcome))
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
        maySend: () -> Boolean): PhoneControlResult<PhoneActionAttempt> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        PhoneScreenFixture.queueFailure?.let { return PhoneControlResult.Failure(it) }
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, target.controllerId, target.subjectId, phoneControlQueuePayload(action, entry, position, text),
            "96".repeat(16), revision, true, action)
        assertEquals(PendingReservation.NEW, store.reserve(request))
        PhoneScreenFixture.queueCalls++
        PhoneScreenFixture.queueRevision = revision
        PhoneScreenFixture.queueOnMain = Looper.myLooper() == Looper.getMainLooper()
        return PhoneControlResult.Value(PhoneActionAttempt(store.pending().single(), PhoneControlOutcome.UNAVAILABLE))
    }

    @Implementation(methodName = "stopAndSend")
    internal fun stopAndSend(period: PhoneControlPeriod, target: PhoneControlTarget, revision: Long, turnId: String, text: String,
        store: PendingPhoneActionStore, now: Long, maySend: () -> Boolean): PhoneControlResult<PhoneActionAttempt> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, target.controllerId, target.subjectId, phoneControlReplacementPayload(turnId, text),
            PhoneScreenFixture.replacementOperationId, revision, true, 10)
        assertEquals(PendingReservation.NEW, store.reserve(request))
        PhoneScreenFixture.replacementCalls++
        PhoneScreenFixture.replacementText = text
        val pending = store.pending().single { it.operationId == request.operationId }
        if (PhoneScreenFixture.loseReplacementReply) return PhoneControlResult.Value(PhoneActionAttempt(pending, PhoneControlOutcome.UNAVAILABLE))
        val record = PhoneActionRecord(pending.operationId, pending.receiverIdentity, pending.controllerId, pending.subjectId,
            10, pending.payloadHash, pending.grantId, pending.grantRevision, pending.periodId, pending.expectedRevision, 1, 2,
            PhoneActionState.ACCEPTED, "66".repeat(32), "66".repeat(32), "", "")
        return PhoneControlResult.Value(PhoneActionAttempt(pending, null, record))
    }

    @Implementation(methodName = "dispatchReplacement")
    internal fun dispatchReplacement(period: PhoneControlPeriod, target: PhoneControlTarget, revision: Long, turnId: String,
        entryId: String, originalOperationId: String, store: PendingPhoneActionStore, now: Long,
        maySend: () -> Boolean): PhoneControlResult<PhoneActionAttempt> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, target.controllerId, target.subjectId,
            phoneControlReplacementDispatchPayload(turnId, entryId, originalOperationId), "14".repeat(16), revision, false, 11)
        assertEquals(PendingReservation.NEW, store.reserve(request))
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
        PhoneScreenFixture.evidenceReadOnMain = PhoneScreenFixture.evidenceReadOnMain || Looper.myLooper() == Looper.getMainLooper()
        PhoneScreenFixture.evidenceOperationIds.add(pending.operationId)
        val state = PhoneScreenFixture.evidenceStates[pending.operationId] ?: PhoneScreenFixture.evidenceState
            ?: return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        return PhoneControlResult.Value(PhoneActionRecord(pending.operationId, pending.receiverIdentity, pending.controllerId,
            pending.subjectId, pending.action, pending.payloadHash, pending.grantId, pending.grantRevision, pending.periodId,
            pending.expectedRevision, 1, PhoneScreenFixture.evidenceUpdatedAt[pending.operationId] ?: 2, state,
            if (state in setOf(PhoneActionState.UNKNOWN, PhoneActionState.DETAILS_REMOVED)) "" else "66".repeat(32),
            if (state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.QUEUED, PhoneActionState.DISPATCHED,
                    PhoneActionState.COMPLETED, PhoneActionState.REMOVED)) "66".repeat(32) else "",
            if (state in setOf(PhoneActionState.DISPATCHED, PhoneActionState.COMPLETED)) "66".repeat(32) else "",
            if (state == PhoneActionState.COMPLETED) "66".repeat(32) else ""))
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
        response: JSONObject, store: PendingPhoneActionStore, now: Long, maySend: () -> Boolean): PhoneControlResult<PhoneActionAttempt> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, target.controllerId, target.subjectId, phoneControlInteractionPayload(sequence, response),
            "98".repeat(16), revision, true, 4)
        assertEquals(PendingReservation.NEW, store.reserve(request))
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
        return CancellationSignal()
    }
}

@Implements(PhoneOfflineUnlockStore::class, isInAndroidSdk = false)
class PhoneScreenOfflineUnlockFixture {
    @Implementation(methodName = "prepare")
    internal fun prepare(): PreparedPhoneOfflineUnlock {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES"))
        return PreparedPhoneOfflineUnlock(cipher, true, ByteArray(32))
    }

    @Implementation(methodName = "finish")
    internal fun finish(prepared: PreparedPhoneOfflineUnlock, cipher: Cipher, startedAtMs: Long): PhoneOfflinePeriod {
        check(prepared.operation === cipher)
        return PhoneOfflinePeriod(PhoneScreenFixture.offlineMaterial, startedAtMs)
    }
}

@Implements(PhoneOfflineAuthenticator::class, isInAndroidSdk = false)
class PhoneScreenOfflineAuthenticatorFixture {
    @Implementation(methodName = "start")
    internal fun start(cipher: Cipher, success: (Cipher?) -> Unit, error: (Boolean) -> Unit): CancellationSignal {
        PhoneScreenFixture.offlinePrompts++
        if (PhoneScreenFixture.autoOfflineAuthentication) success(cipher)
        else PhoneScreenFixture.offlinePrompt = { success(cipher) }
        return CancellationSignal()
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30, 34], shadows = [PhoneScreenClientFixture::class, PhoneScreenAuthenticatorFixture::class, PhoneScreenPairingFixture::class,
    PhoneScreenOfflineUnlockFixture::class, PhoneScreenOfflineAuthenticatorFixture::class],
    instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneControlActivityTest {
    private lateinit var controller: ActivityController<PhoneControlActivity>
    private lateinit var activity: PhoneControlActivity
    private lateinit var executor: PausedExecutorService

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
        ReflectionHelpers.getField<ExecutorService>(activity, "networkExecutor").shutdown()
        executor = PausedExecutorService()
        ReflectionHelpers.setField(activity, "networkExecutor", executor)
        controller.setup()
        drain()
        if (PhoneScreenFixture.preUnlockOffline) {
            // The offline-unlock screen has its own lifecycle tests; keep these cases focused on online callbacks.
            ReflectionHelpers.setField(activity, "offlinePeriod", PhoneOfflinePeriod(PhoneScreenFixture.offlineMaterial, SystemClock.elapsedRealtime()))
            if (File(activity.filesDir, "phone-drafts-v1").listFiles()?.none { it.name.endsWith(".draft") } != false) {
                ReflectionHelpers.setField(activity, "draftPeriod", PhoneOfflinePeriod(PhoneScreenFixture.offlineMaterial, SystemClock.elapsedRealtime()))
                ReflectionHelpers.setField(activity, "draftsReady", true)
            }
        }
    }

    @After
    fun close() {
        if (!activity.isDestroyed) controller.close()
        executor.runAll()
        shadowOf(Looper.getMainLooper()).idle()
        executor.shutdownNow()
        PhoneScreenFixture.autoOfflineAuthentication = true
        PhoneScreenFixture.offlinePrompt = null
    }

    private fun drain() { executor.runAll(); shadowOf(Looper.getMainLooper()).idle() }
    private fun runBackground() {
        var failure: Throwable? = null
        val thread = Thread { try { executor.runAll() } catch (error: Throwable) { failure = error } }
        thread.start()
        thread.join()
        failure?.let { throw AssertionError(it) }
    }
    private fun drainBackground() {
        runBackground()
        shadowOf(Looper.getMainLooper()).idle()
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
    private fun openWorkspaceTool(text: String) {
        val tool = buttonText(text)
        if (!tool.isShown) button(R.string.phone_tools_more).performClick()
        assertTrue(tool.isShown)
        tool.performClick()
    }
    private fun hasText(id: Int) = views(activity.window.decorView).filterIsInstance<TextView>()
        .any { it.text.toString() == activity.getString(id) }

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

    @Test
    fun unlockedWorkspaceShowsSessionsBeforeSecondaryTools() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "Aster", "mock", "/demo/notes", "ready", false),
            PhoneControlSessionSummary("02".repeat(16), "Birch", "mock", "/demo/notes", "running", false),
        )
        PhoneScreenFixture.preUnlockOffline = false
        controller.close()
        create()
        assertTrue(button(R.string.phone_offline_unlock).isShown)
        assertTrue(button(R.string.phone_draft_unlock).isShown)
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(12) { drainBackground() }

        val visibleButtons = views(activity.window.decorView).filterIsInstance<Button>().filter { it.isShown }.toList()
        val first = visibleButtons.single { it.text.toString().startsWith("Aster\n") }
        val second = visibleButtons.single { it.text.toString().startsWith("Birch\n") }
        val choices = buttonText("Session choices")
        assertEquals("Aster\nmock · /demo/notes · Ready", first.text.toString())
        assertEquals("Birch\nmock · /demo/notes · Running", second.text.toString())
        assertTrue(second.contentDescription?.toString().orEmpty().contains("aa".repeat(16)))
        assertTrue("Screen readers must identify the exact Session", second.contentDescription?.toString().orEmpty().contains("02".repeat(16)))
        assertTrue("Sessions must come before the chooser", visibleButtons.indexOf(first) < visibleButtons.indexOf(choices))
        assertTrue(visibleButtons.indexOf(second) < visibleButtons.indexOf(choices))
        assertTrue(button(R.string.phone_refresh).isShown)
        assertTrue(button(R.string.phone_lock).isShown)
        assertFalse(button(R.string.phone_offline_unlock).isShown)
        assertFalse(button(R.string.phone_draft_unlock).isShown)
        assertFalse(button(R.string.phone_runs).isShown)
        assertEquals(1, PhoneScreenFixture.prompts)
        assertEquals(0, PhoneScreenFixture.offlinePrompts)

        val more = button(R.string.phone_tools_more)
        assertTrue(more.isShown)
        assertEquals(activity.getString(R.string.phone_tools_show), more.contentDescription)
        assertEquals(activity.getString(R.string.phone_tools_collapsed), more.stateDescription)
        more.performClick()
        assertEquals(activity.getString(R.string.phone_tools_expanded), more.stateDescription)
        assertTrue(button(R.string.phone_offline_unlock).isShown)
        assertTrue(button(R.string.phone_draft_unlock).isShown)
        assertTrue(button(R.string.phone_runs).isShown)
        assertTrue(button(R.string.phone_prepared).isShown)
        assertTrue(button(R.string.phone_action_history).isShown)
        button(R.string.phone_runs).performClick()
        repeat(3) { drainBackground() }
        assertFalse("Opening a tool closes the menu", button(R.string.phone_runs).isShown)
        button(R.string.phone_sessions).performClick()
        repeat(3) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.isShown && it.text.toString().startsWith("Birch\n") }.performClick()
        repeat(3) { drainBackground() }
        assertEquals(PhoneControlTarget("aa".repeat(16), "02".repeat(16)), PhoneScreenFixture.lastTarget)
        assertTrue("The opened Session must show both full IDs", views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.isShown && it.text.toString().contains("aa".repeat(16)) && it.text.toString().contains("02".repeat(16)) })
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w360dp-h640dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun twoSessionsAreVisibleWithoutScrollingInShortViewport() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "Aster", "mock", "/demo/notes", "ready", false),
            PhoneControlSessionSummary("02".repeat(16), "Birch", "mock", "/demo/notes", "running", false),
        )
        PhoneScreenFixture.preUnlockOffline = false
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(12) { drainBackground() }
        val scroll = views(activity.window.decorView).filterIsInstance<android.widget.ScrollView>().single()
        for (name in listOf("Aster", "Birch")) {
            val row = views(scroll).filterIsInstance<Button>().single { it.isShown && it.text.toString().startsWith("$name\n") }
            val bounds = android.graphics.Rect()
            row.getDrawingRect(bounds)
            scroll.offsetDescendantRectToMyCoords(row, bounds)
            assertTrue("$name should be visible without scrolling", bounds.top >= scroll.scrollY && bounds.bottom <= scroll.scrollY + scroll.height)
        }
    }

    @Test
    fun openingWorkspaceToolsDoesNotDismissAnError() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.preparedFailure = PhoneControlOutcome.UNSUPPORTED
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
        openWorkspaceTool("Prepared Runs")
        repeat(3) { drainBackground() }
        assertTrue(hasText(R.string.phone_unsupported))
        button(R.string.phone_tools_more).performClick()
        assertTrue("Opening the menu must not hide the error", hasText(R.string.phone_unsupported))
    }

    @Test
    fun shortenedSessionRowStillWarnsWhenItsSummaryIsIncomplete() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "Aster", "mock", "/demo/notes", "ready", true),
        )
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
        val row = views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.isShown && it.text.toString().startsWith("Aster\n") }
        assertTrue(row.text.toString().contains(activity.getString(R.string.phone_truncated)))
        assertTrue(row.contentDescription?.toString().orEmpty().contains(activity.getString(R.string.phone_truncated)))
    }

    @Test
    fun coldWorkspaceUnlockRequestsOneAuthenticationAndLeavesLocalStoresLocked() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "QA A", "mock", "/work", "ready", false),
        )
        PhoneScreenFixture.preUnlockOffline = false
        controller.close()
        create()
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        assertEquals(1, PhoneScreenFixture.prompts)
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(12) { drainBackground() }
        assertEquals("workspace unlock must not request local-key authentication", 1,
            PhoneScreenFixture.prompts + PhoneScreenFixture.offlinePrompts)
        assertTrue(hasText(R.string.phone_unlocked))
        button(R.string.phone_tools_more).performClick()
        assertTrue(button(R.string.phone_offline_unlock).isShown)
        assertTrue(button(R.string.phone_draft_unlock).isShown)
        assertTrue(button(R.string.phone_refresh).isEnabled)
        views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.isShown && it.text.toString().contains("QA A") }.performClick()
        repeat(3) { drainBackground() }
        assertEquals(target, PhoneScreenFixture.lastTarget)
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        assertEquals(View.GONE, input.visibility)
        assertEquals(draftBytes, draftFile.readBytes().toList())

        PhoneScreenFixture.autoOfflineAuthentication = false
        button(R.string.phone_draft_unlock).performClick()
        drainBackground()
        assertEquals(1, PhoneScreenFixture.offlinePrompts)
        assertEquals(View.GONE, input.visibility)
        requireNotNull(PhoneScreenFixture.offlinePrompt).invoke()
        repeat(5) { drainBackground() }
        assertEquals(View.VISIBLE, input.visibility)
        assertEquals(draft.text, input.text.toString())
        assertTrue(button(R.string.phone_sessions).isEnabled)

        button(R.string.phone_tools_more).performClick()
        assertTrue(button(R.string.phone_offline_unlock).isShown)
        button(R.string.phone_offline_unlock).performClick()
        drainBackground()
        assertEquals(2, PhoneScreenFixture.offlinePrompts)
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.isShown && it.text.toString().contains("existing protected copy") })
        requireNotNull(PhoneScreenFixture.offlinePrompt).invoke()
        repeat(5) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.isShown && it.text.toString().contains("QA A") }.performClick()
        repeat(3) { drainBackground() }
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.isShown && it.text.toString().contains("existing protected copy") })
        assertEquals(draftBytes, draftFile.readBytes().toList())
    }

    @Test
    fun workspaceUnlockKeepsExplicitlyOpenedLocalStoresAvailable() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "QA A", "mock", "/work", "ready", false),
        )
        PhoneScreenFixture.preUnlockOffline = false
        controller.close()
        create()
        button(R.string.phone_offline_unlock).performClick()
        repeat(5) { drainBackground() }
        button(R.string.phone_draft_unlock).performClick()
        repeat(5) { drainBackground() }
        assertEquals(2, PhoneScreenFixture.offlinePrompts)
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.prompts)
        assertEquals(2, PhoneScreenFixture.offlinePrompts)
        button(R.string.phone_tools_more).performClick()
        assertTrue(button(R.string.phone_offline_copies).isShown)
        assertTrue(button(R.string.phone_draft_list).isShown)
        views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.isShown && it.text.toString().contains("QA A") }.performClick()
        repeat(5) { drainBackground() }
        assertEquals(View.VISIBLE, views(activity.window.decorView).filterIsInstance<EditText>().single().visibility)
        val store = PhoneOfflineStore(File(activity.filesDir, "phone-offline-v1"))
        val key = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
        assertEquals("private session text", (store.readPage(store.listAll(key).copies.single().source, 0, key)
            .entries.single() as PhoneControlEntry.Message).text)
    }

    @Test
    fun selectionUsesCurrentOwnerWithoutLiveSessionsAndClearsOnRefreshOrLock() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.selectionProjects = listOf(PhoneSelectionProject("01".repeat(16), "/fixture/project"))
        PhoneScreenFixture.selectionAgents = listOf("mock")
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drainBackground() }
        buttonText("Session choices").performClick()
        repeat(2) { drainBackground() }
        buttonText("Neovim 1").performClick()
        repeat(2) { drainBackground() }
        buttonText("/fixture/project").performClick()
        buttonText("mock").performClick()
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains("/fixture/project") && it.text.toString().contains("mock") })
        assertEquals(0, PhoneScreenFixture.sendCalls)
        PhoneScreenFixture.selectionProjects = emptyList()
        button(R.string.phone_refresh).performClick()
        repeat(2) { drainBackground() }
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains("/fixture/project") })
        PhoneScreenFixture.selectionProjects = listOf(PhoneSelectionProject("01".repeat(16), "/fixture/project"))
        button(R.string.phone_refresh).performClick()
        repeat(2) { drainBackground() }
        buttonText("/fixture/project").performClick()
        buttonText("mock").performClick()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        repeat(2) { drainBackground() }
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains("/fixture/project") && it.text.toString().contains("mock") })
        assertEquals(false, PhoneScreenFixture.selectionInteractions.last())
        PhoneScreenFixture.controllerId = "bb".repeat(16)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        repeat(2) { drainBackground() }
        assertEquals(false, PhoneScreenFixture.selectionInteractions.last())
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drainBackground() }
        val period = requireNotNull(PhoneScreenFixture.lastPeriod)
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, "aa".repeat(16), "bb".repeat(16),
            phoneControlCreatePayload("01".repeat(16), "mock"), "98".repeat(16), 0, true, 51)
        assertEquals(PendingReservation.NEW, store.reserve(request))
        PhoneScreenFixture.evidenceState = PhoneActionState.DETAILS_REMOVED
        controller.close()
        create()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
        buttonText("Session choices").performClick()
        repeat(2) { drainBackground() }
        buttonText("Neovim 1").performClick()
        repeat(2) { drainBackground() }
        buttonText("/fixture/project").performClick()
        buttonText("mock").performClick()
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(10) { drainBackground() }
        assertEquals(listOf("10".repeat(16), "12".repeat(16)), store.pending().map { it.operationId })
    }

    @Test
    fun selectionResponseQueuedBeforeLockCannotRestoreChoices() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.selectionProjects = listOf(PhoneSelectionProject("01".repeat(16), "/fixture/project"))
        PhoneScreenFixture.selectionAgents = listOf("mock")
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drainBackground() }
        buttonText("Session choices").performClick()
        repeat(2) { drainBackground() }
        buttonText("Neovim 1").performClick()
        button(R.string.phone_lock).performClick()
        repeat(2) { drainBackground() }
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains("/fixture/project") })
    }

    @Test
    fun preparedDraftIsExplicitlyOpenedAndClearedOnLock() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drain() }
        openWorkspaceTool("Prepared Runs")
        repeat(2) { drain() }
        assertEquals(0, PhoneScreenFixture.preparedReads)
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.text.toString().contains("private prepared instruction")
        })
        val row = views(activity.window.decorView).filterIsInstance<Button>().single {
            it.text.toString().contains(PhoneScreenFixture.preparedSummary.runId)
        }
        row.performClick()
        repeat(2) { drain() }
        assertEquals(1, PhoneScreenFixture.preparedReads)
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.text.toString().contains("private prepared instruction")
        })
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.text.toString().contains("does not start")
        })
        val displayed = views(activity.window.decorView).filterIsInstance<TextView>().joinToString("\n") { it.text.toString() }
        for (value in listOf("6", PhoneScreenFixture.preparedDigest, "127.0.0.1", "gpt-5.6-luna")) assertTrue(displayed.contains(value))
        assertTrue(displayed.replace(",", "").replace(" ", "").replace("\u00a0", "").contains("1800000"))
        assertEquals(0, PhoneScreenFixture.sendCalls)
        screenOff()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.text.toString().contains("private prepared instruction")
        })
    }

    @Test
    fun preparedResumeRechecksWithoutRenewingAndExpiryClearsContent() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drain() }
        openWorkspaceTool("Prepared Runs")
        repeat(2) { drain() }
        views(activity.window.decorView).filterIsInstance<Button>().single {
            it.text.toString().contains(PhoneScreenFixture.preparedSummary.runId)
        }.performClick()
        repeat(2) { drain() }
        controller.pause()
        controller.resume()
        repeat(5) { drain() }
        assertEquals(false, PhoneScreenFixture.preparedInteractions.last())
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.text.toString().contains("private prepared instruction")
        })
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(5))
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.text.toString().contains("private prepared instruction")
        })
        assertTrue(hasText(R.string.phone_expired))
    }

    @Test
    fun unsupportedPreparedReadsAndLateDetailNeverExposeContent() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drain() }
        PhoneScreenFixture.preparedFailure = PhoneControlOutcome.UNSUPPORTED
        openWorkspaceTool("Prepared Runs")
        repeat(2) { drain() }
        assertTrue(hasText(R.string.phone_unsupported))
        PhoneScreenFixture.preparedFailure = null
        openWorkspaceTool("Prepared Runs")
        repeat(2) { drain() }
        views(activity.window.decorView).filterIsInstance<Button>().single {
            it.text.toString().contains(PhoneScreenFixture.preparedSummary.runId)
        }.performClick()
        screenOff()
        repeat(2) { drain() }
        assertEquals(0, PhoneScreenFixture.preparedReads)
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.text.toString().contains("private prepared instruction")
        })
    }

    @Test
    fun durableRunBrowseDisplaysParkAndBudgetAndClearsOnLock() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drain() }
        openWorkspaceTool("Runs")
        repeat(2) { drain() }
        assertTrue(PhoneScreenFixture.runReads.isEmpty())
        views(activity.window.decorView).filterIsInstance<Button>().single {
            it.text.toString().contains(PhoneScreenFixture.runSummary.runId)
        }.performClick()
        repeat(2) { drain() }
        assertEquals(Triple(PhoneScreenFixture.runSummary.runId, 3L, true), PhoneScreenFixture.runReads.single())
        val displayed = views(activity.window.decorView).filterIsInstance<TextView>().joinToString("\n") { it.text.toString() }
        assertTrue(displayed.contains("Cold Parked"))
        assertTrue(displayed.contains("expired"))
        assertTrue(displayed.contains("No live Run controller"))
        assertTrue(displayed.contains("remaining: 2"))
        assertEquals(View.GONE, button(R.string.phone_send).visibility)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        controller.pause()
        controller.resume()
        repeat(5) { drain() }
        assertEquals(Triple(PhoneScreenFixture.runSummary.runId, 0L, false), PhoneScreenFixture.runReads.last())
        screenOff()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("remaining: 2") })
    }

    @Test
    fun liveRunShowsItsOwnedSessionWithoutRunWritesOrOfflineCopies() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.runController = PhoneRunController.CONNECTED
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drain() }
        openWorkspaceTool("Runs")
        repeat(2) { drain() }
        views(activity.window.decorView).filterIsInstance<Button>().single {
            it.text.toString().contains(PhoneScreenFixture.runSummary.runId)
        }.performClick()
        repeat(3) { drain() }
        assertEquals(Triple(PhoneScreenFixture.runSummary.runId, 3L, false), PhoneScreenFixture.runLiveReads.single())
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("b-1") })
        buttonText("Open linked Session: codex · ready").performClick()
        repeat(3) { drain() }
        assertEquals(PhoneRunSessionTarget(PhoneScreenFixture.runSummary.runId, 3, "bb".repeat(16),
            PhoneControlTarget("aa".repeat(16), "cc".repeat(16))), PhoneScreenFixture.runSessionReads.single())
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("private session text") })
        assertEquals(View.GONE, button(R.string.phone_send).visibility)
        assertEquals(View.GONE, button(R.string.phone_offline_keep).visibility)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        controller.pause()
        controller.resume()
        repeat(5) { drain() }
        assertEquals(2, PhoneScreenFixture.runSessionReads.size)
        assertEquals(PhoneScreenFixture.runSessionReads.first(), PhoneScreenFixture.runSessionReads.last())
        assertEquals(false, PhoneScreenFixture.readRequests.last().third)
        screenOff()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("private session text") })
    }

    @Test
    fun unreachableLiveOwnerKeepsDurableStateButStaleOrUnsupportedDoesNot() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.runLiveFailure = PhoneControlOutcome.UNAVAILABLE
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drain() }
        openWorkspaceTool("Runs")
        repeat(2) { drain() }
        views(activity.window.decorView).filterIsInstance<Button>().single {
            it.text.toString().contains(PhoneScreenFixture.runSummary.runId)
        }.performClick()
        repeat(3) { drain() }
        var text = views(activity.window.decorView).filterIsInstance<TextView>().joinToString("\n") { it.text.toString() }
        assertTrue(text.contains("remaining: 2"))
        assertTrue(text.contains("could not be verified"))
        PhoneScreenFixture.runLiveFailure = PhoneControlOutcome.STALE_SUBJECT
        button(R.string.phone_refresh).performClick()
        repeat(3) { drain() }
        text = views(activity.window.decorView).filterIsInstance<TextView>().joinToString("\n") { it.text.toString() }
        assertFalse(text.contains("remaining: 2"))
        assertTrue(text.contains("Run is unavailable"))
        PhoneScreenFixture.runLiveFailure = PhoneControlOutcome.UNSUPPORTED
        button(R.string.phone_refresh).performClick()
        repeat(3) { drain() }
        assertTrue(hasText(R.string.phone_unsupported))
    }

    @Test
    fun runAttentionOpensTheExactDurableIdentityAfterUnlock() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.ATTENTION, true)
            .putExtra("dev.louiselm.capture.RUN_ID", PhoneScreenFixture.runSummary.runId)
        controller.close()
        create(intent)
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drain() }
        assertEquals(Triple(PhoneScreenFixture.runSummary.runId, 0L, true), PhoneScreenFixture.runReads.single())
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("Cold Parked") })
    }

    @Test
    fun stoppedAttentionIsDismissedOnlyAfterUnlockWithTheExactSnapshot() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val operation = "11111111-2222-4333-8444-555555555555"
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.ATTENTION, true)
            .putExtra(PhoneControlActivity.ATTENTION_DISMISS, "single")
            .putExtra(PhoneControlActivity.ATTENTION_GENERATION, 42L)
            .putExtra(PhoneControlActivity.ATTENTION_OPERATION_ID, operation)
        controller.close()
        create(intent)
        assertTrue(PhoneScreenFixture.attentionDismissals.isEmpty())
        button(R.string.phone_unlock).performClick()
        drain()
        assertTrue(PhoneScreenFixture.attentionDismissals.isEmpty())
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drain() }
        assertEquals(listOf(42L to operation), PhoneScreenFixture.attentionDismissals)
        assertTrue(activity.isFinishing)
    }

    @Test
    fun recordedAttentionIsShownBeforeItsSeenReceipt() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.ATTENTION, true)
            .putExtra("dev.louiselm.capture.ATTENTION_RECORDED", true)
            .putExtra(PhoneControlActivity.ATTENTION_GENERATION, 42L)
        controller.close()
        create(intent)
        assertTrue(PhoneScreenFixture.attentionRecordedReads.isEmpty())
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drain() }
        assertEquals(listOf(42L), PhoneScreenFixture.attentionRecordedReads)
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("The recorded answer.") })
        assertTrue(PhoneScreenFixture.attentionSeen.isEmpty())
        activity.window.decorView.viewTreeObserver.dispatchOnDraw()
        repeat(3) { drain() }
        assertEquals(listOf(42L to listOf(PhoneScreenFixture.recordedAttention)), PhoneScreenFixture.attentionSeen)
    }

    @Test
    fun savedAttentionOpensAndPagesTheExactResultWithoutRunReads() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val run = PhoneScreenFixture.runSummary.runId
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.ATTENTION, true)
            .putExtra("dev.louiselm.capture.RUN_ID", run)
            .putExtra("dev.louiselm.capture.RESULT_ID", "result")
        controller.close()
        create(intent)
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drain() }
        assertEquals(listOf(Triple(run, "result", null)), PhoneScreenFixture.savedReads)
        assertTrue(PhoneScreenFixture.runReads.isEmpty())
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("private before") })
        buttonText("Next page").performClick()
        drainBackground()
        assertEquals(PhoneSavedCursor(0, PhoneSavedSide.AFTER, 0), PhoneScreenFixture.savedReads.last().third)
        assertFalse(PhoneScreenFixture.savedReadOnMain)
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("private after") })
        assertEquals(View.GONE, button(R.string.phone_send).visibility)
        val states = listOf(
            "accepted" to R.string.phone_saved_status_accepted,
            "discarded" to R.string.phone_saved_status_discarded,
            "application_unknown" to R.string.phone_saved_status_unknown,
            "application_completed" to R.string.phone_saved_status_completed,
        )
        for ((state, label) in states) {
            PhoneScreenFixture.savedState = state
            button(R.string.phone_refresh).performClick()
            drainBackground()
            assertTrue(hasText(label))
            assertFalse(views(activity.window.decorView).filterIsInstance<TextView>()
                .any { it.text.toString().contains("private after") })
            assertFalse(views(activity.window.decorView).filterIsInstance<Button>()
                .any { it.text.toString() == activity.getString(R.string.phone_saved_next) })
            assertEquals(0, PhoneScreenFixture.sendCalls)
        }
        PhoneScreenFixture.savedState = null
        PhoneScreenFixture.savedFailure = PhoneControlOutcome.UNAVAILABLE
        button(R.string.phone_refresh).performClick()
        drainBackground()
        assertTrue(hasText(R.string.phone_saved_unavailable))
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("private after") })
        screenOff()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("private after") })
    }

    @Test
    fun staleRunDoesNotShowThePreviousProjectionAndCanRefresh() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drain() }
        openWorkspaceTool("Runs")
        repeat(2) { drain() }
        views(activity.window.decorView).filterIsInstance<Button>().single {
            it.text.toString().contains(PhoneScreenFixture.runSummary.runId)
        }.performClick()
        repeat(2) { drain() }
        PhoneScreenFixture.runFailure = PhoneControlOutcome.STALE_SUBJECT
        button(R.string.phone_refresh).performClick()
        repeat(2) { drain() }
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("remaining: 2") })
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("Run is unavailable") })
        PhoneScreenFixture.runFailure = null
        button(R.string.phone_refresh).performClick()
        repeat(2) { drain() }
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("remaining: 2") })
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        fun choices() = views(activity.window.decorView).filterIsInstance<RadioButton>().filter { it.isShown }.toList()
        val answer = buttonText("Answer")
        assertFalse(answer.isEnabled)
        assertEquals(2, choices().size)
        choices().single { it.text.toString().contains("Blue") }.performClick()
        assertTrue(answer.isEnabled)
        assertEquals(0, PhoneScreenFixture.sendCalls)

        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(3) { drainBackground() }
        assertFalse(buttonText("Answer").isEnabled)
        assertTrue(choices().none { it.isChecked })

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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }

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
                val text = activity.getString(R.string.phone_option, option.label, option.description, option.preview)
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        val choice = views(activity.window.decorView).filterIsInstance<RadioButton>().single { it.isShown }
        assertFalse(choice.isEnabled)
        assertFalse(buttonText("Answer").isEnabled)
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.isShown && it.text.toString().contains("pending Answer identities")
        })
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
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
        val notes = views(activity.window.decorView).filterIsInstance<EditText>().filter {
            it.isShown && it.hint?.toString() == "Other or notes (optional)"
        }.toList()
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        val notes = views(activity.window.decorView).filterIsInstance<EditText>().filter {
            it.isShown && it.hint?.toString() == "Other or notes (optional)"
        }.toList()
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.isShown && it.text.toString().contains(plan.text) })
        val answer = buttonText("Answer")
        assertFalse(answer.isEnabled)
        views(activity.window.decorView).filterIsInstance<RadioButton>().single { it.isShown && it.text.toString() == "Request changes" }.performClick()
        views(activity.window.decorView).filterIsInstance<EditText>().single { it.isShown && it.hint?.toString() == "Feedback (optional)" }
            .setText("Please revise step two")
        assertTrue(answer.isEnabled)
        assertEquals(0, PhoneScreenFixture.answerCalls)
        answer.performClick()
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        buttonText("Stop Session").performClick()
        assertEquals(0, PhoneScreenFixture.stopCalls)
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(4) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.stopCalls)
        assertEquals(PhoneScreenFixture.stopTurnId, PhoneScreenFixture.stoppedTurnId)
        assertFalse(PhoneScreenFixture.stopOnMain)
        assertEquals(9, store.pending().single().action)
        assertFalse(buttonText("Stop Session").isEnabled)
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        val composer = views(activity.window.decorView).filterIsInstance<EditText>().single()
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
        buttonText("Recover queue replacement").performClick()
        val recovered = ShadowAlertDialog.getLatestAlertDialog()
        assertEquals("replacement to recover", views(requireNotNull(recovered.window).decorView)
            .filterIsInstance<EditText>().single().text.toString())
        assertEquals(0, PhoneScreenFixture.queueCalls)
        recovered.getButton(DialogInterface.BUTTON_NEUTRAL).performClick()
        shadowOf(Looper.getMainLooper()).idle()
        button(R.string.phone_lock).performClick()
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        assertFalse(views(activity.window.decorView).filterIsInstance<Button>()
            .any { it.isShown && it.text.toString() == "Recover queue replacement" })
    }

    @Test
    fun uncertainQueueReplacementSurvivesRecreationWithoutReplayOrLosingNewerEdits() {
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        button(R.string.phone_queue_manage).performClick()
        val choices = ShadowAlertDialog.getLatestAlertDialog().listView
        choices.performItemClick(choices.getChildAt(1), 1, choices.getItemIdAtPosition(1))
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        views(requireNotNull(dialog.window).decorView).filterIsInstance<EditText>().single().setText("submitted text")
        dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        shadowOf(Looper.getMainLooper()).idle()
        var failure: Throwable? = null
        val thread = Thread { try { executor.runAll() } catch (error: Throwable) { failure = error } }
        thread.start()
        thread.join()
        failure?.let { throw AssertionError(it) }
        assertEquals(1, PhoneScreenFixture.queueCalls)
        assertEquals(7, store.pending().single().action)
        assertFalse(store.pending().toString().contains("submitted text"))
        assertFalse(button(R.string.phone_queue_manage).isEnabled)
        buttonText("Recover queue replacement").performClick()
        val recovery = ShadowAlertDialog.getLatestAlertDialog()
        views(requireNotNull(recovery.window).decorView).filterIsInstance<EditText>().single().setText("newer edit")

        controller.recreate()
        activity = controller.get()
        val startup = ReflectionHelpers.getField<ExecutorService>(activity, "networkExecutor")
        startup.shutdown()
        assertTrue(startup.awaitTermination(5, TimeUnit.SECONDS))
        executor = PausedExecutorService()
        ReflectionHelpers.setField(activity, "networkExecutor", executor)
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        shadowOf(Looper.getMainLooper()).idle()
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.queueCalls)
        assertFalse(button(R.string.phone_queue_manage).isEnabled)
        buttonText("Recover queue replacement").performClick()
        val reopened = ShadowAlertDialog.getLatestAlertDialog()
        assertEquals("newer edit", views(requireNotNull(reopened.window).decorView)
            .filterIsInstance<EditText>().single().text.toString())
        reopened.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse(views(activity.window.decorView).filterIsInstance<Button>()
            .any { it.isShown && it.text.toString() == "Recover queue replacement" })
        assertEquals(1, PhoneScreenFixture.queueCalls)
        assertEquals(1, store.pending().size)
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(10) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(10) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        assertTrue(hasText(R.string.phone_queue_unavailable))

        val waiting = PhoneQueueEntry("ab".repeat(16), "waiting", false)
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(1, false, false, listOf(waiting), null, null)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(5) { drainBackground() }
        assertTrue(hasText(R.string.phone_queue_heading))
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString() == "Waiting 1: waiting" })
        assertFalse(hasText(R.string.phone_queue_unavailable))

        val replacement = PhoneQueueReplacement(PhoneQueueEntry("cd".repeat(16), "replacement", false),
            "acknowledged", "acknowledged", "ef".repeat(16), "13".repeat(16))
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(2, true, false, listOf(waiting), null, replacement)
        PhoneScreenFixture.revision++
        button(R.string.phone_refresh).performClick()
        repeat(5) { drainBackground() }
        assertTrue(hasText(R.string.phone_queue_heading))
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("replacement") })
        assertFalse(hasText(R.string.phone_queue_unavailable))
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        button(R.string.phone_stop).performClick()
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        input.setText("reviewed replacement")
        repeat(5) { drainBackground() }
        button(R.string.phone_stop_and_send).performClick()
        assertEquals(0, PhoneScreenFixture.replacementCalls)
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(5) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.replacementCalls)
        assertEquals("reviewed replacement", PhoneScreenFixture.replacementText)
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
        assertEquals("reviewed replacement", input.text.toString())
        button(R.string.phone_refresh).performClick()
        repeat(5) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<EditText>().single().setText("Qa stop replacement")
        repeat(5) { drainBackground() }
        button(R.string.phone_stop_and_send).performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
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
        assertTrue(hasText(R.string.phone_queue_paused))
        assertEquals(0, PhoneScreenFixture.replacementDispatches)

        PhoneScreenFixture.sessionQueue = requireNotNull(PhoneScreenFixture.sessionQueue).copy(uncertain = true)
        PhoneScreenFixture.revision++
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(8) { drainBackground() }
        assertTrue(hasText(R.string.phone_replacement_cancel_acknowledged))
        assertEquals(0, PhoneScreenFixture.replacementDispatches)
        PhoneScreenFixture.sessionQueue = requireNotNull(PhoneScreenFixture.sessionQueue).copy(uncertain = false)
        PhoneScreenFixture.revision++
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        repeat(8) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
        assertEquals(target, PhoneScreenFixture.replacementDestination)
        assertEquals(Triple(turn, entry, original), PhoneScreenFixture.replacementTarget)
        assertTrue(hasText(R.string.phone_queue_paused))
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString() == "Waiting 1: qa keep text" })
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(20))
        repeat(8) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.replacementDispatches)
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<EditText>().single().setText("Qa stop replacement")
        repeat(5) { drainBackground() }
        button(R.string.phone_stop_and_send).performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        repeat(5) { drainBackground() }

        PhoneScreenFixture.staleRead = true
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        repeat(5) { drainBackground() }
        assertTrue(hasText(R.string.phone_stale))
        assertEquals(0, PhoneScreenFixture.replacementDispatches)

        PhoneScreenFixture.staleRead = false
        PhoneScreenFixture.controllerId = newTarget.controllerId
        PhoneScreenFixture.sessionRows = listOf(PhoneControlSessionSummary(newTarget.subjectId, "QA Pixel B", "mock", "/work", "ready", false))
        PhoneScreenFixture.sessionStatus = "ready"
        PhoneScreenFixture.stopTurnId = null
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(26, true, false, listOf(waiting), null,
            PhoneQueueReplacement(PhoneQueueEntry("3c95639578d41d7eb18695134e28be85", "Qa stop replacement", false),
                "acknowledged", "acknowledged", turn, original))
        button(R.string.phone_sessions).performClick()
        repeat(5) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.contentDescription?.toString().orEmpty().contains(newTarget.subjectId) }.performClick()
        repeat(8) { drainBackground() }
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(20))
        repeat(8) { drainBackground() }
        assertTrue(PhoneScreenFixture.sessionReadTargets.any { it.first == newTarget })
        assertEquals(0, PhoneScreenFixture.replacementDispatches)
        assertTrue(hasText(R.string.phone_queue_paused))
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        val period = requireNotNull(PhoneScreenFixture.lastPeriod)
        views(activity.window.decorView).filterIsInstance<EditText>().single().setText("pause replacement")
        repeat(5) { drainBackground() }
        assertTrue(button(R.string.phone_stop_and_send).isEnabled)
        button(R.string.phone_stop_and_send).performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        val oldPeriod = requireNotNull(PhoneScreenFixture.lastPeriod)
        views(activity.window.decorView).filterIsInstance<EditText>().single().setText("locked replacement")
        repeat(5) { drainBackground() }
        button(R.string.phone_stop_and_send).performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<EditText>().single().setText("keep this draft")
        repeat(5) { drainBackground() }
        button(R.string.phone_stop_and_send).performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_draft_unlock).performClick()
        repeat(5) { drainBackground() }
        assertEquals(0, PhoneScreenFixture.replacementDispatches)
        assertTrue(button(R.string.phone_stop).isEnabled)
        assertEquals("keep this draft", views(activity.window.decorView).filterIsInstance<EditText>().single().text.toString())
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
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
        PhoneScreenFixture.sessionStatus = "cancelling"
        PhoneScreenFixture.sessionQueue = PhoneSessionQueue(4, true, false,
            listOf(PhoneQueueEntry("ab".repeat(16), "waiting on desktop", false)), null, null)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", disposablePendingStore())
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        input.setText("add after cancellation")
        repeat(5) { drainBackground() }
        assertTrue(button(R.string.phone_send).isEnabled)
        button(R.string.phone_send).performClick()
        repeat(5) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals("add after cancellation", PhoneScreenFixture.sentText)
        assertEquals("add after cancellation", input.text.toString())
        assertTrue(requireNotNull(PhoneScreenFixture.sessionQueue).paused)
        assertEquals("waiting on desktop", requireNotNull(PhoneScreenFixture.sessionQueue).entries.single().text)
        PhoneScreenFixture.evidenceState = PhoneActionState.QUEUED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(5) { drainBackground() }
        assertTrue(button(R.string.phone_send).isEnabled)
    }

    @Test
    fun explicitSendKeepsInputAndRequiresOwnerFenceBeforeRetry() {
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
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drain() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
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
        assertEquals("retain this instruction", input.text.toString())
        assertTrue(input.visibility == View.VISIBLE)
        assertFalse(button(R.string.phone_send).isEnabled)
        assertTrue(hasText(R.string.phone_send_unsupported))
        button(R.string.phone_send).performClick()
        drain()
        assertEquals(1, PhoneScreenFixture.sendCalls)
        PhoneScreenFixture.evidenceState = PhoneActionState.FENCED_NO_EFFECT
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(2) { drain() }
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals("retain this instruction", input.text.toString())
        button(R.string.phone_refresh).performClick()
        repeat(2) { drain() }
        assertTrue(button(R.string.phone_send).isEnabled)
        assertTrue(store.pending().isEmpty())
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
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drain() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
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
    fun expiredSendLocksWorkspaceAndPreservesInput() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        val snapshot = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!snapshot.exists() || snapshot.delete())
        ReflectionHelpers.setField(activity, "pendingActionsStore", PendingPhoneActionStore(activity, { null }))
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drain() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        input.setText("do not lose this")
        repeat(2) { drain() }
        PhoneScreenFixture.sendFailure = PhoneControlOutcome.EXPIRED
        button(R.string.phone_send).performClick()
        drain()
        assertEquals(View.GONE, input.visibility)
        assertEquals("", input.text.toString())
        assertEquals("do not lose this", PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
            .list(SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")).drafts.single().text)
        assertTrue(hasText(R.string.phone_expired))
        assertFalse(requireNotNull(PhoneScreenFixture.lastPeriod).isActive(SystemClock.elapsedRealtime()))
        assertEquals(0, PhoneScreenFixture.sendCalls)
    }

    @Test
    fun detachedDraftNeedsAnExplicitCurrentDestination() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(PhoneControlSessionSummary("bb".repeat(16), "Chosen Session", "agent", "project", "ready", false))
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_draft_unlock).performClick()
        repeat(5) { drainBackground() }
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_draft_list).performClick()
        views(activity.window.decorView).filterIsInstance<Button>().single { it.text.toString().contains("Old Session") }.performClick()
        assertEquals("detached work", views(activity.window.decorView).filterIsInstance<EditText>().single().text.toString())
        assertFalse(button(R.string.phone_send).isEnabled)
        buttonText("Choose destination").performClick()
        repeat(3) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<Button>().single { it.text.toString().contains("Chosen Session") }.performClick()
        repeat(5) { drainBackground() }
        assertEquals("detached work", views(activity.window.decorView).filterIsInstance<EditText>().single().text.toString())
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
        PhoneScreenFixture.sessionRows = listOf(PhoneControlSessionSummary("bb".repeat(16), "Chosen Session", "agent", "project", "ready", false))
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_draft_unlock).performClick()
        repeat(5) { drainBackground() }
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_draft_list).performClick()
        views(activity.window.decorView).filterIsInstance<Button>().single { it.text.toString().contains("Old Session") }.performClick()
        views(activity.window.decorView).filterIsInstance<EditText>().single().setText("edited later")
        repeat(3) { drainBackground() }
        buttonText("Choose destination").performClick()
        repeat(3) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<Button>().single { it.text.toString().contains("Chosen Session") }.performClick()
        repeat(5) { drainBackground() }
        assertFalse(button(R.string.phone_send).isEnabled)
        assertTrue(hasText(R.string.phone_send_unknown))
        assertEquals("edited later", views(activity.window.decorView).filterIsInstance<EditText>().single().text.toString())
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<EditText>().single().setText("private reviewed draft")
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drainBackground() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drainBackground() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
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
            .any { it.text.toString() == "Sent, but the saved draft could not be cleared. LouiseLM will check again." })
        assertEquals("keep while cleanup fails", input.text.toString())
        assertEquals(1, actions.pending().size)
        assertTrue(record.readBytes().contentEquals(byteArrayOf(1, 2, 3)))
        record.writeBytes(original)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(4) { drainBackground() }
        assertEquals("", input.text.toString())
        assertFalse(record.exists())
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drainBackground() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        input.setText("reviewed instruction")
        repeat(2) { drainBackground() }
        button(R.string.phone_send).performClick()
        repeat(3) { drainBackground() }
        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(3) { drainBackground() }
        assertEquals("reviewed instruction", input.text.toString())
        PhoneScreenFixture.evidenceState = PhoneActionState.DISPATCHED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(3) { drainBackground() }
        assertEquals("reviewed instruction", input.text.toString())
        PhoneScreenFixture.evidenceState = PhoneActionState.UNKNOWN
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(3) { drainBackground() }
        assertEquals("reviewed instruction", input.text.toString())
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(5) { drainBackground() }
        assertEquals("", input.text.toString())
        assertTrue(PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1")).list(secret).drafts.isEmpty())
        assertEquals(1, store.pending().size)
        assertTrue(hasText(R.string.phone_action_completed))
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drainBackground() }
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_draft_unlock).performClick()
        repeat(4) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<EditText>().single().setText("reviewed instruction")
        repeat(4) { drainBackground() }
        assertTrue(hasText(R.string.phone_action_completed))
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals(1, PhoneScreenFixture.sendCalls)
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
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
        assertTrue(hasText(R.string.phone_action_completed))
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(6) { drainBackground() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drainBackground() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        input.setText("retain this instruction")
        repeat(2) { drainBackground() }
        button(R.string.phone_send).performClick()
        repeat(3) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        PhoneScreenFixture.evidenceState = PhoneActionState.DETAILS_REMOVED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(5) { drainBackground() }
        assertTrue(hasText(R.string.phone_action_removed))
        assertEquals("retain this instruction", input.text.toString())
        assertFalse(button(R.string.phone_send).isEnabled)
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals(1, store.pending().size)
        assertEquals(1, PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1")).list(secret).drafts.size)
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drainBackground() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        input.setText("deliver once")
        repeat(2) { drainBackground() }
        button(R.string.phone_send).performClick()
        repeat(3) { drainBackground() }
        assertEquals(1, PhoneScreenFixture.sendCalls)
        assertEquals("deliver once", input.text.toString())
        assertFalse(button(R.string.phone_send).isEnabled)
        PhoneScreenFixture.evidenceState = PhoneActionState.ACCEPTED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(4) { drainBackground() }
        assertTrue(hasText(R.string.phone_action_accepted))
        assertFalse(button(R.string.phone_send).isEnabled)
        assertFalse(PhoneScreenFixture.evidenceReadOnMain)
        input.setText("newer instruction")
        repeat(2) { drainBackground() }
        PhoneScreenFixture.evidenceState = PhoneActionState.DISPATCHED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(4) { drainBackground() }
        assertTrue(hasText(R.string.phone_action_dispatched))
        assertEquals("newer instruction", input.text.toString())
        PhoneScreenFixture.evidenceState = PhoneActionState.COMPLETED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        repeat(4) { drainBackground() }
        assertTrue(hasText(R.string.phone_action_completed))
        assertEquals("newer instruction", input.text.toString())
        controller.close()
        create(intent)
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(12) { drainBackground() }
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_draft_unlock).performClick()
        repeat(5) { drainBackground() }
        val reopened = views(activity.window.decorView).filterIsInstance<EditText>().single()
        assertEquals("newer instruction", reopened.text.toString())
        assertTrue(hasText(R.string.phone_action_completed))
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drainBackground() }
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
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(3) { drain() }
        val period = requireNotNull(PhoneScreenFixture.lastPeriod)
        val now = SystemClock.elapsedRealtime()
        val remaining = period.remainingMs(now)
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_action_history).performClick()
        drain()
        assertEquals(1, PhoneScreenFixture.actionHistoryReads)
        assertEquals(remaining, period.remainingMs(now))
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains("12".repeat(16)) && it.text.toString().contains(activity.getString(R.string.phone_action_unknown)) })
        button(R.string.phone_more_actions).performClick()
        drain()
        assertEquals(listOf(null, "12".repeat(16)), PhoneScreenFixture.actionHistoryCursors)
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
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(3) { drain() }
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_action_history).performClick()
        drain()
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains(activity.getString(R.string.phone_replacement_cancel_acknowledged)) })
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains("9a".repeat(16)) })
    }

    @Test
    fun screenLockFencesACompletedActionHistoryRead() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(3) { drain() }
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_action_history).performClick()
        executor.runAll()
        assertEquals(1, PhoneScreenFixture.actionHistoryReads)
        screenOff()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("12".repeat(16)) })
    }

    @Test
    fun browsesSessionsWithoutAttentionAndOpensTheExactIdenticalName() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "same", "mock", "/work", "ready", false),
            PhoneControlSessionSummary("02".repeat(16), "same", "mock", "/work", "running", false),
        )
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(3) { drain() }
        val rows = views(activity.window.decorView).filterIsInstance<Button>()
            .filter { it.text.toString().contains("same") }.toList()
        assertEquals(2, rows.size)
        rows.single { it.contentDescription?.toString().orEmpty().contains("02".repeat(16)) }.performClick()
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
            PhoneControlSessionSummary("01".repeat(16), "same", "mock", "/work", "ready", false),
            PhoneControlSessionSummary("02".repeat(16), "same", "mock", "/work", "ready", false),
        )
        controller.close()
        create()
        fun unlock() {
            button(R.string.phone_unlock).performClick()
            drainBackground()
            requireNotNull(PhoneScreenFixture.prompt).invoke(null)
            repeat(10) { drainBackground() }
            button(R.string.phone_tools_more).performClick()
            if (button(R.string.phone_draft_unlock).isShown) {
                button(R.string.phone_draft_unlock).performClick()
                repeat(5) { drainBackground() }
            } else button(R.string.phone_tools_less).performClick()
        }
        fun open(subject: String) {
            views(activity.window.decorView).filterIsInstance<Button>()
                .single { it.contentDescription?.toString().orEmpty().contains(subject) }.performClick()
            repeat(2) { drainBackground() }
        }
        fun sessions() {
            button(R.string.phone_sessions).performClick()
            repeat(2) { drainBackground() }
        }
        unlock()
        val sameRows = views(activity.window.decorView).filterIsInstance<Button>()
            .filter { it.isShown && it.text.toString().startsWith("same\n") }.toList()
        assertEquals(2, sameRows.size)
        assertEquals(sameRows[0].text.toString(), sameRows[1].text.toString())
        assertTrue(sameRows[0].contentDescription?.toString().orEmpty() != sameRows[1].contentDescription?.toString().orEmpty())
        open("01".repeat(16))
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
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
        button(R.string.phone_lock).performClick()
        assertEquals(View.GONE, input.visibility)
        PhoneScreenFixture.grant = firstGrant.copy(receiverIdentity = "bb".repeat(32))
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        unlock()
        assertEquals("", input.text.toString())
        input.setText("other receiver draft")
        repeat(2) { drainBackground() }
        button(R.string.phone_lock).performClick()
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
            PhoneControlSessionSummary("01".repeat(16), "same", "mock", "/work", "ready", false),
            PhoneControlSessionSummary("02".repeat(16), "same", "mock", "/work", "ready", false),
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drainBackground() }
        fun open(subject: String) {
            views(activity.window.decorView).filterIsInstance<Button>()
                .single { it.contentDescription?.toString().orEmpty().contains(subject) }.performClick()
            repeat(3) { drainBackground() }
        }
        open("01".repeat(16))
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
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
            button(R.string.phone_unlock).performClick()
            drainBackground()
            requireNotNull(PhoneScreenFixture.prompt).invoke(null)
            repeat(10) { drainBackground() }
            button(R.string.phone_tools_more).performClick()
            if (button(R.string.phone_draft_unlock).isShown) {
                button(R.string.phone_draft_unlock).performClick()
                repeat(5) { drainBackground() }
            } else button(R.string.phone_tools_less).performClick()
        }
        unlock()
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        input.setText("keep until this Activity ends")
        button(R.string.phone_refresh).performClick()
        var failure: Throwable? = null
        val thread = Thread { try { executor.runAll() } catch (error: Throwable) { failure = error } }
        thread.start()
        thread.join()
        failure?.let { throw AssertionError(it) }
        assertTrue(PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
            .list(SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")).drafts.any { it.text == "keep until this Activity ends" })
        button(R.string.phone_lock).performClick()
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
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(4) { drain() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        var opened = false
        fun select(index: Int) {
            PhoneScreenFixture.sessionRows = listOf(
                PhoneControlSessionSummary("%032x".format(index), "same", "mock", "/work", "ready", false),
            )
            if (opened) button(R.string.phone_sessions).performClick() else button(R.string.phone_refresh).performClick()
            repeat(2) { drain() }
            views(activity.window.decorView).filterIsInstance<Button>()
                .single { it.contentDescription?.toString().orEmpty().contains("%032x".format(index)) }.performClick()
            repeat(2) { drain() }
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
            PhoneControlSessionSummary("01".repeat(16), "stale row", "mock", "/work", "ready", false),
        )
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(3) { drain() }
        PhoneScreenFixture.staleRead = true
        views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.text.toString().contains("stale row") }.performClick()
        drain()
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.text.toString() == "This Session is unavailable. Refresh Sessions or the Attention inbox."
        })
    }

    @Test
    fun emptyAndLargeListsStayBoundedAndPageWithoutLosingIdentity() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(3) { drain() }
        assertTrue(hasText(R.string.phone_no_sessions))
        PhoneScreenFixture.sessionRows = (1..52).map {
            PhoneControlSessionSummary("%032x".format(it), "same", "mock", "/work", "ready", false)
        }
        button(R.string.phone_refresh).performClick()
        drain()
        assertEquals(50, views(activity.window.decorView).filterIsInstance<Button>().count { it.text.toString().contains("same") })
        button(R.string.phone_more_sessions).performClick()
        drain()
        val rows = views(activity.window.decorView).filterIsInstance<Button>().filter { it.text.toString().contains("same") }.toList()
        assertEquals(2, rows.size)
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
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        drain()
        drain()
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
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(8) { drain() }
        val store = PhoneOfflineStore(File(activity.filesDir, "phone-offline-v1"))
        val key = SecretKeySpec(PhoneScreenFixture.offlineMaterial, "AES")
        val saved = store.list(PhoneScreenFixture.grant.receiverIdentity, key).copies.single()
        assertEquals(PhoneControlTarget("aa".repeat(16), "bb".repeat(16)), saved.source.target)
        assertEquals("private session text", (store.readPage(saved.source, 0, key).entries.single() as PhoneControlEntry.Message).text)
    }

    @Test
    fun unlockedWorkspaceRefreshesPinsWithoutExtendingEitherPeriod() {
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
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(3) { drain() }
        val online = requireNotNull(PhoneScreenFixture.lastPeriod)
        val local = ReflectionHelpers.getField<PhoneOfflinePeriod>(activity, "offlinePeriod")
        val onlineBefore = online.remainingMs(SystemClock.elapsedRealtime())
        val localBefore = local.remainingMs(SystemClock.elapsedRealtime())
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(11))
        repeat(3) { drain() }
        val refreshed = store.list(source.receiver, key).copies.single()
        assertEquals(1, refreshed.openedAtMs)
        assertTrue(refreshed.refreshedAtMs > 1)
        assertEquals(Triple(0L, 0L, false), PhoneScreenFixture.readRequests.last())
        assertTrue(online.remainingMs(SystemClock.elapsedRealtime()) <= onlineBefore - 10_000)
        assertTrue(local.remainingMs(SystemClock.elapsedRealtime()) <= localBefore - 10_000)
        assertEquals("private session text", (store.readPage(source, 0, key).entries.single() as PhoneControlEntry.Message).text)
        PhoneScreenFixture.staleRead = true
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(11))
        repeat(3) { drain() }
        assertTrue(store.list(source.receiver, key).copies.single().refreshFailed)
        assertEquals("private session text", (store.readPage(source, 0, key).entries.single() as PhoneControlEntry.Message).text)
    }

    @Test
    fun passiveSessionRefreshKeepsControlsUsableAndDoesNotUndoNavigation() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(PhoneControlSessionSummary("bb".repeat(16), "QA A", "agent", "project", "ready", false))
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<EditText>().single().setText("saved draft")
        repeat(5) { drainBackground() }
        assertTrue(hasText(R.string.phone_draft_saved))
        assertTrue(button(R.string.phone_send).isEnabled)
        assertTrue(button(R.string.phone_sessions).isEnabled)

        // Run the timer, but leave its background read queued until navigation.
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        assertTrue("Send must not flash disabled during passive refresh", button(R.string.phone_send).isEnabled)
        assertTrue("Sessions must remain usable during passive refresh", button(R.string.phone_sessions).isEnabled)
        button(R.string.phone_sessions).performClick()
        repeat(5) { drainBackground() }
        assertTrue(views(activity.window.decorView).filterIsInstance<Button>().any { it.text.toString().contains("QA A") })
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<EditText>().single().setText("saved draft")
        repeat(5) { drainBackground() }
        PhoneScreenFixture.revision++
        PhoneScreenFixture.latest = listOf(PhoneControlEntry.Message(2, "assistant", "new update", false))

        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        val work = java.util.concurrent.FutureTask<Unit> { executor.runAll() }
        Thread(work).start()
        work.get(5, java.util.concurrent.TimeUnit.SECONDS)
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_draft_list).performClick()
        val row = views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.text.toString().contains(activity.getString(R.string.phone_open_session)) }
        shadowOf(Looper.getMainLooper()).idle()
        assertSame(row, views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.text.toString().contains(activity.getString(R.string.phone_open_session)) })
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
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(5) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<EditText>().single().setText("one saved instruction")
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
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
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
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        drain()
        drain()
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
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        drain()
        drain()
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
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        drain()
        drain()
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
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        drain()
        drain()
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
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        drain()
        drain()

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
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        drain()
        drain()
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
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        drain() // The unlock callback schedules the read on the executor.
        executor.runAll() // The protected response is queued to the main loop.
        assertEquals(1, PhoneScreenFixture.reads)
        controller.close()
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("private session text") })
    }

    @Test
    fun screenLockFencesACompletedReadBeforeItsUiCallback() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        drain()
        executor.runAll()
        assertEquals(1, PhoneScreenFixture.reads)
        screenOff()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("private session text") })
    }

    @Test
    fun pairingChangeFencesACompletedReadBeforeItsUiCallback() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        val intent = Intent(activity, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller.close()
        create(intent)
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        drain()
        executor.runAll()
        assertEquals(1, PhoneScreenFixture.reads)
        PhoneScreenFixture.pairingBinding = "replacement"
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains("private session text") })
    }

    @Test
    fun enrollmentAndUnlockSurviveAppSwitchButNotScreenLockOrRecreation() {
        button(R.string.phone_enable).performClick()
        drain()
        val labels = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }.toList()
        assertTrue(labels.toString(), labels.any { it.contains("00123456") })
        button(R.string.phone_check).performClick()
        drain()
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(2) { drain() } // Unlock, then load the newly available Session list.
        assertTrue(hasText(R.string.phone_unlocked))
        assertEquals(1, PhoneScreenFixture.sends)
        controller.pause().stop().restart().start().resume()
        repeat(2) { drain() } // Revalidate pairing, then refresh protected content on return.
        assertTrue(hasText(R.string.phone_unlocked))
        screenOff()
        assertTrue(hasText(R.string.phone_locked))
        controller.close()
        shadowOf(RuntimeEnvironment.getApplication().getSystemService(PowerManager::class.java)).turnScreenOn(true)
        create()
        assertFalse(hasText(R.string.phone_unlocked))
    }

    @Test
    fun aLostEnrollmentReplyLeavesTheStoredApprovalCheckReachable() {
        PhoneScreenFixture.loseEnrollmentReply = true
        button(R.string.phone_enable).performClick()
        drain()
        drain()
        assertTrue(button(R.string.phone_check).isEnabled)
        assertEquals(View.VISIBLE, button(R.string.phone_check).visibility)
        assertTrue(hasText(R.string.phone_unavailable))
    }

    @Test
    fun cancellationAndLateCallbacksCannotSendOrUnlock() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.error).invoke(true)
        assertTrue(hasText(R.string.phone_auth_cancelled))
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.error).invoke(false)
        assertTrue(hasText(R.string.phone_auth_denied))
        button(R.string.phone_unlock).performClick()
        drain()
        val late = requireNotNull(PhoneScreenFixture.prompt)
        screenOff()
        late.invoke(null)
        drain()
        assertEquals(0, PhoneScreenFixture.sends)
        assertFalse(hasText(R.string.phone_unlocked))
    }

    @Test
    fun screenLockStopsAuthenticatedWorkAlreadyQueuedOnTheExecutor() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null) // Signing and the unlock POST are queued.
        screenOff()
        drain()
        assertEquals(0, PhoneScreenFixture.sends)
        assertFalse(hasText(R.string.phone_unlocked))
    }

    @Test
    fun screenLockDiscardsAnUnlockResponseQueuedForTheMainThread() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drain()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        executor.runAll() // Server replied, but the main-thread delivery has not run.
        assertEquals(1, PhoneScreenFixture.sends)
        screenOff()
        assertFalse(hasText(R.string.phone_unlocked))
        assertFalse(requireNotNull(PhoneScreenFixture.lastPeriod).isActive(android.os.SystemClock.elapsedRealtime()))
    }

    @Test
    fun destroyedActivityDiscardsQueuedChallengeResult() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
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
        button(R.string.phone_enable).performClick()
        val request = requireNotNull(shadowOf(activity).lastRequestedPermission)
        assertEquals(listOf(Manifest.permission.ACCESS_LOCAL_NETWORK), request.requestedPermissions.toList())
        activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(-1))
        assertTrue(hasText(R.string.local_network_denied))
        button(R.string.phone_enable).performClick()
        val status = views(activity.window.decorView).filterIsInstance<TextView>()
            .single { it.text.toString() == activity.getString(R.string.local_network_denied) }
        status.text = "unchanged after destruction"
        val before = status.text.toString()
        controller.close()
        activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(-1))
        assertEquals(before, status.text.toString())
        assertEquals(PhoneControlStatus.Disabled, PhoneScreenFixture.status)
    }
    @Test
    fun onlineBrowseOpensEditorAfterSeparateLocalUnlocks() {
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.sessionRows = listOf(
            PhoneControlSessionSummary("01".repeat(16), "saved", "mock", "/work", "ready", false),
        )
        PhoneScreenFixture.preUnlockOffline = false
        controller.close()
        create()
        button(R.string.phone_unlock).performClick()
        drainBackground()
        requireNotNull(PhoneScreenFixture.prompt).invoke(null)
        repeat(12) { drainBackground() }
        views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.contentDescription?.toString().orEmpty().contains("01".repeat(16)) }.performClick()
        repeat(3) { drainBackground() }
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_draft_unlock).performClick()
        repeat(5) { drainBackground() }
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        assertEquals(View.VISIBLE, input.visibility)
        input.setText("author after local unlock")
        repeat(2) { drainBackground() }
        assertEquals("author after local unlock", input.text.toString())
    }

}

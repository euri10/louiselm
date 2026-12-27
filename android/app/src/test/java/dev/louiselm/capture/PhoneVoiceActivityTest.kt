package dev.louiselm.capture

import android.Manifest
import android.app.KeyguardManager
import android.content.Intent
import android.content.DialogInterface
import android.os.CancellationSignal
import android.os.Looper
import android.os.PowerManager
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.Button
import android.widget.EditText
import android.widget.TextView
import java.io.File
import java.io.RandomAccessFile
import java.security.Signature
import java.text.DateFormat
import java.time.Duration
import java.util.Date
import java.util.concurrent.AbstractExecutorService
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.ExecutorService
import java.util.concurrent.TimeUnit
import javax.crypto.spec.SecretKeySpec
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.android.controller.ActivityController
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.annotation.LooperMode
import org.robolectric.util.ReflectionHelpers
import org.robolectric.shadows.ShadowMediaPlayer
import org.robolectric.shadows.ShadowAlertDialog
import org.robolectric.shadows.util.DataSource

private object VoiceScreenFixture {
    val grant = PhoneControlGrant("11".repeat(16), 1, "aa".repeat(32), "22".repeat(32), "33".repeat(32), TEST_PHONE_READ_KEY_HASH)
    val target = PhoneControlTarget("44".repeat(16), "55".repeat(16))
    var browsedTarget = target
    val working = phoneControlWorkingKey()
    val material = ByteArray(32) { 7 }
    var sends = 0
    var authentications = 0
    var archive: PhoneVoiceTranscript? = null
    var nextArchivePage: PhoneVoicePage? = null
    var archivePageFailure: PhoneControlOutcome? = null
    var historyFailure: PhoneControlOutcome? = null
    var refusal = PhoneControlOutcome.UNAVAILABLE
    var history = emptyList<PhoneVoiceRow>()
    var voiceAccepted = false
    var voiceSubmissions = 0
    var voiceCancellations = 0
    var voiceRetries = 0
    var workingTurn: String? = null
    var sessionReads = 0
    var messages = emptyList<PhoneControlEntry.Message>()
    var backgroundReads = 0
}

@Implements(PhoneVoiceJobClient::class, isInAndroidSdk = false)
class VoiceScreenJobClient {
    @Implementation(methodName = "submit")
    internal fun submit(period: PhoneControlPeriod, record: PhoneVoiceRecord, maySend: () -> Boolean): PhoneControlResult<String> {
        VoiceScreenFixture.voiceSubmissions++
        if (record.source.receiver != period.grant.receiverIdentity) return PhoneControlResult.Failure(PhoneControlOutcome.REVOKED)
        return if (VoiceScreenFixture.voiceAccepted && maySend()) PhoneControlResult.Value("pending")
            else PhoneControlResult.Failure(VoiceScreenFixture.refusal)
    }

    @Implementation(methodName = "cancel")
    internal fun cancel(period: PhoneControlPeriod, record: PhoneVoiceRecord, maySend: () -> Boolean): PhoneControlResult<String> {
        VoiceScreenFixture.voiceCancellations++
        return if (VoiceScreenFixture.voiceAccepted && maySend()) PhoneControlResult.Value("cancelled")
            else PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
    }

    @Implementation(methodName = "retry")
    internal fun retry(period: PhoneControlPeriod, record: PhoneVoiceRecord, maySend: () -> Boolean): PhoneControlResult<String> {
        VoiceScreenFixture.voiceRetries++
        return if (VoiceScreenFixture.voiceAccepted && maySend()) PhoneControlResult.Value("pending")
            else PhoneControlResult.Failure(VoiceScreenFixture.refusal)
    }
}

@Implements(PhoneControlClient::class, isInAndroidSdk = false)
class VoiceScreenClient {
    @Implementation(methodName = "voiceHistory")
    internal fun voiceHistory(period: PhoneControlPeriod, now: Long, after: String?, interaction: Boolean,
        maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.VoiceHistory> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        VoiceScreenFixture.historyFailure?.let { return PhoneControlResult.Failure(it) }
        val rows = VoiceScreenFixture.history + listOfNotNull(VoiceScreenFixture.archive?.row)
        val page = rows.filter { after == null || it.id > after }.sortedBy { it.id }
        return PhoneControlResult.Value(PhoneControlReply.VoiceHistory("99".repeat(16), page.take(20),
            if (page.size > 20) page[19].id else ""))
    }

    @Implementation(methodName = "voiceResult")
    internal fun voiceResult(period: PhoneControlPeriod, row: PhoneVoiceRow, now: Long, interaction: Boolean,
        maySend: () -> Boolean): PhoneControlResult<PhoneVoiceTranscript> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        if (!interaction) VoiceScreenFixture.backgroundReads++
        return VoiceScreenFixture.archive?.takeIf { it.row.id == row.id && it.row.target == row.target }?.let { PhoneControlResult.Value(it) }
            ?: PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
    }

    @Implementation(methodName = "voiceResultPage")
    internal fun voiceResultPage(period: PhoneControlPeriod, transcript: PhoneVoiceTranscript, offset: Int, now: Long,
        maySend: () -> Boolean): PhoneControlResult<PhoneVoicePage> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        VoiceScreenFixture.archivePageFailure?.let { return PhoneControlResult.Failure(it) }
        return VoiceScreenFixture.nextArchivePage?.takeIf { it.offset == offset }?.let { PhoneControlResult.Value(it) }
            ?: PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
    }

    @Implementation(methodName = "status")
    internal fun status(): PhoneControlResult<PhoneControlStatus> = PhoneControlResult.Value(PhoneControlStatus.Granted(VoiceScreenFixture.grant))

    @Implementation(methodName = "openRead")
    internal fun openRead(maySend: () -> Boolean): PhoneControlResult<PhoneControlPeriod> =
        if (!maySend()) PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        else PhoneControlResult.Value(PhoneControlPeriod(VoiceScreenFixture.grant, "67".repeat(16),
            phoneControlWorkingKey().private, android.os.SystemClock.elapsedRealtime(), false, readOnly = true))

    @Implementation(methodName = "prepareUnlock")
    internal fun prepareUnlock(maySend: () -> Boolean): PhoneControlResult<PreparedPhoneControlUnlock> {
        if (!maySend()) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val grant = VoiceScreenFixture.grant
        val proof = PhoneControlProof(grant.grantId, 1, grant.keyHash, grant.receiverIdentity, "66".repeat(16), "77".repeat(32),
            phoneControlHex(phoneControlPublicKey(VoiceScreenFixture.working.public)))
        val signature = Signature.getInstance("SHA256withECDSA").apply { initSign(VoiceScreenFixture.working.private) }
        return PhoneControlResult.Value(PreparedPhoneControlUnlock(grant, proof, VoiceScreenFixture.working, signature))
    }

    @Implementation(methodName = "finishUnlock")
    internal fun finishUnlock(prepared: PreparedPhoneControlUnlock, signature: ByteArray, startedAtMs: Long,
        maySend: () -> Boolean): PhoneControlResult<PhoneControlPeriod> {
        if (!maySend()) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val privateKey = prepared.takeWorkingKey() ?: return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        return PhoneControlResult.Value(PhoneControlPeriod(prepared.grant, "88".repeat(16), privateKey, startedAtMs))
    }

    @Implementation(methodName = "readSession")
    internal fun readSession(period: PhoneControlPeriod, target: PhoneControlTarget, now: Long, before: Long,
        limit: Int, expectedRevision: Long, interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.SessionPage> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        VoiceScreenFixture.sessionReads++
        val messages = VoiceScreenFixture.messages
        return PhoneControlResult.Value(PhoneControlReply.SessionPage(target.controllerId, target.subjectId, "99".repeat(16), 1L + messages.size,
            if (VoiceScreenFixture.workingTurn == null) "ready" else "running", messages, 0, true,
            PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false),
            stopTurnId = VoiceScreenFixture.workingTurn, operateSessions = true))
    }

    @Implementation(methodName = "listControllers")
    internal fun listControllers(period: PhoneControlPeriod, now: Long, after: String?, limit: Int,
        interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.ControllerList> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        return PhoneControlResult.Value(PhoneControlReply.ControllerList("99".repeat(16), listOf(VoiceScreenFixture.browsedTarget.controllerId), "", PhoneEditorState.RUNNING, "ab".repeat(16)))
    }

    @Implementation(methodName = "listSessions")
    internal fun listSessions(period: PhoneControlPeriod, now: Long, controllerId: String, after: String?, limit: Int,
        interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.SessionList> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        return PhoneControlResult.Value(PhoneControlReply.SessionList(controllerId, "99".repeat(16), listOf(
            PhoneControlSessionSummary(VoiceScreenFixture.browsedTarget.subjectId, "named session", "agent", "/project", "ready", false, nameTruncated = false)), "", 1, false, 0))
    }

    @Implementation(methodName = "sendPrompt")
    internal fun sendPrompt(period: PhoneControlPeriod, target: PhoneControlTarget, revision: Long, text: String,
        store: PendingPhoneActionStore, now: Long, draft: PhoneSubmittedDraft?, maySend: () -> Boolean): PhoneControlResult<PhoneActionAttempt> {
        VoiceScreenFixture.sends++
        return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
    }
}

@Implements(PairingStore::class, isInAndroidSdk = false)
class VoiceScreenPairing {
    @Implementation fun binding(): String = "fixture"
    @Implementation(methodName = "load") internal fun load() = PairingConfig("https://example.invalid", VoiceScreenFixture.grant.receiverIdentity, "device", "credential")
}

@Implements(PhoneControlAuthenticator::class, isInAndroidSdk = false)
class VoiceScreenAuthenticator {
    @Implementation fun start(signing: Signature, success: (Signature?) -> Unit, error: (Boolean) -> Unit): CancellationSignal {
        VoiceScreenFixture.authentications++
        success(signing)
        return CancellationSignal()
    }
}

private class VoiceBackground : AbstractExecutorService() {
    private val queue = ConcurrentLinkedQueue<Runnable>()
    private var stopped = false
    override fun execute(command: Runnable) { check(!stopped); queue.add(command) }
    override fun shutdown() { stopped = true }
    override fun shutdownNow(): MutableList<Runnable> { stopped = true; return mutableListOf() }
    override fun isShutdown() = stopped
    override fun isTerminated() = stopped && queue.isEmpty()
    override fun awaitTermination(timeout: Long, unit: TimeUnit) = isTerminated
    fun runQueued() {
        while (true) {
            val task = queue.poll() ?: break
            var failure: Throwable? = null
            val thread = Thread { try { task.run() } catch (error: Throwable) { failure = error } }
            thread.start(); thread.join()
            failure?.let { throw AssertionError(it) }
        }
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], shadows = [VoiceScreenClient::class, VoiceScreenPairing::class, VoiceScreenAuthenticator::class,
    PhoneScreenLocalKeyFixture::class, VoiceScreenJobClient::class], instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneVoiceActivityTest {
    private lateinit var screen: ActivityController<PhoneControlActivity>
    private lateinit var activity: PhoneControlActivity
    private lateinit var executor: VoiceBackground

    @Before fun setup() {
        val app = RuntimeEnvironment.getApplication()
        VoiceScreenFixture.workingTurn = null
        VoiceScreenFixture.messages = emptyList()
        VoiceScreenFixture.sessionReads = 0
        VoiceScreenFixture.sends = 0
        VoiceScreenFixture.authentications = 0
        VoiceScreenFixture.refusal = PhoneControlOutcome.UNAVAILABLE
        VoiceScreenFixture.history = emptyList()
        VoiceScreenFixture.historyFailure = null
        VoiceScreenFixture.voiceAccepted = false
        VoiceScreenFixture.voiceSubmissions = 0
        VoiceScreenFixture.voiceCancellations = 0
        VoiceScreenFixture.voiceRetries = 0
        VoiceScreenFixture.backgroundReads = 0
        VoiceScreenFixture.archive = null
        VoiceScreenFixture.nextArchivePage = null
        VoiceScreenFixture.archivePageFailure = null
        VoiceScreenFixture.browsedTarget = VoiceScreenFixture.target
        shadowOf(app).grantPermissions(Manifest.permission.RECORD_AUDIO, Manifest.permission.ACCESS_LOCAL_NETWORK,
            "${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        create()

        drain()
    }

    private fun create(target: PhoneControlTarget? = VoiceScreenFixture.target) {
        val app = RuntimeEnvironment.getApplication()
        val intent = Intent(app, PhoneControlActivity::class.java)
        if (target != null) intent.putExtra(PhoneControlActivity.ATTENTION, true)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, target.controllerId)
            .putExtra(PhoneControlActivity.SUBJECT_ID, target.subjectId)
        screen = Robolectric.buildActivity(PhoneControlActivity::class.java, intent)
        activity = screen.get()
        ReflectionHelpers.getField<ExecutorService>(activity, "networkExecutor").shutdown()
        executor = VoiceBackground()
        ReflectionHelpers.setField(activity, "networkExecutor", executor)
        activity.removalExecutor.shutdown()
        ReflectionHelpers.setField(activity, "removalExecutor", executor)
        screen.setup()
        ReflectionHelpers.setField(activity, "voiceStore", PhoneVoiceStore(activity) { SecretKeySpec(VoiceScreenFixture.material, "AES") })
        drain()
        if (target != null) button("Reply").performClick()
    }

    @After fun close() {
        if (!activity.isDestroyed) screen.close()
        executor.runQueued()
        shadowOf(Looper.getMainLooper()).idle()
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w412dp-h860dp-port-xhdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun laptopHistoryGallery() {
        if (System.getenv("LOUISELM_SAVED_GALLERY") == null) return
        for (width in listOf(412, 320)) for (scale in listOf(1f, 2f)) {
            screen.close()
            drain()
            val height = if (width == 320) 640 else 860
            RuntimeEnvironment.setQualifiers("en-rUS-w${width}dp-h${height}dp-port-xhdpi")
            RuntimeEnvironment.setFontScale(scale)
            create()
            prepareArchivedEmptyDraft()
            activity.pendingActionsStore = PendingPhoneActionStore(activity, { null })
            activity.returnHomeIfNeeded { drain() }
            button(activity.getString(R.string.phone_tools_more)).performClick()
            button("Saved").performClick()
            drain()
            button("Saved options").performClick()
            activity.savedPicture("online-menu")
            button("Laptop voice history").performClick()
            drain()
            activity.savedPicture("history")
            button("Review transcript").performClick()
            drain()
            activity.savedPicture("transcript")
            activity.returnHomeIfNeeded { drain() }
            button(activity.getString(R.string.phone_tools_more)).performClick()
            button("Saved").performClick()
            drain()
            activity.savedRows("Drafts").single().performClick()
            activity.savedPicture("live")
            button("Open Session").performClick()
            drain()
            assertEquals(VoiceScreenFixture.browsedTarget, activity.sessionScreen.target)
        }
        RuntimeEnvironment.setFontScale(1f)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w412dp-h860dp-port-night-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun recordingKeepsAgentStopSeparateFromVoiceStop() {
        VoiceScreenFixture.workingTurn = "ab".repeat(16)
        screen.close()
        drain()
        create()
        activity.pendingActionsStore = PendingPhoneActionStore(activity, { null })
        activity.reconciliation.scheduleReconciliation(0)
        drain()
        button("Record voice instruction").performClick()
        drain()
        activity.savedPicture("recording", bottom = true)
        assertEquals("Stop current work", button("Stop").contentDescription)
        assertTrue(button("Stop").isEnabled)
        button("Stop").performClick()
        ShadowAlertDialog.getLatestAlertDialog().cancel()
        assertTrue(activity.voice.recording)
        assertTrue(button("Stop voice recording").isEnabled)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun stopSavesTheExactSessionWithoutSending() {
        assertTrue(views().filterIsInstance<TextView>().any { it.isShown && it.text.toString().contains("OpenAI") })
        val start = button("Record voice instruction")
        assertTrue(views().filterIsInstance<TextView>().joinToString(" | ") { "${it.text}(${it.isShown})" }, start.isShown && start.isEnabled)
        start.performClick()
        drain()
        val metadata = File(activity.filesDir, "voice-captures-v1").listFiles().orEmpty().single { it.name.startsWith(".recording-") && it.name.endsWith(".json") }
        val audio = File(metadata.parentFile, metadata.name.removeSuffix(".json") + ".m4a")
        audio.writeBytes(byteArrayOf(1, 2, 3, 4))
        button("Stop voice recording").performClick()
        drain()
        val record = PhoneVoiceStore(activity) { SecretKeySpec(VoiceScreenFixture.material, "AES") }.list().records.single()
        assertEquals(VoiceScreenFixture.target, record.source.target)
        assertEquals(PhoneVoiceIntent.REQUESTED, record.intent)
        assertEquals(listOf<Byte>(1, 2, 3, 4), requireNotNull(record.audio).audio.readBytes().toList())
        assertTrue(views().filterIsInstance<TextView>().any { it.text.toString() == activity.getString(R.string.phone_voice_saved) })
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun stopAdmitsTheOriginalAndDiscardRequestsCancellationWithoutSending() {
        VoiceScreenFixture.voiceAccepted = true
        val id = beginWithDummyAudio()
        button("Stop voice recording").performClick()
        drain()
        assertEquals(PhoneVoiceIntent.ACCEPTED, recordings().single { it.id == id }.intent)
        assertEquals(1, VoiceScreenFixture.voiceSubmissions)
        button("Clear text").performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        drain()
        assertEquals(PhoneVoiceIntent.CANCELLED, recordings().single { it.id == id }.intent)
        assertEquals(1, VoiceScreenFixture.voiceCancellations)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun recordingMustFinishBeforeItsDraftCanBeDiscarded() {
        beginWithDummyAudio()
        assertFalse(button("Clear text").isEnabled)
        button("Stop voice recording").performClick()
        drain()
        assertTrue(button("Clear text").isEnabled)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun oldReceiverRecordingsNeverLockOrRetargetTheCurrentWorkspace() {
        VoiceScreenFixture.voiceAccepted = true
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        val store = PhoneVoiceStore(activity) { key }
        val oldSource = PhoneOfflineSource("bb".repeat(32), VoiceScreenFixture.target, "old", "agent", "/project")
        val drafts = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val old = store.begin(oldSource, drafts.id(oldSource), "33".repeat(32))
        old.recording.file.writeBytes(byteArrayOf(9))
        store.finish(old, 1, true)
        val current = beginWithDummyAudio()
        button("Stop voice recording").performClick()
        drain()
        val records = recordings().associateBy { it.id }
        assertEquals(PhoneVoiceIntent.REQUESTED, requireNotNull(records[old.recording.id]).intent)
        assertEquals(PhoneVoiceIntent.ACCEPTED, requireNotNull(records[current]).intent)
        assertEquals(1, VoiceScreenFixture.voiceSubmissions)
        assertTrue(ReflectionHelpers.getField<PhoneControlPeriod?>(activity.authority, "period")?.isActive(android.os.SystemClock.elapsedRealtime()) == true)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun oldJobsRecoverOnReopenAndOnlyFailedJobsCanRetry() {
        val store = activity.voiceStore
        val source = PhoneOfflineSource(VoiceScreenFixture.grant.receiverIdentity, VoiceScreenFixture.target, "old", "agent", "/project")
        fun job(state: String, accepted: Boolean = true): String {
            val id = retainedVoice(source, 1000, requested = true).id
            if (accepted) assertTrue(store.markSubmitted(id) { true })
            VoiceScreenFixture.history += PhoneVoiceRow(id, source.target, source.project, source.agent, false,
                state, if (state == "failed") "OpenAI returned an empty transcript" else "")
            return id
        }
        val failed = job("failed")
        val cancelled = job("cancelled")
        val running = job("running", accepted = false) // Lost upload reply before the Session ended.
        val mismatch = job("failed")
        VoiceScreenFixture.history = VoiceScreenFixture.history.map { if (it.id == mismatch) it.copy(agent = "other") else it } +
            (1..20).map { VoiceScreenFixture.history.first().copy(id = "00000000-0000-0000-0000-%012d".format(it)) }
        screen.close()
        drain()
        VoiceScreenFixture.refusal = PhoneControlOutcome.STALE_SUBJECT
        create()
        drain()
        assertFalse(recordings().single { it.id == failed }.jobActive)
        assertFalse(recordings().single { it.id == cancelled }.jobActive)
        assertFalse(store.deleteSaved(listOf(running)) { true })
        assertFalse(store.deleteSaved(listOf(mismatch)) { true })
        assertEquals(0, VoiceScreenFixture.voiceRetries)
        button("Saved").performClick()
        drain()
        assertTrue(views(voiceRow(cancelled)).filterIsInstance<TextView>().any { it.text.contains("cancelled") })
        views(voiceRow(cancelled).parent as ViewGroup).filterIsInstance<Button>().single { it.text == "Delete" }.performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        drain()
        assertTrue(recordings().none { it.id == cancelled })
        assertTrue(views(voiceRow(failed)).filterIsInstance<TextView>().any { it.text.contains("empty transcript") })
        VoiceScreenFixture.voiceAccepted = true
        voiceRowButton(failed, "Try again").performClick()
        drain()
        assertEquals(1, VoiceScreenFixture.voiceRetries)
        assertFalse(store.deleteSaved(listOf(failed)) { true })
        assertEquals(0, VoiceScreenFixture.voiceCancellations)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun refusedUploadsStopWaitingButAConnectionFailureDoesNotUnlockDelete() {
        val source = PhoneOfflineSource(VoiceScreenFixture.grant.receiverIdentity, VoiceScreenFixture.target, "old", "agent", "/project")
        for (outcome in listOf(PhoneControlOutcome.STALE_SUBJECT, PhoneControlOutcome.UNSUPPORTED,
                PhoneControlOutcome.OUT_OF_SCOPE, PhoneControlOutcome.UNAVAILABLE)) {
            VoiceScreenFixture.refusal = outcome
            val record = retainedVoice(source, 1000, requested = true)
            activity.voice.resumeVoiceJobs()
            drain()
            assertEquals(outcome.name, outcome != PhoneControlOutcome.UNAVAILABLE, activity.voiceStore.deleteSaved(listOf(record.id)) { true })
        }
        assertEquals(0, VoiceScreenFixture.voiceCancellations)
    }

    @Test fun aRecordingWithoutSessionDetailsIsNeverSentAndCanBeDeleted() {
        val source = PhoneOfflineSource(VoiceScreenFixture.grant.receiverIdentity, VoiceScreenFixture.target, "Open Session", "", "")
        val id = retainedVoice(source, 1000, requested = true).id
        VoiceScreenFixture.refusal = PhoneControlOutcome.MALFORMED
        activity.voice.resumeVoiceJobs()
        drain()
        assertEquals(0, VoiceScreenFixture.voiceSubmissions)
        button("Saved").performClick()
        drain()
        assertTrue(views(voiceRow(id)).filterIsInstance<TextView>().any { it.text.contains("did not know its Session") })
        views(voiceRow(id).parent as ViewGroup).filterIsInstance<Button>().single { it.text == "Delete" }.performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        drain()
        assertTrue(recordings().isEmpty())
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun aRecordingUsesTheCurrentSessionDetailsInsteadOfAnUnnamedDraft() {
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        val unnamed = PhoneOfflineSource(VoiceScreenFixture.grant.receiverIdentity, VoiceScreenFixture.target, "Open Session", "", "")
        assertEquals(PhoneDraftSave.SAVED, activity.draftStore.save(PhoneDraft(unnamed, "", emptyList()), key) { true })
        screen.close()
        drain()
        create()
        VoiceScreenFixture.voiceAccepted = true
        val id = beginWithDummyAudio()
        button("Stop voice recording").performClick()
        drain()
        val record = recordings().single { it.id == id }
        assertEquals("agent" to "/project", record.source.agent to record.source.project)
        assertEquals(PhoneVoiceIntent.ACCEPTED, record.intent)
        VoiceScreenFixture.archive = PhoneVoiceTranscript(PhoneVoiceRow(id, record.source.target, record.source.project,
            record.source.agent, true, "completed", ""), record.source.receiver, record.draftId, record.draftRevision, 20,
            "synthetic transcript", PhoneVoicePage(0, 0, "synthetic transcript"))
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        drain()
        assertEquals("synthetic transcript", activity.draftStore.list(key).drafts.single().text)
        assertEquals(PhoneVoiceIntent.READY, recordings().single { it.id == id }.intent)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun aCancellationEndsOnlyWhenTheWholeHistoryHasNoSuchRecording() {
        val store = activity.voiceStore
        val source = PhoneOfflineSource(VoiceScreenFixture.grant.receiverIdentity, VoiceScreenFixture.target, "old", "agent", "/project")
        val known = retainedVoice(source, 1000, requested = true).id
        val unknown = retainedVoice(source, 1000, requested = true).id
        assertTrue(store.requestCancellationForDraft(source) { true })
        fun resume() { activity.voice.resumeVoiceJobs(); drain() }
        fun active() = recordings().filter { it.jobActive }.map { it.id }.toSet()
        for (failure in listOf(PhoneControlOutcome.UNAVAILABLE, PhoneControlOutcome.OUT_OF_SCOPE)) {
            VoiceScreenFixture.historyFailure = failure
            resume()
            assertEquals(setOf(known, unknown), active())
        }
        VoiceScreenFixture.historyFailure = null
        VoiceScreenFixture.history = listOf(PhoneVoiceRow(known, source.target, source.project, source.agent, false, "running", ""))
        resume()
        assertEquals("The laptop may still hold this job", setOf(known), active())
        assertEquals(PhoneVoiceIntent.CANCELLED, recordings().single { it.id == unknown }.intent)
        assertTrue(store.deleteSaved(listOf(unknown)) { true })
        VoiceScreenFixture.voiceAccepted = true
        resume()
        assertEquals(PhoneVoiceIntent.CANCELLED, recordings().single().intent)
        assertEquals(0, VoiceScreenFixture.voiceSubmissions)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun disabledTranscriptionCannotStrandANewUploadOrExplicitRetry() {
        val store = activity.voiceStore
        val source = PhoneOfflineSource(VoiceScreenFixture.grant.receiverIdentity, VoiceScreenFixture.target, "old", "agent", "/project")
        val id = retainedVoice(source, 1000, requested = true).id
        assertTrue(store.markSubmitted(id) { true })
        assertTrue(store.requestRetry(id, "77".repeat(16)) { true })
        VoiceScreenFixture.history = listOf(PhoneVoiceRow(id, source.target, source.project, source.agent, false, "failed", "No text"))
        VoiceScreenFixture.refusal = PhoneControlOutcome.UNSUPPORTED
        activity.voice.resumeVoiceJobs()
        drain()
        assertTrue(store.deleteSaved(listOf(id)) { true })
        VoiceScreenFixture.historyFailure = PhoneControlOutcome.UNSUPPORTED
        val fresh = retainedVoice(source, 1000, requested = true)
        val accepted = retainedVoice(source, 1000, requested = true)
        assertTrue(store.markSubmitted(accepted.id) { true })
        activity.voice.resumeVoiceJobs()
        drain()
        assertTrue(store.deleteSaved(listOf(fresh.id)) { true })
        assertFalse(store.deleteSaved(listOf(accepted.id)) { true })
    }

    @Test fun interruptedAudioCanBeRemovedOnlyAfterTheRecorderReleasesIt() {
        val source = PhoneOfflineSource(VoiceScreenFixture.grant.receiverIdentity, VoiceScreenFixture.target, "old", "agent", "/project")
        val pending = activity.voiceStore.begin(source, activity.draftStore.id(source), "33".repeat(32))
        val id = pending.recording.id
        assertFalse(activity.voiceStore.deleteSaved(listOf(id)) { true })
        pending.lease.close()
        button("Saved").performClick()
        drain()
        assertTrue(views(voiceRow(id)).filterIsInstance<TextView>().any { it.text.contains("sound may be lost") })
        button("Delete").performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        drain()
        assertTrue(recordings().isEmpty())
    }

    @Test fun failedJobNeedsAnExplicitRetryFromProtectedHistory() {
        VoiceScreenFixture.voiceAccepted = true
        val id = beginWithDummyAudio()
        button("Stop voice recording").performClick()
        drain()
        val record = recordings().single { it.id == id }
        val row = PhoneVoiceRow(id, record.source.target, record.source.project, record.source.agent, false, "failed", "fixture failure")
        VoiceScreenFixture.archive = PhoneVoiceTranscript(row, record.source.receiver, record.draftId,
            record.draftRevision, 0, null, PhoneVoicePage(0, 0, ""))
        button("Saved").performClick()
        drain()
        button("Saved options").performClick()
        button("Laptop voice history").performClick()
        drain()
        assertEquals(0, VoiceScreenFixture.voiceRetries)
        button("Retry transcription").performClick()
        drain()
        assertEquals(1, VoiceScreenFixture.voiceRetries)
        assertEquals(PhoneVoiceIntent.ACCEPTED, recordings().single { it.id == id }.intent)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun completedVoiceAutomaticallyFillsOnlyTheUntouchedDraftWithoutRenewingOrSending() {
        VoiceScreenFixture.voiceAccepted = true
        val id = beginWithDummyAudio()
        button("Stop voice recording").performClick()
        drain()
        val record = recordings().single { it.id == id }
        val row = PhoneVoiceRow(id, record.source.target, record.source.project, record.source.agent, true, "completed", "")
        VoiceScreenFixture.archive = PhoneVoiceTranscript(row, record.source.receiver, record.draftId,
            record.draftRevision, 20, "synthetic transcript", PhoneVoicePage(0, 0, "synthetic transcript"))
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        drain()
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        val saved = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1")).list(key).drafts.single()
        assertEquals("synthetic transcript", saved.text)
        assertEquals("synthetic transcript", views().filterIsInstance<android.widget.EditText>().single().text.toString())
        assertTrue(VoiceScreenFixture.backgroundReads > 0)
        views().filterIsInstance<android.widget.EditText>().single().text.clear()
        drain()
        fun visible(text: String) = views().filterIsInstance<TextView>().any { it.isShown && it.text.contains(text) }
        fun nextAnswer(text: String) {
            val reads = VoiceScreenFixture.sessionReads
            VoiceScreenFixture.messages += PhoneControlEntry.Message(1L + VoiceScreenFixture.messages.size, "assistant", text, false)
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
            drain()
            assertTrue(VoiceScreenFixture.sessionReads > reads)
            assertTrue(visible(text))
            assertFalse(visible("synthetic transcript"))
        }
        nextAnswer("After clearing the draft")
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(false)
        screen.pause().stop()
        drain()
        assertFalse(visible("After clearing the draft"))
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        screen.restart().start().resume()
        drain()
        nextAnswer("After unlocking")
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun aLateResultNeverOverwritesNewerDraftText() {
        VoiceScreenFixture.voiceAccepted = true
        val id = beginWithDummyAudio()
        button("Stop voice recording").performClick()
        drain()
        val record = recordings().single { it.id == id }
        views().filterIsInstance<android.widget.EditText>().single().setText("newer edit")
        drain()
        val row = PhoneVoiceRow(id, record.source.target, record.source.project, record.source.agent, true, "completed", "")
        VoiceScreenFixture.archive = PhoneVoiceTranscript(row, record.source.receiver, record.draftId,
            record.draftRevision, 20, "synthetic transcript", PhoneVoicePage(0, 0, "synthetic transcript"))
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        drain()
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        assertEquals("newer edit", PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1")).list(key).drafts.single().text)
        assertEquals(PhoneVoiceIntent.READY, recordings().single { it.id == id }.intent)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun pendingStopWaitsForFreshUnlockBeforeResubmission() {
        val id = beginWithDummyAudio()
        button("Stop voice recording").performClick()
        drain()
        assertEquals(PhoneVoiceIntent.REQUESTED, recordings().single { it.id == id }.intent)
        val beforeLock = VoiceScreenFixture.voiceSubmissions
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(false)
        screen.pause().stop()
        VoiceScreenFixture.voiceAccepted = true
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(20))
        drain()
        assertEquals(beforeLock, VoiceScreenFixture.voiceSubmissions)
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        screen.restart().start().resume()
        drain()

        drain()
        assertEquals(PhoneVoiceIntent.ACCEPTED, recordings().single { it.id == id }.intent)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun lockBeforeStopRequiresAnExplicitChoiceAfterPhoneUnlockAndRestart() {
        val id = beginWithDummyAudio()
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(false)
        screen.pause().stop()
        drain()
        assertThrows(java.security.GeneralSecurityException::class.java) { recordings() }
        assertTrue(views().filterIsInstance<TextView>().none { it.isShown && it.text.toString().contains(id.take(8)) })
        screen.destroy()
        drain()
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        create()
        button("Saved").performClick()
        drain()
        assertEquals(PhoneVoiceIntent.UNDECIDED, recordings().single().intent)
        assertTrue(views(voiceRow(id)).filterIsInstance<TextView>().any { it.isShown && it.text.toString().contains("choose") })
        voiceRowButton(id, "Details").performClick()
        val details = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(requireNotNull(details.findViewById<TextView>(android.R.id.message)).text.toString().contains(id))
        details.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        drain()
        assertEquals(VoiceScreenFixture.target, recordings().single().source.target)
        voiceRowButton(recordings().single().id, "Request transcription when available").performClick()
        drain()
        assertEquals(PhoneVoiceIntent.REQUESTED, recordings().single().intent)
        assertTrue(views().filterIsInstance<TextView>().any { it.isShown && it.text.toString().contains("Waiting for the laptop") })
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test @Config(sdk = [37], qualifiers = "en-rUS-w500dp-h400dp-land-mdpi")
    fun recordingScreenOffRestoresEvenWhenRecorderFinishesBeforeResume() =
        interruptedRecordingRestores(finishBeforeResume = true)

    @Test @Config(sdk = [37], qualifiers = "en-rUS-w500dp-h400dp-land-mdpi")
    fun recordingScreenOffRestoresEvenWhenRecorderFinishesAfterResume() =
        interruptedRecordingRestores(finishBeforeResume = false)

    @Test @Config(sdk = [37], qualifiers = "en-rUS-w500dp-h400dp-land-mdpi")
    fun refreshRestoresAWorkspaceWaitingForDeviceUnlock() =
        interruptedRecordingRestores(finishBeforeResume = true, refresh = true)

    private fun interruptedRecordingRestores(finishBeforeResume: Boolean, refresh: Boolean = false) {
        button("Sessions").performClick()
        drain()
        views().filterIsInstance<PhoneSessionCard>().single { views(it).showsSessionName("named session") }.performClick()
        drain()
        button("Reply").performClick()
        val input = views().filterIsInstance<EditText>().single()
        input.setText("retained draft")
        drain()
        val id = beginWithDummyAudio()
        assertTrue(button("Stop voice recording").isShown)
        val read = requireNotNull(activity.authority.period)
        val metadata = File(activity.filesDir, "phone-voice-v1/$id.voice")
        val recordMetadata = metadata.readBytes()
        val original = File(activity.filesDir, "voice-captures-v1/$id/audio.m4a")
        val scroll = activity.scroll
        assertTrue(scroll.isShown)
        fun layout() {
            // Match the configured window throughout resume. A larger interim layout clamps the offset.
            val window = activity.window.decorView
            window.measure(View.MeasureSpec.makeMeasureSpec(500, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(400, View.MeasureSpec.EXACTLY))
            window.layout(0, 0, 500, 400)
        }
        layout()
        scroll.scrollTo(0, 50)
        assertEquals(50, scroll.scrollY)
        val power = shadowOf(activity.getSystemService(PowerManager::class.java))
        val keyguard = shadowOf(activity.getSystemService(KeyguardManager::class.java))

        // louiselm-yh31x, Pixel QA 2026-12-10: system screen-off completed before pause/stop;
        // screen-on completed before onResume, which preceded keyguard-hidden by ~520ms.
        // The device-lock query, USER_PRESENT and recorder completion callbacks were not logged.
        power.turnScreenOn(false)
        shadowOf(Looper.getMainLooper()).idle() // Real screen-off while the recorder is active.
        assertNull(activity.authority.period)
        assertFalse(read.isActive(android.os.SystemClock.elapsedRealtime()))
        assertNull(activity.sessionScreen.sessionPage)
        assertEquals(0, activity.conversation.childCount)
        assertEquals("", input.text.toString())
        assertFalse(input.isShown)
        assertFalse(button("Record voice instruction").isShown)
        assertFalse(original.exists()) // Finalization is still queued on the background executor.
        assertTrue(activity.voice.voiceSaving)
        keyguard.setIsDeviceLocked(true)
        screen.pause().stop()
        if (finishBeforeResume) {
            drain()
            assertFalse(activity.voice.voiceSaving)
            assertEquals(listOf<Byte>(1, 2, 3, 4), original.readBytes().toList())
        }
        assertThrows(java.security.GeneralSecurityException::class.java) { recordings() }
        layout()
        scroll.scrollTo(0, 0)

        power.turnScreenOn(true)
        shadowOf(Looper.getMainLooper()).idle()
        screen.restart().start().resume() // Still reported locked at resume.
        // Both a too-early USER_PRESENT and a missing callback must recover.
        if (finishBeforeResume) activity.sendBroadcast(Intent(Intent.ACTION_USER_PRESENT).setPackage(activity.packageName))
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(500))
        assertEquals(0, activity.conversation.childCount)
        assertFalse(input.isShown)
        assertNull(activity.authority.period)
        if (!finishBeforeResume) {
            assertFalse(original.exists())
            assertTrue(activity.voice.voiceSaving)
        }

        keyguard.setIsDeviceLocked(false) // No further usable unlock broadcast or resume.
        assertTrue(phoneLocalDeviceUsable(activity))
        if (refresh) {
            assertTrue(button("Refresh").isShown && button("Refresh").isEnabled)
            button("Refresh").performClick()
        } else shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(1))
        drain()
        layout()
        val identity = "named session"
        assertTrue("same Session must return silently, status: ${activity.statusView.text}",
            views().filterIsInstance<TextView>().any { it.isShown && it.text.toString() == identity })
        assertTrue(scroll.getChildAt(0).height >= scroll.height + 50)
        assertEquals(50, scroll.scrollY)
        assertTrue(input.isShown && input.isEnabled)
        assertEquals("retained draft", input.text.toString())
        assertTrue(button("Record voice instruction").isShown && button("Record voice instruction").isEnabled)

        val record = recordings().single()
        assertEquals(id, record.id)
        assertEquals(VoiceScreenFixture.target, record.source.target)
        assertEquals("named session", record.source.name)
        assertEquals(PhoneVoiceIntent.UNDECIDED, record.intent)
        assertEquals(original, requireNotNull(record.audio).audio)
        assertEquals(listOf<Byte>(1, 2, 3, 4), original.readBytes().toList())
        activity.returnHomeIfNeeded { drain() }
        button(activity.getString(R.string.phone_tools_more)).performClick()
        assertTrue(button("Saved").isShown && button("Saved").isEnabled)
        button("Saved").performClick()
        drain()
        voiceRow(recordings().single().id)
        assertTrue(button("Keep without transcription").isShown && button("Keep without transcription").isEnabled)
        assertTrue(views().filterIsInstance<TextView>().any {
            it.isShown && it.text.toString().contains(activity.getString(R.string.phone_voice_choose))
        })
        val playback = voiceRowButton(recordings().single().id, "Play original")
        assertTrue(playback.isShown && playback.isEnabled)
        ShadowMediaPlayer.addMediaInfo(DataSource.toDataSource(original.absolutePath), ShadowMediaPlayer.MediaInfo(10_000, 0))
        playback.performClick()
        drain()
        assertTrue(button(activity.getString(R.string.phone_voice_stop_playback)).isShown)
        assertTrue(recordMetadata.contentEquals(metadata.readBytes()))
        assertEquals(listOf<Byte>(1, 2, 3, 4), original.readBytes().toList())
        assertEquals(0, VoiceScreenFixture.voiceSubmissions)
        assertEquals(0, VoiceScreenFixture.authentications)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test @Config(sdk = [37])
    fun anotherScreenOffCancelsThePendingUnlockCheck() {
        val power = shadowOf(activity.getSystemService(PowerManager::class.java))
        val keyguard = shadowOf(activity.getSystemService(KeyguardManager::class.java))
        power.turnScreenOn(false)
        drain()
        screen.pause().stop()
        keyguard.setIsDeviceLocked(true)
        power.turnScreenOn(true)
        shadowOf(Looper.getMainLooper()).idle()
        screen.restart().start().resume()

        // A newer screen-off must fence even when the device-state query lags it.
        activity.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF).setPackage(activity.packageName))
        shadowOf(Looper.getMainLooper()).idle()
        keyguard.setIsDeviceLocked(false)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(1))
        drain()
        assertNull(activity.authority.period)
        assertEquals(0, activity.conversation.childCount)
        assertFalse(views().filterIsInstance<EditText>().single().isShown)

        activity.sendBroadcast(Intent(Intent.ACTION_USER_PRESENT).setPackage(activity.packageName))
        drain()
        assertTrue(button("Record voice instruction").isShown && button("Record voice instruction").isEnabled)
        assertEquals(0, VoiceScreenFixture.authentications)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun stopBeforeLockKeepsTheExplicitRequestWhenSavingFinishesLater() {
        val id = beginWithDummyAudio()
        button("Stop voice recording").performClick()
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(false)
        screen.pause().stop()
        drain()
        assertThrows(java.security.GeneralSecurityException::class.java) { recordings() }
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        val record = recordings().single()
        assertEquals(id, record.id)
        assertEquals(PhoneVoiceIntent.REQUESTED, record.intent)
        assertEquals(listOf<Byte>(1, 2, 3, 4), requireNotNull(record.audio).audio.readBytes().toList())
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun keepingAnInterruptedOriginalDoesNotPreventARequestLater() {
        beginWithDummyAudio()
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(false)
        screen.pause().stop()
        drain()
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        screen.restart().start().resume()
        drain()
        button("Saved").performClick()
        drain()
        voiceRowButton(recordings().single().id, "Keep without transcription").performClick()
        drain()
        assertEquals(PhoneVoiceIntent.KEPT, recordings().single().intent)
        voiceRowButton(recordings().single().id, "Request transcription when available").performClick()
        drain()
        assertEquals(PhoneVoiceIntent.REQUESTED, recordings().single().intent)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test @Config(sdk = [37])
    fun recordingStillSavesWhenTheReceiverIsUnavailable() {
        shadowOf(RuntimeEnvironment.getApplication()).denyPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        val id = beginWithDummyAudio()
        button("Stop voice recording").performClick()
        drain()
        val record = recordings().single { it.id == id }
        assertEquals(PhoneVoiceIntent.REQUESTED, record.intent)
        assertEquals(listOf<Byte>(1, 2, 3, 4), requireNotNull(record.audio).audio.readBytes().toList())
        assertTrue(views().filterIsInstance<TextView>().any { it.isShown && it.text.toString().contains("Original saved locally") })
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun destroyedScreenAndReplacementSessionCannotRetargetACompletedRecording() {
        val id = beginWithDummyAudio()
        button("Stop voice recording").performClick()
        executor.runQueued() // Original is durable; its UI completion is still queued.
        screen.pause().stop().destroy()
        val replacement = PhoneControlTarget("66".repeat(16), "77".repeat(16))
        create(replacement)

        drain()
        val record = recordings().single { it.id == id }
        assertEquals(VoiceScreenFixture.target, record.source.target)
        assertEquals(PhoneVoiceIntent.REQUESTED, record.intent)
        assertTrue(views().filterIsInstance<android.widget.EditText>().single().text.isEmpty())
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun aLateSaveCannotShowTheOldRecordingStatusInAReplacementSession() {
        val id = beginWithDummyAudio()
        button("Stop voice recording").performClick()
        val replacement = PhoneControlTarget("66".repeat(16), "77".repeat(16))
        VoiceScreenFixture.browsedTarget = replacement
        button("Sessions").performClick()
        drain()
        views().filterIsInstance<PhoneSessionCard>().single { views(it).showsSessionName("named session") }.performClick()
        drain()
        button("Reply").performClick()
        assertEquals(VoiceScreenFixture.target, recordings().single { it.id == id }.source.target)
        assertTrue(views().filterIsInstance<TextView>().none { it.isShown && it.text.toString().contains("Original saved locally") })
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun normalWorkspaceBrowseRecordsTheSelectedSession() {
        screen.close()
        drain()
        create(null)

        drain()
        views().filterIsInstance<PhoneSessionCard>().single { views(it).showsSessionName("named session") }.performClick()
        drain()
        button("Reply").performClick()
        val id = beginWithDummyAudio()
        button("Stop voice recording").performClick()
        drain()
        val source = recordings().single { it.id == id }.source
        assertEquals(VoiceScreenFixture.target, source.target)
        assertEquals("named session", source.name)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun staleMicrophonePermissionCannotStartRecordingAfterLockAndUnlock() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).denyPermissions(Manifest.permission.RECORD_AUDIO)
        button("Record voice instruction").performClick()
        val request = requireNotNull(shadowOf(activity).lastRequestedPermission)
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(false)
        screen.pause().stop()
        drain()
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        screen.restart().start().resume()
        drain()

        drain()
        shadowOf(app).grantPermissions(Manifest.permission.RECORD_AUDIO)
        activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(0))
        drain()
        assertTrue(recordings().isEmpty())
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun expiredWorkspaceStopsAndRetainsTheRecordingForAnExplicitChoice() {
        val id = beginWithDummyAudio()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(6))
        drain()
        val record = recordings().single { it.id == id }
        assertEquals(PhoneVoiceIntent.UNDECIDED, record.intent)
        assertEquals(listOf<Byte>(1, 2, 3, 4), requireNotNull(record.audio).audio.readBytes().toList())
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun destructionBeforeThePreparedRecorderCallbackCannotStartAudio() {
        button("Record voice instruction").performClick()
        executor.runQueued() // The prepared recording is waiting for the Activity callback.
        screen.pause().stop().destroy()
        drain()
        assertTrue(recordings().isEmpty())
        assertTrue(File(activity.filesDir, "voice-captures-v1").listFiles().orEmpty().none { it.name.startsWith(".recording-") })
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun oversizeRecordingIsRetainedAndTheTransferLimitIsVisible() {
        button("Record voice instruction").performClick()
        drain()
        val metadata = File(activity.filesDir, "voice-captures-v1").listFiles().orEmpty()
            .single { it.name.startsWith(".recording-") && it.name.endsWith(".json") }
        val audio = File(metadata.parentFile, metadata.name.removeSuffix(".json") + ".m4a")
        RandomAccessFile(audio, "rw").use { it.setLength(20L * 1024 * 1024 + 1) }
        button("Stop voice recording").performClick()
        drain()
        assertEquals(20L * 1024 * 1024 + 1, requireNotNull(recordings().single().audio).audio.length())
        assertTrue(views().filterIsInstance<TextView>().any { it.isShown && it.text.toString().contains("20 MiB") })
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun originalCanBePlayedOfflineAndPlaybackStopsWhenTheActivityBackgrounds() {
        beginWithDummyAudio()
        button("Stop voice recording").performClick()
        drain()
        val original = requireNotNull(recordings().single().audio).audio
        ShadowMediaPlayer.addMediaInfo(DataSource.toDataSource(original.absolutePath), ShadowMediaPlayer.MediaInfo(10_000, 0))
        var player: ShadowMediaPlayer? = null
        ShadowMediaPlayer.setCreateListener { _, shadow -> player = shadow }
        try {
            button("Saved").performClick()
            drain()
            activity.savedRows("Voice")
            button("Play original").performClick()
            drain()
            assertEquals(ShadowMediaPlayer.State.STARTED, requireNotNull(player).state)
            screen.pause().stop()
            assertEquals(ShadowMediaPlayer.State.END, requireNotNull(player).state)
            assertEquals(0, VoiceScreenFixture.sends)
        } finally {
            ShadowMediaPlayer.setCreateListener(null)
        }
    }

    @Test fun fullDraftQuotaRefusesRecordingWithoutRemovingExistingDrafts() {
        screen.close()
        drain()
        val root = File(activity.filesDir, "phone-drafts-v1")
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        val store = PhoneDraftStore(root)
        for (index in 1..128) {
            val source = PhoneOfflineSource(VoiceScreenFixture.grant.receiverIdentity,
                PhoneControlTarget("44".repeat(16), "%032x".format(index)), "saved", "agent", "project")
            assertEquals(PhoneDraftSave.SAVED, store.save(PhoneDraft(source, "retained", emptyList()), key) { true })
        }
        create()

        drain()
        button("Record voice instruction").performClick()
        drain()
        assertEquals(128, store.list(key).drafts.size)
        assertTrue(recordings().isEmpty())
        assertTrue(views().filterIsInstance<TextView>().any { it.isShown && it.text.toString() == activity.getString(R.string.phone_draft_limit) })
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun anotherActivitysNewerDraftIsNeverOverwrittenWhenRecordingStarts() {
        val source = PhoneOfflineSource(VoiceScreenFixture.grant.receiverIdentity, VoiceScreenFixture.target, "session", "agent", "project")
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        val store = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        assertEquals(PhoneDraftSave.SAVED, store.save(PhoneDraft(source, "newer private edit", emptyList()), key) { true })
        button("Record voice instruction").performClick()
        drain()
        assertEquals("newer private edit", store.list(key).drafts.single().text)
        assertTrue(recordings().isEmpty())
        assertTrue(views().filterIsInstance<TextView>().any {
            it.isShown && it.text.toString() == "This draft changed elsewhere. Lock your phone, then unlock it to reload the draft."
        })
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun editingDuringRecordingKeepsTheNewerTextAndOriginalDraftRevision() {
        val id = beginWithDummyAudio()
        val recordingRevision = recordings().single { it.id == id }.draftRevision
        val input = views().filterIsInstance<android.widget.EditText>().single()
        input.setText("newer draft while recording")
        drain()
        button("Stop voice recording").performClick()
        drain()
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        val store = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val draft = store.list(key).drafts.single()
        assertEquals("newer draft while recording", draft.text)
        assertTrue(recordingRevision != store.revision(draft, key))
        assertEquals(recordingRevision, recordings().single { it.id == id }.draftRevision)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun aPreviouslySavedDraftMustStillMatchTheVisibleVersion() {
        val input = views().filterIsInstance<android.widget.EditText>().single()
        input.setText("visible version")
        drain()
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        val store = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val original = store.list(key).drafts.single()
        assertEquals(PhoneDraftSave.SAVED, store.save(original.copy(text = "newer version"), key) { true })
        button("Record voice instruction").performClick()
        drain()
        assertEquals("newer version", store.list(key).drafts.single().text)
        assertEquals("visible version", input.text.toString())
        assertTrue(recordings().isEmpty())
        assertTrue(views().filterIsInstance<TextView>().any {
            it.isShown && it.text.toString() == "This draft changed elsewhere. Lock your phone, then unlock it to reload the draft."
        })
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun archivedResultFillsOnlyTheExactUntouchedOriginalDraft() {
        val store = prepareArchivedEmptyDraft()
        button("Saved").performClick()
        drain()
        button("Saved options").performClick()
        button("Laptop voice history").performClick()
        drain()
        button("Review transcript").performClick()
        drain()
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        assertEquals("synthetic transcript", store.list(key).drafts.single().text)
        assertTrue(views().filterIsInstance<TextView>().any { it.isShown && it.text.toString().contains("synthetic transcript") })
        button("Open reviewed draft").performClick()
        drain()
        assertEquals("synthetic transcript", views().filterIsInstance<android.widget.EditText>().single().text.toString())
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun changedOriginalNeedsAnExplicitCurrentDestinationAndInsert() {
        val store = prepareArchivedEmptyDraft()
        views().filterIsInstance<android.widget.EditText>().single().setText("newer draft")
        drain()
        button("Saved").performClick()
        drain()
        button("Saved options").performClick()
        button("Laptop voice history").performClick()
        drain()
        button("Review transcript").performClick()
        drain()
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        assertEquals("newer draft", store.list(key).drafts.single().text)
        button("Choose destination Session").performClick()
        drain()
        views().filterIsInstance<Button>().single { it.text.toString().contains("named session") }.performClick()
        drain()
        assertEquals("newer draft", store.list(key).drafts.single().text)
        button("Insert transcript").performClick()
        drain()
        assertEquals("newer draftsynthetic transcript", store.list(key).drafts.single().text)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun discardedOriginalIsNotRecreatedUntilExplicitReplace() {
        val store = prepareArchivedEmptyDraft()
        button("Clear text").performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        drain()
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        assertTrue(store.list(key).drafts.isEmpty())
        button("Saved").performClick()
        drain()
        button("Saved options").performClick()
        button("Laptop voice history").performClick()
        drain()
        button("Review transcript").performClick()
        drain()
        assertTrue(store.list(key).drafts.isEmpty())
        button("Choose destination Session").performClick()
        drain()
        views().filterIsInstance<Button>().single { it.text.toString().contains("named session") }.performClick()
        drain()
        button("Replace draft with transcript").performClick()
        drain()
        assertEquals("synthetic transcript", store.list(key).drafts.single().text)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun aConcurrentSavedEditBeatsALateArchivedResult() {
        val store = prepareArchivedEmptyDraft()
        button("Saved").performClick()
        drain()
        button("Saved options").performClick()
        button("Laptop voice history").performClick()
        drain()
        button("Review transcript").performClick()
        executor.runQueued() // Deliver the read only after another owner changes the durable draft.
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        val original = store.list(key).drafts.single()
        assertEquals(PhoneDraftSave.SAVED, store.save(original.copy(text = "concurrent edit"), key) { true })
        drain()
        assertEquals("concurrent edit", store.list(key).drafts.single().text)
        assertTrue(views().filterIsInstance<TextView>().any { it.isShown && it.text.toString().contains("changed, discarded") })
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun destroyedActivityCannotDisplayOrFillALateResult() {
        val store = prepareArchivedEmptyDraft()
        button("Saved").performClick()
        drain()
        button("Saved options").performClick()
        button("Laptop voice history").performClick()
        drain()
        button("Review transcript").performClick()
        executor.runQueued()
        screen.pause().stop().destroy()
        drain()
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        assertEquals("", store.list(key).drafts.single().text)
        assertTrue(views().filterIsInstance<TextView>().none { it.isShown && it.text.toString().contains("synthetic transcript") })
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun expiryBeforeAnArchivedReadCannotDisplayOrFillTheResult() {
        val store = prepareArchivedEmptyDraft()
        button("Saved").performClick()
        drain()
        button("Saved options").performClick()
        button("Laptop voice history").performClick()
        drain()
        button("Review transcript").performClick()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(6))
        drain()
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        assertEquals("", store.list(key).drafts.single().text)
        assertTrue(views().filterIsInstance<TextView>().none { it.isShown && it.text.toString().contains("synthetic transcript") })
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun lockingBeforeAPageIsDeliveredCannotRestoreProtectedText() {
        val store = prepareArchivedEmptyDraft()
        val original = requireNotNull(VoiceScreenFixture.archive)
        VoiceScreenFixture.archive = original.copy(totalBytes = 8 * 1024 * 1024 + 1, text = null,
            firstPage = PhoneVoicePage(0, 5, "first"))
        VoiceScreenFixture.nextArchivePage = PhoneVoicePage(5, 0, "protected second")
        button("Saved").performClick()
        drain()
        button("Saved options").performClick()
        button("Laptop voice history").performClick()
        drain()
        button("Review transcript").performClick()
        drain()
        button("Next transcript page").performClick()
        executor.runQueued()
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(false)
        shadowOf(Looper.getMainLooper()).idle()
        drain()
        assertTrue(views().filterIsInstance<TextView>().none { it.isShown && it.text.toString().contains("protected second") })
        assertEquals("", store.list(SecretKeySpec(VoiceScreenFixture.material, "AES")).drafts.single().text)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun lostReadScopeCannotDisplayAnotherPageOrChangeTheDraft() {
        val store = prepareArchivedEmptyDraft()
        val original = requireNotNull(VoiceScreenFixture.archive)
        VoiceScreenFixture.archive = original.copy(totalBytes = 8 * 1024 * 1024 + 1, text = null,
            firstPage = PhoneVoicePage(0, 5, "first"))
        VoiceScreenFixture.archivePageFailure = PhoneControlOutcome.OUT_OF_SCOPE
        button("Saved").performClick()
        drain()
        button("Saved options").performClick()
        button("Laptop voice history").performClick()
        drain()
        button("Review transcript").performClick()
        drain()
        button("Next transcript page").performClick()
        drain()
        assertTrue(views().filterIsInstance<TextView>().none { it.isShown && it.text.toString() == "first" })
        assertEquals("", store.list(SecretKeySpec(VoiceScreenFixture.material, "AES")).drafts.single().text)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun insertReportsTheWholeDraftLimitAndReplaceStillFits() {
        val store = prepareArchivedEmptyDraft()
        val original = requireNotNull(VoiceScreenFixture.archive)
        val transcript = "y".repeat(64 * 1024)
        VoiceScreenFixture.archive = original.copy(totalBytes = transcript.length, text = transcript,
            firstPage = PhoneVoicePage(0, 32 * 1024, transcript.take(32 * 1024)))
        val prior = "x".repeat(8 * 1024 * 1024 - 32 * 1024)
        views().filterIsInstance<android.widget.EditText>().single().setText(prior)
        drain()
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        assertTrue(store.list(key).drafts.single().text == prior)
        button("Saved").performClick()
        drain()
        button("Saved options").performClick()
        button("Laptop voice history").performClick()
        drain()
        button("Review transcript").performClick()
        drain()
        button("Choose destination Session").performClick()
        drain()
        views().filterIsInstance<Button>().single { it.text.toString().contains("named session") }.performClick()
        drain()
        button("Insert transcript").performClick()
        drain()
        assertTrue(views().filterIsInstance<TextView>().any { it.isShown && it.text.toString().contains("entire transcript cannot fit") })
        assertTrue(store.list(key).drafts.single().text == prior)
        button("Replace draft with transcript").performClick()
        drain()
        assertEquals(transcript, store.list(key).drafts.single().text)
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun compactRowsReviewAndActOnTheExactRecording() {
        val firstSource = PhoneOfflineSource(VoiceScreenFixture.grant.receiverIdentity,
            PhoneControlTarget("12".repeat(16), "13".repeat(16)), "same named Session", "codex", "/long/project/first")
        val secondSource = PhoneOfflineSource("bb".repeat(32),
            PhoneControlTarget("14".repeat(16), "15".repeat(16)), firstSource.name, "myAgent", "/long/project/second")
        val first = retainedVoice(firstSource, 12_000)
        val second = retainedVoice(secondSource, 65_000)
        button("Saved").performClick()
        drain()

        val cards = activity.savedRows("Voice")
        val defaultText = views(activity.conversation).filterIsInstance<TextView>().filter { it.isShown }
            .joinToString("\n") { it.text.toString() }
        for ((original, source) in listOf(first to firstSource, second to secondSource)) {
            assertTrue(cards.any {
                val spoken = it.createAccessibilityNodeInfo().contentDescription.toString()
                spoken.contains(original.id.take(8)) && spoken.contains(source.agent)
            })
            for (identity in listOf(original.id, source.receiver, source.project, source.target.controllerId, source.target.subjectId)) {
                assertFalse("Full identity belongs in details, not the default row: $identity", defaultText.contains(identity))
            }
            val row = voiceRow(original.id)
            val texts = views(row).filterIsInstance<TextView>().filter { it.isShown }.toList()
            assertTrue(texts.any { it.isAccessibilityHeading && it.text.toString() == source.name })
            assertTrue(texts.any { it.text.toString().contains(DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT)
                .format(Date(original.recordedAtMs))) })
            assertTrue(texts.any { it.text.toString() == activity.getString(R.string.phone_voice_choose) })
            for (action in texts.filterIsInstance<Button>()) {
                val node = action.createAccessibilityNodeInfo()
                assertTrue(action.isFocusable && node.isClickable)
                assertTrue(node.contentDescription.toString().startsWith(action.text.toString()))
                assertTrue(node.contentDescription.toString().contains(source.name))
                assertTrue(node.contentDescription.toString().contains(original.id.take(8)))
            }
            assertTrue(voiceRowButton(original.id, "Play original").parent === voiceRowButton(original.id, "Details").parent)
        }
        assertTrue(voiceRow(first.id) !== voiceRow(second.id))
        assertTrue(views(voiceRow(first.id)).filterIsInstance<TextView>().any { it.text.toString().contains("00:12") })
        assertTrue(views(voiceRow(second.id)).filterIsInstance<TextView>().any { it.text.toString().contains("01:05") })

        voiceRowButton(second.id, "Details").performClick()
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(dialog.isShowing)
        assertTrue(requireNotNull(dialog.window).attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        val details = requireNotNull(dialog.findViewById<TextView>(android.R.id.message))
        assertTrue(details.isShown)
        val detailText = details.createAccessibilityNodeInfo().text.toString()
        assertFalse(detailText.contains("Session ID"))
        assertTrue(detailText.contains("Subject key: ${secondSource.target.subjectId}"))
        for (identity in listOf(second.id, secondSource.name, secondSource.agent, secondSource.project, secondSource.receiver,
                secondSource.target.controllerId, secondSource.target.subjectId)) {
            assertTrue("Exact association must be available to TalkBack: $identity", detailText.contains(identity))
        }
        assertFalse(detailText.contains(first.id) || detailText.contains(firstSource.target.subjectId))
        dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse(dialog.isShowing)
        assertTrue(recordings().all { it.intent == PhoneVoiceIntent.UNDECIDED })
        assertEquals(0, VoiceScreenFixture.voiceSubmissions)

        val audioSource = DataSource.toDataSource(second.audio.absolutePath)
        ShadowMediaPlayer.addMediaInfo(audioSource, ShadowMediaPlayer.MediaInfo(65_000, 0))
        var player: ShadowMediaPlayer? = null
        ShadowMediaPlayer.setCreateListener { _, shadow -> player = shadow }
        try {
            voiceRowButton(second.id, "Play original").performClick()
            drain()
            assertEquals(audioSource, requireNotNull(player).dataSource)
            assertEquals(ShadowMediaPlayer.State.STARTED, requireNotNull(player).state)
            button("Stop playback").performClick()
        } finally {
            ShadowMediaPlayer.setCreateListener(null)
        }

        voiceRowButton(first.id, "Keep without transcription").performClick()
        drain()
        voiceRowButton(second.id, "Request transcription when available").performClick()
        drain()
        val records = recordings().associateBy { it.id }
        assertEquals(PhoneVoiceIntent.KEPT, records.getValue(first.id).intent)
        assertEquals(firstSource, records.getValue(first.id).source)
        assertEquals(PhoneVoiceIntent.REQUESTED, records.getValue(second.id).intent)
        assertEquals(secondSource, records.getValue(second.id).source)
        assertEquals(0, VoiceScreenFixture.voiceSubmissions) // The second recording belongs to a different receiver.
        assertEquals(0, VoiceScreenFixture.sends)
    }

    @Test fun localRowsKeepEveryStatusAndItsExistingActions() {
        val store = activity.voiceStore
        val source = PhoneOfflineSource(VoiceScreenFixture.grant.receiverIdentity,
            VoiceScreenFixture.target, "status Session", "agent", "/project")
        val statuses = mapOf(
            PhoneVoiceIntent.UNDECIDED to R.string.phone_voice_choose,
            PhoneVoiceIntent.KEPT to R.string.phone_voice_kept,
            PhoneVoiceIntent.REQUESTED to R.string.phone_voice_unavailable,
            PhoneVoiceIntent.ACCEPTED to R.string.phone_voice_job_accepted,
            PhoneVoiceIntent.READY to R.string.phone_voice_job_ready,
            PhoneVoiceIntent.RETRY_PENDING to R.string.phone_voice_job_retry_pending,
            PhoneVoiceIntent.CANCEL_PENDING to R.string.phone_voice_job_cancel_pending,
            PhoneVoiceIntent.CANCELLED to R.string.phone_voice_job_cancelled,
        )
        val expected = statuses.entries.mapIndexed { index, (intent, status) ->
            val target = source.copy(target = PhoneControlTarget(source.target.controllerId, "%032x".format(index + 1)))
            val original = retainedVoice(target, 1_000, requested = intent !in setOf(PhoneVoiceIntent.UNDECIDED, PhoneVoiceIntent.KEPT))
            val id = original.id
            if (intent in setOf(PhoneVoiceIntent.ACCEPTED, PhoneVoiceIntent.READY, PhoneVoiceIntent.RETRY_PENDING)) {
                assertTrue(store.markSubmitted(id) { true })
            }
            when (intent) {
                PhoneVoiceIntent.KEPT -> assertTrue(store.choose(id, false) { true })
                PhoneVoiceIntent.READY -> assertTrue(store.markReady(id) { true })
                PhoneVoiceIntent.RETRY_PENDING -> assertTrue(store.requestRetry(id, "77".repeat(16)) { true })
                PhoneVoiceIntent.CANCEL_PENDING, PhoneVoiceIntent.CANCELLED -> {
                    assertTrue(store.requestCancellationForDraft(target) { true })
                    if (intent == PhoneVoiceIntent.CANCELLED) assertTrue(store.markCancelled(id) { true })
                }
                else -> Unit
            }
            val actions = mutableSetOf("Details", "Play original")
            if (intent in setOf(PhoneVoiceIntent.UNDECIDED, PhoneVoiceIntent.KEPT)) actions.add("Request transcription when available")
            if (intent == PhoneVoiceIntent.UNDECIDED) actions.add("Keep without transcription")
            Triple(id, status, actions.toSet())
        }
        val oversize = retainedVoice(source, 1_000, bytes = 20L * 1024 * 1024 + 1)
        val unnamed = source.copy(name = "")
        val incomplete = store.begin(unnamed, activity.draftStore.id(unnamed), "33".repeat(32))
        File(activity.filesDir, "phone-voice-v1/damaged.voice").writeBytes(byteArrayOf(1))
        try {
            button("Saved").performClick()
            drain()
            activity.savedRows("Voice")
            assertTrue(views(activity.conversation).filterIsInstance<TextView>().any {
                it.isShown && it.text.toString() == activity.getString(R.string.phone_voice_damaged)
            })
            val cases = expected + listOf(
                Triple(oversize.id, R.string.phone_voice_too_large,
                    setOf("Details", "Play original", "Request transcription when available", "Keep without transcription")),
                Triple(incomplete.recording.id, R.string.phone_voice_incomplete, setOf("Details")),
            )
            for ((id, status, actions) in cases) {
                val texts = views(voiceRow(id)).filterIsInstance<TextView>().filter { it.isShown }.toList()
                assertTrue("Missing status for $id", texts.any { it.text.toString() == activity.getString(status) })
                assertEquals(actions, texts.filterIsInstance<Button>().map { it.text.toString() }.toSet())
            }
            assertTrue(views(voiceRow(incomplete.recording.id)).filterIsInstance<TextView>().any {
                it.isAccessibilityHeading && it.text.toString() == activity.getString(R.string.phone_voice_unnamed_session)
            })
            assertEquals(0, VoiceScreenFixture.voiceSubmissions)
            assertEquals(0, VoiceScreenFixture.sends)
        } finally {
            incomplete.lease.close()
        }
    }

    @Test fun recordingDetailsAreDismissedAndCannotBeReopenedFromAStaleRowOnScreenOff() {
        val source = PhoneOfflineSource(VoiceScreenFixture.grant.receiverIdentity,
            VoiceScreenFixture.target, "private Session", "agent", "/private/project")
        val original = retainedVoice(source, 1_000)
        button("Saved").performClick()
        drain()
        val details = voiceRowButton(original.id, "Details")
        details.performClick()
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(dialog.isShowing)
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(false)
        shadowOf(Looper.getMainLooper()).idle()
        drain()
        assertFalse(dialog.isShowing)
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().none {
            it.isShown && (it.text.toString().contains(original.id.take(8)) || it.text.toString().contains(source.project))
        })
        details.performClick()
        assertFalse(ShadowAlertDialog.getLatestAlertDialog().isShowing)
        assertThrows(java.security.GeneralSecurityException::class.java) { recordings() }
        assertEquals(0, VoiceScreenFixture.sends)
    }

    private fun retainedVoice(source: PhoneOfflineSource, durationMs: Long, requested: Boolean = false, bytes: Long = 4): CaptureRecord {
        val pending = activity.voiceStore.begin(source, activity.draftStore.id(source), "33".repeat(32))
        RandomAccessFile(pending.recording.file, "rw").use { it.setLength(bytes) }
        return activity.voiceStore.finish(pending, durationMs, requested)
    }

    private fun voiceRow(id: String): ViewGroup {
        val existing = views().filterIsInstance<TextView>().singleOrNull {
            it.isShown && it.text.toString().startsWith("Recording ${id.take(8)}")
        }
        if (existing != null) return existing.parent as ViewGroup
        activity.closeMenu()
        activity.savedRows("Voice").single { it.contentDescription.contains(id.take(8)) }.performClick()
        return views().filterIsInstance<TextView>().single {
            it.isShown && it.text.toString().startsWith("Recording ${id.take(8)}")
        }.parent as ViewGroup
    }

    private fun voiceRowButton(id: String, text: String): Button = views(voiceRow(id)).filterIsInstance<Button>()
        .single { it.text.toString() == text }

    private fun prepareArchivedEmptyDraft(): PhoneDraftStore {
        button("Sessions").performClick()
        drain()
        views().filterIsInstance<PhoneSessionCard>().single { views(it).showsSessionName("named session") }.performClick()
        drain()
        button("Reply").performClick()
        val input = views().filterIsInstance<android.widget.EditText>().single()
        input.setText("temporary")
        input.setText("")
        drain()
        val store = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val key = SecretKeySpec(VoiceScreenFixture.material, "AES")
        val draft = store.list(key).drafts.single()
        val row = PhoneVoiceRow("11111111-1111-4111-8111-111111111111", draft.source.target,
            draft.source.project, draft.source.agent, true, "completed", "")
        val text = "synthetic transcript"
        VoiceScreenFixture.archive = PhoneVoiceTranscript(row, draft.source.receiver, store.id(draft.source),
            requireNotNull(store.revision(draft, key)), text.toByteArray().size, text, PhoneVoicePage(0, 0, text))
        return store
    }

    private fun beginWithDummyAudio(): String {
        button("Record voice instruction").performClick()
        drain()
        val metadata = File(activity.filesDir, "voice-captures-v1").listFiles().orEmpty()
            .single { it.name.startsWith(".recording-") && it.name.endsWith(".json") }
        File(metadata.parentFile, metadata.name.removeSuffix(".json") + ".m4a").writeBytes(byteArrayOf(1, 2, 3, 4))
        return metadata.name.removePrefix(".recording-").removeSuffix(".json")
    }

    private fun recordings() = PhoneVoiceStore(activity) { SecretKeySpec(VoiceScreenFixture.material, "AES") }.list().records

    private fun drain() { repeat(12) { executor.runQueued(); shadowOf(Looper.getMainLooper()).idle() } }
    private fun views(root: View = activity.window.decorView): Sequence<View> {
        fun traverse(view: View): Sequence<View> = sequence {
            yield(view)
            if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(traverse(view.getChildAt(index)))
        }
        return traverse(root)
    }
    private fun button(text: String) = views().filterIsInstance<Button>().single { it.text.toString() == text }
}

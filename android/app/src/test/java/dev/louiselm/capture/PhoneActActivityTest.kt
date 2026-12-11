package dev.louiselm.capture

import android.app.KeyguardManager
import android.os.CancellationSignal
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.TextView
import java.security.MessageDigest
import java.security.Signature
import java.time.Duration
import java.util.concurrent.ExecutorService
import javax.crypto.spec.SecretKeySpec
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.android.controller.ActivityController
import org.robolectric.android.util.concurrent.PausedExecutorService
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.annotation.LooperMode
import org.robolectric.shadows.ShadowSystemClock
import org.robolectric.shadows.ShadowToast
import org.robolectric.util.ReflectionHelpers

private object ActPrompt {
    var count = 0
    var success: (() -> Unit)? = null
    var failure: ((Boolean) -> Unit)? = null
}

private object ActPairing {
    var config: PairingConfig? = null
    var binding = "fixture-pairing"
    var failNextLoad = false
}

@Implements(PairingStore::class, isInAndroidSdk = false)
class ActPairingFixture {
    @Implementation(methodName = "load")
    internal fun load(): PairingConfig? {
        if (ActPairing.failNextLoad) {
            ActPairing.failNextLoad = false
            throw SecurityException("temporary fixture pairing failure")
        }
        return ActPairing.config
    }

    @Implementation
    fun binding(): String? = ActPairing.binding.takeIf { ActPairing.config != null }
}

@Implements(PhoneControlAuthenticator::class, isInAndroidSdk = false)
class ActPromptFixture {
    @Implementation
    fun start(signing: Signature, success: (Signature?) -> Unit, error: (Boolean) -> Unit): CancellationSignal {
        ActPrompt.count++
        ActPrompt.success = { (signing as AuthGatedSignature).authenticated = true; success(signing) }
        ActPrompt.failure = error
        return CancellationSignal()
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], shadows = [ActPairingFixture::class, ActPromptFixture::class,
    PhoneScreenLocalKeyFixture::class], instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneActActivityTest {
    private lateinit var screen: ActivityController<PhoneControlActivity>
    private lateinit var activity: PhoneControlActivity
    private lateinit var executor: PausedExecutorService
    private lateinit var client: PhoneControlClient
    private lateinit var pending: PendingPhoneActionStore
    private val controller = "ab".repeat(16)
    private val subject = "cd".repeat(16)
    private val records = mutableMapOf<String, PhoneActionRecord>()
    private val sentPeriods = mutableListOf<String>()
    private val endedPeriods = mutableListOf<String>()
    private var readOpens = 0
    private var actOpens = 0
    private var pageReads = 0
    private var pageFailure: PhoneControlOutcome? = null
    private var actFailure: PhoneControlOutcome? = null
    private lateinit var grant: PhoneControlGrant

    @Before
    fun prepare() {
        ActPrompt.count = 0
        ActPrompt.success = null
        ActPrompt.failure = null
        ActPairing.config = PairingConfig("https://example.invalid", "aa".repeat(32), "device", "credential")
        ActPairing.binding = "fixture-pairing"
        ActPairing.failNextLoad = false
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions("${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        val config = requireNotNull(PairingStore(app).load())
        val act = phoneControlWorkingKey()
        val keys = object : TestPhoneControlKeyAccess() {
            override fun enrollmentPublicKey() = publicKey()
            override fun publicKey() = phoneControlPublicKey(act.public)
            override fun signingOperation(): Signature = AuthGatedSignature().apply { initSign(act.private) }
        }
        grant = PhoneControlGrant("11".repeat(16), 1, config.receiverIdentitySha256, phoneControlPairingBinding(config),
            phoneControlHex(MessageDigest.getInstance("SHA-256").digest(keys.publicKey())), TEST_PHONE_READ_KEY_HASH)
        PhoneControlStore(app).saveGrant(grant)
        var initialized = false
        val secret = SecretKeySpec(ByteArray(32) { 8 }, "AES")
        pending = PendingPhoneActionStore(app, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        })
        client = PhoneControlClient(app, keys) { _, path, body, maySend ->
            assertTrue(Looper.myLooper() != Looper.getMainLooper())
            assertTrue(maySend())
            when (path) {
                "challenge" -> PhoneControlReply.Challenge(grant.grantId, grant.revision, grant.receiverIdentity,
                    "33".repeat(16), "44".repeat(32), 1000)
                "unlock" -> {
                    val read = body.getJSONObject("proof").getString("enrolled_key_hash") == grant.readKeyHash
                    val id = if (read) (++readOpens).toString(16).padStart(32, '0')
                        else (++actOpens + 100).toString(16).padStart(32, '0')
                    PhoneControlReply.Unlocked(grant.grantId, grant.revision, id, 1000, 2000, !read)
                }
                "end" -> {
                    val id = body.getString("period_id")
                    endedPeriods += id
                    parsePhoneControlReply("""{"v":1,"type":"ended","period_id":"$id"}""".toByteArray())
                }
                "request" -> {
                    val request = body.getJSONObject("request")
                    val operation = request.getString("operation_id")
                    val period = request.getString("period_id")
                    when (request.getInt("action")) {
                        48 -> PhoneControlReply.ControllerList(operation, listOf(controller), "")
                        49 -> PhoneControlReply.SessionList(controller, operation,
                            listOf(PhoneControlSessionSummary(subject, "Act target", "codex", "/project", "ready", false)), "")
                        1 -> {
                            pageReads++
                            val failure = pageFailure
                            pageFailure = null
                            if (failure != null) PhoneControlReply.Failure(failure)
                            else PhoneControlReply.SessionPage(controller, subject, operation, 1, "ready",
                                listOf(PhoneControlEntry.Message(1, "assistant", "Ready", false)), 0, true,
                                PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false))
                        }
                        2 -> records[request.getString("payload").removePrefix("00")]?.let { PhoneControlReply.ActionHistory(operation, it) }
                            ?: PhoneControlReply.ActionHistoryPage(operation, emptyList(), "")
                        3 -> {
                            assertEquals((actOpens + 100).toString(16).padStart(32, '0'), period)
                            assertTrue(period !in endedPeriods)
                            val retained = pending.pending().single { it.operationId == operation }
                            assertEquals(period, retained.periodId)
                            sentPeriods += period
                            actFailure?.let { return@PhoneControlClient PhoneControlReply.Failure(it) }
                            val digest = "66".repeat(32)
                            val record = PhoneActionRecord(operation, grant.receiverIdentity, controller, subject, 3,
                                retained.payloadHash, grant.grantId, grant.revision, period, retained.expectedRevision,
                                1, 2, PhoneActionState.COMPLETED, digest, digest, digest, digest)
                            records[operation] = record
                            PhoneControlReply.ActionHistory(operation, record)
                        }
                        else -> error("Unexpected action")
                    }
                }
                else -> error("Unexpected endpoint $path")
            }
        }
        open()
    }

    private fun open() {
        screen = Robolectric.buildActivity(PhoneControlActivity::class.java)
        activity = screen.get()
        ReflectionHelpers.getField<ExecutorService>(activity, "networkExecutor").shutdown()
        executor = PausedExecutorService()
        ReflectionHelpers.setField(activity, "networkExecutor", executor)
        screen.create()
        ReflectionHelpers.setField(activity, "client", client)
        ReflectionHelpers.setField(activity, "pendingActionsStore", pending)
        screen.start().resume().visible()
        drain()
        select()
    }

    private fun select() {
        button("Act target", prefix = true).performClick()
        drain()
    }

    private fun drain() = repeat(12) { executor.runAll(); shadowOf(Looper.getMainLooper()).idle() }

    private fun visible(view: View): Sequence<View> = sequence {
        if (view.isShown) yield(view)
        if (view is ViewGroup) for (i in 0 until view.childCount) yieldAll(visible(view.getChildAt(i)))
    }

    private fun button(label: String, prefix: Boolean = false) = visible(activity.window.decorView).filterIsInstance<Button>()
        .single { if (prefix) it.text.toString().startsWith(label) else it.text.toString() == label }

    private fun input() = visible(activity.window.decorView).filterIsInstance<EditText>().single()

    private fun send(text: String) {
        input().setText(text)
        drain()
        val send = button(activity.getString(R.string.phone_send))
        assertTrue("Send must be enabled without Act authority", send.isEnabled)
        send.performClick()
        drain()
    }

    private fun authenticate() {
        requireNotNull(ActPrompt.success).invoke()
        drain()
    }

    @After
    fun close() {
        if (!activity.isDestroyed) screen.close()
        executor.runAll()
        shadowOf(Looper.getMainLooper()).idle()
        executor.shutdownNow()
    }

    @Test
    fun firstSendAuthenticatesBeforeReservationAndSecondUsesTheSameActPeriod() {
        assertEquals(0, ActPrompt.count)
        assertTrue(visible(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text == "Fingerprint needed to act." })
        send("first explicit instruction")
        assertEquals(1, ActPrompt.count)
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertTrue(sentPeriods.isEmpty())
        assertEquals("first explicit instruction", input().text.toString())
        assertFalse(visible(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text == activity.getString(R.string.phone_submission_heading) })
        authenticate()
        assertEquals(1, sentPeriods.size)
        assertTrue(visible(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString().contains("5 min left") })
        send("second explicit instruction")
        assertEquals(1, ActPrompt.count)
        assertEquals(1, actOpens)
        assertEquals(listOf(sentPeriods.first(), sentPeriods.first()), sentPeriods)
    }

    @Test
    fun sendDuringPassivePageRefreshStillAuthenticatesBeforeReservation() {
        input().setText("send during refresh")
        drain()
        val send = button(activity.getString(R.string.phone_send))
        val reads = pageReads
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        executor.runAll() // Passive refresh has received a page; its UI completion is still queued.
        assertTrue(pageReads > reads)
        assertTrue(send.isEnabled)
        assertTrue(send.performClick())
        drain()
        assertEquals(1, ActPrompt.count)
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertTrue(sentPeriods.isEmpty())
        authenticate()
        assertEquals(1, sentPeriods.size)
    }

    @Test
    fun sendAfterReadExpiresBeforeUiRefreshReportsNotSentAndRequiresAnotherTap() {
        val text = "retain after read expiry"
        input().setText(text)
        drain()
        val send = button(activity.getString(R.string.phone_send))
        val read = requireNotNull(activity.authority.period)
        val remaining = read.remainingMs(SystemClock.elapsedRealtime())
        assertTrue(remaining > 0)
        assertTrue(send.isEnabled)
        // Elapsed time moves before the posted expiry callback can update the visible controls.
        ShadowSystemClock.advanceBy(Duration.ofMillis(remaining + 1))
        assertTrue("Send is still visibly enabled", send.isEnabled)
        assertTrue(send.performClick())
        assertEquals(text, input().text.toString())
        assertEquals(0, ActPrompt.count)
        assertEquals(0, actOpens)
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertTrue(sentPeriods.isEmpty())
        assertTrue(records.isEmpty())
        val refusal = activity.getString(R.string.phone_act_read_not_sent)
        assertTrue(activity.statusView.text.toString(), activity.statusView.text.contains(refusal))
        assertEquals(refusal, ShadowToast.getTextOfLatestToast())
        assertFalse(send.isEnabled)

        drain()
        assertEquals(2, readOpens)
        assertEquals(text, input().text.toString())
        assertTrue("Read recovery must not erase the refusal", activity.statusView.text.contains(refusal))
        assertEquals(0, ActPrompt.count)
        assertEquals(0, actOpens)
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertTrue(sentPeriods.isEmpty())

        val retry = button(activity.getString(R.string.phone_send))
        assertTrue(retry.isEnabled)
        assertTrue(retry.performClick())
        drain()
        assertEquals(1, ActPrompt.count)
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertTrue(sentPeriods.isEmpty())
        authenticate()
        assertEquals(1, sentPeriods.size)
        assertFalse(activity.statusView.text.contains(refusal))
    }

    @Test
    fun cancelledAndFailedAuthenticationKeepTheTextAndReserveNothing() {
        send("retain this text")
        val late = requireNotNull(ActPrompt.success)
        requireNotNull(ActPrompt.failure).invoke(true)
        drain()
        late()
        drain()
        assertEquals("retain this text", input().text.toString())
        assertFalse(visible(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text == activity.getString(R.string.phone_submission_heading) })
        assertTrue(activity.statusView.text.contains("not sent", ignoreCase = true))
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertTrue(sentPeriods.isEmpty())
        send("still retain this text")
        requireNotNull(ActPrompt.failure).invoke(false)
        drain()
        assertEquals("still retain this text", input().text.toString())
        assertFalse(visible(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text == activity.getString(R.string.phone_submission_heading) })
        assertTrue(activity.statusView.text.contains("not sent", ignoreCase = true))
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertEquals(0, actOpens)
    }

    @Test
    fun actPeriodSurvivesScreenOffButExpiresAndCanBeExplicitlyEnded() {
        send("first")
        authenticate()
        val oldPeriod = sentPeriods.single()
        screen.pause()
        val power = shadowOf(activity.getSystemService(PowerManager::class.java))
        power.turnScreenOn(false)
        drain()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(1))
        power.turnScreenOn(true)
        screen.resume()
        drain()
        if (visible(activity.window.decorView).filterIsInstance<Button>().any { it.text.toString().startsWith("Act target") }) select()
        send("after phone unlock")
        assertEquals(1, ActPrompt.count)
        assertEquals(oldPeriod, sentPeriods.last())
        button("Lock actions").performClick()
        drain()
        assertEquals(listOf(oldPeriod), endedPeriods)
        send("after Lock actions")
        assertEquals(2, ActPrompt.count)
        authenticate()
        assertFalse(oldPeriod == sentPeriods.last())
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(6))
        drain()
        send("after idle")
        assertEquals(3, ActPrompt.count)
    }

    private fun refreshReading() {
        drain()
        if (activity.authority.period == null) {
            button(activity.getString(R.string.phone_refresh)).performClick()
            drain()
        }
        if (visible(activity.window.decorView).filterIsInstance<Button>().any { it.text.toString().startsWith("Act target") }) select()
        assertTrue(visible(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString() == activity.getString(R.string.phone_agent_message, "Ready") })
    }

    private fun assertSecondSendUsesOriginalActPeriod() {
        val original = sentPeriods.single()
        refreshReading()
        send("after read recovery")
        assertEquals("read recovery must not request another fingerprint", 1, ActPrompt.count)
        assertEquals(listOf(original, original), sentPeriods)
        assertTrue(endedPeriods.isEmpty())
    }

    @Test
    fun resumeStatusFailureClearsReadingWithoutEndingActPeriod() {
        send("before resume")
        authenticate()
        val read = requireNotNull(activity.authority.period)
        screen.pause()
        ActPairing.failNextLoad = true
        screen.resume()
        executor.runAll()
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse("the resume status check failed", ActPairing.failNextLoad)
        assertFalse(read.isActive(SystemClock.elapsedRealtime()))
        assertNull(activity.authority.period)
        assertEquals(0, activity.conversation.childCount)
        drain()
        assertEquals("resume retries reading silently", 2, readOpens)
        assertSecondSendUsesOriginalActPeriod()
    }

    @Test
    fun readExpiryBetweenPageReplyAndUiDeliveryDoesNotEndActPeriod() {
        // The read lease is older than the Act period opened by the first Send.
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(4))
        drain()
        send("before read expiry")
        authenticate()
        val read = requireNotNull(activity.authority.period)
        val act = requireNotNull(activity.authority.actPeriod)
        val deadline = SystemClock.elapsedRealtime() + act.remainingMs(SystemClock.elapsedRealtime())
        val reads = pageReads
        button(activity.getString(R.string.phone_refresh)).performClick()
        executor.runAll() // A real client page reply is queued, but not yet displayed.
        assertTrue(pageReads > reads)
        val remaining = read.remainingMs(SystemClock.elapsedRealtime())
        assertTrue(remaining in 1 until act.remainingMs(SystemClock.elapsedRealtime()))
        ShadowSystemClock.advanceBy(Duration.ofMillis(remaining + 1))
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse(read.isActive(SystemClock.elapsedRealtime()))
        assertNull(activity.authority.period)
        assertEquals(0, activity.conversation.childCount)
        drain()
        assertEquals("the expired read lease is silently replaced", 2, readOpens)
        assertEquals("reading must not extend the Act deadline", deadline,
            SystemClock.elapsedRealtime() + act.remainingMs(SystemClock.elapsedRealtime()))
        assertSecondSendUsesOriginalActPeriod()
    }

    @Test
    fun scopedReadDenialDoesNotEndActPeriod() {
        send("before scoped denial")
        authenticate()
        pageFailure = PhoneControlOutcome.OUT_OF_SCOPE
        button(activity.getString(R.string.phone_refresh)).performClick()
        drain()
        assertNull(activity.authority.period)
        assertEquals(0, activity.conversation.childCount)
        assertSecondSendUsesOriginalActPeriod()
    }

    @Test
    fun revokedReadDropsActKeyImmediately() {
        send("before revocation")
        authenticate()
        val act = requireNotNull(activity.authority.actPeriod)
        pageFailure = PhoneControlOutcome.REVOKED
        button(activity.getString(R.string.phone_refresh)).performClick()
        drain()
        assertFalse(act.isActive(SystemClock.elapsedRealtime()))
        assertNull(activity.authority.actPeriod)
        assertNull(PhoneControlStore(activity).grant())
        assertTrue(endedPeriods.isEmpty()) // The grant is no longer valid for End.
        assertEquals(1, sentPeriods.size)
    }

    @Test
    fun unpairingOnResumeDropsActKeyImmediately() {
        send("before unpairing")
        authenticate()
        val act = requireNotNull(activity.authority.actPeriod)
        screen.pause()
        ActPairing.config = null
        screen.resume()
        drain()
        assertFalse(act.isActive(SystemClock.elapsedRealtime()))
        assertNull(activity.authority.actPeriod)
        assertNull(PhoneControlStore(activity).grant())
        assertTrue(endedPeriods.isEmpty())
    }

    @Test
    fun changedGrantOnResumeDropsActKeyImmediately() {
        send("before grant revision change")
        authenticate()
        val act = requireNotNull(activity.authority.actPeriod)
        screen.pause()
        grant = grant.copy(revision = grant.revision + 1)
        PhoneControlStore(activity).saveGrant(grant)
        screen.resume()
        drain()
        assertFalse(act.isActive(SystemClock.elapsedRealtime()))
        assertNull(activity.authority.actPeriod)
        assertTrue(endedPeriods.isEmpty())
    }

    @Test
    fun changedGrantWhileReadingIsUnavailableDropsActBeforeNextSend() {
        send("before grant replacement")
        authenticate()
        val act = requireNotNull(activity.authority.actPeriod)
        pageFailure = PhoneControlOutcome.OUT_OF_SCOPE
        button(activity.getString(R.string.phone_refresh)).performClick()
        drain()
        assertTrue(act.isActive(SystemClock.elapsedRealtime()))
        assertNull(activity.authority.period)
        grant = grant.copy(grantId = "12".repeat(16))
        PhoneControlStore(activity).saveGrant(grant)
        refreshReading()
        assertEquals(grant, requireNotNull(activity.authority.period).grant)
        assertFalse(act.isActive(SystemClock.elapsedRealtime()))
        assertNull(activity.authority.actPeriod)
        assertTrue(endedPeriods.isEmpty())
        send("after grant replacement")
        assertEquals(2, ActPrompt.count)
        assertEquals(1, sentPeriods.size)
    }

    @Test
    fun pairingBindingChangeDuringPageLoadEndsActEvenIfGrantStillMatches() {
        send("before binding change")
        authenticate()
        val act = requireNotNull(activity.authority.actPeriod)
        val reads = pageReads
        button(activity.getString(R.string.phone_refresh)).performClick()
        executor.runAll()
        assertTrue(pageReads > reads)
        ActPairing.binding = "changed-fixture-pairing"
        drain()
        assertFalse(act.isActive(SystemClock.elapsedRealtime()))
        assertNull(activity.authority.actPeriod)
        assertEquals(listOf(act.periodId), endedPeriods)
        refreshReading()
        send("after binding change")
        assertEquals(2, ActPrompt.count)
        assertEquals(1, sentPeriods.size)
    }

    @Test
    fun expiredActRefusalDiscardsKeyWithoutEndingReading() {
        send("before Act refusal")
        authenticate()
        val act = requireNotNull(activity.authority.actPeriod)
        val read = requireNotNull(activity.authority.period)
        actFailure = PhoneControlOutcome.EXPIRED
        send("receiver refuses expired Act period")
        assertEquals(listOf(act.periodId, act.periodId), sentPeriods)
        assertNull(activity.authority.actPeriod)
        assertFalse(act.isActive(SystemClock.elapsedRealtime()))
        assertTrue(read.isActive(SystemClock.elapsedRealtime()))
        assertEquals(listOf(act.periodId), endedPeriods)
    }

    @Test
    fun lockDuringPromptOrQueuedProofPreventsLateAction() {
        send("not while locked")
        val late = requireNotNull(ActPrompt.success)
        button("Lock actions").performClick()
        late()
        drain()
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertTrue(sentPeriods.isEmpty())
        assertEquals(0, actOpens)

        send("also not while locked")
        requireNotNull(ActPrompt.success).invoke()
        executor.runAll() // Proof accepted on the receiver; main-thread delivery still queued.
        assertEquals(1, actOpens)
        button("Lock actions").performClick()
        drain()
        assertEquals(1, endedPeriods.size)
        assertEquals("also not while locked", input().text.toString())
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertTrue(sentPeriods.isEmpty())
    }

    @Test
    fun promptTimeoutAndLateCallbackDoNotReserveAnAction() {
        send("retain on timeout")
        val late = requireNotNull(ActPrompt.success)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(2))
        late()
        drain()
        assertEquals("retain on timeout", input().text.toString())
        assertTrue(activity.statusView.text.contains("not sent", ignoreCase = true))
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertEquals(0, actOpens)
    }

    @Test
    fun successfulActInteractionRenewsIdleButOrdinaryReadDoesNot() {
        send("first real action")
        authenticate()
        val period = sentPeriods.single()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(4))
        drain()
        send("renew the Act period")
        assertEquals(1, ActPrompt.count)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(4))
        drain()
        button(activity.getString(R.string.phone_refresh)).performClick()
        drain()
        assertEquals(period, sentPeriods.last())
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(2))
        drain()
        send("after read-only interaction")
        assertEquals(2, ActPrompt.count)
        assertEquals(2, sentPeriods.size)
    }

    @Test
    fun freshProcessRequiresProofAgainEvenWithTheSameEnrollment() {
        send("before process restart")
        authenticate()
        screen.close()
        executor.runAll()
        shadowOf(Looper.getMainLooper()).idle()
        executor.shutdownNow()
        val app = RuntimeEnvironment.getApplication() as CaptureApplication
        app.phoneAct.lock()
        // Replace the process-owned state as a fresh Application would.
        ReflectionHelpers.setField(app, "phoneAct", PhoneActState())
        open()
        send("after process restart")
        assertEquals(2, ActPrompt.count)
        assertEquals(1, sentPeriods.size)
        authenticate()
        assertEquals(2, sentPeriods.size)
        assertFalse(sentPeriods.first() == sentPeriods.last())
    }

    @Test
    fun lateAuthenticationAfterDestructionDoesNotReserveOrSend() {
        send("do not send after destruction")
        val late = requireNotNull(ActPrompt.success)
        screen.close()
        late()
        drain()
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertTrue(sentPeriods.isEmpty())
        assertEquals(0, actOpens)
    }
}

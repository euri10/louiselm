package dev.louiselm.capture

import android.app.KeyguardManager
import android.graphics.Color
import android.graphics.Rect
import android.graphics.drawable.GradientDrawable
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
import org.robolectric.annotation.GraphicsMode
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.annotation.LooperMode
import org.robolectric.shadows.ShadowAlertDialog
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
    private var challenges = 0
    private var unknownGrant = false
    private var unlockFailure: PhoneControlOutcome? = null
    private var historyFailure: PhoneControlOutcome? = null
    private var pageFailure: PhoneControlOutcome? = null
    private var actFailure: PhoneControlOutcome? = null
    private var afterReservation: (() -> Unit)? = null
    private var refuseBeforeBody = false
    private var operate = true
    private var holdingTurn = false
    private val turn = "ef".repeat(16)
    private val waiting = listOf(PhoneQueueEntry("01".repeat(16), "first waiting", false),
        PhoneQueueEntry("02".repeat(16), "second waiting", false))
    private val replacementPosts = mutableListOf<PendingPhoneAction>()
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
        }, syncFile = { descriptor ->
            descriptor.sync()
            val hook = afterReservation
            afterReservation = null
            hook?.invoke()
        })
        client = PhoneControlClient(app, keys) { config, path, body, maySend ->
            assertTrue(Looper.myLooper() != Looper.getMainLooper())
            assertTrue(maySend())
            when (path) {
                "challenge" -> {
                    challenges++
                    if (unknownGrant) PhoneControlReply.Failure(PhoneControlOutcome.REVOKED)
                    else PhoneControlReply.Challenge(grant.grantId, grant.revision, grant.receiverIdentity,
                        "33".repeat(16), "44".repeat(32), 1000)
                }
                "unlock" -> {
                    unlockFailure?.let { return@PhoneControlClient PhoneControlReply.Failure(it) }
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
                        48 -> PhoneControlReply.ControllerList(operation, listOf(controller), "", PhoneEditorState.RUNNING, "ab".repeat(16))
                        49 -> PhoneControlReply.SessionList(controller, operation,
                            listedSessions(), "", 1, false, 0, operate)
                        14 -> {
                            closePosts++
                            if (acceptClose) {
                                val item = pending.pending().single()
                                val digest = "66".repeat(32)
                                records[operation] = PhoneActionRecord(operation, grant.receiverIdentity, controller,
                                    subject, 14, item.payloadHash, grant.grantId, grant.revision, period, 1, 1, 2,
                                    PhoneActionState.ACCEPTED, digest, digest, "", "")
                            }
                            assertEquals(1, request.getInt("interaction"))
                            assertEquals(subject, request.getString("subject_id"))
                            PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE)
                        }
                        1 -> {
                            pageReads++
                            val failure = pageFailure
                            pageFailure = null
                            if (failure != null) PhoneControlReply.Failure(failure)
                            else PhoneControlReply.SessionPage(controller, subject, operation,
                                if (holdingTurn) 6 else 1, if (holdingTurn) "prompting" else "ready",
                                listOf(PhoneControlEntry.Message(1, "assistant", "Ready", false)), 0, true,
                                PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false),
                                currentPermission = if (closeFixture && holdingTurn) PhoneCurrentPermission("Read", listOf("Allow"), false) else null,
                                queue = if (holdingTurn) PhoneSessionQueue(6, false, false, waiting,
                                    PhoneQueueActive(PhoneQueueEntry("03".repeat(16), "held original", false), "dispatched"), null) else if (closeFixture)
                                    PhoneSessionQueue(0, false, false, emptyList(), null, null) else null,
                                unreadTurnId = turn.takeIf { closeFixture && !holdingTurn },
                                answerSeq = 1L.takeIf { closeFixture && !holdingTurn },
                                stopTurnId = turn.takeIf { holdingTurn }, operateSessions = operate)
                        }
                        2 -> {
                            historyReads++
                            historyFailure?.let { PhoneControlReply.Failure(it) }
                                ?: records[request.getString("payload").removePrefix("00")]?.let { PhoneControlReply.ActionHistory(operation, it) }
                                ?: PhoneControlReply.ActionHistoryPage(operation, records.values.toList(), "")
                        }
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
                        10 -> {
                            val retained = pending.pending().single { it.operationId == operation }
                            assertEquals(6L, retained.expectedRevision)
                            assertEquals(phoneControlHex(phoneControlReplacementPayload(turn, "reviewed replacement")),
                                request.getString("payload"))
                            if (refuseBeforeBody) {
                                // The final transport authority check refuses before obtaining a connection.
                                // Exercise the real HTTP implementation without opening any network socket.
                                return@PhoneControlClient PinnedHttps.phoneControl(config, path, body) { false }
                            }
                            replacementPosts.add(retained)
                            actFailure?.let { return@PhoneControlClient PhoneControlReply.Failure(it) }
                            val digest = "66".repeat(32)
                            val record = PhoneActionRecord(operation, grant.receiverIdentity, controller, subject, 10,
                                retained.payloadHash, grant.grantId, grant.revision, period, retained.expectedRevision,
                                1, 2, PhoneActionState.ACCEPTED, digest, digest, "", "",
                                PhoneReplacementLink(turn, null, null))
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

    private var historyReads = 0
    private var acceptClose = false
    private var closePosts = 0
    private var closeFixture = false
    private var listedSubject: String? = subject
    private var otherSessions = 0

    private fun listedSessions() = buildList {
        val status = if (closeFixture && holdingTurn) "waiting_permission" else "ready"
        for (index in 1..otherSessions) {
            add(PhoneControlSessionSummary(index.toString(16).padStart(32, '0'), "Map review $index", "codex",
                "/atlas", status, false, nameTruncated = false, localId = "map-$index"))
        }
        listedSubject?.let {
            add(PhoneControlSessionSummary(it, "Act target", "codex", "/project", status, false,
                nameTruncated = false, localId = if (closeFixture) "session-3" else null))
        }
    }

    private fun open(selectTarget: Boolean = true) {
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
        if (selectTarget) select()
    }

    private fun homeCard(): PhoneSessionCard {
        closeFixture = true
        activity.returnToSessions()
        drain()
        return actCards().single()
    }

    private fun talkBackClose(card: PhoneSessionCard) {
        val action = card.createAccessibilityNodeInfo().actionList.single { it.label == "Close session-3 (Act target)" }
        assertTrue(card.performAccessibilityAction(action.id, null))
        drain()
    }

    @Test
    @Config(qualifiers = "en-rUS-w412dp-h860dp-port-notnight-mdpi")
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun closeResultAtBottomLight() = checkBottomResult("light")

    @Test
    @Config(qualifiers = "en-rUS-w412dp-h860dp-port-night-mdpi")
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun closeResultAtBottomDark() = checkBottomResult("dark")

    @Test
    @Config(qualifiers = "en-rUS-w412dp-h860dp-port-notnight-mdpi")
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun closeResultAtBottomLightLarge() = atDoubleSize { checkBottomResult("light") }

    @Test
    @Config(qualifiers = "en-rUS-w412dp-h860dp-port-night-mdpi")
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun closeResultAtBottomDarkLarge() = atDoubleSize { checkBottomResult("dark") }

    private fun bottomCard(): PhoneSessionCard {
        otherSessions = 19
        val card = homeCard()
        assertEquals(20, activity.sessionScreen.browsePage?.rows?.size)
        layoutHome()
        activity.scroll.scrollTo(0, activity.scroll.getChildAt(0).height)
        assertTrue(activity.scroll.scrollY > 0 && !activity.scroll.canScrollVertically(1))
        assertTrue(card.getLocalVisibleRect(Rect()))
        return card
    }

    private fun layoutHome() {
        val root = activity.findViewById<ViewGroup>(android.R.id.content).getChildAt(0) as ViewGroup
        root.getChildAt(0).pad(0, 30, 0, 24)
        root.measure(View.MeasureSpec.makeMeasureSpec(412, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(860, View.MeasureSpec.EXACTLY))
        root.layout(0, 0, 412, 860)
    }

    private fun pictureAtBottom(name: String) {
        val y = activity.scroll.scrollY
        activity.savedPicture(name, bottom = true)
        activity.scroll.scrollTo(0, y)
    }

    private fun message(text: String) = visible(activity.window.decorView).filterIsInstance<TextView>()
        .singleOrNull { it.text.toString() == text }

    private fun checkBar(text: String) {
        layoutHome()
        val view = requireNotNull(message(text)) { text }
        val background = activity.sessionScreen.results.bar.background as GradientDrawable
        assertEquals(Color.BLACK or PALE, background.color?.defaultColor)
        assertEquals(Color.BLACK or INK, view.currentTextColor)
        if (activity.resources.configuration.fontScale == 2f) {
            assertTrue("The bar must scale with the cards", view.textSize > view.dp(24))
        }
        val bounds = Rect()
        assertTrue("Result off screen: $text", view.getGlobalVisibleRect(bounds))
        assertEquals(view.height, bounds.height())
        assertEquals(view.width, bounds.width())
        val footer = Rect()
        assertTrue(activity.capture.footer.getGlobalVisibleRect(footer))
        assertTrue(bounds.bottom <= footer.top)
        val node = view.createAccessibilityNodeInfo()
        assertEquals(View.ACCESSIBILITY_LIVE_REGION_POLITE, node.liveRegion)
        assertEquals(text, node.text.toString())
    }

    private fun atDoubleSize(check: () -> Unit) {
        RuntimeEnvironment.setFontScale(2f)
        try {
            reopen()
            check()
        } finally {
            RuntimeEnvironment.setFontScale(1f)
        }
    }

    private fun checkBottomResult(mode: String) {
        val card = bottomCard()
        fun top() = IntArray(2).also(card::getLocationOnScreen)[1]
        val original = top()
        talkBackClose(card)
        authenticate()
        layoutHome()
        val checkingPosition = top()
        pictureAtBottom("$mode-checking")
        val attempt = pending.pending().single()
        records[attempt.operationId] = PhoneActionRecord(attempt.operationId, grant.receiverIdentity, controller,
            subject, 14, attempt.payloadHash, grant.grantId, grant.revision, attempt.periodId, 1, 1, 2,
            PhoneActionState.FENCED_NO_EFFECT, "66".repeat(32), "", "", "")
        activity.reconciliation.scheduleReconciliation(0)
        drain()
        layoutHome()
        val position = top()
        pictureAtBottom("$mode-refused")
        val text = activity.getString(R.string.session_close_refused)
        checkBar(text)
        assertEquals("Checking moved the card", original, checkingPosition)
        assertEquals("Closing moved the card", original, position)
        // A new scan and retirement of the local fence must not clear the result.
        otherSessions--
        activity.sessionScreen.sessionsChanged()
        activity.reconciliation.scheduleReconciliation(0)
        drain()
        assertTrue(pending.pending().isEmpty())
        checkBar(text)
        activity.scroll.scrollTo(0, activity.scroll.getChildAt(0).height)
        val bounds = Rect()
        assertTrue(card.getLocalVisibleRect(bounds))
        assertEquals(card.height, bounds.height())
        val dismiss = button("Dismiss message")
        assertTrue(dismiss.width >= dismiss.dp(48) && dismiss.height >= dismiss.dp(48))
        assertEquals("Dismiss message", dismiss.createAccessibilityNodeInfo().contentDescription)
        dismiss.performClick()
        drain()
        assertNull(message(text))
        assertEquals(1, closePosts)
    }

    @Test
    @Config(qualifiers = "en-rUS-w412dp-h860dp-port-mdpi")
    fun closeCancellationAtBottomSendsNothing() {
        talkBackClose(bottomCard())
        requireNotNull(ActPrompt.failure).invoke(true)
        drain()
        checkBar(activity.getString(R.string.phone_auth_cancelled))
        assertEquals(0, closePosts)
    }

    @Test
    @Config(qualifiers = "en-rUS-w412dp-h860dp-port-mdpi")
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun closeCompletesPromptly() = checkCloseDelay(false)

    @Test
    @Config(qualifiers = "en-rUS-w412dp-h860dp-port-night-mdpi")
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun closeCompletesPromptlyAcrossBusyCheck() = checkCloseDelay(true)

    @Test
    @Config(qualifiers = "en-rUS-w412dp-h860dp-port-mdpi")
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun closeCompletesPromptlyLarge() = atDoubleSize { checkCloseDelay(false) }

    @Test
    @Config(qualifiers = "en-rUS-w412dp-h860dp-port-night-mdpi")
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun closeCompletesPromptlyAcrossBusyCheckLarge() = atDoubleSize { checkCloseDelay(true) }

    private fun checkCloseDelay(busy: Boolean) {
        acceptClose = true
        talkBackClose(bottomCard())
        authenticate()
        val accepted = records.values.single()
        assertEquals(PhoneActionState.ACCEPTED, activity.reconciliation.evidence[accepted.operationId]?.state)
        assertTrue(actCards().single().contentDescription.contains("Closing"))
        fun tick() {
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(500))
            drain()
        }
        fun done() = visible(activity.window.decorView).filterIsInstance<TextView>().any {
            it.text == "session-3 (Act target) closed."
        }
        listedSubject = null
        otherSessions = 20
        if (busy) {
            activity.sessionScreen.sessionsChanged()
            drain()
            assertFalse(actCards().any { it.target.subjectId == subject })
            assertFalse(done())
        }
        tick()
        activity.busy = busy
        tick()
        activity.busy = false
        val completed = phoneCloseEvidence("completed", accepted.operationId, subject)
        records[accepted.operationId] = accepted.copy(state = PhoneActionState.COMPLETED, evidence = completed,
            acceptedEvidence = phoneCloseEvidence("accepted", accepted.operationId, subject), completedEvidence = completed)
        repeat(4) { tick() }
        assertTrue("No completion within two seconds", done())
        layoutHome()
        assertEquals(20, activity.sessionScreen.browsePage?.rows?.size)
        pictureAtBottom(if (activity.resources.configuration.isNightModeActive) "dark-success" else "light-success")
        checkBar("session-3 (Act target) closed.")
        val settled = historyReads
        tick()
        assertEquals(settled, historyReads)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(6))
        assertFalse("Success must time out without another poll", done())
        drain()
        assertFalse(done())
        assertFalse(actCards().any { it.target.subjectId == subject })
        assertEquals(1, closePosts)
    }

    @Test
    fun closeChecksStopOnPause() = stopCloseChecks { screen.pause() }

    @Test
    fun closeChecksStopOnLock() = stopCloseChecks {
        shadowOf(activity.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(true)
    }

    private fun stopCloseChecks(leave: () -> Unit) {
        acceptClose = true
        talkBackClose(homeCard())
        authenticate()
        val reads = historyReads
        assertTrue(reads > 0)
        leave()
        if (!activity.foreground) assertNull(message("Checking whether session-3 (Act target) closed"))
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(2))
        drain()
        assertEquals(reads, historyReads)
        assertEquals(1, closePosts)
    }

    @Test
    fun closeQuietUsesActOnlyAfterTapAndChecksWithoutReplay() {
        val card = homeCard()
        talkBackClose(card)
        assertEquals(1, ActPrompt.count)
        assertTrue(pending.pendingForAdmission().isEmpty())
        requireNotNull(ActPrompt.failure).invoke(true)
        drain()
        assertTrue(pending.pendingForAdmission().isEmpty())
        talkBackClose(card)
        authenticate()
        assertEquals(1, closePosts)
        val attempt = pending.pending().single()
        assertEquals(14, attempt.action)
        assertEquals(subject, attempt.subjectId)
        assertTrue(actCards().any())
        assertTrue(visible(activity.window.decorView).filterIsInstance<TextView>().any {
            it.text.contains("Checking whether session-3 (Act target) closed")
        })
        talkBackClose(card)
        assertEquals(1, closePosts)
        val digest = "66".repeat(32)
        records[attempt.operationId] = PhoneActionRecord(attempt.operationId, grant.receiverIdentity, controller,
            subject, 14, attempt.payloadHash, grant.grantId, grant.revision, attempt.periodId, 1, 1, 2,
            PhoneActionState.COMPLETED, digest, digest, "", digest)
        screen.close()
        executor.runAll()
        executor.shutdownNow()
        open(selectTarget = false)
        assertEquals(1, closePosts)
        assertTrue(visible(activity.window.decorView).filterIsInstance<TextView>().any { it.text.contains("closed.") })
        assertTrue(actCards().any())
    }

    @Test
    fun closeDoesNotMistakeFailedQueueOrShutdownForSuccess() {
        val card = homeCard()
        talkBackClose(card)
        authenticate()
        val attempt = pending.pending().single()
        for ((part, message) in listOf("queue" to R.string.session_close_queue, "shutdown" to R.string.session_close_shutdown)) {
            val text = "louiselm-phone-owner-accepted-v1:${attempt.operationId}:$subject:$part"
            val digest = phoneControlHex(MessageDigest.getInstance("SHA-256").digest(text.toByteArray()))
            records[attempt.operationId] = PhoneActionRecord(attempt.operationId, grant.receiverIdentity, controller,
                subject, 14, attempt.payloadHash, grant.grantId, grant.revision, attempt.periodId, 1, 1, 2,
                PhoneActionState.UNKNOWN, "", digest, "", "")
            activity.reconciliation.scheduleReconciliation(0)
            drain()
            assertTrue(visible(activity.window.decorView).filterIsInstance<TextView>().any {
                it.text == activity.getString(message) && it.accessibilityLiveRegion == View.ACCESSIBILITY_LIVE_REGION_POLITE
            })
            assertFalse(card.contentDescription.contains("Closing"))
            talkBackClose(card)
            assertEquals(1, closePosts)
        }
    }

    @Test
    fun closeDismissalDoesNotDiscardEvidenceOrHideALaterResult() {
        val card = homeCard()
        talkBackClose(card)
        authenticate()
        val attempt = pending.pending().single()
        val id = attempt.operationId
        val unknown = PhoneActionRecord(id, grant.receiverIdentity, controller, subject, 14, attempt.payloadHash,
            grant.grantId, grant.revision, attempt.periodId, 1, 1, 2, PhoneActionState.UNKNOWN, "", "", "", "")
        fun poll() {
            activity.reconciliation.scheduleReconciliation(0)
            drain()
        }
        records[id] = unknown.copy(subjectId = "ab".repeat(16), state = PhoneActionState.COMPLETED)
        poll()
        assertTrue(card.contentDescription.contains("Closing"))
        assertNull(message("session-3 (Act target) closed."))
        for ((record, label) in listOf(
            unknown to R.string.session_close_unknown,
            unknown.copy(acceptedEvidence = phoneCloseEvidence("accepted", id, subject, ":queue")) to R.string.session_close_queue,
            unknown.copy(acceptedEvidence = phoneCloseEvidence("accepted", id, subject, ":shutdown")) to R.string.session_close_shutdown,
            unknown.copy(state = PhoneActionState.REJECTED, evidence = "66".repeat(32)) to R.string.session_close_refused,
        )) {
            records[id] = record
            poll()
            val text = activity.getString(label)
            assertTrue(text, message(text) != null)
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(12))
            drain()
            button(activity.getString(R.string.phone_refresh)).performClick()
            drain()
            assertTrue(text, message(text) != null)
            button("Dismiss message").performClick()
            poll()
            assertNull(message(text))
            assertEquals(record, activity.reconciliation.evidence[id])
            assertEquals(attempt, pending.pending().single())
        }
        activity.actionHistory.readActionHistory()
        drain()
        assertTrue(message(activity.getString(R.string.phone_action_rejected)) != null)
        assertEquals(1, closePosts)
    }

    @Test
    fun closeLostBeforeEffectNeedsAFenceAndAnotherTap() {
        val card = homeCard()
        talkBackClose(card)
        authenticate()
        val attempt = pending.pending().single()
        records[attempt.operationId] = PhoneActionRecord(attempt.operationId, grant.receiverIdentity, controller,
            subject, 14, attempt.payloadHash, grant.grantId, grant.revision, attempt.periodId, 1, 1, 2,
            PhoneActionState.FENCED_NO_EFFECT, "66".repeat(32), "", "", "")
        activity.reconciliation.scheduleReconciliation(0)
        drain()
        assertFalse(actCards().single().contentDescription.contains("Closing"))
        assertTrue(visible(activity.window.decorView).filterIsInstance<TextView>().any {
            it.text == activity.getString(R.string.session_close_refused)
        })
        assertEquals(1, closePosts)
        val reads = pageReads
        talkBackClose(card)
        assertTrue(pageReads > reads)
        assertEquals(2, closePosts)
    }

    @Test
    @Config(qualifiers = "en-rUS-w412dp-h860dp-port-mdpi")
    fun closeConfirmationCannotFollowAReusedNumber() {
        holdingTurn = true
        val oldCard = bottomCard()
        talkBackClose(oldCard)
        val dialog = requireNotNull(ShadowAlertDialog.getLatestAlertDialog())
        listedSubject = "ac".repeat(16)
        activity.sessionScreen.sessionsChanged()
        drain()
        assertFalse(oldCard.isShown)
        assertEquals(listedSubject, actCards().single().target.subjectId)
        dialog.getButton(-1).performClick()
        drain()
        checkBar(activity.getString(R.string.session_close_changed))
        assertEquals(0, ActPrompt.count)
        assertEquals(0, closePosts)
    }

    @Test
    fun closeLockDuringProofCannotSubmit() {
        talkBackClose(homeCard())
        assertEquals(1, ActPrompt.count)
        activity.lockWorkspace()
        authenticate()
        assertEquals(0, closePosts)
        assertTrue(pending.pendingForAdmission().isEmpty())
    }

    @Test
    fun closeHiddenOnReadOnlyHome() {
        operate = false
        val card = homeCard()
        assertFalse(card.createAccessibilityNodeInfo().actionList.any { it.label?.startsWith("Close ") == true })
        assertFalse(card.parent is PhoneSwipeRow)
    }

    @Test
    @Config(qualifiers = "en-rUS-w390dp-h860dp-port-mdpi")
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun closeSwipeReviewsOnlyOnce() = checkCloseSwipe(1f)

    @Test
    @Config(qualifiers = "en-rUS-w390dp-h860dp-port-mdpi")
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun closeSwipeLargestText() = checkCloseSwipe(2f)

    private fun checkCloseSwipe(scale: Float) {
        RuntimeEnvironment.setFontScale(scale)
        try {
            holdingTurn = true
            val card = homeCard()
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(100))
            activity.savedPicture("card")
            val wrapper = card.parent as PhoneSwipeRow
            fun drag(start: Float, dx: Float, dy: Float) {
                for (event in 0..2) {
                    val motion = android.view.MotionEvent.obtain(0, 0, intArrayOf(0, 2, 1)[event],
                        if (event == 0) start else start + dx, if (event == 0) 30f else 30f + dy, 0)
                    wrapper.dispatchTouchEvent(motion)
                    motion.recycle()
                }
            }
            drag(140f, 90f, 180f)
            drag(2f, 240f, 0f)
            assertEquals(0f, card.translationX)
            drag(120f, 220f, 0f)
            assertTrue(card.translationX > 0)
            activity.savedPicture("swiped")
            drag(210f, -180f, 0f)
            assertEquals(0f, card.translationX)
            drag(120f, 220f, 0f)
            assertEquals(0, ActPrompt.count)
            drain()
            assertTrue(card.isShown)
            val close = button("Close")
            close.performClick()
            close.performClick()
            drain()
            val dialog = requireNotNull(ShadowAlertDialog.getLatestAlertDialog())
            assertTrue(dialog.isShowing)
            val decor = requireNotNull(dialog.window).decorView
            activity.savedPicture("confirmation", decor)
            val message = visible(decor).filterIsInstance<TextView>().joinToString(" ") { it.text }
            assertTrue(message.contains("2 waiting messages") && message.contains("permission request"))
            dialog.getButton(-2).performClick()
            drain()
            assertEquals(0, ActPrompt.count)
            talkBackClose(card)
            ShadowAlertDialog.getLatestAlertDialog().cancel()
            drain()
            assertEquals(0, ActPrompt.count)
            talkBackClose(card)
            ShadowAlertDialog.getLatestAlertDialog().getButton(-1).performClick()
            drain()
            assertTrue(pending.pendingForAdmission().isEmpty())
            authenticate()
            assertEquals(1, closePosts)
        } finally {
            RuntimeEnvironment.setFontScale(1f)
        }
    }

    private fun select() {
        actCards().single().performClick()
        drain()
        button("Reply").performClick()
    }

    private fun drain() = repeat(12) { executor.runAll(); shadowOf(Looper.getMainLooper()).idle() }

    private fun visible(view: View): Sequence<View> = sequence {
        if (view.isShown) yield(view)
        if (view is ViewGroup) for (i in 0 until view.childCount) yieldAll(visible(view.getChildAt(i)))
    }

    private fun actCards() = visible(activity.window.decorView).filterIsInstance<PhoneSessionCard>()
        .filter { visible(it).showsSessionName("Act target") }

    private fun button(label: String) = visible(activity.window.decorView).filterIsInstance<Button>()
        .single { it.text.toString() == label }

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

    private fun reviewHeldReplacement() {
        val earlier = pending.pendingForAdmission()
        holdingTurn = true
        button(activity.getString(R.string.phone_refresh)).performClick()
        drain()
        input().setText("reviewed replacement")
        drain()
        val send = button(activity.getString(R.string.phone_send))
        assertTrue(send.isEnabled)
        send.performClick()
        val dialog = requireNotNull(ShadowAlertDialog.getLatestAlertDialog())
        assertTrue(dialog.isShowing)
        val stopAndSend = visible(requireNotNull(dialog.window).decorView).filterIsInstance<Button>()
            .single { it.text.toString() == activity.getString(R.string.phone_stop_and_send) }
        assertTrue(stopAndSend.isEnabled)
        stopAndSend.performClick()
        drain()
        assertEquals(1, ActPrompt.count)
        assertEquals(earlier, pending.pendingForAdmission())
        assertTrue(replacementPosts.isEmpty())
        assertEquals("reviewed replacement", input().text.toString())
        // Actual Pixel order: review confirmed, biometric focused for ~53 seconds, proof succeeds.
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(53))
    }

    private fun assertReplacementNotSent() {
        assertTrue(replacementPosts.isEmpty())
        assertTrue(records.isEmpty())
        assertEquals("reviewed replacement", input().text.toString())
        assertTrue(visible(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text == activity.getString(R.string.phone_send_unavailable) })
        assertFalse(visible(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text == activity.getString(R.string.phone_submission_heading) })
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertTrue(button(activity.getString(R.string.phone_send)).isEnabled)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(15))
        drain()
        assertTrue(replacementPosts.isEmpty())
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertEquals("reviewed replacement", input().text.toString())
    }

    private fun reopen() {
        screen.close()
        executor.runAll()
        shadowOf(Looper.getMainLooper()).idle()
        executor.shutdownNow()
        open()
    }

    @Test
    fun delayedProofWithValidAuthorityTransmitsTheReviewedStopAndSendOnce() {
        reviewHeldReplacement()
        authenticate()
        assertEquals(1, actOpens)
        val sent = replacementPosts.single()
        assertEquals(10, sent.action)
        assertEquals(sent, pending.pending().single())
        assertEquals(PhoneActionState.ACCEPTED, records[sent.operationId]?.state)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(15))
        drain()
        assertEquals(listOf(sent), replacementPosts)
    }

    @Test
    fun stopAndSendPairingReadFailsAfterReservationBeforeTransport() {
        reviewHeldReplacement()
        afterReservation = { ActPairing.failNextLoad = true }
        authenticate()
        assertFalse("failure occurred after publishing the reservation", ActPairing.failNextLoad)
        assertReplacementNotSent()
        reopen()
        assertEquals("reviewed replacement", input().text.toString())
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertTrue(replacementPosts.isEmpty())
        assertTrue(button(activity.getString(R.string.phone_send)).isEnabled)
    }

    @Test
    fun stopAndSendTransportRefusesBeforeAnyBodyWrite() {
        reviewHeldReplacement()
        refuseBeforeBody = true
        authenticate()
        assertReplacementNotSent()
    }

    @Test
    fun stopAndSendAfterTransmittedUnavailableStaysUnknownEvenWithoutAdmission() {
        // Structural fixture from tltzx setup-before-action.json: a different
        // controller's already dispatched action remains unknown in native history.
        val earlierRequest = PhoneControlRequest(grant.grantId, grant.revision, "99".repeat(16),
            grant.receiverIdentity, "77".repeat(16), "88".repeat(16), phoneControlSendPayload("earlier instruction"),
            "66".repeat(16), 1, true, 3)
        assertEquals(PendingReservation.NEW, pending.reserve(earlierRequest))
        val earlier = pending.pending().single()
        val earlierRecord = PhoneActionRecord(earlier.operationId, earlier.receiverIdentity, earlier.controllerId,
            earlier.subjectId, earlier.action, earlier.payloadHash, earlier.grantId, earlier.grantRevision,
            earlier.periodId, earlier.expectedRevision, 1, 2, PhoneActionState.UNKNOWN, "",
            "11".repeat(32), "22".repeat(32), "")
        records[earlier.operationId] = earlierRecord
        reviewHeldReplacement()
        // A wire-level unavailable (for example an unresolved foreign-controller action)
        // does not prove absence of delivery; this receiver creates no new action record.
        actFailure = PhoneControlOutcome.UNAVAILABLE
        authenticate()
        val sent = replacementPosts.single()
        assertEquals(listOf(earlier, sent), pending.pending())
        assertEquals(mapOf(earlier.operationId to earlierRecord), records)
        assertEquals("", input().text.toString())
        fun unknownVisible() = visible(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text == activity.getString(R.string.phone_submission_unknown) }
        assertTrue(unknownVisible())
        assertTrue(visible(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString() == "reviewed replacement" })
        input().setText("new unsent text")
        drain()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(20))
        drain()
        assertTrue(unknownVisible())
        assertFalse(button(activity.getString(R.string.phone_send)).isEnabled)
        assertEquals(listOf(earlier, sent), pending.pending())
        assertEquals(listOf(sent), replacementPosts)
        reopen()
        assertTrue(unknownVisible())
        assertEquals("new unsent text", input().text.toString())
        val blocked = button(activity.getString(R.string.phone_send))
        assertFalse(blocked.isEnabled)
        blocked.performClick()
        drain()
        assertEquals(listOf(earlier, sent), pending.pending())
        assertEquals(listOf(sent), replacementPosts)
        assertEquals(mapOf(earlier.operationId to earlierRecord), records)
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
    fun passiveReadRemovesActionsEvenWithAnOpenActPeriodAndUnchangedRevision() {
        send("first explicit instruction")
        authenticate()
        operate = false
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        drain()
        val texts = visible(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }
        assertTrue("Read only. Reply in Neovim." in texts)
        assertFalse(activity.getString(R.string.phone_send) in texts)
        assertFalse(activity.getString(R.string.phone_setting_change) in texts)
        assertTrue(activity.getString(R.string.phone_lock) in texts)
        assertEquals(1, sentPeriods.size)
        assertEquals(1, ActPrompt.count)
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
        if (actCards().any()) select()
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
        if (actCards().any()) select()
        assertTrue(visible(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.toString() == "Ready" && it.contentDescription == activity.getString(R.string.phone_agent_message, "Ready") })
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
    fun restartDuringLiveReadKeepsApprovalAndRefreshOpensNewReadingOnly() {
        send("before restart")
        authenticate()
        val read = requireNotNull(activity.authority.period)
        val act = requireNotNull(activity.authority.actPeriod)
        pageFailure = PhoneControlOutcome.UNAUTHENTICATED
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        drain()
        assertFalse(read.isActive(SystemClock.elapsedRealtime()))
        assertFalse(act.isActive(SystemClock.elapsedRealtime()))
        assertEquals(grant, PhoneControlStore(activity).grant())
        assertEquals(PhoneControlStatus.Granted(grant), activity.authority.currentStatus)
        refreshReading()
        assertTrue(activity.authority.period !== read)
        assertNull(activity.authority.actPeriod)
        assertEquals(1, sentPeriods.size)
        assertEquals(1, ActPrompt.count)
    }

    @Test
    fun restartDuringHistoryPollOffersRefreshWithoutReplayingTheSend() {
        actFailure = PhoneControlOutcome.UNAVAILABLE
        send("check history")
        authenticate()
        val attempt = pending.pending().single()
        historyFailure = PhoneControlOutcome.UNAUTHENTICATED
        activity.reconciliation.scheduleReconciliation(0)
        drain()
        assertNull(activity.authority.period)
        assertNull(activity.authority.actPeriod)
        assertEquals(grant, PhoneControlStore(activity).grant())
        assertTrue(visible(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.contains("Tap Refresh") })
        historyFailure = null
        refreshReading()
        assertEquals(attempt.operationId, pending.pending().single().operationId)
        assertEquals(1, sentPeriods.size)
    }

    @Test
    fun restartDuringActProofDoesNotReserveOrSend() {
        send("needs review")
        unlockFailure = PhoneControlOutcome.UNAUTHENTICATED
        authenticate()
        assertEquals(grant, PhoneControlStore(activity).grant())
        assertNull(activity.authority.period)
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertTrue(sentPeriods.isEmpty())
        button("Refresh").performClick()
        drain()
        assertNull(activity.authority.period)
        assertTrue(visible(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.contains(":LouiselmPhone") })
        val attempts = challenges
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(1))
        drain()
        assertEquals(attempts, challenges)
        unlockFailure = null
        refreshReading()
        assertTrue(sentPeriods.isEmpty())
        assertEquals(1, ActPrompt.count)
    }

    @Test
    fun unknownGrantOnRefreshOffersSetupWithoutRetrying() {
        pageFailure = PhoneControlOutcome.UNAUTHENTICATED
        button("Refresh").performClick()
        drain()
        assertNull(activity.authority.period)
        assertEquals(grant, PhoneControlStore(activity).grant())
        val attempts = challenges
        unknownGrant = true
        button("Refresh").performClick()
        drain()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(1))
        drain()
        assertEquals(attempts + 1, challenges)
        assertNull(PhoneControlStore(activity).grant())
        assertTrue(button("Set up access").isEnabled)
        assertEquals(0, ActPrompt.count)
        assertTrue(sentPeriods.isEmpty())
    }

    @Test
    fun restartDuringSendPreservesUncertainAttemptWithoutResending() {
        actFailure = PhoneControlOutcome.UNAUTHENTICATED
        send("held across restart")
        authenticate()
        assertEquals(grant, PhoneControlStore(activity).grant())
        assertNull(activity.authority.actPeriod)
        assertNull(activity.authority.period)
        val original = pending.pending().single()
        refreshReading()
        assertEquals(original.operationId, pending.pending().single().operationId)
        assertEquals(1, sentPeriods.size)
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
        assertEquals(PhoneControlStatus.Disabled, activity.authority.currentStatus)
        assertTrue(button("Set up access").isEnabled)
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

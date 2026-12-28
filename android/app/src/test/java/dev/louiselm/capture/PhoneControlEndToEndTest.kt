package dev.louiselm.capture

import android.content.Context
import android.graphics.Canvas
import android.os.CancellationSignal
import android.os.Looper
import android.os.PowerManager
import android.app.KeyguardManager
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.TextView
import androidx.work.Configuration
import androidx.work.WorkManager
import androidx.work.impl.WorkManagerImpl
import java.io.File
import java.security.KeyFactory
import java.security.Signature
import java.security.spec.PKCS8EncodedKeySpec
import java.util.concurrent.ExecutorService
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.android.util.concurrent.PausedExecutorService
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.annotation.LooperMode
import org.robolectric.util.ReflectionHelpers

private fun integrationConfig() = PairingConfig(
    requireNotNull(System.getenv("LOUISELM_E2E_URL")),
    requireNotNull(System.getenv("LOUISELM_E2E_RECEIVER")),
    requireNotNull(System.getenv("LOUISELM_E2E_DEVICE")),
    requireNotNull(System.getenv("LOUISELM_E2E_CREDENTIAL")),
)

@Implements(PairingStore::class, isInAndroidSdk = false)
class EndToEndPairingFixture {
    @Implementation(methodName = "load")
    internal fun load(): PairingConfig = integrationConfig()
    @Implementation
    fun binding(): String = "isolated-test-pairing"
}

@Implements(PhoneControlKeys::class, isInAndroidSdk = false)
class EndToEndKeysFixture {
    private fun fixture(): JSONObject = JSONObject(requireNotNull(javaClass.getResourceAsStream("/phone-control-v1.json"))
        .bufferedReader().use { it.readText() }).getJSONObject("keys").getJSONObject("enrolled")
    @Implementation
    fun publicKey(): ByteArray = phoneControlHex(fixture().getString("sec1"))

    @Implementation
    fun readPublicKey(): ByteArray = phoneControlHex(phoneControlFixtureKey("read").getString("sec1"))

    @Implementation
    fun readSigningOperation(): Signature {
        val privateKey = KeyFactory.getInstance("EC").generatePrivate(PKCS8EncodedKeySpec(phoneControlHex(phoneControlFixtureKey("read").getString("pkcs8"))))
        return Signature.getInstance("SHA256withECDSA").apply { initSign(privateKey) }
    }

    @Implementation
    fun signingOperation(): Signature {
        val privateKey = KeyFactory.getInstance("EC").generatePrivate(PKCS8EncodedKeySpec(phoneControlHex(fixture().getString("pkcs8"))))
        return Signature.getInstance("SHA256withECDSA").apply { initSign(privateKey) }
    }
}

@Implements(PhoneControlAuthenticator::class, isInAndroidSdk = false)
class EndToEndAuthenticatorFixture {
    @Implementation
    fun start(signing: Signature, success: (Signature?) -> Unit, @Suppress("UNUSED_PARAMETER") error: (Boolean) -> Unit): CancellationSignal {
        success(signing)
        return CancellationSignal()
    }
}

internal fun Sequence<View>.showsSessionName(name: String) =
    filterIsInstance<TextView>().any { it.isShown && it.text.toString() == name }

/** Arrange an already-open Act period for an existing admission/race fixture.
 * The focused PhoneActActivityTest exercises the first-action UI itself. */
internal fun arrangeFixtureAct(activity: PhoneControlActivity, drain: () -> Unit) {
    repeat(10) { drain() }
    val read = activity.authority.period ?: return
    if (activity.authority.actPeriod == null) {
        activity.authority.withAct(read) {}
        repeat(10) { drain() }
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], shadows = [EndToEndPairingFixture::class, EndToEndKeysFixture::class, EndToEndAuthenticatorFixture::class,
    PhoneScreenLocalKeyFixture::class],
    instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneControlEndToEndTest {
    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(views(view.getChildAt(index)))
    }

    @Test
    fun tapUnlockPinnedHttpsAndDisplayARealHeadlessSession() {
        assumeTrue(System.getenv("LOUISELM_E2E_URL") != null)
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions("${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        val work = PausedExecutorService()
        WorkManager.initialize(app, Configuration.Builder().setExecutor(work).setTaskExecutor(work).build())
        val config = integrationConfig()
        val key = JSONObject(requireNotNull(javaClass.getResourceAsStream("/phone-control-v1.json"))
            .bufferedReader().use { it.readText() }).getJSONObject("proof").getString("enrolled_key_hash")
        PhoneControlStore(app).saveGrant(PhoneControlGrant(requireNotNull(System.getenv("LOUISELM_E2E_GRANT")), 1,
            config.receiverIdentitySha256, phoneControlPairingBinding(config), key, TEST_PHONE_READ_KEY_HASH))
        val stale = System.getenv("LOUISELM_E2E_STALE")?.toLong()
        val phone = if (stale != null) {
            // Resolve the original wake after a same-name replacement has started.
            val task = FutureTask {
                val state = AttentionState(app)
                check(state.enable())
                val owner = checkNotNull(state.owner())
                check(state.registered(owner))
                NotificationTap(checkNotNull(state.notificationNonce(owner)), stale)
            }
            Thread(task).start()
            val intent = notificationIntent(app, task.get(30, TimeUnit.SECONDS))
            Robolectric.buildActivity(PhoneControlActivity::class.java, intent)
        } else Robolectric.buildActivity(MainActivity::class.java)
        fun drain(executor: PausedExecutorService) { executor.runAll(); shadowOf(Looper.getMainLooper()).idle() }
        val phoneActivity = phone.get()
        ReflectionHelpers.getField<ExecutorService>(phoneActivity, "networkExecutor").shutdown()
        val phoneExecutor = PausedExecutorService()
        ReflectionHelpers.setField(phoneActivity, "networkExecutor", phoneExecutor)
        phoneActivity.removalExecutor.shutdown()
        ReflectionHelpers.setField(phoneActivity, "removalExecutor", phoneExecutor)
        phoneActivity.receiptExecutor.shutdown()
        val receipts = PausedExecutorService()
        ReflectionHelpers.setField(phoneActivity, "receiptExecutor", receipts)
        try {
            phone.setup()
            drain(phoneExecutor)
            repeat(8) { drain(phoneExecutor) }
            if (stale != null) {
                assertTrue(views(phoneActivity.window.decorView).filterIsInstance<TextView>()
                    .any { it.text.toString() == phoneActivity.getString(R.string.notification_session_ended) })
                assertFalse(views(phoneActivity.window.decorView).filterIsInstance<TextView>()
                    .any { it.text.toString().contains("fixture request") })
                return
            }
            val first = PhoneControlTarget(requireNotNull(System.getenv("LOUISELM_E2E_CONTROLLER")),
                requireNotNull(System.getenv("LOUISELM_E2E_SUBJECT")))
            val reader = PhoneControlTarget(requireNotNull(System.getenv("LOUISELM_E2E_READ_CONTROLLER")),
                requireNotNull(System.getenv("LOUISELM_E2E_READ_SUBJECT")))
            fun cards() = views(phoneActivity.window.decorView).filterIsInstance<PhoneSessionCard>()
                .filter { it.isShown }.toList()
            val original = cards().map { it.target }.toSet()
            assertEquals(4, original.size)
            assertEquals(setOf(first.controllerId, reader.controllerId), original.map { it.controllerId }.toSet())
            val label = phoneActivity.getString(R.string.phone_card_unread)
            fun checkTool(page: PhoneControlReply.SessionPage, shortened: Boolean) {
                assertEquals("unknown", page.source.redaction)
                assertFalse(page.source.missing)
                assertEquals(shortened, page.source.truncated)
                assertEquals(!shortened, page.complete)
                assertEquals(shortened, page.entries.filterIsInstance<PhoneControlEntry.Tool>().single().truncated)
                val labels = views(phoneActivity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }
                assertFalse(labels.any { it == "Desktop archive history is unavailable." || it == "This conversation history is incomplete." })
                val tools = views(phoneActivity.conversation).filterIsInstance<Button>().single { it.isShown && it.text == "1 tool" }
                tools.performClick()
                val title = if (shortened) "✓ Read map · Completed · Shortened" else "✓ Read map · Completed"
                assertTrue(labels.any { it == title })
                tools.performClick()
            }
            fun checkRead(vararg seen: PhoneControlTarget) {
                val current = cards()
                assertEquals(4, current.size)
                assertEquals(original, current.map { it.target }.toSet())
                for (card in current) {
                    assertTrue(views(card).showsSessionName("same"))
                    assertEquals(card.target !in seen, card.contentDescription.contains(label))
                }
            }

            // Both editors have identical names and answers. Only the exact draw can clear a card.
            fun read(target: PhoneControlTarget): PhoneControlEntry.Thinking {
                val replies = mutableListOf<PhoneControlReply>()
                phoneActivity.client = PhoneControlClient(app) { pairing, endpoint, body, maySend ->
                    val reply = PinnedHttps.phoneControl(pairing, endpoint, body, maySend)
                    if (body.optJSONObject("request")?.optInt("action") != 89) return@PhoneControlClient reply
                    replies += reply
                    // Lose the first reply only after the real owner has accepted the signed read.
                    if (target == first && replies.size == 1 && reply is PhoneControlReply.AnswerSeen) {
                        PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE, transportFailure = true)
                    } else reply
                }
                cards().single { it.target == target }.performClick()
                repeat(8) { drain(phoneExecutor) }
                assertTrue(views(phoneActivity.window.decorView).filterIsInstance<TextView>()
                    .any { it.text.toString().contains("fixture request") })
                repeat(8) { drain(phoneExecutor) }
                val unread = requireNotNull(phoneActivity.sessionScreen.sessionPage)
                assertEquals(target, PhoneControlTarget(unread.controllerId, unread.subjectId))
                assertFalse(unread.operateSessions)
                assertTrue(unread.hasIntactAnswer())
                checkTool(unread, target == first)
                val thinking = unread.entries.filterIsInstance<PhoneControlEntry.Thinking>().single()
                assertEquals("Compare trail reports", thinking.text)
                assertTrue(thinking.seq < requireNotNull(unread.answerSeq))
                assertFalse(views(phoneActivity.conversation).filterIsInstance<TextView>()
                    .any { it.isShown && it.text.toString().contains(thinking.text) })
                // Use the Activity window size. A taller artificial layout places a bottom-aligned
                // answer outside the actual window even when the scroll view reports it in bounds.
                val content = phoneActivity.window.decorView
                val width = content.width
                val height = content.height
                assertTrue("Activity window ${width}x$height", width > 0 && height > 0)
                content.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(height, View.MeasureSpec.EXACTLY))
                content.layout(0, 0, width, height)
                phone.windowFocusChanged(true)
                val answer = requireNotNull(phoneActivity.conversation.findViewWithTag<TextView>(R.string.phone_agent_message))
                val viewport = phoneActivity.scroll
                val bounds = android.graphics.Rect()
                answer.getDrawingRect(bounds)
                viewport.offsetDescendantRectToMyCoords(answer, bounds)
                assertTrue("Window ${width}x$height, viewport ${viewport.width}x${viewport.height} at ${viewport.scrollY}, answer $bounds",
                    answer.getLocalVisibleRect(android.graphics.Rect()))
                answer.draw(Canvas())
                assertTrue(phoneActivity.sessionScreen.drawnAnswer() === unread)
                fun finishReceipts() {
                    val sent = FutureTask { receipts.runAll() }
                    Thread(sent).start()
                    sent.get(30, TimeUnit.SECONDS)
                    shadowOf(Looper.getMainLooper()).idle()
                }
                finishReceipts()
                assertTrue(replies.single() is PhoneControlReply.AnswerSeen)
                if (target == first) {
                    // Hold the refresh so the old page is still drawn when the retry runs.
                    shadowOf(Looper.getMainLooper()).idleFor(1, TimeUnit.SECONDS)
                    finishReceipts()
                    assertEquals(2, replies.size)
                    assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.STALE_SUBJECT), replies.last())
                }
                repeat(8) { drain(phoneExecutor) }
                val fresh = requireNotNull(phoneActivity.sessionScreen.sessionPage)
                assertEquals(target, PhoneControlTarget(fresh.controllerId, fresh.subjectId))
                assertTrue(fresh.revision > unread.revision && fresh.unreadTurnId == null)
                assertTrue(phoneActivity.authority.actPeriod == null)
                views(phoneActivity.window.decorView).filterIsInstance<Button>()
                    .single { it.text.toString() == phoneActivity.getString(R.string.phone_sessions) }.performClick()
                repeat(8) { drain(phoneExecutor) }
                return thinking
            }
            checkRead()
            val thinking = read(first)
            checkRead(first)
            cards().single { it.target == first }.performClick()
            repeat(8) { drain(phoneExecutor) }
            val store = PhoneOfflineStore(File(app.filesDir, "phone-offline-v1"))
            val offlineKey = SecretKeySpec(ByteArray(32) { 7 }, "AES")
            val copy = store.listAll(offlineKey).copies.single()
            assertTrue(store.readPage(copy.source, 0, offlineKey).entries
                .any { it is PhoneControlEntry.Message && it.text == "fixture request" })
            val stored = store.readPage(copy.source, 0, offlineKey)
            assertEquals("unavailable", stored.source.archive)
            assertTrue(thinking in stored.entries && stored.answerSeq == null)
            phoneActivity.returnHomeIfNeeded { repeat(6) { drain(phoneExecutor) } }
            views(phoneActivity.window.decorView).filterIsInstance<Button>()
                .single { it.isShown && it.text.toString() == phoneActivity.getString(R.string.phone_tools_more) }.performClick()
            views(phoneActivity.window.decorView).filterIsInstance<Button>()
                .single { it.text.toString() == phoneActivity.getString(R.string.phone_saved) }.performClick()
            repeat(2) { drain(phoneExecutor) }
            phoneActivity.savedRows("Offline").single().performClick()
            repeat(2) { drain(phoneExecutor) }
            assertTrue(views(phoneActivity.window.decorView).filterIsInstance<TextView>()
                .any { it.text.toString().contains("fixture request") })
            checkTool(stored, shortened = true)
            phoneActivity.returnHomeIfNeeded { repeat(6) { drain(phoneExecutor) } }
            checkRead(first)
            read(reader)
            checkRead(first, reader)
            val rejected = phoneExecutor.submit<PhoneControlReply> {
                PinnedHttps.phoneControl(config.copy(receiverIdentitySha256 = "ff".repeat(32)), "challenge",
                    JSONObject().put("v", 1).put("type", "challenge"), { true })
            }
            phoneExecutor.runAll()
            val refusal = rejected.get()
            assertTrue(refusal is PhoneControlReply.Failure)
            assertEquals(PhoneControlOutcome.UNAVAILABLE, (refusal as PhoneControlReply.Failure).outcome)
            phone.close()
            assertFalse(views(phoneActivity.window.decorView).filterIsInstance<TextView>()
                .any { it.text.toString().contains("fixture request") })
        } finally {
            if (!phoneActivity.isDestroyed) phone.close()
            phoneExecutor.runAll(); shadowOf(Looper.getMainLooper()).idle()
            phoneExecutor.shutdownNow()
            @Suppress("RestrictedApi") // This fixture owns the isolated WorkManager instance.
            if (WorkManagerImpl.isInitialized()) WorkManagerImpl.getInstance(app).closeDatabase()
            @Suppress("RestrictedApi")
            WorkManagerImpl.setDelegate(null)
            ReflectionHelpers.setStaticField(WorkManagerImpl::class.java, "sDefaultInstance", null)
            work.shutdownNow()
        }
    }
}


/** Follow the visible Back control before opening a Home-only menu. */
internal fun PhoneControlActivity.returnHomeIfNeeded(drain: () -> Unit) {
    fun find(view: View): Button? {
        if (view is Button && view.isShown && view.text == getString(R.string.phone_sessions)) return view
        if (view is ViewGroup) for (index in 0 until view.childCount) {
            find(view.getChildAt(index))?.let { return it }
        }
        return null
    }
    repeat(3) {
        val back = find(window.decorView) ?: return
        back.performClick()
        drain()
    }
}

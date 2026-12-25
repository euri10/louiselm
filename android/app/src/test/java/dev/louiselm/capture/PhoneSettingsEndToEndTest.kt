package dev.louiselm.capture

import android.app.KeyguardManager
import android.os.Looper
import android.os.PowerManager
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.TextView
import java.net.Socket
import java.time.Duration
import java.util.concurrent.ExecutorService
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject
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
import org.robolectric.annotation.LooperMode
import org.robolectric.shadows.ShadowChoreographer
import org.robolectric.shadows.ShadowSystemClock
import org.robolectric.util.ReflectionHelpers

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], shadows = [EndToEndPairingFixture::class, EndToEndKeysFixture::class, EndToEndAuthenticatorFixture::class,
    PhoneScreenLocalKeyFixture::class],
    instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneSettingsEndToEndTest {
    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(views(view.getChildAt(index)))
    }

    @Test
    fun selectedSessionShowsOnlyAcknowledgedAgentSettings() {
        assumeTrue(System.getenv("LOUISELM_E2E_SETTINGS_PORT") != null)
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions("${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        val config = requireNotNull(PairingStore(app).load())
        val key = JSONObject(requireNotNull(javaClass.getResourceAsStream("/phone-control-v1.json"))
            .bufferedReader().use { it.readText() }).getJSONObject("proof").getString("enrolled_key_hash")
        PhoneControlStore(app).saveGrant(PhoneControlGrant(requireNotNull(System.getenv("LOUISELM_E2E_GRANT")), 1,
            config.receiverIdentitySha256, phoneControlPairingBinding(config), key, TEST_PHONE_READ_KEY_HASH))
        val screen = Robolectric.buildActivity(PhoneControlActivity::class.java)
        val activity = screen.get()
        ReflectionHelpers.getField<ExecutorService>(activity, "networkExecutor").shutdown()
        val executor = PausedExecutorService()
        ReflectionHelpers.setField(activity, "networkExecutor", executor)
        fun drain() {
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idleFor(ShadowChoreographer.getFrameDelay())
        }
        fun button(text: String) = views(activity.window.decorView).filterIsInstance<Button>().single { it.text.toString() == text }
        fun visible(text: String) = views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.isShown && it.text.toString() == text }
        fun queueEntry(text: String, status: String) = views(activity.window.decorView).filterIsInstance<TextView>()
            .any { instruction ->
                instruction.isShown && instruction.text.toString() == text &&
                    (instruction.parent as? ViewGroup)?.let { row ->
                        views(row).filterIsInstance<TextView>().any { it.isShown && it.text.toString() == status }
                    } == true
            }
        fun select(subject: String) {
            views(activity.window.decorView).filterIsInstance<PhoneSessionCard>().single { it.target.subjectId == subject }.performClick()
            repeat(3) { drain() }
        }
        fun openSettings() {
            button(activity.getString(R.string.phone_session_menu)).performClick()
            button(activity.getString(R.string.phone_session_details)).performClick()
        }
        try {
            // An AnimatorSet can keep requesting frames after its target
            // is collected. Drive one frame per drain instead of auto-advancing through them.
            ShadowChoreographer.setPaused(true)
            screen.setup()
            var pendingKey: SecretKeySpec? = null
            activity.pendingActionsStore = PendingPhoneActionStore(app, key = { create ->
                check(Looper.myLooper() != Looper.getMainLooper())
                if (create && pendingKey == null) pendingKey = SecretKeySpec(ByteArray(32) { 7 }, "AES")
                pendingKey
            })
            drain()

            repeat(12) { drain() }
            select(requireNotNull(System.getenv("LOUISELM_E2E_SUBJECT")))
            openSettings()
            assertTrue(visible("Model: Model A"))
            assertTrue(visible("Reasoning effort: High"))
            assertTrue(visible("Agent access mode: Full access"))
            assertFalse(visible("PRIVATE CONFIG"))
            button(activity.getString(R.string.phone_sessions)).performClick()
            repeat(3) { drain() }
            select(requireNotNull(System.getenv("LOUISELM_E2E_QUEUE_SUBJECT")))
            assertTrue(queueEntry("Desktop active", "Active · dispatched"))
            assertTrue(queueEntry("Desktop first", "1 · Waiting"))
            assertTrue(queueEntry("Desktop second", "2 · Waiting"))
            assertFalse(visible(activity.getString(R.string.phone_queue_unavailable)))
            assertFalse(visible("PRIVATE QUEUE DRAFT"))
            assertFalse(visible("PRIVATE QUEUE CONTEXT"))
            assertFalse(button(activity.getString(R.string.phone_send)).isEnabled)
            executor.execute {
                check(Looper.myLooper() != Looper.getMainLooper())
                Socket("127.0.0.1", requireNotNull(System.getenv("LOUISELM_E2E_SETTINGS_PORT")).toInt()).use { socket ->
                    socket.soTimeout = 30_000
                    socket.getOutputStream().write("change\n".toByteArray())
                    assertTrue(socket.getInputStream().bufferedReader().readLine() == "acknowledged")
                }
            }
            executor.runAll()
            button(activity.getString(R.string.phone_refresh)).performClick()
            repeat(3) { drain() }
            assertTrue(visible("Waiting instructions are paused until you choose Continue queue."))
            assertTrue(queueEntry("Desktop second", "1 · Paused until Continue queue"))
            assertTrue(queueEntry("Desktop first", "2 · Paused until Continue queue"))
            assertFalse(visible(activity.getString(R.string.phone_queue_unavailable)))
            // The dispatched text also appears in the transcript. Only history may retain it.
            assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any {
                it.isShown && it.text.toString() == "Desktop active" &&
                    it.contentDescription != activity.getString(R.string.phone_user_message, it.text)
            })
            assertFalse(queueEntry("Desktop active", "Active · dispatched"))
            button(activity.getString(R.string.phone_sessions)).performClick()
            repeat(3) { drain() }
            select(requireNotNull(System.getenv("LOUISELM_E2E_SUBJECT")))
            openSettings()
            assertTrue(visible("Model: Model B"))
            assertTrue(visible("Reasoning effort: Medium"))
            assertTrue(visible("Agent access mode: Ask first"))
            button(activity.getString(R.string.phone_sessions)).performClick()
            repeat(3) { drain() }
            select(requireNotNull(System.getenv("LOUISELM_E2E_OTHER_SUBJECT")))
            openSettings()
            assertTrue(visible("Model: Other model"))
            assertTrue(visible("Reasoning effort: Unavailable"))
            assertTrue(visible("Agent access mode: Unavailable"))
            assertFalse(visible("Model: Model B"))
            assertFalse(visible("Desktop second"))
            button(activity.getString(R.string.phone_sessions)).performClick()
            repeat(3) { drain() }
            select(requireNotNull(System.getenv("LOUISELM_E2E_QUEUE_SUBJECT")))
            assertTrue(queueEntry("Desktop second", "1 · Paused until Continue queue"))
            shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(false)
            shadowOf(Looper.getMainLooper()).idle()
            assertFalse(visible("Desktop second"))
            shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(true)

            repeat(12) { drain() }
            button(activity.getString(R.string.phone_sessions)).performClick()
            repeat(3) { drain() }
            select(requireNotNull(System.getenv("LOUISELM_E2E_QUEUE_SUBJECT")))
            assertTrue(queueEntry("Desktop second", "1 · Paused until Continue queue"))
            ShadowSystemClock.advanceBy(Duration.ofMinutes(6))
            button(activity.getString(R.string.phone_refresh)).performClick()
            repeat(3) { drain() }
            assertFalse(visible("Desktop second"))
        } finally {
            screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
        }
    }
}

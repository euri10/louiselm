package dev.louiselm.capture

import android.app.KeyguardManager
import android.os.Looper
import android.os.PowerManager
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.RadioButton
import android.widget.TextView
import java.net.Socket
import java.util.concurrent.ExecutorService
import java.util.concurrent.FutureTask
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
import org.robolectric.annotation.LooperMode
import org.robolectric.util.ReflectionHelpers

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], shadows = [EndToEndPairingFixture::class, EndToEndKeysFixture::class, EndToEndAuthenticatorFixture::class,
    PhoneScreenLocalKeyFixture::class],
    instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhonePermissionEndToEndTest {
    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(views(view.getChildAt(index)))
    }

    @Test
    fun currentRequestRetiresAfterDesktopResolution() = permission(null)

    @Test
    fun rejectPermissionLast() = permission(listOf("Allow once", "Reject"))

    @Test
    fun rejectPermissionFirst() = permission(listOf("Reject", "Allow once"))

    private fun permission(rejectOrder: List<String>?) {
        val port = System.getenv(if (rejectOrder == null) "LOUISELM_E2E_PERMISSION_PORT" else "LOUISELM_E2E_ANSWER_PORT")
        assumeTrue(port != null)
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
            val work = FutureTask { executor.runAll() }
            Thread(work).start()
            work.get()
            shadowOf(Looper.getMainLooper()).idle()
        }
        fun button(text: String) = views(activity.window.decorView).filterIsInstance<Button>().single { it.text.toString() == text }
        fun visible(text: String) = views(activity.window.decorView).filterIsInstance<TextView>().any { it.isShown && it.text.toString() == text }
        fun choice(label: String) = views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.isShown && it.text.toString() == label && it.contentDescription == "Offered choice: $label"
        }
        fun requestVisible() = views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.isShown && it.text.toString() == "Run tests" &&
                it.contentDescription == "Current permission request: Run tests"
        }
        fun canTap(label: String) = views(activity.window.decorView).filterIsInstance<Button>().any {
            it.isShown && it.isEnabled && (it.text.contains(label) || it.contentDescription?.contains(label) == true)
        }
        try {
            screen.setup()
            if (rejectOrder != null) {
                val storageKey = SecretKeySpec(ByteArray(32) { 7 }, "AES")
                var initialized = false
                ReflectionHelpers.setField(activity, "pendingActionsStore", PendingPhoneActionStore(app, key = { create ->
                    if (create) initialized = true
                    if (initialized) storageKey else null
                }))
            }
            drain()
            if (rejectOrder != null) arrangeFixtureAct(activity, ::drain)

            repeat(12) { drain() }
            views(activity.window.decorView).filterIsInstance<PhoneSessionCard>()
                .single { it.target.subjectId == requireNotNull(System.getenv("LOUISELM_E2E_SUBJECT")) }.performClick()
            repeat(3) { drain() }
            repeat(8) { drain() }
            assertTrue(requestVisible())
            if (rejectOrder != null) {
                val options = views(activity.window.decorView).filterIsInstance<RadioButton>().filter { it.isShown }.toList()
                assertEquals(rejectOrder, options.map { it.text.toString() })
                assertTrue(rejectOrder.all { choice(it) })
                val reject = options.single { it.text.toString() == "Reject" }
                val answer = button(activity.getString(R.string.phone_answer))
                assertTrue(reject.isEnabled && answer.isShown)
                assertFalse(answer.isEnabled)
                reject.performClick()
                assertTrue(reject.isChecked && answer.isEnabled)
                assertTrue(answer.performClick())
                repeat(12) { drain() }
                // Rust verifies the exact reply in the mock's ACP input before teardown.
                Socket("127.0.0.1", requireNotNull(port).toInt()).use { socket ->
                    socket.soTimeout = 30_000
                    socket.getOutputStream().write("verify\n".toByteArray())
                    assertEquals("verified", socket.getInputStream().bufferedReader().readLine())
                }
                button(activity.getString(R.string.phone_refresh)).performClick()
                repeat(12) { drain() }
                assertFalse(requestVisible())
                assertFalse(choice("Reject"))
                return
            }
            val facts = sharedFacts().getJSONObject("permission")
            assertTrue(visible("Command\n" + facts.getString("command")))
            assertTrue(visible("Reason\n" + facts.getString("reason")))
            assertTrue(visible("session-1 (Permission)"))
            button("Session menu").performClick()
            button("Details and settings").performClick()
            assertTrue(visible("Context used 42% · 84,000 of 200,000 tokens"))
            assertTrue(visible("Account limits\nUnsupported"))
            activity.closeMenu()
            assertTrue(choice("Allow once"))
            assertTrue(choice("Reject"))
            assertFalse(canTap("Offered choice:"))
            assertFalse(canTap(activity.getString(R.string.phone_answer)))
            val draft = views(activity.window.decorView).filterIsInstance<EditText>().single()
            draft.setText("Unsent fixture instruction")
            repeat(3) { drain() }
            assertFalse(button(activity.getString(R.string.phone_send)).isEnabled)
            draft.setText("")
            repeat(3) { drain() }
            assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.isShown && it.text.toString().contains("mock.txt") })
            shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(false)
            shadowOf(Looper.getMainLooper()).idle()
            assertFalse(requestVisible())
            assertFalse(choice("Allow once"))
            assertFalse(choice("Reject"))
            shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(true)

            repeat(12) { drain() }
            button(activity.getString(R.string.phone_sessions)).performClick()
            repeat(3) { drain() }
            views(activity.window.decorView).filterIsInstance<PhoneSessionCard>()
                .single { it.target.subjectId == requireNotNull(System.getenv("LOUISELM_E2E_SUBJECT")) }.performClick()
            repeat(3) { drain() }
            repeat(8) { drain() }
            assertTrue(choice("Allow once"))
            Socket("127.0.0.1", requireNotNull(port).toInt()).use { socket ->
                socket.soTimeout = 30_000
                socket.getOutputStream().write("resolve\n".toByteArray())
                assertTrue(socket.getInputStream().bufferedReader().readLine() == "resolved")
            }
            button(activity.getString(R.string.phone_refresh)).performClick()
            repeat(3) { drain() }
            assertFalse(requestVisible())
            assertFalse(choice("Allow once"))
            assertFalse(choice("Reject"))
            assertFalse(visible(activity.getString(R.string.phone_answer)))
            assertFalse(button(activity.getString(R.string.phone_send)).isEnabled)
            shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(false)
            shadowOf(Looper.getMainLooper()).idle()
            assertFalse(choice("Reject"))
        } finally {
            screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
        }
    }
}

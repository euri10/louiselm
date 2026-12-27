package dev.louiselm.capture

import android.app.KeyguardManager
import android.os.Looper
import android.os.PowerManager
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.TextView
import java.net.Socket
import java.util.concurrent.ExecutorService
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
import org.robolectric.util.ReflectionHelpers

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], shadows = [EndToEndPairingFixture::class, EndToEndKeysFixture::class, EndToEndAuthenticatorFixture::class,
    PhoneScreenLocalKeyFixture::class],
    instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneInteractionEndToEndTest {
    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(views(view.getChildAt(index)))
    }

    @Test
    fun desktopQuestionRetiresButRemainsInHistory() {
        assumeTrue(System.getenv("LOUISELM_E2E_INTERACTION_PORT") != null)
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
        fun drain() { executor.runAll(); shadowOf(Looper.getMainLooper()).idle() }
        fun button(text: String) = views(activity.window.decorView).filterIsInstance<Button>().single { it.text.toString() == text }
        fun visible(text: String) = views(activity.window.decorView).filterIsInstance<TextView>().any { it.isShown && it.text.toString() == text }
        fun canTap(label: String) = views(activity.window.decorView).filterIsInstance<Button>().any {
            it.isShown && it.isEnabled && it.text.contains(label)
        }
        fun openSession() {
            views(activity.window.decorView).filterIsInstance<PhoneSessionCard>()
                .single { it.target.subjectId == requireNotNull(System.getenv("LOUISELM_E2E_SUBJECT")) }.performClick()
            repeat(3) { drain() }
        }
        try {
            screen.setup()
            drain()

            repeat(12) { drain() }
            openSession()
            assertTrue(visible(activity.getString(R.string.phone_current_interactions)))
            val question = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }
                .first { it.startsWith("Question #") && it.endsWith(": Which QA color?") }
            assertTrue(visible("Blue – QA blue\nQA preview: blue"))
            assertTrue(visible("Multiple selections offered"))
            assertFalse(button(activity.getString(R.string.phone_send)).isEnabled)
            assertFalse(canTap("QA blue"))
            assertFalse(canTap(activity.getString(R.string.phone_answer)))
            assertFalse(canTap(activity.getString(R.string.phone_question_unanswered)))
            assertFalse(canTap(activity.getString(R.string.phone_question_cancel)))
            shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(false)
            shadowOf(Looper.getMainLooper()).idle()
            assertFalse(visible(activity.getString(R.string.phone_current_interactions)))
            assertFalse(visible("Blue – QA blue\nQA preview: blue"))
            shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(true)

            repeat(12) { drain() }
            button(activity.getString(R.string.phone_sessions)).performClick()
            repeat(3) { drain() }
            openSession()
            assertTrue(visible(activity.getString(R.string.phone_current_interactions)))
            Socket("127.0.0.1", requireNotNull(System.getenv("LOUISELM_E2E_INTERACTION_PORT")).toInt()).use { socket ->
                socket.soTimeout = 30_000
                socket.getOutputStream().write("resolve\n".toByteArray())
                assertTrue(socket.getInputStream().bufferedReader().readLine() == "resolved")
            }
            button(activity.getString(R.string.phone_refresh)).performClick()
            repeat(3) { drain() }
            assertFalse(visible(activity.getString(R.string.phone_current_interactions)))
            // The resolved question belongs to this exchange and stays visible without a tap.
            assertTrue(visible(question))
            assertTrue(visible("Blue – QA blue\nQA preview: blue"))
            assertFalse(canTap("QA blue"))
            assertFalse(visible(activity.getString(R.string.phone_answer)))
            assertFalse(button(activity.getString(R.string.phone_send)).isEnabled)
        } finally {
            screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
        }
    }
}

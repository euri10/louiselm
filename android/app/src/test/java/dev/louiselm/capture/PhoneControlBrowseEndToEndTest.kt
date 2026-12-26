package dev.louiselm.capture

import android.app.KeyguardManager
import android.os.Looper
import android.os.PowerManager
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.TextView
import java.util.concurrent.ExecutorService
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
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
import org.robolectric.shadows.ShadowLog
import org.robolectric.util.ReflectionHelpers

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], shadows = [EndToEndPairingFixture::class, EndToEndKeysFixture::class, EndToEndAuthenticatorFixture::class,
    PhoneScreenLocalKeyFixture::class],
    instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneControlBrowseEndToEndTest {
    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(views(view.getChildAt(index)))
    }

    @Test
    fun opensTheExactRealSessionFromTheWorkspaceWithoutAttention() {
        assumeTrue(System.getenv("LOUISELM_E2E_URL") != null)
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
        activity.removalExecutor.shutdown()
        ReflectionHelpers.setField(activity, "removalExecutor", executor)
        fun drain() { executor.runAll(); shadowOf(Looper.getMainLooper()).idle() }
        var screenClosed = false
        try {
            screen.setup()
            drain()

            repeat(12) { drain() }
            val subject = requireNotNull(System.getenv("LOUISELM_E2E_OTHER_SUBJECT"))
            val rows = views(activity.window.decorView).filterIsInstance<PhoneSessionCard>()
                .filter { views(it).showsSessionName("same") }.toList()
            assertEquals(2, rows.size)
            assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any {
                it.isShown && it.text == "1 Session is hidden. Its folder or Agent is not approved for this phone."
            })
            val logs = ShadowLog.getLogs()
            for (privateField in listOf("excluded-title", "excluded-folder", "private_agent", "excluded-acp-id")) {
                assertTrue(logs.none { privateField in it.msg || privateField in it.tag })
            }
            screen.pause().stop()
            assertTrue(rows.none { it.isShown })
            screen.restart().start().resume()
            repeat(3) { drain() }
            val refreshed = views(activity.window.decorView).filterIsInstance<PhoneSessionCard>()
                .filter { views(it).showsSessionName("same") }.toList()
            assertEquals(2, refreshed.size)
            val first = refreshed.single { it.target.subjectId == subject }
            val firstRow = first.target
            val secondRow = refreshed.single { it !== first }.target
            first.performClick()
            repeat(2) { drain() }
            repeat(8) { drain() }
            fun message() = views(activity.window.decorView).filterIsInstance<TextView>()
                .filter { it.contentDescription == activity.getString(R.string.phone_user_message, it.text) }
                .map { it.contentDescription.toString() }
                .single { it == "You: fixture request" || it == "You: other fixture request" }
            val firstMessage = message()
            assertEquals("You: other fixture request", firstMessage)
            fun buttons() = views(activity.window.decorView).filterIsInstance<Button>().filter { it.isShown }
            fun openRow(target: PhoneControlTarget) {
                activity.returnHomeIfNeeded { repeat(6) { drain() } }
                repeat(6) { drain() }
                views(activity.window.decorView).filterIsInstance<PhoneSessionCard>().single { it.isShown && it.target == target }.performClick()
                repeat(6) { drain() }
            }
            // Read-only Sessions offer no Reply. Edit only from the matching saved copy.
            fun openNewCopy(): EditText {
                assertTrue(buttons().none { it.text == activity.getString(R.string.phone_reply) })
                activity.returnHomeIfNeeded { repeat(6) { drain() } }
                buttons().single { it.text == activity.getString(R.string.phone_tools_more) }.performClick()
                buttons().single { it.text == activity.getString(R.string.phone_saved) }.performClick()
                repeat(5) { drain() }
                val drafts = activity.savedRows("Drafts").map { it.source.receiver to it.source.target }
                activity.savedRows("Offline").single { (it.source.receiver to it.source.target) !in drafts }.performClick()
                repeat(5) { drain() }
                return views(activity.window.decorView).filterIsInstance<EditText>().single { it.isShown }
            }
            val input = openNewCopy()
            assertEquals(firstMessage, message())
            input.setText("other phone draft")
            repeat(4) { drain() }
            openRow(firstRow)
            buttons().single { it.text == activity.getString(R.string.phone_refresh) }.performClick()
            repeat(4) { drain() }
            assertEquals("other phone draft", input.text.toString())
            openRow(secondRow)
            assertEquals("", input.text.toString())
            assertNotEquals(firstMessage, message())
            val second = openNewCopy()
            assertNotEquals(firstMessage, message())
            second.setText("first phone draft")
            buttons().first { it.text == activity.getString(R.string.phone_draft_add_context) }.performClick()
            repeat(5) { drain() }
            openRow(firstRow)
            assertEquals("other phone draft", input.text.toString())
            assertEquals(firstMessage, message())
            openRow(secondRow)
            assertEquals("first phone draft", input.text.toString())
            screen.close()
            screenClosed = true
            drain()
            val reopened = Robolectric.buildActivity(PhoneControlActivity::class.java)
            val restored = reopened.get()
            ReflectionHelpers.getField<ExecutorService>(restored, "networkExecutor").shutdown()
            val restoredExecutor = PausedExecutorService()
            ReflectionHelpers.setField(restored, "networkExecutor", restoredExecutor)
            fun drainRestored() { restoredExecutor.runAll(); shadowOf(Looper.getMainLooper()).idle() }
            try {
                reopened.setup()
                drainRestored()

                repeat(12) { drainRestored() }
                views(restored.window.decorView).filterIsInstance<PhoneSessionCard>()
                    .single { it.target == secondRow }.performClick()
                repeat(3) { drainRestored() }
                repeat(8) { drainRestored() }
                assertEquals("first phone draft", views(restored.window.decorView).filterIsInstance<EditText>().single().text.toString())
                assertTrue(views(restored.window.decorView).filterIsInstance<TextView>()
                    .any { it.text.toString().contains("Selected from") && it.text.toString().contains("fixture request") })
            } finally {
                reopened.close()
                restoredExecutor.runAll()
                shadowOf(Looper.getMainLooper()).idle()
                restoredExecutor.shutdownNow()
            }
        } finally {
            if (!screenClosed) screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
        }
    }
}

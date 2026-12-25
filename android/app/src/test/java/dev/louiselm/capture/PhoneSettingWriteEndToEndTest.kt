package dev.louiselm.capture

import android.app.KeyguardManager
import android.content.DialogInterface
import android.content.Intent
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
import org.junit.Assert.assertEquals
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
import org.robolectric.shadows.ShadowAlertDialog
import org.robolectric.util.ReflectionHelpers

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], shadows = [EndToEndPairingFixture::class, EndToEndKeysFixture::class,
    EndToEndAuthenticatorFixture::class, PhoneScreenLocalKeyFixture::class], instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneSettingWriteEndToEndTest {
    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(views(view.getChildAt(index)))
    }

    @Test
    fun phoneChangeReachesTheExactDesktopAndRequiresAgentConfirmation() {
        val subject = System.getenv("LOUISELM_E2E_SUBJECT")
        assumeTrue(subject != null)
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions("${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        val pairing = requireNotNull(PairingStore(app).load())
        val keyHash = JSONObject(requireNotNull(javaClass.getResourceAsStream("/phone-control-v1.json"))
            .bufferedReader().use { it.readText() }).getJSONObject("proof").getString("enrolled_key_hash")
        PhoneControlStore(app).saveGrant(PhoneControlGrant(requireNotNull(System.getenv("LOUISELM_E2E_GRANT")), 1,
            pairing.receiverIdentitySha256, phoneControlPairingBinding(pairing), keyHash, TEST_PHONE_READ_KEY_HASH))
        val target = PhoneControlTarget(requireNotNull(System.getenv("LOUISELM_E2E_CONTROLLER")), requireNotNull(subject))
        val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val store = PendingPhoneActionStore(app, key = { create -> if (create) initialized = true; if (initialized) key else null })
        var writes = 0
        val transport: PhoneControlTransport = { config, endpoint, body, maySend ->
            if (endpoint == "request" && body.optJSONObject("request")?.optInt("action") == 13) writes++
            PinnedHttps.phoneControl(config, endpoint, body, maySend)
        }
        val intent = Intent(app, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, target.controllerId)
            .putExtra(PhoneControlActivity.SUBJECT_ID, target.subjectId)
        val screen = Robolectric.buildActivity(PhoneControlActivity::class.java, intent)
        val activity = screen.get()
        ReflectionHelpers.getField<ExecutorService>(activity, "networkExecutor").shutdown()
        val executor = PausedExecutorService()
        ReflectionHelpers.setField(activity, "networkExecutor", executor)
        fun drain() = repeat(8) {
            val thread = Thread { executor.runAll() }
            thread.start()
            thread.join()
            shadowOf(Looper.getMainLooper()).idle()
        }
        fun button(id: Int) = views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.isShown && it.text.toString() == activity.getString(id) }
        fun text() = views(activity.window.decorView).filterIsInstance<TextView>().filter { it.isShown }
            .joinToString("\n") { it.text.toString() }
        try {
            screen.setup()
            ReflectionHelpers.setField(activity, "client", PhoneControlClient(app, transport = transport))
            ReflectionHelpers.setField(activity, "pendingActionsStore", store)
            drain()

            drain()
            button(R.string.phone_session_menu).performClick()
            button(R.string.phone_session_details).performClick()
            assertTrue(text().contains("Model: Model A"))
            button(R.string.phone_setting_change).performClick()
            drain()
            val options = ShadowAlertDialog.getLatestAlertDialog().listView
            options.performItemClick(options.getChildAt(0), 0, options.getItemIdAtPosition(0))
            val choices = ShadowAlertDialog.getLatestAlertDialog().listView
            choices.performItemClick(choices.getChildAt(1), 1, choices.getItemIdAtPosition(1))
            ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
            drain()
            assertEquals(1, writes)
            val pending = store.pending().single { it.action == 13 }
            assertEquals(target.subjectId, pending.subjectId)
            Socket("127.0.0.1", requireNotNull(System.getenv("LOUISELM_E2E_SETTING_PORT")).toInt()).use { socket ->
                socket.soTimeout = 30_000
                socket.getOutputStream().write("observe_model\n".toByteArray())
                assertEquals("model confirmed", socket.getInputStream().bufferedReader().readLine())
            }
            repeat(6) {
                if (!text().contains("Model: Model B") || !text().contains(activity.getString(R.string.phone_setting_confirmed))) {
                    shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(500))
                    drain()
                }
            }
            assertTrue("desktop acknowledgement must reach the phone", text().contains("Model: Model B"))
            assertTrue("the original operation must be confirmed", text().contains(activity.getString(R.string.phone_setting_confirmed)))
            assertEquals(1, writes)
        } finally {
            screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
        }
    }
}

package dev.louiselm.capture

import android.app.KeyguardManager
import android.content.DialogInterface
import android.content.Intent
import android.os.Looper
import android.os.PowerManager
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import java.time.Duration
import java.util.concurrent.ExecutorService
import javax.crypto.spec.SecretKeySpec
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
import org.robolectric.shadows.ShadowAlertDialog
import org.robolectric.util.ReflectionHelpers

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], shadows = [EndToEndPairingFixture::class, EndToEndKeysFixture::class,
    EndToEndAuthenticatorFixture::class, PhoneScreenOfflineUnlockFixture::class,
    PhoneScreenOfflineAuthenticatorFixture::class], instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneQueueEndToEndTest {
    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(views(view.getChildAt(index)))
    }

    @Test
    fun reviewedQueueChangesReachTheRealSessionOnce() {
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
            pairing.receiverIdentitySha256, phoneControlPairingBinding(pairing), keyHash))
        val target = PhoneControlTarget(requireNotNull(System.getenv("LOUISELM_E2E_CONTROLLER")), requireNotNull(subject))
        val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val store = PendingPhoneActionStore(app, key = { create -> if (create) initialized = true; if (initialized) key else null })
        val writes = mutableListOf<Pair<Int, Long>>()
        val transport: PhoneControlTransport = { config, endpoint, body, maySend ->
            val request = body.optJSONObject("request")
            val action = request?.optInt("action") ?: 0
            if (endpoint == "request" && action in 5..8) writes.add(action to requireNotNull(request).getLong("expected_revision"))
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
        fun settle() = repeat(5) {
            drain()
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(500))
        }
        fun buttons(id: Int) = views(activity.window.decorView).filterIsInstance<Button>()
            .filter { it.isShown && it.text.toString() == activity.getString(id) }.toList()
        fun page() = ReflectionHelpers.getField<PhoneControlReply.SessionPage>(activity, "sessionPage")
        fun manage(index: Int, label: Int) {
            val before = requireNotNull(page().queue).revision
            val button = buttons(R.string.phone_queue_manage)[index]
            assertTrue(button.isEnabled)
            button.performClick()
            val list = ShadowAlertDialog.getLatestAlertDialog().listView
            val selected = (0 until list.count).single { list.getItemAtPosition(it).toString() == activity.getString(label) }
            list.performItemClick(list.getChildAt(selected), selected, list.getItemIdAtPosition(selected))
            if (label == R.string.phone_queue_replace) {
                val dialog = ShadowAlertDialog.getLatestAlertDialog()
                views(dialog.window!!.decorView).filterIsInstance<EditText>().single().setText("phone replacement")
                dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
            }
            settle()
            assertEquals(before, writes.last().second)
        }
        try {
            screen.setup()
            ReflectionHelpers.setField(activity, "client", PhoneControlClient(app, transport = transport))
            ReflectionHelpers.setField(activity, "pendingActionsStore", store)
            drain()
            buttons(R.string.phone_unlock).single().performClick()
            settle()
            assertEquals(2, requireNotNull(page().queue).entries.size)
            assertNotEquals(page().revision, requireNotNull(page().queue).revision)
            manage(0, R.string.phone_queue_move_later)
            manage(0, R.string.phone_queue_replace)
            manage(1, R.string.phone_queue_cancel)
            val revision = requireNotNull(page().queue).revision
            buttons(R.string.phone_queue_continue).single().performClick()
            settle()
            assertEquals(listOf(6, 7, 5, 8), writes.map { it.first })
            assertEquals(revision, writes.last().second)
            assertEquals(listOf(5, 6, 7, 8), store.pending().map { it.action }.sorted())
            assertEquals(4, store.pending().map { it.operationId }.toSet().size)
        } finally {
            screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
        }
    }
}

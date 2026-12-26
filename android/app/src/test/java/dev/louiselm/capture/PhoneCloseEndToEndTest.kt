package dev.louiselm.capture

import android.app.KeyguardManager
import android.content.DialogInterface
import android.os.Looper
import android.os.PowerManager
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.TextView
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
class PhoneCloseEndToEndTest {
    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(views(view.getChildAt(index)))
    }

    @Test
    fun closeQuietAndWorkingKeepsSiblingAndChecksLostReply() {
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
        val busy = requireNotNull(System.getenv("LOUISELM_E2E_BUSY"))
        val writes = mutableListOf<String>()
        val confirmed = mutableSetOf<String>()
        val transport: PhoneControlTransport = { config, endpoint, body, maySend ->
            val request = body.optJSONObject("request")
            val reply = PinnedHttps.phoneControl(config, endpoint, body, maySend)
            if (request?.optInt("action") == 14) {
                writes.add(request.getString("subject_id"))
                // Lose the answer after forwarding. Only a separate history read can settle it.
                PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE)
            } else {
                check(request?.optInt("action") != 89)
                if (reply is PhoneControlReply.ActionHistory && reply.record.action == 14 &&
                    reply.record.state == PhoneActionState.COMPLETED) confirmed.add(reply.record.subjectId)
                reply
            }
        }
        val screen = Robolectric.buildActivity(PhoneControlActivity::class.java)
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
        fun cards() = views(activity.conversation).filterIsInstance<PhoneSessionCard>().filter { it.isShown }.toList()
        fun close(id: String) {
            val card = cards().single { it.target == PhoneControlTarget(target.controllerId, id) }
            val action = card.createAccessibilityNodeInfo().actionList.single { it.label?.startsWith("Close ") == true }
            assertTrue(card.performAccessibilityAction(action.id, null))
            drain()
        }
        fun checkClosed(id: String) {
            repeat(12) {
                if (id in confirmed && cards().none { it.target.subjectId == id }) return
                shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
                drain()
            }
            assertTrue("missing owner completion", id in confirmed)
            assertTrue("closed card remained", cards().none { it.target.subjectId == id })
        }
        try {
            screen.setup()
            ReflectionHelpers.setField(activity, "client", PhoneControlClient(app, transport = transport))
            ReflectionHelpers.setField(activity, "pendingActionsStore", store)
            drain()
            val survivor = cards().single { it.target.subjectId !in setOf(target.subjectId, busy) }.target
            close(target.subjectId)
            assertEquals(listOf(target.subjectId), writes)
            checkClosed(target.subjectId)
            close(busy)
            val dialog = requireNotNull(ShadowAlertDialog.getLatestAlertDialog())
            assertTrue(dialog.isShowing)
            assertTrue(views(requireNotNull(dialog.window).decorView).filterIsInstance<TextView>()
                .any { it.text.contains("2 waiting messages") })
            assertEquals(1, writes.size)
            dialog.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
            drain()
            checkClosed(busy)
            assertEquals(listOf(target.subjectId, busy), writes)
            assertEquals(survivor, cards().single().target)
        } finally {
            screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
        }
    }
}

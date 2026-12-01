package dev.louiselm.capture

import android.app.KeyguardManager
import android.content.DialogInterface
import android.content.Intent
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import java.nio.file.Files
import java.nio.file.Paths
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
        var originalSend: JSONObject? = null
        val originalControls = mutableMapOf<String, JSONObject>()
        val transport: PhoneControlTransport = { config, endpoint, body, maySend ->
            val request = body.optJSONObject("request")
            val action = request?.optInt("action") ?: 0
            if (endpoint == "request" && action in 5..8) writes.add(action to requireNotNull(request).getLong("expected_revision"))
            if (endpoint == "request" && action in 5..8) originalControls[requireNotNull(request).getString("operation_id")] = JSONObject(body.toString())
            if (endpoint == "request" && action == 3) originalSend = JSONObject(body.toString())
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
        fun <T> background(block: () -> T): T {
            var result: Result<T>? = null
            val thread = Thread { result = runCatching(block) }
            thread.start()
            thread.join()
            return requireNotNull(result).getOrThrow()
        }
        val sync = Paths.get(requireNotNull(System.getenv("LOUISELM_E2E_QUEUE_SYNC")))
        var cleanupSequence = 0
        fun cleanup(operation: String): JSONObject {
            val sequence = cleanupSequence++
            val response = sync.resolve("response-$sequence")
            Files.writeString(sync.resolve("request-$sequence"), operation)
            val deadline = System.nanoTime() + Duration.ofSeconds(20).toNanos()
            while (!Files.exists(response)) {
                check(System.nanoTime() < deadline) { "Desktop cleanup timed out" }
                Thread.sleep(20)
            }
            return JSONObject(Files.readString(response))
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
            val client = PhoneControlClient(app, transport = transport)
            ReflectionHelpers.setField(activity, "client", client)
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
            val period = ReflectionHelpers.getField<PhoneControlPeriod>(activity, "period")
            val current = background {
                (client.readSession(period, target, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            val send = background {
                (client.sendPrompt(period, target, current.revision, "private queued end-to-end Send", store,
                    SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertEquals(PhoneActionState.QUEUED, requireNotNull(send.record).state)
            assertEquals("not_completed", cleanup(send.pending.operationId).getString("code"))
            val withSend = background {
                (client.readSession(period, target, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            val queue = requireNotNull(withSend.queue)
            val queued = queue.entries.single { it.text == "private queued end-to-end Send" }
            for (control in store.pending().filter { it.action in 5..8 }) {
                val before = background {
                    (client.readActionHistory(period, control, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
                }
                assertEquals(PhoneActionState.COMPLETED, before.state)
                repeat(2) { assertEquals("action_details_removed", cleanup(control.operationId).getString("type")) }
                val after = background {
                    (client.readActionHistory(period, control, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
                }
                assertEquals(PhoneActionState.DETAILS_REMOVED, after.state)
                val duplicate = background { PinnedHttps.phoneControl(pairing, "request", requireNotNull(originalControls[control.operationId])) { true } }
                assertTrue(duplicate is PhoneControlReply.Failure ||
                    duplicate is PhoneControlReply.ActionHistory && duplicate.record.state == PhoneActionState.DETAILS_REMOVED)
            }
            val afterControlCleanup = background {
                (client.readSession(period, target, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertEquals(queue, afterControlCleanup.queue)
            val cancelled = background {
                (client.queueAction(period, target, queue.revision, 5, queued.id, pendingStore = store,
                    nowMs = SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertEquals(PhoneActionState.COMPLETED, requireNotNull(cancelled.record).state)
            var outcome: PhoneActionRecord? = null
            var retries = 0
            while (outcome?.state != PhoneActionState.REMOVED && retries++ < 50) {
                outcome = background {
                    (client.readActionHistory(period, send.pending, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
                }
                if (outcome?.state != PhoneActionState.REMOVED) Thread.sleep(100)
            }
            assertEquals(PhoneActionState.REMOVED, requireNotNull(outcome).state)
            assertTrue(requireNotNull(outcome).acceptedEvidence.isNotEmpty())
            assertEquals("", requireNotNull(outcome).dispatchedEvidence)
            repeat(2) { assertEquals("action_details_removed", cleanup(send.pending.operationId).getString("type")) }
            val cleaned = background {
                (client.readActionHistory(period, send.pending, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertEquals(PhoneActionState.DETAILS_REMOVED, cleaned.state)
            val duplicate = background { PinnedHttps.phoneControl(pairing, "request", requireNotNull(originalSend)) { true } }
            assertTrue(duplicate is PhoneControlReply.Failure ||
                duplicate is PhoneControlReply.ActionHistory && duplicate.record.state == PhoneActionState.DETAILS_REMOVED)
            val afterDuplicate = background {
                (client.readSession(period, target, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertTrue(requireNotNull(afterDuplicate.queue).entries.none { it.text == "private queued end-to-end Send" })
        } finally {
            screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
        }
    }
}

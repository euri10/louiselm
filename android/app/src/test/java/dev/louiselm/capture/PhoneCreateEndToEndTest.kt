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
import java.util.concurrent.Executors
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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
import org.robolectric.util.ReflectionHelpers

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], shadows = [EndToEndPairingFixture::class, EndToEndKeysFixture::class,
    EndToEndAuthenticatorFixture::class, PhoneScreenLocalKeyFixture::class], instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneCreateEndToEndTest {
    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(views(view.getChildAt(index)))
    }

    @Test
    fun createsAndReconcilesTheOriginalOperationAcrossControllerReplacement() {
        val controlPort = System.getenv("LOUISELM_E2E_CREATE_PORT")
        assumeTrue(controlPort != null)
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions("${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        val pairing = requireNotNull(PairingStore(app).load())
        val keyHash = JSONObject(requireNotNull(javaClass.getResourceAsStream("/phone-control-v1.json"))
            .bufferedReader().use { it.readText() }).getJSONObject("proof").getString("enrolled_key_hash")
        PhoneControlStore(app).saveGrant(PhoneControlGrant(requireNotNull(System.getenv("LOUISELM_E2E_GRANT")), 1,
            pairing.receiverIdentitySha256, phoneControlPairingBinding(pairing), keyHash, TEST_PHONE_READ_KEY_HASH))
        val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val keyAccess = { create: Boolean -> if (create) initialized = true; if (initialized) key else null }
        val pendingStore = PendingPhoneActionStore(app, keyAccess)
        var submitted: JSONObject? = null
        var submittedPending: PendingPhoneAction? = null
        var receipt: PhoneActionRecord? = null
        var creates = 0
        val transport: PhoneControlTransport = { config, endpoint, body, maySend ->
            val request = body.optJSONObject("request")
            if (endpoint == "request" && request?.optInt("action") == 51) {
                submittedPending = pendingStore.pending().single { it.operationId == request.getString("operation_id") }
            }
            val result = PinnedHttps.phoneControl(config, endpoint, body, maySend)
            if (endpoint == "request" && request?.optInt("action") == 51) {
                creates++
                submitted = JSONObject(body.toString())
                assertTrue("creation must return its durable receipt", result is PhoneControlReply.ActionHistory)
                receipt = (result as PhoneControlReply.ActionHistory).record
            }
            result
        }
        fun desktop(command: String): JSONObject = Socket("127.0.0.1", requireNotNull(controlPort).toInt()).use { socket ->
            socket.soTimeout = 20000
            socket.getOutputStream().write("$command\n".toByteArray())
            JSONObject(requireNotNull(socket.getInputStream().bufferedReader().readLine()))
        }
        val screen = Robolectric.buildActivity(PhoneControlActivity::class.java)
        val activity = screen.get()
        ReflectionHelpers.getField<ExecutorService>(activity, "networkExecutor").shutdown()
        val executor = PausedExecutorService()
        val io = Executors.newSingleThreadExecutor()
        ReflectionHelpers.setField(activity, "networkExecutor", executor)
        fun drain() = repeat(12) { executor.runAll(); shadowOf(Looper.getMainLooper()).idle() }
        fun button(text: String) = views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.isShown && it.text.toString() == text }
        fun idle() = views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.isShown && it.text.toString() == activity.getString(R.string.phone_state_ready) &&
                it.contentDescription == activity.getString(R.string.phone_session_state, activity.getString(R.string.phone_state_ready))
        }
        fun text() = views(activity.window.decorView).filterIsInstance<TextView>().filter { it.isShown }
            .joinToString("\n") { it.text.toString() }
        try {
            screen.setup()
            val client = PhoneControlClient(app, transport = transport)
            ReflectionHelpers.setField(activity, "client", client)
            ReflectionHelpers.setField(activity, "pendingActionsStore", pendingStore)
            drain()

            drain()
            assertTrue(text().contains(activity.getString(R.string.phone_no_sessions)))
            button(activity.getString(R.string.phone_tools_more)).performClick()
            drain()
            button("New Session").performClick()
            drain()
            val project = requireNotNull(System.getenv("LOUISELM_E2E_CREATE_PROJECT"))
            fun row(prefix: String) = views(activity.window.decorView).filterIsInstance<Button>()
                .single { it.isShown && it.contentDescription?.startsWith(prefix) == true }
            val folder = project.substringAfterLast('/')
            row("Project. ").performClick()
            row("$folder. $project").performClick()
            row("Agent. ").performClick()
            button("Codex").performClick()
            assertEquals("Project. $folder. $project", row("Project. ").contentDescription)
            assertEquals("Agent. Codex", row("Agent. ").contentDescription)
            assertEquals(0, creates)
            assertTrue(button(activity.getString(R.string.phone_selection_create)).isEnabled)
            button(activity.getString(R.string.phone_selection_create)).performClick()
            drain()
            assertEquals(1, creates)
            val original = requireNotNull(receipt)
            val pending = requireNotNull(submittedPending)
            assertEquals(original.operationId, pending.operationId)
            assertEquals(original.subjectId, pending.subjectId)
            val first = desktop("inspect")
            assertEquals(1, first.getInt("count"))
            assertEquals("session-1", first.getString("id"))
            assertEquals("codex", first.getString("agent"))
            assertEquals(project, first.getString("cwd"))
            assertEquals(0, first.getInt("turns"))
            assertTrue(first.getBoolean("attached"))
            assertEquals(original.subjectId, first.getJSONObject("identity").getString("subject_id"))
            repeat(12) {
                if (!idle()) {
                    button(activity.getString(R.string.phone_refresh)).performClick()
                    drain()
                }
            }
            assertTrue("phone must open the created Session", idle())
            assertEquals(PhoneControlTarget(original.controllerId, original.subjectId), activity.sessionScreen.target)
            button(activity.getString(R.string.phone_sessions)).performClick()
            drain()
            val only = views(activity.window.decorView).filterIsInstance<PhoneSessionCard>().single { it.isShown }
            assertEquals(PhoneControlTarget(original.controllerId, original.subjectId), only.target)
            assertFalse(text().contains(activity.getString(R.string.phone_no_sessions)))
            val message = requireNotNull(submitted)
            val repeated = io.submit<PhoneControlReply> { PinnedHttps.phoneControl(pairing, "request", message) { true } }.get()
            assertEquals("repeated signed requests must be refused", PhoneControlOutcome.UNAVAILABLE,
                (repeated as PhoneControlReply.Failure).outcome)
            val replacement = desktop("replace ${original.operationId}")
            assertEquals(first.getString("id"), replacement.getString("id"))
            assertNotEquals(original.controllerId, replacement.getJSONObject("identity").getString("controller_id"))
            val stale = io.submit<PhoneControlReply> { PinnedHttps.phoneControl(pairing, "request", message) { true } }.get()
            assertEquals("original create must remain refused after replacement", PhoneControlOutcome.UNAVAILABLE,
                (stale as PhoneControlReply.Failure).outcome)
            val period = ReflectionHelpers.getField<PhoneControlPeriod>(activity.authority, "period")
            val history = io.submit<PhoneControlResult<PhoneActionRecord>> {
                client.readActionHistory(period, pending, android.os.SystemClock.elapsedRealtime()) { true }
            }.get()
            assertTrue("historical creation remains readable", history is PhoneControlResult.Value)
            val retained = (history as PhoneControlResult.Value).value
            assertEquals(original.operationId, retained.operationId)
            assertEquals(original.controllerId, retained.controllerId)
            assertEquals(original.subjectId, retained.subjectId)
            assertEquals(original.acceptedEvidence, retained.acceptedEvidence)
            val oldSession = io.submit<PhoneControlResult<PhoneControlReply.SessionPage>> {
                client.readSession(period, PhoneControlTarget(original.controllerId, original.subjectId),
                    android.os.SystemClock.elapsedRealtime()) { true }
            }.get()
            assertEquals("the historical Session must not address the replacement", PhoneControlOutcome.STALE_SUBJECT,
                (oldSession as PhoneControlResult.Failure).outcome)
            val after = desktop("inspect")
            assertEquals(replacement.getJSONObject("identity").getString("controller_id"),
                after.getJSONObject("identity").getString("controller_id"))
            assertEquals(replacement.getJSONObject("identity").getString("subject_id"),
                after.getJSONObject("identity").getString("subject_id"))
            assertEquals(1, after.getInt("count"))
            assertEquals(0, after.getInt("turns"))
            assertEquals(1, creates)
        } finally {
            screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
            io.shutdownNow()
        }
    }
}

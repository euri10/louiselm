package dev.louiselm.capture

import android.app.KeyguardManager
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.RadioButton
import android.widget.TextView
import java.net.Socket
import java.time.Duration
import java.util.concurrent.ExecutorService
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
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
class PhoneAnswerEndToEndTest {
    private fun named(input: EditText, name: String) = views(input.rootView).filterIsInstance<TextView>()
        .any { it.labelFor == input.id && it.text.toString() == name }

    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(views(view.getChildAt(index)))
    }

    private fun coordinate(command: String, expected: String) {
        Socket("127.0.0.1", requireNotNull(System.getenv("LOUISELM_E2E_ANSWER_PORT")).toInt()).use { socket ->
            socket.soTimeout = 30_000
            socket.getOutputStream().write("$command\n".toByteArray())
            assertTrue(socket.getInputStream().bufferedReader().readLine() == expected)
        }
    }

    @Test
    fun phoneFirstAnswerWins() = answer("phone")

    @Test
    fun desktopFirstAnswerWins() = answer("desktop")

    @Test
    fun cancelledCardCannotAnswerReusedRequestId() = answer("reused")

    @Test
    fun readOnlyQuestionCannotBeAnswered() = answer("readOnly")

    @Test
    fun missingReadCannotRevealQuestion() = answer("noRead")

    @Test
    fun revokedGrantCannotAnswer() = answer("revoked")

    @Test
    fun cutoffRacingAnswerCannotReachAgent() = answer("cutoff")

    @Test
    fun staleTargetAfterEditorRestartCannotAnswer() = answer("staleTarget")

    @Test
    fun expiredPeriodCannotAnswer() = answer("expired")

    @Test
    fun interruptedReplyReconcilesAfterReopen() = answer("lost")

    @Test
    fun missingOwnerProofRemainsUnknownAfterRestart() = answer("unknown")

    @Test
    fun phonePlanFeedbackWins() = answer("planPhone")

    @Test
    fun desktopPlanWins() = answer("planDesktop")

    @Test
    fun phoneQuestionSetWins() = answer("setPhone")

    @Test
    fun desktopQuestionSetWins() = answer("setDesktop")

    @Test
    fun phonePartialQuestionWins() = answer("setPartial")

    @Test
    fun phoneCancelQuestionWins() = answer("setCancel")

    private fun answer(case: String) {
        assumeTrue(System.getenv("LOUISELM_E2E_ANSWER_PORT") != null)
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
        val storageKey = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var keyCreated = false
        val keyAccess: (Boolean) -> javax.crypto.SecretKey? = { create ->
            if (create) keyCreated = true
            if (keyCreated) storageKey else null
        }
        var answersPosted = 0
        var refusal: PhoneControlOutcome? = null
        var answerReply: PhoneControlReply? = null
        val failures = mutableListOf<String>()
        var originalOperation: String? = null
        var originalPeriod: String? = null
        var reconciledPeriod: String? = null
        var reconciledRecord: PhoneActionRecord? = null
        lateinit var chosenRow: PhoneControlTarget
        var allowHistory = false
        val interrupted = case == "lost" || case == "unknown"
        val plan = case == "planPhone" || case == "planDesktop"
        val questionSet = case.startsWith("set")
        val transport: PhoneControlTransport = { pairing, endpoint, body, maySend ->
            val request = body.optJSONObject("request")
            val action = request?.optInt("action")
            if (endpoint == "request" && action == 4) {
                answersPosted++
                originalOperation = requireNotNull(request).getString("operation_id")
                originalPeriod = request.getString("period_id")
                assertEquals(chosenRow, PhoneControlTarget(request.getString("controller_id"), request.getString("subject_id")))
                assertEquals("Answer identity must be reserved before transmission", 1,
                    PendingPhoneActionStore(app, keyAccess).pending().count { it.operationId == originalOperation })
            }
            val reply = PinnedHttps.phoneControl(pairing, endpoint, body, maySend)
            if (reply is PhoneControlReply.Failure) failures.add("$action:${reply.outcome}")
            if (endpoint == "request" && action == 4) {
                answerReply = reply
                if (reply is PhoneControlReply.Failure) refusal = reply.outcome
            }
            when {
                interrupted && action == 4 -> PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE)
                interrupted && action == 2 && request.optString("payload") == "00$originalOperation" && !allowHistory ->
                    PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE)
                interrupted && action == 2 && request.optString("payload") == "00$originalOperation" &&
                    reply is PhoneControlReply.ActionHistory && reply.record.operationId == originalOperation -> {
                    reconciledPeriod = request.getString("period_id")
                    reconciledRecord = reply.record
                    reply
                }
                else -> reply
            }
        }
        fun drain() { executor.runAll(); shadowOf(Looper.getMainLooper()).idle() }
        fun button(text: String) = views(activity.window.decorView).filterIsInstance<Button>().single { it.text.toString() == text }
        fun visible(text: String) = views(activity.window.decorView).filterIsInstance<TextView>().any { it.isShown && it.text.toString() == text }
        fun expandHistory(screen: PhoneControlActivity) {
            views(screen.window.decorView).filterIsInstance<Button>().singleOrNull {
                it.isShown && it.text == screen.getString(R.string.phone_earlier)
            }?.performClick()
        }
        var screenClosed = false
        try {
            screen.setup()
            ReflectionHelpers.setField(activity, "client", PhoneControlClient(app, transport = transport))
            ReflectionHelpers.setField(activity, "pendingActionsStore", PendingPhoneActionStore(app, keyAccess))
            drain()
            arrangeFixtureAct(activity, ::drain)
            repeat(12) { drain() }
            if (case == "noRead") {
                assertTrue("Missing Read must be refused or yield an empty authorized list",
                    visible(activity.getString(R.string.phone_out_of_scope)) || visible(activity.getString(R.string.phone_no_sessions)))
                assertFalse(visible(activity.getString(R.string.phone_current_interactions)))
                assertFalse(views(activity.window.decorView).filterIsInstance<PhoneSessionCard>().any {
                    it.isShown && views(it).showsSessionName("Answer fixture")
                })
                return
            }
            val row = views(activity.window.decorView).filterIsInstance<PhoneSessionCard>()
                .singleOrNull { it.isShown && views(it).showsSessionName("Answer fixture") }
            val displayed = views(activity.window.decorView).filterIsInstance<TextView>()
                .filter { it.isShown }.joinToString(" | ") { it.text.toString() }
            assertTrue("Authorized Session row missing; failures=$failures; displayed: $displayed", row != null)
            chosenRow = requireNotNull(row).target
            requireNotNull(row).performClick()
            repeat(12) { drain() }
            assertTrue(visible(activity.getString(R.string.phone_current_interactions)))
            val question = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }
                .first { if (plan) it.startsWith("Plan #") && it.contains("byvq approval QA")
                    else it.startsWith("Question #") && it.endsWith(": Which QA color?") }
            if (case == "readOnly") {
                assertFalse("A read-only Session must not offer a choice",
                    views(activity.window.decorView).any { it.isShown && it is RadioButton })
                assertFalse(views(activity.window.decorView).filterIsInstance<Button>().any {
                    it.isShown && it.text.toString() == "Answer"
                })
                assertEquals(0, answersPosted)
                // Skip the screen. The laptop itself must refuse an answer from this phone.
                val page = requireNotNull(activity.sessionScreen.sessionPage)
                val asked = requireNotNull(page.currentInteractions).entries.filterIsInstance<PhoneControlEntry.Question>().single()
                activity.client.answerQuestion(requireNotNull(activity.authority.actPeriod), requireNotNull(activity.sessionScreen.target),
                    page.revision, asked.seq, 1, PendingPhoneActionStore(app, keyAccess), SystemClock.elapsedRealtime()) { true }
                assertEquals(1, answersPosted)
                assertEquals(PhoneControlOutcome.OUT_OF_SCOPE, refusal)
                return
            }
            val blue = views(activity.window.decorView).filterIsInstance<RadioButton>()
                .singleOrNull { it.isShown && it.text.toString().contains(if (plan) "Request changes" else "Blue") }
            assertTrue("Current question must offer a selectable Blue option", blue != null)
            val openDisplay = views(activity.window.decorView).filterIsInstance<TextView>()
                .filter { it.isShown }.joinToString(" | ") { it.text.toString() }
            assertTrue("Blue must be enabled; failures=$failures; displayed: $openDisplay", requireNotNull(blue).isEnabled)
            requireNotNull(blue).performClick()
            if (plan) views(activity.window.decorView).filterIsInstance<EditText>()
                .single { it.isShown && named(it, "Your feedback") }.setText("Please revise step two")
            if (questionSet) {
                val checks = views(activity.window.decorView).filterIsInstance<CheckBox>().filter { it.isShown }.toList()
                checks.single { it.text.toString().contains("Circle") }.performClick()
                checks.single { it.text.toString().contains("Square") }.performClick()
                val notes = views(activity.window.decorView).filterIsInstance<EditText>().filter {
                    it.isShown && named(it, "Your notes")
                }.toList()
                notes[2].setText("Extra")
            }
            assertTrue("Blue must be selected", blue.isChecked)
            val answer = button("Answer")
            assertTrue(answer.isEnabled)
            if (case == "expired") {
                assertNotNull(activity.authority.actPeriod)
                shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(6))
                // Read renewal is queued on the paused executor. The old card cannot submit.
                assertNull(activity.authority.period)
                assertNull(activity.authority.actPeriod)
                assertFalse(answer.isEnabled)
                answer.performClick()
                repeat(12) { drain() }
                assertTrue(activity.authority.period?.readOnly == true)
                assertTrue(visible(question))
                assertTrue(visible(activity.getString(R.string.phone_read_unlocked)))
                assertNull(activity.authority.actPeriod)
                assertEquals(0, answersPosted)
                return
            }
            if (case == "desktop" || case == "planDesktop" || case == "setDesktop") coordinate("desktop", "desktop")
            if (case == "reused") coordinate("replace", "replaced")
            if (case == "revoked") coordinate("revoke", "revoked")
            if (case == "staleTarget") coordinate("restart", "restarted")
            val submit = when (case) {
                "setPartial" -> button("Chat about this")
                "setCancel" -> button("Cancel question")
                else -> answer
            }
            assertTrue(submit.performClick())
            if (case == "phone") answer.performClick() // An immediate duplicate must not send another response.
            repeat(12) { drain() }
            if (case == "revoked") {
                assertEquals(1, answersPosted)
                assertEquals(PhoneControlOutcome.REVOKED, refusal)
                return
            }
            if (case == "cutoff") {
                assertEquals(1, answersPosted)
                val reply = answerReply
                assertTrue("Cutoff must not acknowledge an accepted answer",
                    (reply is PhoneControlReply.Failure && reply.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAVAILABLE)) ||
                        (reply is PhoneControlReply.ActionHistory && reply.record.state in setOf(PhoneActionState.UNKNOWN, PhoneActionState.FENCED_NO_EFFECT)))
                return
            }
            if (case == "staleTarget") {
                assertEquals(1, answersPosted)
                assertTrue(refusal == PhoneControlOutcome.STALE_SUBJECT || refusal == PhoneControlOutcome.UNAVAILABLE)
                return
            }
            if (case == "reused") {
                coordinate("pending", "pending")
                button(activity.getString(R.string.phone_refresh)).performClick()
                repeat(3) { drain() }
                assertTrue(visible(activity.getString(R.string.phone_current_interactions)))
                expandHistory(activity)
                assertTrue(visible(question))
                return
            }
            coordinate("verify", "verified")
            if (interrupted) {
                assertEquals(1, answersPosted)
                val original = requireNotNull(originalOperation)
                assertEquals(1, PendingPhoneActionStore(app, keyAccess).pending().count { it.operationId == original })
                if (case == "unknown") coordinate("restart", "restarted")
                screen.close()
                screenClosed = true
                executor.runAll()
                shadowOf(Looper.getMainLooper()).idle()
                executor.shutdownNow()
                allowHistory = true
                val reopened = Robolectric.buildActivity(PhoneControlActivity::class.java)
                val reopenedActivity = reopened.get()
                ReflectionHelpers.getField<ExecutorService>(reopenedActivity, "networkExecutor").shutdown()
                val reopenedExecutor = PausedExecutorService()
                ReflectionHelpers.setField(reopenedActivity, "networkExecutor", reopenedExecutor)
                fun reopenDrain() { reopenedExecutor.runAll(); shadowOf(Looper.getMainLooper()).idle() }

                try {
                    reopened.setup()
                    ReflectionHelpers.setField(reopenedActivity, "client", PhoneControlClient(app, transport = transport))
                    ReflectionHelpers.setField(reopenedActivity, "pendingActionsStore", PendingPhoneActionStore(app, keyAccess))
                    reopenDrain()
                    repeat(12) { reopenDrain() }
                    assertTrue("Reopen must read the original operation with fresh authority",
                        reconciledPeriod != null && reconciledPeriod != originalPeriod)
                    val recovered = requireNotNull(reconciledRecord)
                    if (case == "unknown") {
                        assertEquals(PhoneActionState.UNKNOWN, recovered.state)
                        assertTrue(recovered.acceptedEvidence.isEmpty())
                    } else {
                        assertTrue("Recorded acceptance must survive the lost reply", recovered.acceptedEvidence.isNotEmpty())
                    }
                    assertEquals("Reopen must not resend Answer", 1, answersPosted)
                    if (case == "lost") {
                        views(reopenedActivity.window.decorView).filterIsInstance<PhoneSessionCard>()
                            .single { it.isShown && views(it).showsSessionName("Answer fixture") }.performClick()
                        repeat(3) { reopenDrain() }
                        expandHistory(reopenedActivity)
                        val text = views(reopenedActivity.window.decorView).filterIsInstance<TextView>()
                            .filter { it.isShown }.map { it.text.toString() }.toList()
                        assertFalse(text.contains(reopenedActivity.getString(R.string.phone_current_interactions)))
                        assertTrue(text.contains(question))
                    }
                } finally {
                    reopened.close()
                    reopenedExecutor.runAll()
                    shadowOf(Looper.getMainLooper()).idle()
                    reopenedExecutor.shutdownNow()
                }
                return
            }
            button(activity.getString(R.string.phone_refresh)).performClick()
            repeat(12) { drain() }
            assertFalse(visible(activity.getString(R.string.phone_current_interactions)))
            expandHistory(activity)
            val finalDisplay = views(activity.window.decorView).filterIsInstance<TextView>()
                .filter { it.isShown }.joinToString(" | ") { it.text.toString() }
            assertTrue("Retired question missing from history; answer=$answerReply; failures=$failures; displayed: $finalDisplay", visible(question))
            if (!plan) assertTrue(visible("Blue – QA blue\nQA preview: blue"))
        } finally {
            if (!screenClosed) screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
        }
    }
}

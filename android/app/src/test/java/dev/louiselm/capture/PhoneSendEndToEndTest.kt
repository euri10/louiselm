package dev.louiselm.capture

import android.app.KeyguardManager
import android.content.Intent
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.TextView
import java.nio.file.Files
import java.nio.file.Paths
import java.nio.file.StandardWatchEventKinds
import java.time.Duration
import java.util.concurrent.ExecutorService
import java.util.concurrent.TimeUnit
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
@Config(sdk = [30], shadows = [EndToEndPairingFixture::class, EndToEndKeysFixture::class,
    EndToEndAuthenticatorFixture::class, PhoneScreenLocalKeyFixture::class],
    instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneSendEndToEndTest {
    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (i in 0 until view.childCount) yieldAll(views(view.getChildAt(i)))
    }

    @Test
    fun phoneSendsReviewedTextAndReadsTheAgentsReply() {
        val sync = System.getenv("LOUISELM_E2E_SEND_SYNC")
        assumeTrue(sync != null)
        val directory = Paths.get(requireNotNull(sync))
        fun desktopStep(step: String) {
            directory.fileSystem.newWatchService().use { changes ->
                directory.register(changes, StandardWatchEventKinds.ENTRY_CREATE)
                Files.createFile(directory.resolve(step))
                while (!Files.exists(directory.resolve("$step.done"))) {
                    val event = requireNotNull(changes.poll(60, TimeUnit.SECONDS)) { "Desktop did not finish $step" }
                    event.pollEvents()
                    check(event.reset()) { "Desktop fixture directory disappeared" }
                }
            }
        }
        var text = requireNotNull(System.getenv("LOUISELM_E2E_SEND_TEXT"))
        val selectedName = "Phone Send target"
        val otherName = "Second phone Session"
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions("${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        val config = requireNotNull(PairingStore(app).load())
        val keyHash = JSONObject(requireNotNull(javaClass.getResourceAsStream("/phone-control-v1.json"))
            .bufferedReader().use { it.readText() }).getJSONObject("proof").getString("enrolled_key_hash")
        val grant = PhoneControlGrant(requireNotNull(System.getenv("LOUISELM_E2E_GRANT")),
            requireNotNull(System.getenv("LOUISELM_E2E_GRANT_REVISION")).toLong(), config.receiverIdentitySha256,
            phoneControlPairingBinding(config), keyHash, TEST_PHONE_READ_KEY_HASH)
        PhoneControlStore(app).saveGrant(grant)
        val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var created = false
        val keyAccess: (Boolean) -> javax.crypto.SecretKey? = { create ->
            if (create) created = true
            if (created) key else null
        }
        var refused: JSONObject? = null
        var excluded = false
        var posted = 0
        var lostAcknowledgements = 0
        var loseAcknowledgement = false
        var disabled = false
        var deniedByReceiver = false
        var original: String? = null
        var firstReceipt: PhoneActionRecord? = null
        var originalHistory: PhoneActionRecord? = null
        lateinit var chosenRow: PhoneControlTarget
        var reconnected = false
        var reconciled = false
        var historyReads = 0
        val authorizedHistoryReads = mutableMapOf<String, Int>()
        val transport: PhoneControlTransport = transport@{ pairing, endpoint, body, maySend ->
            assertFalse("phone transport must run off the main thread", Looper.getMainLooper().thread == Thread.currentThread())
            val request = body.optJSONObject("request")
            if (request?.optInt("action") == 3 && refused == null) {
                // Refuse the envelope before reservation. Retain the intact
                // signed request to simulate a delayed copy after recovery.
                refused = JSONObject(body.toString())
                val invalid = JSONObject(body.toString()).put("v", 99)
                val failure = PinnedHttps.phoneControl(pairing, endpoint, invalid, maySend)
                check(failure is PhoneControlReply.Failure && !failure.notTransmitted)
                return@transport failure
            }
            val reply = PinnedHttps.phoneControl(pairing, endpoint, body, maySend)
            if (reply is PhoneControlReply.ActionExcluded && !excluded) {
                val late = requireNotNull(refused)
                assertEquals(late.getJSONObject("request").getString("operation_id"), reply.operationId)
                assertTrue(PinnedHttps.phoneControl(pairing, endpoint, late, maySend) is PhoneControlReply.Failure)
                excluded = true
            }
            if (loseAcknowledgement && request?.optInt("action") == 2) {
                historyReads++
                assertTrue("history requires current foreground authority", maySend())
                if (request.optString("payload") == "00$original" && reply is PhoneControlReply.ActionHistory &&
                    reply.record.operationId == original) {
                    authorizedHistoryReads[reply.record.operationId] = (authorizedHistoryReads[reply.record.operationId] ?: 0) + 1
                }
            }
            if (disabled && reply is PhoneControlReply.Failure && reply.outcome == PhoneControlOutcome.REVOKED) {
                deniedByReceiver = true
                reply
            } else if (endpoint == "request" && request?.optInt("action") == 3) {
                posted++
                original = request.getString("operation_id")
                assertEquals(1, PendingPhoneActionStore(app, keyAccess).pending().count { it.operationId == original })
                assertEquals(chosenRow, PhoneControlTarget(request.getString("controller_id"), request.getString("subject_id")))
                val response = if (reply is PhoneControlReply.Failure) reply.outcome.toString() else reply.javaClass.simpleName
                val phase = when {
                    disabled -> "after Disable"
                    loseAcknowledgement -> "after restart"
                    else -> "first"
                }
                assertTrue("$phase Send must return its archived receipt, got $response", reply is PhoneControlReply.ActionHistory)
                val receipt = (reply as PhoneControlReply.ActionHistory).record
                assertEquals(original, receipt.operationId)
                assertEquals(request.getString("subject_id"), receipt.subjectId)
                assertEquals(grant.grantId, receipt.grantId)
                assertTrue(receipt.acceptedEvidence.isNotEmpty())
                if (!loseAcknowledgement) firstReceipt = receipt
                if (loseAcknowledgement && lostAcknowledgements == 0) {
                    lostAcknowledgements++
                    PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE)
                } else reply
            } else if (reply is PhoneControlReply.ActionHistoryPage && firstReceipt != null) {
                originalHistory = reply.records.singleOrNull { it.operationId == firstReceipt.operationId }
                reply
            } else if (loseAcknowledgement && reply is PhoneControlReply.ActionHistory && reply.record.operationId == original) {
                if (reconnected) {
                    reconciled = reply.record.acceptedEvidence.isNotEmpty()
                    reply
                } else PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE)
            } else reply
        }
        fun open(oldTarget: Boolean = false, historyProof: JSONObject? = null) {
            val intent = Intent(app, PhoneControlActivity::class.java)
            if (oldTarget) {
                intent.putExtra(PhoneControlActivity.ATTENTION, true)
                intent.putExtra(PhoneControlActivity.CONTROLLER_ID, requireNotNull(System.getenv("LOUISELM_E2E_OLD_CONTROLLER")))
                intent.putExtra(PhoneControlActivity.SUBJECT_ID, requireNotNull(System.getenv("LOUISELM_E2E_OLD_SUBJECT")))
            }
            (app as CaptureApplication).phoneAct.lock()
            val screen = Robolectric.buildActivity(PhoneControlActivity::class.java, intent)
            val activity = screen.get()
            ReflectionHelpers.getField<ExecutorService>(activity, "networkExecutor").shutdown()
            val executor = PausedExecutorService()
            ReflectionHelpers.setField(activity, "networkExecutor", executor)
            activity.removalExecutor.shutdown()
            ReflectionHelpers.setField(activity, "removalExecutor", executor)
            fun drain() = repeat(12) { executor.runAll(); shadowOf(Looper.getMainLooper()).idle() }
            fun controls() = views(activity.window.decorView).filter { it.isShown }
            fun button(resource: Int) = controls().filterIsInstance<Button>().single { it.text == activity.getString(resource) }
            fun rows(name: String) = controls().filterIsInstance<PhoneSessionCard>()
                .filter { views(it).showsSessionName(name) }
            fun lines(resource: Int) = controls().filterIsInstance<TextView>()
                .count { it.text.toString() == text && it.contentDescription == activity.getString(resource, text) }
            fun transcript(expected: Int) {
                controls().filterIsInstance<Button>().singleOrNull {
                    it.text == activity.getString(R.string.phone_earlier)
                }?.performClick()
                assertEquals("reviewed prompt in phone transcript", expected, lines(R.string.phone_user_message))
                assertEquals("real echo from the selected Agent", expected, lines(R.string.phone_agent_message))
            }
            try {
                screen.setup()
                ReflectionHelpers.setField(activity, "client", PhoneControlClient(app, transport = transport))
                ReflectionHelpers.setField(activity, "pendingActionsStore", PendingPhoneActionStore(app, keyAccess))
                drain()
                if (disabled && PhoneControlStore(app).grant() == null) {
                    button(R.string.phone_tools_more).performClick()
                    button(R.string.home_settings).performClick()
                    assertTrue(button(R.string.phone_enable).isShown)
                    assertFalse(rows(selectedName).any() || rows(otherName).any())
                    return
                }
                drain()
                if (historyProof != null) {
                    originalHistory = null
                    button(R.string.phone_tools_more).performClick()
                    button(R.string.home_settings).performClick()
                    assertTrue(button(R.string.phone_action_history).performClick())
                    drain()
                    val record = requireNotNull(originalHistory) { "original action missing from signed history" }
                    val first = requireNotNull(firstReceipt)
                    assertEquals(PhoneActionState.COMPLETED, record.state)
                    assertEquals(first.operationId, record.operationId)
                    assertEquals(first.receiverIdentity, record.receiverIdentity)
                    assertEquals(first.controllerId, record.controllerId)
                    assertEquals(first.subjectId, record.subjectId)
                    assertEquals(first.action, record.action)
                    assertEquals(first.payloadHash, record.payloadHash)
                    assertEquals(first.grantId, record.grantId)
                    assertEquals(first.grantRevision, record.grantRevision)
                    assertEquals(first.expectedRevision, record.expectedRevision)
                    assertEquals(first.recordedAtMs, record.recordedAtMs)
                    assertEquals(historyProof.getString("operation_id"), record.operationId)
                    assertEquals(historyProof.getString("controller_id"), record.controllerId)
                    assertEquals(historyProof.getString("subject_id"), record.subjectId)
                    assertEquals(first.acceptedEvidence, record.acceptedEvidence)
                    assertEquals(historyProof.getString("accepted"), record.acceptedEvidence)
                    assertEquals(historyProof.getString("dispatched"), record.dispatchedEvidence)
                    assertEquals(historyProof.getString("completed"), record.completedEvidence)
                    assertEquals(record.completedEvidence, record.evidence)
                    assertHistoryOperationBehindDetails(activity.window.decorView, record.operationId,
                        activity.getString(R.string.phone_action_completed))
                    return
                }
                if (oldTarget) {
                    assertTrue("old target after restart must be stale", controls().filterIsInstance<TextView>().any {
                        it.text.toString() == activity.getString(R.string.phone_stale)
                    })
                    assertFalse(controls().filterIsInstance<Button>().any { it.text == activity.getString(R.string.phone_send) && it.isEnabled })
                    return
                }
                if (disabled) {
                    assertTrue("Disable must refuse a fresh unlock", controls().filterIsInstance<TextView>().any {
                        it.text.toString() == activity.getString(R.string.phone_revoked)
                    })
                    assertFalse(rows(selectedName).any() || rows(otherName).any())
                    return
                }
                if (reconnected) {
                    // The new unlock can rotate connection IDs. History uses the original action.
                    assertTrue("reconnected phone must read original evidence", reconciled)
                    rows(selectedName).single().performClick()
                    drain()
                    drain()
                    button(R.string.phone_reply).performClick()
                    controls().filterIsInstance<EditText>().single().setText(text)
                    drain()
                    assertTrue("recovered evidence must reach the Send UI", activity.reconciliation.evidence.values.any {
                        it.action == 3 && it.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.QUEUED,
                            PhoneActionState.DISPATCHED, PhoneActionState.COMPLETED)
                    })
                    assertFalse("normal progress needs no warning", controls().filterIsInstance<TextView>().any {
                        it.isShown && it.text == activity.getString(R.string.phone_submission_heading)
                    })
                    val warned = controls().filterIsInstance<TextView>().any {
                        it.isShown && it.text.toString() == activity.getString(R.string.phone_send_repeat)
                    }
                    assertEquals("the recovered instruction can only be repeated once completed, with a warning",
                        warned, button(R.string.phone_send).isEnabled)
                    button(R.string.phone_sessions).performClick()
                    drain()
                    val other = rows(otherName).single()
                    chosenRow = other.target
                    other.performClick()
                    drain()
                    button(R.string.phone_reply).performClick()
                    val input = controls().filterIsInstance<EditText>().single()
                    input.setText("This instruction must be refused after Disable")
                    drain()
                    val send = button(R.string.phone_send)
                    assertTrue("second Session was ready before Disable", send.isEnabled)
                    arrangeFixtureAct(activity, ::drain)
                    desktopStep("disable")
                    disabled = true
                    assertTrue(send.performClick())
                    drain()
                    return
                }
                assertEquals("second ready Session available", 1, rows(otherName).count())
                val selected = rows(selectedName).single()
                chosenRow = selected.target
                selected.performClick()
                drain()
                drain()
                button(R.string.phone_reply).performClick()
                val input = controls().filterIsInstance<EditText>().single()
                input.setText(text)
                drain()
                val send = button(R.string.phone_send)
                if (refused == null) {
                    assertTrue(send.performClick())
                    drain()
                    shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(11))
                    drain()
                    assertTrue("signed history excluded the refused operation", excluded)
                    assertTrue(controls().filterIsInstance<TextView>().any {
                        it.text == activity.getString(R.string.phone_submission_fenced)
                    })
                    assertEquals(0, posted)
                    button(R.string.phone_submission_put_back).performClick()
                    drain()
                    assertEquals(text, input.text.toString())
                    button(R.string.phone_refresh).performClick()
                    drain()
                    button(R.string.phone_submission_discard).performClick()
                    org.robolectric.shadows.ShadowAlertDialog.getLatestAlertDialog()
                        .getButton(android.content.DialogInterface.BUTTON_POSITIVE).performClick()
                    drain()
                    assertEquals(0, posted)
                }
                assertTrue("reviewed instruction is ready", send.isEnabled)
                assertTrue(send.performClick())
                drain()
                if (loseAcknowledgement) {
                    val pending = requireNotNull(original)
                    val period = requireNotNull(activity.authority.actPeriod)
                    val deadline = SystemClock.elapsedRealtime() + period.remainingMs(SystemClock.elapsedRealtime())
                    fun retainedSubmission() {
                        val editor = controls().filterIsInstance<EditText>().single()
                        assertEquals("the uncertain Send is no longer editable text", "", editor.text.toString())
                        assertTrue(controls().filterIsInstance<TextView>().any {
                            it.text == activity.getString(R.string.phone_submission_heading)
                        })
                        assertTrue(controls().filterIsInstance<TextView>().any { it !is EditText && it.text.toString() == text })
                        assertTrue(editor.isEnabled)
                        assertFalse("unknown outcome must block a repeat", button(R.string.phone_send).isEnabled)
                        assertEquals(pending, original)
                        assertEquals(2, posted)
                    }
                    shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(11))
                    drain()
                    fun authorizedReads() = authorizedHistoryReads[pending] ?: 0
                    assertTrue("authorized foreground read reaches the original operation", authorizedReads() > 0)
                    retainedSubmission()

                    // Queue the next poll before pausing, but do not run its executor yet.
                    shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(11))
                    screen.pause()
                    var readsBefore = historyReads
                    var authorizedBefore = authorizedReads()
                    shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(20))
                    drain()
                    assertEquals("background must not read action history", readsBefore, historyReads)
                    screen.resume()
                    drain()
                    shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(11))
                    drain()
                    assertTrue("foreground reconnect must read the original operation", historyReads > readsBefore)
                    assertTrue("foreground read must receive owner evidence", authorizedReads() > authorizedBefore)
                    assertEquals("passive reads must not renew the working period", deadline,
                        SystemClock.elapsedRealtime() + period.remainingMs(SystemClock.elapsedRealtime()))
                    retainedSubmission()

                    screen.pause()
                    shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(false)
                    drain()
                    readsBefore = historyReads
                    authorizedBefore = authorizedReads()
                    shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(20))
                    drain()
                    assertEquals("locked phone must not read action history", readsBefore, historyReads)
                    shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
                    screen.resume()
                    assertTrue(activity.authority.actPeriod === period)
                    drain()
                    drain()
                    shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(11))
                    drain()
                    assertTrue("phone unlock permits the original history read", historyReads > readsBefore)
                    assertTrue("phone unlock receives owner evidence", authorizedReads() > authorizedBefore)
                    retainedSubmission()

                    screen.pause()
                    readsBefore = historyReads
                    authorizedBefore = authorizedReads()
                    shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(6))
                    drain()
                    screen.resume()
                    assertTrue(activity.authority.actPeriod == null)
                    drain()
                    drain()
                    shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(11))
                    drain()
                    assertTrue("read reopens silently after expiry", historyReads > readsBefore)
                    assertTrue("fresh read receives owner evidence", authorizedReads() > authorizedBefore)
                    retainedSubmission()
                    reconnected = true
                    shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(11))
                    drain()
                    assertTrue("the foreground Activity must reconcile the original Send", reconciled)
                    assertTrue("recovered evidence must reach the current Send UI", activity.reconciliation.evidence.values.any {
                        it.action == 3 && it.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.QUEUED,
                            PhoneActionState.DISPATCHED, PhoneActionState.COMPLETED)
                    })
                    assertFalse("normal progress needs no warning", controls().filterIsInstance<TextView>().any {
                        it.isShown && it.text == activity.getString(R.string.phone_submission_heading)
                    })
                    assertEquals("reconciliation must not send again", 2, posted)
                    // Replacing a working period can reconnect the desktop controller;
                    // select its current identity instead of retargeting the stale row.
                    assertTrue(button(R.string.phone_sessions).performClick())
                    drain()
                    val current = rows(selectedName).single()
                    chosenRow = current.target
                    assertTrue(current.performClick())
                    drain()
                }
                // A refresh observes the receiver and Agent even when the Send reply was lost.
                for (attempt in 1..12) {
                    assertTrue("refresh should be enabled", button(R.string.phone_refresh).isEnabled)
                    assertTrue(button(R.string.phone_refresh).performClick())
                    drain()
                    if (lines(R.string.phone_agent_message) > 0) break
                }
                transcript(1)
                button(R.string.phone_sessions).performClick()
                drain()
                rows(otherName).single().performClick()
                drain()
                transcript(0)
            } finally {
                screen.close()
                executor.runAll()
                shadowOf(Looper.getMainLooper()).idle()
                executor.shutdownNow()
            }
        }
        open()
        assertEquals(1, posted)
        val firstOperation = requireNotNull(original)
        Files.writeString(directory.resolve("first-operation"), firstOperation)
        desktopStep("restart")
        assertEquals("same mobile enrollment after desktop restart", grant, PhoneControlStore(app).grant())
        val firstProof = JSONObject(Files.readString(directory.resolve("first-proof.json")))
        open(historyProof = firstProof)
        desktopStep("start-editor")
        open(oldTarget = true)
        loseAcknowledgement = true
        text = requireNotNull(System.getenv("LOUISELM_E2E_NEXT_TEXT"))
        open()
        assertFalse("second Send must have a fresh identity", firstOperation == original)
        assertEquals(1, PendingPhoneActionStore(app, keyAccess).pending().count { it.operationId == original })
        reconnected = true
        open()
        open()
        assertEquals("one delivered POST per reviewed Send", 2, posted)
        assertEquals("successful acknowledgement withheld after delivery", 1, lostAcknowledgements)
        assertTrue("desktop Disable revokes the active phone", deniedByReceiver)
    }
}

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
import org.json.JSONArray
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
    EndToEndAuthenticatorFixture::class, PhoneScreenLocalKeyFixture::class], instrumentedPackages = ["dev.louiselm.capture"])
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
            pairing.receiverIdentitySha256, phoneControlPairingBinding(pairing), keyHash, TEST_PHONE_READ_KEY_HASH))
        val target = PhoneControlTarget(requireNotNull(System.getenv("LOUISELM_E2E_CONTROLLER")), requireNotNull(subject))
        val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val store = PendingPhoneActionStore(app, key = { create -> if (create) initialized = true; if (initialized) key else null })
        val writes = mutableListOf<Pair<Int, Long>>()
        val controlActions = mutableListOf<PendingPhoneAction>()
        var originalSend: JSONObject? = null
        val originalControls = mutableMapOf<String, JSONObject>()
        val originalOwners = mutableMapOf<String, JSONObject>()
        var stopAndSendPosts = 0
        var replacementDispatchPosts = 0
        val transport: PhoneControlTransport = { config, endpoint, body, maySend ->
            val request = body.optJSONObject("request")
            val action = request?.optInt("action") ?: 0
            if (endpoint == "request" && action in 5..8) {
                val control = requireNotNull(request)
                writes.add(action to control.getLong("expected_revision"))
                controlActions.add(store.pending().single { it.operationId == control.getString("operation_id") })
            }
            if (endpoint == "request" && action in 5..8) originalControls[requireNotNull(request).getString("operation_id")] = JSONObject(body.toString())
            if (endpoint == "request" && action in setOf(4, 9, 10, 11, 51)) originalOwners[requireNotNull(request).getString("operation_id")] = JSONObject(body.toString())
            if (endpoint == "request" && action == 3) originalSend = JSONObject(body.toString())
            val reply = PinnedHttps.phoneControl(config, endpoint, body, maySend)
            if (endpoint == "request" && action == 10) {
                stopAndSendPosts++
                PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE)
            } else {
                if (endpoint == "request" && action == 11) replacementDispatchPosts++
                reply
            }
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
            // The receiver reads as soon as the name exists, so publish the finished file.
            Files.move(Files.writeString(sync.resolve("request-$sequence.tmp"), operation),
                sync.resolve("request-$sequence"), java.nio.file.StandardCopyOption.ATOMIC_MOVE)
            val deadline = System.nanoTime() + Duration.ofSeconds(20).toNanos()
            while (!Files.exists(response)) {
                check(System.nanoTime() < deadline) { "Desktop cleanup timed out" }
                Thread.sleep(20)
            }
            return JSONObject(Files.readString(response))
        }
        fun desktop(command: String) {
            Files.writeString(sync.resolve(command), "")
            val done = sync.resolve("$command.done")
            val deadline = System.nanoTime() + Duration.ofSeconds(20).toNanos()
            while (!Files.exists(done)) {
                check(System.nanoTime() < deadline) { "Desktop action timed out" }
                Thread.sleep(20)
            }
        }
        fun buttons(id: Int) = views(activity.window.decorView).filterIsInstance<Button>()
            .filter { it.isShown && it.text.toString() == activity.getString(id) }.toList()
        fun page() = ReflectionHelpers.getField<PhoneControlReply.SessionPage>(activity.sessionScreen, "sessionPage")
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
            assertEquals(listOf(5, 6, 7, 8), controlActions.map { it.action }.sorted())
            assertEquals(4, controlActions.map { it.operationId }.toSet().size)
            assertTrue(store.pending().all { pending -> controlActions.any { it.operationId == pending.operationId } })
            val period = requireNotNull(activity.authority.period)
            val actPeriod = requireNotNull(activity.authority.actPeriod)
            val current = background {
                (client.readSession(period, target, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            val send = background {
                (client.sendPrompt(actPeriod, target, current.revision, "private queued end-to-end Send", store,
                    SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertEquals(PhoneActionState.QUEUED, requireNotNull(send.record).state)
            assertEquals("not_completed", cleanup(send.pending.operationId).getString("code"))
            val withSend = background {
                (client.readSession(period, target, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            val queue = requireNotNull(withSend.queue)
            val queued = queue.entries.single { it.text == "private queued end-to-end Send" }
            val permissionTarget = PhoneControlTarget(target.controllerId, requireNotNull(System.getenv("LOUISELM_E2E_PERMISSION_SUBJECT")))
            val permissionPage = background {
                (client.readSession(period, permissionTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertTrue(requireNotNull(permissionPage.currentPermission).options.isNotEmpty())
            val permission = background {
                (client.answerQuestion(actPeriod, permissionTarget, permissionPage.revision, permissionPage.revision, 1,
                    store, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertEquals(PhoneActionState.ACCEPTED, requireNotNull(permission.record).state)
            val questionTarget = PhoneControlTarget(target.controllerId, requireNotNull(System.getenv("LOUISELM_E2E_QUESTION_SUBJECT")))
            val questionPage = background {
                (client.readSession(period, questionTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            val questions = requireNotNull(questionPage.currentInteractions).entries.filterIsInstance<PhoneControlEntry.Question>()
            assertTrue(questions.isNotEmpty())
            val selections = JSONArray()
            questions.forEach { selections.put(JSONObject().put("options", JSONArray().put(1))) }
            val question = background {
                (client.answerInteraction(actPeriod, questionTarget, questionPage.revision, questions.first().seq,
                    JSONObject().put("outcome", "accepted").put("selections", selections), store,
                    SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertEquals(PhoneActionState.ACCEPTED, requireNotNull(question.record).state)
            val selection = background {
                (client.listSelection(period, SystemClock.elapsedRealtime(), target.controllerId) { true } as PhoneControlResult.Value).value
            }
            assertTrue(selection.agents.contains("codex"))
            val created = background {
                (client.createSession(actPeriod, target.controllerId, selection.projects.single().id, "codex", store,
                    SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertEquals(PhoneActionState.ACCEPTED, requireNotNull(created.record).state)
            fun history(action: PendingPhoneAction): PhoneActionRecord = background {
                when (val result = client.readActionHistory(period, action, SystemClock.elapsedRealtime()) { true }) {
                    is PhoneControlResult.Value -> result.value
                    is PhoneControlResult.Failure -> error("History for action ${action.action} failed: ${result.outcome}")
                }
            }
            var creation = history(created.pending)
            var creationRetries = 0
            while (creation.state != PhoneActionState.COMPLETED && creationRetries++ < 50) {
                Thread.sleep(100)
                creation = history(created.pending)
            }
            assertEquals(PhoneActionState.COMPLETED, creation.state)
            val protected = listOf(permission.pending, question.pending, created.pending)
            val protectedBefore = protected.associate { it.operationId to history(it) }
            for (action in protected) {
                val code = cleanup(action.operationId).getString("code")
                assertTrue(code == "not_completed" || code == "unsupported")
            }
            val controls = controlActions.toList()
            val deferredControl = controls.last()
            for (control in controls.dropLast(1)) {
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
            for (action in protected) {
                assertEquals(protectedBefore[action.operationId], history(action))
                val repeated = background { PinnedHttps.phoneControl(pairing, "request", requireNotNull(originalOwners[action.operationId])) { true } }
                assertTrue(repeated is PhoneControlReply.Failure ||
                    repeated is PhoneControlReply.ActionHistory && repeated.record.operationId == action.operationId)
            }
            val afterControlCleanup = background {
                (client.readSession(period, target, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertEquals(queue, afterControlCleanup.queue)
            val cancelled = background {
                (client.queueAction(actPeriod, target, queue.revision, 5, queued.id, pendingStore = store,
                    nowMs = SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertEquals(PhoneActionState.COMPLETED, requireNotNull(cancelled.record).state)
            var outcome: PhoneActionRecord? = null
            var retries = 0
            while (outcome?.state != PhoneActionState.REMOVED && retries++ < 50) {
                outcome = background {
                    (client.readActionHistory(period, send.pending, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
                }
                if (outcome.state != PhoneActionState.REMOVED) Thread.sleep(100)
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
            val stopTarget = PhoneControlTarget(target.controllerId, requireNotNull(System.getenv("LOUISELM_E2E_STOP_SUBJECT")))
            val stopPage = background {
                (client.readSession(period, stopTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            val targetTurn = requireNotNull(stopPage.stopTurnId)
            // Lose the reply after the receiver has queued the Send. A transport
            // failure cannot tell Android whether the owner accepted the work.
            var waitingPosts = 0
            var receipt: PhoneActionRecord? = null
            val interruptedClient = PhoneControlClient(app, transport = { config, endpoint, body, maySend ->
                waitingPosts++
                val reply = transport(config, endpoint, body, maySend)
                if (reply is PhoneControlReply.ActionHistory) {
                    assertTrue(reply.requestId == reply.record.operationId)
                    assertEquals(PhoneActionState.QUEUED, reply.record.state)
                    receipt = reply.record
                    PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE, transportFailure = true)
                } else reply
            })
            val keep = background {
                (interruptedClient.sendPrompt(actPeriod, stopTarget, stopPage.revision, "keep this waiting", store,
                    SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertEquals(1, waitingPosts)
            assertEquals(PhoneControlOutcome.UNAVAILABLE, keep.outcome)
            assertTrue(keep.record == null)
            assertTrue(store.pending().single { it.action == 3 && it.subjectId == stopTarget.subjectId } == keep.pending)
            assertEquals(stopPage.revision, keep.pending.expectedRevision)
            // Read the original operation under current authority. Never resend.
            val confirmed = history(keep.pending)
            assertEquals(PhoneActionState.QUEUED, confirmed.state)
            assertTrue(receipt == null || receipt == confirmed)
            val beforeStop = background {
                (client.readSession(period, stopTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertEquals(targetTurn, beforeStop.stopTurnId)
            val waiting = requireNotNull(beforeStop.queue).entries.single()
            assertTrue(waiting.text == "keep this waiting")
            buttons(R.string.phone_sessions).single().performClick()
            settle()
            views(activity.window.decorView).filterIsInstance<PhoneSessionCard>()
                .single { it.isShown && it.target.subjectId == stopTarget.subjectId }.performClick()
            settle()
            settle()
            buttons(R.string.phone_reply).single().performClick()
            views(activity.window.decorView).filterIsInstance<EditText>().single { it.isShown }.setText("stream until stopped")
            settle()
            assertTrue(buttons(R.string.phone_send).single().isEnabled)
            buttons(R.string.phone_send).single().performClick()
            val chooser = ShadowAlertDialog.getLatestAlertDialog()
            val choices = views(requireNotNull(chooser.window).decorView).filterIsInstance<Button>().filter { it.isShown }.toList()
            assertTrue(choices.single { it.text.toString() == "Add to queue" }.isEnabled)
            val interrupt = choices.single { it.text.toString() == "Stop current work and do this next" }
            assertTrue(interrupt.isEnabled)
            assertEquals(0, stopAndSendPosts)
            interrupt.performClick()
            settle()
            assertEquals(1, stopAndSendPosts)
            assertEquals(0, replacementDispatchPosts)
            val replacement = PhoneActionAttempt(store.pending().single { it.action == 10 }, PhoneControlOutcome.UNAVAILABLE)
            assertEquals("unsupported", cleanup(replacement.pending.operationId).getString("code"))
            var replacementPage = background {
                (client.readSession(period, stopTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            var replacementRetries = 0
            while (replacementPage.queue?.replacement?.cancellation != "requested" && replacementRetries++ < 50) {
                Thread.sleep(100)
                replacementPage = background {
                    (client.readSession(period, stopTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
                }
            }
            assertEquals("requested", requireNotNull(replacementPage.queue?.replacement).cancellation)
            val beforeLateOutcome = history(replacement.pending)
            assertEquals(PhoneActionState.ACCEPTED, beforeLateOutcome.state)
            repeat(2) { assertEquals("action_details_removed", cleanup(deferredControl.operationId).getString("type")) }
            assertEquals(beforeLateOutcome, history(replacement.pending))
            desktop("release-cancel")
            replacementRetries = 0
            while (replacementPage.queue?.replacement?.cancellation != "acknowledged" && replacementRetries++ < 50) {
                Thread.sleep(100)
                replacementPage = background {
                    (client.readSession(period, stopTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
                }
            }
            val reservation = requireNotNull(replacementPage.queue?.replacement)
            assertEquals("acknowledged", reservation.cancellation)
            assertEquals(targetTurn, reservation.targetTurnId)
            assertEquals(replacement.pending.operationId, reservation.phoneOperationId)
            var replacementHistory = history(replacement.pending)
            var replacementHistoryRetries = 0
            while (replacementHistory.state != PhoneActionState.COMPLETED && replacementHistoryRetries++ < 50) {
                Thread.sleep(100)
                replacementHistory = history(replacement.pending)
            }
            assertEquals(PhoneActionState.COMPLETED, replacementHistory.state)
            assertEquals(targetTurn, requireNotNull(replacementHistory.replacement).targetTurnId)
            assertEquals(replacementHistory, history(replacement.pending))
            val stillReserved = background {
                (client.readSession(period, stopTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertEquals(reservation, requireNotNull(stillReserved.queue).replacement)
            assertTrue(requireNotNull(stillReserved.queue).paused)
            assertTrue(requireNotNull(stillReserved.queue).entries.any { it.id == waiting.id })
            assertEquals(0, replacementDispatchPosts)
            repeat(3) {
                shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
                settle()
            }
            assertEquals(1, replacementDispatchPosts)
            val dispatched = PhoneActionAttempt(store.pending().single { it.action == 11 }, null)
            val dispatchHistory = history(dispatched.pending)
            assertEquals(PhoneActionState.DISPATCHED, dispatchHistory.state)
            val dispatchLink = requireNotNull(dispatchHistory.replacement)
            assertEquals(targetTurn, dispatchLink.targetTurnId)
            assertEquals(reservation.entry.id, dispatchLink.entryId)
            assertEquals(replacement.pending.operationId, dispatchLink.originalOperationId)
            var dispatchPage = background {
                (client.readSession(period, stopTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            var dispatchRetries = 0
            while ((dispatchPage.stopTurnId == null || dispatchPage.stopTurnId == targetTurn) && dispatchRetries++ < 50) {
                Thread.sleep(100)
                dispatchPage = background {
                    (client.readSession(period, stopTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
                }
            }
            val replacementTurn = requireNotNull(dispatchPage.stopTurnId)
            assertNotEquals(targetTurn, replacementTurn)
            assertTrue(requireNotNull(dispatchPage.queue).paused)
            assertTrue(requireNotNull(dispatchPage.queue).entries.any { it.id == waiting.id })
            assertEquals(1, stopAndSendPosts)
            assertEquals(1, replacementDispatchPosts)
            // Keep the reviewed revision for signing. Observe output on the same turn first.
            fun outputLength(page: PhoneControlReply.SessionPage) = page.entries
                .filterIsInstance<PhoneControlEntry.Message>().filter { it.role == "assistant" }.sumOf { it.text.length }
            val reviewedLength = outputLength(dispatchPage)
            var writing = dispatchPage
            for (attempt in 1..50) {
                writing = background {
                    (client.readSession(period, stopTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
                }
                if (outputLength(writing) > reviewedLength) break
            }
            assertEquals(replacementTurn, writing.stopTurnId)
            assertTrue(writing.revision > dispatchPage.revision && outputLength(writing) > reviewedLength)
            val stop = background {
                (client.stopTurn(actPeriod, stopTarget, dispatchPage.revision, replacementTurn, store,
                    SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertEquals(PhoneActionState.ACCEPTED, requireNotNull(stop.record).state)
            var stopHistory = history(stop.pending)
            var stopRetries = 0
            while (stopHistory.state != PhoneActionState.COMPLETED && stopRetries++ < 50) {
                Thread.sleep(100)
                stopHistory = history(stop.pending)
            }
            assertEquals(PhoneActionState.COMPLETED, stopHistory.state)
            assertEquals("unsupported", cleanup(stop.pending.operationId).getString("code"))
            for (action in listOf(replacement.pending, dispatched.pending, stop.pending)) {
                val repeated = background { PinnedHttps.phoneControl(pairing, "request", requireNotNull(originalOwners[action.operationId])) { true } }
                assertTrue(repeated is PhoneControlReply.Failure ||
                    repeated is PhoneControlReply.ActionHistory && repeated.record.operationId == action.operationId)
            }
            fun awaitHistory(action: PendingPhoneAction, expected: PhoneActionState): PhoneActionRecord {
                var record = history(action)
                for (attempt in 1..50) {
                    if (record.state == expected) return record
                    Thread.sleep(100)
                    record = history(action)
                }
                assertEquals(expected, record.state)
                return record
            }
            fun currentStopPage() = background {
                (client.readSession(period, stopTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            fun resumeWaiting() {
                val paused = requireNotNull(currentStopPage().queue)
                assertTrue(paused.paused && paused.entries.size == 1)
                val resume = background {
                    (client.queueAction(actPeriod, stopTarget, paused.revision, 8, pendingStore = store,
                        nowMs = SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
                }
                assertEquals(PhoneActionState.COMPLETED, resume.record?.state)
            }
            fun sendText(text: String): PendingPhoneAction {
                val revision = currentStopPage().revision
                return background {
                    (client.sendPrompt(actPeriod, stopTarget, revision, text, store,
                        SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value.pending
                }
            }
            fun stopCurrent() {
                val current = currentStopPage()
                val attempt = background {
                    (client.stopTurn(actPeriod, stopTarget, current.revision, requireNotNull(current.stopTurnId), store,
                        SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
                }
                awaitHistory(attempt.pending, PhoneActionState.COMPLETED)
            }

            // First drain the older instruction with explicit consent. Then repeat
            // Stop and send with no waiting work and a normally finishing replacement.
            resumeWaiting()
            awaitHistory(keep.pending, PhoneActionState.COMPLETED)
            awaitHistory(sendText("cancel"), PhoneActionState.DISPATCHED)
            val active = currentStopPage()
            val activeTurn = requireNotNull(active.stopTurnId)
            val start = background {
                (client.stopAndSend(actPeriod, stopTarget, active.revision, activeTurn, "finish normally", store,
                    SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value.pending
            }
            awaitHistory(start, PhoneActionState.COMPLETED)
            val acknowledged = currentStopPage()
            val entry = requireNotNull(acknowledged.queue?.replacement).entry
            val normal = background {
                (client.dispatchReplacement(actPeriod, stopTarget, acknowledged.revision, activeTurn, entry.id,
                    start.operationId, store, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value.pending
            }
            awaitHistory(normal, PhoneActionState.COMPLETED)
            val empty = requireNotNull(currentStopPage().queue)
            assertTrue(!empty.paused && !empty.uncertain && empty.entries.isEmpty() && empty.replacement == null)
            val direct = sendText("cancel")
            awaitHistory(direct, PhoneActionState.DISPATCHED)
            val queuedStop = sendText("cancel")
            awaitHistory(queuedStop, PhoneActionState.QUEUED)
            stopCurrent()
            awaitHistory(direct, PhoneActionState.INTERRUPTED)
            resumeWaiting()
            awaitHistory(queuedStop, PhoneActionState.DISPATCHED)
            stopCurrent()
            awaitHistory(queuedStop, PhoneActionState.INTERRUPTED)
            awaitHistory(sendText("after queued stop"), PhoneActionState.COMPLETED)

            val desktopPermissionTarget = PhoneControlTarget(target.controllerId, requireNotNull(System.getenv("LOUISELM_E2E_DESKTOP_PERMISSION_SUBJECT")))
            val desktopQuestionTarget = PhoneControlTarget(target.controllerId, requireNotNull(System.getenv("LOUISELM_E2E_DESKTOP_QUESTION_SUBJECT")))
            val oldPermission = background {
                (client.readSession(period, desktopPermissionTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            val oldQuestion = background {
                (client.readSession(period, desktopQuestionTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            val oldQuestions = requireNotNull(oldQuestion.currentInteractions).entries.filterIsInstance<PhoneControlEntry.Question>()
            assertTrue(oldQuestions.isNotEmpty())
            desktop("desktop-permission")
            desktop("desktop-question")
            val stalePermission = background {
                (client.answerQuestion(actPeriod, desktopPermissionTarget, oldPermission.revision, oldPermission.revision,
                    1, store, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            val oldSelections = JSONArray()
            oldQuestions.forEach { oldSelections.put(JSONObject().put("options", JSONArray().put(1))) }
            val staleQuestion = background {
                (client.answerInteraction(actPeriod, desktopQuestionTarget, oldQuestion.revision, oldQuestions.first().seq,
                    JSONObject().put("outcome", "accepted").put("selections", oldSelections), store,
                    SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            for (stale in listOf(stalePermission, staleQuestion)) {
                assertTrue(stale.outcome != null || stale.record?.state == PhoneActionState.FENCED_NO_EFFECT)
                assertTrue(stale.record?.state != PhoneActionState.ACCEPTED && stale.record?.state != PhoneActionState.COMPLETED)
                val repeated = background { PinnedHttps.phoneControl(pairing, "request", requireNotNull(originalOwners[stale.pending.operationId])) { true } }
                assertTrue(repeated is PhoneControlReply.Failure || repeated is PhoneControlReply.ActionHistory &&
                    repeated.record.state !in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED))
            }
            assertEquals("action_details_removed", cleanup(cancelled.pending.operationId).getString("type"))
            val retiredPermission = background {
                (client.readSession(period, desktopPermissionTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            val retiredQuestion = background {
                (client.readSession(period, desktopQuestionTarget, SystemClock.elapsedRealtime()) { true } as PhoneControlResult.Value).value
            }
            assertEquals(null, retiredPermission.currentPermission)
            assertEquals(null, retiredQuestion.currentInteractions)
            assertEquals(replacementHistory, history(replacement.pending))
            val interrupted = awaitHistory(dispatched.pending, PhoneActionState.INTERRUPTED)
            assertEquals(dispatchHistory.replacement, interrupted.replacement)
            assertEquals(dispatchHistory.dispatchedEvidence, interrupted.dispatchedEvidence)
            val selectionAfter = background {
                (client.listSelection(period, SystemClock.elapsedRealtime(), target.controllerId) { true } as PhoneControlResult.Value).value
            }
            assertEquals(selection.projects, selectionAfter.projects)
            assertEquals(selection.agents, selectionAfter.agents)
            val retained = JSONArray()
            (protected + listOf(replacement.pending, dispatched.pending, stop.pending, normal, queuedStop)).forEach { pending ->
                val record = history(pending)
                val item = JSONObject().put("operation_id", record.operationId).put("action", record.action)
                    .put("period_id", record.periodId)
                    .put("state", record.state.name.lowercase()).put("evidence", record.evidence)
                    .put("accepted_evidence", record.acceptedEvidence).put("dispatched_evidence", record.dispatchedEvidence)
                    .put("completed_evidence", record.completedEvidence)
                record.replacement?.let { link ->
                    val fields = JSONObject().put("target_turn_id", link.targetTurnId)
                    link.entryId?.let { fields.put("entry_id", it) }
                    link.originalOperationId?.let { fields.put("original_operation_id", it) }
                    item.put("replacement", fields)
                }
                retained.put(item)
            }
            Files.writeString(sync.resolve("retained.json"), retained.toString())
        } finally {
            screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
        }
    }
}

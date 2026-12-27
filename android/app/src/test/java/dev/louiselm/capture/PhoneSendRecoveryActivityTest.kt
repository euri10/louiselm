package dev.louiselm.capture

import android.Manifest
import android.app.KeyguardManager
import android.content.DialogInterface
import android.content.Intent
import android.graphics.Rect
import android.os.Looper
import android.os.PowerManager
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.TextView
import dev.louiselm.capture.PhoneScreenFixture as phone
import java.io.File
import java.time.Duration
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import javax.crypto.spec.SecretKeySpec
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.android.controller.ActivityController
import org.robolectric.android.util.concurrent.PausedExecutorService
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode
import org.robolectric.shadows.ShadowAlertDialog
import org.robolectric.util.ReflectionHelpers

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30, 34, 37], qualifiers = "en-rUS-w412dp-h915dp-port-mdpi",
    shadows = [PhoneScreenClientFixture::class, PhoneScreenAuthenticatorFixture::class,
        PhoneScreenPairingFixture::class, PhoneScreenLocalKeyFixture::class],
    instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneSendRecoveryActivityTest {
    private lateinit var controller: ActivityController<PhoneControlActivity>
    private lateinit var workers: List<PausedExecutorService>
    private val worker = Executors.newSingleThreadExecutor()
    private val activity get() = controller.get()
    private val screen get() = activity.window.decorView as ViewGroup
    private val pending get() = activity.pendingActionsStore
    private val main get() = shadowOf(Looper.getMainLooper())
    private val key = SecretKeySpec(phone.offlineMaterial, "AES")
    private var hasPendingKey = false

    @Before
    fun setup() {
        phone.reset()
        phone.status = PhoneControlStatus.Granted(phone.grant)
        phone.sendSupported = true
        phone.sendOutcome = PhoneControlOutcome.UNAVAILABLE
        phone.evidenceState = PhoneActionState.DISPATCHED
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions("${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION",
            Manifest.permission.ACCESS_LOCAL_NETWORK)
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
    }

    private fun open() {
        val intent = Intent(RuntimeEnvironment.getApplication(), PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, "aa".repeat(16))
            .putExtra(PhoneControlActivity.SUBJECT_ID, "bb".repeat(16))
        controller = Robolectric.buildActivity(PhoneControlActivity::class.java, intent)
        workers = listOf("removalExecutor", "networkExecutor", "receiptExecutor").map { name ->
            ReflectionHelpers.getField<ExecutorService>(activity, name).shutdown()
            PausedExecutorService().also { ReflectionHelpers.setField(activity, name, it) }
        }
        controller.create()
        activity.pendingActionsStore = PendingPhoneActionStore(activity, { create ->
            if (create) hasPendingKey = true
            if (hasPendingKey) key else null
        })
        controller.start().resume().visible()
        drain()
        activity.authority.openReadIfNeeded()
        drain()
    }

    @After
    fun finish() {
        try {
            close()
        } finally {
            worker.shutdown()
        }
    }

    private fun close() {
        if (::controller.isInitialized && !activity.isDestroyed) {
            controller.close()
            drain()
        }
    }

    private fun restart() {
        val app = activity.application as CaptureApplication
        close()
        // A new Activity and new stores in the same Application. Drop the process-owned Act key too.
        app.phoneAct.lock()
        open()
        assertNull(activity.authority.actPeriod)
    }

    private fun <T> background(block: () -> T): T = worker.submit<T> { block() }.get()

    private fun drain() {
        repeat(8) {
            background { workers.forEach { it.runAll() } }
            main.idle()
        }
    }

    private fun listing() = background {
        PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1")).list(key).also { assertTrue(it.damaged.isEmpty()) }
    }

    private fun labels(root: ViewGroup = screen): List<TextView> = buildList {
        for (i in 0 until root.childCount) {
            val child = root.getChildAt(i)
            if (!child.isShown) continue
            if (child is TextView) add(child)
            if (child is ViewGroup) addAll(labels(child))
        }
    }

    private fun button(text: String, root: ViewGroup = screen): Button =
        labels(root).filterIsInstance<Button>().single { it.text.toString() == text }

    private fun primarySend(): Button {
        val actions = setOf("Send", "Stop and send", "Add to queue", "Stop current work and do this next")
        val visible = labels().filterIsInstance<Button>().filter { it.text.toString() in actions }
        assertEquals(listOf("Send"), visible.map { it.text.toString() })
        return visible.single()
    }

    private fun editor(): EditText {
        if (!hasLabel("Send")) {
            if (!hasLabel("Reply")) button("Session menu").performClick()
            button("Reply").performClick()
            drain()
        }
        return labels().filterIsInstance<EditText>().single { it.hint == activity.getString(R.string.phone_send_hint) }
    }

    private fun assertActions(sends: Int, prompts: Int, stops: Int = 0) {
        assertEquals(sends, phone.sendCalls)
        assertEquals(prompts, phone.prompts)
        assertEquals(stops, phone.stopCalls)
        assertEquals(0, phone.queueCalls + phone.replacementCalls + phone.replacementDispatches)
    }

    private fun submit(text: String) {
        val send = primarySend()
        assertTrue(send.isEnabled)
        send.performClick()
        drain()
        requireNotNull(phone.prompt).invoke(null)
        drain()
        assertEquals(text, phone.sentText)
        assertEquals(3, pending.pending().single().action)
    }

    @Test
    fun idleDoubleTapAndCancelledProofRequireAnotherDeliberateSend() {
        open()
        val text = "List the trees"
        editor().setText(text)
        drain()
        val saved = listing()
        assertEquals(text, saved.drafts.single().text)
        assertActions(0, 0)
        val send = primarySend()
        assertTrue(send.isEnabled)
        send.performClick()
        send.performClick()
        drain()
        assertActions(0, 1)
        requireNotNull(phone.error).invoke(true)
        drain()
        assertActions(0, 1)
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertEquals(saved, listing())
        assertEquals(text, editor().text.toString())
        submit(text)
        assertActions(1, 2)
    }

    private fun assertVisible(view: TextView) {
        val bounds = Rect()
        assertTrue(view.text.toString(), view.getGlobalVisibleRect(bounds))
        assertEquals(view.width, bounds.width())
        assertEquals(view.height, bounds.height())
        assertTrue(view.isImportantForAccessibility)
        assertEquals(view.text.toString(), view.createAccessibilityNodeInfo().text.toString())
    }

    private fun checkChoice(root: ViewGroup, title: String, blocked: String?): Button {
        val choice = button(title, root)
        assertVisible(choice)
        assertTrue(choice.height >= 48 && choice.width >= 48) // mdpi
        assertEquals(blocked == null, choice.createAccessibilityNodeInfo().isEnabled)
        if (blocked != null) {
            val parent = choice.parent as ViewGroup
            val reason = parent.getChildAt(parent.indexOfChild(choice) - 1) as TextView
            assertEquals(blocked, reason.text.toString())
            assertVisible(reason)
        }
        return choice
    }

    private fun reviewAndCancel(reason: String, full: Boolean = false) {
        val input = editor()
        val text = input.text.toString()
        val saved = listing()
        val queue = phone.sessionQueue
        val actions = pending.pendingForAdmission()
        val send = primarySend()
        assertTrue(send.isEnabled)
        send.performClick()
        main.idleFor(Duration.ofMillis(100))
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        val root = requireNotNull(dialog.window).decorView as ViewGroup
        assertTrue(labels(root).any { it.text.toString() == text })
        val add = checkChoice(root, "Add to queue", reason.takeIf { full })
        val interrupt = checkChoice(root, "Stop current work and do this next", reason.takeUnless { full })
        val details = button("Details", root)
        val focus = ArrayList<View>()
        (add.parent as ViewGroup).addFocusables(focus, View.FOCUS_FORWARD, View.FOCUSABLES_ALL)
        assertEquals(listOf(details, if (full) interrupt else add), focus.filterIsInstance<Button>())
        details.performClick()
        assertEquals("Expanded", details.stateDescription.toString())
        dialog.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        drain()
        assertFalse(dialog.isShowing)
        assertEquals(actions, pending.pendingForAdmission())
        assertEquals(queue, phone.sessionQueue)
        assertEquals(saved, listing())
        assertEquals(text, input.text.toString())
    }

    @Test
    fun busyReasonsAreVisibleWithoutScrollingAndReviewNeverActs() {
        val turn = "ac".repeat(16)
        val held = PhoneQueueReplacement(PhoneQueueEntry("cd".repeat(16), "Chosen", false),
            "dispatched", "acknowledged", "ab".repeat(16), "13".repeat(16))
        val entries = (1..20).map { PhoneQueueEntry(it.toString(16).padStart(32, '0'), "Waiting $it", false) }
        phone.sessionStatus = "running"
        phone.stopTurnId = turn
        phone.sessionQueue = PhoneSessionQueue(1, true, false, entries.take(2), null, held)
        open()
        val input = editor()
        fun refresh(replacement: PhoneQueueReplacement? = null, count: Int = 2, uncertain: Boolean = false) {
            phone.sessionQueue = PhoneSessionQueue(++phone.revision, true, uncertain, entries.take(count), null, replacement)
            main.idleFor(Duration.ofSeconds(5))
            drain()
        }
        val text = "  Check the map  "
        input.setText(text)
        drain()
        reviewAndCancel("The earlier stop-and-send is still in progress.")
        refresh(held.copy(status = "unsent"))
        reviewAndCancel("The earlier unsent message still needs review.")
        phone.sessionStatus = "cancelling"
        refresh()
        reviewAndCancel("Current work is already stopping.")
        phone.sessionStatus = "running"
        phone.stopTurnId = null
        refresh()
        reviewAndCancel("This turn cannot be stopped now.")
        phone.stopTurnId = turn
        input.setText("a".repeat(4080))
        drain()
        refresh()
        reviewAndCancel("This message is too long to stop and send.")
        input.setText(text)
        drain()
        refresh(count = 20)
        reviewAndCancel("The queue already has 20 waiting messages.", full = true)
        refresh(uncertain = true)
        assertFalse(primarySend().isEnabled)
        assertTrue(hasLabel("Queue outcome is uncertain; review on the computer."))
        assertTrue(pending.pendingForAdmission().isEmpty())
        assertActions(0, 0)
    }

    private fun afterStop(state: PhoneActionState, reason: String) {
        phone.sessionStatus = "running"
        phone.stopTurnId = "ac".repeat(16)
        phone.sessionQueue = PhoneSessionQueue(1, false, false, emptyList(), null, null)
        phone.evidenceState = state
        open()
        editor().setText("Describe the trail")
        drain()
        confirm("Stop")
        requireNotNull(phone.prompt).invoke(null)
        drain()
        assertEquals(phone.stopTurnId, phone.stoppedTurnId)
        assertEquals(9, pending.pending().single().action)
        reviewAndCancel(reason)
        assertActions(0, 1, stops = 1)
    }

    @Test fun requestedStopExplainsDisabledInterruption() =
        afterStop(PhoneActionState.ACCEPTED, "Stop requested; cancellation is not yet confirmed.")

    @Test fun acknowledgedStopOnOldPageExplainsDisabledInterruption() =
        afterStop(PhoneActionState.COMPLETED, "Work already stopped. Refresh this Session.")

    @Test fun unknownStopExplainsDisabledInterruption() =
        afterStop(PhoneActionState.UNKNOWN, "Stop outcome unknown; check this Session before another attempt.")

    @Test fun fencedStopExplainsNeedForNewReview() =
        afterStop(PhoneActionState.FENCED_NO_EFFECT, "Earlier attempt cannot run. Refresh and review before acting.")

    private fun hasLabel(text: String) = labels().any { it.text.toString() == text }

    private fun assertBlocked(ended: Boolean) {
        val reason = "Your earlier message may have run. Check on your laptop. Don’t resend." +
            if (ended) "\nThis Session is no longer live." else ""
        val send = primarySend()
        assertFalse(send.isEnabled)
        assertFalse(send.createAccessibilityNodeInfo().isEnabled)
        assertTrue(hasLabel(reason))
        assertTrue(button("Check previous send").isEnabled)
    }

    private fun sleepAndWake(text: String) {
        val power = shadowOf(activity.getSystemService(PowerManager::class.java))
        power.turnScreenOn(false)
        main.idle()
        assertFalse(hasLabel(text))
        assertFalse(activity.deviceUsable())
        assertEquals("Reading paused.", activity.statusView.text.toString())
        power.turnScreenOn(true)
        drain()
        activity.authority.openReadIfNeeded()
        drain()
    }

    private fun confirm(label: String, which: Int = DialogInterface.BUTTON_POSITIVE) {
        button(label).performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(which).performClick()
        drain()
    }

    @Test
    fun unknownAfterDispatchSurvivesLockWithIdenticalCopiesAndRemovalOfOnlyThePreviousOne() {
        open()
        val text = "Describe the oak"
        editor().setText(text)
        drain()
        submit(text)
        val original = pending.pending().single()
        assertFalse("Normal progress shows no card", hasLabel("Previous message"))
        assertEquals(text, listing().submissions.getValue(requireNotNull(original.draft)).text)
        phone.previouslyDispatched += original.operationId
        phone.evidenceState = PhoneActionState.UNKNOWN
        phone.sessionStatus = "error"
        phone.revision++
        main.idleFor(Duration.ofSeconds(10))
        drain()
        assertTrue(hasLabel("Sent to Agent. Result unknown."))
        assertBlocked(ended = true)
        val file = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        val evidence = file.readBytes()
        fun unchanged() {
            assertActions(1, 1)
            assertEquals(listOf(original), pending.pending())
            assertArrayEquals(evidence, file.readBytes())
            assertTrue(activity.reconciliation.reviewed.isEmpty())
        }
        button("Copy to box").performClick()
        drain()
        val both = listing()
        assertEquals(text, both.submissions.getValue(requireNotNull(original.draft)).text)
        assertEquals(text, both.drafts.single().text)
        assertBlocked(ended = true)
        confirm("Remove saved copy", DialogInterface.BUTTON_NEGATIVE)
        assertEquals(both, listing())
        unchanged()
        sleepAndWake(text)
        assertEquals(text, editor().text.toString())
        assertTrue(hasLabel("Previous message"))
        assertBlocked(ended = true)
        unchanged()
        restart()
        assertEquals(text, editor().text.toString())
        assertEquals(both, listing())
        assertBlocked(ended = true)
        confirm("Remove saved copy")
        assertFalse(hasLabel("Previous message"))
        assertTrue(listing().submissions.isEmpty())
        assertEquals(both.drafts, listing().drafts)
        assertEquals(text, editor().text.toString())
        assertBlocked(ended = true)
        unchanged()
        confirm("Clear text")
        assertEquals("", editor().text.toString())
        assertBlocked(ended = true)
        editor().setText("Describe the hedge")
        assertBlocked(ended = true)
        drain()
        unchanged()
        sleepAndWake("Describe the hedge")
        restart()
        assertEquals("Describe the hedge", editor().text.toString())
        assertFalse(hasLabel("Previous message"))
        assertBlocked(ended = true)
        val before = phone.evidenceRequests.size
        button("Check previous send").performClick()
        drain()
        assertTrue(hasLabel("Saved text is unavailable."))
        assertTrue(hasLabel("Sent to Agent. Result unknown."))
        assertTrue(hasLabel("Check what changed on your laptop. Don’t resend."))
        assertFalse(labels().any { it.text.contains(original.operationId) })
        button("Details").performClick()
        assertTrue(labels().any { it.text.contains(original.operationId) && it.text.contains(original.subjectId) })
        assertEquals(listOf(original to true), phone.evidenceRequests.drop(before))
        assertNull(activity.authority.actPeriod)
        assertEquals(0, phone.actionHistoryReads)
        unchanged()
    }

    @Test
    fun failureToSaveTheSendBlockKeepsTheOnlyCopyAcrossRestart() {
        open()
        val text = "Count the trees"
        editor().setText(text)
        drain()
        val draft = listing().drafts.single()
        // Process loss after the encrypted copy is published, before any operation ID is reserved.
        background { requireNotNull(activity.draftStore.retainSubmission(draft, text, key) { true }) }
        restart()
        editor()
        assertBlocked(ended = false)
        val previous = listing().submissions
        val id = previous.keys.single().id
        val marker = File(activity.filesDir, "phone-drafts-v1/$id.send-block")
        button("Remove saved copy").performClick()
        // Fail marker publication even on hosts where read-only permissions are ineffective.
        assertTrue(marker.mkdir())
        try {
            ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
            drain()
            assertTrue(hasLabel(activity.getString(R.string.phone_submission_discard_unavailable)))
            assertTrue(hasLabel(text))
            assertEquals(previous, listing().submissions)
        } finally {
            assertTrue(marker.delete())
        }
        restart()
        editor()
        assertBlocked(ended = false)
        assertEquals(previous, listing().submissions)
        confirm("Remove saved copy")
        assertTrue(marker.isFile)
        assertEquals(0L, marker.length())
        restart()
        editor().setText("Count the flowers")
        drain()
        assertBlocked(ended = false)
        assertEquals(setOf(id), listing().blockedSends)
        assertTrue(listing().submissions.isEmpty())
        assertActions(0, 0)
        assertTrue(pending.pendingForAdmission().isEmpty())
    }

    @Test
    fun liveMissingHistoryKeepsTheExactMessageSeparateFromANewerDraft() {
        phone.evidenceState = null
        open()
        val text = "Describe the river path"
        editor().setText(text)
        drain()
        submit(text)
        val original = pending.pending().single()
        val file = File(activity.noBackupFilesDir, "phone-action-pending-v1")
        val evidence = file.readBytes()
        editor().setText("Describe the bridge")
        drain()
        val saved = listing()
        restart()
        assertEquals("Describe the bridge", editor().text.toString())
        assertBlocked(ended = false)
        val before = phone.evidenceRequests.size
        button("View send history").performClick()
        drain()
        val expected = listOf("Message to check", text, "Send history unavailable. Delivery unknown.",
            "Session was live when checked.", "Don’t resend. Check this Session on your computer.", "Details", "Sessions")
        assertEquals(expected, labels().map { it.text.toString() }.filter { it.isNotBlank() })
        button("Details").performClick()
        assertTrue(labels().any { it.text.contains(original.operationId) })
        assertEquals(listOf(original to true), phone.evidenceRequests.drop(before))
        assertEquals(0, phone.actionHistoryReads)
        assertTrue(activity.reconciliation.reviewed.isEmpty())
        assertNull(activity.authority.actPeriod)
        assertEquals(saved, listing())
        assertArrayEquals(evidence, file.readBytes())
        assertActions(1, 1)
    }
}

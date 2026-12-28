package dev.louiselm.capture

import android.app.KeyguardManager
import android.content.Intent
import android.hardware.biometrics.BiometricPrompt
import android.content.DialogInterface
import android.os.CancellationSignal
import android.os.Looper
import android.os.PowerManager
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.Button
import android.widget.EditText
import android.widget.TextView
import java.io.File
import java.time.Duration
import java.util.concurrent.AbstractExecutorService
import java.util.concurrent.Executor
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.TimeUnit
import javax.crypto.spec.SecretKeySpec
import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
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
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.annotation.LooperMode
import org.robolectric.util.ReflectionHelpers
import org.robolectric.shadows.ShadowAlertDialog

private object OfflineScreenFixture {
    val receiver = "aa".repeat(32)
    val target = PhoneControlTarget("11".repeat(16), "22".repeat(16))
    val material = ByteArray(32) { 7 }
    val wrapper = SecretKeySpec(ByteArray(32) { 8 }, "AES")
    var pairingUnavailable = false
    var temporaryDraftFailure = false
    var resets = 0
}

@Implements(PhoneControlClient::class, isInAndroidSdk = false)
class OfflineScreenClientFixture {
    @Implementation(methodName = "status")
    internal fun status(): PhoneControlResult<PhoneControlStatus> = PhoneControlResult.Value(PhoneControlStatus.Disabled)
}

@Implements(PairingStore::class, isInAndroidSdk = false)
class OfflineScreenPairingFixture {
    @Implementation(methodName = "load")
    internal fun load(): PairingConfig {
        if (OfflineScreenFixture.pairingUnavailable) throw SecurityException("fixture")
        return PairingConfig("https://example.invalid", OfflineScreenFixture.receiver, "device", "credential")
    }
}

@Implements(BiometricPrompt::class)
class NoOfflineBiometricPrompt {
    @Implementation
    fun authenticate(crypto: BiometricPrompt.CryptoObject, cancellation: CancellationSignal,
        executor: Executor, callback: BiometricPrompt.AuthenticationCallback) {
        throw AssertionError("Local data must never request a biometric prompt")
    }

    @Implementation
    fun authenticate(cancellation: CancellationSignal, executor: Executor, callback: BiometricPrompt.AuthenticationCallback) {
        throw AssertionError("Local data must never request a biometric prompt")
    }
}

private class OfflineBackground : AbstractExecutorService() {
    private val queue = ConcurrentLinkedQueue<Runnable>()
    private var stopped = false
    override fun execute(command: Runnable) { check(!stopped); queue.add(command) }
    override fun shutdown() { stopped = true }
    override fun shutdownNow(): MutableList<Runnable> { stopped = true; return mutableListOf() }
    override fun isShutdown() = stopped
    override fun isTerminated() = stopped && queue.isEmpty()
    override fun awaitTermination(timeout: Long, unit: TimeUnit) = isTerminated
    fun runQueued() {
        while (true) {
            val task = queue.poll() ?: break
            val thread = Thread(task)
            thread.start()
            thread.join()
        }
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], shadows = [OfflineScreenClientFixture::class, OfflineScreenPairingFixture::class,
    NoOfflineBiometricPrompt::class], instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneOfflineScreenTest {
    private lateinit var controller: ActivityController<PhoneControlActivity>
    private lateinit var activity: PhoneControlActivity
    private lateinit var executor: OfflineBackground
    private lateinit var removals: OfflineBackground

    @Before
    fun setup() {
        OfflineScreenFixture.pairingUnavailable = false
        OfflineScreenFixture.temporaryDraftFailure = false
        OfflineScreenFixture.resets = 0
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions("${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        val material = SecretKeySpec(OfflineScreenFixture.material, "AES")
        seedWrappedLocalKey(app, "phone-offline-key-v1", false, material, OfflineScreenFixture.wrapper, legacy = false)
        seedWrappedLocalKey(app, "phone-draft-key-v1", true, material, OfflineScreenFixture.wrapper, legacy = false)
        val source = PhoneOfflineSource(OfflineScreenFixture.receiver, OfflineScreenFixture.target, "saved session", "agent", "project")
        val page = PhoneControlReply.SessionPage(source.target.controllerId, source.target.subjectId, "33".repeat(16), 1, "ready",
            listOf(PhoneControlEntry.Message(1, "assistant", "protected offline text", false)), 0, true,
            PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false))
        val store = PhoneOfflineStore(File(app.filesDir, "phone-offline-v1"))
        store.save(source, sequenceOf(page), true, System.currentTimeMillis(), System.currentTimeMillis(), 1_000_000,
            SecretKeySpec(OfflineScreenFixture.material, "AES")) { true }
        create()
    }

    private fun create(drainInitial: Boolean = true) {
        controller = Robolectric.buildActivity(PhoneControlActivity::class.java)
        activity = controller.get()
        ReflectionHelpers.getField<java.util.concurrent.ExecutorService>(activity, "networkExecutor").shutdown()
        activity.removalExecutor.shutdown()
        removals = OfflineBackground()
        ReflectionHelpers.setField(activity, "removalExecutor", removals)
        executor = OfflineBackground()
        ReflectionHelpers.setField(activity, "networkExecutor", executor)
        controller.create()
        activity.pendingActionsStore = PendingPhoneActionStore(activity, { null })
        ReflectionHelpers.setField(activity, "offlineKeyStore", PhoneLocalKeyStore(activity, File(activity.filesDir, "phone-offline-v1")) {
            OfflineScreenFixture.wrapper
        })
        ReflectionHelpers.setField(activity, "draftKeyStore", PhoneLocalKeyStore(activity, File(activity.filesDir, "phone-drafts-v1"),
            "phone-draft-key-v1", draft = true, removeWrappingKey = { OfflineScreenFixture.resets++ }) {
            if (OfflineScreenFixture.temporaryDraftFailure) throw java.security.GeneralSecurityException("temporary fixture failure")
            OfflineScreenFixture.wrapper
        })
        ReflectionHelpers.setField(activity, "voiceStore", PhoneVoiceStore(activity) { OfflineScreenFixture.wrapper })
        controller.start().resume().visible()
        if (drainInitial) drain()
    }

    @After
    fun close() {
        if (!activity.isDestroyed) controller.close()
        removals.runQueued()
        executor.runQueued()
        shadowOf(Looper.getMainLooper()).idle()
    }

    private fun drainRemovals() { repeat(3) { removals.runQueued(); shadowOf(Looper.getMainLooper()).idle() } }
    private fun drain() { repeat(5) { removals.runQueued(); executor.runQueued(); shadowOf(Looper.getMainLooper()).idle() } }
    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(views(view.getChildAt(index)))
    }
    private fun button(id: Int) = views(activity.window.decorView).filterIsInstance<Button>()
        .single { it.text.toString() == activity.getString(id) }
    private fun contains(text: String) = views(activity.window.decorView).filterIsInstance<TextView>().any { it.text.toString().contains(text) }

    private fun openSaved() {
        activity.returnHomeIfNeeded { drain() }
        button(R.string.phone_tools_more).performClick()
        val buttons = views(activity.window.decorView).filterIsInstance<Button>().filter { it.isShown }.toList()
        assertFalse(buttons.any { it.text in listOf("Phone drafts", "Offline copies", "Session voice recordings") })
        buttons.single { it.text == "Saved" }.performClick()
        drain()
    }

    private val original = PhoneOfflineSource(OfflineScreenFixture.receiver, OfflineScreenFixture.target,
        "saved session", "agent", "project")

    private fun seedVoice(source: PhoneOfflineSource): String {
        val pending = activity.voiceStore.begin(source, activity.draftStore.id(source), "33".repeat(32))
        pending.recording.file.writeBytes(byteArrayOf(1, 2, 3))
        return activity.voiceStore.finish(pending, 1000, false).id
    }

    private fun seedSaved(count: Int): List<PhoneDraft> {
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        val names = listOf("Phone home screen design", "Feature reality check", "Offline maps", "Trail search",
            "Export to PDF", "", "Reading list", "Maps for the weekend", "Recent routes")
        val texts = listOf("Make the cards a little smaller, and move the copy button closer to the message.",
            "On the session list I want to swipe right on a card and then press a button to close the Session.",
            "Add the lake loop to my trip.")
        val now = System.currentTimeMillis()
        val drafts = mutableListOf<PhoneDraft>()
        val needsNinthCopy = activity.offlineStore.listAll(key).copies.isEmpty()
        for (i in 0 until count.coerceAtLeast(9)) {
            val source = original.copy(name = names.getOrElse(i) { if (i == 9) "" else "Long Session name ".repeat(9) },
                target = original.target.copy(subjectId = "%032x".format(i + 1)), agent = if (i % 2 == 0) "codex" else "claude",
                project = when (i) { 0, 1 -> "louiselm"; 5 -> ""; else -> "atlas" })
            if (i < count) {
                val draft = PhoneDraft(source, texts.getOrElse(i) { "A long draft with a second line. ".repeat(80) }, emptyList())
                assertEquals(PhoneDraftSave.SAVED, activity.draftStore.save(draft, key) { true })
                val file = File(activity.filesDir, "phone-drafts-v1/${activity.draftStore.id(source)}.draft")
                assertTrue(file.setLastModified(now - i * 86_400_000L))
                drafts.add(draft)
            }
            if (i in 1..8 || i == 0 && needsNinthCopy) {
                val page = PhoneControlReply.SessionPage(source.target.controllerId, source.target.subjectId, "33".repeat(16),
                    1, "ready", listOf(PhoneControlEntry.Message(1, "assistant", "Saved reply", false)), 0, true,
                    PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false))
                val refreshed = now - (9 - i) * 86_400_000L
                val fence = activity.offlineStore.sourceFence(source)
                check(activity.offlineStore.allowSource(source, fence))
                assertEquals(PhoneOfflineSave.SAVED, activity.offlineStore.save(source, sequenceOf(page), i == 2,
                    refreshed, refreshed, 1_000_000, key) { true })
                if (i == 0) continue
                val pending = activity.voiceStore.begin(source, activity.draftStore.id(source), "33".repeat(32))
                pending.recording.file.writeBytes(byteArrayOf(1, 2, 3))
                val timed = pending.copy(recording = pending.recording.copy(recordedAtMs = refreshed))
                val audio = activity.voiceStore.finish(timed, 17_000L + i * 1000, i == 8)
                if (i == 8) {
                    assertTrue(activity.voiceStore.markSubmitted(audio.id) { true })
                    assertTrue(activity.voiceStore.markReady(audio.id, texts[1]) { true })
                }
            }
        }
        controller.close()
        drain()
        create()
        return drafts
    }

    @Test fun selectedGroupSkipsLockedDraftAndUndoRestoresExactlyThatGroup() {
        val drafts = seedSaved(3)
        val secret = SecretKeySpec(OfflineScreenFixture.material, "AES")
        val first = drafts.first()
        val actions = pendingSend(first, secret)
        activity.pendingActionsStore = actions
        openSaved()
        assertTrue(contains("Still checking"))
        fun rows() = activity.savedRows("Drafts")
        assertFalse(rows().first().performLongClick())
        rows()[1].performLongClick()
        rows()[0].performClick()
        rows()[2].performClick()
        assertTrue(contains("2 selected"))
        button(R.string.saved_delete).performClick()
        drain()
        assertEquals(listOf(first), activity.draftStore.list(secret).drafts)
        assertEquals(1, actions.pending().size)
        button(R.string.saved_undo).performClick()
        drain()
        assertEquals(drafts.toSet(), activity.draftStore.list(secret).drafts.toSet())
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(9))
        drain()
        assertEquals(drafts.toSet(), activity.draftStore.list(secret).drafts.toSet())
    }

    private fun pendingSend(first: PhoneDraft, secret: SecretKeySpec): PendingPhoneActionStore {
        var installed = false
        val actions = PendingPhoneActionStore(activity, {
            if (it) installed = true
            if (installed) OfflineScreenFixture.wrapper else null
        })
        val request = PhoneControlRequest("11".repeat(16), 1, "77".repeat(16), first.source.receiver,
            first.source.target.controllerId, first.source.target.subjectId, phoneControlSendPayload(first.text), "98".repeat(16), 1, true, 3)
        assertEquals(PendingReservation.NEW, actions.reserve(request, PhoneSubmittedDraft(activity.draftStore.id(first.source),
            requireNotNull(activity.draftStore.revision(first, secret)))))
        return actions
    }

    @Test fun largeSavedListKeepsLongDraftsAndRealCounts() {
        val drafts = seedSaved(128)
        openSaved()
        assertTrue(contains("Drafts 128"))
        assertTrue(contains("Offline 9"))
        assertTrue(contains("Voice 8"))
        val rows = activity.savedRows("Drafts")
        assertEquals(128, rows.size)
        assertTrue(rows.first().contentDescription.startsWith(drafts.first().source.name))
        assertTrue(rows.any { it.contentDescription.startsWith("Unnamed Session") })
        rows.last().performClick()
        assertEquals(drafts.last().text, views(activity.window.decorView).filterIsInstance<EditText>().single().text.toString())
        assertFalse(button(R.string.phone_send).isShown)
    }

    @Test fun voiceGroupRequiresConfirmationAndHasNoUndo() {
        seedSaved(3)
        openSaved()
        fun rows() = activity.savedRows("Voice")
        rows()[0].performLongClick()
        rows()[1].performClick()
        button(R.string.saved_delete).performClick()
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(shadowOf(dialog).message.toString().contains("only copy"))
        dialog.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        drain()
        assertEquals(8, activity.voiceStore.list().records.size)
        button(R.string.saved_delete).performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(2, rows().count { it.contentDescription.startsWith("Removing") })
        drainRemovals()
        assertEquals(6, rows().size)
        assertFalse(contains("Undo"))
    }

    @Test fun transcriptionStartedAfterConfirmationKeepsTheOriginalAndExplainsWhy() {
        val id = seedVoice(original)
        openSaved()
        assertTrue(activity.savedRows("Voice").single().performLongClick())
        button(R.string.saved_delete).performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(activity.voiceStore.choose(id, true) { true })
        drainRemovals()
        val row = activity.savedRows("Voice").single()
        assertTrue(row.contentDescription.contains(activity.getString(R.string.saved_voice_busy)))
        assertFalse(row.contentDescription.contains("Removing"))
        assertTrue(requireNotNull(activity.voiceStore.original(id)).audio.exists())
        assertFalse(contains("Undo"))
    }

    @Test fun unavailableVoiceKeyRestoresTheRowAndDoesNotClaimDeletion() {
        val id = seedVoice(original)
        openSaved()
        val audio = requireNotNull(activity.voiceStore.original(id)).audio
        assertTrue(activity.savedRows("Voice").single().performLongClick())
        button(R.string.saved_delete).performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        shadowOf(Looper.getMainLooper()).idle()
        activity.voiceStore = PhoneVoiceStore(activity) { throw java.security.GeneralSecurityException("unavailable") }
        drainRemovals()
        assertTrue(audio.exists())
        assertTrue(contains(activity.getString(R.string.saved_failed)))
        assertTrue(activity.savedRows("Voice").single().contentDescription.contains(id.take(8)))
        assertFalse(contains("Removing"))
        assertFalse(contains("Undo"))
    }

    @Test fun deleteChecksForANewReservationAfterSelection() {
        val draft = seedSaved(1).single()
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        openSaved()
        assertTrue(activity.savedRows("Drafts").single().performLongClick())
        activity.pendingActionsStore = pendingSend(draft, key)
        button(R.string.saved_delete).performClick()
        drain()
        assertEquals(listOf(draft), activity.draftStore.list(key).drafts)
        assertTrue(contains("Still checking"))
        assertFalse(contains("Undo"))
    }

    @Test fun submittedCopiesAreDeletedFromTheListAfterConfirmationWithoutReleasingTheirSends() {
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        val (swiped, untracked, plain) = seedSaved(3)
        fun submit(draft: PhoneDraft): PhoneSubmittedDraft {
            val reference = requireNotNull(activity.draftStore.submittedReference(
                requireNotNull(activity.draftStore.retainSubmission(draft, draft.text, key) { true })))
            assertTrue(activity.draftStore.separateSubmission(reference, key) { true })
            return reference
        }
        activity.pendingActionsStore = pendingSend(swiped, key)
        submit(swiped)
        val lost = submit(untracked)
        openSaved()
        fun row(draft: PhoneDraft) = activity.savedRows("Drafts").single { it.contentDescription.contains(draft.text.take(30)) }
        fun dialog() = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(row(swiped).contentDescription.contains("Submitted"))
        assertTrue(row(swiped).parent is PhoneSwipeRow)
        fun swipeDelete() {
            val action = row(swiped).createAccessibilityNodeInfo().actionList.single { it.label == "Delete" }
            assertTrue(row(swiped).performAccessibilityAction(action.id, null))
        }
        swipeDelete()
        assertTrue(shadowOf(dialog()).message.contains("already submitted"))
        assertFalse(shadowOf(dialog()).message.contains("cannot identify"))
        dialog().getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        drainRemovals()
        assertEquals(2, activity.draftStore.list(key).submissions.size)
        swipeDelete()
        dialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        drainRemovals()
        assertEquals(setOf(lost), activity.draftStore.list(key).submissions.keys)
        assertTrue("The guard against a second send stays", activity.pendingActionsStore.pending().isNotEmpty())
        assertTrue(activity.draftStore.list(key).blockedSends.isEmpty())
        assertFalse(contains("Undo"))

        // One selection may hold both kinds. Undo brings back only the unsent draft.
        assertTrue(row(untracked).performLongClick())
        row(plain).performClick()
        activity.window.decorView.let { root ->
            views(root).filterIsInstance<Button>().single { it.isShown && it.text == "Delete 2 drafts" }.performClick()
        }
        assertTrue(shadowOf(dialog()).message.contains("cannot identify"))
        dialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        drainRemovals()
        var listing = activity.draftStore.list(key)
        assertTrue(listing.submissions.isEmpty() && listing.drafts.isEmpty())
        assertEquals("An unidentified send keeps Send locked", setOf(lost.id), listing.blockedSends)
        button(R.string.saved_undo).performClick()
        drainRemovals()
        listing = activity.draftStore.list(key)
        assertEquals(listOf(plain), listing.drafts)
        assertTrue(listing.submissions.isEmpty())
        assertEquals(1, activity.pendingActionsStore.pending().size)
    }

    @Test fun lockedSwipeExplainsWithoutOfferingDelete() {
        val draft = seedSaved(1).single()
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        activity.pendingActionsStore = pendingSend(draft, key)
        openSaved()
        val row = activity.savedRows("Drafts").single()
        val root = activity.window.decorView
        root.measure(View.MeasureSpec.makeMeasureSpec(800, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(1600, View.MeasureSpec.EXACTLY))
        root.layout(0, 0, 800, 1600)
        val reason = activity.getString(R.string.saved_pending)
        assertTrue(row.contentDescription.contains(reason))
        assertFalse(row.createAccessibilityNodeInfo().actionList.any { it.label == "Delete" })
        fun feedback() = views(root).filterIsInstance<TextView>().any {
            it.isShown && it.text == reason && it.accessibilityLiveRegion == View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        swipeSavedRow(row, 150f, 100f, 200f)
        assertFalse(feedback())
        swipeSavedRow(row, 150f, 260f, 0f)
        assertTrue(feedback())
        assertEquals(0f, row.translationX, 0f)
        assertEquals(listOf(draft), activity.draftStore.list(key).drafts)
        assertEquals(1, activity.pendingActionsStore.pending().size)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w320dp-h568dp-port-mdpi")
    fun savedPreviewAndEmptyTabsAtDoubleTextSize() {
        RuntimeEnvironment.setFontScale(2f)
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        val draft = PhoneDraft(original, "Review the route\nBring a map", emptyList())
        assertEquals(PhoneDraftSave.SAVED, activity.draftStore.save(draft, key) { true })
        activity.offlineStore.remove(original)
        openSaved()
        val row = activity.savedRows("Drafts").single()
        assertTrue(row.isFocusable)
        assertTrue(row.contentDescription.contains(draft.text))
        val preview = views(row).filterIsInstance<TextView>().single { it.text.toString() == draft.text }
        assertTrue(preview.isShown)
        assertEquals(2, preview.maxLines)
        assertTrue(contains("Drafts\n1"))
        row.performLongClick()
        button(R.string.saved_delete).performClick()
        drain()
        val undo = button(R.string.saved_undo)
        assertTrue(undo.isShown)
        for ((tab, message) in listOf("Drafts" to R.string.saved_no_drafts, "Offline" to R.string.saved_no_offline,
            "Voice" to R.string.saved_no_voice)) {
            assertTrue(activity.savedRows(tab).isEmpty())
            assertTrue(contains("$tab\n0"))
            assertTrue(contains(activity.getString(message)))
        }
        assertFalse(undo.isShown)
        undo.performClick()
        drain()
        assertTrue(activity.draftStore.list(key).drafts.isEmpty())
    }

    @Test fun lockingRetiresDraftUndoAcrossRecreation() {
        val drafts = seedSaved(2)
        openSaved()
        activity.savedRows("Drafts").first().performLongClick()
        button(R.string.saved_delete).performClick()
        drain()
        val undo = button(R.string.saved_undo)
        assertTrue(undo.isShown)
        activity.suspendScreen()
        undo.performClick()
        drain()
        controller.close()
        drain()
        create()
        openSaved()
        assertFalse(contains("Undo"))
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        assertEquals(drafts.drop(1), activity.draftStore.list(key).drafts)
    }

    @Test fun rightDragOnlyRevealsDeleteAndUndoExpires() {
        seedSaved(3)
        openSaved()
        val root = activity.window.decorView
        root.measure(View.MeasureSpec.makeMeasureSpec(800, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(1600, View.MeasureSpec.EXACTLY))
        root.layout(0, 0, 800, 1600)
        val row = activity.savedRows("Drafts")[1]
        val labels = row.createAccessibilityNodeInfo().actionList.mapNotNull { it.label?.toString() }
        assertTrue(labels.containsAll(listOf("Delete", "Select")))
        swipeSavedRow(row, 2f, 260f, 0f)
        assertEquals(0f, row.translationX, 0f)
        swipeSavedRow(row, 150f, 100f, 200f)
        assertEquals(0f, row.translationX, 0f)
        swipeSavedRow(row, 150f, 260f, 0f)
        assertTrue(row.translationX > 0)
        assertEquals(3, activity.savedRows("Drafts").size)
        views(row.parent as ViewGroup).filterIsInstance<Button>().single { it.isShown }.performClick()
        assertTrue(row.contentDescription.startsWith("Removing"))
        assertEquals(View.ACCESSIBILITY_LIVE_REGION_POLITE, row.accessibilityLiveRegion)
        assertTrue(contains("Removing"))
        drainRemovals()
        assertEquals(2, activity.savedRows("Drafts").size)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(9))
        drain()
        assertFalse(contains("Undo"))
        assertEquals(2, activity.savedRows("Drafts").size)
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w412dp-h860dp-port-xhdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun savedGallery() {
        if (System.getenv("LOUISELM_SAVED_GALLERY") == null) return
        val drafts = seedSaved(3)
        val secret = SecretKeySpec(OfflineScreenFixture.material, "AES")
        fun picture(name: String) {
            activity.scroll.scrollTo(0, 0)
            activity.savedPicture(name)
        }
        fun rows() = activity.savedRows("Drafts")
        fun delete() {
            views(activity.window.decorView).filterIsInstance<Button>().single { it.isShown && it.text == "Delete" }.performClick()
            drain()
        }
        fun screens(draw: () -> Unit) {
            for (width in listOf(412, 320)) for (scale in listOf(1f, 2f)) {
                controller.close()
                drain()
                val height = if (width == 320) 640 else 860
                RuntimeEnvironment.setQualifiers("en-rUS-w${width}dp-h${height}dp-port-xhdpi")
                RuntimeEnvironment.setFontScale(scale)
                create()
                openSaved()
                draw()
            }
        }
        screens {
            picture("drafts")
            val second = rows()[1]
            swipeSavedRow(second, 140f, 320f, 0f)
            picture("swipe")
            check(second.translationX > 0)
            delete()
            picture("undo")
            button(R.string.saved_undo).performClick()
            drain()
            rows()[0].performLongClick()
            rows()[2].performClick()
            picture("selection")
            delete()
            picture("group-undo")
            button(R.string.saved_undo).performClick()
            drain()
            rows()[1].performClick()
            picture("detail")
            button(R.string.phone_sessions).performClick()
            drain()
            activity.savedRows("Offline")
            picture("offline")
            activity.savedRows("Offline").first().performClick()
            drain()
            picture("offline-detail")
            button(R.string.phone_sessions).performClick()
            drain()
            check(activity.savedRows("Offline").size == 9)
            activity.savedRows("Offline").first().performLongClick()
            delete()
            picture("offline-undo")
            button(R.string.saved_undo).performClick()
            drain()
            activity.savedRows("Voice")
            picture("voice")
            activity.savedRows("Voice")[1].performClick()
            picture("choices")
            delete()
            val confirm = ShadowAlertDialog.getLatestAlertDialog()
            activity.savedPicture("confirm", requireNotNull(confirm.window).decorView)
            confirm.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
            drain()
            button(R.string.saved_menu).performClick()
            picture("menu")
            activity.closeMenu()
        }
        val store = activity.draftStore
        for (draft in drafts) check(store.discard(draft.source, secret) { true })
        val edits = drafts.zip(PhoneDraftInput.entries).mapIndexed { index, (draft, kind) ->
            draft.copy(editor = PhoneDraftEditor(kind, if (kind == PhoneDraftInput.QUEUE) "ab".repeat(16) else (index + 1).toString()))
        }
        for (edit in edits) check(store.save(edit, secret) { true } == PhoneDraftSave.SAVED)
        screens {
            picture("answers")
            rows().first { it.source == edits[1].source }.performClick()
            picture("feedback")
        }
        for (edit in edits) check(store.discard(edit.source, secret, edit.editor) { true })
        for (copy in activity.offlineStore.listAll(secret).copies) activity.offlineStore.remove(copy.source)
        check(activity.voiceStore.deleteSaved(activity.voiceStore.list().records.map { it.id }) { true })
        screens {
            picture("empty-drafts")
            activity.savedRows("Offline")
            picture("empty-offline")
            activity.savedRows("Voice")
            picture("empty-voice")
        }
        val badCopy = File(activity.filesDir, "phone-offline-v1").listFiles().orEmpty().single { it.isDirectory }
            .resolve("aa".repeat(32) + ".meta")
        badCopy.writeBytes(byteArrayOf(1))
        val damaged = File(activity.filesDir, "phone-drafts-v1/${store.id(original)}.draft")
        damaged.writeBytes(byteArrayOf(1, 2, 3))
        val badVoice = File(activity.filesDir, "phone-voice-v1/damaged.voice")
        badVoice.writeBytes(byteArrayOf(1))
        screens {
            picture("damaged-drafts")
            activity.savedRows("Offline")
            picture("damaged-offline")
            views(activity.conversation).filterIsInstance<Button>().single { it.text.startsWith("Remove unreadable") }.performClick()
            val confirm = ShadowAlertDialog.getLatestAlertDialog()
            activity.savedPicture("damaged-confirm", requireNotNull(confirm.window).decorView)
            confirm.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
            activity.savedRows("Voice")
            picture("damaged-voice")
        }
        check(damaged.delete() && badVoice.delete() && badCopy.delete())
        seedSaved(128)
        screens {
            picture("many")
            rows().last().performClick()
            picture("long")
        }
        for (draft in store.list(secret).drafts) check(store.discard(draft.source, secret) { true })
        drafts.forEach { check(store.save(it, secret) { true } == PhoneDraftSave.SAVED) }
        val actions = pendingSend(drafts[1], secret)
        screens {
            activity.pendingActionsStore = actions
            activity.saved.show()
            drain()
            picture("locked")
            rows().single { it.source == drafts.first().source }.performLongClick()
            picture("locked-selection")
        }
        repeat(43) { index ->
            val source = original.copy(name = "Trail notes ${index + 1}")
            val recording = activity.voiceStore.begin(source, store.id(source), "33".repeat(32))
            recording.recording.file.writeBytes(byteArrayOf(1, 2, 3))
            val time = System.currentTimeMillis() - (10 + index) * 86_400_000L
            activity.voiceStore.finish(recording.copy(recording = recording.recording.copy(recordedAtMs = time)), 12_000, false)
        }
        val busy = activity.voiceStore.begin(original, activity.draftStore.id(original), "33".repeat(32))
        busy.recording.file.writeBytes(byteArrayOf(1, 2, 3))
        activity.voiceStore.finish(busy.copy(recording = busy.recording.copy(recordedAtMs = System.currentTimeMillis())), 17_000, true)
        screens {
            check(activity.savedRows("Voice").size == 50)
            picture("voice-busy")
            activity.savedPicture("voice-more", bottom = true)
            button(R.string.phone_voice_next).performClick()
            drain()
            check(activity.savedRows("Voice").size == 52)
            activity.savedPicture("voice-expanded", bottom = true)
        }
        RuntimeEnvironment.setFontScale(1f)
    }

    @Test fun clearingWhileASaveIsQueuedDoesNotRecreateTheDraft() {
        openCopy()
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        input.setText("saved")
        drain()
        input.setText("queued before clear")
        val clear = button(R.string.phone_draft_discard)
        clear.performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals("Removing", clear.text.toString())
        assertFalse(clear.isEnabled)
        drainRemovals()
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        assertTrue(activity.draftStore.list(key).drafts.isEmpty())
        assertEquals("", input.text.toString())
        drain()
        assertTrue(activity.draftStore.list(key).drafts.isEmpty())
    }

    @Test fun lockBeforeRemovalKeepsTheCopyAndDestroyAfterCommitDoesNotUndoIt() {
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        openCopy()
        button(R.string.phone_offline_remove).performClick()
        activity.suspendScreen()
        drainRemovals()
        assertEquals(1, activity.offlineStore.listAll(key).copies.size)
        assertFalse(contains("Undo"))
        controller.close()
        create()
        openCopy()
        button(R.string.phone_offline_remove).performClick()
        removals.runQueued()
        controller.close()
        drainRemovals()
        assertFalse(contains("Undo"))
        create()
        assertTrue(activity.offlineStore.listAll(key).copies.isEmpty())
    }

    @Test fun changedCopyReturnsWithReasonAndNoUndo() {
        openCopy()
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        val copy = activity.offlineStore.listAll(key).copies.single()
        button(R.string.phone_offline_remove).performClick()
        activity.offlineStore.setPinned(copy.source, !copy.pinned, key)
        drainRemovals()
        assertEquals(!copy.pinned, activity.offlineStore.listAll(key).copies.single().pinned)
        assertTrue(activity.savedRows("Offline").single().isEnabled)
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.isShown && it.text == activity.getString(R.string.saved_failed) &&
                it.accessibilityLiveRegion == View.ACCESSIBILITY_LIVE_REGION_POLITE
        })
        assertFalse(contains("Undo"))
    }

    @Test fun offlineDetailWaitsForLocalCommitAndRejectsADoubleTap() {
        openCopy()
        val button = button(R.string.phone_offline_remove)
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        button.performClick()
        button.performClick()
        assertEquals("Removing", button.text.toString())
        assertFalse(button.isEnabled)
        assertEquals(1, activity.offlineStore.listAll(key).copies.size)
        assertFalse(contains("Undo"))
        drainRemovals()
        assertTrue(activity.offlineStore.listAll(key).copies.isEmpty())
        assertTrue(contains("Offline 0"))
        assertTrue(contains("Undo"))
    }

    @Test fun offlineDeletionCanBeUndoneUntilLock() {
        openSaved()
        assertTrue(contains("Offline 1"))
        fun delete() {
            val row = views(activity.conversation).single { it.contentDescription?.startsWith("saved session") == true }
            assertTrue(row.performLongClick())
            assertTrue(contains("1 selected"))
            views(activity.window.decorView).filterIsInstance<Button>().single { it.text.startsWith("Delete 1") }.performClick()
            assertTrue(contains("Removing"))
            drainRemovals()
            assertTrue(contains("Offline 0"))
        }
        delete()
        views(activity.window.decorView).single { it is TextView && it.text == "Undo" }.performClick()
        drain()
        assertTrue(contains("Offline 1"))
        delete()
        activity.suspendScreen()
        drain()
        assertFalse(contains("Undo"))
        assertTrue(activity.offlineStore.listAll(SecretKeySpec(OfflineScreenFixture.material, "AES")).copies.isEmpty())
    }

    @Test
    fun savedGroupsByOriginalIdentityAcrossRenamesAndOpensOnlyDetachedWork() {
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        val sources = listOf(
            original.copy(name = "later name"),
            original.copy(receiver = "bb".repeat(32)),
            original.copy(target = original.target.copy(controllerId = "44".repeat(16))),
            original.copy(target = original.target.copy(subjectId = "55".repeat(16))),
        )
        sources.forEachIndexed { index, source ->
            assertEquals(PhoneDraftSave.SAVED, activity.draftStore.save(PhoneDraft(source, "local $index", emptyList()), key) { true })
        }
        val id = seedVoice(original.copy(name = "earlier name"))
        controller.close()
        drain()
        create()
        openSaved()
        val rows = views(activity.conversation).filterIsInstance<PhoneSavedRow>().toList()
        assertEquals(4, rows.size)
        assertEquals(4, rows.map { it.parent }.distinct().size)
        assertTrue(rows.any { it.contentDescription.startsWith("later name\nlocal 0") })
        assertTrue(activity.savedRows("Offline").single().contentDescription.startsWith("saved session"))
        val voice = activity.savedRows("Voice").single().contentDescription
        assertTrue(voice.contains("earlier name") && voice.contains(id.take(8)))
        activity.savedRows("Drafts").single { it.source == sources.last() }.performClick()
        assertEquals("local 3", views(activity.window.decorView).filterIsInstance<EditText>().single().text.toString())
        assertFalse(button(R.string.phone_send).isEnabled)
        assertNull(activity.sessionScreen.target)
        assertFalse(contains(id.take(8)))
    }

    @Test
    fun savedIsolatesVoiceKeyFailureAndRetriesWithoutHidingOtherStores() {
        val id = seedVoice(original)
        val store = activity.voiceStore
        activity.voiceStore = PhoneVoiceStore(activity) { throw java.security.GeneralSecurityException("unavailable") }
        openSaved()
        assertTrue(contains(activity.getString(R.string.phone_voice_load_failed)))
        assertEquals(1, activity.savedRows("Offline").size)
        assertFalse(contains(id.take(8)))
        activity.voiceStore = store
        button(R.string.phone_local_data_retry).performClick()
        drain()
        assertTrue(activity.savedRows("Voice").any { it.contentDescription.contains(id.take(8)) })
        assertFalse(contains(activity.getString(R.string.phone_voice_load_failed)))
    }

    @Test
    fun savedKeepsUnknownReceiversSeparateAndDetailsBoundToEachRecording() {
        val missing = original.copy(receiver = "00".repeat(32))
        val ids = listOf(seedVoice(missing), seedVoice(missing))
        openSaved()
        val rows = activity.savedRows("Voice")
        assertEquals(2, rows.size)
        assertFalse(rows[0].parent === rows[1].parent)
        for (row in rows) {
            val id = ids.single { row.contentDescription.contains(it.take(8)) }
            row.performClick()
            button(R.string.phone_voice_details).performClick()
            val details = ShadowAlertDialog.getLatestAlertDialog()
            assertTrue(requireNotNull(details.findViewById<TextView>(android.R.id.message)).text.contains(id))
            details.dismiss()
        }
    }

    @Test
    fun savedPagesRecordingsWithTheSameCopyAndRejectsRetiredRows() {
        repeat(51) { seedVoice(original) }
        openSaved()
        val rows = activity.savedRows("Voice")
        assertEquals(50, rows.size)
        button(R.string.phone_voice_next).performClick()
        drain()
        rows.first().performClick()
        assertFalse(views(activity.window.decorView).filterIsInstance<Button>().any { it.isShown && it.text == "Details" })
        assertEquals(51, activity.savedRows("Voice").size)
        assertEquals(1, activity.savedRows("Offline").size)
    }

    @Test
    fun unlockingSavedWithMissingDraftKeyStillShowsRecordingsAndCopies() {
        val id = seedVoice(original)
        openSaved()
        activity.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF).setPackage(activity.packageName))
        drain()
        assertFalse(contains(id.take(8)))
        OfflineScreenFixture.temporaryDraftFailure = true
        activity.sendBroadcast(Intent(Intent.ACTION_USER_PRESENT).setPackage(activity.packageName))
        drain()
        assertEquals(1, activity.savedRows("Offline").size)
        assertTrue(activity.savedRows("Voice").any { it.contentDescription.contains(id.take(8)) })
        assertTrue(contains(activity.getString(R.string.phone_draft_unavailable)))
        OfflineScreenFixture.temporaryDraftFailure = false
        button(R.string.phone_local_data_retry).performClick()
        drain()
        assertTrue(activity.savedRows("Voice").any { it.contentDescription.contains(id.take(8)) })
        assertFalse(contains(activity.getString(R.string.phone_draft_unavailable)))
    }

    @Test
    fun savedLoadCannotPublishAfterLockOrDestruction() {
        val id = seedVoice(original)
        repeat(2) { attempt ->
            views(activity.window.decorView).filterIsInstance<Button>().single { it.text == "Saved" }.performClick()
            executor.runQueued()
            if (attempt == 0) {
                shadowOf(activity.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(true)
            } else controller.close()
            drain()
            assertFalse(contains("saved session"))
            assertFalse(contains(id.take(8)))
            if (attempt == 0) {
                controller.close()
                shadowOf(activity.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
                create()
            }
        }
    }

    private fun openCopy() {
        openSaved()
        activity.savedRows("Offline").single().performClick()
        drain()
    }

    @Test
    fun unlockedPhoneOpensOfflineDraftAndCopyWithoutLocalPromptInAirplaneMode() {
        val app = RuntimeEnvironment.getApplication()
        val source = PhoneOfflineSource(OfflineScreenFixture.receiver, OfflineScreenFixture.target,
            "saved session", "agent", "project")
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        assertEquals(PhoneDraftSave.SAVED, PhoneDraftStore(File(app.filesDir, "phone-drafts-v1"))
            .save(PhoneDraft(source, "saved offline draft", emptyList()), key) { true })
        android.provider.Settings.Global.putInt(app.contentResolver, android.provider.Settings.Global.AIRPLANE_MODE_ON, 1)
        controller.close()
        drain()
        create()

        openSaved()
        activity.savedRows("Offline").single().performClick()
        drain()
        assertTrue(contains("protected offline text"))
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        assertTrue(input.isShown)
        assertEquals("saved offline draft", input.text.toString())
        assertTrue(input.isEnabled)
        assertFalse(button(R.string.phone_send).isEnabled)
        assertFalse(views(activity.window.decorView).filterIsInstance<Button>().any { it.text.toString().startsWith("Unlock ") && it.isShown })
    }

    @Test
    fun savedWaitingPermissionIsHistoricalRatherThanCurrent() {
        val app = RuntimeEnvironment.getApplication()
        val source = PhoneOfflineSource(OfflineScreenFixture.receiver, OfflineScreenFixture.target, "saved session", "agent", "project")
        val page = PhoneControlReply.SessionPage(source.target.controllerId, source.target.subjectId, "33".repeat(16), 2, "waiting_permission",
            emptyList(), 0, true, PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false),
            currentPermission = PhoneCurrentPermission("Private request", listOf("Allow once"), false))
        PhoneOfflineStore(File(app.filesDir, "phone-offline-v1")).save(source, sequenceOf(page), true,
            System.currentTimeMillis(), System.currentTimeMillis(), 1_000_000, SecretKeySpec(OfflineScreenFixture.material, "AES")) { true }
        openCopy()
        assertTrue(contains("Session state when saved: Permission needed"))
        assertFalse(contains("Current permission request"))
        assertFalse(contains("Private request"))
        assertFalse(contains("Allow once"))
    }

    @Test
    fun savedPageNeverShowsTheLiveQueue() {
        val app = RuntimeEnvironment.getApplication()
        val source = PhoneOfflineSource(OfflineScreenFixture.receiver, OfflineScreenFixture.target, "saved session", "agent", "project")
        val page = PhoneControlReply.SessionPage(source.target.controllerId, source.target.subjectId, "33".repeat(16), 2, "ready",
            emptyList(), 0, true, PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false),
            queue = PhoneSessionQueue(1, true, false, listOf(PhoneQueueEntry("11".repeat(16), "private live queue", false)), null, null))
        PhoneOfflineStore(File(app.filesDir, "phone-offline-v1")).save(source, sequenceOf(page), true,
            System.currentTimeMillis(), System.currentTimeMillis(), 1_000_000, SecretKeySpec(OfflineScreenFixture.material, "AES")) { true }
        openCopy()
        assertTrue(contains(activity.getString(R.string.phone_offline_stale)))
        assertFalse(contains("Paused · 1"))
        assertFalse(contains("private live queue"))
    }

    @Test
    fun opensAndLocksAStaleCopyWithoutNetworkAndProtectsThePreview() {
        assertTrue(activity.window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        openCopy()
        assertTrue(contains("protected offline text"))
        assertTrue(contains(activity.getString(R.string.phone_offline_stale)))
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
            .single { it.text.toString().contains("protected offline text") }.isTextSelectable)
        assertTrue(contains(activity.getString(R.string.phone_offline_copy_notice)))
        controller.pause()
        assertFalse(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.isShown && it.text.toString().contains("protected offline text") })
        controller.resume()
        drain()
        assertTrue(contains("protected offline text"))
        activity.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF).setPackage(activity.packageName))
        drain()
        assertFalse(contains("protected offline text"))
    }

    @Test
    fun aLateLocalLoadCannotPopulateDestroyedViewsAndRecreationNeedsNoPrompt() {
        controller.close()
        drain()
        create(drainInitial = false)
        executor.runQueued() // Both local keys have been opened, but the UI callback is queued.
        controller.close()
        drain()
        assertFalse(contains("protected offline text"))
        create()
        openCopy()
        assertTrue(contains("protected offline text"))
    }

    @Test
    fun unlockedDeviceHasNoLocalIdleOrAbsoluteDeadline() {
        openCopy()
        controller.pause()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(6))
        controller.resume()
        drain()
        assertTrue(contains("protected offline text"))
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofHours(1))
        drain()
        assertTrue(contains("protected offline text"))
    }

    @Test
    fun observedRevocationClearsTheOpenOfflineView() {
        openCopy()
        activity.sendBroadcast(Intent(PHONE_OFFLINE_REVOKED).setPackage(activity.packageName))
        drain()
        assertFalse(contains("protected offline text"))
        button(R.string.phone_tools_more).performClick()
        assertTrue(button(R.string.phone_saved).isShown)
    }

    @Test
    fun offlineReadingDoesNotRequireTheCapturePairingKey() {
        OfflineScreenFixture.pairingUnavailable = true
        openCopy()
        assertTrue(contains("protected offline text"))
    }

    private fun openHistory(vararg pages: PhoneControlReply.SessionPage, refreshFailed: Boolean = false) {
        val store = activity.offlineStore
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        store.setPinned(original, false, key)
        val now = System.currentTimeMillis()
        assertEquals(PhoneOfflineSave.SAVED, store.save(original, pages.asSequence(), true, now, now, 1_000_000, key) { true })
        if (refreshFailed) store.markRefreshFailed(original, key)
        openCopy()
    }

    @Test
    @Config(sdk = [34], qualifiers = "en-rUS-w412dp-h912dp-port-mdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun offlineViewMarksTheToolAndShowsOneNoticeForTheAffectedPage() {
        val older = PhoneControlReply.SessionPage(original.target.controllerId, original.target.subjectId, "33".repeat(16), 1, "ready",
            listOf(PhoneControlEntry.Message(1, "assistant", "shortened", true),
                PhoneControlEntry.Tool(2, "id", "tool", "completed", "result", false),
                PhoneControlEntry.Plan(3, "id", "plan text", false)), 0, false,
            PhoneHistorySource("unverified", "unavailable", "present", true, true))
        val newer = older.copy(entries = listOf(PhoneControlEntry.Tool(4, "read", "Read map", "completed", "North ridge", true),
            PhoneControlEntry.Message(5, "assistant", "The trail is open.", false)), nextBefore = 4,
            source = older.source.copy(redaction = "unknown", missing = false))
        openHistory(newer, older)
        fun labels() = views(activity.window.decorView).filterIsInstance<TextView>().filter { it.isShown }.map { it.text.toString() }.toList()
        fun tap(label: String) = views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.isShown && it.text.toString() == label }.performClick()
        fun noExtraNotices() {
            assertFalse(labels().contains(activity.getString(R.string.phone_offline_incomplete)))
            assertFalse(labels().any { it.contains("incomplete") || it.contains("Desktop archive") })
        }
        noExtraNotices()
        assertTrue(labels().contains("The trail is open."))
        assertFalse(labels().contains("Some content is missing or hidden."))
        tap("1 tool")
        tap("✓ Read map · Completed · Shortened")
        assertTrue(labels().contains("North ridge"))
        assertFalse(labels().contains(activity.getString(R.string.phone_truncated)))
        activity.savedPicture("history-saved")
        button(R.string.phone_offline_next).performClick()
        drain()
        noExtraNotices()
        assertEquals(1, labels().count { it == "Some content is missing or hidden." })
        assertEquals(1, labels().count { it == activity.getString(R.string.phone_truncated) })
        assertFalse(contains("result"))
        tap("1 tool")
        tap("✓ tool · Completed")
        assertTrue(contains("result"))
        assertTrue(contains("plan text"))
        activity.savedPicture("history-saved-older")
    }

    @Test
    fun offlineViewIdentifiesUnsavedPagesAndFailedRefresh() {
        val page = PhoneControlReply.SessionPage(original.target.controllerId, original.target.subjectId, "33".repeat(16), 1, "ready",
            listOf(PhoneControlEntry.Message(2, "assistant", "last answer", false)), 2, true,
            PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false),
            exchangeUser = PhoneControlEntry.Message(1, "user", "question", false))
        openHistory(page, refreshFailed = true)
        assertFalse(contains(activity.getString(R.string.phone_exchange_gap)))
        assertTrue(contains("Older messages were not saved."))
        assertTrue(contains("This saved copy could not be updated."))
        assertTrue(contains("last answer"))
        assertTrue(contains(activity.getString(R.string.phone_offline_stale)))
        assertFalse(button(R.string.phone_offline_next).isShown)
    }

    @Test
    fun offlineViewCombinesMissingPagesAndHiddenContent() {
        openHistory(PhoneControlReply.SessionPage(original.target.controllerId, original.target.subjectId, "33".repeat(16), 1, "ready",
            listOf(PhoneControlEntry.Message(2, "assistant", "last answer", false)), 2, false,
            PhoneHistorySource("not_applicable", "unavailable", "present", false, false)))
        assertTrue(contains("Older messages and some content on this page are missing."))
        assertFalse(contains(activity.getString(R.string.phone_offline_missing_older)))
        assertFalse(contains(activity.getString(R.string.phone_redacted)))
    }

    @Test
    fun unreadableMetadataCanBeRemovedOnlyAfterConfirmation() {
        val root = File(activity.filesDir, "phone-offline-v1")
        val metadata = root.walkTopDown().single { it.name.endsWith(".meta") }
        val bytes = metadata.readBytes()
        bytes[0] = (bytes[0].toInt() xor 1).toByte()
        metadata.writeBytes(bytes)
        openSaved()
        val remove = views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.text.toString().startsWith("Remove unreadable copy") }
        remove.performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        assertTrue(metadata.exists())
        remove.performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals("Removing", remove.text.toString())
        assertFalse(remove.isEnabled)
        assertTrue(metadata.exists())
        drainRemovals()
        assertFalse(metadata.exists())
    }

    @Test
    fun offlineBudgetShowsASecureDialog() {
        openCopy()
        assertFalse(contains(activity.getString(R.string.setup_budget)))
        activity.returnHomeIfNeeded { drain() }
        button(R.string.phone_tools_more).performClick()
        button(R.string.home_settings).performClick()
        button(R.string.setup_storage).performClick()
        drain()
        button(R.string.setup_budget).performClick()
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(dialog.isShowing)
        assertTrue(requireNotNull(dialog.window).attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        dialog.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
    }

    private fun restoreQueueEdits(count: Int) {
        val source = PhoneOfflineSource(OfflineScreenFixture.receiver, OfflineScreenFixture.target, "saved session", "agent", "project")
        val store = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        for (index in 1..count) {
            val draft = PhoneDraft(source, "saved replacement $index", emptyList(),
                PhoneDraftEditor(PhoneDraftInput.QUEUE, "%032x".format(index)))
            assertEquals(PhoneDraftSave.SAVED, store.save(draft, key) { true })
        }
        controller.close()
        drain()
        create()
        assertTrue(button(R.string.phone_queue_recover).isShown)
    }

    @Test
    fun recoveringOneQueueEditShowsASecureTextEditor() {
        restoreQueueEdits(1)
        button(R.string.phone_queue_recover).performClick()
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(dialog.isShowing)
        val window = requireNotNull(dialog.window)
        assertTrue(window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        assertEquals("saved replacement 1", views(window.decorView).filterIsInstance<EditText>().single().text.toString())
        dialog.getButton(DialogInterface.BUTTON_NEUTRAL).performClick()
    }

    @Test fun clearQueueEditFinishesBeforeOlderSealedSaves() {
        restoreQueueEdits(1)
        button(R.string.phone_queue_recover).performClick()
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        val input = views(requireNotNull(dialog.window).decorView).filterIsInstance<EditText>().single()
        input.setText("queued before clear")
        val clear = dialog.getButton(DialogInterface.BUTTON_NEGATIVE)
        clear.performClick()
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(dialog.isShowing)
        assertEquals("Removing", clear.text.toString())
        assertFalse(clear.isEnabled)
        drainRemovals()
        assertFalse(dialog.isShowing)
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        assertTrue(activity.draftStore.list(key).drafts.isEmpty())
        drain()
        assertTrue(activity.draftStore.list(key).drafts.isEmpty())
        assertFalse(contains(activity.getString(R.string.phone_draft_save_failed)))
    }

    @Test
    fun recoveringSeveralQueueEditsShowsASecurePicker() {
        restoreQueueEdits(2)
        button(R.string.phone_queue_recover).performClick()
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(dialog.isShowing)
        assertTrue(requireNotNull(dialog.window).attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        assertEquals(2, dialog.listView.count)
        dialog.dismiss()
    }

    @Test
    fun authorsAndRestoresASelectedOfflineExcerptWithoutSending() {
        val captures = CaptureStore(activity)
        val pending = captures.begin()
        val audio = byteArrayOf(1, 2, 3, 4)
        pending.file.writeBytes(audio)
        val recording = captures.complete(pending, 1_000, null)
        openCopy()
        button(R.string.phone_draft_add_context).performClick()
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        input.setText("offline private instruction")
        drain()
        assertTrue(contains("protected offline text"))
        val revoke = Thread { revokePhoneOffline(activity, OfflineScreenFixture.receiver) }
        revoke.start()
        revoke.join()
        drain()
        assertFalse(contains("offline private instruction"))
        assertFalse(contains("protected offline text"))
        assertTrue(recording.audio.readBytes().contentEquals(audio))
        controller.close()
        drain()
        create()
        assertFalse(contains("offline private instruction"))
        openSaved()
        views(activity.window.decorView).filterIsInstance<PhoneSavedRow>()
            .single { it.contentDescription?.toString().orEmpty().contains("saved session") }.performClick()
        drain()
        assertEquals("offline private instruction", views(activity.window.decorView).filterIsInstance<EditText>().single().text.toString())
        assertFalse(views(activity.window.decorView).filterIsInstance<EditText>().single().isSaveEnabled)
        assertTrue(contains("protected offline text"))
        assertTrue(contains(activity.getString(R.string.phone_draft_detached)))
        button(R.string.saved_delete).performClick()
        drain()
        assertFalse(contains("offline private instruction"))
        button(R.string.saved_undo).performClick()
        drain()
        activity.savedRows("Drafts").single().performClick()
        assertTrue(contains("offline private instruction"))
        assertTrue(contains("protected offline text"))
        assertTrue(recording.audio.readBytes().contentEquals(audio))
    }

    @Test
    fun legacyDraftsRequireConfirmationAndResetOnlyDrafts() {
        val captures = CaptureStore(activity)
        val capture = captures.begin()
        val audio = byteArrayOf(1, 2, 3, 4)
        capture.file.writeBytes(audio)
        val recording = captures.complete(capture, 1_000, null)
        val source = PhoneOfflineSource(OfflineScreenFixture.receiver, OfflineScreenFixture.target, "old draft", "agent", "project")
        val secret = SecretKeySpec(OfflineScreenFixture.material, "AES")
        val store = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val work = PhoneDraft(source, "legacy protected work", emptyList())
        assertEquals(PhoneDraftSave.SAVED, store.save(work, secret) { true })
        val draftFile = File(activity.filesDir, "phone-drafts-v1/${store.id(source)}.draft")
        val oldBytes = draftFile.readBytes().toList()
        var pendingKeyInstalled = false
        val pendingActions = PendingPhoneActionStore(activity, {
            if (it) pendingKeyInstalled = true
            if (pendingKeyInstalled) SecretKeySpec(ByteArray(32) { 6 }, "AES") else null
        })
        val operation = PhoneControlRequest("11".repeat(16), 1, "77".repeat(16), source.receiver,
            source.target.controllerId, source.target.subjectId, phoneControlSendPayload(work.text), "98".repeat(16), 1, true, 3)
        assertEquals(PendingReservation.NEW, pendingActions.reserve(operation,
            PhoneSubmittedDraft(store.id(source), requireNotNull(store.revision(work, secret)))))
        val pending = pendingActions.pending()
        val originalEvidence = File(activity.noBackupFilesDir, "phone-action-pending-v1").readBytes().toList()
        val voice = PhoneVoiceStore(activity) { OfflineScreenFixture.wrapper }
        val voicePending = voice.begin(source, store.id(source), requireNotNull(store.revision(work, secret)))
        voicePending.recording.file.writeBytes(audio)
        val voiceOriginal = voice.finish(voicePending, 1_000, false)
        controller.close()
        drain()
        seedWrappedLocalKey(activity, "phone-draft-key-v1", true, secret, OfflineScreenFixture.wrapper, legacy = true)
        create()

        val warning = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(warning.isShowing)
        assertEquals(oldBytes, draftFile.readBytes().toList())
        warning.getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        assertEquals(oldBytes, draftFile.readBytes().toList())
        assertEquals(0, OfflineScreenFixture.resets)
        openSaved()
        val row = activity.savedRows("Voice").single()
        assertTrue(row.contentDescription.contains(voiceOriginal.id.take(8)))
        assertTrue(button(R.string.phone_voice_play).isShown)
        row.performClick()
        button(R.string.phone_voice_details).performClick()
        val details = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(requireNotNull(details.findViewById<TextView>(android.R.id.message)).text.toString().contains(voiceOriginal.id))
        details.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        drain()

        button(R.string.phone_local_data_retry).performClick()
        drain()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        drainRemovals()
        assertEquals(1, OfflineScreenFixture.resets)
        drain()
        assertFalse(draftFile.exists())
        assertTrue(contains(activity.getString(R.string.phone_draft_key_reset)))
        assertEquals(originalEvidence, File(activity.noBackupFilesDir, "phone-action-pending-v1").readBytes().toList())
        assertEquals(pending, pendingActions.pending())
        assertTrue(recording.audio.readBytes().contentEquals(audio))
        assertTrue(voiceOriginal.audio.readBytes().contentEquals(audio))
        assertEquals(source, voice.list().records.single().source)
        openCopy()
        assertTrue(contains("protected offline text"))
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        assertTrue(input.isEnabled)
        assertEquals("", input.text.toString())
    }

    @Test
    fun temporaryDraftFailureLeavesCopyReadableAndComposerVisibleButCannotOverwriteDraft() {
        val source = PhoneOfflineSource(OfflineScreenFixture.receiver, OfflineScreenFixture.target, "saved session", "agent", "project")
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        val store = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val draft = PhoneDraft(source, "kept after temporary failure", emptyList())
        assertEquals(PhoneDraftSave.SAVED, store.save(draft, key) { true })
        controller.close()
        drain()
        OfflineScreenFixture.temporaryDraftFailure = true
        create()
        openCopy()
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        assertTrue(input.isShown)
        assertFalse(input.isEnabled)
        assertTrue(contains(activity.getString(R.string.phone_draft_unavailable)))
        assertEquals(draft, store.list(key).drafts.single())
        OfflineScreenFixture.temporaryDraftFailure = false
        button(R.string.phone_local_data_retry).performClick()
        drain()
        assertTrue(input.isShown && input.isEnabled)
        assertEquals(draft.text, input.text.toString())
        assertTrue(contains(activity.getString(R.string.phone_offline_stale)))
    }

    @Test
    fun screenOffSealsQueuedAndNewerDraftEditsAndReopensTheSameCopy() {
        openCopy()
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        input.setText("saved before lock")
        drain()
        input.setText("queued edit")
        button(R.string.phone_draft_add_context).performClick()
        input.setText("latest typed edit")
        val local = requireNotNull(activity.composer.draftKey)
        val keyguard = shadowOf(activity.getSystemService(KeyguardManager::class.java))
        keyguard.setIsDeviceLocked(true)
        activity.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF).setPackage(activity.packageName))
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals("", input.text.toString())
        assertFalse(contains("protected offline text"))
        assertNull(activity.composer.draftKey)
        assertNull(activity.offline.offlineKey)
        assertNull(activity.offline.visibleOfflinePage)
        assertNull(local.key())
        drain()
        assertFalse(contains("latest typed edit"))
        val saved = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
            .list(SecretKeySpec(OfflineScreenFixture.material, "AES")).drafts.single()
        assertEquals("latest typed edit", saved.text)
        assertEquals(1, saved.context.size)

        controller.pause()
        keyguard.setIsDeviceLocked(false)
        controller.resume()
        drain()
        assertTrue(contains("protected offline text"))
        assertEquals("latest typed edit", input.text.toString())
        assertTrue(input.isShown && input.isEnabled)
    }

    @Test
    fun userPresentRestoresDetachedDraftAfterScreenOffWhileStillResumed() {
        openCopy()
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        input.setText("detached draft")
        drain()
        openSaved()
        views(activity.window.decorView).filterIsInstance<PhoneSavedRow>()
            .single { it.contentDescription?.toString().orEmpty().contains("saved session") }.performClick()
        input.setText("latest detached draft")
        // The screen-off event itself is a fence even if the device-state query lags it.
        activity.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF).setPackage(activity.packageName))
        drain()
        assertEquals("", input.text.toString())
        assertFalse(contains("latest detached draft"))
        activity.sendBroadcast(Intent(Intent.ACTION_USER_PRESENT).setPackage(activity.packageName))
        drain()
        assertEquals("latest detached draft", input.text.toString())
        assertTrue(input.isShown && input.isEnabled)
        assertTrue(contains(activity.getString(R.string.phone_next_draft_saved)))
    }

    @Test
    fun draftStaysEditableAcrossAppSwitchAndAfterTheOldDeadline() {
        openCopy()
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        input.setText("device protected draft")
        drain()
        controller.pause()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMinutes(6))
        controller.resume()
        drain()
        assertEquals("device protected draft", input.text.toString())
        assertTrue(input.isShown && input.isEnabled)
    }

    @Test
    fun unreadableDraftIsReportedAndKept() {
        val root = File(activity.filesDir, "phone-drafts-v1")
        val source = PhoneOfflineSource(OfflineScreenFixture.receiver, OfflineScreenFixture.target, "damaged", "agent", "project")
        val store = PhoneDraftStore(root)
        assertEquals(PhoneDraftSave.SAVED, store.save(PhoneDraft(source, "keep", emptyList()),
            SecretKeySpec(OfflineScreenFixture.material, "AES")) { true })
        val record = File(root, "${store.id(source)}.draft")
        record.writeBytes(byteArrayOf(1, 2, 3))
        controller.close()
        drain()
        create()
        openSaved()
        assertTrue(contains(activity.getString(R.string.phone_draft_damaged)))
        assertTrue(record.exists())
    }

    @Test
    fun longSelectedContextCanBeReviewedAndRemovedInPages() {
        val source = PhoneOfflineSource(OfflineScreenFixture.receiver, OfflineScreenFixture.target, "context source", "agent", "project")
        val selections = (1..9).map { number ->
            val page = PhoneControlReply.SessionPage(source.target.controllerId, source.target.subjectId, "33".repeat(16), 1, "ready",
                listOf(PhoneControlEntry.Message(number.toLong(), "assistant", "excerpt $number", false)), 0, true,
                PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false))
            PhoneDraftSelection(source, page)
        }
        val store = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        assertEquals(PhoneDraftSave.SAVED, store.save(PhoneDraft(source, "review", selections), key) { true })
        controller.close()
        drain()
        create()
        openSaved()
        views(activity.window.decorView).filterIsInstance<PhoneSavedRow>().single { it.contentDescription?.toString().orEmpty().contains("context source") }.performClick()
        assertTrue(contains("excerpt 1"))
        assertFalse(contains("excerpt 9"))
        button(R.string.phone_draft_context_next).performClick()
        assertTrue(contains("excerpt 9"))
        button(R.string.phone_draft_remove_context).performClick()
        drain()
        assertEquals(8, store.list(key).drafts.single().context.size)
        assertTrue(contains("excerpt 1"))
    }

    @Test
    fun phoneLockClearsACompletedSaveBeforeItsUiCallbackRuns() {
        openCopy()
        val input = views(activity.window.decorView).filterIsInstance<EditText>().single()
        input.setText("completed before phone lock")
        val pending = ReflectionHelpers.getField<java.util.concurrent.atomic.AtomicReference<PhoneDraft?>>(activity.composer, "pendingDraftSave")
        executor.runQueued()
        assertNotNull(pending.get())
        val record = File(activity.filesDir, "phone-drafts-v1").listFiles().orEmpty().single { it.name.endsWith(".draft") }
        val exactRevision = record.readBytes().toList()
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(false)
        shadowOf(Looper.getMainLooper()).idle()
        assertNull(pending.get())
        assertEquals("", input.text.toString())
        drain()
        assertEquals(exactRevision, record.readBytes().toList())
    }

}

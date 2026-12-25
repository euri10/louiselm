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
        executor = OfflineBackground()
        ReflectionHelpers.setField(activity, "networkExecutor", executor)
        controller.create()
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
        executor.runQueued()
        shadowOf(Looper.getMainLooper()).idle()
    }

    private fun drain() { repeat(5) { executor.runQueued(); shadowOf(Looper.getMainLooper()).idle() } }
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
        val rows = views(activity.conversation).filterIsInstance<Button>().filter { it.contentDescription?.toString().orEmpty().contains("Source ") }.toList()
        assertEquals(4, rows.size)
        assertTrue(rows.all { it.text == "Draft" })
        assertEquals(4, rows.map { it.parent }.distinct().size)
        val group = rows.single { it.contentDescription?.toString().orEmpty().contains("later name") }.parent as ViewGroup
        val details = views(group).filterIsInstance<TextView>().single { it.text.startsWith("Draft ·") }
        assertFalse(details.isShown)
        views(group).filterIsInstance<Button>().single { it.text == "Source details" }.performClick()
        assertTrue(details.isShown && details.isTextSelectable)
        assertEquals(rows.single { it.parent === group }.contentDescription, details.text.toString())
        val items = views(group).filterIsInstance<TextView>().map { it.text.toString() }.toList()
        assertTrue(items.any { it.contains("saved session") && it.contains("Saved:") })
        assertTrue(items.any { it.contains("earlier name") })
        assertTrue(items.any { it.contains(id.take(8)) })
        rows.single { it.contentDescription?.toString().orEmpty().contains(sources.last().target.subjectId) }.performClick()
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
        assertTrue(contains("Saved:"))
        assertFalse(contains(id.take(8)))
        activity.voiceStore = store
        button(R.string.phone_local_data_retry).performClick()
        drain()
        assertTrue(contains(id.take(8)))
        assertFalse(contains(activity.getString(R.string.phone_voice_load_failed)))
    }

    @Test
    fun savedKeepsUnknownReceiversSeparateAndDetailsBoundToEachRecording() {
        val missing = original.copy(receiver = "00".repeat(32))
        val ids = listOf(seedVoice(missing), seedVoice(missing))
        openSaved()
        val rows = views(activity.conversation).filterIsInstance<TextView>()
            .filter { it.text.startsWith("Recording ") }.map { it.parent as ViewGroup }.toList()
        assertEquals(2, rows.size)
        assertFalse(rows[0].parent === rows[1].parent)
        for (row in rows) {
            val label = views(row).filterIsInstance<TextView>().single { it.text.startsWith("Recording ") }
            val id = ids.single { label.text.contains(it.take(8)) }
            views(row).filterIsInstance<Button>().single { it.text == activity.getString(R.string.phone_voice_details) }.performClick()
            val details = ShadowAlertDialog.getLatestAlertDialog()
            assertTrue(requireNotNull(details.findViewById<TextView>(android.R.id.message)).text.contains(id))
            details.dismiss()
        }
    }

    @Test
    fun savedPagesRecordingsWithTheSameCopyAndRejectsRetiredRows() {
        repeat(51) { seedVoice(original) }
        openSaved()
        val stale = views(activity.conversation).filterIsInstance<Button>()
            .first { it.text == activity.getString(R.string.phone_voice_details) }
        assertEquals(50, views(activity.conversation).filterIsInstance<Button>()
            .count { it.text == activity.getString(R.string.phone_voice_play) })
        button(R.string.phone_voice_next).performClick()
        drain()
        stale.performClick()
        assertNull(ShadowAlertDialog.getLatestAlertDialog())
        val copy = views(activity.conversation).filterIsInstance<Button>().single { it.text.contains("Saved:") }
        val last = button(R.string.phone_voice_details)
        assertTrue(views(copy.parent as ViewGroup).any { it === last })
        button(R.string.phone_voice_first).performClick()
        drain()
        assertTrue(button(R.string.phone_voice_next).isShown)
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
        assertTrue(contains("Saved:"))
        assertTrue(contains(id.take(8)))
        assertTrue(contains(activity.getString(R.string.phone_draft_unavailable)))
        OfflineScreenFixture.temporaryDraftFailure = false
        button(R.string.phone_local_data_retry).performClick()
        drain()
        assertTrue(contains(id.take(8)))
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
        views(activity.window.decorView).filterIsInstance<Button>().single { it.text.contains("saved session") && it.text.contains("Saved:") }.performClick()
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
        views(activity.window.decorView).filterIsInstance<Button>().single { it.text.contains("saved session") && it.text.contains("Saved:") }.performClick()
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
        assertTrue(contains("Session state when saved: Waiting for permission"))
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
        assertFalse(contains("Session queue"))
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

    @Test
    fun offlineViewKeepsReplayRedactionAndUnsupportedHistoryLabels() {
        val source = PhoneOfflineSource(OfflineScreenFixture.receiver, OfflineScreenFixture.target, "saved session", "agent", "project")
        val store = PhoneOfflineStore(File(activity.filesDir, "phone-offline-v1"))
        val key = SecretKeySpec(OfflineScreenFixture.material, "AES")
        val page = PhoneControlReply.SessionPage(source.target.controllerId, source.target.subjectId, "33".repeat(16), 1, "ready",
            listOf(PhoneControlEntry.Message(1, "assistant", "shortened", true),
                PhoneControlEntry.Tool(2, "id", "tool", "completed", "result", false),
                PhoneControlEntry.Plan(3, "id", "plan text", false)), 0, false,
            PhoneHistorySource("unverified", "unavailable", "present", true, true))
        store.setPinned(source, false, key)
        assertEquals(PhoneOfflineSave.SAVED, store.save(source, sequenceOf(page), true, System.currentTimeMillis(),
            System.currentTimeMillis(), 1_000_000, key) { true })
        openCopy()
        for (label in listOf(R.string.phone_incomplete, R.string.phone_archive_unavailable, R.string.phone_replay_unverified,
            R.string.phone_redacted, R.string.phone_missing, R.string.phone_truncated)) {
            assertTrue(contains(activity.getString(label)))
        }
        assertFalse(contains("result"))
        fun tap(label: String) = views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.isShown && it.text.toString() == label }.performClick()
        tap("1 tool")
        tap("tool · Completed")
        assertTrue(contains("result"))
        assertTrue(contains("plan text"))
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
        drain()
        assertFalse(metadata.exists())
    }

    @Test
    fun offlineBudgetShowsASecureDialog() {
        openCopy()
        assertTrue(button(R.string.phone_offline_budget).isShown)
        button(R.string.phone_offline_budget).performClick()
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
        views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.contentDescription?.toString().orEmpty().contains("saved session") && it.contentDescription?.toString().orEmpty().contains("Source ") }.performClick()
        drain()
        assertEquals("offline private instruction", views(activity.window.decorView).filterIsInstance<EditText>().single().text.toString())
        assertFalse(views(activity.window.decorView).filterIsInstance<EditText>().single().isSaveEnabled)
        assertTrue(contains("protected offline text"))
        assertTrue(contains(activity.getString(R.string.phone_draft_detached)))
        button(R.string.phone_draft_discard).performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_NEGATIVE).performClick()
        assertTrue(contains("offline private instruction"))
        button(R.string.phone_draft_discard).performClick()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        drain()
        assertFalse(contains("offline private instruction"))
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
        assertTrue(contains(voiceOriginal.id.take(8)))
        assertTrue(button(R.string.phone_voice_play).isShown)
        button(R.string.phone_voice_details).performClick()
        val details = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(requireNotNull(details.findViewById<TextView>(android.R.id.message)).text.toString().contains(voiceOriginal.id))
        details.getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        drain()

        button(R.string.phone_local_data_retry).performClick()
        drain()
        ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
        drain()
        assertEquals(1, OfflineScreenFixture.resets)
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
        views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.contentDescription?.toString().orEmpty().contains("saved session") && it.contentDescription?.toString().orEmpty().contains("Source ") }.performClick()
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
        assertTrue(contains(activity.getString(R.string.phone_draft_detached)))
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
        views(activity.window.decorView).filterIsInstance<Button>().single { it.contentDescription?.toString().orEmpty().contains("context source") }.performClick()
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

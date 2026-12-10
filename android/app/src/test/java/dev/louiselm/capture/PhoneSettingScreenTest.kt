package dev.louiselm.capture

import android.app.KeyguardManager
import android.content.DialogInterface
import android.content.Intent
import android.os.CancellationSignal
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.TextView
import java.security.Signature
import java.time.Duration
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.ExecutorService
import java.util.concurrent.FutureTask
import javax.crypto.spec.SecretKeySpec
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.android.util.concurrent.PausedExecutorService
import org.robolectric.android.controller.ActivityController
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.annotation.LooperMode
import org.robolectric.shadows.ShadowAlertDialog
import org.robolectric.util.ReflectionHelpers

private object SettingScreenState {
    val grant = PhoneControlGrant("11".repeat(16), 1, "aa".repeat(32), "22".repeat(32), "33".repeat(32), TEST_PHONE_READ_KEY_HASH)
    val target = PhoneControlTarget("44".repeat(16), "55".repeat(16))
    val other = PhoneControlTarget(target.controllerId, "56".repeat(16))
    val run = PhoneRunSummary("11111111-1111-4111-8111-111111111111", 3, PhoneRunState.ACTIVE)
    @Volatile var revision = 7L
    @Volatile var model = "A"
    @Volatile var state = PhoneActionState.ACCEPTED
    @Volatile var readsOnMain = false
    @Volatile var writesOnMain = false
    @Volatile var submitted: Pair<Int, Int>? = null
    @Volatile var turnId: String? = null
    val sessionReads = CopyOnWriteArrayList<Pair<PhoneControlTarget, Boolean>>()
    val historyOperations = CopyOnWriteArrayList<String>()
    @Volatile var historyReads = 0
}

@Implements(PairingStore::class, isInAndroidSdk = false)
class SettingScreenPairing {
    @Implementation fun binding(): String = "settings-fixture"
    @Implementation(methodName = "load") internal fun load() =
        PairingConfig("https://example.invalid", SettingScreenState.grant.receiverIdentity, "device", "credential")
}

@Implements(PhoneControlAuthenticator::class, isInAndroidSdk = false)
class SettingScreenAuthenticator {
    @Implementation fun start(signing: Signature, success: (Signature?) -> Unit, error: (Boolean) -> Unit): CancellationSignal {
        success(signing)
        return CancellationSignal()
    }
}

@Implements(PhoneControlClient::class, isInAndroidSdk = false)
class SettingScreenClient {
    @Implementation(methodName = "status") internal fun status(): PhoneControlResult<PhoneControlStatus> =
        PhoneControlResult.Value(PhoneControlStatus.Granted(SettingScreenState.grant))

    @Implementation(methodName = "openRead")
    internal fun openRead(maySend: () -> Boolean): PhoneControlResult<PhoneControlPeriod> =
        if (!maySend()) PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        else PhoneControlResult.Value(PhoneControlPeriod(SettingScreenState.grant, "67".repeat(16),
            phoneControlWorkingKey().private, android.os.SystemClock.elapsedRealtime(), false, readOnly = true))

    @Implementation(methodName = "prepareUnlock") internal fun prepareUnlock(maySend: () -> Boolean): PhoneControlResult<PreparedPhoneControlUnlock> {
        if (!maySend()) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val grant = SettingScreenState.grant
        val key = phoneControlWorkingKey()
        val proof = PhoneControlProof(grant.grantId, 1, grant.keyHash, grant.receiverIdentity, "66".repeat(16),
            "77".repeat(32), phoneControlHex(phoneControlPublicKey(key.public)))
        return PhoneControlResult.Value(PreparedPhoneControlUnlock(grant, proof, key,
            Signature.getInstance("SHA256withECDSA").apply { initSign(key.private) }))
    }

    @Implementation(methodName = "finishUnlock") internal fun finishUnlock(prepared: PreparedPhoneControlUnlock,
        signature: ByteArray, startedAtMs: Long, maySend: () -> Boolean): PhoneControlResult<PhoneControlPeriod> {
        if (!maySend()) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val key = prepared.takeWorkingKey() ?: return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        return PhoneControlResult.Value(PhoneControlPeriod(prepared.grant, "88".repeat(16), key, startedAtMs, true))
    }

    @Implementation(methodName = "readSession") internal fun readSession(period: PhoneControlPeriod,
        target: PhoneControlTarget, now: Long, before: Long, limit: Int, expectedRevision: Long,
        interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.SessionPage> {
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        SettingScreenState.sessionReads.add(target to interaction)
        return PhoneControlResult.Value(PhoneControlReply.SessionPage(target.controllerId, target.subjectId, "99".repeat(16),
            if (target == SettingScreenState.other) 1 else SettingScreenState.revision,
            if (SettingScreenState.turnId == null) "ready" else "running", emptyList(), 0, true,
            PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false),
            settings = PhoneSessionSettings(if (target == SettingScreenState.other) "Other" else SettingScreenState.model, "", ""),
            stopTurnId = SettingScreenState.turnId))
    }

    @Implementation(methodName = "listControllers") internal fun listControllers(period: PhoneControlPeriod, now: Long,
        after: String?, limit: Int, interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.ControllerList> =
        PhoneControlResult.Value(PhoneControlReply.ControllerList("01".repeat(16), listOf(SettingScreenState.target.controllerId), ""))

    @Implementation(methodName = "listSessions") internal fun listSessions(period: PhoneControlPeriod, now: Long,
        controller: String, after: String?, limit: Int, interaction: Boolean,
        maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.SessionList> =
        PhoneControlResult.Value(PhoneControlReply.SessionList(controller, "01".repeat(16),
            listOf(PhoneControlSessionSummary(SettingScreenState.other.subjectId, "Other Session", "mock", "project", "ready", false)), ""))

    @Implementation(methodName = "listRuns") internal fun listRuns(period: PhoneControlPeriod, now: Long,
        after: String?, interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.RunPage> =
        PhoneControlResult.Value(PhoneControlReply.RunPage("01".repeat(16), listOf(SettingScreenState.run), ""))

    @Implementation(methodName = "readRun") internal fun readRun(period: PhoneControlPeriod, runId: String,
        expectedRevision: Long, now: Long, interaction: Boolean,
        maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.RunDetail> =
        PhoneControlResult.Value(PhoneControlReply.RunDetail("01".repeat(16),
            PhoneRunView(SettingScreenState.run, true, PhoneRunLoad.UNSUPPORTED, PhoneRunWork(5, 2, 1, 2), 1, 0, false, false, 0)))

    @Implementation(methodName = "readRunLive") internal fun readRunLive(period: PhoneControlPeriod, runId: String,
        expectedRevision: Long, now: Long, interaction: Boolean,
        maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.RunLive> =
        PhoneControlResult.Value(PhoneControlReply.RunLive("01".repeat(16), runId, expectedRevision,
            PhoneRunController.CONNECTED, PhoneRunLiveView(SettingScreenState.target.controllerId, "bb".repeat(16),
                PhoneRunOwnerStatus.ACTIVE, PhoneRunPhase.WORKING, 1, 2, "b-1",
                listOf(PhoneRunLiveSession(SettingScreenState.target.subjectId, "mock", "ready")), false)))

    @Implementation(methodName = "readRunSession") internal fun readRunSession(period: PhoneControlPeriod,
        target: PhoneRunSessionTarget, now: Long, before: Long, limit: Int, expectedRevision: Long,
        interaction: Boolean, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.SessionPage> =
        readSession(period, target.session, now, before, limit, expectedRevision, interaction, maySend)

    @Implementation(methodName = "readSettings") internal fun readSettings(period: PhoneControlPeriod,
        target: PhoneControlTarget, revision: Long, now: Long, maySend: () -> Boolean): PhoneControlResult<PhoneControlReply.SessionSettings> {
        SettingScreenState.readsOnMain = Looper.myLooper() == Looper.getMainLooper()
        if (!maySend() || !period.isActive(now) || revision != SettingScreenState.revision) return PhoneControlResult.Failure(PhoneControlOutcome.STALE_SUBJECT)
        return PhoneControlResult.Value(PhoneControlReply.SessionSettings(target.controllerId, target.subjectId, "99".repeat(16), revision,
            listOf(PhoneSettingChoice("model", "Model", listOf("A", "B"), 1)),
            SettingScreenState.turnId?.let { PhoneTurnSettings(it, PhoneSessionSettings("A", "High", "Full access")) }))
    }

    @Implementation(methodName = "changeSetting") internal fun changeSetting(period: PhoneControlPeriod,
        target: PhoneControlTarget, revision: Long, option: Int, choice: Int, store: PendingPhoneActionStore,
        now: Long, maySend: () -> Boolean): PhoneControlResult<PhoneActionAttempt> {
        SettingScreenState.writesOnMain = Looper.myLooper() == Looper.getMainLooper()
        if (!maySend() || !period.isActive(now)) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        val request = PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
            period.grant.receiverIdentity, target.controllerId, target.subjectId, phoneControlSettingPayload(option, choice),
            "ab".repeat(16), revision, true, 13)
        store.reserve(request)
        val pending = store.pending().single { it.operationId == request.operationId }
        SettingScreenState.submitted = option to choice
        return PhoneControlResult.Value(PhoneActionAttempt(pending, null, record(pending)))
    }

    @Implementation(methodName = "readActionHistory") internal fun readActionHistory(period: PhoneControlPeriod,
        pending: PendingPhoneAction, now: Long, maySend: () -> Boolean): PhoneControlResult<PhoneActionRecord> {
        SettingScreenState.historyReads++
        SettingScreenState.historyOperations.add(pending.operationId)
        return if (maySend() && period.isActive(now)) PhoneControlResult.Value(record(pending))
        else PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
    }

    private fun record(pending: PendingPhoneAction): PhoneActionRecord {
        val state = if (pending.action == 13) SettingScreenState.state else PhoneActionState.COMPLETED
        val completed = state == PhoneActionState.COMPLETED
        return PhoneActionRecord(pending.operationId, pending.receiverIdentity, pending.controllerId, pending.subjectId,
            pending.action, pending.payloadHash, pending.grantId, pending.grantRevision, pending.periodId, pending.expectedRevision, 1, 2,
            state, "cd".repeat(32), "cd".repeat(32), "", if (completed) "cd".repeat(32) else "")
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], shadows = [SettingScreenPairing::class, SettingScreenClient::class, SettingScreenAuthenticator::class],
    instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneSettingScreenTest {
    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(views(view.getChildAt(index)))
    }

    private fun settingChoice(
        run: (PhoneControlActivity, ActivityController<PhoneControlActivity>, PausedExecutorService, () -> Unit) -> Unit,
    ) {
        SettingScreenState.revision = 7
        SettingScreenState.model = "A"
        SettingScreenState.state = PhoneActionState.ACCEPTED
        SettingScreenState.submitted = null
        SettingScreenState.turnId = null
        SettingScreenState.sessionReads.clear()
        SettingScreenState.historyOperations.clear()
        SettingScreenState.historyReads = 0
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions("${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        val intent = Intent(app, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, SettingScreenState.target.controllerId)
            .putExtra(PhoneControlActivity.SUBJECT_ID, SettingScreenState.target.subjectId)
        val screen = Robolectric.buildActivity(PhoneControlActivity::class.java, intent)
        val activity = screen.get()
        ReflectionHelpers.getField<ExecutorService>(activity, "networkExecutor").shutdown()
        val executor = PausedExecutorService()
        ReflectionHelpers.setField(activity, "networkExecutor", executor)
        val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val store = PendingPhoneActionStore(app, key = { create -> if (create) initialized = true; if (initialized) key else null })
        fun drain() = repeat(8) {
            val thread = Thread { executor.runAll() }
            thread.start()
            thread.join()
            shadowOf(Looper.getMainLooper()).idle()
        }
        fun button(id: Int) = views(activity.window.decorView).filterIsInstance<Button>()
            .single { it.isShown && it.text.toString() == activity.getString(id) }
        try {
            screen.setup()
            ReflectionHelpers.setField(activity, "pendingActionsStore", store)
            drain()

            drain()
            button(R.string.phone_setting_change).performClick()
            drain()
            val options = ShadowAlertDialog.getLatestAlertDialog().listView
            options.performItemClick(options.getChildAt(0), 0, options.getItemIdAtPosition(0))
            val choices = ShadowAlertDialog.getLatestAlertDialog().listView
            choices.performItemClick(choices.getChildAt(1), 1, choices.getItemIdAtPosition(1))
            run(activity, screen, executor, ::drain)
        } finally {
            if (!activity.isDestroyed) screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
        }
    }

    private fun text(activity: PhoneControlActivity) = views(activity.window.decorView).filterIsInstance<TextView>()
        .filter { it.isShown }.joinToString("\n") { it.text.toString() }

    @Test
    fun confirmedSettingAppearsWithoutTheFiveSecondRefresh() {
        settingChoice { activity, _, _, drain ->
            ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
            drain()
            assertFalse(text(activity).contains("Model: B"))
            assertTrue(text(activity).contains(activity.getString(R.string.phone_setting_pending)))
            val period = ReflectionHelpers.getField<PhoneControlPeriod>(activity.authority, "period")
            val idleDeadline = SystemClock.elapsedRealtime() + period.remainingMs(SystemClock.elapsedRealtime())
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(444))
            SettingScreenState.model = "B"
            SettingScreenState.revision = 8
            SettingScreenState.state = PhoneActionState.COMPLETED
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(556))
            drain()
            assertTrue("confirmed value should appear within one second of Apply", text(activity).contains("Model: B"))
            assertTrue(text(activity).contains(activity.getString(R.string.phone_setting_confirmed)))
            assertFalse(SettingScreenState.sessionReads.last().second)
            assertEquals(idleDeadline, SystemClock.elapsedRealtime() + period.remainingMs(SystemClock.elapsedRealtime()))
        }
    }

    @Test
    fun alreadyCompletedReplyRefreshesImmediately() {
        settingChoice { activity, _, _, drain ->
            SettingScreenState.model = "B"
            SettingScreenState.revision = 8
            SettingScreenState.state = PhoneActionState.COMPLETED
            ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
            drain()
            assertTrue(text(activity).contains("Model: B"))
            assertTrue(text(activity).contains(activity.getString(R.string.phone_setting_confirmed)))
            assertEquals(SettingScreenState.target to false, SettingScreenState.sessionReads.last())
        }
    }

    @Test
    fun retainedActionHistoryDoesNotDelayCurrentSettingConfirmation() {
        settingChoice { activity, _, _, drain ->
            val store = ReflectionHelpers.getField<PendingPhoneActionStore>(activity, "pendingActionsStore")
            val period = ReflectionHelpers.getField<PhoneControlPeriod>(activity.authority, "period")
            val seed = FutureTask {
                repeat(16) { index ->
                    store.reserve(PhoneControlRequest(period.grant.grantId, period.grant.revision, period.periodId,
                        period.grant.receiverIdentity, SettingScreenState.other.controllerId, SettingScreenState.other.subjectId,
                        phoneControlSendPayload("previous"), (index + 1).toString(16).padStart(32, '0'), 1, true, 3))
                }
            }
            Thread(seed).start()
            seed.get()
            ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
            drain()
            assertTrue(text(activity).contains(activity.getString(R.string.phone_setting_pending)))
            assertTrue(SettingScreenState.historyOperations.take(4).contains("ab".repeat(16)))
            assertEquals(3, SettingScreenState.historyOperations.take(4).count { it != "ab".repeat(16) })
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(444))
            SettingScreenState.model = "B"
            SettingScreenState.revision = 8
            SettingScreenState.state = PhoneActionState.COMPLETED
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(556))
            drain()
            assertTrue("older retained actions must not delay the current setting", text(activity).contains("Model: B"))
            assertTrue(SettingScreenState.historyOperations.filter { it != "ab".repeat(16) }.distinct().size >= 6)
        }
    }

    @Test
    fun lateConfirmationDoesNotRefreshAnotherSession() {
        settingChoice { activity, _, executor, drain ->
            ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
            drain()
            SettingScreenState.model = "B"
            SettingScreenState.revision = 8
            SettingScreenState.state = PhoneActionState.COMPLETED
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(500))
            val thread = Thread { executor.runAll() }
            thread.start()
            thread.join()
            views(activity.window.decorView).filterIsInstance<Button>()
                .single { it.isShown && it.text.toString() == activity.getString(R.string.phone_sessions) }.performClick()
            drain()
            views(activity.window.decorView).filterIsInstance<Button>()
                .single { it.isShown && it.text.toString().contains("Other Session") }.performClick()
            drain()
            assertTrue(text(activity).contains("Model: Other"))
            val reads = SettingScreenState.sessionReads.count { it.first == SettingScreenState.other }
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(1))
            drain()
            assertEquals(reads, SettingScreenState.sessionReads.count { it.first == SettingScreenState.other })
            assertFalse(text(activity).contains("Model: B"))
        }
    }

    @Test
    fun linkedViewAlsoWaitsForDurableConfirmation() {
        settingChoice { activity, _, _, drain ->
            ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
            drain()
            SettingScreenState.model = "B"
            SettingScreenState.revision = 8
            fun button(id: Int) = views(activity.window.decorView).filterIsInstance<Button>()
                .single { it.text.toString() == activity.getString(id) }
            if (!button(R.string.phone_runs).isShown) button(R.string.phone_tools_more).performClick()
            button(R.string.phone_runs).performClick()
            drain()
            views(activity.window.decorView).filterIsInstance<Button>()
                .single { it.isShown && it.text.toString().contains(SettingScreenState.run.runId) }.performClick()
            drain()
            views(activity.window.decorView).filterIsInstance<Button>()
                .single { it.isShown && it.text.toString().contains("Open linked Session") }.performClick()
            drain()
            assertFalse("an accepted setting is not yet durable", text(activity).contains("Model: B"))
            SettingScreenState.state = PhoneActionState.COMPLETED
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(500))
            drain()
            assertTrue(text(activity).contains("Model: B"))
        }
    }

    @Test
    fun completedReplyAfterDestructionDoesNotRefresh() {
        settingChoice { _, screen, executor, _ ->
            SettingScreenState.model = "B"
            SettingScreenState.revision = 8
            SettingScreenState.state = PhoneActionState.COMPLETED
            val reads = SettingScreenState.sessionReads.size
            ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
            val thread = Thread { executor.runAll() }
            thread.start()
            thread.join()
            screen.pause().stop().destroy()
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(1))
            assertEquals(reads, SettingScreenState.sessionReads.size)
            assertTrue(executor.isShutdown)
        }
    }

    @Test
    fun explicitChoiceStaysPendingUntilTheOriginalAcknowledgement() {
        SettingScreenState.revision = 7
        SettingScreenState.model = "A"
        SettingScreenState.state = PhoneActionState.ACCEPTED
        SettingScreenState.submitted = null
        SettingScreenState.turnId = null
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions("${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        val intent = Intent(app, PhoneControlActivity::class.java)
            .putExtra(PhoneControlActivity.CONTROLLER_ID, SettingScreenState.target.controllerId)
            .putExtra(PhoneControlActivity.SUBJECT_ID, SettingScreenState.target.subjectId)
        val screen = Robolectric.buildActivity(PhoneControlActivity::class.java, intent)
        val activity = screen.get()
        ReflectionHelpers.getField<ExecutorService>(activity, "networkExecutor").shutdown()
        val executor = PausedExecutorService()
        ReflectionHelpers.setField(activity, "networkExecutor", executor)
        val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val store = PendingPhoneActionStore(app, key = { create -> if (create) initialized = true; if (initialized) key else null })
        screen.setup()
        ReflectionHelpers.setField(activity, "pendingActionsStore", store)
        fun drain() {
            val thread = Thread { executor.runAll() }
            thread.start()
            thread.join()
            shadowOf(Looper.getMainLooper()).idle()
        }
        fun button(id: Int) = views(activity.window.decorView).filterIsInstance<Button>().single { it.text.toString() == activity.getString(id) }
        fun visible(id: Int) = views(activity.window.decorView).filterIsInstance<TextView>().any { it.isShown && it.text.toString() == activity.getString(id) }
        try {
            repeat(3) { drain() }

            repeat(10) { drain() }
            val change = button(R.string.phone_setting_change)
            assertTrue(change.isEnabled)
            change.performClick()
            repeat(3) { drain() }
            val options = ShadowAlertDialog.getLatestAlertDialog().listView
            options.performItemClick(options.getChildAt(0), 0, options.getItemIdAtPosition(0))
            val choices = ShadowAlertDialog.getLatestAlertDialog().listView
            choices.performItemClick(choices.getChildAt(1), 1, choices.getItemIdAtPosition(1))
            ShadowAlertDialog.getLatestAlertDialog().getButton(DialogInterface.BUTTON_POSITIVE).performClick()
            repeat(6) { drain() }
            assertEquals(1 to 2, SettingScreenState.submitted)
            assertFalse(SettingScreenState.readsOnMain)
            assertFalse(SettingScreenState.writesOnMain)
            assertTrue(visible(R.string.phone_setting_pending))
            assertFalse(button(R.string.phone_setting_change).isEnabled)
            // The Agent may publish options before their observation is durably recorded.
            SettingScreenState.model = "B"
            SettingScreenState.revision = 8
            button(R.string.phone_refresh).performClick()
            repeat(8) { drain() }
            assertTrue(visible(R.string.phone_setting_pending))
            assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.isShown && it.text.toString() == "Model: B" })
            SettingScreenState.state = PhoneActionState.UNKNOWN
            button(R.string.phone_refresh).performClick()
            repeat(8) { drain() }
            assertTrue(visible(R.string.phone_setting_unknown))
            assertFalse(views(activity.window.decorView).filterIsInstance<TextView>().any { it.isShown && it.text.toString() == "Model: B" })
            val historyReads = SettingScreenState.historyReads
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(2))
            repeat(8) { drain() }
            assertEquals(historyReads, SettingScreenState.historyReads)
            SettingScreenState.model = "A"
            SettingScreenState.revision = 9
            SettingScreenState.state = PhoneActionState.REJECTED
            button(R.string.phone_refresh).performClick()
            repeat(8) { drain() }
            assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any {
                it.isShown && it.text.toString() == "The setting request was refused. Check action history."
            })
            assertFalse(button(R.string.phone_setting_change).isEnabled)
            SettingScreenState.model = "B"
            SettingScreenState.revision = 10
            SettingScreenState.state = PhoneActionState.COMPLETED
            button(R.string.phone_refresh).performClick()
            repeat(8) { drain() }
            assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.isShown && it.text.toString() == "Model: B" })
            assertTrue(visible(R.string.phone_setting_confirmed))
            SettingScreenState.turnId = "ac".repeat(16)
            SettingScreenState.revision = 11
            button(R.string.phone_refresh).performClick()
            repeat(8) { drain() }
            views(activity.window.decorView).filterIsInstance<Button>().single { it.text.toString() == "View last turn settings" }.performClick()
            repeat(3) { drain() }
            val message = ShadowAlertDialog.getLatestAlertDialog().findViewById<TextView>(android.R.id.message).text.toString()
            assertTrue(message.contains("Model: A"))
            assertTrue(message.contains("Reasoning effort: High"))
            assertFalse(message.contains("Model: B"))
        } finally {
            screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
        }
    }
}

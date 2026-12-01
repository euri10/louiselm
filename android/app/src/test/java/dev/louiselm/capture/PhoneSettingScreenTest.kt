package dev.louiselm.capture

import android.app.KeyguardManager
import android.content.DialogInterface
import android.content.Intent
import android.os.CancellationSignal
import android.os.Looper
import android.os.PowerManager
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.TextView
import java.security.Signature
import java.util.concurrent.ExecutorService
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
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.annotation.LooperMode
import org.robolectric.shadows.ShadowAlertDialog
import org.robolectric.util.ReflectionHelpers

private object SettingScreenState {
    val grant = PhoneControlGrant("11".repeat(16), 1, "aa".repeat(32), "22".repeat(32), "33".repeat(32))
    val target = PhoneControlTarget("44".repeat(16), "55".repeat(16))
    @Volatile var revision = 7L
    @Volatile var model = "A"
    @Volatile var state = PhoneActionState.ACCEPTED
    @Volatile var readsOnMain = false
    @Volatile var writesOnMain = false
    @Volatile var submitted: Pair<Int, Int>? = null
    @Volatile var turnId: String? = null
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
        return PhoneControlResult.Value(PhoneControlReply.SessionPage(target.controllerId, target.subjectId, "99".repeat(16),
            SettingScreenState.revision, if (SettingScreenState.turnId == null) "ready" else "running", emptyList(), 0, true,
            PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false),
            settings = PhoneSessionSettings(SettingScreenState.model, "", ""), stopTurnId = SettingScreenState.turnId))
    }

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
        val pending = store.pending().single()
        SettingScreenState.submitted = option to choice
        return PhoneControlResult.Value(PhoneActionAttempt(pending, null, record(pending)))
    }

    @Implementation(methodName = "readActionHistory") internal fun readActionHistory(period: PhoneControlPeriod,
        pending: PendingPhoneAction, now: Long, maySend: () -> Boolean): PhoneControlResult<PhoneActionRecord> =
        if (maySend() && period.isActive(now)) PhoneControlResult.Value(record(pending))
        else PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)

    private fun record(pending: PendingPhoneAction): PhoneActionRecord {
        val completed = SettingScreenState.state == PhoneActionState.COMPLETED
        return PhoneActionRecord(pending.operationId, pending.receiverIdentity, pending.controllerId, pending.subjectId,
            pending.action, pending.payloadHash, pending.grantId, pending.grantRevision, pending.expectedRevision, 1, 2,
            SettingScreenState.state, "cd".repeat(32), "cd".repeat(32), "", if (completed) "cd".repeat(32) else "")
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
            button(R.string.phone_unlock).performClick()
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
            SettingScreenState.state = PhoneActionState.REJECTED
            button(R.string.phone_refresh).performClick()
            repeat(8) { drain() }
            assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any {
                it.isShown && it.text.toString() == "The setting request was refused. Check action history."
            })
            assertFalse(button(R.string.phone_setting_change).isEnabled)
            SettingScreenState.model = "B"
            SettingScreenState.revision = 8
            SettingScreenState.state = PhoneActionState.COMPLETED
            button(R.string.phone_refresh).performClick()
            repeat(8) { drain() }
            assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any { it.isShown && it.text.toString() == "Model: B" })
            assertTrue(visible(R.string.phone_setting_confirmed))
            SettingScreenState.turnId = "ac".repeat(16)
            SettingScreenState.revision = 9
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

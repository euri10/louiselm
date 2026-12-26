package dev.louiselm.capture

import android.os.Looper
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.TextView
import java.security.MessageDigest
import java.util.concurrent.ExecutorService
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
import org.robolectric.annotation.LooperMode
import org.robolectric.util.ReflectionHelpers

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneCreateScreenTest {
    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(views(view.getChildAt(index)))
    }

    @Test
    fun anUnresolvedChoiceCannotBeResubmittedAndAnAcceptedSessionCanBeOpened() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions("${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        val screen = Robolectric.buildActivity(PhoneControlActivity::class.java)
        val activity = screen.get()
        ReflectionHelpers.getField<ExecutorService>(activity, "networkExecutor").shutdown()
        val executor = PausedExecutorService()
        ReflectionHelpers.setField(activity, "networkExecutor", executor)
        screen.setup()
        executor.runAll()
        shadowOf(Looper.getMainLooper()).idle()
        try {
            val controller = "11".repeat(16)
            val project = PhoneSelectionProject("22".repeat(16), "/approved/project")
            val grant = PhoneControlGrant("33".repeat(16), 1, "44".repeat(32), "55".repeat(32), "66".repeat(32), TEST_PHONE_READ_KEY_HASH)
            val period = PhoneControlPeriod(grant, "77".repeat(16), phoneControlWorkingKey().private,
                SystemClock.elapsedRealtime(), sendSupported = true)
            val hash = phoneControlHex(MessageDigest.getInstance("SHA-256").digest(phoneControlCreatePayload(project.id, "mock")))
            val pending = PendingPhoneAction("88".repeat(16), grant.receiverIdentity, controller, "99".repeat(16),
                51, hash, grant.grantId, 1, period.periodId, 0)
            ReflectionHelpers.setField(activity, "foreground", true)
            ReflectionHelpers.setField(activity.sessionSelection, "showingSelection", true)
            ReflectionHelpers.setField(activity.sessionSelection, "selectionController", controller)
            ReflectionHelpers.setField(activity.authority, "period", period)
            ReflectionHelpers.setField(activity.reconciliation, "pendingActions", listOf(pending))
            ReflectionHelpers.setField(activity.reconciliation, "reconciliationLoaded", true)
            ReflectionHelpers.setField(activity.reconciliation, "answerStorageAvailable", true)
            val page = PhoneControlReply.SelectionList(controller, "aa".repeat(16), listOf("mock"), listOf(project), "", true)
            fun display() = activity.sessionSelection.displaySelection(page)
            fun button(text: String) = views(activity.window.decorView).filterIsInstance<Button>()
                .single { it.text.toString() == text }
            fun notice(id: Int) = views(activity.window.decorView).filterIsInstance<TextView>()
                .any { it.isShown && it.text.toString() == activity.getString(id) }
            display()
            assertTrue(activity.sheetVisible)
            assertTrue(notice(R.string.phone_selection_create_pending))
            assertTrue(views(activity.window.decorView).any { it.contentDescription == "Project. project. ${project.path}" })
            assertTrue(views(activity.window.decorView).any { it.contentDescription == "Agent. mock" })
            assertFalse(button(activity.getString(R.string.phone_selection_create)).isEnabled)
            val record = PhoneActionRecord(pending.operationId, pending.receiverIdentity, controller, pending.subjectId,
                51, hash, grant.grantId, 1, pending.periodId, 0, 1, 2, PhoneActionState.ACCEPTED, "bb".repeat(32),
                "bb".repeat(32), "", "")
            val evidence = ReflectionHelpers.getField<MutableMap<String, PhoneActionRecord>>(
                activity.reconciliation, "actionEvidence")
            evidence[pending.operationId] = record.copy(state = PhoneActionState.REJECTED)
            display()
            assertTrue(activity.sheetVisible)
            assertTrue(notice(R.string.phone_selection_create_failed))
            assertFalse(notice(R.string.phone_selection_open_created))
            evidence[pending.operationId] = record
            display()
            assertTrue(activity.sheetVisible)
            assertFalse(notice(R.string.phone_selection_create_failed))
            assertTrue(notice(R.string.phone_selection_open_created))
            assertTrue(button(activity.getString(R.string.phone_selection_create)).isEnabled)
            assertTrue(button(activity.getString(R.string.phone_selection_open_created)).isEnabled)
        } finally {
            screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
        }
    }
}

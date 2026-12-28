package dev.louiselm.capture

import android.Manifest
import android.annotation.SuppressLint
import android.os.Build
import androidx.work.Configuration
import androidx.work.Data
import androidx.work.ListenableWorker
import androidx.work.WorkerParameters
import androidx.work.impl.utils.taskexecutor.WorkManagerTaskExecutor
import androidx.work.workDataOf
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.util.UUID
import java.util.concurrent.Executor
import kotlin.coroutines.EmptyCoroutineContext

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30, 34, 37])
class ReceiverNetworkTest {
    @Test
    @Config(sdk = [37])
    fun backgroundUploadReportsMissingPermissionBeforeReadingPairing() {
        val application = RuntimeEnvironment.getApplication()
        assertEquals(
            ListenableWorker.Result.failure(workDataOf("error" to application.getString(R.string.local_network_denied))),
            UploadWorker(application, uploadParameters()).doWork(),
        )
    }

    @Test
    fun receiverChecksFollowCurrentPermissionIncludingRevocation() {
        val application = RuntimeEnvironment.getApplication()
        if (Build.VERSION.SDK_INT < 37) {
            assertTrue(hasReceiverNetworkAccess(application))
            requireReceiverNetworkAccess(application)
            return
        }
        assertFalse(hasReceiverNetworkAccess(application))
        assertThrows(SecurityException::class.java) { requireReceiverNetworkAccess(application) }
        shadowOf(application).grantPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        assertTrue(hasReceiverNetworkAccess(application))
        requireReceiverNetworkAccess(application)
        shadowOf(application).denyPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        assertFalse(hasReceiverNetworkAccess(application))
        assertThrows(SecurityException::class.java) { requireReceiverNetworkAccess(application) }
    }
}

@SuppressLint("RestrictedApi") // Construct real Worker parameters without a scheduler or receiver.
internal fun uploadParameters(input: Data = Data.EMPTY, attempts: Int = 0): WorkerParameters {
    val executor = Executor { it.run() }
    return WorkerParameters(
        UUID.randomUUID(), input, emptyList(), WorkerParameters.RuntimeExtras(), attempts, 0,
        executor, EmptyCoroutineContext, WorkManagerTaskExecutor(executor),
        Configuration.Builder().build().workerFactory,
        { _, _, _ -> throw AssertionError("Upload worker must not publish progress") },
        { _, _, _ -> throw AssertionError("Upload worker must not start foreground work") },
    )
}

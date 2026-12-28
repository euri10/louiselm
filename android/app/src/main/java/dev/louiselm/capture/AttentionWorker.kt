package dev.louiselm.capture

import android.content.Context
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.Data
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import com.google.android.gms.tasks.Tasks
import com.google.firebase.installations.FirebaseInstallations
import com.google.firebase.messaging.FirebaseMessaging
import org.json.JSONException
import java.io.IOException
import java.util.concurrent.ExecutionException
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

/** Durable, network-constrained installation registration and opaque wake lookup. */
class AttentionWorker(context: Context, parameters: WorkerParameters) : Worker(context, parameters) {
    override fun doWork(): Result {
        val expected = inputData.getString(OWNER) ?: return Result.failure()
        val state = AttentionState(applicationContext)
        try {
            if (state.owner() != expected || isStopped) return Result.success()
            if (!hasReceiverNetworkAccess(applicationContext)) return Result.failure()
            val pairing = PairingStore(applicationContext).load() ?: return Result.success()
            val settings = when (val reply = PinnedHttps.firebaseSettings(pairing, applicationContext.packageName)) {
                is FirebaseReply.Settings -> reply.settings
                FirebaseReply.Missing -> {
                    if (state.unconfigured(expected) && activeFirebase(applicationContext) != null) {
                        FirebaseMessaging.getInstance().isAutoInitEnabled = false
                    }
                    return Result.success() // Opening the app or tapping Try again asks the laptop again.
                }
                is FirebaseReply.Failed -> return when (reply.attempt) {
                    is UploadAttempt.OperatorAction -> Result.failure()
                    else -> Result.retry()
                }
            }
            val outcome = syncAttention(state, expected, { reset ->
                currentReceiverInstallation(applicationContext, settings, reset, inputData.getString(REGISTERED_FID),
                    lastTry = runAttemptCount >= OLD_PROJECT_TRIES)
            }, { fid ->
                if (isStopped) UploadAttempt.Retry("work was cancelled") else PinnedHttps.registerAttentionInstallation(pairing, fid)
            }, { generation ->
                if (isStopped) PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                else PinnedHttps.wakeReferences(pairing, generation)
            }) { generation, references ->
                !isStopped && publishWake(applicationContext, state, expected, generation, references)
            }
            if (PairingStore(applicationContext).binding() == expected && activeFirebase(applicationContext) != null) {
                // Only a successful paired registration authorizes SDK background maintenance.
                FirebaseMessaging.getInstance().isAutoInitEnabled = state.readyOwner() == expected
            }
            return when (outcome) {
                UploadAttempt.Success -> Result.success()
                is UploadAttempt.Retry -> Result.retry()
                is UploadAttempt.OperatorAction -> Result.failure()
            }
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            return Result.retry()
        } catch (_: ExecutionException) {
            return Result.retry() // Firebase transport failed; do not log credential-bearing causes.
        } catch (_: TimeoutException) {
            return Result.retry()
        } catch (_: IOException) {
            return Result.retry()
        } catch (_: SecurityException) {
            return Result.failure()
        } catch (_: IllegalArgumentException) {
            return Result.failure()
        } catch (_: JSONException) {
            return Result.failure()
        }
    }

    companion object {
        internal const val UNIQUE_WORK = "attention-refresh"
        private const val OWNER = "pairing-owner"
        private const val REGISTERED_FID = "registered-fid"
        private const val OLD_PROJECT_TRIES = 5

        /** Caller is background-threaded; a missing opt-in/pairing/configuration queues nothing. */
        internal fun enqueue(
            context: Context,
            state: AttentionState = AttentionState(context),
            replaceExisting: Boolean = false,
            registeredFid: String? = null,
        ) {
            val owner = state.owner() ?: return
            val request = OneTimeWorkRequestBuilder<AttentionWorker>()
                .setInputData(Data.Builder().putString(OWNER, owner).putString(REGISTERED_FID, registeredFid).build())
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
                .build()
            // Append so SDK refresh during an in-flight fetch cannot cancel/lose its registration.
            val policy = if (replaceExisting) ExistingWorkPolicy.REPLACE else ExistingWorkPolicy.APPEND_OR_REPLACE
            WorkManager.getInstance(context).enqueueUniqueWork(UNIQUE_WORK, policy, request)
        }
    }
}

/**
 * Background SDK boundary. Callback work skips register only for the exact current FID.
 * Leaves the previous Firebase project before it uses [settings]. A project that no longer exists
 * cannot confirm that, so [lastTry] stops waiting for it; its messages carry no content.
 */
internal fun currentReceiverInstallation(
    context: Context,
    settings: FirebaseSettings,
    reset: Boolean,
    registeredFid: String?,
    lastTry: Boolean = false,
): String {
    val changed = savedFirebaseSettings(context) != settings
    if ((reset || changed) && activeFirebase(context) != null) {
        try {
            removeInstallation()
        } catch (error: ExecutionException) {
            if (!changed || !lastTry) throw error
        }
    }
    useFirebaseSettings(context, settings)
    val messaging = FirebaseMessaging.getInstance()
    val installations = FirebaseInstallations.getInstance()
    val fid = Tasks.await(installations.id, 30, TimeUnit.SECONDS)
    require(validAttentionInstallation(fid)) { "invalid notification installation ID" }
    if (reset || changed || registeredFid != fid) {
        // register always invokes onRegistered, including for an unchanged FID.
        Tasks.await(messaging.register(), 30, TimeUnit.SECONDS)
    }
    if (Tasks.await(installations.id, 30, TimeUnit.SECONDS) != fid) {
        throw IOException("notification installation changed during registration")
    }
    return fid
}

private fun removeInstallation() {
    val messaging = FirebaseMessaging.getInstance()
    messaging.isAutoInitEnabled = false
    Tasks.await(messaging.unregister(), 30, TimeUnit.SECONDS)
    // unregister retains the FID. Delete it so the previous pairing cannot address this one.
    Tasks.await(FirebaseInstallations.getInstance().delete(), 30, TimeUnit.SECONDS)
}

/** Synchronous worker flow with owner checks at each asynchronous external boundary. */
internal fun syncAttention(
    state: AttentionState,
    expected: String,
    installation: (Boolean) -> String,
    register: (String) -> UploadAttempt,
    fetch: (Long) -> PhoneControlResult<List<WakeReference>>,
    publish: (Long, List<WakeReference>) -> Boolean,
): UploadAttempt {
    if (state.owner() != expected) return UploadAttempt.Success
    val fid = installation(state.needsInstallationReset(expected))
    if (!state.installationPrepared(expected)) return UploadAttempt.Success
    when (val registration = register(fid)) {
        is UploadAttempt.Retry -> return registration
        is UploadAttempt.OperatorAction -> {
            state.block(expected)
            return registration
        }
        UploadAttempt.Success -> if (!state.registered(expected)) return UploadAttempt.Success
    }
    val generation = state.pendingWake(expected) ?: return UploadAttempt.Success
    return when (val result = fetch(generation)) {
        is PhoneControlResult.Value -> {
            if (state.readyOwner() != expected || publish(generation, result.value)) UploadAttempt.Success
            else UploadAttempt.Retry("notification delivery interrupted")
        }
        is PhoneControlResult.Failure -> when (result.outcome) {
            PhoneControlOutcome.UNAVAILABLE -> UploadAttempt.Retry("receiver unavailable")
            else -> {
                if (result.outcome == PhoneControlOutcome.REVOKED) state.block(expected)
                UploadAttempt.OperatorAction("notification lookup refused")
            }
        }
    }
}

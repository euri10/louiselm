package dev.louiselm.capture

import android.content.Context
import androidx.work.Constraints
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import androidx.work.workDataOf

internal class UploadWorker(context: Context, parameters: WorkerParameters) : Worker(context, parameters) {
    override fun doWork(): Result {
        if (!hasReceiverNetworkAccess(applicationContext)) {
            return Result.failure(workDataOf("error" to applicationContext.getString(R.string.local_network_denied)))
        }
        val pairing = runCatching { PairingStore(applicationContext).load() }
            .getOrElse { return Result.failure(workDataOf("error" to "pairing credential needs attention")) }
            ?: return Result.success()
        val receiver = pairing.receiverIdentitySha256
        val store = CaptureStore(applicationContext)
        val captures = runCatching {
            store.recover(receiver)
            store.uploadableFor(receiver)
        }.getOrElse { return Result.failure(workDataOf("error" to "capture queue needs attention")) }
        val problem = if (captures.isEmpty()) null else try {
            PinnedHttps.receiverProblem(pairing)
        } catch (error: UnsupportedReceiver) {
            UploadAttempt.OperatorAction(applicationContext.getString(error.explanation))
        }
        for (capture in captures) {
            if (!hasReceiverNetworkAccess(applicationContext)) {
                return Result.failure(workDataOf("error" to applicationContext.getString(R.string.local_network_denied)))
            }
            when (val attempt = problem ?: PinnedHttps.upload(pairing, capture)) {
                CaptureUpload.TooLarge -> {
                    val message = applicationContext.getString(R.string.capture_too_large, capture.id)
                    if (!store.markUploadError(capture.id, receiver, message, tooLarge = true)) {
                        return Result.success()
                    }
                }
                UploadAttempt.Success -> {
                    if (!store.markUploaded(capture.id, receiver)) return Result.success()
                }
                is UploadAttempt.Retry -> return Result.retry()
                is UploadAttempt.OperatorAction -> {
                    if (!store.markUploadError(capture.id, receiver, attempt.message)) {
                        return Result.success()
                    }
                    return Result.failure(workDataOf("error" to attempt.message))
                }
            }
        }
        return Result.success()
    }

    companion object {
        internal const val UNIQUE_WORK = "capture-upload"

        fun enqueue(context: Context, replaceExisting: Boolean = false) =
            enqueue(context, uploadWorkPolicy(replaceExisting))

        /** After recovery, fill the publication-to-enqueue gap without disturbing active work or backoff. */
        fun reconcile(context: Context, store: CaptureStore, receiver: String) {
            if (hasReceiverNetworkAccess(context) && store.hasPendingUploadFor(receiver)) {
                enqueue(context, ExistingWorkPolicy.KEEP)
            }
        }

        private fun enqueue(context: Context, policy: ExistingWorkPolicy) {
            val constraints = Constraints.Builder()
                .setRequiredNetworkType(NetworkType.CONNECTED)
                .build()
            val request = OneTimeWorkRequestBuilder<UploadWorker>()
                .setConstraints(constraints)
                .build()
            WorkManager.getInstance(context.applicationContext)
                .enqueueUniqueWork(UNIQUE_WORK, policy, request)
        }
    }
}

internal fun hasFinishedUpload(workInfos: List<androidx.work.WorkInfo>): Boolean =
    hasFinishedUploadState(workInfos.map { it.state })

internal fun hasFinishedUploadState(states: List<androidx.work.WorkInfo.State>): Boolean =
    states.any { it.isFinished }

internal fun uploadWorkPolicy(replaceExisting: Boolean): ExistingWorkPolicy = if (replaceExisting) {
    ExistingWorkPolicy.REPLACE
} else {
    ExistingWorkPolicy.APPEND_OR_REPLACE
}

internal fun shouldReplaceUploadWorkAfterPairing(transition: PairingTransition): Boolean =
    transition == PairingTransition.RECEIVER_MIGRATION || transition == PairingTransition.CREDENTIAL_RENEWAL

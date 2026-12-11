package dev.louiselm.capture

import javax.crypto.SecretKey

/**
 * Shared local transfer for the composer and queue Replace, on the serial executor after Act proof.
 * Publish the reviewed copy before the client can reserve/transmit; leave the box in place on a
 * proven local refusal. Only the caller's main-thread editor owner changes its presentation.
 */
internal fun PhoneControlActivity.submitRetainedDraft(
    local: PhoneLocalKey,
    prepare: (SecretKey) -> PhoneControlResult<PhoneDraft>,
    onRetained: (PhoneSubmittedDraft, PhoneDraft) -> Unit,
    submit: (PhoneSubmittedDraft) -> PhoneControlResult<PhoneActionAttempt>,
): PhoneControlResult<PhoneActionAttempt> {
    val tracked = try {
        pendingActionsStore.pendingForAdmission()
    } catch (_: PendingPhoneActionStoreException) {
        return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
    }
    val prepared = offlineResult {
        val secret = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
        prepare(secret)
    }
    if (prepared !is PhoneControlResult.Value) return prepared as PhoneControlResult.Failure
    val retained = prepared.value
    val reference = requireNotNull(draftStore.submittedReference(retained))
    fun tracks(action: PendingPhoneAction) = action.draft == reference || reference in action.textDrafts
    // A reference represents one authored submission, including linked replacement substeps.
    val result = if (tracked.any(::tracks)) PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        else submit(reference)
    // A failed response is not proof that nothing was reserved. A damaged
    // journal also cannot justify dropping the prepared text.
    val reserved = result is PhoneControlResult.Value || try {
        pendingActionsStore.pendingForAdmission().any(::tracks)
    } catch (_: PendingPhoneActionStoreException) {
        true
    }
    val separated = offlineResult {
        val secret = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
        val finished = if (reserved) draftStore.separateSubmission(reference, secret, local::isAvailable)
            else draftStore.abandonSubmission(reference, secret, local::isAvailable)
        PhoneControlResult.Value(finished)
    }
    if (reserved || separated !is PhoneControlResult.Value || !separated.value) {
        runOnUiThread {
            if (isDestroyed || isFinishing || composer.draftKey !== local || !local.isAvailable() || !deviceUsable())
                return@runOnUiThread
            onRetained(reference, retained)
            if (foreground) render()
        }
    }
    return result
}

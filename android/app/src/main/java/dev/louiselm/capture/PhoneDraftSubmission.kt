package dev.louiselm.capture

import javax.crypto.SecretKey

/**
 * Shared local transfer for a one-text action, on the serial executor after Act proof.
 * Publish the reviewed copy before the client can reserve/transmit; leave the box in place on a
 * proven local refusal. Only the caller's main-thread editor owner changes its presentation.
 */
internal fun PhoneControlActivity.submitRetainedDraft(
    local: PhoneLocalKey,
    id: String,
    prepare: (SecretKey) -> PhoneControlResult<PhoneDraft>,
    onRetained: (PhoneSubmittedDraft, PhoneDraft) -> Unit,
    submit: (PhoneSubmittedDraft) -> PhoneControlResult<PhoneActionAttempt>,
): PhoneControlResult<PhoneActionAttempt> = submitRetainedDrafts(local, listOf(id), listOf(prepare), onRetained) { submit(it.single()) }

/** Prepare every included text before one action. Unsent failures roll back any partial preparation. */
internal fun PhoneControlActivity.submitRetainedDrafts(
    local: PhoneLocalKey,
    ids: List<String>,
    preparations: List<(SecretKey) -> PhoneControlResult<PhoneDraft>>,
    onRetained: (PhoneSubmittedDraft, PhoneDraft) -> Unit,
    submit: (List<PhoneSubmittedDraft>) -> PhoneControlResult<PhoneActionAttempt>,
): PhoneControlResult<PhoneActionAttempt> = (application as CaptureApplication).withDrafts(ids) {
    val tracked = try {
        pendingActionsStore.pendingForAdmission()
    } catch (_: PendingPhoneActionStoreException) {
        return@withDrafts PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
    }
    val retained = linkedMapOf<PhoneSubmittedDraft, PhoneDraft>()
    val prepared = offlineResult {
        val secret = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
        for (prepare in preparations) when (val item = prepare(secret)) {
            is PhoneControlResult.Failure -> return@offlineResult item
            is PhoneControlResult.Value -> retained[requireNotNull(draftStore.submittedReference(item.value))] = item.value
        }
        PhoneControlResult.Value(Unit)
    }
    fun tracks(action: PendingPhoneAction) = action.draft in retained.keys || action.textDrafts.any { it in retained }
    // A reference represents one authored submission, including linked replacement substeps.
    val result = when {
        prepared is PhoneControlResult.Failure -> prepared
        tracked.any(::tracks) -> PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        else -> submit(retained.keys.toList())
    }
    if (retained.isEmpty()) return@withDrafts result
    // A failed response is not proof that nothing was reserved. A damaged
    // journal also cannot justify dropping the prepared text.
    val reserved = result is PhoneControlResult.Value || try {
        pendingActionsStore.pendingForAdmission().any(::tracks)
    } catch (_: PendingPhoneActionStoreException) {
        true
    }
    // Keep every copy that could be tracked, or whose unsent rollback did not finish.
    val visible = retained.filterKeys { reference ->
        val separated = offlineResult {
            val secret = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            val finished = if (reserved) draftStore.separateSubmission(reference, secret, local::isAvailable)
                else draftStore.abandonSubmission(reference, secret, local::isAvailable)
            PhoneControlResult.Value(finished)
        }
        reserved || separated !is PhoneControlResult.Value || !separated.value
    }
    if (visible.isNotEmpty()) runOnUiThread {
        if (isDestroyed || isFinishing || composer.draftKey !== local || !local.isAvailable() || !deviceUsable())
            return@runOnUiThread
        visible.forEach { (reference, draft) -> onRetained(reference, draft) }
        if (foreground) render()
    }
    result
}

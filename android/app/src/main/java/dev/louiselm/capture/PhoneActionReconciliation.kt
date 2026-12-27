package dev.louiselm.capture

import android.os.SystemClock

private data class PhoneReconciliation(
    val pending: List<PendingPhoneAction>?,
    val records: List<PhoneActionRecord>,
    val nextAfter: String?,
    val failure: PhoneControlOutcome?,
    val consumed: List<Pair<String, PhoneControlTarget>>,
    val settledSubmissions: Set<PhoneSubmittedDraft>,
    val cleanup: Map<String, Boolean>,
    val textSettlements: Map<PhoneSubmittedDraft, PhoneDraftSettlement?>,
)

private const val RECONCILE_INTERVAL_MS = 10_000L
private const val FAST_RECONCILE_INTERVAL_MS = 500L
private const val FAST_WINDOW_MS = 6_000L
private const val RECONCILE_BATCH = 4

/**
 * Owns the screen's in-memory action evidence and bounded, read-only reconciliation poll.
 * Views read evidence on the main thread; background work receives snapshots and returns fenced results.
 */
internal class PhoneActionReconciliation(private val activity: PhoneControlActivity) {
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val sessionScreen get() = activity.sessionScreen
    private val settingControls get() = activity.settingControls
    private val stopControls get() = activity.stopControls

    var pendingActions = emptyList<PendingPhoneAction>()
        private set
    private val actionEvidence = mutableMapOf<String, PhoneActionRecord>()
    private val reviewedFences = mutableSetOf<String>()
    val evidence: Map<String, PhoneActionRecord> get() = actionEvidence
    val reviewed: Set<String> get() = reviewedFences
    var reconciliationLoaded = false
    var answerStorageAvailable = false
        private set
    private var reconciliationCursor: String? = null
    private val fastUntil = mutableMapOf<String, Long>()
    private val reconcilePoll = Runnable { reconcilePendingActions() }
    private val settlingEnd = Runnable {
        if (activity.foreground && activity.deviceUsable()) activity.render(preserveStatus = true)
    }

    fun rememberPending(pending: PendingPhoneAction) {
        pendingActions = pendingActions.filterNot { it.operationId == pending.operationId } + pending
    }

    fun rememberRecord(record: PhoneActionRecord) {
        actionEvidence[record.operationId] = record
    }

    fun rememberAttempt(attempt: PhoneActionAttempt) {
        rememberPending(attempt.pending)
        attempt.record?.let(::rememberRecord)
        // Only a new submission opens a short window. History and busy ticks cannot renew it.
        val action = attempt.pending
        if (action.action == 3 || action.action == 9 || action.action == 14) {
            fastUntil[action.operationId] = SystemClock.elapsedRealtime() + FAST_WINDOW_MS
        }
        if (action.action == 3) {
            // A missing answer becomes a warning when the window ends, not at the next slow poll.
            activity.handler.removeCallbacks(settlingEnd)
            activity.handler.postDelayed(settlingEnd, FAST_WINDOW_MS)
        }
    }

    /** This Send left moments ago. Until the short window ends, a missing answer is not a result. */
    fun settling(operationId: String): Boolean =
        fastUntil[operationId]?.let { SystemClock.elapsedRealtime() < it } == true

    fun markReviewed(operationId: String) {
        reviewedFences.add(operationId)
    }

    private fun freshActions(): Set<String> {
        if (fastUntil.isEmpty()) return emptySet()
        val now = SystemClock.elapsedRealtime()
        val fresh = pendingActions.filter { item ->
            val until = fastUntil[item.operationId] ?: return@filter false
            val visible = if (item.action == 14) sessionScreen.browsePage != null
                else !offline.showingOffline && !composer.showingDrafts &&
                    sessionScreen.target == PhoneControlTarget(item.controllerId, item.subjectId)
            visible && now < until && when (actionEvidence[item.operationId]?.state) {
                null, PhoneActionState.ACCEPTED, PhoneActionState.DISPATCHED -> true
                // The computer records a Send as unknown until its editor accepts it.
                PhoneActionState.UNKNOWN -> item.action == 3
                else -> false
            }
        }.mapTo(mutableSetOf()) { it.operationId }
        fastUntil.keys.retainAll(fresh)
        return fresh
    }

    fun cancelPoll() {
        fastUntil.clear()
        activity.handler.removeCallbacks(reconcilePoll)
        activity.handler.removeCallbacks(settlingEnd)
    }

    fun invalidateAvailability() {
        reconciliationLoaded = false
        answerStorageAvailable = false
    }

    fun scheduleReconciliation(delay: Long? = null) {
        activity.handler.removeCallbacks(reconcilePoll)
        if (activity.foreground && activity.deviceUsable() && authority.period?.isActive(SystemClock.elapsedRealtime()) == true) {
            val selected = sessionScreen.target
            val waitingForSetting = selected != null && settingControls.viewingSetting(selected) && settingControls.relatedSettings().any {
                actionEvidence[it.operationId]?.state == PhoneActionState.ACCEPTED
            }
            val fast = waitingForSetting || freshActions().isNotEmpty()
            activity.handler.postDelayed(reconcilePoll, delay ?: if (fast) FAST_RECONCILE_INTERVAL_MS else RECONCILE_INTERVAL_MS)
        }
    }

    fun resetReconciliation() {
        pendingActions = emptyList()
        fastUntil.clear()
        actionEvidence.clear()
        reviewedFences.clear()
        reconciliationLoaded = false
        answerStorageAvailable = false
        reconciliationCursor = null
    }

    /** Check a bounded rotating batch; it observes history and never transmits a Send. */
    private fun reconcilePendingActions() {
        val current = authority.period ?: return
        if (!activity.foreground || !activity.deviceUsable() || !current.isActive(SystemClock.elapsedRealtime())) return
        if (activity.busy || !hasReceiverNetworkAccess(activity)) {
            scheduleReconciliation()
            return
        }
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: return
        val token = activity.generation.get()
        val prior = actionEvidence.toMap()
        val reviewed = reviewedFences.toSet()
        val cursor = reconciliationCursor
        val fresh = freshActions()
        val checkingSend = composer.checkingOperation
        val selectedTarget = sessionScreen.target
        val viewedPage = sessionScreen.sessionPage.takeUnless { offline.showingOffline }
        val activeReplacement = stopControls.replacementOperationId
        val waitingSetting = if (selectedTarget != null && settingControls.viewingSetting(selectedTarget)) {
            settingControls.relatedSettings().firstOrNull { prior[it.operationId]?.state == PhoneActionState.ACCEPTED }?.operationId
        } else null
        val local = composer.draftKey
        val draftToken = composer.draftEpoch
        val mutation = composer.mutationEpoch
        val inspectDrafts = local != null && composer.canInspectDrafts
        val eligible = if (inspectDrafts) composer.eligibleSubmittedDrafts() else emptyMap()
        val presentDraftIds = if (inspectDrafts) composer.presentDraftIds() else emptySet()
        val submissions = if (inspectDrafts) composer.submittedVersions() else emptySet()
        val savedWork = if (inspectDrafts) composer.savedDraftsForDigest() else emptyList()
        val textVersions = activity.textDrafts.settlementVersions()
        val textSubmissions = activity.textDrafts.submissionReferences()
        activity.networkExecutor.execute {
            val savedDigests = savedWork.mapNotNull(composer::draftDigest).toSet()
            val mayContinue = {
                activity.foreground && activity.active(token) && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
            val pending = try {
                if (mayContinue()) activity.pendingActionsStore.pendingForAdmission().sortedBy { it.operationId } else null
            } catch (_: PendingPhoneActionStoreException) {
                null
            }
            val candidates = pending.orEmpty().filter {
                it.receiverIdentity == current.grant.receiverIdentity && prior[it.operationId]?.state != PhoneActionState.FENCED_NO_EFFECT
            }
            val rotated = candidates.filter { cursor == null || it.operationId > cursor } +
                candidates.filter { cursor != null && it.operationId <= cursor }
            // Check fresh actions and the displayed setting first. Rotate the rest.
            val selected = rotated.sortedBy { it.operationId != checkingSend && it.operationId != waitingSetting && it.operationId !in fresh }
                .take(RECONCILE_BATCH)
            val records = mutableListOf<PhoneActionRecord>()
            var failure: PhoneControlOutcome? = null
            for (item in selected) {
                if (!mayContinue()) break
                when (val result = activity.client.readActionHistory(current, item, SystemClock.elapsedRealtime(), mayContinue)) {
                    is PhoneControlResult.Value -> records.add(result.value)
                    is PhoneControlResult.Failure -> if (result.outcome in setOf(
                            PhoneControlOutcome.EXPIRED, PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED,
                        )) {
                        failure = result.outcome
                        break
                    }
                }
            }
            val consumed = mutableListOf<Pair<String, PhoneControlTarget>>()
            val settledSubmissions = mutableSetOf<PhoneSubmittedDraft>()
            val cleanup = mutableMapOf<String, Boolean>()
            val resolved = mutableListOf<Pair<PendingPhoneAction, PhoneActionRecord>>()
            val textSettlements = mutableMapOf<PhoneSubmittedDraft, PhoneDraftSettlement?>()
            val settledTextActions = mutableSetOf<String>()
            val known = prior.toMutableMap().apply { records.forEach { put(it.operationId, it) } }
            fun newerOutcome(action: PendingPhoneAction, record: PhoneActionRecord, state: PhoneActionState,
                matches: (PendingPhoneAction) -> Boolean): Boolean =
                pending.orEmpty().any { other ->
                    val later = known[other.operationId]
                    other.operationId != action.operationId && matches(other) && later?.state == state &&
                        (later.updatedAtMs > record.updatedAtMs || later.updatedAtMs == record.updatedAtMs && other.operationId > action.operationId)
                }
            // Close has no draft. Retire only after showing terminal proof on Home.
            if (failure == null) for (action in pending.orEmpty()) {
                if (action.action != 14 || action.operationId !in reviewed) continue
                val record = prior[action.operationId] ?: continue
                if (record.state == PhoneActionState.COMPLETED || record.state == PhoneActionState.FENCED_NO_EFFECT)
                    resolved.add(action to record)
            }
            if (failure == null && local != null && inspectDrafts) {
                for (record in records) {
                    // Action 10 completes at cancellation acknowledgement. Only the
                    // independent dispatch action (11) can settle its reviewed text.
                    if (record.action !in setOf(3, 11) || record.state != PhoneActionState.COMPLETED ||
                        record.completedEvidence.isEmpty()) continue
                    val action = pending.orEmpty().firstOrNull { it.operationId == record.operationId } ?: continue
                    val submitted = action.draft ?: continue
                    val key = eligible[submitted.id]
                    if (submitted !in submissions && key == null && submitted.id in presentDraftIds) continue
                    val result = offlineResult {
                        val secret = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                        PhoneControlResult.Value(activity.draftStore.settle(submitted, secret) {
                            mayContinue() && local.isAvailable() && composer.draftEpoch == draftToken &&
                                composer.mutationEpoch == mutation
                        })
                    }
                    when (result) {
                        is PhoneControlResult.Value -> {
                            cleanup[submitted.id] = result.value != PhoneDraftSettlement.CANCELLED
                            if (result.value == PhoneDraftSettlement.SUBMISSION_CONSUMED ||
                                submitted in submissions && result.value != PhoneDraftSettlement.CANCELLED) {
                                settledSubmissions.add(submitted)
                            } else if (result.value in setOf(PhoneDraftSettlement.CONSUMED, PhoneDraftSettlement.MISSING)) {
                                if (key != null) consumed.add(key)
                            }
                            // Keep the latest confirmation for the composer. Older confirmed
                            // Sends can be retired once no saved draft matches them; for a
                            // replacement the dispatch payload is not the text digest.
                            if (result.value != PhoneDraftSettlement.CANCELLED &&
                                (action.action == 11 || action.payloadHash !in savedDigests) &&
                                newerOutcome(action, record, PhoneActionState.COMPLETED) { other ->
                                    (other.action == 3 || action.action == 11 && other.action == 11) &&
                                        other.receiverIdentity == action.receiverIdentity
                                }) {
                                resolved.add(action to record)
                            }
                        }
                        is PhoneControlResult.Failure -> cleanup[submitted.id] = false
                    }
                }
            }
            if (failure == null && local != null && textVersions != null) {
                for (action in selected) {
                    if (action.textDrafts.isEmpty()) continue
                    // A completed reply is exact owner evidence too. Acceptance, disappearance,
                    // refusal and missing history never establish delivery of authored text.
                    val record = listOfNotNull(known[action.operationId], prior[action.operationId]).firstOrNull {
                        it.state == PhoneActionState.COMPLETED && it.completedEvidence.isNotEmpty()
                    } ?: continue
                    var settled = true
                    for (submitted in action.textDrafts) {
                        if (action.action != 7 && submitted !in textSubmissions &&
                            submitted.id in textVersions && textVersions[submitted.id] == null) {
                            settled = false
                            continue
                        }
                        val result = offlineResult {
                            val secret = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                            PhoneControlResult.Value(activity.draftStore.settle(submitted, secret, textAction = action) {
                                mayContinue() && local.isAvailable() && composer.draftEpoch == draftToken
                            })
                        }
                        val disposition = (result as? PhoneControlResult.Value)?.value
                        textSettlements[submitted] = disposition
                        if (disposition == null || disposition == PhoneDraftSettlement.CANCELLED) settled = false
                    }
                    if (settled) settledTextActions.add(record.operationId)
                }
            }
            if (failure == null) {
                // Fenced/removed evidence still describes a retained card. Review
                // permits a new explicit Send but must not hide that prior outcome.
                fun retainsSubmission(action: PendingPhoneAction): Boolean {
                    val references = listOfNotNull(action.draft) + action.textDrafts
                    return references.any { submitted ->
                        if (submitted in settledSubmissions) return@any false
                        if (!inspectDrafts || submitted in submissions || submitted in textSubmissions) return@any true
                        val result = offlineResult {
                            val secret = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                            PhoneControlResult.Value(activity.draftStore.hasSubmission(submitted, secret))
                        }
                        result !is PhoneControlResult.Value || result.value
                    }
                }
                for (action in pending.orEmpty()) {
                    val record = prior[action.operationId] ?: continue
                    if (action.action == 14) continue
                    if ((action.operationId in reviewed && record.state == PhoneActionState.FENCED_NO_EFFECT ||
                            record.state == PhoneActionState.INTERRUPTED) && !retainsSubmission(action)) {
                        resolved.add(action to record)
                    }
                }
                val otherPages = mutableMapOf<PhoneControlTarget, PhoneControlReply.SessionPage?>()
                for (record in records) {
                    if (record.state == PhoneActionState.REMOVED) {
                        val action = pending.orEmpty().firstOrNull { it.operationId == record.operationId } ?: continue
                        if (action.action == 3 && !retainsSubmission(action) && newerOutcome(action, record, PhoneActionState.REMOVED) { other ->
                                other.action == 3 && other.receiverIdentity == action.receiverIdentity
                            }) resolved.add(action to record)
                        continue
                    }
                    if (record.state != PhoneActionState.COMPLETED || record.completedEvidence.isEmpty()) continue
                    val action = pending.orEmpty().firstOrNull { it.operationId == record.operationId } ?: continue
                    if (action.draft != null && action.action != 10) continue
                    if (action.action == 10 && retainsSubmission(action)) continue
                    if (action.textDrafts.isNotEmpty() && action.operationId !in settledTextActions) continue
                    val actionTarget = PhoneControlTarget(action.controllerId, action.subjectId)
                    val page = if (selectedTarget == actionTarget) viewedPage else if (action.action in 4..11 && mayContinue()) {
                        if (!otherPages.containsKey(actionTarget)) {
                            when (val read = activity.client.readSession(current, actionTarget, SystemClock.elapsedRealtime(),
                                limit = 1, interaction = false, maySend = mayContinue)) {
                                is PhoneControlResult.Value -> otherPages[actionTarget] = read.value
                                is PhoneControlResult.Failure -> {
                                    otherPages[actionTarget] = null
                                    if (read.outcome in setOf(PhoneControlOutcome.EXPIRED, PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED)) {
                                        failure = read.outcome
                                    }
                                }
                            }
                        }
                        otherPages[actionTarget]
                    } else null
                    if (failure != null) break
                    val exactPage = page?.takeIf {
                        it.controllerId == action.controllerId && it.subjectId == action.subjectId
                    }
                    val obsolete = when (action.action) {
                        3 -> inspectDrafts && action.payloadHash !in savedDigests &&
                            newerOutcome(action, record, PhoneActionState.COMPLETED) { other ->
                                other.action == 3 && other.receiverIdentity == action.receiverIdentity
                            }
                        4 -> exactPage != null && exactPage.revision > action.expectedRevision
                        in 5..8 -> exactPage?.queue?.revision?.let { it > action.expectedRevision } == true
                        9 -> exactPage != null && exactPage.revision > action.expectedRevision &&
                            listOfNotNull(exactPage.stopTurnId, exactPage.queue?.replacement?.targetTurnId).none { stopControls.stopDigest(it) == action.payloadHash }
                        10, 11 -> exactPage != null && exactPage.revision > action.expectedRevision && exactPage.queue != null &&
                            !exactPage.queue.uncertain && exactPage.queue.replacement == null && activeReplacement != action.operationId &&
                            // The start record binds the text digest. Keep it while the
                            // linked dispatch is tracked, including during draft cleanup.
                            (action.action != 10 || pending.orEmpty().none { dispatch ->
                                dispatch.action == 11 && dispatch.receiverIdentity == action.receiverIdentity &&
                                    dispatch.controllerId == action.controllerId && dispatch.subjectId == action.subjectId &&
                                    dispatch.periodId == action.periodId &&
                                    (known[dispatch.operationId]?.replacement?.originalOperationId?.let { it == action.operationId }
                                        ?: (dispatch.draft == action.draft))
                            })
                        13 -> selectedTarget != actionTarget || newerOutcome(action, record, PhoneActionState.COMPLETED) { other ->
                            other.action == 13 && other.receiverIdentity == action.receiverIdentity &&
                                other.controllerId == action.controllerId && other.subjectId == action.subjectId
                        }
                        51 -> exactPage != null || newerOutcome(action, record, PhoneActionState.COMPLETED) { other ->
                            other.action == 51 && other.receiverIdentity == action.receiverIdentity && other.controllerId == action.controllerId
                        }
                        else -> false
                    }
                    if (obsolete) resolved.add(action to record)
                }
            }
            val remaining = try {
                if (failure == null && resolved.isNotEmpty()) activity.pendingActionsStore.retireResolved(resolved) else pending
            } catch (_: PendingPhoneActionStoreException) {
                null
            }
            val result = PhoneReconciliation(remaining, records, selected.lastOrNull()?.operationId, failure, consumed,
                settledSubmissions, cleanup, textSettlements)
            activity.runOnUiThread {
                // Local settlement is independent of a later read generation. It can clear only
                // a still-current local editor version, even when this online UI result is stale.
                activity.textDrafts.applySettlements(local, textVersions, result.textSettlements)
                composer.applySettlements(draftToken, mutation, local, result.cleanup, result.consumed, result.settledSubmissions)
                if (!activity.foreground || !activity.active(token) || authority.period !== current || pairing.binding() != binding ||
                    !current.isActive(SystemClock.elapsedRealtime())) {
                    scheduleReconciliation()
                    return@runOnUiThread
                }
                if (result.failure != null) {
                    if (result.failure == PhoneControlOutcome.UNAUTHENTICATED) {
                        activity.showFailure(result.failure)
                    } else activity.lockWorkspace(preserveAct = result.failure == PhoneControlOutcome.EXPIRED)
                    return@runOnUiThread
                }
                reconciliationLoaded = true
                answerStorageAvailable = result.pending != null
                if (result.pending != null) {
                    pendingActions = result.pending
                    reconciliationCursor = result.nextAfter
                    val retained = result.pending.map { it.operationId }.toSet()
                    actionEvidence.keys.retainAll(retained)
                    reviewedFences.retainAll(retained)
                    for (record in result.records) if (record.operationId in retained) actionEvidence[record.operationId] = record
                }
                if (checkingSend != null && checkingSend == composer.checkingOperation) composer.finishSendCheck()
                sessionScreen.close.update()
                if (result.records.any { it.action == 14 && prior[it.operationId]?.state != it.state }) {
                    sessionScreen.sessionsChanged()
                }
                val confirmedSetting = settingControls.relatedSettings().any {
                    prior[it.operationId]?.state != PhoneActionState.COMPLETED &&
                        actionEvidence[it.operationId]?.state == PhoneActionState.COMPLETED
                }
                // A passive evidence update must not erase the selected Session's read failure.
                activity.render(preserveStatus = true)
                if (confirmedSetting) sessionScreen.target?.let { settingControls.refreshConfirmedSetting(it) }
                if (result.records.any { it.action == 9 && it.operationId in fresh && it.state == PhoneActionState.COMPLETED } &&
                    selectedTarget == sessionScreen.target && !activity.busy) {
                    sessionScreen.readTarget(interaction = false)
                }
                scheduleReconciliation()
            }
        }
    }
}

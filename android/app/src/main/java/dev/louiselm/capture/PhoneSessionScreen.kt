package dev.louiselm.capture

import android.os.SystemClock
import android.view.View
import android.widget.Button
import android.widget.TextView

private data class PhoneTargetRead(
    val refresh: PhoneSessionRefresh, val pages: List<PhoneControlReply.SessionPage>, val saveMessage: Int?,
    val source: PhoneOfflineSource?,
)
/** Navigation only: never retain a page or its decrypted source across an Activity recreation. */
internal data class PhoneHistoryPosition(
    val target: PhoneControlTarget, val oldest: Long?, val linked: PhoneRunSessionTarget?,
    val recreationGrant: PhoneControlGrant? = null,
)

private const val HISTORY_WINDOW = 500
private const val REFRESH_INTERVAL_MS = 5_000L

/** Owns Session browsing, selected target, conversation pages and passive refresh for one Activity. */
internal class PhoneSessionScreen(private val activity: PhoneControlActivity) {
    private val actionHistory get() = activity.actionHistory
    private val answers get() = activity.answers
    private val attention get() = activity.attention
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val queueControls get() = activity.queueControls
    private val reconciliation get() = activity.reconciliation
    private val runReview get() = activity.runReview
    private val sessionSelection get() = activity.sessionSelection
    private val settingControls get() = activity.settingControls
    private val stopControls get() = activity.stopControls
    private val voice get() = activity.voice

    var target: PhoneControlTarget? = null
    var selectedSource: PhoneOfflineSource? = null
        private set
    private var openedPages = emptyList<PhoneControlReply.SessionPage>()
    private var sessionOpenedAtMs: Long? = null
    var sessionPage: PhoneControlReply.SessionPage? = null
    var newerOmitted = false
    var historyChanged = false
    var browsePage: PhoneBrowsePage? = null
    private var lockedHistory: PhoneHistoryPosition? = null
    val restoringHistory: Boolean get() = lockedHistory != null
    private val refreshPoll = Runnable {
        if (activity.foreground && sessionSelection.showingSelection && authority.period != null) {
            if (activity.busy) scheduleRefresh()
            else if (hasReceiverNetworkAccess(activity)) sessionSelection.refreshSelection(interaction = false)
            else activity.showFailure(PhoneControlOutcome.UNAVAILABLE)
        } else if (activity.foreground && !actionHistory.showingActionHistory && authority.period != null && target != null && hasReceiverNetworkAccess(activity)) {
            if (activity.busy) scheduleRefresh() else readTarget(interaction = false)
        }
    }

    fun clearOpenedPages() {
        openedPages = emptyList()
    }

    fun clearOpenedSource() {
        selectedSource = null
        clearOpenedPages()
    }

    fun historyPosition(): PhoneHistoryPosition? {
        val selected = target ?: return null
        if (offline.showingOffline || offline.awaitingUnlock || composer.showingDrafts || composer.awaitingUnlock ||
            actionHistory.showingActionHistory || runReview.showingRuns || runReview.showingPrepared ||
            voice.showingVoice || sessionSelection.showingSelection) return null
        val linked = runReview.linkedRunSession
        return lockedHistory?.takeIf { it.target == selected && it.linked == linked }
            ?: PhoneHistoryPosition(selected, sessionPage?.entries?.firstOrNull()?.seq, linked)
    }

    fun positionForRecreation(): PhoneHistoryPosition? {
        val position = historyPosition() ?: return null
        // A replacement Activity must not reinterpret this selection under a
        // different enrollment. Keep an already-pending recreation's binding.
        val grant = position.recreationGrant ?: authority.period?.grant
            ?: (authority.currentStatus as? PhoneControlStatus.Granted)?.value
        return position.copy(recreationGrant = grant)
    }

    fun rememberHistoryForUnlock() {
        if (lockedHistory == null) lockedHistory = historyPosition()
    }

    fun restoreHistoryPosition(position: PhoneHistoryPosition) {
        target = position.target
        runReview.restoreLinkedRunSession(position.linked)
        lockedHistory = position
    }

    fun restoredGrantMatches(grant: PhoneControlGrant): Boolean =
        lockedHistory?.recreationGrant?.let { it == grant } ?: true

    fun forgetHistoryPosition() {
        lockedHistory = null
        activity.forgetRestoredScroll()
    }

    fun clearPageHistory() {
        sessionPage = null
        clearOpenedPages()
    }

    fun clearBrowseForReview() {
        forgetHistoryPosition()
        target = null
        selectedSource = null
        openedPages = emptyList()
        sessionPage = null
        browsePage = null
    }

    fun selectTarget(selected: PhoneControlTarget, source: PhoneOfflineSource?) {
        forgetHistoryPosition()
        target = selected
        selectedSource = source
        openedPages = emptyList()
        sessionOpenedAtMs = null
        sessionPage = null
        newerOmitted = false
        historyChanged = false
    }

    fun selectCreatedTarget(selected: PhoneControlTarget, source: PhoneOfflineSource) {
        forgetHistoryPosition()
        target = selected
        selectedSource = source
        sessionPage = null
        openedPages = emptyList()
    }

    fun displayPage(page: PhoneControlReply.SessionPage) {
        activity.conversation.removeAllViews()
        answers.clearCards()
        stopControls.clearStopCard()
        settingControls.clearSettingCards()
        fun line(value: String): TextView {
            val view = TextView(activity).apply { text = value; textSize = 16f; setTextIsSelectable(true) }
            activity.conversation.addView(view)
            return view
        }
        if (!offline.showingOffline) line(activity.getString(R.string.phone_session_identity, page.controllerId, page.subjectId))
        line(activity.getString(if (offline.showingOffline) R.string.phone_saved_session_state else R.string.phone_session_state, sessionState(page.status)))
        if (!offline.showingOffline) {
            stopControls.addStopCard(page)
            settingControls.addSettings(page, ::line)
            queueControls.addQueue(page)
            answers.addCurrentInteractions(page, ::line)
        }
        if (historyChanged) line(activity.getString(R.string.phone_history_changed))
        if (newerOmitted) line(activity.getString(R.string.phone_newer_omitted))
        if (!page.complete) line(activity.getString(R.string.phone_incomplete))
        if (page.source.archive == "unavailable") line(activity.getString(R.string.phone_archive_unavailable))
        if (page.source.replay == "unverified") line(activity.getString(R.string.phone_replay_unverified))
        if (page.source.redaction == "present") line(activity.getString(R.string.phone_redacted))
        if (page.source.missing) line(activity.getString(R.string.phone_missing))
        if (page.source.truncated && page.entries.none { it.truncated }) line(activity.getString(R.string.phone_truncated))
        if (page.currentInteractions != null && !offline.showingOffline) line(activity.getString(R.string.phone_history_heading))
        for (entry in page.entries) {
            when (entry) {
                is PhoneControlEntry.Message -> line(activity.getString(if (entry.role == "user") R.string.phone_user_message else R.string.phone_agent_message, entry.text))
                is PhoneControlEntry.Tool -> line(activity.getString(R.string.phone_tool, entry.title, entry.status, entry.content))
                is PhoneControlEntry.Question, is PhoneControlEntry.Plan -> answers.addInteraction(page, entry, line = ::line)
            }
            if (entry.truncated) line(activity.getString(R.string.phone_truncated))
            val source = if (offline.showingOffline) offline.selectedOffline?.source else selectedSource ?: composer.draftSource
            if (source != null && composer.draftSource != null && composer.draftsReady && composer.draftKey?.isAvailable() == true) {
                activity.conversation.addView(Button(activity).apply {
                    text = activity.getString(R.string.phone_draft_add_context)
                    setOnClickListener { composer.addDraftContext(source, page, entry) }
                })
            }
        }
        answers.updateAnswerControls()
        stopControls.updateStopControl()
        settingControls.updateSettingControl()
        queueControls.updateQueueControls()
    }

    fun showSessions(forDraft: PhoneOfflineSource? = null) {
        forgetHistoryPosition()
        composer.destinationDraft = forDraft
        sessionSelection.clearSelection()
        voice.stopVoicePlayback()
        voice.showingVoice = false
        runReview.clearRunSession()
        activity.handler.removeCallbacks(refreshPoll)
        attention.clearRunTarget()
        runReview.clearRuns()
        runReview.clearPrepared()
        offline.showingOffline = false
        composer.closeDraftList()
        offline.clearSelectedCopy()
        actionHistory.closeHistory()
        target = null
        selectedSource = null
        openedPages = emptyList()
        sessionOpenedAtMs = null
        sessionPage = null
        newerOmitted = false
        historyChanged = false
        activity.conversation.removeAllViews()
        if (authority.period == null) authority.openReadIfNeeded() else readSessions()
    }

    fun readSessions(cursor: PhoneBrowseCursor? = null, interaction: Boolean = true) {
        val current = authority.period ?: return
        composer.closeDraftList()
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            activity.lockWorkspace(preserveAct = false)
            activity.render(R.string.phone_unavailable)
            return
        }
        authority.task({ maySend ->
            PhoneControlBrowser(activity.client).page(current, cursor, interaction) {
                activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (activity.foreground) activity.showFailure(outcome) }) { page, _ ->
            activity.busy = false
            if (!activity.foreground) return@task
            if (pairing.binding() != binding) {
                activity.lockWorkspace(preserveAct = false)
                activity.render(R.string.phone_unavailable)
                return@task
            }
            val now = SystemClock.elapsedRealtime()
            if (authority.period !== current || !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                activity.renewReadWorkspace()
                return@task
            }
            browsePage = page
            authority.scheduleExpiry()
            if (!reconciliation.reconciliationLoaded || reconciliation.pendingActions.isNotEmpty()) reconciliation.scheduleReconciliation(0)
            activity.render()
            activity.conversation.removeAllViews()
            activity.conversation.visibility = View.VISIBLE
            activity.conversation.addView(TextView(activity).apply { setText(R.string.phone_sessions); textSize = 20f })
            if (page.rows.isEmpty()) {
                activity.conversation.addView(TextView(activity).apply { text = activity.getString(R.string.phone_no_sessions) })
            }
            for (row in page.rows) {
                activity.conversation.addView(Button(activity).apply {
                    isAllCaps = false
                    text = activity.getString(if (row.summary.truncated) R.string.phone_session_row_truncated else R.string.phone_session_row,
                        row.summary.name, row.summary.agent, row.summary.project, sessionState(row.summary.status))
                    contentDescription = activity.getString(R.string.phone_session_row_description, row.summary.name, row.summary.agent,
                        row.summary.project, sessionState(row.summary.status), row.target.controllerId, row.target.subjectId,
                        if (row.summary.truncated) activity.getString(R.string.phone_truncated) else "")
                    setOnClickListener {
                        runReview.clearRunSession()
                        selectTarget(row.target, PhoneOfflineSource(current.grant.receiverIdentity, row.target,
                            row.summary.name, row.summary.agent, row.summary.project))
                        activity.conversation.removeAllViews()
                        activity.withNetwork { readTarget() }
                    }
                })
            }
            activity.conversation.addView(Button(activity).apply {
                setText(R.string.phone_selection)
                setOnClickListener { activity.withNetwork { sessionSelection.showSelection() } }
            })
        }
    }

    fun readTarget(older: Boolean = false, interaction: Boolean = !restoringHistory, restart: Boolean = false) {
        val current = authority.period ?: return
        val requested = target ?: return
        val linked = runReview.linkedRunSession
        fun stillViewingTarget() = target == requested && runReview.linkedRunSession == linked && !sessionSelection.showingSelection &&
            !composer.showingDrafts && !offline.showingOffline && !actionHistory.showingActionHistory && !runReview.showingPrepared && !runReview.showingRuns && !voice.showingVoice
        if (!interaction && !stillViewingTarget()) return
        if (linked != null && linked.session != requested) {
            activity.showFailure(PhoneControlOutcome.STALE_SUBJECT)
            return
        }
        val local = if (linked == null) offline.offlineKey else null
        val receiver = current.grant.receiverIdentity
        val selected = selectedSource?.takeIf { it.target == requested && it.receiver == receiver }
        val fallback = PhoneOfflineSource(receiver, requested, activity.getString(R.string.phone_open_session), "", "")
        if (interaction && !older) sessionOpenedAtMs = System.currentTimeMillis()
        val openedAt = sessionOpenedAtMs
        val priorPages = openedPages
        val previous = sessionPage
        val restoring = lockedHistory
        val before = if (older) previous?.nextBefore ?: 0 else 0
        val hadGap = historyChanged || restart
        val rebuild = !older && !interaction && !hadGap
        if (older && before == 0L) return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            activity.lockWorkspace(preserveAct = false)
            activity.render(R.string.phone_unavailable)
            return
        }
        authority.task({ maySend ->
            // Recreation keeps only navigation. Recover the exact row from encrypted
            // metadata without marking the copy opened or retaining a decrypted page.
            val saved = if (selected == null && previous == null && local != null) offlineResult {
                val key = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                PhoneControlResult.Value(activity.offlineStore.savedSource(fallback, key))
            } else null
            val source = when (saved) {
                is PhoneControlResult.Value -> saved.value
                is PhoneControlResult.Failure -> null // Keep the live read usable, but do not overwrite unreadable metadata.
                null -> selected
            }
            val storedSource = source ?: fallback
            val fence = if (interaction && local != null && saved !is PhoneControlResult.Failure) offlineResult {
                PhoneControlResult.Value(activity.offlineStore.sourceFence(storedSource))
            } else null
            fun read(cursor: Long, revision: Long, limit: Int, userInteraction: Boolean): PhoneControlResult<PhoneControlReply.SessionPage> {
                val permitted = { activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime()) }
                return if (linked == null) activity.client.readSession(current, requested, SystemClock.elapsedRealtime(), before = cursor,
                    limit = limit, expectedRevision = revision, interaction = userInteraction, maySend = permitted)
                else activity.client.readRunSession(current, linked, SystemClock.elapsedRealtime(), before = cursor,
                    limit = limit, expectedRevision = revision, interaction = userInteraction, maySend = permitted)
            }
            when (val first = read(before, if (older) previous?.revision ?: 0 else 0, 50, interaction)) {
                is PhoneControlResult.Failure -> first
                is PhoneControlResult.Value -> {
                    val olderRead = { cursor: Long, revision: Long, limit: Int -> read(cursor, revision, limit, false) }
                    val freshRead = { read(0, 0, 50, false) }
                    val refresh = when {
                        restoring != null && !older && !interaction ->
                            rebuildPhoneSessionRange(first.value, restoring.oldest, HISTORY_WINDOW, olderRead, freshRead)
                        rebuild -> reconcilePhoneSessionPages(first.value, previous, HISTORY_WINDOW, olderRead, freshRead)
                        else -> PhoneControlResult.Value(PhoneSessionRefresh(first.value, !interaction && hadGap))
                    }
                    when (refresh) {
                        is PhoneControlResult.Failure -> refresh
                        is PhoneControlResult.Value -> {
                            val pages = if (!interaction) priorPages else if (older) (priorPages + first.value).take(HISTORY_WINDOW / 50)
                                else listOf(first.value)
                            var message: Int? = null
                            if (interaction && (!older || priorPages.isNotEmpty())) {
                                if (linked != null) message = R.string.phone_run_session_read_only
                                else if (local == null || openedAt == null) message = R.string.phone_offline_not_saved
                                else {
                                    val save = offlineResult {
                                        val key = local.key()
                                            ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                                        if (!activity.foreground || !maySend() || fence !is PhoneControlResult.Value ||
                                            !activity.offlineStore.allowSource(storedSource, fence.value)) {
                                            return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                                        }
                                        PhoneControlResult.Value(activity.offlineStore.save(storedSource, pages.asSequence(), false, openedAt,
                                            System.currentTimeMillis(), offline.offlineBudget(), key) {
                                            activity.foreground && maySend() && pairing.binding() == binding &&
                                                current.isActive(SystemClock.elapsedRealtime()) && local.isAvailable()
                                        })
                                    }
                                    message = when (save) {
                                        is PhoneControlResult.Failure -> R.string.phone_offline_failed
                                        is PhoneControlResult.Value -> if (save.value == PhoneOfflineSave.KEEP_EXISTING) null else offline.offlineSaveMessage(save.value)
                                    }
                                }
                            }
                            PhoneControlResult.Value(PhoneTargetRead(refresh.value, pages, message, source))
                        }
                    }
                }
            }
        }, { outcome ->
            if (!activity.foreground || (!interaction && !stillViewingTarget())) return@task
            if (older && outcome == PhoneControlOutcome.STALE_SUBJECT) {
                readTarget(interaction = false, restart = true)
            } else {
                activity.showFailure(outcome)
                if (outcome == PhoneControlOutcome.UNAVAILABLE) scheduleRefresh()
            }
        }, stale = {
            if (!interaction && activity.foreground && !activity.isDestroyed && !activity.isFinishing && stillViewingTarget()) scheduleRefresh()
        }, showBusy = interaction) { result, _ ->
            activity.busy = false
            if (!activity.foreground || (!interaction && !stillViewingTarget())) return@task
            if (pairing.binding() != binding) {
                activity.lockWorkspace(preserveAct = false)
                activity.render(R.string.phone_unavailable)
                return@task
            }
            val now = SystemClock.elapsedRealtime()
            if (authority.period !== current || !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                activity.renewReadWorkspace()
                return@task
            }
            val refresh = result.refresh
            val page = refresh.page
            if (previous != null && page.revision == previous.revision &&
                (page.settings != previous.settings || page.currentPermission != previous.currentPermission ||
                    page.currentInteractions != previous.currentInteractions || page.queue != previous.queue ||
                    page.stopTurnId != previous.stopTurnId)) {
                activity.showFailure(PhoneControlOutcome.MALFORMED)
                return@task
            }
            // A retained gap warning is not a new gap. Each authenticated read has its own operation ID.
            val unchanged = !older && !interaction && previous != null && page.revision == previous.revision &&
                (!refresh.missingOlder || historyChanged && page.copy(operationId = previous.operationId) == previous)
            if (older) {
                if (previous == null || page.revision != previous.revision || page.status != previous.status ||
                    page.settings != previous.settings || page.currentPermission != previous.currentPermission ||
                    page.currentInteractions != previous.currentInteractions || page.queue != previous.queue ||
                    page.stopTurnId != previous.stopTurnId ||
                    page.entries.any { it.seq >= before } || (page.nextBefore != 0L && page.nextBefore >= before) ||
                    (page.entries.isNotEmpty() && previous.entries.isNotEmpty() &&
                        page.entries.last().seq >= previous.entries.first().seq)) {
                    activity.showFailure(PhoneControlOutcome.MALFORMED)
                    return@task
                }
                val combined = page.entries + previous.entries
                val source = page.source.merge(previous.source)
                if (source == null) {
                    activity.showFailure(PhoneControlOutcome.MALFORMED)
                    return@task
                }
                newerOmitted = newerOmitted || combined.size > HISTORY_WINDOW
                sessionPage = page.copy(entries = combined.take(HISTORY_WINDOW), complete = page.complete && previous.complete, source = source)
                historyChanged = false
            } else if (!unchanged) {
                historyChanged = if (interaction) false else refresh.missingOlder
                sessionPage = page
                newerOmitted = false
            }
            selectedSource = result.source
            if (interaction) openedPages = result.pages
            if (interaction) {
                for (action in composer.relatedPendingActions() + answers.relatedAnswers() + settingControls.relatedSettings() + queueControls.relatedQueueActions()) {
                    val state = reconciliation.evidence[action.operationId]?.state
                    if (state == PhoneActionState.FENCED_NO_EFFECT ||
                        action.action in 5..8 && state == PhoneActionState.DETAILS_REMOVED) reconciliation.markReviewed(action.operationId)
                }
            }
            authority.scheduleExpiry()
            if (!reconciliation.reconciliationLoaded || reconciliation.pendingActions.isNotEmpty()) reconciliation.scheduleReconciliation(0)
            activity.render(result.saveMessage)
            activity.conversation.visibility = View.VISIBLE
            if (!unchanged) displayPage(requireNotNull(sessionPage))
            if (restoring != null && lockedHistory === restoring) {
                lockedHistory = null
                activity.restoreScrollAfterLayout()
            }
            stopControls.maybeDispatchReplacement(page)
            scheduleRefresh()
        }
    }

    fun sessionState(status: String): String {
        val state = when (status) {
            "starting" -> R.string.phone_state_starting
            "ready" -> R.string.phone_state_ready
            "admitting" -> R.string.phone_state_admitting
            "configuring" -> R.string.phone_state_configuring
            "preparing" -> R.string.phone_state_preparing
            "prompting" -> R.string.phone_state_prompting
            "running" -> R.string.phone_state_running
            "waiting_permission" -> R.string.phone_state_waiting_permission
            "cancelling" -> R.string.phone_state_cancelling
            else -> R.string.phone_state_error
        }
        return activity.getString(state)
    }

    fun cancelRefresh() {
        activity.handler.removeCallbacks(refreshPoll)
    }

    fun scheduleRefresh() {
        activity.handler.removeCallbacks(refreshPoll)
        if (activity.foreground && activity.deviceUsable() && authority.period?.isActive(SystemClock.elapsedRealtime()) == true && (target != null || sessionSelection.showingSelection)) {
            activity.handler.postDelayed(refreshPoll, REFRESH_INTERVAL_MS)
        }
    }
}

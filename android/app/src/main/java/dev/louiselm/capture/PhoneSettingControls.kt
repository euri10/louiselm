package dev.louiselm.capture

import android.app.AlertDialog
import android.os.SystemClock
import android.widget.Button
import android.widget.TextView

private data class PhoneSettingCard(
    val target: PhoneControlTarget, val revision: Long, val button: Button, val status: TextView,
)

/** Owns current/turn settings presentation, explicit choice review and revision-bound changes. */
internal class PhoneSettingControls(private val activity: PhoneControlActivity) {
    private val actionHistory get() = activity.actionHistory
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val reconciliation get() = activity.reconciliation
    private val runReview get() = activity.runReview
    private val sessionScreen get() = activity.sessionScreen
    private val sessionSelection get() = activity.sessionSelection
    private val voice get() = activity.voice

    private var settingCard: PhoneSettingCard? = null
    private var settingValues: List<TextView> = emptyList()

    fun clearSettingCards() {
        settingCard = null
        settingValues = emptyList()
    }

    fun addSettings(page: PhoneControlReply.SessionPage, line: (String) -> TextView) {
        fun value(text: String) = text.ifEmpty { activity.getString(R.string.phone_setting_unavailable) }
        val selected = sessionScreen.target
        val model = line(activity.getString(R.string.phone_setting_model, value(page.settings.model)))
        val effort = line(activity.getString(R.string.phone_setting_effort, value(page.settings.effort)))
        val mode = line(activity.getString(R.string.phone_setting_access, value(page.settings.mode)))
        settingValues = listOf(model, effort, mode)
        if (selected != null && runReview.linkedRunSession == null) {
            val turnSettings = Button(activity).apply { setText(R.string.phone_setting_turn) }
            turnSettings.setOnClickListener { activity.withNetwork { readTurnSettings(selected, page.revision, page.stopTurnId) } }
            activity.conversation.addView(turnSettings)
            val button = Button(activity).apply { setText(R.string.phone_setting_change) }
            val status = TextView(activity)
            val card = PhoneSettingCard(selected, page.revision, button, status)
            settingCard = card
            button.setOnClickListener { activity.withNetwork { readSettingChoices(card) } }
            activity.conversation.addView(button)
            activity.conversation.addView(status)
        }
    }

    fun relatedSettings(): List<PendingPhoneAction> {
        val selected = sessionScreen.target ?: return emptyList()
        val receiver = authority.period?.grant?.receiverIdentity ?: return emptyList()
        return reconciliation.pendingActions.filter { it.action == 13 && it.receiverIdentity == receiver &&
            it.controllerId == selected.controllerId && it.subjectId == selected.subjectId }
    }

    fun settingBlocked(): Boolean = relatedSettings().any { action ->
        when (reconciliation.evidence[action.operationId]?.state) {
            PhoneActionState.COMPLETED -> false
            PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reconciliation.reviewed
            else -> true
        }
    }

    private fun settingAvailable(card: PhoneSettingCard): Boolean = activity.foreground && !activity.busy && !offline.showingOffline &&
        !composer.showingDrafts && !sessionSelection.showingSelection && !actionHistory.showingActionHistory && !runReview.showingPrepared && !runReview.showingRuns && !voice.showingVoice &&
        runReview.linkedRunSession == null && sessionScreen.target == card.target && sessionScreen.sessionPage?.revision == card.revision &&
        sessionScreen.sessionPage?.status == "ready" && authority.period?.isActive(SystemClock.elapsedRealtime()) == true &&
        authority.canRequestSessionActions && reconciliation.reconciliationLoaded && reconciliation.answerStorageAvailable && !settingBlocked()

    fun updateSettingControl() {
        val settings = sessionScreen.sessionPage?.settings
        if (settings != null && settingValues.size == 3) {
            val hidden = !reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable || settingBlocked()
            fun value(text: String) = if (hidden || text.isEmpty()) activity.getString(R.string.phone_setting_unavailable) else text
            settingValues[0].text = activity.getString(R.string.phone_setting_model, value(settings.model))
            settingValues[1].text = activity.getString(R.string.phone_setting_effort, value(settings.effort))
            settingValues[2].text = activity.getString(R.string.phone_setting_access, value(settings.mode))
        }
        val card = settingCard ?: return
        card.button.isEnabled = settingAvailable(card)
        card.status.setText(settingStatus())
    }

    fun viewingSetting(selected: PhoneControlTarget): Boolean = activity.foreground && sessionScreen.target == selected &&
        sessionScreen.sessionPage != null && !offline.showingOffline && !composer.showingDrafts &&
        !sessionSelection.showingSelection && !actionHistory.showingActionHistory && !runReview.showingPrepared && !runReview.showingRuns && !voice.showingVoice

    fun refreshConfirmedSetting(selected: PhoneControlTarget) {
        if (!activity.busy && viewingSetting(selected) && hasReceiverNetworkAccess(activity)) sessionScreen.readTarget(interaction = false)
    }

    fun settingStatus(): Int {
        val related = relatedSettings()
        return when {
            !authority.canRequestSessionActions -> R.string.phone_setting_read_only
            related.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.FENCED_NO_EFFECT && it.operationId !in reconciliation.reviewed } -> R.string.phone_setting_review
            related.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.REJECTED } -> R.string.phone_setting_rejected
            related.any { reconciliation.evidence[it.operationId]?.state !in
                setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED, PhoneActionState.FENCED_NO_EFFECT) } -> R.string.phone_setting_unknown
            related.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.ACCEPTED } -> R.string.phone_setting_pending
            settingBlocked() -> R.string.phone_setting_unknown
            related.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.COMPLETED } -> R.string.phone_setting_confirmed
            else -> R.string.phone_setting_change
        }
    }

    private fun readSettingChoices(card: PhoneSettingCard) {
        if (!settingAvailable(card)) return
        val current = authority.period ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: run { activity.lockWorkspace(preserveAct = false); return }
        authority.task({ maySend ->
            activity.client.readSettings(current, card.target, card.revision, SystemClock.elapsedRealtime()) {
                activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (activity.foreground) activity.showFailure(outcome) }) { settings, _ ->
            activity.busy = false
            if (!activity.foreground || authority.period !== current || pairing.binding() != binding) return@task
            if (!current.confirmInteraction(SystemClock.elapsedRealtime())) { activity.renewReadWorkspace(); return@task }
            if (!settingAvailable(card)) return@task
            if (settings.options.isEmpty()) { activity.render(R.string.phone_setting_unavailable); return@task }
            val dialog = AlertDialog.Builder(activity).setTitle(R.string.phone_setting_change)
                .setItems(settings.options.map { it.name }.toTypedArray()) { _, option ->
                    showSettingChoices(card, settings, option)
                }.setNegativeButton(android.R.string.cancel, null).create()
            activity.showReview(dialog)
        }
    }

    private fun readTurnSettings(selected: PhoneControlTarget, revision: Long, activeTurn: String?) {
        val current = authority.period ?: return
        if (!activity.foreground || activity.busy || offline.showingOffline || runReview.linkedRunSession != null || sessionScreen.target != selected ||
            sessionScreen.sessionPage?.revision != revision || sessionScreen.sessionPage?.stopTurnId != activeTurn ||
            !current.isActive(SystemClock.elapsedRealtime())) return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: run { activity.lockWorkspace(preserveAct = false); return }
        authority.task({ maySend ->
            activity.client.readSettings(current, selected, revision, SystemClock.elapsedRealtime()) {
                activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome -> if (activity.foreground) activity.showFailure(outcome) }) { reply, _ ->
            activity.busy = false
            if (!activity.foreground || authority.period !== current || pairing.binding() != binding || sessionScreen.target != selected ||
                sessionScreen.sessionPage?.revision != revision || sessionScreen.sessionPage?.stopTurnId != activeTurn || runReview.linkedRunSession != null) return@task
            if (!current.confirmInteraction(SystemClock.elapsedRealtime())) { activity.renewReadWorkspace(); return@task }
            val turn = reply.turn
            if (turn == null || (activeTurn != null && turn.id != activeTurn)) {
                activity.render(R.string.phone_setting_unavailable)
                return@task
            }
            fun value(text: String) = text.ifEmpty { activity.getString(R.string.phone_setting_unavailable) }
            val labels = listOf(
                activity.getString(R.string.phone_setting_model, value(turn.settings.model)),
                activity.getString(R.string.phone_setting_effort, value(turn.settings.effort)),
                activity.getString(R.string.phone_setting_access, value(turn.settings.mode)),
            )
            val dialog = AlertDialog.Builder(activity).setTitle(R.string.phone_setting_turn)
                .setMessage(labels.joinToString("\n"))
                .setPositiveButton(android.R.string.ok, null).create()
            activity.showReview(dialog)
        }
    }

    private fun showSettingChoices(card: PhoneSettingCard, settings: PhoneControlReply.SessionSettings, index: Int) {
        if (!settingAvailable(card) || settings.revision != card.revision) return
        val option = settings.options.getOrNull(index) ?: return
        var choice = option.selected - 1
        val dialog = AlertDialog.Builder(activity).setTitle(option.name)
            .setSingleChoiceItems(option.choices.toTypedArray(), choice) { _, selected -> choice = selected }
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_setting_apply) { _, _ ->
                if (choice + 1 != option.selected) submitSetting(card, index + 1, choice + 1)
            }.create()
        activity.showReview(dialog)
    }

    private fun submitSetting(card: PhoneSettingCard, option: Int, choice: Int) {
        if (!settingAvailable(card)) return
        val current = authority.period ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: run { activity.lockWorkspace(preserveAct = false); return }
        authority.actTask({ act, maySend ->
            activity.client.changeSetting(act, card.target, card.revision, option, choice, activity.pendingActionsStore,
                SystemClock.elapsedRealtime()) {
                activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome ->
            if (activity.foreground) activity.showFailure(outcome)
            reconciliation.scheduleReconciliation(0)
        }, before = { reconciliation.invalidateAvailability() }) { attempt, _ ->
            activity.busy = false
            if (!activity.foreground || authority.period !== current || pairing.binding() != binding || !current.isActive(SystemClock.elapsedRealtime())) return@actTask
            reconciliation.rememberAttempt(attempt)
            if (attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                activity.lockWorkspace()
                activity.showFailure(requireNotNull(attempt.outcome))
                return@actTask
            }
            activity.render()
            reconciliation.scheduleReconciliation(0)
            sessionScreen.scheduleRefresh()
            if (attempt.record?.state == PhoneActionState.COMPLETED) refreshConfirmedSetting(card.target)
        }
    }
}

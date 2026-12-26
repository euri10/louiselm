package dev.louiselm.capture

import android.os.SystemClock
import java.security.MessageDigest

/** Owns the controller/project/Agent selection and explicit Session creation screen. */
internal class PhoneSessionSelection(private val activity: PhoneControlActivity) {
    private val authority get() = activity.authority
    private val reconciliation get() = activity.reconciliation
    private val sessionScreen get() = activity.sessionScreen

    var showingSelection = false
        private set
    private var selectionController: String? = null
    private var eligibleControllers = emptyList<String>()
    @Volatile private var checking: Any? = null
    private enum class Picker { WINDOW, PROJECT, AGENT }

    private var picker: Picker? = null
    private var sheet: PhoneSelectionSheet? = null
    private var selectionProject: PhoneSelectionProject? = null
    private var selectionAgent: String? = null
    private var selectionPage: PhoneControlReply.SelectionList? = null
    private var pageCount = 1
    private var failed = false
    private var notice: Int? = null
    private var binding: String? = null

    fun clearSelection() {
        if (showingSelection) {
            authority.cancelActReview()
            activity.hideSheet()
        }
        showingSelection = false
        selectionController = null
        eligibleControllers = emptyList()
        picker = null
        sheet = null
        binding = null
        resetChoice()
    }

    private fun resetChoice() {
        selectionProject = null
        selectionAgent = null
        selectionPage = null
        pageCount = 1
        failed = false
        notice = null
    }

    fun back() {
        if (picker == null) dismiss() else showPicker(null)
    }

    fun dismiss() {
        activity.closeMenu()
        sessionScreen.showSessions()
        activity.focusHomeMenu()
    }

    fun cancelCheck() {
        checking = null
    }

    /** Only the signed selection reply says whether this editor accepts creation, even when empty. */
    fun checkCreation(show: (Boolean) -> Unit) {
        cancelCheck()
        show(false)
        val list = sessionScreen.browsePage ?: return
        val current = authority.period ?: return
        if (!authority.canRequestSessionActions || list.controllers.isEmpty() || !hasReceiverNetworkAccess(activity)) return
        val pairing = PairingStore(activity)
        val binding = pairing.binding() ?: return
        val unchanged = PhoneControlStore(activity).grantGuard()
        val attempt = Any()
        checking = attempt
        fun valid() = checking === attempt && activity.foreground && activity.deviceUsable() &&
            current.isActive(SystemClock.elapsedRealtime()) && pairing.binding() == binding && unchanged()
        val eligible = mutableListOf<String>()
        fun checkNext(index: Int) {
            val controller = list.controllers[index]
            activity.networkExecutor.execute {
                if (!valid()) return@execute
                val result = activity.client.listSelection(current, SystemClock.elapsedRealtime(), controller,
                    interaction = false, maySend = ::valid)
                activity.runOnUiThread {
                    if (!valid() || authority.period !== current || sessionScreen.browsePage !== list) return@runOnUiThread
                    if (result is PhoneControlResult.Failure && result.outcome in setOf(
                            PhoneControlOutcome.EXPIRED, PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED)) {
                        activity.showFailure(result.outcome)
                        return@runOnUiThread
                    }
                    if (result is PhoneControlResult.Value) {
                        val page = result.value
                        if (page.operateSessions) eligible.add(controller)
                    }
                    if (index + 1 < list.controllers.size) checkNext(index + 1)
                    else {
                        eligibleControllers = eligible
                        show(eligible.isNotEmpty())
                    }
                }
            }
        }
        checkNext(0)
    }

    fun showSelection() {
        val list = sessionScreen.browsePage ?: return
        if (activity.busy || !activity.foreground || !activity.deviceUsable() || !authority.canRequestSessionActions ||
            eligibleControllers.isEmpty() || !list.controllers.containsAll(eligibleControllers)) return
        showingSelection = true
        selectionController = eligibleControllers.singleOrNull()
        binding = PairingStore(activity).binding()
        sessionScreen.cancelRefresh()
        refreshSelection()
    }

    fun refreshSelection(interaction: Boolean = true) {
        if (!showingSelection) return
        val controller = selectionController
        if (interaction) {
            resetChoice()
            showPicker(null)
        }
        if (controller != null) readSelectionProjects(controller, pageCount, interaction)
    }

    private fun readSelectionProjects(controller: String, pages: Int, interaction: Boolean) {
        val current = authority.period ?: return
        val pairing = PairingStore(activity.applicationContext)
        val revision = binding ?: run { activity.lockWorkspace(preserveAct = false); return }
        val unchanged = PhoneControlStore(activity).grantGuard()
        val local = activity.offline.offlineKey
        val allowSuggestion = selectionProject == null && selectionAgent == null
        fun valid() = pairing.binding() == revision && unchanged() && current.isActive(SystemClock.elapsedRealtime())
        authority.task({ maySend ->
            // Refresh the loaded prefix. Never combine a new offer with stale projects.
            val projects = mutableListOf<PhoneSelectionProject>()
            var page: PhoneControlReply.SelectionList? = null
            for (index in 0 until pages) {
                val result = activity.client.listSelection(current, SystemClock.elapsedRealtime(), controller,
                    after = page?.nextAfter, interaction = interaction && index == 0) {
                    activity.foreground && maySend() && valid()
                }
                if (result is PhoneControlResult.Failure) return@task result
                val next = (result as PhoneControlResult.Value).value
                if (page != null && (page.agents != next.agents || page.operateSessions != next.operateSessions)) {
                    return@task PhoneControlResult.Failure(PhoneControlOutcome.STALE_SUBJECT)
                }
                projects.addAll(next.projects)
                page = next
                if (next.nextAfter.isEmpty()) break
            }
            val key = local?.key()
            val hint = if (allowSuggestion && key != null) when (val saved = offlineResult {
                PhoneControlResult.Value(activity.offlineStore.lastCreation(current.grant.receiverIdentity, revision, key))
            }) {
                is PhoneControlResult.Value -> saved.value
                is PhoneControlResult.Failure -> null // A damaged or differently paired hint cannot supply choices.
            } else null
            PhoneControlResult.Value(checkNotNull(page).copy(projects = projects) to hint)
        }, { outcome ->
            if (!activity.foreground || !showingSelection || selectionController != controller) return@task
            if (outcome in setOf(PhoneControlOutcome.EXPIRED, PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED)) {
                activity.showFailure(outcome)
            } else if (!valid()) {
                activity.lockWorkspace(preserveAct = false)
            } else {
                resetChoice()
                failed = true
                showPicker(null)
                activity.render()
            }
        }) { (page, hint), _ ->
            activity.busy = false
            if (!activity.foreground || !showingSelection || selectionController != controller) return@task
            if (pairing.binding() != revision || !unchanged()) {
                activity.lockWorkspace(preserveAct = false)
                return@task
            }
            val now = SystemClock.elapsedRealtime()
            if (authority.period !== current || !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                activity.renewReadWorkspace()
                return@task
            }
            if (interaction) reconciliation.pendingActions.filter { it.action == 51 &&
                reconciliation.evidence[it.operationId]?.state == PhoneActionState.FENCED_NO_EFFECT
            }.forEach { reconciliation.markReviewed(it.operationId) }
            authority.scheduleExpiry()
            sessionScreen.scheduleRefresh()
            val previous = selectionPage
            val firstNew = if (pages > pageCount && previous != null) page.projects.getOrNull(previous.projects.size) else null
            pageCount = pages
            if (page.copy(operationId = previous?.operationId ?: "") != previous) displaySelection(page, hint, firstNew)
            activity.render()
        }
    }

    fun displaySelection(page: PhoneControlReply.SelectionList, hint: PhoneCreationHint? = null,
        firstNew: PhoneSelectionProject? = null) {
        val suggested = hint?.takeIf { it.agent in page.agents }?.let { saved ->
            page.projects.singleOrNull { it.path == saved.path }
        }
        selectionProject = selectionProject?.takeIf { it in page.projects } ?: suggested
            ?: page.projects.singleOrNull()?.takeIf { page.nextAfter.isEmpty() }
        selectionAgent = selectionAgent?.takeIf { it in page.agents }
            ?: hint?.agent?.takeIf { suggested != null } ?: page.agents.singleOrNull()
        selectionPage = page
        showPicker(picker.takeIf { page.operateSessions && page.projects.isNotEmpty() && page.agents.isNotEmpty() }, firstNew)
    }

    private fun windowName(controller: String) =
        activity.getString(R.string.phone_selection_neovim, eligibleControllers.indexOf(controller) + 1)

    private fun showPicker(which: Picker?, firstNew: PhoneSelectionProject? = null) {
        picker = which
        val ui = sheet ?: PhoneSelectionSheet(activity).also { sheet = it }
        val page = selectionPage
        val controller = selectionController
        val project = selectionProject
        val agent = selectionAgent
        val title = when (which) {
            Picker.WINDOW -> R.string.phone_selection_windows
            Picker.PROJECT -> R.string.phone_selection_projects
            Picker.AGENT -> R.string.phone_selection_agents
            null -> R.string.phone_selection
        }
        ui.begin(title, if (which == null) null else ::back)
        when (which) {
            Picker.WINDOW -> for (id in eligibleControllers) {
                ui.row(windowName(id), selected = id == controller) {
                    selectionController = id
                    activity.withNetwork { refreshSelection() }
                }
            }
            Picker.PROJECT -> {
                for (choice in checkNotNull(page).projects) {
                    val row = ui.row(choice.folder(), choice.path, selected = choice == project) {
                        selectionProject = choice
                        notice = null
                        showPicker(null)
                    }
                    if (choice == firstNew) row.requestFocusFromTouch()
                }
                if (page.nextAfter.isNotEmpty()) ui.row(activity.getString(R.string.phone_selection_more)) {
                    activity.withNetwork { readSelectionProjects(page.controllerId, pageCount + 1, true) }
                }
            }
            Picker.AGENT -> for (choice in checkNotNull(page).agents) {
                ui.row(choice, selected = choice == agent) {
                    selectionAgent = choice
                    notice = null
                    showPicker(null)
                }
            }
            null -> {
                if (eligibleControllers.size > 1) ui.row(activity.getString(R.string.phone_selection_window),
                    controller?.let(::windowName) ?: activity.getString(R.string.phone_selection_windows)) {
                    showPicker(Picker.WINDOW)
                }
                if (controller == null || page != null && page.operateSessions && page.projects.isNotEmpty() && page.agents.isNotEmpty()) {
                    ui.row(activity.getString(R.string.phone_selection_project),
                        project?.path ?: activity.getString(R.string.phone_selection_projects), project?.folder(),
                        action = if (page == null) null else ({ showPicker(Picker.PROJECT) }))
                    ui.row(activity.getString(R.string.phone_selection_agent),
                        agent ?: activity.getString(R.string.phone_selection_agents),
                        action = if (page == null) null else ({ showPicker(Picker.AGENT) }))
                }
            }
        }
        ui.finish(which == null)
        redisplaySelection()
    }

    private fun PhoneSelectionProject.folder() = path.trimEnd('/').substringAfterLast('/').ifEmpty { "/" }

    fun redisplaySelection(message: Int? = null) {
        val ui = sheet ?: return
        if (picker != null) return
        if (message != null) notice = message
        val page = selectionPage
        val project = selectionProject
        val agent = selectionAgent
        val unavailable = when {
            failed -> R.string.phone_selection_failed
            selectionController == null -> R.string.home_create_note
            page == null -> R.string.phone_selection_loading
            !page.operateSessions -> R.string.phone_selection_read_only
            page.projects.isEmpty() -> R.string.phone_selection_empty
            page.agents.isEmpty() -> R.string.phone_selection_no_agents
            else -> null
        }
        fun refresh() = activity.withNetwork { refreshSelection() }
        if (unavailable != null || page == null || project == null || agent == null) {
            val retry = failed || unavailable == R.string.phone_selection_read_only ||
                unavailable == R.string.phone_selection_empty || unavailable == R.string.phone_selection_no_agents
            ui.message(unavailable ?: R.string.home_create_note)
            ui.openCreated(null)
            ui.primary(if (retry) R.string.phone_selection_retry else R.string.phone_selection_create, retry, ::refresh)
            return
        }
        val digest = phoneControlHex(MessageDigest.getInstance("SHA-256").digest(phoneControlCreatePayload(project.id, agent)))
        val related = reconciliation.pendingActions.filter { it.action == 51 &&
            it.receiverIdentity == authority.period?.grant?.receiverIdentity && it.payloadHash == digest }
        val unresolved = related.filter { action -> when (reconciliation.evidence[action.operationId]?.state) {
            PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED, PhoneActionState.REJECTED -> false
            PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reconciliation.reviewed
            else -> true
        } }
        val pending = unresolved.isNotEmpty() || !reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable
        val reviewFence = unresolved.isNotEmpty() && unresolved.all {
            reconciliation.evidence[it.operationId]?.state == PhoneActionState.FENCED_NO_EFFECT
        }
        val created = related.lastOrNull { action -> action.controllerId == page.controllerId &&
            reconciliation.evidence[action.operationId]?.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED) }
        ui.openCreated(if (created == null) null else ({ openCreatedSession(created, project, agent) }))
        val latest = related.mapNotNull { reconciliation.evidence[it.operationId] }.maxByOrNull { it.updatedAtMs }
        ui.message(when {
            activity.busy && !reconciliation.reconciliationLoaded -> R.string.phone_selection_creating
            reconciliation.reconciliationLoaded && !reconciliation.answerStorageAvailable -> R.string.phone_selection_storage
            reviewFence -> R.string.phone_selection_fenced
            pending -> R.string.phone_selection_create_pending
            latest?.state == PhoneActionState.REJECTED -> R.string.phone_selection_create_failed
            // A late confirmation replaces an earlier failure message.
            latest?.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED) -> R.string.home_create_note
            else -> notice ?: R.string.home_create_note
        })
        if (reviewFence) {
            ui.primary(R.string.phone_refresh, true, ::refresh)
        } else {
            ui.primary(R.string.phone_selection_create, !pending && authority.canRequestSessionActions) {
                createSelectedSession(page.controllerId, project, agent)
            }
        }
    }

    private fun createSelectedSession(controller: String, project: PhoneSelectionProject, agent: String) {
        val current = authority.period ?: return
        val pairing = PairingStore(activity.applicationContext)
        val revision = binding
        if (revision == null || revision != pairing.binding()) {
            activity.lockWorkspace(preserveAct = false)
            return
        }
        val local = activity.offline.offlineKey
        val unchanged = PhoneControlStore(activity).grantGuard()
        fun valid() = activity.foreground && pairing.binding() == revision && unchanged() &&
            current.isActive(SystemClock.elapsedRealtime())
        notice = null
        authority.actTask({ act, maySend ->
            val result = activity.client.createSession(act, controller, project.id, agent, activity.pendingActionsStore,
                SystemClock.elapsedRealtime()) { maySend() && valid() }
            val key = local?.key()
            if (result is PhoneControlResult.Value && key != null && valid() &&
                result.value.record?.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED)) {
                // A failed preference write cannot undo a confirmed creation or make it retryable.
                offlineResult {
                    PhoneControlResult.Value(activity.offlineStore.rememberCreation(current.grant.receiverIdentity,
                        revision, key, PhoneCreationHint(project.path, agent)))
                }
            }
            result
        }, { outcome ->
            if (activity.foreground && showingSelection) {
                if (outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED)) activity.showFailure(outcome)
                else activity.render(R.string.phone_selection_create_failed)
                reconciliation.scheduleReconciliation(0)
            }
        }, reviewCurrent = {
            valid() && showingSelection && selectionController == controller && selectionProject == project && selectionAgent == agent
        }, before = { reconciliation.reconciliationLoaded = false }) { attempt, _ ->
            activity.busy = false
            if (!showingSelection || !valid() || authority.period !== current) return@actTask
            reconciliation.rememberAttempt(attempt)
            if (attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                activity.lockWorkspace()
                activity.showFailure(requireNotNull(attempt.outcome))
                return@actTask
            }
            if (attempt.record?.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED)) {
                openCreatedSession(attempt.pending, project, agent)
            } else {
                activity.render(if (attempt.record?.state == PhoneActionState.REJECTED) R.string.phone_selection_create_failed else null)
            }
            reconciliation.scheduleReconciliation(0)
        }
    }

    private fun openCreatedSession(action: PendingPhoneAction, project: PhoneSelectionProject, agent: String) {
        val current = authority.period ?: return
        if (!activity.foreground || !showingSelection || selectionController != action.controllerId ||
            selectionProject != project || selectionAgent != agent || !current.isActive(SystemClock.elapsedRealtime())) return
        if (binding == null || PairingStore(activity).binding() != binding) {
            activity.lockWorkspace(preserveAct = false)
            return
        }
        activity.closeMenu()
        val createdTarget = PhoneControlTarget(action.controllerId, action.subjectId)
        sessionScreen.selectCreatedTarget(createdTarget, PhoneOfflineSource(current.grant.receiverIdentity, createdTarget,
            activity.getString(R.string.phone_open_session), agent, project.path))
        sessionScreen.readTarget()
    }
}

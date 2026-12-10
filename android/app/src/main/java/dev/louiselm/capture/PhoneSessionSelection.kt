package dev.louiselm.capture

import android.os.SystemClock
import android.view.View
import android.widget.Button
import android.widget.TextView
import java.security.MessageDigest

/** Owns the controller/project/Agent selection and explicit Session creation screen. */
internal class PhoneSessionSelection(private val activity: PhoneControlActivity) {
    private val authority get() = activity.authority
    private val reconciliation get() = activity.reconciliation
    private val sessionScreen get() = activity.sessionScreen

    var showingSelection = false
        private set
    private var selectionController: String? = null
    private var selectionControllerAfter: String? = null
    private var selectionAfter: String? = null
    private var selectionProject: PhoneSelectionProject? = null
    private var selectionAgent: String? = null
    private var selectionPage: PhoneControlReply.SelectionList? = null

    fun resetChoice() {
        selectionProject = null
        selectionAgent = null
        selectionPage = null
    }

    fun clearProjectAndAgent() {
        selectionProject = null
        selectionAgent = null
    }

    fun clearSelection() {
        showingSelection = false
        selectionController = null
        selectionControllerAfter = null
        selectionAfter = null
        selectionProject = null
        selectionAgent = null
        selectionPage = null
    }

    fun showSelection() {
        showingSelection = true
        selectionController = null
        selectionControllerAfter = null
        selectionAfter = null
        selectionProject = null
        selectionAgent = null
        selectionPage = null
        sessionScreen.browsePage = null
        refreshSelection()
    }

    fun refreshSelection(interaction: Boolean = true) {
        val controller = selectionController
        if (controller == null) readSelectionControllers(if (interaction) null else selectionControllerAfter, interaction)
        else readSelectionProjects(controller, if (interaction) null else selectionAfter, interaction)
    }

    private fun readSelectionControllers(after: String? = null, interaction: Boolean = true) {
        val current = authority.period ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: run { activity.lockWorkspace(preserveAct = false); return }
        selectionProject = null
        selectionAgent = null
        selectionPage = null
        selectionControllerAfter = after
        activity.conversation.removeAllViews()
        authority.task({ maySend -> activity.client.listControllers(current, SystemClock.elapsedRealtime(), after = after,
            interaction = interaction) {
            activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
        } }, { outcome -> if (activity.foreground) activity.showFailure(outcome) }) { page, _ ->
            activity.busy = false
            if (!activity.foreground || !showingSelection || selectionController != null) return@task
            val now = SystemClock.elapsedRealtime()
            val bindingChanged = pairing.binding() != binding
            if (bindingChanged || authority.period !== current ||
                !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                if (bindingChanged) activity.lockWorkspace(preserveAct = false)
                else activity.renewReadWorkspace()
                return@task
            }
            authority.scheduleExpiry()
            sessionScreen.scheduleRefresh()
            activity.render()
            activity.conversation.removeAllViews()
            activity.conversation.visibility = View.VISIBLE
            for ((index, controller) in page.controllers.withIndex()) activity.conversation.addView(Button(activity).apply {
                text = activity.getString(R.string.phone_selection_neovim, index + 1)
                setOnClickListener { activity.withNetwork { readSelectionProjects(controller) } }
            })
            if (page.nextAfter.isNotEmpty()) activity.conversation.addView(Button(activity).apply {
                setText(R.string.phone_selection_more)
                setOnClickListener { activity.withNetwork { readSelectionControllers(page.nextAfter) } }
            })
        }
    }

    private fun readSelectionProjects(controller: String, after: String? = null, interaction: Boolean = true) {
        val current = authority.period ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: run { activity.lockWorkspace(preserveAct = false); return }
        val previousProject = if (interaction) null else selectionProject
        val previousAgent = if (interaction) null else selectionAgent
        selectionController = controller
        selectionAfter = after
        selectionProject = null
        selectionAgent = null
        selectionPage = null
        activity.conversation.removeAllViews()
        authority.task({ maySend -> activity.client.listSelection(current, SystemClock.elapsedRealtime(), controller, after = after,
            interaction = interaction) {
            activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
        } }, { outcome -> if (activity.foreground) activity.showFailure(outcome) }) { page, _ ->
            activity.busy = false
            if (!activity.foreground || !showingSelection || selectionController != controller) return@task
            val now = SystemClock.elapsedRealtime()
            val bindingChanged = pairing.binding() != binding
            if (bindingChanged || authority.period !== current ||
                !(if (interaction) current.confirmInteraction(now) else current.isActive(now))) {
                if (bindingChanged) activity.lockWorkspace(preserveAct = false)
                else activity.renewReadWorkspace()
                return@task
            }
            selectionProject = page.projects.firstOrNull { it == previousProject }
            selectionAgent = previousAgent?.takeIf { selectionProject != null && it in page.agents }
            if (interaction) reconciliation.pendingActions.filter { it.action == 51 &&
                reconciliation.evidence[it.operationId]?.state == PhoneActionState.FENCED_NO_EFFECT
            }.forEach { reconciliation.markReviewed(it.operationId) }
            authority.scheduleExpiry()
            sessionScreen.scheduleRefresh()
            activity.render()
            displaySelection(page)
        }
    }

    fun redisplaySelection() {
        selectionPage?.let(::displaySelection)
    }

    fun displaySelection(page: PhoneControlReply.SelectionList) {
        selectionPage = page
        activity.conversation.removeAllViews()
        activity.conversation.visibility = View.VISIBLE
        if (!page.operateSessions) activity.conversation.addView(TextView(activity).apply { setText(R.string.phone_selection_read_only) })
        if (page.projects.isEmpty() || page.agents.isEmpty()) {
            activity.conversation.addView(TextView(activity).apply { setText(R.string.phone_selection_empty) })
        }
        val selectedProject = selectionProject
        val selectedAgent = selectionAgent
        if (selectedProject != null && selectedAgent != null) activity.conversation.addView(TextView(activity).apply {
            text = activity.getString(R.string.phone_selection_selected, selectedProject.path, selectedAgent)
        })
        if (page.projects.isNotEmpty()) activity.conversation.addView(TextView(activity).apply { setText(R.string.phone_selection_projects) })
        for (project in page.projects) activity.conversation.addView(Button(activity).apply {
            text = project.path
            setOnClickListener {
                selectionProject = project
                selectionAgent = null
                displaySelection(page)
            }
        })
        if (selectedProject != null && page.agents.isNotEmpty()) {
            activity.conversation.addView(TextView(activity).apply { setText(R.string.phone_selection_agents) })
            for (agent in page.agents) activity.conversation.addView(Button(activity).apply {
                text = agent
                setOnClickListener { selectionAgent = agent; displaySelection(page) }
            })
        }
        if (page.operateSessions && selectedProject != null && selectedAgent != null) {
            val digest = phoneControlHex(MessageDigest.getInstance("SHA-256")
                .digest(phoneControlCreatePayload(selectedProject.id, selectedAgent)))
            val related = reconciliation.pendingActions.filter { it.action == 51 && it.receiverIdentity == authority.period?.grant?.receiverIdentity &&
                it.payloadHash == digest }
            val unresolved = related.any { action -> when (reconciliation.evidence[action.operationId]?.state) {
                PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED, PhoneActionState.REJECTED -> false
                PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reconciliation.reviewed
                else -> true
            } }
            if (unresolved || !reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable) activity.conversation.addView(TextView(activity).apply {
                setText(R.string.phone_selection_create_pending)
            })
            val created = related.lastOrNull { action -> action.controllerId == page.controllerId &&
                reconciliation.evidence[action.operationId]?.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED) }
            if (created != null) activity.conversation.addView(Button(activity).apply {
                setText(R.string.phone_selection_open_created)
                setOnClickListener { openCreatedSession(created, selectedProject, selectedAgent) }
            })
            activity.conversation.addView(Button(activity).apply {
                setText(R.string.phone_selection_create)
                isEnabled = !activity.busy && !unresolved && reconciliation.reconciliationLoaded && reconciliation.answerStorageAvailable && authority.canRequestSessionActions
                setOnClickListener { createSelectedSession(page.controllerId, selectedProject, selectedAgent) }
            })
        }
        if (page.nextAfter.isNotEmpty()) activity.conversation.addView(Button(activity).apply {
            setText(R.string.phone_selection_more)
            setOnClickListener { activity.withNetwork { readSelectionProjects(page.controllerId, page.nextAfter) } }
        })
    }

    private fun createSelectedSession(controller: String, project: PhoneSelectionProject, agent: String) {
        val current = authority.period ?: return
        val binding = PairingStore(activity.applicationContext).binding() ?: run { activity.lockWorkspace(preserveAct = false); return }
        authority.actTask({ act, maySend -> activity.client.createSession(act, controller, project.id, agent, activity.pendingActionsStore, SystemClock.elapsedRealtime()) {
            activity.foreground && maySend() && PairingStore(activity.applicationContext).binding() == binding && current.isActive(SystemClock.elapsedRealtime())
        } }, { outcome -> if (activity.foreground) { activity.showFailure(outcome); reconciliation.scheduleReconciliation(0) } },
            before = { reconciliation.reconciliationLoaded = false }) { attempt, _ ->
            activity.busy = false
            if (!activity.foreground || authority.period !== current || PairingStore(activity.applicationContext).binding() != binding ||
                !current.isActive(SystemClock.elapsedRealtime())) return@actTask
            reconciliation.rememberAttempt(attempt)
            if (attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                activity.lockWorkspace()
                activity.showFailure(requireNotNull(attempt.outcome))
                return@actTask
            }
            if (attempt.record?.state in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED)) {
                openCreatedSession(attempt.pending, project, agent)
            } else {
                activity.render(R.string.phone_selection_create_pending)
                selectionPage?.let { displaySelection(it) }
            }
            reconciliation.scheduleReconciliation(0)
        }
    }

    private fun openCreatedSession(action: PendingPhoneAction, project: PhoneSelectionProject, agent: String) {
        val current = authority.period ?: return
        if (!activity.foreground || !showingSelection || selectionController != action.controllerId ||
            selectionProject != project || selectionAgent != agent || !current.isActive(SystemClock.elapsedRealtime())) return
        clearSelection()
        val createdTarget = PhoneControlTarget(action.controllerId, action.subjectId)
        sessionScreen.selectCreatedTarget(createdTarget, PhoneOfflineSource(current.grant.receiverIdentity, createdTarget,
            activity.getString(R.string.phone_open_session), agent, project.path))
        sessionScreen.readTarget()
    }
}

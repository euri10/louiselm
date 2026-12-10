package dev.louiselm.capture

import android.os.SystemClock
import android.text.InputFilter
import android.view.View
import android.widget.Button
import android.widget.CheckBox
import android.widget.CompoundButton
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.RadioButton
import android.widget.RadioGroup
import android.widget.TextView
import org.json.JSONArray
import org.json.JSONObject

private data class PhoneQuestionInput(
    val question: PhoneControlEntry.Question, val choices: List<CompoundButton>, val notes: EditText, val clear: Button?,
)
private data class PhoneQuestionCard(
    val target: PhoneControlTarget, val revision: Long, val inputs: List<PhoneQuestionInput>,
    val answer: Button, val unanswered: Button, val cancel: Button, val partial: List<Button>, val warning: TextView,
)
private data class PhonePermissionCard(
    val target: PhoneControlTarget, val revision: Long, val permission: PhoneCurrentPermission,
    val choices: RadioGroup, val button: Button,
)
private data class PhonePlanCard(
    val target: PhoneControlTarget, val revision: Long, val plan: PhoneControlEntry.Plan,
    val choices: RadioGroup, val feedback: EditText, val button: Button,
)

private fun answerableQuestions(questions: List<PhoneControlEntry.Question>, current: PhoneCurrentInteractions): Boolean =
    !current.incomplete && questions.isNotEmpty() && questions.all { question ->
        !question.truncated && question.question.isNotBlank() && question.mode == questions.first().mode &&
            question.options.size <= 50 && question.options.all { it.label.isNotBlank() } &&
            question.options.map { it.label }.distinct().size == question.options.size
    } && questions.map { it.question }.distinct().size == questions.size &&
        questions.zipWithNext().all { (left, right) -> right.seq == left.seq + 1 } &&
        current.entries.none { it is PhoneControlEntry.Plan && it.requestId == questions.first().requestId }

/** Owns the rendered current permission, question and plan cards and their answer submissions. */
internal class PhoneAnswerCards(private val activity: PhoneControlActivity) {
    private val actionHistory get() = activity.actionHistory
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val reconciliation get() = activity.reconciliation
    private val runReview get() = activity.runReview
    private val sessionScreen get() = activity.sessionScreen
    private val sessionSelection get() = activity.sessionSelection
    private val voice get() = activity.voice

    private lateinit var answerStatus: TextView
    private val questionCards = mutableListOf<PhoneQuestionCard>()
    private val permissionCards = mutableListOf<PhonePermissionCard>()
    private val planCards = mutableListOf<PhonePlanCard>()
    private var answerNotice: Int? = null
    private var answerNoticeTarget: PhoneControlTarget? = null

    fun clearNotice() {
        answerNotice = null
        answerNoticeTarget = null
    }

    fun clearCards() {
        questionCards.clear()
        permissionCards.clear()
        planCards.clear()
    }

    fun clearQuestionAndPlanCards() {
        questionCards.clear()
        planCards.clear()
    }

    fun hideAnswerStatus() {
        answerStatus.visibility = View.GONE
    }

    fun addAnswerStatus(add: (View) -> Unit) {
        answerStatus = TextView(activity)
        add(answerStatus)
    }

    fun renderAnswerStatus(unlocked: Boolean) {
        val answers = relatedAnswers()
        val notice = if (answerNoticeTarget == sessionScreen.target) answerNotice else null
        val answerable = sessionScreen.sessionPage?.currentInteractions?.let { current ->
            current.entries.filterIsInstance<PhoneControlEntry.Question>().groupBy { it.requestId }.values.any { answerableQuestions(it, current) } ||
                (!current.incomplete && current.entries.any { it is PhoneControlEntry.Plan && !it.truncated })
        } == true && runReview.linkedRunSession == null
        val answerMessage = when {
            !reconciliation.answerStorageAvailable && reconciliation.reconciliationLoaded && answerable -> R.string.phone_answer_storage_unavailable
            answers.any { reconciliation.evidence[it.operationId]?.state !in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED, PhoneActionState.FENCED_NO_EFFECT) } ->
                notice ?: R.string.phone_answer_unknown
            answers.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.FENCED_NO_EFFECT && it.operationId !in reconciliation.reviewed } -> R.string.phone_answer_review
            answers.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.ACCEPTED ||
                reconciliation.evidence[it.operationId]?.state == PhoneActionState.COMPLETED } -> R.string.phone_answer_accepted
            answers.isNotEmpty() -> R.string.phone_answer_fenced
            else -> notice
        }
        answerStatus.visibility = if (activity.foreground && unlocked && sessionScreen.target != null && sessionScreen.sessionPage != null && !offline.showingOffline &&
            !composer.showingDrafts && !sessionSelection.showingSelection && !actionHistory.showingActionHistory &&
            !runReview.showingPrepared && !runReview.showingRuns && !voice.showingVoice && answerMessage != null) View.VISIBLE else View.GONE
        if (answerMessage != null) answerStatus.setText(answerMessage)
    }

    fun addInteraction(page: PhoneControlReply.SessionPage, entry: PhoneControlEntry, current: PhoneCurrentInteractions? = null, line: (String) -> TextView) {
        when (entry) {
            is PhoneControlEntry.Question -> {
                line(activity.getString(R.string.phone_question, entry.seq, entry.question))
                if (entry.multiSelect) line(activity.getString(R.string.phone_question_multiple))
                for (option in entry.options) line(activity.getString(R.string.phone_option, option.label, option.description, option.preview))
            }
            is PhoneControlEntry.Plan -> {
                line(activity.getString(R.string.phone_plan, entry.seq, entry.text))
                val selected = sessionScreen.target
                if (current != null && !current.incomplete && !entry.truncated && selected != null && runReview.linkedRunSession == null) {
                    val choices = RadioGroup(activity).apply { orientation = LinearLayout.VERTICAL }
                    for (label in listOf(R.string.phone_plan_approve, R.string.phone_plan_changes, R.string.phone_plan_abandon)) {
                        choices.addView(RadioButton(activity).apply { id = View.generateViewId(); setText(label) })
                    }
                    val feedback = EditText(activity).apply {
                        setHint(R.string.phone_plan_feedback)
                        filters = arrayOf(InputFilter.LengthFilter(500))
                    }
                    val feedbackNotice = activity.textDrafts.bind(feedback,
                        activity.textDrafts.template(selected, PhoneDraftEditor(PhoneDraftInput.PLAN, entry.seq.toString())))
                    val answer = Button(activity).apply { setText(R.string.phone_answer) }
                    val card = PhonePlanCard(selected, page.revision, entry, choices, feedback, answer)
                    planCards.add(card)
                    choices.setOnCheckedChangeListener { _, _ -> updateAnswerControls() }
                    answer.setOnClickListener { activity.withNetwork { answerPlan(card) } }
                    activity.conversation.addView(choices)
                    activity.conversation.addView(feedback)
                    activity.conversation.addView(feedbackNotice)
                    activity.conversation.addView(answer)
                }
            }
            else -> Unit // The validated current-state field admits only questions and plans.
        }
    }

    private fun addQuestionSet(page: PhoneControlReply.SessionPage, questions: List<PhoneControlEntry.Question>, selected: PhoneControlTarget) {
        val panel = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL }
        val inputs = mutableListOf<PhoneQuestionInput>()
        for (question in questions) {
            panel.addView(TextView(activity).apply { text = activity.getString(R.string.phone_question, question.seq, question.question); textSize = 16f })
            if (question.multiSelect) panel.addView(TextView(activity).apply { setText(R.string.phone_question_multiple) })
            val choices = mutableListOf<CompoundButton>()
            val group = if (question.multiSelect) null else RadioGroup(activity).apply { orientation = LinearLayout.VERTICAL }
            for (option in question.options) {
                val choice: CompoundButton = if (question.multiSelect) CheckBox(activity) else RadioButton(activity)
                choice.id = View.generateViewId()
                choice.text = activity.getString(R.string.phone_option, option.label, option.description, option.preview)
                choice.setOnCheckedChangeListener { _, _ -> updateAnswerControls() }
                choices.add(choice)
                if (group == null) panel.addView(choice) else group.addView(choice)
            }
            if (group != null) panel.addView(group)
            val clear = if (group != null && choices.isNotEmpty()) Button(activity).apply {
                setText(R.string.phone_question_clear)
                setOnClickListener { group.clearCheck() }
                panel.addView(this)
            } else null
            val notes = EditText(activity).apply {
                setHint(R.string.phone_question_notes)
                filters = arrayOf(InputFilter.LengthFilter(4000))
            }
            panel.addView(notes)
            panel.addView(activity.textDrafts.bind(notes,
                activity.textDrafts.template(selected, PhoneDraftEditor(PhoneDraftInput.QUESTION, question.seq.toString())),
                ::updateAnswerControls))
            inputs.add(PhoneQuestionInput(question, choices, notes, clear))
        }
        val answer = Button(activity).apply { setText(R.string.phone_answer) }
        val unanswered = Button(activity).apply { setText(R.string.phone_question_unanswered) }
        val cancel = Button(activity).apply { setText(R.string.phone_question_cancel) }
        val partial = if (questions.first().mode == "plan") listOf(
            Button(activity).apply { setText(R.string.phone_question_discuss) },
            Button(activity).apply { setText(R.string.phone_question_skip) },
        ) else emptyList()
        val warning = TextView(activity).apply { setText(R.string.phone_question_too_large) }
        val card = PhoneQuestionCard(selected, page.revision, inputs, answer, unanswered, cancel, partial, warning)
        questionCards.add(card)
        answer.setOnClickListener { activity.withNetwork { answerQuestions(card, answer, "accepted") } }
        unanswered.setOnClickListener { activity.withNetwork { answerQuestions(card, unanswered, "accepted") } }
        cancel.setOnClickListener { activity.withNetwork { answerQuestions(card, cancel, "cancelled") } }
        if (partial.isNotEmpty()) {
            partial[0].setOnClickListener { activity.withNetwork { answerQuestions(card, partial[0], "chat_about_this") } }
            partial[1].setOnClickListener { activity.withNetwork { answerQuestions(card, partial[1], "skip_interview") } }
        }
        panel.addView(warning)
        panel.addView(answer)
        panel.addView(unanswered)
        if (partial.isNotEmpty()) panel.addView(TextView(activity).apply { setText(R.string.phone_question_partial_notes) })
        partial.forEach { panel.addView(it) }
        panel.addView(cancel)
        activity.conversation.addView(panel)
    }

    fun addCurrentInteractions(page: PhoneControlReply.SessionPage, line: (String) -> TextView) {
        fun value(text: String) = text.ifEmpty { activity.getString(R.string.phone_setting_unavailable) }
        page.currentPermission?.let { permission ->
            line(activity.getString(R.string.phone_current_permission, value(permission.title)))
            val selected = sessionScreen.target
            if (selected != null && runReview.linkedRunSession == null && !permission.incomplete &&
                permission.options.size in 1..50) {
                val choices = RadioGroup(activity).apply { orientation = LinearLayout.VERTICAL }
                for (option in permission.options) choices.addView(RadioButton(activity).apply {
                    id = View.generateViewId()
                    text = activity.getString(R.string.phone_permission_option, value(option))
                })
                val answer = Button(activity).apply { setText(R.string.phone_answer) }
                val card = PhonePermissionCard(selected, page.revision, permission, choices, answer)
                permissionCards.add(card)
                choices.setOnCheckedChangeListener { _, _ -> updateAnswerControls() }
                answer.setOnClickListener { activity.withNetwork { answerPermission(card) } }
                activity.conversation.addView(choices)
                activity.conversation.addView(answer)
            } else for (option in permission.options) line(activity.getString(R.string.phone_permission_option, value(option)))
            if (permission.incomplete) line(activity.getString(R.string.phone_permission_incomplete))
        }
        page.currentInteractions?.let { current ->
            line(activity.getString(R.string.phone_current_interactions))
            val groups = current.entries.filterIsInstance<PhoneControlEntry.Question>().groupBy { it.requestId }
            val seen = mutableSetOf<String>()
            for (entry in current.entries) {
                if (entry !is PhoneControlEntry.Question) {
                    addInteraction(page, entry, current, line)
                } else if (seen.add(entry.requestId)) {
                    val questions = requireNotNull(groups[entry.requestId])
                    val selected = sessionScreen.target
                    if (selected != null && runReview.linkedRunSession == null && answerableQuestions(questions, current)) {
                        addQuestionSet(page, questions, selected)
                    } else {
                        questions.forEach { addInteraction(page, it, line = line) }
                        if (!current.incomplete) line(activity.getString(R.string.phone_question_unavailable))
                    }
                }
            }
            if (current.incomplete) line(activity.getString(R.string.phone_interaction_incomplete))
        }
    }

    fun relatedAnswers(): List<PendingPhoneAction> {
        val selected = sessionScreen.target ?: return emptyList()
        val receiver = authority.period?.grant?.receiverIdentity ?: return emptyList()
        return reconciliation.pendingActions.filter { it.action == 4 && it.receiverIdentity == receiver &&
            it.controllerId == selected.controllerId && it.subjectId == selected.subjectId }
    }

    private fun questionAvailable(card: PhoneQuestionCard): Boolean {
        val page = sessionScreen.sessionPage ?: return false
        if (!activity.foreground || activity.busy || offline.showingOffline || composer.showingDrafts || sessionSelection.showingSelection || actionHistory.showingActionHistory ||
            runReview.showingPrepared || runReview.showingRuns || voice.showingVoice || runReview.linkedRunSession != null || sessionScreen.target != card.target ||
            page.revision != card.revision || page.currentInteractions?.let { current ->
                val questions = card.inputs.map { it.question }
                current.entries.filterIsInstance<PhoneControlEntry.Question>().filter { it.requestId == questions.first().requestId } == questions &&
                    answerableQuestions(questions, current)
            } != true ||
            authority.period?.isActive(SystemClock.elapsedRealtime()) != true ||
            !reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable) return false
        return relatedAnswers().none { action ->
            when (reconciliation.evidence[action.operationId]?.state) {
                PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reconciliation.reviewed
                PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED -> action.expectedRevision == card.revision
                else -> true
            }
        }
    }

    fun updateAnswerControls() {
        for (card in questionCards) {
            val available = questionAvailable(card)
            val answered = card.inputs.any { input -> input.notes.text.isNotEmpty() || input.choices.any { it.isChecked } }
            val fits = try {
                phoneControlInteractionPayload(card.inputs.first().question.seq, questionResponse(card, "accepted"))
                true
            } catch (_: IllegalArgumentException) { false }
            for (input in card.inputs) {
                input.notes.isEnabled = activity.foreground && activity.textDrafts.available
                input.choices.forEach { it.isEnabled = available }
                input.clear?.isEnabled = available && input.choices.any { it.isChecked }
            }
            card.warning.visibility = if (available && !fits) View.VISIBLE else View.GONE
            card.answer.isEnabled = available && answered && fits
            card.unanswered.isEnabled = available && !answered
            card.cancel.isEnabled = available
            card.partial.forEach { it.isEnabled = available && fits }
        }
        for (card in permissionCards) {
            val available = permissionAvailable(card)
            for (index in 0 until card.choices.childCount) card.choices.getChildAt(index).isEnabled = available
            card.button.isEnabled = available && card.choices.checkedRadioButtonId != View.NO_ID
        }
        for (card in planCards) {
            val available = planAvailable(card)
            for (index in 0 until card.choices.childCount) card.choices.getChildAt(index).isEnabled = available
            card.feedback.isEnabled = activity.foreground && activity.textDrafts.available &&
                card.choices.checkedRadioButtonId == card.choices.getChildAt(1).id
            card.button.isEnabled = available && card.choices.checkedRadioButtonId != View.NO_ID
        }
    }

    private fun planAvailable(card: PhonePlanCard): Boolean {
        val page = sessionScreen.sessionPage ?: return false
        if (!activity.foreground || activity.busy || offline.showingOffline || composer.showingDrafts || sessionSelection.showingSelection || actionHistory.showingActionHistory ||
            runReview.showingPrepared || runReview.showingRuns || voice.showingVoice || runReview.linkedRunSession != null || sessionScreen.target != card.target ||
            page.revision != card.revision || page.currentInteractions?.let {
                !it.incomplete && !card.plan.truncated && card.plan in it.entries
            } != true || authority.period?.isActive(SystemClock.elapsedRealtime()) != true ||
            !reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable) return false
        return relatedAnswers().none { action ->
            when (reconciliation.evidence[action.operationId]?.state) {
                PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reconciliation.reviewed
                PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED -> action.expectedRevision == card.revision
                else -> true
            }
        }
    }

    private fun answerPlan(card: PhonePlanCard) {
        if (!card.button.isEnabled || !planAvailable(card)) return
        val selected = (0 until card.choices.childCount).firstOrNull {
            card.choices.getChildAt(it).id == card.choices.checkedRadioButtonId
        } ?: return
        val response = JSONObject().put("outcome", listOf("approved", "cancelled", "abandoned")[selected])
        val snapshot = if (selected == 1 && card.feedback.text.isNotEmpty()) {
            val saved = activity.textDrafts.snapshot(card.feedback) ?: run {
                activity.render(R.string.phone_draft_save_failed)
                return
            }
            response.put("feedback", saved.draft.text)
            saved
        } else null
        submitInteraction(card.target, card.revision, card.plan.seq, response, listOfNotNull(snapshot))
    }

    private fun submitInteraction(requested: PhoneControlTarget, revision: Long, sequence: Long, response: JSONObject,
        snapshots: List<PhoneTextSnapshot> = emptyList()) {
        val current = authority.period ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: run {
            activity.lockWorkspace(preserveAct = false)
            activity.render(R.string.phone_unavailable)
            return
        }
        val local = composer.draftKey
        authority.actTask({ act, maySend ->
            when (val submitted = activity.textDrafts.references(snapshots, local)) {
                is PhoneControlResult.Failure -> submitted
                is PhoneControlResult.Value -> activity.client.answerInteraction(act, requested, revision, sequence,
                    response, activity.pendingActionsStore, SystemClock.elapsedRealtime(), submitted.value) {
                    activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime())
                }
            }
        }, { outcome ->
            if (!activity.foreground) return@actTask
            if (outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                activity.lockWorkspace()
                activity.showFailure(outcome)
                return@actTask
            }
            answerNotice = when (outcome) {
                PhoneControlOutcome.STALE_SUBJECT -> R.string.phone_answer_retired
                PhoneControlOutcome.OUT_OF_SCOPE -> R.string.phone_answer_out_of_scope
                else -> R.string.phone_answer_unknown
            }
            activity.render()
            reconciliation.scheduleReconciliation(0)
        }, before = {
            answerNoticeTarget = requested
            answerNotice = R.string.phone_answer_checking
            reconciliation.invalidateAvailability()
        }) { attempt, _ ->
            activity.busy = false
            if (!activity.foreground || authority.period !== current || pairing.binding() != binding || !current.isActive(SystemClock.elapsedRealtime())) return@actTask
            reconciliation.rememberAttempt(attempt)
            answerNotice = when (attempt.outcome) {
                null -> R.string.phone_answer_checking
                PhoneControlOutcome.STALE_SUBJECT -> R.string.phone_answer_retired
                PhoneControlOutcome.OUT_OF_SCOPE -> R.string.phone_answer_out_of_scope
                else -> R.string.phone_answer_unknown
            }
            if (attempt.outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                activity.lockWorkspace()
                activity.showFailure(requireNotNull(attempt.outcome))
                return@actTask
            }
            activity.render()
            reconciliation.scheduleReconciliation(0)
        }
    }

    private fun permissionAvailable(card: PhonePermissionCard): Boolean {
        val page = sessionScreen.sessionPage ?: return false
        if (!activity.foreground || activity.busy || offline.showingOffline || composer.showingDrafts || sessionSelection.showingSelection || actionHistory.showingActionHistory ||
            runReview.showingPrepared || runReview.showingRuns || voice.showingVoice || runReview.linkedRunSession != null || sessionScreen.target != card.target ||
            page.revision != card.revision || page.currentPermission != card.permission ||
            card.permission.incomplete || card.permission.options.size !in 1..50 ||
            authority.period?.isActive(SystemClock.elapsedRealtime()) != true ||
            !reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable) return false
        return relatedAnswers().none { action ->
            when (reconciliation.evidence[action.operationId]?.state) {
                PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reconciliation.reviewed
                PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED -> action.expectedRevision == card.revision
                else -> true
            }
        }
    }

    private fun answerPermission(card: PhonePermissionCard) {
        if (!card.button.isEnabled || !permissionAvailable(card)) return
        val current = authority.period ?: return
        val requested = card.target
        val revision = card.revision
        val option = (0 until card.choices.childCount).firstOrNull {
            card.choices.getChildAt(it).id == card.choices.checkedRadioButtonId
        }?.plus(1) ?: return
        val pairing = PairingStore(activity.applicationContext)
        authority.actTask({ act, maySend ->
            activity.client.answerQuestion(act, requested, revision, revision, option, activity.pendingActionsStore,
                SystemClock.elapsedRealtime()) {
                activity.foreground && maySend() && pairing.binding() != null && current.isActive(SystemClock.elapsedRealtime())
            }
        }, { outcome ->
            if (!activity.foreground) return@actTask
            if (outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                activity.lockWorkspace()
                activity.showFailure(outcome)
                return@actTask
            }
            answerNotice = when (outcome) {
                PhoneControlOutcome.STALE_SUBJECT -> R.string.phone_answer_retired
                PhoneControlOutcome.OUT_OF_SCOPE -> R.string.phone_answer_out_of_scope
                else -> R.string.phone_answer_unknown
            }
            activity.render()
            reconciliation.scheduleReconciliation(0)
        }, before = {
            answerNoticeTarget = requested
            answerNotice = R.string.phone_answer_checking
            reconciliation.invalidateAvailability()
        }) { attempt, _ ->
            activity.busy = false
            if (!activity.foreground || authority.period !== current || !current.isActive(SystemClock.elapsedRealtime())) return@actTask
            reconciliation.rememberPending(attempt.pending)
            answerNotice = when (attempt.outcome) {
                null -> R.string.phone_answer_checking
                PhoneControlOutcome.STALE_SUBJECT -> R.string.phone_answer_retired
                PhoneControlOutcome.OUT_OF_SCOPE -> R.string.phone_answer_out_of_scope
                else -> R.string.phone_answer_unknown
            }
            activity.render()
            reconciliation.scheduleReconciliation(0)
        }
    }

    private fun questionResponse(card: PhoneQuestionCard, outcome: String): JSONObject {
        val result = JSONObject().put("outcome", outcome)
        if (outcome != "cancelled") {
            val selections = JSONArray()
            for (input in card.inputs) {
                val options = JSONArray()
                input.choices.forEachIndexed { index, choice -> if (choice.isChecked) options.put(index + 1) }
                val selection = JSONObject().put("options", options)
                if (input.notes.text.isNotEmpty()) selection.put("notes", input.notes.text.toString())
                selections.put(selection)
            }
            result.put("selections", selections)
        }
        return result
    }

    private fun answerQuestions(card: PhoneQuestionCard, button: Button, outcome: String) {
        if (!button.isEnabled || !questionAvailable(card)) return
        val snapshots = mutableListOf<PhoneTextSnapshot>()
        // Partial/cancel outcomes omit notes at the native owner; they cannot consume those drafts.
        if (outcome == "accepted") for (input in card.inputs) if (input.notes.text.isNotEmpty()) {
            val draft = activity.textDrafts.snapshot(input.notes) ?: run {
                activity.render(R.string.phone_draft_save_failed)
                return
            }
            snapshots.add(draft)
        }
        submitInteraction(card.target, card.revision, card.inputs.first().question.seq, questionResponse(card, outcome), snapshots)
    }
}

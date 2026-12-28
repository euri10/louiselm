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
import java.security.MessageDigest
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
private data class PhoneAnswerNotice(val target: PhoneControlTarget, val message: Int, val operationId: String? = null)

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
    private val sessionScreen get() = activity.sessionScreen
    private val sessionSelection get() = activity.sessionSelection
    private val voice get() = activity.voice

    private lateinit var answerStatus: TextView
    private val questionCards = mutableListOf<PhoneQuestionCard>()
    private val permissionCards = mutableListOf<PhonePermissionCard>()
    private val planCards = mutableListOf<PhonePlanCard>()
    private var answerNotice: PhoneAnswerNotice? = null

    fun clearNotice() {
        answerNotice = null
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

    private fun renderAnswerStatus() {
        if (!activity.foreground || !activity.deviceUsable() || authority.period?.isActive(SystemClock.elapsedRealtime()) != true ||
            sessionScreen.target == null || sessionScreen.sessionPage == null || offline.showingOffline || composer.showingDrafts ||
            sessionSelection.showingSelection || actionHistory.showingActionHistory ||
            voice.showingVoice) {
            hideAnswerStatus()
            return
        }
        val answers = relatedAnswers()
        val withoutCard = answers.filterNot(activity.textDrafts::showsAnswerSubmission)
        val notice = answerNotice?.takeIf { notice ->
            notice.target == sessionScreen.target && (notice.operationId == null || answers.any { it.operationId == notice.operationId })
        }?.message
        val answerMessage = when {
            !reconciliation.answerStorageAvailable && reconciliation.reconciliationLoaded &&
                (questionCards.isNotEmpty() || planCards.isNotEmpty()) -> R.string.phone_answer_storage_unavailable
            hasUntrackedAnswer(answers) -> R.string.phone_answer_unknown
            withoutCard.any { reconciliation.evidence[it.operationId]?.state !in setOf(PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED, PhoneActionState.FENCED_NO_EFFECT) } ->
                notice?.takeUnless { it == R.string.phone_answer_checking } ?: R.string.phone_answer_unknown
            answers.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.FENCED_NO_EFFECT && it.operationId !in reconciliation.reviewed } -> R.string.phone_answer_review
            withoutCard.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.ACCEPTED } -> R.string.phone_answer_accepted
            withoutCard.any { reconciliation.evidence[it.operationId]?.state == PhoneActionState.COMPLETED } -> R.string.phone_submission_completed
            withoutCard.isNotEmpty() -> R.string.phone_answer_fenced
            else -> notice.takeIf { answerNotice?.operationId == null }
        }
        answerStatus.visibility = if (answerMessage != null) View.VISIBLE else View.GONE
        if (answerMessage != null) answerStatus.setText(answerMessage)
    }

    /** Keep a choice apart from its explanation. A preview can span lines, so it starts its own. */
    private fun optionText(option: PhoneControlOption): String =
        listOf(listOf(option.label, option.description).filter(String::isNotBlank).joinToString(" – "), option.preview)
            .filter(String::isNotBlank).joinToString("\n")

    fun addInteraction(page: PhoneControlReply.SessionPage, entry: PhoneControlEntry, current: PhoneCurrentInteractions? = null, line: (String) -> Unit) {
        when (entry) {
            is PhoneControlEntry.Question -> {
                line(activity.getString(R.string.phone_question, entry.seq, entry.question))
                if (entry.multiSelect) line(activity.getString(R.string.phone_question_multiple))
                for (option in entry.options) line(optionText(option))
            }
            is PhoneControlEntry.Plan -> {
                line(activity.getString(R.string.phone_plan, entry.seq, entry.text))
                val selected = sessionScreen.target
                if (page.operateSessions && current != null && !current.incomplete && !entry.truncated && selected != null) {
                    val choices = RadioGroup(activity).apply { orientation = LinearLayout.VERTICAL }
                    for (label in listOf(R.string.phone_plan_approve, R.string.phone_plan_changes, R.string.phone_plan_abandon)) {
                        choices.addView(RadioButton(activity).apply {
                            id = View.generateViewId()
                            minHeight = dp(48)
                            setText(label)
                        })
                    }
                    val feedback = EditText(activity).apply {
                        setHint(R.string.phone_plan_feedback)
                        filters = arrayOf(InputFilter.LengthFilter(PhoneDraftInput.PLAN.textLimit))
                    }
                    val editor = activity.textDrafts.bind(feedback,
                        activity.textDrafts.template(selected, PhoneDraftEditor(PhoneDraftInput.PLAN, entry.seq.toString())))
                    val answer = Button(activity).apply { setText(R.string.phone_answer); pill() }
                    val card = PhonePlanCard(selected, page.revision, entry, choices, feedback, answer)
                    planCards.add(card)
                    choices.setOnCheckedChangeListener { _, _ -> updateAnswerControls() }
                    answer.setOnClickListener { activity.withNetwork { answerPlan(card) } }
                    activity.conversation.addView(LinearLayout(activity).apply {
                        orientation = LinearLayout.VERTICAL
                        background = shape(0xFFF1B7, 20)
                        pad(16, 16)
                        addView(choices)
                        addView(editor)
                        addView(answer)
                    })
                }
            }
            else -> Unit // The validated current-state field admits only questions and plans.
        }
    }

    private fun addQuestionSet(page: PhoneControlReply.SessionPage, questions: List<PhoneControlEntry.Question>, selected: PhoneControlTarget) {
        val panel = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            background = shape(0xFFF1B7, 20)
            pad(16, 16)
        }
        val inputs = mutableListOf<PhoneQuestionInput>()
        for (question in questions) {
            panel.addView(TextView(activity).apply {
                text = activity.getString(R.string.phone_question, question.seq, question.question)
                label(18, true)
                setTextIsSelectable(true)
            })
            if (question.multiSelect) panel.addView(TextView(activity).apply { setText(R.string.phone_question_multiple) })
            val choices = mutableListOf<CompoundButton>()
            val group = if (question.multiSelect) null else RadioGroup(activity).apply { orientation = LinearLayout.VERTICAL }
            for (option in question.options) {
                val choice: CompoundButton = if (question.multiSelect) CheckBox(activity) else RadioButton(activity)
                choice.id = View.generateViewId()
                choice.minHeight = choice.dp(48)
                choice.text = optionText(option)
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
                filters = arrayOf(InputFilter.LengthFilter(PhoneDraftInput.QUESTION.textLimit))
            }
            panel.addView(activity.textDrafts.bind(notes,
                activity.textDrafts.template(selected, PhoneDraftEditor(PhoneDraftInput.QUESTION, question.seq.toString())),
                ::updateAnswerControls))
            inputs.add(PhoneQuestionInput(question, choices, notes, clear))
        }
        val answer = Button(activity).apply { setText(R.string.phone_answer); pill() }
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

    fun addCurrentInteractions(page: PhoneControlReply.SessionPage, line: (String) -> Unit) {
        fun value(text: String) = text.ifEmpty { activity.getString(R.string.phone_setting_unavailable) }
        page.currentPermission?.let { permission ->
            val panel = LinearLayout(activity).apply {
                orientation = LinearLayout.VERTICAL
                background = shape(0xFFF1B7, 22)
                pad(18, 18)
                addView(TextView(activity).apply {
                    setText(R.string.phone_state_waiting_permission)
                    label(16, true, 0x725000)
                    val key = requireNotNull(androidx.core.content.ContextCompat.getDrawable(activity, R.drawable.ic_session_key))
                    val badge = android.graphics.drawable.LayerDrawable(arrayOf(shape(0xFFCE19, 16), key))
                    badge.setLayerInset(1, dp(6), dp(6), dp(6), dp(6))
                    badge.setBounds(0, 0, dp(32), dp(32))
                    setCompoundDrawablesRelative(badge, null, null, null)
                    compoundDrawablePadding = dp(10)
                })
            }
            fun note(value: String) = TextView(activity).apply {
                text = value
                label(18)
                pad(0, 12)
                setTextIsSelectable(true)
                panel.addView(this)
            }
            val arguments = permission.command?.let(::JSONArray)
            // Agents often send the command itself as the title. Show it once, in the exact command below.
            val repeated = arguments != null && (0 until arguments.length()).any { arguments.getString(it) == permission.title }
            if (!repeated) note(value(permission.title)).apply {
                contentDescription = activity.getString(R.string.phone_current_permission, text)
                label(21, true)
            }
            if (arguments != null) {
                // Agents usually send one shell string. Quoting only matters between arguments.
                val shown = if (arguments.length() == 1) arguments.getString(0) else permission.command
                note(activity.getString(R.string.phone_permission_command, shown)).apply {
                    if (repeated) contentDescription = activity.getString(R.string.phone_current_permission, shown)
                    typeface = android.graphics.Typeface.MONOSPACE
                    textDirection = View.TEXT_DIRECTION_LTR
                    setHorizontallyScrolling(false)
                }
            }
            permission.reason?.let { note(activity.getString(R.string.phone_permission_reason, it)) }
            activity.conversation.addView(panel)
            val selected = sessionScreen.target
            if (page.operateSessions && selected != null && !permission.incomplete &&
                permission.options.size in 1..50) {
                val choices = RadioGroup(activity).apply { orientation = LinearLayout.VERTICAL }
                for (option in permission.options) choices.addView(RadioButton(activity).apply {
                    id = View.generateViewId()
                    text = value(option)
                    contentDescription = activity.getString(R.string.phone_permission_option, text)
                    label(17)
                    buttonTintList = android.content.res.ColorStateList.valueOf(android.graphics.Color.BLACK or MUTED)
                    minHeight = dp(54)
                    background = shape(0xFFFCED, 16)
                    pad(8, 8)
                    layoutParams = RadioGroup.LayoutParams(-1, -2).apply { topMargin = dp(8) }
                })
                val answer = Button(activity).apply { setText(R.string.phone_answer); pill() }
                val card = PhonePermissionCard(selected, page.revision, permission, choices, answer)
                permissionCards.add(card)
                val hint = TextView(activity).apply {
                    setText(R.string.home_choose)
                    label(16, ink = MUTED)
                    gravity = android.view.Gravity.CENTER
                    pad(0, 8)
                }
                choices.setOnCheckedChangeListener { _, checked ->
                    hint.visibility = if (checked == View.NO_ID) View.VISIBLE else View.GONE
                    updateAnswerControls()
                }
                answer.setOnClickListener { activity.withNetwork { answerPermission(card) } }
                panel.addView(choices)
                activity.conversation.addView(hint)
                activity.sessionDock.addView(answer)
            } else for (option in permission.options) note(value(option)).apply {
                contentDescription = activity.getString(R.string.phone_permission_option, text)
            }
            if (permission.incomplete) {
                note(activity.getString(R.string.phone_permission_incomplete))
                if (page.operateSessions) activity.sessionDock.addView(Button(activity).apply {
                    setText(R.string.phone_answer)
                    pill()
                    isEnabled = false
                })
            }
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
                    if (page.operateSessions && selected != null && answerableQuestions(questions, current)) {
                        addQuestionSet(page, questions, selected)
                    } else {
                        questions.forEach { addInteraction(page, it, line = line) }
                        if (page.operateSessions && !current.incomplete) line(activity.getString(R.string.phone_question_unavailable))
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

    private fun hasUntrackedAnswer(related: List<PendingPhoneAction>): Boolean {
        val selected = sessionScreen.target ?: return false
        val receiver = authority.period?.grant?.receiverIdentity ?: return false
        return activity.textDrafts.hasUntrackedSubmission(receiver, selected, PhoneDraftInput.QUESTION.action, related)
    }

    private fun answerBlocked(revision: Long): Boolean {
        val related = relatedAnswers()
        return hasUntrackedAnswer(related) || related.any { action ->
            when (reconciliation.evidence[action.operationId]?.state) {
                PhoneActionState.FENCED_NO_EFFECT -> action.operationId !in reconciliation.reviewed
                PhoneActionState.ACCEPTED, PhoneActionState.COMPLETED -> action.expectedRevision == revision
                else -> true
            }
        }
    }

    private fun questionAvailable(card: PhoneQuestionCard): Boolean {
        val page = sessionScreen.sessionPage ?: return false
        if (!activity.foreground || activity.busy || offline.showingOffline || composer.showingDrafts || sessionSelection.showingSelection || actionHistory.showingActionHistory ||
            voice.showingVoice || sessionScreen.target != card.target ||
            page.revision != card.revision || page.currentInteractions?.let { current ->
                val questions = card.inputs.map { it.question }
                current.entries.filterIsInstance<PhoneControlEntry.Question>().filter { it.requestId == questions.first().requestId } == questions &&
                    answerableQuestions(questions, current)
            } != true ||
            authority.period?.isActive(SystemClock.elapsedRealtime()) != true ||
            !reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable) return false
        return !answerBlocked(card.revision)
    }

    fun updateAnswerControls() {
        renderAnswerStatus()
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
            // Send owns the bottom edge while editing. Keep the existing choice
            // and its Answer button together when the operator opens Reply.
            val panel = card.choices.parent as LinearLayout
            val (from, to) = if (sessionScreen.replying) activity.sessionDock to panel else panel to activity.sessionDock
            if (card.button.parent === from) {
                from.removeView(card.button)
                to.addView(card.button)
            }
            val available = permissionAvailable(card)
            for (index in 0 until card.choices.childCount) card.choices.getChildAt(index).isEnabled = available
            card.button.isEnabled = available && card.choices.checkedRadioButtonId != View.NO_ID
        }
        for (card in planCards) {
            val available = planAvailable(card)
            for (index in 0 until card.choices.childCount) card.choices.getChildAt(index).isEnabled = available
            card.feedback.isEnabled = activity.foreground && activity.textDrafts.available
            card.button.isEnabled = available && card.choices.checkedRadioButtonId != View.NO_ID
        }
    }

    private fun planAvailable(card: PhonePlanCard): Boolean {
        val page = sessionScreen.sessionPage ?: return false
        if (!activity.foreground || activity.busy || offline.showingOffline || composer.showingDrafts || sessionSelection.showingSelection || actionHistory.showingActionHistory ||
            voice.showingVoice || sessionScreen.target != card.target ||
            page.revision != card.revision || page.currentInteractions?.let {
                !it.incomplete && !card.plan.truncated && card.plan in it.entries
            } != true || authority.period?.isActive(SystemClock.elapsedRealtime()) != true ||
            !reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable) return false
        return !answerBlocked(card.revision)
    }

    private fun answerPlan(card: PhonePlanCard) {
        if (!card.button.isEnabled || !planAvailable(card)) return
        val choice = card.choices.checkedRadioButtonId
        val selected = (0 until card.choices.childCount).firstOrNull {
            card.choices.getChildAt(it).id == choice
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
        submitInteraction(card.target, card.revision, card.plan.seq, response, listOfNotNull(snapshot)) {
            card in planCards && planAvailable(card) && card.choices.checkedRadioButtonId == choice &&
                (selected != 1 || card.feedback.text.toString() == snapshot?.draft?.text.orEmpty())
        }
    }

    private fun submitInteraction(requested: PhoneControlTarget, revision: Long, sequence: Long, response: JSONObject,
        snapshots: List<PhoneTextSnapshot>, stillReviewed: () -> Boolean) {
        val current = authority.period ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: run {
            activity.lockWorkspace(preserveAct = false)
            activity.render(R.string.phone_unavailable)
            return
        }
        val local = composer.draftKey
        authority.actTask({ act, maySend ->
            val permitted = {
                activity.foreground && maySend() && pairing.binding() == binding && current.isActive(SystemClock.elapsedRealtime()) &&
                    (snapshots.isEmpty() || local?.isAvailable() == true)
            }
            fun submit(references: List<PhoneSubmittedDraft>) = activity.client.answerInteraction(act, requested, revision, sequence,
                response, activity.pendingActionsStore, SystemClock.elapsedRealtime(), references, permitted)
            if (snapshots.isEmpty()) submit(emptyList())
            else if (local == null) PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            else offlineResult {
                val payload = phoneControlInteractionPayload(sequence, response)
                val answer = PhoneDraftAnswerBinding(revision, phoneControlHex(MessageDigest.getInstance("SHA-256").digest(payload)))
                activity.textDrafts.submitAnswer(snapshots, answer, local, permitted, ::submit)
            }
        }, { outcome ->
            if (!activity.foreground) return@actTask
            if (outcome in setOf(PhoneControlOutcome.REVOKED, PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.EXPIRED)) {
                activity.lockWorkspace()
                activity.showFailure(outcome)
                return@actTask
            }
            answerNotice = PhoneAnswerNotice(requested, R.string.phone_answer_not_sent)
            activity.render()
            reconciliation.scheduleReconciliation(0)
        }, reviewCurrent = {
            if (authority.period === current && pairing.binding() == binding && stillReviewed() &&
                (snapshots.isEmpty() || composer.draftKey === local && snapshots.all(activity.textDrafts::isCurrent))) true
            else {
                answerNotice = PhoneAnswerNotice(requested, R.string.phone_answer_changed)
                activity.render()
                false
            }
        }, before = {
            answerNotice = PhoneAnswerNotice(requested, R.string.phone_answer_checking)
            reconciliation.invalidateAvailability()
        }) { attempt, _ ->
            activity.busy = false
            if (!activity.foreground || authority.period !== current || pairing.binding() != binding || !current.isActive(SystemClock.elapsedRealtime())) return@actTask
            reconciliation.rememberAttempt(attempt)
            rememberAnswerNotice(requested, attempt)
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
            voice.showingVoice || sessionScreen.target != card.target ||
            page.revision != card.revision || page.currentPermission != card.permission ||
            card.permission.incomplete || card.permission.options.size !in 1..50 ||
            authority.period?.isActive(SystemClock.elapsedRealtime()) != true ||
            !reconciliation.reconciliationLoaded || !reconciliation.answerStorageAvailable) return false
        return !answerBlocked(card.revision)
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
            val message = when (outcome) {
                PhoneControlOutcome.STALE_SUBJECT -> R.string.phone_answer_retired
                PhoneControlOutcome.OUT_OF_SCOPE -> R.string.phone_answer_out_of_scope
                else -> R.string.phone_answer_unknown
            }
            answerNotice = PhoneAnswerNotice(requested, message)
            activity.render()
            reconciliation.scheduleReconciliation(0)
        }, before = {
            answerNotice = PhoneAnswerNotice(requested, R.string.phone_answer_checking)
            reconciliation.invalidateAvailability()
        }) { attempt, _ ->
            activity.busy = false
            if (!activity.foreground || authority.period !== current || !current.isActive(SystemClock.elapsedRealtime())) return@actTask
            reconciliation.rememberPending(attempt.pending)
            rememberAnswerNotice(requested, attempt)
            activity.render()
            reconciliation.scheduleReconciliation(0)
        }
    }

    private fun rememberAnswerNotice(target: PhoneControlTarget, attempt: PhoneActionAttempt) {
        val message = when (attempt.outcome) {
            PhoneControlOutcome.STALE_SUBJECT -> R.string.phone_answer_retired
            PhoneControlOutcome.OUT_OF_SCOPE -> R.string.phone_answer_out_of_scope
            else -> R.string.phone_answer_unknown
        }
        answerNotice = PhoneAnswerNotice(target, message, attempt.pending.operationId)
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
        val response = questionResponse(card, outcome)
        submitInteraction(card.target, card.revision, card.inputs.first().question.seq, response, snapshots) {
            card in questionCards && questionAvailable(card) && button.isEnabled &&
                questionResponse(card, outcome).toString() == response.toString()
        }
    }
}

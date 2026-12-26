package dev.louiselm.capture

import android.os.SystemClock
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView

/** Owns the online voice archive, transcript review and explicit draft edits while the screen is open. */
internal class PhoneVoiceArchive(private val activity: PhoneControlActivity) {
    private val actionHistory get() = activity.actionHistory
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val sessionScreen get() = activity.sessionScreen
    private val voice get() = activity.voice

    private var voiceReview: PhoneVoiceTranscript? = null
    private var voicePage: PhoneVoicePage? = null
    private var voiceDestination: PhoneSessionRow? = null
    private var voiceReviewedDraft: PhoneOfflineSource? = null
    var voiceApplying = false
        private set

    fun showVoiceArchive(after: String? = null) {
        val online = authority.period ?: return
        val local = composer.draftKey ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: return
        voice.stopVoicePlayback()
        voice.showingVoice = true
        composer.closeDraftList()
        offline.showingOffline = false
        actionHistory.showingActionHistory = false
        clearVoiceReview()
        sessionScreen.cancelRefresh()
        authority.task({ maySend -> activity.client.voiceHistory(online, SystemClock.elapsedRealtime(), after) {
            activity.foreground && maySend() && pairing.binding() == binding && online.isActive(SystemClock.elapsedRealtime()) &&
                local.isAvailable()
        } }, { outcome -> if (activity.foreground) activity.showFailure(outcome) }) { page, _ ->
            activity.busy = false
            if (!activity.foreground || authority.period !== online || composer.draftKey !== local || !online.confirmInteraction(SystemClock.elapsedRealtime()) ||
                !local.isAvailable() || pairing.binding() != binding || !voice.showingVoice) return@task
            authority.scheduleExpiry()
            activity.render()
            activity.conversation.removeAllViews()
            activity.conversation.visibility = View.VISIBLE
            if (page.records.isEmpty()) activity.conversation.addView(note(R.string.phone_voice_archive_empty))
            for (row in page.records) {
                val card = LinearLayout(activity).apply {
                    orientation = LinearLayout.VERTICAL
                    background = shape(PALE, 20)
                    pad(16, 14)
                }
                card.addView(TextView(activity).apply {
                    label(18, true)
                    text = listOf(row.project.trimEnd('/').substringAfterLast('/'), row.agent.agentLabel())
                        .filter { it.isNotBlank() }.joinToString(activity.getString(R.string.saved_metadata_separator))
                })
                card.addView(note(when (row.state) {
                    "pending", "running" -> R.string.phone_voice_state_pending
                    "retrying" -> R.string.phone_voice_state_retrying
                    "completed" -> R.string.phone_voice_state_completed
                    "failed" -> R.string.phone_voice_state_failed
                    else -> R.string.phone_voice_job_cancelled
                }))
                if (row.failure.isNotEmpty()) card.addView(note(R.string.phone_voice_state_failure_detail, row.failure))
                activity.addDetails(card, label = R.string.home_source).addView(note(R.string.phone_voice_archive_row,
                    row.agent, row.project, row.target.controllerId, row.target.subjectId, row.id))
                if (row.hasResult) card.addView(Button(activity).apply {
                    pill()
                    setText(R.string.phone_voice_archive_review)
                    setOnClickListener { reviewArchivedVoice(row) }
                }) else card.addView(note(R.string.phone_voice_archive_pending))
                if (row.state == "failed") card.addView(Button(activity).apply {
                    pill(outline = true)
                    setText(R.string.phone_voice_job_retry)
                    setOnClickListener { retryVoice(row.id, row.target, row.project, row.agent) }
                })
                activity.conversation.addView(card, LinearLayout.LayoutParams(-1, -2).apply {
                    bottomMargin = card.dp(10)
                })
            }
            if (page.nextAfter.isNotEmpty()) activity.conversation.addView(Button(activity).apply {
                pill(outline = true)
                setText(R.string.phone_voice_archive_next)
                setOnClickListener { showVoiceArchive(page.nextAfter) }
            })
        }
    }

    private fun note(label: Int, vararg args: Any) = TextView(activity).apply {
        label(16, ink = MUTED)
        pad(0, 8)
        text = activity.getString(label, *args)
    }

    fun retryVoice(id: String, target: PhoneControlTarget, project: String, agent: String) {
        val online = authority.period ?: return
        val local = composer.draftKey ?: return
        authority.task({ mayContinue -> offlineResult {
            val permitted = { activity.foreground && mayContinue() && online.isActive(SystemClock.elapsedRealtime()) &&
                local.isAvailable() }
            if (!permitted()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            var cursor: String? = null
            var match: PhoneVoiceRecord? = null
            do {
                val page = activity.voiceStore.list(cursor)
                match = page.records.firstOrNull { it.id == id }
                cursor = page.next
            } while (match == null && cursor != null && permitted())
            val record = match ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            if (record.source.receiver != online.grant.receiverIdentity || record.source.target != target ||
                record.source.project != project || record.source.agent != agent) {
                return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.OUT_OF_SCOPE)
            }
            var retry: String
            do { retry = phoneControlHex(ByteArray(16).also { java.security.SecureRandom().nextBytes(it) }) }
            while (retry == "00".repeat(16))
            if (!activity.voiceStore.requestRetry(record.id, retry, permitted)) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            PhoneControlResult.Value(Unit)
        } }, { outcome -> if (activity.foreground) activity.showFailure(outcome) }) { _, _ ->
            activity.busy = false
            if (activity.foreground && authority.period === online && composer.draftKey === local) {
                if (voice.showingVoice) showVoiceArchive() else activity.saved.show()
                voice.resumeVoiceJobs()
            }
        }
    }

    private fun reviewArchivedVoice(row: PhoneVoiceRow) {
        val online = authority.period ?: return
        val local = composer.draftKey ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: return
        authority.task({ maySend -> activity.client.voiceResult(online, row, SystemClock.elapsedRealtime()) {
            activity.foreground && maySend() && pairing.binding() == binding && online.isActive(SystemClock.elapsedRealtime()) &&
                local.isAvailable()
        } }, { outcome -> if (activity.foreground) activity.showFailure(outcome) }) { result, _ ->
            activity.busy = false
            if (!activity.foreground || authority.period !== online || composer.draftKey !== local || !voice.showingVoice ||
                !online.confirmInteraction(SystemClock.elapsedRealtime()) || !local.isAvailable() ||
                pairing.binding() != binding) return@task
            voiceReview = result
            voicePage = result.firstPage
            voiceDestination = null
            voiceReviewedDraft = null
            val text = result.text
            if (text == null) {
                displayVoiceReview(R.string.phone_voice_archive_limit)
                return@task
            }
            val key = result.receiver to result.row.target
            val source = composer.sourceForDraft(key)
            val saved = composer.savedDraft(key)
            if (source == null || saved == null || source.project != row.project || source.agent != row.agent ||
                activity.draftStore.id(source) != result.draft || saved.source != source || saved.text.isNotEmpty() ||
                !composer.matchesDraft(key, saved) || composer.hasPendingWrites) {
                displayVoiceReview()
                return@task
            }
            val mutation = composer.mutationEpoch
            val generationAtStart = composer.draftEpoch
            voiceApplying = true
            authority.task({ mayCommit -> offlineResult {
                val secret = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                PhoneControlResult.Value(activity.draftStore.fillVoiceTranscript(source, result.revision, text, secret) {
                    activity.foreground && voice.showingVoice && mayCommit() && composer.mutationEpoch == mutation && composer.draftEpoch == generationAtStart &&
                        pairing.binding() == binding && online.isActive(SystemClock.elapsedRealtime()) && local.isAvailable()
                })
            } }, { outcome ->
                voiceApplying = false
                if (activity.foreground) activity.showFailure(outcome)
            }, { voiceApplying = false }) { outcome, _ ->
                voiceApplying = false
                activity.busy = false
                if (!activity.foreground || !voice.showingVoice || voiceReview !== result || authority.period !== online || composer.draftKey !== local ||
                    !online.isActive(SystemClock.elapsedRealtime()) || !local.isAvailable()) return@task
                if (outcome == PhoneDraftSave.SAVED && composer.mutationEpoch == mutation) {
                    val filled = saved.copy(text = text)
                    composer.rememberVoiceFill(filled, updateEditor = false)
                    voiceReviewedDraft = source
                }
                displayVoiceReview(if (outcome == PhoneDraftSave.BYTE_LIMIT || outcome == PhoneDraftSave.COUNT_LIMIT)
                    R.string.phone_voice_archive_limit else null)
            }
        }
    }

    fun clearOnDraftLock() {
        clearVoiceReview()
        voiceApplying = false
    }

    fun clearVoiceReview() {
        voiceReview = null
        voicePage = null
        voiceDestination = null
        voiceReviewedDraft = null
    }

    private fun displayVoiceReview(message: Int? = null) {
        val result = voiceReview ?: return
        val page = voicePage ?: return
        if (!activity.foreground || !voice.showingVoice || authority.period?.isActive(SystemClock.elapsedRealtime()) != true ||
            composer.draftKey?.isAvailable() != true) return
        activity.render()
        activity.conversation.removeAllViews()
        activity.conversation.visibility = View.VISIBLE
        activity.conversation.addView(TextView(activity).apply {
            label(16, ink = MUTED)
            pad(8, 8)
            text = activity.getString(R.string.phone_voice_archive_original, result.row.agent, result.row.project,
                result.row.target.controllerId, result.row.target.subjectId)
        })
        activity.conversation.addView(TextView(activity).apply {
            label(16, ink = MUTED)
            pad(8, 8)
            text = activity.getString(R.string.phone_voice_archive_page, page.offset + 1,
                page.offset + page.text.toByteArray(Charsets.UTF_8).size, result.totalBytes)
        })
        activity.conversation.addView(TextView(activity).apply { label(16, ink = MUTED); pad(8, 8); text = page.text; setTextIsSelectable(true) })
        if (page.offset > 0) activity.conversation.addView(Button(activity).apply {
            pill(outline = true)
            setText(R.string.phone_voice_archive_first_page)
            setOnClickListener { readVoiceReviewPage(0) }
        })
        if (page.nextOffset != 0) activity.conversation.addView(Button(activity).apply {
            pill(outline = true)
            setText(R.string.phone_voice_archive_next_page)
            setOnClickListener { readVoiceReviewPage(page.nextOffset) }
        })
        activity.conversation.addView(TextView(activity).apply {
            label(16, ink = MUTED)
            pad(8, 8)
            setText(message ?: when {
                result.text == null -> R.string.phone_voice_archive_limit
                voiceReviewedDraft != null -> R.string.phone_voice_archive_filled
                else -> R.string.phone_voice_archive_preserved
            })
        })
        voiceReviewedDraft?.let { source -> activity.conversation.addView(Button(activity).apply {
            pill(outline = true)
            setText(R.string.phone_voice_archive_open)
            setOnClickListener {
                voice.showingVoice = false
                activity.saved.show(reopen = source)
            }
        }) }
        activity.conversation.addView(Button(activity).apply {
            pill(outline = true)
            setText(R.string.phone_voice_archive_choose)
            setOnClickListener { chooseVoiceDestination() }
        })
        voiceDestination?.let { destination ->
            activity.conversation.addView(TextView(activity).apply {
                label(16, ink = MUTED)
                pad(8, 8)
                text = activity.getString(R.string.phone_voice_archive_destination, destination.summary.name, destination.summary.agent,
                    destination.summary.project, destination.target.controllerId, destination.target.subjectId)
            })
            activity.conversation.addView(Button(activity).apply { pill(outline = true); setText(R.string.phone_voice_archive_insert); setOnClickListener { applyVoiceReview(false) } })
            activity.conversation.addView(Button(activity).apply { pill(outline = true); setText(R.string.phone_voice_archive_replace); setOnClickListener { applyVoiceReview(true) } })
        }
    }

    private fun readVoiceReviewPage(offset: Int) {
        val online = authority.period ?: return
        val local = composer.draftKey ?: return
        val result = voiceReview ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: return
        authority.task({ maySend -> activity.client.voiceResultPage(online, result, offset, SystemClock.elapsedRealtime()) {
            activity.foreground && maySend() && pairing.binding() == binding && online.isActive(SystemClock.elapsedRealtime()) &&
                local.isAvailable()
        } }, { outcome ->
            if (outcome == PhoneControlOutcome.OUT_OF_SCOPE) clearVoiceReview()
            if (activity.foreground) activity.showFailure(outcome)
        }) { page, _ ->
            activity.busy = false
            if (!activity.foreground || !voice.showingVoice || voiceReview !== result || authority.period !== online || composer.draftKey !== local ||
                !online.confirmInteraction(SystemClock.elapsedRealtime()) || !local.isAvailable() ||
                pairing.binding() != binding) return@task
            voicePage = page
            authority.scheduleExpiry()
            displayVoiceReview()
        }
    }

    private fun chooseVoiceDestination() {
        val online = authority.period ?: return
        val local = composer.draftKey ?: return
        val result = voiceReview ?: return
        sessionScreen.scanSessions(online, true, {
            voice.showingVoice && composer.draftKey === local && voiceReview === result && local.isAvailable()
        }) { page ->
            activity.render()
            activity.conversation.removeAllViews()
            activity.conversation.visibility = View.VISIBLE
            sessionScreen.listNotice(page, online)?.let { notice ->
                activity.conversation.addView(TextView(activity).apply { label(16, ink = MUTED); pad(8, 8); text = notice })
            }
            for (row in page.rows.filterNot { it.summary.truncated }) activity.conversation.addView(Button(activity).apply {
                pill(outline = true)
                isAllCaps = false
                text = activity.getString(R.string.phone_session_row, row.summary.name, row.summary.agent, row.summary.project,
                    sessionScreen.sessionState(row.summary.status))
                contentDescription = activity.getString(R.string.phone_session_row_description, row.summary.name, row.summary.agent, row.summary.project,
                    sessionScreen.sessionState(row.summary.status), row.target.controllerId, row.target.subjectId, "")
                setOnClickListener { voiceDestination = row; displayVoiceReview() }
            })
        }
    }

    private fun applyVoiceReview(replace: Boolean) {
        val online = authority.period ?: return
        val local = composer.draftKey ?: return
        val result = voiceReview ?: return
        val destination = voiceDestination ?: return
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: return
        val key = online.grant.receiverIdentity to destination.target
        val source = composer.sourceForDraft(key) ?: PhoneOfflineSource(key.first, key.second, destination.summary.name,
            destination.summary.agent, destination.summary.project)
        val previous = composer.savedDraft(key)
        if (source.agent != destination.summary.agent || source.project != destination.summary.project ||
            composer.hasPendingWrites || (composer.hasDraft(key) && (previous == null || !composer.matchesDraft(key, previous)))) {
            displayVoiceReview(R.string.phone_voice_archive_conflict)
            return
        }
        val original = result.text
        if (original == null) {
            displayVoiceReview(R.string.phone_voice_archive_limit)
            return
        }
        val text = if (replace) original else (previous?.text ?: "") + original
        val mutation = composer.mutationEpoch
        val generationAtStart = composer.draftEpoch
        voiceApplying = true
        authority.task({ maySend ->
            val permitted = { activity.foreground && voice.showingVoice && maySend() && pairing.binding() == binding &&
                online.isActive(SystemClock.elapsedRealtime()) && local.isAvailable() &&
                composer.mutationEpoch == mutation && composer.draftEpoch == generationAtStart }
            when (val read = activity.client.readSession(online, destination.target, SystemClock.elapsedRealtime(), maySend = permitted)) {
                is PhoneControlResult.Failure -> read
                is PhoneControlResult.Value -> offlineResult {
                    val secret = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                    PhoneControlResult.Value(activity.draftStore.editVoiceTranscript(source, previous, text, secret, permitted))
                }
            }
        }, { outcome -> voiceApplying = false; if (activity.foreground) activity.showFailure(outcome) }, { voiceApplying = false }) { saved, _ ->
            voiceApplying = false
            activity.busy = false
            if (!activity.foreground || !voice.showingVoice || voiceReview !== result || authority.period !== online || composer.draftKey !== local ||
                !online.isActive(SystemClock.elapsedRealtime()) || !local.isAvailable()) return@task
            if (saved == PhoneDraftSave.SAVED && composer.mutationEpoch == mutation) {
                val draft = PhoneDraft(source, text, previous?.context.orEmpty())
                composer.rememberVoiceEdit(draft)
                voiceReviewedDraft = source
                displayVoiceReview(R.string.phone_voice_archive_saved)
            } else displayVoiceReview(if (saved == PhoneDraftSave.BYTE_LIMIT || saved == PhoneDraftSave.COUNT_LIMIT)
                R.string.phone_voice_archive_limit else R.string.phone_voice_archive_conflict)
        }
    }
}

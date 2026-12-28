package dev.louiselm.capture

import android.annotation.SuppressLint
import android.graphics.Canvas
import android.graphics.Color
import android.view.Gravity
import android.widget.ImageView
import android.graphics.Rect
import android.os.SystemClock
import android.view.View
import android.view.ViewTreeObserver
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.view.children
import androidx.core.view.doOnNextLayout
import java.lang.ref.WeakReference
import java.math.BigInteger
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

private data class PhoneTargetRead(
    val refresh: PhoneSessionRefresh, val pages: List<PhoneControlReply.SessionPage>, val saveMessage: Int?,
    val source: PhoneOfflineSource, val summary: PhoneControlSessionSummary?,
)
/** Navigation only: never retain a page or its decrypted source across an Activity recreation. */
internal data class PhoneHistoryPosition(
    val target: PhoneControlTarget, val oldest: Long?,
    val recreationGrant: PhoneControlGrant? = null, val replying: Boolean = false,
    val earlierOpen: Boolean = false,
    val receipts: ConcurrentHashMap<String, AnswerReceipt>,
    val openRows: Set<Long>, val openGroups: Set<Long>,
)

/** A turn is in flight or finished unless transport loss sets a retry time. */
internal data class AnswerReceipt(val attempts: Int, val retryAt: Long? = null)

/** Opaque navigation only. No View or decrypted text crosses recreation. */
internal data class ConversationRow(val seq: Long, val group: Boolean = false, val content: Boolean = false)
internal data class ScrollPosition(val scrollY: Int, val row: ConversationRow? = null, val offset: Int = 0)

private const val SCAN_TIMEOUT_MS = 30_000L
internal const val LIST_LIFETIME_MS = 15_000L
private const val HISTORY_WINDOW = 500
private const val REFRESH_INTERVAL_MS = 5_000L
private val RECEIPT_DELAYS_MS = listOf(1_000L, 2_000L)

/** Owns Session browsing, selected target, conversation pages and passive refresh for one Activity. */
internal class PhoneSessionScreen(private val activity: PhoneControlActivity) {
    val close = PhoneClose(activity)
    val results by lazy { PhoneSessionResults(activity) }
    private val actionHistory get() = activity.actionHistory
    private val answers get() = activity.answers
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val offline get() = activity.offline
    private val queueControls get() = activity.queueControls
    private val reconciliation get() = activity.reconciliation
    private val sessionSelection get() = activity.sessionSelection
    private val settingControls get() = activity.settingControls
    private val stopControls get() = activity.stopControls
    private val voice get() = activity.voice

    var replying = false
        private set
    private val contextButtons = mutableListOf<Button>()
    private var earlierOpen = false
    private val openRows = mutableSetOf<Long>()
    private val openGroups = mutableSetOf<Long>()
    private var detailsOpen = false
    // Keep only opaque turn IDs and retry limits across fresh pages and rotation.
    private var receipts = ConcurrentHashMap<String, AnswerReceipt>()
    var target: PhoneControlTarget? = null
        set(value) {
            if (value != field) {
                liveRow = null
                receipts = ConcurrentHashMap()
                replying = false
                contextButtons.clear()
                earlierOpen = false
                openRows.clear()
                openGroups.clear()
                queueControls.clearSessionState()
                detailsOpen = false
            }
            field = value
        }
    private var liveRow: PhoneControlSessionSummary? = null
    var selectedSource: PhoneOfflineSource? = null
        private set
    private var openedPages = emptyList<PhoneControlReply.SessionPage>()
    private var sessionOpenedAtMs: Long? = null
    var sessionPage: PhoneControlReply.SessionPage? = null
    var newerOmitted = false
    var historyChanged = false
    @Volatile private var activeScan: PhoneControlBrowser? = null
    private var busyScanToken: Long? = null
    private var showingList = false
    var browsePage: PhoneSessionList? = null
        private set
    private var lastChecked: Pair<PhoneControlGrant, Long>? = null
    private data class ListPosition(val grant: PhoneControlGrant, val target: PhoneControlTarget, val offset: Int, val scrollY: Int)
    private var returnPosition: ListPosition? = null
    private var listPeriod: PhoneControlPeriod? = null
    private var listExpires = 0L
    private var listNoticeView: LinearLayout? = null
    private var hiddenNotice: TextView? = null
    private val expireList = Runnable {
        val current = authority.period
        if (showingList && activity.foreground && current != null) displayList(current, PhoneSessionList(PhoneListState.STALE))
    }
    private var lockedHistory: PhoneHistoryPosition? = null
    val restoringHistory: Boolean get() = lockedHistory != null
    private val refreshPoll = Runnable {
        if (showingList) sessionsChanged()
        else if (activity.foreground && sessionSelection.showingSelection && authority.period != null) {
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
        liveRow = null
        selectedSource = null
        clearOpenedPages()
    }

    fun historyPosition(): PhoneHistoryPosition? {
        val selected = target ?: return null
        if (offline.showingOffline || offline.awaitingUnlock || composer.showingDrafts || composer.awaitingUnlock ||
            actionHistory.showingActionHistory ||
            voice.showingVoice || sessionSelection.showingSelection) return null
        return lockedHistory?.takeIf { it.target == selected }
            ?: PhoneHistoryPosition(selected, sessionPage?.entries?.firstOrNull()?.seq, replying = replying,
                earlierOpen = earlierOpen, receipts = receipts,
                openRows = openRows.toSet(), openGroups = openGroups.toSet())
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
        receipts = position.receipts
        replying = position.replying
        earlierOpen = position.earlierOpen
        openRows.addAll(position.openRows)
        openGroups.addAll(position.openGroups)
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
        liveRow = null
        selectedSource = null
        openedPages = emptyList()
        sessionPage = null
        leaveList()
    }

    fun selectTarget(selected: PhoneControlTarget, source: PhoneOfflineSource?) {
        forgetHistoryPosition()
        leaveList()
        target = selected
        liveRow = null
        selectedSource = source
        openedPages = emptyList()
        sessionOpenedAtMs = null
        sessionPage = null
        newerOmitted = false
        historyChanged = false
    }

    fun selectCreatedTarget(selected: PhoneControlTarget, source: PhoneOfflineSource) {
        forgetHistoryPosition()
        leaveList()
        target = selected
        liveRow = null
        selectedSource = source
        sessionPage = null
        openedPages = emptyList()
    }

    /** The latest authorized row supplies labels only. The target still owns routing. */
    fun liveTitle(): String {
        val row = liveRow ?: return activity.getString(R.string.phone_open_session)
        val local = row.localId
        val name = row.name.takeUnless { it.isBlank() || it == local }?.let {
            if (row.nameTruncated) activity.getString(R.string.phone_shortened_name, it) else it
        }
        return if (local != null && name != null) activity.getString(R.string.phone_live_title, local, name)
            else local ?: name ?: activity.getString(R.string.phone_open_session)
    }

    fun liveProject(): String {
        sessionPage?.projectPath?.let { return it }
        // A 512-byte prefix can end up to three bytes early at a UTF-8 boundary.
        val row = liveRow
        if (row != null && (!row.truncated || row.project.toByteArray().size < 509)) return row.project
        return activity.getString(R.string.phone_setting_unavailable)
    }

    private fun limitsText(limits: PhoneAccountLimits?): String {
        val summary = limits?.summary
        val unavailable = activity.getString(R.string.phone_setting_unavailable)
        return when (limits?.status) {
            "unknown" -> activity.getString(R.string.phone_limits_unknown)
            "unsupported" -> activity.getString(R.string.phone_limits_unsupported)
            "unlimited" -> activity.getString(R.string.phone_limits_unlimited)
            "loading" -> if (summary == null) activity.getString(R.string.phone_limits_loading)
                else activity.getString(R.string.phone_limits_refreshing, summary)
            "stale" -> activity.getString(R.string.phone_stale_reading, summary ?: unavailable)
            "fresh" -> summary ?: unavailable
            else -> unavailable
        }
    }

    private fun addSessionMenu(page: PhoneControlReply.SessionPage) {
        val menu = activity.sessionMenu
        menu.removeAllViews()
        val details = activity.addDetails(menu, detailsOpen, R.string.phone_session_details) { detailsOpen = it }
        (menu.getChildAt(0) as Button).menuRow(R.drawable.ic_settings)
        fun detail(value: String) = TextView(activity).apply {
            text = value
            label(16)
            pad(8, 6)
            setTextIsSelectable(true)
            details.addView(this)
        }
        liveRow?.let {
            detail(liveTitle())
            detail(activity.getString(R.string.phone_session_project, liveProject(), it.agent))
        }
        val sessionId = liveRow?.sessionId
        detail(activity.getString(R.string.phone_live_session_id, sessionId ?: activity.getString(R.string.phone_setting_unavailable)))
        details.addView(Button(activity).apply {
            setText(R.string.phone_copy_session_id)
            pill(outline = true)
            isEnabled = sessionId != null
            setOnClickListener {
                if (sessionId != null && isShown && activity.foreground && activity.deviceUsable() &&
                    authority.period?.isActive(SystemClock.elapsedRealtime()) == true &&
                    sessionPage === page && liveRow?.sessionId == sessionId) activity.copySessionField(sessionId)
            }
        })
        detail(page.context?.let {
            val text = activity.resources.getQuantityString(R.plurals.phone_context,
                it.size.coerceAtMost(Int.MAX_VALUE.toLong()).toInt(), it.percent, it.used, it.size)
            if (it.stale) activity.getString(R.string.phone_stale_reading, text) else text
        } ?: activity.getString(R.string.phone_context_missing))
        detail(activity.getString(R.string.phone_limits, limitsText(page.limits)))
        if (page.queue == null) detail(activity.getString(R.string.phone_queue_unavailable))
        detail(activity.getString(R.string.phone_offline_copy_notice))
        if (page.operateSessions) detail(activity.getString(R.string.phone_voice_route))
        settingControls.addSettings(page, details, ::detail)
        offline.addKeepControl(menu)
        if (page.operateSessions) stopControls.addStopCard(page, menu)
    }

    private fun reply(page: PhoneControlReply.SessionPage) = Button(activity).apply {
        setText(R.string.phone_reply)
        if (page.queue?.entries.isNullOrEmpty()) {
            pill(outline = true)
            buttonGlyph(R.drawable.ic_reply)
        } else pill()
        setOnClickListener {
            if (!isShown || sessionPage !== page || !activity.foreground || !activity.deviceUsable() ||
                authority.period?.isActive(SystemClock.elapsedRealtime()) != true) return@setOnClickListener
            if (activity.sheetVisible) activity.closeMenu()
            replying = true
            for (button in contextButtons) button.visibility = View.VISIBLE
            activity.render(preserveStatus = true)
            composer.focusReply()
        }
    }

    val canCloseReply get() = replying && !activity.busy && !voice.recording && !voice.voicePreparing && !voice.voiceSaving

    /** Leave the draft saved on the phone and show the conversation again. */
    fun closeReply() {
        if (!canCloseReply) return
        replying = false
        for (button in contextButtons) button.visibility = View.GONE
        activity.window.insetsController?.hide(android.view.WindowInsets.Type.ime())
        activity.render(preserveStatus = true)
        answers.updateAnswerControls()
    }

    fun cancelPendingReceipt() {
        activity.conversation.findViewWithTag<LiveAnswer>(R.string.phone_agent_message)?.cancelReceipt()
    }

    /** Main thread only. A fetched or laid-out page is insufficient evidence of display. */
    fun drawnAnswer(): PhoneControlReply.SessionPage? {
        val answer = activity.conversation.findViewWithTag<LiveAnswer>(R.string.phone_agent_message) ?: return null
        return answer.page.takeIf {
            answer.drawn && !activity.sheetVisible && !activity.isFinishing && !activity.isDestroyed && sessionPage === it && target == PhoneControlTarget(it.controllerId, it.subjectId) &&
                activity.foreground && activity.deviceUsable() && answer.hasWindowFocus() &&
                answer.isShown && answer.getLocalVisibleRect(Rect()) &&
                authority.period?.isActive(SystemClock.elapsedRealtime()) == true
        }
    }

    // This platform Activity uses framework TextViews throughout and has no AppCompat theme.
    @SuppressLint("AppCompatCustomView")
    private inner class LiveAnswer(val page: PhoneControlReply.SessionPage) : TextView(activity) {
        var drawn = false
            private set

        init {
            tag = R.string.phone_agent_message
        }

        private val accessCurrent = run {
            val app = activity.applicationContext
            val pairing = PairingStore(app)
            val binding = pairing.binding()
            val unchanged = PhoneControlStore(app).grantGuard()
            fun current() = binding != null && pairing.binding() == binding && unchanged() &&
                phoneLocalDeviceUsable(app) && hasReceiverNetworkAccess(app)
            ::current
        }
        private var pending: AtomicBoolean? = null
        private val retry = Runnable { checkVisibility() }
        private val scrollListener = ViewTreeObserver.OnScrollChangedListener { checkVisibility() }

        override fun onAttachedToWindow() {
            super.onAttachedToWindow()
            viewTreeObserver.addOnScrollChangedListener(scrollListener)
        }

        override fun onDetachedFromWindow() {
            viewTreeObserver.removeOnScrollChangedListener(scrollListener)
            cancelReceipt()
            super.onDetachedFromWindow()
        }

        override fun onVisibilityChanged(changedView: View, visibility: Int) {
            super.onVisibilityChanged(changedView, visibility)
            if (visibility != VISIBLE) cancelReceipt()
        }

        fun cancelReceipt() {
            activity.handler.removeCallbacks(retry)
            pending?.set(false)
            pending = null
        }

        override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
            super.onWindowFocusChanged(hasWindowFocus)
            drawn = false
            if (hasWindowFocus) invalidate() else cancelReceipt()
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            drawn = isShown && hasWindowFocus() && activity.foreground && sessionPage === page
            checkVisibility()
        }

        private fun checkVisibility() {
            val turn = page.unreadTurnId ?: return
            if (drawnAnswer() !== page) {
                cancelReceipt()
                return
            }
            if (pending != null || !hasReceiverNetworkAccess(activity)) return
            val turns = receipts
            val previous = turns[turn]
            val handler = activity.handler
            if (previous != null) {
                val due = previous.retryAt ?: return
                if (SystemClock.uptimeMillis() < due) {
                    if (!handler.hasCallbacks(retry)) handler.postAtTime(retry, due)
                    return
                }
            }
            val period = authority.period ?: return
            val current = accessCurrent
            val visible = AtomicBoolean(true)
            pending = visible
            val displayed = page
            val client = activity.client
            val answer = WeakReference(this)
            val token = activity.generation.get()
            activity.receiptExecutor.execute {
                fun permitted() = visible.get() && current() && period.isActive(SystemClock.elapsedRealtime())
                if (!permitted()) return@execute
                val attempt = AnswerReceipt((previous?.attempts ?: 0) + 1)
                val claimed = if (previous == null) turns.putIfAbsent(turn, attempt) == null
                    else turns.replace(turn, previous, attempt)
                if (!claimed) return@execute
                val result = client.markAnswerSeen(period, displayed, SystemClock.elapsedRealtime(), ::permitted)
                val delay = RECEIPT_DELAYS_MS.getOrNull(attempt.attempts - 1)
                if (result is PhoneControlResult.Failure && result.transportFailure && delay != null) {
                    turns[turn] = attempt.copy(retryAt = SystemClock.uptimeMillis() + delay)
                }
                handler.post { answer.get()?.receiptFinished(visible, period, token) }
            }
        }

        private fun receiptFinished(visible: AtomicBoolean, period: PhoneControlPeriod, token: Long) {
            if (pending === visible) {
                pending = null
                checkVisibility()
            }
            // Success and a lost reply both need the owner's state. Never apply the ack locally.
            refreshAfterReceipt(page, period, token)
        }
    }

    private fun refreshAfterReceipt(page: PhoneControlReply.SessionPage, period: PhoneControlPeriod, token: Long) {
        // Only advance an idle foreground poll. An intervening read or action owns its own refresh.
        if (!activity.active(token) || !activity.foreground || authority.period !== period || sessionPage !== page ||
            activity.busy || activeScan != null || !activity.handler.hasCallbacks(refreshPoll)) return
        activity.handler.removeCallbacks(refreshPoll)
        refreshPoll.run()
    }

    private fun addMessage(
        section: LinearLayout, page: PhoneControlReply.SessionPage, entry: PhoneControlEntry.Message,
        source: PhoneOfflineSource?, contextButton: Button?, live: Boolean,
    ): View {
        val user = entry.role == "user"
        val row = LinearLayout(activity).apply {
            gravity = Gravity.CENTER_VERTICAL or if (user) Gravity.END else Gravity.START
            pad(0, if (user) 10 else 0, 0, if (user) 8 else 0)
        }
        val message = if (live && entry.seq == page.answerSeq && page.hasIntactAnswer()) LiveAnswer(page)
            else TextView(activity)
        message.apply {
            label(18)
            val displayed = if (user || entry.truncated) entry.text else formatAnswer(entry.text, textSize.toInt())
            text = displayed
            val speaker = if (user) R.string.phone_user_message else R.string.phone_agent_message
            contentDescription = activity.getString(speaker, displayed.toString())
            setTextIsSelectable(true)
        }
        section.addView(row)
        if (user) {
            if (contextButton != null) row.addView(contextButton)
            message.maxWidth = message.dp(332)
            message.background = message.shape(0xE9EDF3, 22)
            message.pad(18, 14)
            row.addView(message, -2, -2)
        } else {
            row.pad(0, 12, 0, 6)
            row.addView(TextView(activity).apply {
                text = source?.agent?.ifBlank { null } ?: activity.getString(R.string.home_agent)
                label(16, true)
            }, LinearLayout.LayoutParams(0, -2, 1f))
            if (contextButton != null) row.addView(contextButton)
            message.setLineSpacing(0f, 1.18f)
            message.pad(0, 0, 0, 10)
            if (message !is LiveAnswer) message.tag = ConversationRow(entry.seq, content = true)
            section.addView(message)
        }
        return row
    }

    fun liveState(page: PhoneControlReply.SessionPage): String {
        if (page.failure == "usage_limit") return usageLimitText(activity, page.failureResetsAt)
        val priority = sessionPriority(page.status, page.failure, page.unreadTurnId)
        return priority.appearance(page.failure).third?.let(activity::getString) ?: sessionState(page.status)
    }

    private fun state(page: PhoneControlReply.SessionPage, stopped: Boolean) {
        val priority = sessionPriority(page.status, page.failure, page.unreadTurnId)
        val (colour, icon) = priority.appearance(page.failure)
        val error = priority == SessionPriority.ERROR
        val row = LinearLayout(activity).apply {
            gravity = Gravity.CENTER_VERTICAL
            pad(0, 8)
            addView(ImageView(activity).apply {
                if (stopped) {
                    background = shape(0x6B7480, 3)
                } else {
                    setImageResource(icon)
                    setColorFilter(if (colour == CardColour.YELLOW) colour.ink else Color.WHITE)
                    background = shape(colour.badge, 12)
                    pad(4, 4)
                }
            }, dp(24), dp(24))
            addView(TextView(activity).apply {
                if (page.failure == "usage_limit") showUsageLimit(page.failureResetsAt)
                else {
                    text = when {
                        stopped -> activity.getString(R.string.phone_queue_stopped)
                        priority == SessionPriority.WORKING && !page.queue?.entries.isNullOrEmpty() &&
                            (page.status == "prompting" || page.status == "running") ->
                            activity.getString(R.string.phone_queue_working)
                        else -> liveState(page)
                    }
                    if (stopped) {
                        accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
                        contentDescription = activity.getString(R.string.phone_stopped_waiting)
                    } else contentDescription = activity.getString(R.string.phone_session_state, text)
                }
                label(16, true, if (stopped) MUTED else colour.ink)
                pad(9, 0)
            }, -2, -2)
            if (!error) addView(View(activity).apply { setBackgroundColor(0xffdbe0e6.toInt()) }, -1, dp(1))
        }
        val panel = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            if (error) {
                background = shape(0xFFDDDD, 22)
                pad(18, 18)
            }
            addView(row)
            if (error) addView(TextView(activity).apply {
                setText(R.string.home_error_note)
                label(17)
            })
        }
        activity.conversation.addView(panel)
    }

    private fun toolTitle(tool: PhoneControlEntry.Tool): String {
        val status = when (tool.status) {
            "pending" -> R.string.phone_tool_pending
            "in_progress" -> R.string.phone_tool_running
            "completed" -> R.string.phone_tool_completed
            "failed" -> R.string.phone_tool_failed
            "cancelled" -> R.string.phone_tool_cancelled
            else -> R.string.phone_tool_unknown
        }
        val name = tool.title.ifBlank { activity.getString(R.string.phone_tool) }
        val label = tool.denialReason?.let { activity.getString(R.string.phone_tool_denied, it) } ?: activity.getString(status)
        val title = activity.getString(R.string.phone_tool_status, name, label)
        return if (tool.truncated) activity.getString(R.string.phone_tool_shortened, title) else title
    }

    private fun groupTitle(tools: List<PhoneControlEntry.Tool>): String {
        var title = activity.resources.getQuantityString(R.plurals.phone_tool_count, tools.size, tools.size)
        val failed = tools.count { it.status == "failed" && it.denialReason == null }
        val denied = tools.count { it.denialReason != null }
        if (failed > 0) title = activity.resources.getQuantityString(R.plurals.phone_tools_failed, failed, title, failed)
        if (denied > 0) title = activity.resources.getQuantityString(R.plurals.phone_tools_denied, denied, title, denied)
        for (tool in tools) {
            if (tool.status == "in_progress" || tool.status == "pending") {
                val status = if (tool.status == "pending") R.string.phone_tool_pending else R.string.phone_tool_running
                val active = activity.getString(R.string.phone_tool_status, activity.getString(status), tool.title)
                title = activity.getString(R.string.phone_tool_status, title, active)
            }
        }
        return title
    }

    fun readingPosition(): ScrollPosition {
        val y = activity.scroll.scrollY
        if (y == 0 || sessionPage == null || offline.showingOffline) return ScrollPosition(y)
        fun visible(parent: LinearLayout): ScrollPosition? {
            for (view in parent.children) {
                if (!view.isShown || !view.getLocalVisibleRect(Rect())) continue
                val row = if (view is LiveAnswer) view.page.answerSeq?.let { ConversationRow(it, content = true) }
                    else view.tag as? ConversationRow
                if (row != null) return ScrollPosition(y, row, viewTop(view) - y)
                if (view is LinearLayout) visible(view)?.let { return it }
            }
            return null
        }
        return visible(activity.conversation) ?: ScrollPosition(y)
    }

    fun restorePosition(position: ScrollPosition) {
        val row = position.row
        val tag = if (row != null && row.content && row.seq == sessionPage?.answerSeq) R.string.phone_agent_message else row
        val view = tag?.let { activity.conversation.findViewWithTag<View>(it) }
        val y = if (view != null && view.isShown) viewTop(view) - position.offset else position.scrollY
        activity.scroll.scrollTo(0, y)
    }

    fun displayPage(page: PhoneControlReply.SessionPage, olderNotSaved: Boolean = false): View {
        val body = activity.conversation
        body.removeAllViews()
        contextButtons.clear()
        answers.clearCards()
        stopControls.clearStopCard()
        settingControls.clearSettingCards()
        fun line(value: String, parent: LinearLayout = body) = TextView(activity).apply {
            text = value
            label(16, ink = MUTED)
            pad(0, 5)
            setTextIsSelectable(true)
            parent.addView(this)
        }
        val live = !offline.showingOffline
        val source = if (live) selectedSource else offline.selectedOffline?.source
        val dock = activity.sessionDock
        dock.removeAllViews()
        if (live) addSessionMenu(page)
        else line(activity.getString(R.string.phone_saved_session_state, sessionState(page.status)))
        val requests = if (live) page.currentInteractions?.entries.orEmpty() else emptyList()
        if (requests.isNotEmpty() && page.entries.any { it !in requests }) {
            line(activity.getString(R.string.phone_history_heading))
        }
        // The complete bit also covers unverified replay, shortened entries and live controls.
        // Only a known gap belongs above the conversation.
        val hidden = page.source.redaction == "present"
        val missing = page.source.missing
        val notice = when {
            olderNotSaved && (hidden || missing) -> R.string.phone_offline_missing_content
            olderNotSaved -> R.string.phone_offline_missing_older
            hidden && missing -> R.string.phone_missing_and_hidden
            hidden -> R.string.phone_redacted
            missing -> R.string.phone_missing
            else -> null
        }
        if (notice != null) line(activity.getString(notice))
        val entries = page.entries
        val prompt = page.exchangeUser
        val current = entries.indexOfFirst { it.seq == page.answerSeq }.takeIf { it >= 0 }
            ?: entries.lastIndex
        val lastUser = entries.indexOfLast { it is PhoneControlEntry.Message && it.role == "user" }
        val start = when {
            !live || newerOmitted || prompt != null -> 0
            lastUser >= 0 -> lastUser
            entries.any { it is PhoneControlEntry.Tool || it is PhoneControlEntry.Thinking } -> 0
            else -> current.coerceAtLeast(0)
        }
        val earlier = if (start > 0) activity.addDetails(body, earlierOpen, R.string.phone_earlier) { earlierOpen = it } else null
        val rows = if (live) openRows else mutableSetOf()
        val groups = if (live) openGroups else mutableSetOf()
        fun contextButton(entry: PhoneControlEntry): Button? {
            if (source == null || composer.draftSource == null || !composer.draftsReady ||
                composer.draftKey?.isAvailable() != true) return null
            return Button(activity).apply {
                if (live && page.operateSessions) {
                    visibility = if (replying) View.VISIBLE else View.GONE
                    contextButtons.add(this)
                }
                tool(R.string.phone_draft_add_context, R.drawable.ic_plus)
                layoutParams = LinearLayout.LayoutParams(dp(48), dp(48))
                setOnClickListener { composer.addDraftContext(source, page, entry) }
            }
        }
        fun output(parent: LinearLayout, entry: PhoneControlEntry, title: String, text: String) {
            val toggle = parent.disclosure(title, entry.seq in rows, { open ->
                if (open) rows.add(entry.seq) else rows.remove(entry.seq)
            }) { details ->
                line(text, details).tag = ConversationRow(entry.seq, content = true)
                if (entry.truncated && entry !is PhoneControlEntry.Tool) line(activity.getString(R.string.phone_truncated), details)
                if (entry is PhoneControlEntry.Tool) contextButton(entry)?.let { details.addView(it) }
            }
            toggle.tag = ConversationRow(entry.seq)
            if (entry is PhoneControlEntry.Tool) {
                val (symbol, ink) = when {
                    entry.denialReason != null -> "⊘" to CardColour.YELLOW.ink
                    entry.status == "failed" -> "✗" to CardColour.RED.ink
                    entry.status == "completed" -> "✓" to CardColour.GREEN.ink
                    entry.status == "cancelled" -> "■" to (Color.BLACK or MUTED)
                    else -> return
                }
                // The disclosure already speaks the full title without reading the glyph.
                toggle.text = activity.getString(R.string.phone_tool_icon, symbol, title)
                toggle.setTextColor(ink)
            }
        }
        if (prompt != null) {
            addMessage(body, page, prompt, source, contextButton(prompt), live).tag = ConversationRow(prompt.seq)
            if (prompt.truncated) line(activity.getString(R.string.phone_truncated))
            if (!olderNotSaved) line(activity.getString(R.string.phone_exchange_gap))
        }
        var anchor: View = body
        var index = 0
        while (index < entries.size) {
            val section = if (index < start && earlier != null) earlier else body
            val first = section.childCount
            val entry = entries[index++]
            when (entry) {
                is PhoneControlEntry.Tool -> {
                    val tools = mutableListOf(entry)
                    while (index < entries.size) {
                        val next = entries[index] as? PhoneControlEntry.Tool ?: break
                        tools.add(next)
                        index++
                    }
                    val ids = tools.map { it.seq }
                    section.disclosure(groupTitle(tools), ids.any { it in groups }, { open ->
                        if (open) groups.addAll(ids) else groups.removeAll(ids.toSet())
                    }) { list ->
                        for (tool in tools) {
                            output(list, tool, toolTitle(tool), tool.content.ifEmpty { activity.getString(R.string.phone_tool_empty) })
                        }
                    }.tag = ConversationRow(entry.seq, group = true)
                }
                is PhoneControlEntry.Thinking -> output(section, entry, activity.getString(R.string.phone_thinking), entry.text)
                is PhoneControlEntry.Message -> {
                    addMessage(section, page, entry, source, contextButton(entry), live).tag = ConversationRow(entry.seq)
                    if (entry.truncated) line(activity.getString(R.string.phone_truncated), section)
                }
                is PhoneControlEntry.Question, is PhoneControlEntry.Plan -> {
                    // The current card owns an exact duplicate. Keep different revisions in history.
                    if (entry !in requests) {
                        answers.addInteraction(page, entry) { line(it, section) }
                        if (entry.truncated) line(activity.getString(R.string.phone_truncated), section)
                    }
                    contextButton(entry)?.let { section.addView(it) }
                }
            }
            if (index - 1 == current && section === body) anchor = section.getChildAt(first)
        }
        if (live) {
            if (historyChanged) line(activity.getString(R.string.phone_history_changed))
            if (newerOmitted) line(activity.getString(R.string.phone_newer_omitted))
            val request = page.currentPermission != null || page.currentInteractions != null
            val priority = sessionPriority(page.status, page.failure, page.unreadTurnId)
            val error = priority == SessionPriority.ERROR
            val stopped = queueControls.stopped(page) && priority == SessionPriority.IDLE && !request
            if (!request || error) state(page, stopped && !page.queue?.entries.isNullOrEmpty())
            queueControls.addQueue(page, source?.agent?.ifBlank { null } ?: activity.getString(R.string.home_agent), stopped)
            if (page.failure == "warning" && (request || priority != SessionPriority.WARNING)) {
                line(activity.getString(R.string.phone_session_warning))
            }
            if (error) dock.addView(Button(activity).apply {
                setText(R.string.setup_back)
                pill()
                setOnClickListener {
                    if (isShown && sessionPage === page) activity.returnToSessions()
                }
            })
            if (!page.operateSessions) {
                line(activity.getString(R.string.phone_session_read_only), dock).apply {
                    gravity = Gravity.CENTER
                    setCompoundDrawablesRelativeWithIntrinsicBounds(R.drawable.ic_read, 0, 0, 0)
                    pad(0, 12)
                }
            } else {
                val parent = if (error || (page.currentPermission != null && !page.currentPermission.incomplete &&
                    page.currentPermission.options.size in 1..50)) activity.sessionMenu else dock
                parent.addView(reply(page))
            }
            val first = body.childCount
            answers.addCurrentInteractions(page) { line(it) }
            if (request && body.childCount > first) anchor = body.getChildAt(first)
        }
        answers.updateAnswerControls()
        stopControls.updateStopControl()
        settingControls.updateSettingControl()
        queueControls.updateQueueControls()
        return anchor
    }

    fun showSessions(forDraft: PhoneOfflineSource? = null) {
        activity.notification.leave()
        forgetHistoryPosition()
        composer.destinationDraft = forDraft
        sessionSelection.clearSelection()
        voice.stopVoicePlayback()
        voice.showingVoice = false
        activity.handler.removeCallbacks(refreshPoll)
        offline.showingOffline = false
        composer.closeDraftList()
        offline.clearSelectedCopy()
        actionHistory.closeHistory()
        target = null
        liveRow = null
        selectedSource = null
        openedPages = emptyList()
        sessionOpenedAtMs = null
        sessionPage = null
        newerOmitted = false
        historyChanged = false
        activity.conversation.removeAllViews()
        if (authority.period == null) authority.openReadIfNeeded() else readSessions()
    }

    fun readSessions(interaction: Boolean = true) {
        val current = authority.period ?: return
        if (!activity.foreground || !activity.deviceUsable()) return
        composer.closeDraftList()
        showingList = true
        activity.notification.cancelCheck()
        activity.handler.removeCallbacks(refreshPoll)
        if (!hasReceiverNetworkAccess(activity)) {
            activeScan = null
            displayList(current, PhoneSessionList(PhoneListState.OFFLINE))
            return
        }
        scanSessions(current, interaction, { showingList }) { page ->
            displayList(current, page)
            if (page.state == PhoneListState.CURRENT) {
                activity.notification.reconcile(current, page.rows.filter {
                    it.summary.unreadTurnId == null && it.summary.status !in setOf("waiting_permission", "disposing")
                }.mapTo(mutableSetOf()) { it.target })
            }
        }
    }

    /** Reuse one verified scan for browsing and choosing a voice destination. */
    fun scanSessions(
        current: PhoneControlPeriod, interaction: Boolean, stillViewing: () -> Boolean,
        complete: (PhoneSessionList) -> Unit,
    ) {
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding()
        if (binding == null) {
            activity.lockWorkspace(preserveAct = false)
            activity.render(R.string.phone_unpaired)
            return
        }
        val unchanged = PhoneControlStore(activity).grantGuard()
        val started = SystemClock.elapsedRealtime()
        val browser = PhoneControlBrowser(activity.client, current, interaction)
        // Passive scans supersede each other without cancelling Saved or action-history work.
        val token = if (interaction) activity.generation.incrementAndGet() else activity.generation.get()
        activeScan = browser
        busyScanToken = token.takeIf { interaction }
        if (interaction) {
            activity.busy = true
            activity.render()
        }
        fun active() = activeScan === browser && activity.foreground && activity.active(token)
        fun nextBatch() {
            activity.networkExecutor.execute {
                val result = browser.batch {
                    active() && current.isActive(SystemClock.elapsedRealtime()) &&
                        pairing.binding() == binding && SystemClock.elapsedRealtime() - started < SCAN_TIMEOUT_MS
                }
                activity.runOnUiThread {
                    if (!active()) return@runOnUiThread
                    val now = SystemClock.elapsedRealtime()
                    val bound = pairing.binding() == binding && unchanged() &&
                        (authority.currentStatus as? PhoneControlStatus.Granted)?.value == current.grant
                    val expired = now - started >= SCAN_TIMEOUT_MS
                    val viewing = stillViewing() && authority.period === current
                    if (viewing && bound && !expired && current.isActive(now) &&
                        result is PhoneControlResult.Value && result.value == null) {
                        nextBatch()
                        return@runOnUiThread
                    }
                    activeScan = null
                    busyScanToken = null
                    if (interaction) activity.busy = false
                    when {
                        !viewing -> return@runOnUiThread
                        result is PhoneControlResult.Failure -> activity.showFailure(result.outcome)
                        !bound -> {
                            activity.lockWorkspace(preserveAct = false)
                            activity.render(R.string.phone_revoked)
                        }
                        !current.isActive(now) -> activity.renewReadWorkspace()
                        expired -> complete(PhoneSessionList(PhoneListState.STALE))
                        result is PhoneControlResult.Value -> {
                            val page = requireNotNull(result.value)
                            if (interaction && page.state != PhoneListState.OFFLINE && page.state != PhoneListState.STALE) {
                                current.confirmInteraction(now, started)
                            }
                            authority.scheduleExpiry()
                            complete(page)
                        }
                    }
                }
            }
        }
        nextBatch()
    }

    private fun displayList(current: PhoneControlPeriod, page: PhoneSessionList) {
        activity.handler.removeCallbacks(expireList)
        if (page.state == PhoneListState.CURRENT || page.state == PhoneListState.STOPPED) {
            lastChecked = current.grant to System.currentTimeMillis()
        }
        if (browsePage == null && (!reconciliation.reconciliationLoaded || reconciliation.pendingActions.isNotEmpty())) {
            reconciliation.scheduleReconciliation(0)
        }
        val container = activity.conversation
        val reuse = listPeriod === current && listNoticeView?.parent === container
        val previousList = browsePage
        val sameList = reuse && page == previousList && page.state != PhoneListState.STALE
        if (!sameList) browsePage = page
        activity.render()
        container.visibility = View.VISIBLE
        scheduleRefresh()
        if (page.state != PhoneListState.STALE && page.state != PhoneListState.OFFLINE) {
            activity.handler.postDelayed(expireList, LIST_LIFETIME_MS)
        }
        listExpires = SystemClock.elapsedRealtime() + LIST_LIFETIME_MS
        if (sameList) return
        val existing = if (reuse) cards() else emptyList()
        val wanted = page.rows.mapTo(mutableSetOf()) { it.target }
        val anchor = returnPosition?.takeIf { it.grant == current.grant }
            ?: listPosition(current, existing.filter { it.target in wanted })
        returnPosition = null
        activity.refreshMenu()
        if (!reuse) {
            listPeriod = current
            container.removeAllViews()
            listNoticeView = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL }
            container.addView(listNoticeView)
        }
        val notice = listNotice(page, current)
        val panel = requireNotNull(listNoticeView)
        panel.removeAllViews()
        if (notice != null) {
            val icon = when (page.state) {
                PhoneListState.CURRENT -> R.drawable.ic_empty
                PhoneListState.STOPPED -> R.drawable.ic_stopped
                PhoneListState.OFFLINE -> R.drawable.ic_unreachable
                PhoneListState.STALE -> R.drawable.ic_clock
                PhoneListState.UNCHECKED -> null
            }
            panel.addView(TextView(activity).apply {
                text = notice
                if (icon != null) placeholder(icon) else label(16, ink = MUTED)
            })
            if (page.state == PhoneListState.CURRENT || page.state == PhoneListState.STOPPED) {
                panel.addView(TextView(activity).apply {
                    setText(if (page.state == PhoneListState.STOPPED) R.string.home_stopped_note else R.string.home_empty_note)
                    gravity = Gravity.CENTER
                    label(18, ink = MUTED)
                    pad(0, 10)
                })
            }
        }
        for (card in existing) if (card.target !in wanted) container.removeView(card.rowView())
        bindCards(current, page.rows, existing)
        close.update()
        hiddenNotice?.let { container.removeView(it) }
        val count = page.hiddenCount
        hiddenNotice = if (count != null && count > 0) TextView(activity).apply {
            text = resources.getQuantityString(R.plurals.phone_sessions_hidden, count, count)
            label(16, ink = MUTED)
            gravity = Gravity.CENTER
            pad(8, 12)
        } else null
        hiddenNotice?.let { container.addView(it) }
        if (page.rows.isNotEmpty() && anchor != null) restoreListPosition(page, anchor)
    }

    private fun PhoneSessionCard.rowView(): View = parent as? PhoneSwipeRow ?: this

    private fun cards() = activity.conversation.children.mapNotNull {
        when (it) {
            is PhoneSessionCard -> it
            is PhoneSwipeRow -> it.children.filterIsInstance<PhoneSessionCard>().firstOrNull()
            else -> null
        }
    }.toList()

    fun showClosing(targets: Set<PhoneControlTarget>) {
        val rows = browsePage?.rows ?: return
        for (card in cards()) {
            if (card.closing == (card.target in targets)) continue
            val index = rows.indexOfFirst { it.target == card.target }
            if (index < 0) continue
            val row = rows[index]
            card.bind(row, sessionState(row.summary.status), index + 1, rows.size, card.target in targets)
        }
    }

    private fun bindCards(current: PhoneControlPeriod, rows: List<PhoneSessionRow>, existing: List<PhoneSessionCard>) {
        val container = activity.conversation
        val byTarget = existing.associateBy { it.target }
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding()
        val grantUnchanged = PhoneControlStore(activity).grantGuard()
        fun canUse(): Boolean {
            val now = SystemClock.elapsedRealtime()
            return !activity.capture.recording && showingList && listPeriod === current && authority.period === current && now < listExpires &&
                activity.foreground && activity.deviceUsable() && current.isActive(now) &&
                (authority.currentStatus as? PhoneControlStatus.Granted)?.value == current.grant &&
                binding != null && pairing.binding() == binding && grantUnchanged()
        }
        var reordered = existing.map { it.target } != rows.map { it.target }
        for ((index, row) in rows.withIndex()) {
            val target = row.target
            val previous = byTarget[target]
            val writable = row.operateSessions && row.summary.status != "disposing" && composer.destinationDraft == null
            val replace = previous != null && ((previous.parent is PhoneSwipeRow) != writable ||
                writable && previous.tag != row)
            if (replace) {
                reordered = true
                container.removeView(previous.rowView())
            }
            val card = previous?.takeUnless { replace } ?: PhoneSessionCard(activity, target, ::canUse) { summary ->
                returnPosition = listPosition(current, cards())
                selectTarget(target, PhoneOfflineSource(current.grant.receiverIdentity, target,
                    summary.name, summary.agent, summary.project))
                container.removeAllViews()
                activity.withNetwork { readTarget() }
            }
            card.bind(row, sessionState(row.summary.status), index + 1, rows.size)
            // Move attached children without detaching the accessibility or touch target.
            if (card.parent == null) {
                card.tag = row
                container.addView(if (writable) close.wrap(card, row) {
                    canUse() && browsePage?.rows?.contains(row) == true && card.isShown
                } else card)
            } else if (reordered) card.rowView().bringToFront()
        }
    }

    private fun restoreListPosition(page: PhoneSessionList, anchor: ListPosition) {
        activity.scroll.doOnNextLayout { scroll ->
            if (browsePage !== page || !activity.foreground) return@doOnNextLayout
            val cards = cards()
            val card = cards.firstOrNull { it.target == anchor.target }
            scroll.scrollTo(0, if (card == null) anchor.scrollY else viewTop(card) - anchor.offset)
        }
    }

    private fun viewTop(view: View): Int {
        val bounds = Rect()
        view.getDrawingRect(bounds)
        activity.scroll.offsetDescendantRectToMyCoords(view, bounds)
        return bounds.top
    }

    private fun listPosition(current: PhoneControlPeriod, cards: List<PhoneSessionCard>): ListPosition? {
        val scroll = activity.scroll
        var first: ListPosition? = null
        for (card in cards) {
            val offset = viewTop(card) - scroll.scrollY
            if (offset >= scroll.height) break
            if (offset + card.height <= 0) continue
            val position = ListPosition(current.grant, card.target, offset, scroll.scrollY)
            if (card.accessibilityFocus() != null || card.hasFocus()) return position
            // Leave the top of the list at the top. A scrolled viewport can start between cards.
            if (first == null && scroll.scrollY > 0) first = position
        }
        return first
    }

    fun listNotice(page: PhoneSessionList, current: PhoneControlPeriod): String? = when (page.state) {
        PhoneListState.CURRENT -> if (page.rows.isEmpty()) activity.getString(R.string.phone_no_sessions) else null
        PhoneListState.UNCHECKED -> activity.getString(R.string.phone_sessions_unchecked)
        PhoneListState.STOPPED -> activity.getString(R.string.phone_sessions_stopped)
        PhoneListState.OFFLINE -> activity.getString(R.string.notification_offline)
        PhoneListState.STALE -> {
            val time = lastChecked?.takeIf { it.first == current.grant }?.second
            if (time == null) activity.getString(R.string.phone_sessions_stale)
            else activity.getString(R.string.phone_sessions_last_checked, android.text.format.DateFormat.getTimeFormat(activity).format(java.util.Date(time)))
        }
    }

    fun leaveList() {
        close.leave()
        results.clear()
        if (busyScanToken == activity.generation.get()) activity.busy = false
        busyScanToken = null
        activeScan = null
        showingList = false
        browsePage = null
        listPeriod = null
        listNoticeView = null
        hiddenNotice = null
        activity.handler.removeCallbacks(expireList)
    }

    fun sessionsChanged() {
        if (!showingList || !activity.foreground || !activity.deviceUsable()) return
        if (activity.busy) scheduleRefresh() else readSessions(interaction = false)
    }

    fun readTarget(older: Boolean = false, interaction: Boolean = !restoringHistory, restart: Boolean = false,
        onRead: ((PhoneControlReply.SessionPage?) -> Unit)? = null) {
        val current = authority.period ?: return
        val requested = target ?: return
        fun stillViewingTarget() = target == requested && !sessionSelection.showingSelection &&
            !composer.showingDrafts && !offline.showingOffline && !actionHistory.showingActionHistory && !voice.showingVoice
        if (!interaction && !stillViewingTarget()) return
        val local = offline.offlineKey
        val receiver = current.grant.receiverIdentity
        val selected = selectedSource?.takeIf { it.target == requested && it.receiver == receiver }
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
        activity.handler.removeCallbacks(refreshPoll)
        authority.task({ maySend ->
            fun permitted() = activity.foreground && maySend() && pairing.binding() == binding &&
                current.isActive(SystemClock.elapsedRealtime())
            // Names and copy IDs can change without advancing the history revision.
            val summary = run {
                val after = BigInteger(requested.subjectId, 16).subtract(BigInteger.ONE).toString(16).padStart(32, '0')
                when (val result = activity.client.listSessions(current, SystemClock.elapsedRealtime(),
                    requested.controllerId, after, limit = 1, interaction = false, maySend = ::permitted)) {
                    is PhoneControlResult.Failure -> return@task result
                    is PhoneControlResult.Value -> result.value.sessions.singleOrNull { it.subjectId == requested.subjectId }
                }
            }
            val source = summary?.let { PhoneOfflineSource(receiver, requested, it.name, it.agent, it.project) }
                ?: PhoneOfflineSource(receiver, requested, activity.getString(R.string.phone_open_session), "", "")
            val fence = if (interaction && local != null) offlineResult {
                PhoneControlResult.Value(activity.offlineStore.sourceFence(source))
            } else null
            fun read(cursor: Long, revision: Long, limit: Int, userInteraction: Boolean): PhoneControlResult<PhoneControlReply.SessionPage> {
                return activity.client.readSession(current, requested, SystemClock.elapsedRealtime(), before = cursor,
                    limit = limit, expectedRevision = revision, interaction = userInteraction, maySend = ::permitted)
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
                                if (local == null || openedAt == null) message = R.string.phone_offline_not_saved
                                else {
                                    val save = offlineResult {
                                        val key = local.key()
                                            ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                                        if (!activity.foreground || !maySend() || fence !is PhoneControlResult.Value ||
                                            !activity.offlineStore.allowSource(source, fence.value)) {
                                            return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                                        }
                                        PhoneControlResult.Value(activity.offlineStore.save(source, pages.asSequence(), false, openedAt,
                                            System.currentTimeMillis(), offline.offlineBudget(), key) {
                                            permitted() && local.isAvailable()
                                        })
                                    }
                                    message = when (save) {
                                        is PhoneControlResult.Failure -> R.string.phone_offline_failed
                                        is PhoneControlResult.Value -> if (save.value == PhoneOfflineSave.KEEP_EXISTING) null else offline.offlineSaveMessage(save.value)
                                    }
                                }
                            }
                            PhoneControlResult.Value(PhoneTargetRead(refresh.value, pages, message, source, summary))
                        }
                    }
                }
            }
        }, { outcome ->
            if (!activity.foreground || (!interaction && !stillViewingTarget())) return@task
            onRead?.invoke(null)
            if (older && outcome == PhoneControlOutcome.STALE_SUBJECT) {
                readTarget(interaction = false, restart = true)
            } else {
                activity.showFailure(outcome, ended = interaction && previous == null && selected != null)
                if (outcome == PhoneControlOutcome.UNAVAILABLE) scheduleRefresh()
            }
        }, stale = {
            if (activity.foreground && !activity.isDestroyed && !activity.isFinishing && stillViewingTarget()) {
                onRead?.invoke(null)
                scheduleRefresh()
            }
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
            if (previous != null && page.revision == previous.revision && !page.sameSnapshot(previous)) {
                activity.showFailure(PhoneControlOutcome.MALFORMED)
                return@task
            }
            // A retained gap warning is not a new gap. Each authenticated read has its own operation ID.
            val sameHistory = !older && !interaction && previous != null && page.revision == previous.revision &&
                page.operateSessions == previous.operateSessions &&
                (!refresh.missingOlder || historyChanged && page.copy(operationId = previous.operationId) == previous)
            val unchanged = sameHistory && page.context == previous.context &&
                page.limits == previous.limits && page.projectPath == previous.projectPath && result.summary == liveRow
            if (older) {
                if (previous == null || !page.sameSnapshot(previous) || page.answerSeq != null ||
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
                earlierOpen = true
                newerOmitted = newerOmitted || combined.size > HISTORY_WINDOW
                sessionPage = page.copy(entries = combined.take(HISTORY_WINDOW),
                    exchangeUser = previous.exchangeUser?.takeIf { it.seq < page.nextBefore }, complete = page.complete && previous.complete, source = source)
                historyChanged = false
            } else if (sameHistory) {
                if (!unchanged) sessionPage = previous.copy(context = page.context, limits = page.limits, projectPath = page.projectPath)
            } else {
                historyChanged = if (interaction) false else refresh.missingOlder
                sessionPage = page
                newerOmitted = false
            }
            if (!older && page.unreadTurnId == null && page.currentPermission == null &&
                page.currentInteractions == null && page.status !in setOf("waiting_permission", "disposing")) {
                activity.notification.reconcile(current, setOf(requested))
            }
            liveRow = result.summary
            selectedSource = result.source
            if (!page.operateSessions) replying = false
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
            val position = if (!unchanged && previous != null && !older) readingPosition() else null
            activity.render(result.saveMessage)
            activity.conversation.visibility = View.VISIBLE
            if (!unchanged) {
                val displayed = requireNotNull(sessionPage)
                val anchor = displayPage(displayed)
                if (previous == null && restoring == null) activity.showConversationStart(anchor)
                if (position != null) activity.scroll.doOnNextLayout {
                    if (activity.foreground && sessionPage === displayed) restorePosition(position)
                }
            }
            if (restoring != null && lockedHistory === restoring) {
                lockedHistory = null
                activity.restoreScrollAfterLayout()
            }
            if (!older) composer.refreshWaitingReview(page)
            onRead?.invoke(page)
            stopControls.maybeDispatchReplacement(page)
            scheduleRefresh()
        }
    }

    /** Neovim shows the same words. tests/fixtures/session_status.json checks both sides. */
    fun sessionState(status: String): String {
        val state = when (status) {
            "starting", "configuring" -> R.string.phone_state_starting
            "ready" -> R.string.phone_state_ready
            "admitting", "preparing" -> R.string.phone_state_preparing
            "prompting", "running" -> R.string.phone_state_responding
            "waiting_permission" -> R.string.phone_state_waiting_permission
            "disposing" -> R.string.phone_state_disposing
            "cancelling" -> R.string.phone_state_cancelling
            else -> R.string.phone_state_error
        }
        return activity.getString(state)
    }

    fun cancelRefresh() {
        activity.notification.cancelCheck()
        cancelPendingReceipt()
        leaveList()
        activity.handler.removeCallbacks(refreshPoll)
    }

    fun scheduleRefresh() {
        activity.handler.removeCallbacks(refreshPoll)
        if (activity.foreground && activity.deviceUsable() && authority.period?.isActive(SystemClock.elapsedRealtime()) == true && (showingList || target != null || sessionSelection.showingSelection)) {
            activity.handler.postDelayed(refreshPoll, REFRESH_INTERVAL_MS)
        }
    }
}

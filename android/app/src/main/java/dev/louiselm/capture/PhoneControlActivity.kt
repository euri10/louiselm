package dev.louiselm.capture

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
import android.app.Dialog
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.window.OnBackInvokedCallback
import android.window.OnBackInvokedDispatcher
import androidx.core.content.ContextCompat
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.doOnNextLayout
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

private data class PendingVoicePermission(val source: PhoneOfflineSource, val online: PhoneControlPeriod, val local: PhoneLocalKey)

/**
 * Owns the phone screen lifecycle, permission prompts, the shared network worker and generation.
 * The worker transfers to a configuration successor; feature components and their
 * lifecycle fences are always new.
 */
open class PhoneControlActivity : Activity() {
    internal val captureExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    internal lateinit var capture: HomeCapture
        private set
    private lateinit var homeTitle: TextView
    private lateinit var settings: LinearLayout
    private lateinit var newSession: Button
    internal var showingSettings = false
        private set
    internal val authority = PhoneControlAuthority(this)
    internal val saved = PhoneSaved(this)
    internal val localData = PhoneLocalData(this)
    internal val composer = PhoneComposer(this)
    internal val textDrafts = PhoneTextDrafts(this)
    internal val voice = PhoneVoiceControls(this)
    internal val voiceArchive = PhoneVoiceArchive(this)
    internal val offline = PhoneOfflineCopies(this)
    internal val answers = PhoneAnswerCards(this)
    internal val queueControls = PhoneQueueControls(this)
    internal val settingControls = PhoneSettingControls(this)
    internal val stopControls = PhoneStopControls(this)
    internal val notification = NotificationNavigation(this)
    internal val attention = PhoneAttentionNavigation(this)
    internal val sessionSelection = PhoneSessionSelection(this)
    internal val sessionScreen = PhoneSessionScreen(this)
    internal val reconciliation = PhoneActionReconciliation(this)
    internal val actionHistory = PhoneActionHistoryScreen(this)

    internal var networkExecutor: ExecutorService = Executors.newSingleThreadExecutor()
        private set
    // A slow receipt must never queue a read or a user action behind it.
    internal var receiptExecutor: ExecutorService = Executors.newSingleThreadExecutor()
        private set
    internal var sealedDraftSaveFailed = AtomicBoolean()
        private set
    internal val generation = AtomicLong()
    internal val handler = Handler(Looper.getMainLooper())
    internal lateinit var client: PhoneControlClient
    internal lateinit var voiceJobs: PhoneVoiceJobClient
    internal lateinit var pendingActionsStore: PendingPhoneActionStore
    internal lateinit var offlineStore: PhoneOfflineStore
    internal lateinit var offlineKeyStore: PhoneLocalKeyStore
    internal lateinit var draftStore: PhoneDraftStore
    internal lateinit var draftKeyStore: PhoneLocalKeyStore
    internal lateinit var voiceStore: PhoneVoiceStore
    internal lateinit var statusView: TextView
    private lateinit var introView: TextView
    private lateinit var homeMenu: LinearLayout
    private lateinit var menuButton: Button
    private var menuOpen = false
    private lateinit var workspaceContent: LinearLayout
    private lateinit var refreshButton: Button
    private lateinit var sessionsButton: Button
    private lateinit var olderButton: Button
    internal lateinit var conversation: LinearLayout
    internal lateinit var scroll: ScrollView
        private set
    @Volatile private var screenSuspended = false
    private class ScrollPosition(val offset: Int)
    private data class RetainedWorkspace(
        val executor: ExecutorService,
        val sealedDraftSaveFailed: AtomicBoolean,
        val history: PhoneHistoryPosition?,
        val scroll: ScrollPosition?,
    )
    private var retainingWorkspace = false
    private var lockedScroll: ScrollPosition? = null
    private var pausedScroll: Int? = null
    private var pendingNetworkAction: (() -> Unit)? = null
    internal var busy = false
    @Volatile internal var foreground = false
    private var voicePermission: PendingVoicePermission? = null
    private var sendReview: AlertDialog? = null
    private val screenResumeCheck = Runnable { resumeScreenIfReady() }
    private val screenOff = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                Intent.ACTION_SCREEN_OFF -> suspendScreen()
                Intent.ACTION_SCREEN_ON, Intent.ACTION_USER_PRESENT -> resumeScreenIfReady()
                SESSIONS_CHANGED -> sessionScreen.sessionsChanged()
                PHONE_OFFLINE_REVOKED -> {
                    lockWorkspace(preserveAct = false)
                    render(R.string.phone_revoked)
                }
                PHONE_OFFLINE_DENIED -> {
                    lockWorkspace()
                    render(R.string.phone_out_of_scope)
                }
            }
        }
    }

    /** Protect the dialog's independent window before showing it on the main thread. */
    internal fun showSecureDialog(dialog: Dialog) {
        checkNotNull(dialog.window).addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        dialog.show()
    }

    internal fun showReview(dialog: AlertDialog) {
        sendReview?.dismiss()
        sendReview = dialog
        dialog.setOnDismissListener { if (sendReview === dialog) sendReview = null }
        showSecureDialog(dialog)
    }

    internal fun dismissReview() {
        sendReview?.dismiss()
        sendReview = null
    }

    /** A disclosure keeps its contents next in the reading order when opened. */
    internal fun addDetails(
        parent: LinearLayout, expanded: Boolean = false, label: Int = R.string.phone_details,
        changed: (Boolean) -> Unit = {},
    ): LinearLayout {
        val details = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        val toggle = Button(this).apply {
            setText(label)
            isAllCaps = false
            minHeight = (48 * resources.displayMetrics.density).toInt()
        }
        fun show(open: Boolean) {
            details.visibility = if (open) View.VISIBLE else View.GONE
            toggle.stateDescription = getString(if (open) R.string.phone_tools_expanded else R.string.phone_tools_collapsed)
        }
        show(expanded)
        toggle.setOnClickListener {
            val opening = details.visibility != View.VISIBLE
            show(opening)
            changed(opening)
        }
        parent.addView(toggle)
        parent.addView(details)
        return details
    }

    internal fun hasConversation(): Boolean = ::conversation.isInitialized

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        val retained = lastNonConfigurationInstance as? RetainedWorkspace
        if (retained != null) {
            networkExecutor.shutdown()
            networkExecutor = retained.executor
            sealedDraftSaveFailed = retained.sealedDraftSaveFailed
        }
        if (retained?.history != null) {
            sessionScreen.restoreHistoryPosition(retained.history)
            lockedScroll = retained.scroll
        } else if (this !is MainActivity) {
            if (intent.action == NOTIFICATION_ACTION) notification.readIntent(intent)
            else attention.readIntent(intent)
        }
        capture = HomeCapture(this)
        client = PhoneControlClient(applicationContext)
        voiceJobs = PhoneVoiceJobClient(applicationContext, client)
        pendingActionsStore = PendingPhoneActionStore(applicationContext)
        val downloadRoot = File(filesDir, "phone-offline-v1")
        offlineStore = PhoneOfflineStore(downloadRoot)
        offlineKeyStore = PhoneLocalKeyStore(applicationContext, downloadRoot)
        val draftRoot = File(filesDir, "phone-drafts-v1")
        draftStore = PhoneDraftStore(draftRoot)
        draftKeyStore = PhoneLocalKeyStore(applicationContext, draftRoot, "phone-draft-key-v1", draft = true)
        voiceStore = PhoneVoiceStore(applicationContext)
        val page = contentView()
        scroll = page
        // Resize the actual scroll viewport so native focus scrolling keeps the editor above the IME.
        val safeArea = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            // Never let Android serialize or restore the protected View hierarchy.
            isSaveFromParentEnabled = false
            addView(page, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
            addView(homeMenu)
            addView(capture.footer)
        }
        WindowCompat.setDecorFitsSystemWindows(window, false)
        ViewCompat.setOnApplyWindowInsetsListener(safeArea) { view, insets ->
            val safe = insets.getInsets(WindowInsetsCompat.Type.systemBars() or
                WindowInsetsCompat.Type.displayCutout() or WindowInsetsCompat.Type.ime())
            view.setPadding(safe.left, safe.top, safe.right, safe.bottom)
            insets
        }
        setContentView(safeArea)
        configureSessionBack()
        val lockEvents = IntentFilter(Intent.ACTION_SCREEN_OFF).apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_USER_PRESENT)
            addAction(PHONE_OFFLINE_REVOKED)
            addAction(PHONE_OFFLINE_DENIED)
            addAction(SESSIONS_CHANGED)
        }
        ContextCompat.registerReceiver(this, screenOff, lockEvents, ContextCompat.RECEIVER_NOT_EXPORTED)
        authority.initializeStatus()
    }

    internal fun showConversationStart() {
        scroll.doOnNextLayout {
            if (foreground && conversation.isShown && sessionScreen.sessionPage != null && !sessionScreen.replying) {
                val bounds = android.graphics.Rect()
                conversation.getDrawingRect(bounds)
                scroll.offsetDescendantRectToMyCoords(conversation, bounds)
                scroll.scrollTo(0, bounds.top)
            }
        }
    }

    override fun onStart() {
        super.onStart()
        capture.start()
    }

    override fun onResume() {
        super.onResume()
        foreground = true
        if (!phoneLocalDeviceUsable(this)) suspendScreen()
        if (screenSuspended) {
            resumeScreenIfReady()
            return
        }
        resumeWorkspace()
    }

    private fun resumeScreenIfReady() {
        handler.removeCallbacks(screenResumeCheck)
        if (!foreground || !screenSuspended || isDestroyed || isFinishing) return
        // The Activity can resume before keyguard finishes going away, with screen-on
        // already delivered. Keep the fence until Android reports an unlocked device.
        if (phoneLocalDeviceUsable(this)) resumeScreen()
        else handler.postDelayed(screenResumeCheck, 250L)
    }

    private fun resumeScreen() {
        screenSuspended = false
        pausedScroll = null
        if (!localData.localLoadAttempted) localData.openLocalData()
        if (offline.awaitingUnlock || composer.awaitingUnlock) {
            restoreLocalPosition()
            return
        }
        // Status initialization itself might have been fenced by screen-off.
        authority.initializeStatus()
    }

    internal fun restoreLocalPosition(): Boolean {
        if (offline.awaitingUnlock) {
            offline.restoreAfterUnlock()
            return true
        }
        if (composer.awaitingUnlock) {
            composer.restoreAfterUnlock()
            return true
        }
        return false
    }

    private fun resumeWorkspace() {
        pausedScroll = null
        if (!localData.localLoadAttempted) localData.openLocalData()
        if (showingSettings) {
            val current = authority.period
            if (current == null) render() else authority.recheckOnResume(current) { render() }
            return
        }
        if (restoreLocalPosition()) return
        offline.schedulePinRefresh()
        if (voice.showingVoice) {
            if (authority.period?.isActive(SystemClock.elapsedRealtime()) == true && composer.draftKey?.isAvailable() == true) voiceArchive.showVoiceArchive()
            else saved.show()
            return
        }
        if (composer.showingSaved) {
            saved.show()
            return
        }
        if (composer.showingDrafts && composer.draftKey?.isAvailable() == true) {
            conversation.visibility = View.VISIBLE
            render()
            return
        }
        if (offline.showingOffline) {
            if (offline.offlineKey?.isAvailable() == true) {
                conversation.visibility = View.VISIBLE
                reconciliation.scheduleReconciliation(0)
                render()
                return
            }
        }
        val current = authority.period ?: run {
            conversation.visibility = View.VISIBLE
            render()
            authority.openReadIfNeeded()
            return
        }
        conversation.visibility = View.GONE
        authority.recheckOnResume(current) {
            if (notification.open()) return@recheckOnResume
            reconciliation.scheduleReconciliation(0)
            if (sessionSelection.showingSelection && hasReceiverNetworkAccess(this)) {
                sessionSelection.refreshSelection(interaction = false)
            }
            else if (sessionSelection.showingSelection) {
                conversation.removeAllViews()
                render(R.string.phone_unavailable)
            }
            else if (actionHistory.showingActionHistory && hasReceiverNetworkAccess(this)) actionHistory.readActionHistory()
            else if (sessionScreen.target == null) sessionScreen.readSessions(interaction = false)
            else if (hasReceiverNetworkAccess(this)) sessionScreen.readTarget(interaction = false)
            else render(R.string.phone_unavailable)
        }
    }

    private var updateSessionBack: (() -> Unit)? = null

    private fun atHome() = sessionScreen.target == null && !sessionSelection.showingSelection &&
        !offline.showingOffline && !composer.showingDrafts && !voice.showingVoice &&
        !actionHistory.showingActionHistory && !notification.waiting && !showingSettings

    private fun handlesBack() = foreground && deviceUsable() && (!atHome() || menuOpen)

    internal fun pairingChanged() {
        lockWorkspace(preserveAct = false)
        authority.initializeStatus()
    }

    private fun returnToSessions() {
        if (!handlesBack()) return
        if (menuOpen) {
            closeMenu()
        } else if (!busy || showingSettings) {
            showingSettings = false
            sessionScreen.showSessions()
            render()
        }
    }

    private fun configureSessionBack() {
        if (Build.VERSION.SDK_INT < 33) return
        val dispatcher = onBackInvokedDispatcher
        val callback = OnBackInvokedCallback { returnToSessions() }
        var registered = false
        updateSessionBack = {
            val needed = handlesBack()
            if (needed != registered) {
                if (needed) dispatcher.registerOnBackInvokedCallback(OnBackInvokedDispatcher.PRIORITY_DEFAULT, callback)
                else dispatcher.unregisterOnBackInvokedCallback(callback)
                registered = needed
            }
        }
    }

    @SuppressLint("GestureBackNavigation") // API 33+ uses OnBackInvokedDispatcher above. This fallback serves API 30–32.
    @Deprecated("Android 30–32 route Back through Activity")
    @Suppress("DEPRECATION") // Older devices need the platform fallback outside a Session.
    override fun onBackPressed() {
        if (handlesBack()) returnToSessions() else super.onBackPressed()
    }

    override fun onPause() {
        if (!screenSuspended) pausedScroll = scroll.scrollY
        closeMenu()
        settings.visibility = View.GONE
        dismissReview()
        voice.stopVoicePlayback()
        foreground = false
        updateSessionBack?.invoke()
        handler.removeCallbacks(screenResumeCheck)
        localData.dismissLostDraftDialog()
        queueControls.dismissEditDialog()
        reconciliation.invalidateAvailability()
        sessionScreen.cancelRefresh()
        offline.cancelPinRefresh()
        reconciliation.cancelPoll()
        conversation.visibility = View.GONE
        actionHistory.renderPreviousSend(unlocked = false)
        if (sessionSelection.showingSelection) {
            sessionSelection.resetChoice()
            conversation.removeAllViews()
        }
        composer.hideComposerControls()
        answers.hideAnswerStatus()
        voice.hideVoiceControls()
        super.onPause()
    }

    override fun onStop() {
        capture.stop()
        if (voice.recording) voice.stopVoice(false)
        voice.cancelVoicePreparation()
        super.onStop()
    }

    override fun onRetainNonConfigurationInstance(): Any {
        // Android guarantees an immediate successor if it requests this instance.
        // Transfer the worker so sealed writes from this Activity precede the next
        // Activity's load. Only opaque navigation survives, never keys, pages, or actions.
        retainingWorkspace = true
        val history = if (screenSuspended && !sessionScreen.restoringHistory) null else sessionScreen.positionForRecreation()
        return RetainedWorkspace(networkExecutor, sealedDraftSaveFailed, history,
            history?.let { lockedScroll ?: ScrollPosition(pausedScroll ?: scroll.scrollY) })
    }

    override fun onDestroy() {
        capture.destroy()
        if (voice.recording) voice.stopVoice(false)
        voice.cancelVoicePreparation()
        generation.incrementAndGet()
        pendingNetworkAction = null
        stopControls.clearReplacement()
        authority.clearAuthority()
        offline.closeOfflineKey()
        offline.clearOfflinePage()
        if (retainingWorkspace) composer.sealPendingDrafts()
        composer.clearDrafts()
        composer.clearInput()
        sessionScreen.clearBrowseForReview()
        conversation.removeAllViews()
        answers.clearQuestionAndPlanCards()
        stopControls.clearStopCard()
        settingControls.clearSettingCards()
        handler.removeCallbacksAndMessages(null)
        unregisterReceiver(screenOff)
        receiptExecutor.shutdownNow()
        if (!retainingWorkspace) networkExecutor.shutdown()
        super.onDestroy()
    }

    private fun contentView(): ScrollView {
        val padding = (16 * resources.displayMetrics.density).toInt()
        val content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(padding, padding, padding, padding)
        }
        val column = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        workspaceContent = column
        fun add(view: View) = column.addView(view, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT,
        ))
        settings = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        fun setting(view: View) = settings.addView(view)
        homeTitle = TextView(this).apply {
            setText(R.string.phone_sessions)
            textSize = 28f
            isAccessibilityHeading = true
            setTypeface(typeface, android.graphics.Typeface.BOLD)
        }
        introView = TextView(this).apply { text = getString(R.string.phone_intro); textSize = 16f }
        capture.addSettings(settings)
        setting(introView)
        statusView = TextView(this).apply { textSize = 18f; setPadding(0, padding / 2, 0, padding / 2) }
        add(statusView)
        offline.addPinWarning(::add)
        localData.addRetryControl(::add)
        authority.addEnrollmentControls(::setting, ::add)
        val workspaceBar = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        fun addBarButton(view: Button) {
            view.isAllCaps = false
            view.minWidth = 0
            view.setPadding(padding / 4, 0, padding / 4, 0)
            workspaceBar.addView(view, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        }
        workspaceBar.addView(homeTitle, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 2f))
        authority.addLockControl(::addBarButton)
        refreshButton = Button(this).apply {
            text = getString(R.string.phone_refresh)
            setOnClickListener {
                if (screenSuspended) {
                    resumeScreenIfReady()
                    return@setOnClickListener
                }
                if (sessionSelection.showingSelection) {
                    sessionSelection.clearProjectAndAgent()
                    conversation.removeAllViews()
                }
                withNetwork {
                    if (authority.period == null) authority.openReadIfNeeded()
                    else if (notification.waiting) notification.open()
                    else if (sessionSelection.showingSelection) sessionSelection.refreshSelection()
                    else if (actionHistory.showingActionHistory) actionHistory.readActionHistory()
                    else if (sessionScreen.target == null) sessionScreen.readSessions() else sessionScreen.readTarget()
                }
            }
        }
        addBarButton(refreshButton)
        menuButton = Button(this).apply {
            setOnClickListener {
                if (menuOpen) closeMenu()
                else {
                    menuOpen = true
                    renderMenu()
                    refreshMenu()
                    updateSessionBack?.invoke()
                }
            }
        }
        addBarButton(menuButton)
        column.addView(workspaceBar, 0)
        homeMenu = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        fun addTool(view: Button, action: () -> Unit) {
            view.isAllCaps = false
            view.setOnClickListener {
                closeMenu()
                action()
            }
            homeMenu.addView(view)
        }
        newSession = Button(this).apply { setText(R.string.phone_selection); visibility = View.GONE }
        addTool(newSession) { withNetwork { sessionSelection.showSelection() } }
        saved.addTool(::addTool)
        addTool(Button(this).apply { setText(R.string.home_settings) }) {
            showingSettings = true
            sessionScreen.cancelRefresh()
            conversation.removeAllViews()
            scroll.scrollTo(0, 0)
            render(preserveStatus = true)
        }
        actionHistory.addHistoryTool { button, action ->
            setting(button)
            button.setOnClickListener {
                showingSettings = false
                action()
            }
        }
        setting(TextView(this).apply { setText(R.string.phone_admin) })
        voice.addPlaybackControl(::add)
        offline.addOfflineControls(::add)
        sessionsButton = Button(this).apply { text = getString(R.string.phone_sessions); setOnClickListener { returnToSessions() } }
        add(sessionsButton)
        add(settings)
        olderButton = Button(this).apply { text = getString(R.string.phone_load_older); setOnClickListener { withNetwork { sessionScreen.readTarget(older = true) } } }
        add(olderButton)
        actionHistory.addHistoryPaging(::add)
        conversation = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        add(conversation)
        queueControls.addQueueRecovery(::add)
        textDrafts.addSaveStatus(::add)
        answers.addAnswerStatus(::add)
        voice.addVoiceControls(::add)
        composer.addComposerControls(::add)
        content.addView(column)
        actionHistory.addPreviousSendView(content)
        return object : ScrollView(this) {
            // A queued IME request can arrive after screen-off but before its broadcast.
            // Keep the reader's position until the unlocked screen owns focus again.
            override fun requestChildRectangleOnScreen(child: View, rect: android.graphics.Rect, immediate: Boolean) =
                this@PhoneControlActivity.foreground && deviceUsable() && super.requestChildRectangleOnScreen(child, rect, immediate)
        }.apply { addView(content) }
    }

    internal fun refreshMenu() {
        if (!menuOpen) return
        sessionSelection.checkCreation { eligible ->
            newSession.visibility = if (eligible) View.VISIBLE else View.GONE
        }
    }

    private fun closeMenu() {
        menuOpen = false
        sessionSelection.cancelCheck()
        newSession.visibility = View.GONE
        renderMenu()
        updateSessionBack?.invoke()
    }

    private fun renderMenu() {
        val home = atHome()
        if (menuOpen && (!home || capture.recording)) {
            menuOpen = false
            sessionSelection.cancelCheck()
            newSession.visibility = View.GONE
        }
        homeTitle.visibility = if (home || showingSettings) View.VISIBLE else View.GONE
        val title = getString(if (showingSettings) R.string.home_settings else R.string.phone_sessions)
        if (homeTitle.text != title) homeTitle.text = title
        settings.visibility = if (showingSettings && foreground && deviceUsable()) View.VISIBLE else View.GONE
        capture.footer.visibility = if (home || capture.recording || notification.waiting) View.VISIBLE else View.GONE
        homeMenu.visibility = if (home && menuOpen && !capture.recording) View.VISIBLE else View.GONE
        menuButton.visibility = if (home && deviceUsable()) View.VISIBLE else View.GONE
        menuButton.isEnabled = !capture.recording
        newSession.isEnabled = !busy && authority.canRequestSessionActions
        val label = getString(if (menuOpen) R.string.phone_tools_less else R.string.phone_tools_more)
        if (menuButton.text != label) {
            menuButton.text = label
            menuButton.contentDescription = getString(if (menuOpen) R.string.phone_tools_hide else R.string.phone_tools_show)
            menuButton.stateDescription = getString(if (menuOpen) R.string.phone_tools_expanded else R.string.phone_tools_collapsed)
        }
    }

    internal fun render(message: Int? = null, preserveStatus: Boolean = false) {
        if (deviceUsable()) composer.selectDraft()
        updateSessionBack?.invoke()
        authority.renderAuthorityStatus(message, preserveStatus)
        val unlocked = deviceUsable() && authority.period?.isActive(SystemClock.elapsedRealtime()) == true
        workspaceContent.visibility = if (actionHistory.renderPreviousSend(unlocked)) View.GONE else View.VISIBLE
        val offlineAvailable = offline.offlineKey?.isAvailable() == true
        val draftAvailable = composer.draftKey?.isAvailable() == true && composer.draftsReady
        localData.renderRetry(offlineAvailable, draftAvailable)
        queueControls.renderRecovery()
        introView.visibility = if (unlocked) View.GONE else View.VISIBLE
        renderMenu()
        val showComposer = composer.renderComposer(unlocked, draftAvailable)
        textDrafts.render()
        answers.updateAnswerControls()
        stopControls.updateStopControl()
        settingControls.updateSettingControl()
        queueControls.updateQueueControls()
        authority.renderEnrollment()
        saved.renderTool()
        voice.renderVoiceControls(showComposer)
        offline.renderOfflineControls(unlocked, offlineAvailable)
        authority.renderLockControl()
        sessionsButton.visibility = if (!atHome() && deviceUsable()) View.VISIBLE else View.GONE
        sessionsButton.isEnabled = !busy || showingSettings
        actionHistory.renderHistoryTool(unlocked)
        refreshButton.visibility = if (!showingSettings && authority.currentStatus is PhoneControlStatus.Granted && !offline.showingOffline && !composer.showingDrafts && !voice.showingVoice) View.VISIBLE else View.GONE
        refreshButton.isEnabled = !busy
        olderButton.visibility = if (unlocked && !offline.showingOffline && !actionHistory.showingActionHistory && (sessionScreen.sessionPage?.nextBefore ?: 0) != 0L) View.VISIBLE else View.GONE
        olderButton.isEnabled = !busy
        actionHistory.renderHistoryPaging(unlocked)
        authority.renderEnrollmentEnabled()
    }

    internal fun active(token: Long): Boolean = generation.get() == token && !isDestroyed && !isFinishing && deviceUsable()

    internal fun deviceUsable(): Boolean = !screenSuspended && phoneLocalDeviceUsable(this)

    internal fun canOpenSessions(): Boolean = deviceUsable() && authority.currentStatus is PhoneControlStatus.Granted

    internal fun withNetwork(action: () -> Unit) {
        if (hasReceiverNetworkAccess(this)) {
            action()
        } else {
            pendingNetworkAction = action
            requestPermissions(arrayOf(Manifest.permission.ACCESS_LOCAL_NETWORK), LOCAL_NETWORK_REQUEST)
        }
    }

    @Deprecated("Framework callback retained to avoid another UI dependency")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        capture.cameraResult(requestCode, resultCode)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        capture.permissionResult(requestCode, grantResults)
        if (requestCode == VOICE_MICROPHONE_REQUEST) {
            val pending = voicePermission
            voicePermission = null
            if (isDestroyed || isFinishing || !deviceUsable()) return
            if (pending == null || pending.source != composer.draftSource || pending.online !== authority.period || pending.local !== composer.draftKey) return
            if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) voice.requestVoiceRecording()
            else if (foreground) voice.showPermissionDenied()
            return
        }
        if (requestCode == LOCAL_NETWORK_REQUEST) {
            val action = pendingNetworkAction
            pendingNetworkAction = null
            if (action == null || isDestroyed || isFinishing || !deviceUsable()) return
            if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED && hasReceiverNetworkAccess(this)) action()
            else render(R.string.local_network_denied)
        }
    }

    internal fun requestVoiceMicrophone(source: PhoneOfflineSource, online: PhoneControlPeriod, local: PhoneLocalKey): Boolean {
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            voicePermission = PendingVoicePermission(source, online, local)
            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), VOICE_MICROPHONE_REQUEST)
            return false
        }
        voicePermission = null
        return true
    }

    internal fun clearVoicePermission() {
        voicePermission = null
    }

    internal fun showFailure(outcome: PhoneControlOutcome, ended: Boolean = false) {
        sessionSelection.clearProjectAndAgent()
        if (outcome in setOf(PhoneControlOutcome.EXPIRED, PhoneControlOutcome.REVOKED,
                PhoneControlOutcome.UNAUTHENTICATED)) voiceArchive.clearVoiceReview()
        if (outcome == PhoneControlOutcome.EXPIRED || outcome == PhoneControlOutcome.REVOKED || outcome == PhoneControlOutcome.UNAUTHENTICATED) {
            if (voice.recording) voice.stopVoice(false)
            voice.cancelVoicePreparation()
        }
        actionHistory.clearPage()
        sessionScreen.sessionPage = null
        answers.clearQuestionAndPlanCards()
        stopControls.clearStopCard()
        settingControls.clearSettingCards()
        sessionScreen.newerOmitted = false
        sessionScreen.cancelRefresh()
        conversation.removeAllViews()
        if (outcome == PhoneControlOutcome.EXPIRED) {
            authority.lockPeriod()
            reconciliation.resetReconciliation()
        }
        if (outcome == PhoneControlOutcome.REVOKED || outcome == PhoneControlOutcome.UNAUTHENTICATED) {
            composer.clearDrafts()
            authority.lockPeriod()
            reconciliation.resetReconciliation()
            authority.markDisabled()
            localData.openLocalData()
        }
        render(when (outcome) {
            PhoneControlOutcome.EXPIRED -> R.string.phone_expired
            PhoneControlOutcome.REVOKED -> R.string.phone_revoked
            PhoneControlOutcome.OUT_OF_SCOPE -> R.string.phone_out_of_scope
            PhoneControlOutcome.UNSUPPORTED -> R.string.phone_unsupported
            PhoneControlOutcome.UNAUTHENTICATED, PhoneControlOutcome.MALFORMED -> R.string.phone_invalid
            PhoneControlOutcome.STALE_SUBJECT -> if (ended || notification.viewingOrigin()) R.string.notification_session_ended else R.string.phone_stale
            PhoneControlOutcome.UNAVAILABLE -> if (notification.waiting || notification.viewingOrigin()) R.string.notification_offline else R.string.phone_unavailable
        })
    }

    /** Clear presentation immediately, independently of when Android reports the keyguard locked. */
    internal fun suspendScreen() {
        handler.removeCallbacks(screenResumeCheck)
        if (screenSuspended) return
        screenSuspended = true
        generation.incrementAndGet()
        sessionScreen.rememberHistoryForUnlock()
        offline.rememberForUnlock()
        composer.rememberForUnlock()
        if (lockedScroll == null && (sessionScreen.restoringHistory || offline.awaitingUnlock || composer.awaitingUnlock)) {
            lockedScroll = ScrollPosition(pausedScroll ?: scroll.scrollY)
        }
        composer.sealPendingDrafts()
        lockWorkspace(reopenLocal = false, screenOff = true)
    }

    internal fun restoreScrollAfterLayout() {
        val position = lockedScroll ?: return
        scroll.doOnNextLayout {
            if (!isDestroyed && foreground && deviceUsable() && lockedScroll === position) {
                scroll.scrollTo(0, position.offset)
                lockedScroll = null
            }
        }
    }

    internal fun forgetRestoredScroll() {
        lockedScroll = null
    }

    /** A restored identity belongs to its original grant, not a new pairing/scope. */
    internal fun acceptRestoredHistory(grant: PhoneControlGrant): Boolean {
        if (sessionScreen.restoredGrantMatches(grant)) return true
        sessionScreen.clearBrowseForReview()
        render(R.string.phone_stale)
        return false
    }

    internal fun rememberSessionHistory() {
        sessionScreen.rememberHistoryForUnlock()
        if (lockedScroll == null && sessionScreen.restoringHistory) {
            lockedScroll = ScrollPosition(pausedScroll ?: scroll.scrollY)
        }
    }

    /** A stale read lease needs a fresh silent read, not another Act proof. */
    internal fun renewReadWorkspace() {
        rememberSessionHistory()
        val history = sessionScreen.historyPosition()
        val position = lockedScroll
        composer.sealPendingDrafts()
        lockWorkspace()
        if (history != null) {
            sessionScreen.restoreHistoryPosition(history)
            lockedScroll = position
        }
        authority.openReadIfNeeded()
    }

    internal fun lockWorkspace(reopenLocal: Boolean = true, screenOff: Boolean = false, preserveAct: Boolean = true) {
        closeMenu()
        showingSettings = false
        generation.incrementAndGet()
        stopControls.clearReplacement()
        queueControls.clearEdit()
        pendingNetworkAction = null
        authority.clearAuthority(preserveAct)
        offline.closeOfflineKey()
        composer.clearDrafts()
        if (!screenOff) {
            sessionScreen.forgetHistoryPosition()
            composer.forgetUnlockPosition()
            offline.forgetUnlockPosition()
        }
        offline.showingOffline = false
        offline.clearOfflinePage()
        sessionScreen.clearOpenedSource()
        actionHistory.closeHistory()
        reconciliation.resetReconciliation()
        sessionScreen.sessionPage = null
        answers.clearCards()
        stopControls.clearStopCard()
        answers.clearNotice()
        settingControls.clearSettingCards()
        sessionScreen.newerOmitted = false
        sessionScreen.historyChanged = false
        sessionScreen.leaveList()
        sessionSelection.clearSelection()
        conversation.removeAllViews()
        conversation.visibility = if (foreground && deviceUsable()) View.VISIBLE else View.GONE
        handler.removeCallbacksAndMessages(null)
        busy = false
        render(R.string.phone_locked)
        if (reopenLocal) localData.openLocalData()
    }

    companion object {
        internal const val SESSIONS_CHANGED = "dev.louiselm.capture.SESSIONS_CHANGED"
        internal const val ATTENTION = "dev.louiselm.capture.ATTENTION_TARGET"
        internal const val CONTROLLER_ID = "dev.louiselm.capture.CONTROLLER_ID"
        internal const val SUBJECT_ID = "dev.louiselm.capture.SUBJECT_ID"
        internal const val ATTENTION_COUNT = "dev.louiselm.capture.ATTENTION_COUNT"
        internal const val ATTENTION_DISMISS = "dev.louiselm.capture.ATTENTION_DISMISS"
        internal const val ATTENTION_GENERATION = "dev.louiselm.capture.ATTENTION_GENERATION"
        internal const val ATTENTION_OPERATION_ID = "dev.louiselm.capture.ATTENTION_OPERATION_ID"
        internal const val ATTENTION_RECORDED = "dev.louiselm.capture.ATTENTION_RECORDED"
        private const val LOCAL_NETWORK_REQUEST = 1
        private const val VOICE_MICROPHONE_REQUEST = 2
    }
}

package dev.louiselm.capture

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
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
import android.view.Gravity
import android.view.View
import android.widget.FrameLayout
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.window.OnBackInvokedCallback
import android.window.OnBackInvokedDispatcher
import androidx.core.content.ContextCompat
import androidx.core.graphics.drawable.toDrawable
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.doOnNextLayout
import androidx.core.view.isVisible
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
    private lateinit var safeArea: LinearLayout
    private lateinit var screenshotOff: Button
    private lateinit var root: FrameLayout
    private lateinit var bar: LinearLayout
    private lateinit var body: LinearLayout
    private lateinit var subtitle: TextView
    private lateinit var sessionMenuButton: Button
    internal lateinit var sessionMenu: LinearLayout
    internal lateinit var sessionDock: LinearLayout
    internal lateinit var sendDock: LinearLayout
    internal lateinit var sessionNotices: LinearLayout
    private lateinit var shade: FrameLayout
    private var sheetScroll: ScrollView? = null
    internal val sheetVisible get() = sheetScroll != null
    private lateinit var homeTitle: TextView
    internal lateinit var setup: PhoneSetup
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
    internal val sessionSelection = PhoneSessionSelection(this)
    internal val sessionScreen = PhoneSessionScreen(this)
    internal val reconciliation = PhoneActionReconciliation(this)
    internal val actionHistory = PhoneActionHistoryScreen(this)

    internal var networkExecutor: ExecutorService = Executors.newSingleThreadExecutor()
        private set
    // Removal, Undo and expiry share one FIFO so late cleanup cannot purge a newer Undo.
    internal val removalExecutor: ExecutorService = Executors.newSingleThreadExecutor()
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
    private lateinit var recovery: LinearLayout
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
    private data class RetainedWorkspace(
        val executor: ExecutorService,
        val sealedDraftSaveFailed: AtomicBoolean,
        val history: PhoneHistoryPosition?,
        val scroll: ScrollPosition?,
    )
    private var retainingWorkspace = false
    private var lockedScroll: ScrollPosition? = null
    private var pausedScroll: ScrollPosition? = null
    private var pendingNetworkAction: (() -> Unit)? = null
    internal var busy = false
    @Volatile internal var foreground = false
    private var topResumed = false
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
                    // Revocation can arrive before the request callback that this lock cancels.
                    authority.markDisabled()
                    lockWorkspace(preserveAct = false)
                    sessionScreen.clearBrowseForReview()
                    authority.checkDisabledPairing()
                    render(R.string.phone_revoked)
                }
                PHONE_OFFLINE_DENIED -> {
                    lockWorkspace()
                    render(R.string.phone_out_of_scope)
                }
            }
        }
    }

    internal val screenshotsAllowed get() = window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE == 0

    /** Only the visible Settings confirmation can relax this Activity's window, never its Recents preview. */
    internal fun allowScreenshots() {
        if (Build.VERSION.SDK_INT < 33 || screenshotsAllowed || !showingSettings ||
            !foreground || !topResumed || !deviceUsable() || isFinishing || isDestroyed) return
        safeArea.addView(screenshotOff, 0, LinearLayout.LayoutParams(-1, -2))
        window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        returnToSessions()
    }

    /** End consent before private content is drawn. Returning to the previous screen never renews it. */
    internal fun blockScreenshots() {
        if (!screenshotsAllowed) return
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        safeArea.removeView(screenshotOff)
        if (showingSettings) setup.refresh(authority.period != null)
    }

    /** Protect the dialog's independent window before showing it on the main thread. */
    internal fun showSecureDialog(dialog: AlertDialog) {
        blockScreenshots()
        val window = checkNotNull(dialog.window)
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        window.setBackgroundDrawable(window.decorView.shape(PAPER, 24))
        dialog.show()
        dialog.findViewById<TextView>(android.R.id.message)?.label(17)
        val actions = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        for (which in listOf(AlertDialog.BUTTON_POSITIVE, AlertDialog.BUTTON_NEUTRAL, AlertDialog.BUTTON_NEGATIVE)) {
            val button = dialog.getButton(which)?.takeIf { it.isVisible } ?: continue
            button.isAllCaps = false
            button.isSingleLine = false
            button.pill(outline = which != AlertDialog.BUTTON_POSITIVE)
            // The platform action bar can switch back to horizontal during measurement.
            val bar = button.parent as? ViewGroup ?: continue
            bar.removeView(button)
            if (actions.parent == null) bar.addView(actions, ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            actions.addView(button, LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = button.dp(6) })
        }
    }

    internal var waitingReview: PhoneSendReview? = null
        private set
        get() = field?.takeIf { sendReview?.isShowing == true }

    internal fun showReview(dialog: AlertDialog, waitingFor: PhoneSendReview? = null) {
        sendReview?.dismiss()
        sendReview = dialog
        waitingReview = waitingFor
        dialog.setOnDismissListener { if (sendReview === dialog) dismissReview() }
        showSecureDialog(dialog)
    }

    internal fun dismissReview() {
        sendReview?.dismiss()
        sendReview = null
        waitingReview = null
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
        if (Build.VERSION.SDK_INT >= 33) setRecentsScreenshotEnabled(false)
        val retained = lastNonConfigurationInstance as? RetainedWorkspace
        if (retained != null) {
            networkExecutor.shutdown()
            networkExecutor = retained.executor
            sealedDraftSaveFailed = retained.sealedDraftSaveFailed
        }
        if (retained?.history != null) {
            sessionScreen.restoreHistoryPosition(retained.history)
            lockedScroll = retained.scroll
        } else if (this !is MainActivity && intent.action == NOTIFICATION_ACTION) {
            notification.readIntent(intent)
        }
        capture = HomeCapture(this)
        setup = PhoneSetup(this)
        showingSettings = savedInstanceState?.getBoolean("setup") == true
        if (showingSettings) setup.restore(savedInstanceState?.getBoolean("access") == true)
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
        root = FrameLayout(this)
        shade = FrameLayout(this).apply {
            setBackgroundColor(0x55071521)
            visibility = View.GONE
            setOnClickListener { if (sessionSelection.showingSelection) sessionSelection.dismiss() else closeMenu() }
        }
        sessionMenu = menuPanel()
        sessionDock = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        sendDock = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        sessionNotices = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        sendDock.addView(sessionNotices)
        val page = contentView()
        scroll = page
        // Resize the actual scroll viewport so native focus scrolling keeps the editor above the IME.
        root.addView(LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            addView(bar)
            addView(page, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
            addView(setup.panel, LinearLayout.LayoutParams(-1, 0, 1f))
            addView(sendDock)
            addView(sessionScreen.results.bar)
            addView(capture.footer)
        })
        root.addView(shade)
        // Keep the off button above scrolling content and menu sheets, including their touch and accessibility bounds.
        screenshotOff = Button(this).apply {
            setText(R.string.setup_screenshots_stop)
            isAllCaps = false
            label(16, true, 0x714600)
            background = shape(0xFFF0B6, 0)
            pad(12, 6)
            minHeight = dp(48)
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
            setOnClickListener { blockScreenshots() }
        }
        safeArea = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            // Never let Android serialize or restore the protected View hierarchy.
            isSaveFromParentEnabled = false
            setBackgroundColor(android.graphics.Color.BLACK or PAPER)
            addView(root, LinearLayout.LayoutParams(-1, 0, 1f))
        }
        WindowCompat.setDecorFitsSystemWindows(window, false)
        ViewCompat.setOnApplyWindowInsetsListener(safeArea) { view, insets ->
            val safe = insets.getInsets(WindowInsetsCompat.Type.systemBars() or
                WindowInsetsCompat.Type.displayCutout() or WindowInsetsCompat.Type.ime())
            view.setPadding(safe.left, safe.top, safe.right, safe.bottom)
            // With a keyboard, wrapped notices must scroll instead of squeezing out the editor.
            val parent = if (insets.getInsets(WindowInsetsCompat.Type.ime()).bottom > 0) workspaceContent else sendDock
            if (sessionNotices.parent !== parent) {
                (sessionNotices.parent as ViewGroup).removeView(sessionNotices)
                parent.addView(sessionNotices, if (parent === sendDock) 0 else parent.childCount)
            }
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

    internal fun showConversationStart(anchor: View) {
        scroll.doOnNextLayout {
            if (foreground && conversation.isShown && sessionScreen.sessionPage != null && !sessionScreen.replying) {
                val bounds = android.graphics.Rect()
                if (anchor.isAttachedToWindow) {
                    anchor.getDrawingRect(bounds)
                    scroll.offsetDescendantRectToMyCoords(anchor, bounds)
                    scroll.scrollTo(0, bounds.top - scroll.dp(12))
                }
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
        if (!setup.resumeScanPermission()) resumeWorkspace()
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
            if (current == null && setup.access && !busy) authority.initializeStatus()
            else if (current == null) render() else authority.recheckOnResume(current) {
                if (setup.access) setup.ready() else render()
            }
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
            authority.checkDisabledPairing()
            authority.openReadIfNeeded()
            return
        }
        conversation.visibility = View.GONE
        authority.recheckOnResume(current) {
            if (notification.open()) return@recheckOnResume
            reconciliation.scheduleReconciliation(0)
            if (actionHistory.showingActionHistory && hasReceiverNetworkAccess(this)) actionHistory.readActionHistory()
            else if (sessionScreen.target == null) sessionScreen.readSessions(interaction = false)
            else if (hasReceiverNetworkAccess(this)) sessionScreen.readTarget(interaction = false)
            else render(R.string.phone_unavailable)
        }
    }

    private var updateSessionBack: (() -> Unit)? = null

    private fun atHome() = sessionScreen.target == null &&
        !offline.showingOffline && !composer.showingDrafts && !voice.showingVoice &&
        !actionHistory.showingActionHistory && !notification.waiting && !showingSettings

    private fun handlesBack() = foreground && deviceUsable() && (!atHome() || menuOpen || sheetVisible)

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putBoolean("setup", showingSettings)
        outState.putBoolean("access", setup.access)
    }

    internal fun pairingChanged() {
        val resume = showingSettings
        lockWorkspace(preserveAct = false)
        if (resume) {
            showingSettings = true
            setup.restore(true)
        }
        authority.initializeStatus()
    }

    /** Back undoes one step: the open menu, then the reply box, then the Session. */
    private fun goBack() {
        if (!handlesBack()) return
        when {
            sessionSelection.showingSelection -> sessionSelection.back()
            sheetVisible || menuOpen -> closeMenu()
            !busy && saved.back() -> return
            showingSettings && setup.back() -> render()
            !showingSettings && sessionScreen.canCloseReply -> sessionScreen.closeReply()
            else -> returnToSessions()
        }
    }

    internal fun showSavedCopies() {
        if (!showingSettings || busy || !foreground || !deviceUsable()) return
        setup.leave()
        showingSettings = false
        saved.show()
    }

    internal fun returnToSessions() {
        if (!handlesBack()) return
        if (menuOpen) {
            closeMenu()
        } else if (!busy || showingSettings) {
            if (showingSettings) setup.leave()
            showingSettings = false
            saved.leave()
            sessionScreen.showSessions()
            render()
        }
    }

    private fun configureSessionBack() {
        if (Build.VERSION.SDK_INT < 33) return
        val dispatcher = onBackInvokedDispatcher
        val callback = OnBackInvokedCallback { goBack() }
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
        if (handlesBack()) goBack() else super.onBackPressed()
    }

    // Both apps can stay resumed when the user switches windows in split screen.
    override fun onTopResumedActivityChanged(isTopResumed: Boolean) {
        super.onTopResumedActivityChanged(isTopResumed)
        topResumed = isTopResumed
        if (!isTopResumed) blockScreenshots()
    }

    override fun onPause() {
        blockScreenshots()
        saved.pause()
        if (!screenSuspended) pausedScroll = sessionScreen.readingPosition()
        closeMenu()
        setup.pause()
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
        clearSessionLayout()
        sendDock.visibility = View.GONE
        actionHistory.renderPreviousSend(unlocked = false)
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
            history?.let { lockedScroll ?: pausedScroll ?: sessionScreen.readingPosition() })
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
        removalExecutor.shutdown()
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
        body = content
        val column = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        workspaceContent = column
        fun add(view: View) = column.addView(view, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT,
        ))
        homeTitle = TextView(this).apply {
            setText(R.string.phone_sessions)
            textSize = 28f
            isAccessibilityHeading = true
            setTypeface(typeface, android.graphics.Typeface.BOLD)
        }
        statusView = TextView(this).apply { textSize = 18f; setPadding(0, padding / 2, 0, padding / 2) }
        add(statusView)
        recovery = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
        }
        add(recovery)
        offline.addPinWarning(::add)
        localData.addRetryControl(::add)
        authority.addActStatus(::add)
        bar = LinearLayout(this).apply {
            gravity = Gravity.CENTER_VERTICAL
            isBaselineAligned = false
            pad(6, 4, 6, 4)
        }
        fun addBarButton(view: Button) {
            bar.addView(view, LinearLayout.LayoutParams(view.dp(48), view.dp(48)))
        }
        sessionsButton = Button(this).apply {
            tool(R.string.phone_sessions, R.drawable.ic_back)
            setOnClickListener { if (showingSettings || composer.showingDrafts || offline.showingOffline || voice.showingVoice) goBack() else returnToSessions() }
        }
        addBarButton(sessionsButton)
        subtitle = TextView(this).apply { label(15, ink = MUTED) }
        bar.addView(LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            pad(6, 0)
            addView(homeTitle)
            addView(subtitle)
        }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        saved.addHeader(::addBarButton)
        authority.addLockControl {
            it.tool(R.string.phone_lock, R.drawable.ic_lock)
            addBarButton(it)
        }
        refreshButton = Button(this).apply {
            tool(R.string.phone_refresh, R.drawable.ic_refresh)
            setOnClickListener {
                if (screenSuspended) {
                    resumeScreenIfReady()
                    return@setOnClickListener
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
        sessionMenuButton = Button(this).apply {
            tool(R.string.phone_session_menu, R.drawable.ic_more)
            setOnClickListener {
                if (sheetVisible) closeMenu() else showSheet(sessionMenu)
            }
        }
        addBarButton(sessionMenuButton)
        homeMenu = menuPanel()
        fun addTool(view: Button, action: () -> Unit) {
            view.isAllCaps = false
            view.setOnClickListener {
                closeMenu()
                action()
            }
            view.menuRow(when (view.text.toString()) {
                getString(R.string.phone_selection) -> R.drawable.ic_plus
                getString(R.string.phone_saved) -> R.drawable.ic_copies
                else -> R.drawable.ic_settings
            })
            homeMenu.addView(view)
        }
        newSession = Button(this).apply { setText(R.string.phone_selection); visibility = View.GONE }
        addTool(newSession) { withNetwork { sessionSelection.showSelection() } }
        saved.addTool(::addTool)
        addTool(Button(this).apply { setText(R.string.home_settings) }, ::openSettings)
        actionHistory.addHistoryTool { button, action ->
            setup.addHistory(button)
            button.setOnClickListener {
                showingSettings = false
                action()
            }
        }
        voice.addPlaybackControl(::add)
        offline.addOfflineControls(::add)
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
            private var widthBeforeLayout = 0

            override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
                // A recreated window can first lay out at its old width.
                val reflow = if (widthBeforeLayout != 0 && widthBeforeLayout != width &&
                    sessionScreen.sessionPage != null && !sessionScreen.replying) sessionScreen.readingPosition() else null
                widthBeforeLayout = width
                // Busy and Act status above the cards can change height during Close.
                val previousTop = conversation.top
                val y = scrollY
                super.onLayout(changed, left, top, right, bottom)
                if (y > 0 && sessionScreen.browsePage != null && conversation.top != previousTop) {
                    scrollTo(0, y + conversation.top - previousTop)
                }
                if (reflow != null) sessionScreen.restorePosition(reflow)
                composer.revealEditor(this, changed)
            }

            // A queued IME request can arrive after screen-off but before its broadcast.
            // Keep the reader's position until the unlocked screen owns focus again.
            override fun requestChildRectangleOnScreen(child: View, rect: android.graphics.Rect, immediate: Boolean) =
                this@PhoneControlActivity.foreground && deviceUsable() && super.requestChildRectangleOnScreen(child, rect, true)
        }.apply {
            isFillViewport = true
            // A queued scroll to the old caret can otherwise finish after an IME resize.
            isSmoothScrollingEnabled = false
            addView(content)
        }
    }

    private fun openSettings() {
        showingSettings = true
        setup.settings()
        sessionScreen.cancelRefresh()
        conversation.removeAllViews()
        scroll.scrollTo(0, 0)
        render(preserveStatus = true)
    }

    private fun renderRecovery() {
        val ended = statusView.text == getString(R.string.notification_session_ended)
        val offerSetup = atHome() && (authority.currentStatus !is PhoneControlStatus.Granted && !busy)
        val state = sessionScreen.browsePage?.state
        val refresh = atHome() && state in setOf(PhoneListState.STOPPED, PhoneListState.OFFLINE, PhoneListState.STALE)
        val icon = when {
            ended -> R.drawable.ic_gone
            offerSetup -> R.drawable.ic_lock
            else -> null
        }
        val compactSetup = offerSetup && !ended && setup.compactControls
        if (icon != null && !compactSetup) statusView.placeholder(icon) else {
            statusView.setCompoundDrawables(null, null, null, null)
            statusView.gravity = if (compactSetup) Gravity.CENTER else Gravity.START
            if (compactSetup) statusView.label(22, true) else statusView.label(18)
        }
        recovery.removeAllViews()
        if (!foreground || !deviceUsable()) return
        val instructions = when {
            ended -> R.string.home_ended_note
            !offerSetup -> null
            statusView.text == getString(R.string.phone_unpaired) -> R.string.setup_first
            statusView.text == getString(R.string.phone_disabled) -> R.string.setup_off_note
            statusView.text == getString(R.string.phone_revoked) -> R.string.setup_after_revocation
            else -> null
        }
        if (instructions != null) recovery.addView(TextView(this).apply {
            setText(instructions)
            label(if (compactSetup) 16 else 18, ink = MUTED)
            gravity = Gravity.CENTER
            pad(0, if (compactSetup) 4 else 10)
        })
        if (offerSetup || ended) recovery.addView(Button(this).apply {
            setText(when {
                ended -> R.string.home_session_gone
                authority.currentStatus is PhoneControlStatus.Forgotten -> R.string.setup_pair
                else -> R.string.home_setup
            })
            pill(outline = true)
            buttonGlyph(if (ended) R.drawable.ic_back else R.drawable.ic_settings)
            isEnabled = !busy
            setOnClickListener { if (ended) returnToSessions() else { openSettings(); setup.begin(fromHome = true) } }
        }, -2, -2)
        if (refresh && refreshButton.parent === bar) {
            bar.removeView(refreshButton)
            refreshButton.transformationMethod = null
            refreshButton.pill(outline = true)
            refreshButton.setCompoundDrawablesRelativeWithIntrinsicBounds(R.drawable.ic_refresh, 0, 0, 0)
            refreshButton.compoundDrawablePadding = refreshButton.dp(10)
            workspaceContent.addView(refreshButton, workspaceContent.indexOfChild(conversation) + 1,
                LinearLayout.LayoutParams(-2, -2).apply { gravity = Gravity.CENTER_HORIZONTAL })
        } else if (!refresh && refreshButton.parent !== bar) {
            workspaceContent.removeView(refreshButton)
            refreshButton.setCompoundDrawables(null, null, null, null)
            refreshButton.tool(R.string.phone_refresh, R.drawable.ic_refresh)
            bar.addView(refreshButton, bar.indexOfChild(menuButton), LinearLayout.LayoutParams(bar.dp(48), bar.dp(48)))
        }
    }

    internal fun refreshMenu() {
        if (!menuOpen) return
        sessionSelection.checkCreation { eligible ->
            newSession.visibility = if (eligible) View.VISIBLE else View.GONE
        }
    }

    internal fun menuPanel() = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        background = shape(PAPER, 26)
        pad(20, 20)
        isClickable = true
        shade.addView(this)
    }

    internal fun showSheet(panel: LinearLayout, footer: View? = null) {
        if (sheetVisible) return
        window.insetsController?.hide(android.view.WindowInsets.Type.ime())
        homeMenu.visibility = if (panel === homeMenu) View.VISIBLE else View.GONE
        sessionMenu.visibility = if (panel === sessionMenu) View.VISIBLE else View.GONE
        shade.removeView(panel)
        val sheet = ScrollView(this)
        sheet.addView(panel)
        val container = if (footer == null) sheet else LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = shape(PAPER, 30).apply {
                val r = dp(30).toFloat()
                cornerRadii = floatArrayOf(r, r, r, r, 0f, 0f, 0f, 0f)
            }
            isClickable = true
            addView(sheet, LinearLayout.LayoutParams(-1, -2, 1f))
            addView(footer, -1, -2)
        }
        shade.addView(container, FrameLayout.LayoutParams(-1, -2, Gravity.BOTTOM))
        shade.visibility = View.VISIBLE
        shade.contentDescription = getString(if (footer == null) R.string.phone_tools_hide else R.string.phone_selection_close)
        shade.accessibilityPaneTitle = getString(when (panel) {
            homeMenu -> R.string.phone_tools_show
            sessionMenu -> R.string.phone_session_menu
            else -> R.string.phone_selection
        })
        root.getChildAt(0).importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        sheetScroll = sheet
        updateSessionBack?.invoke()
        sessionScreen.cancelPendingReceipt()
    }

    internal fun hideSheet() {
        val sheet = sheetScroll ?: return
        val panel = sheet.getChildAt(0)
        sheet.removeView(panel)
        val container = sheet.parent as ViewGroup
        if (container === shade) {
            shade.removeView(sheet)
            shade.addView(panel)
        } else {
            shade.removeView(container)
        }
        shade.visibility = View.GONE
        root.getChildAt(0).importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_AUTO
        sheetScroll = null
        saved.clearPanel()
        conversation.findViewWithTag<View>(R.string.phone_agent_message)?.invalidate()
    }

    internal fun focusHomeMenu() = menuButton.requestFocusFromTouch()

    internal fun closeMenu() {
        if (sessionSelection.showingSelection) sessionSelection.clearSelection() else hideSheet()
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
        renderHeader(home)
        scroll.visibility = if (showingSettings) View.GONE else View.VISIBLE
        setup.panel.visibility = if (showingSettings && foreground && deviceUsable()) View.VISIBLE else View.GONE
        capture.footer.visibility = if (home || capture.recording || notification.waiting) View.VISIBLE else View.GONE
        if (menuOpen) showSheet(homeMenu) else if (sheetVisible && homeMenu.parent === sheetScroll) hideSheet()
        menuButton.visibility = if (home && deviceUsable()) View.VISIBLE else View.GONE
        menuButton.isEnabled = !capture.recording
        newSession.isEnabled = !busy && authority.canRequestSessionActions
        val label = if (menuOpen) R.string.phone_tools_less else R.string.phone_tools_more
        if (menuButton.text.toString() != getString(label)) {
            menuButton.tool(label, if (menuOpen) R.drawable.ic_close else R.drawable.ic_more)
            menuButton.contentDescription = getString(if (menuOpen) R.string.phone_tools_hide else R.string.phone_tools_show)
            menuButton.stateDescription = getString(if (menuOpen) R.string.phone_tools_expanded else R.string.phone_tools_collapsed)
        }
    }

    private fun renderHeader(home: Boolean) {
        val live = sessionScreen.sessionPage != null && !offline.showingOffline && !composer.showingDrafts && !voice.showingVoice &&
            workspaceContent.isVisible && foreground && deviceUsable()
        val source = sessionScreen.selectedSource?.takeIf { live && it.agent.isNotBlank() }
        val title = saved.title ?: when {
            home -> getString(R.string.phone_sessions)
            showingSettings -> getString(setup.title)
            composer.showingSaved -> getString(R.string.phone_saved)
            live -> sessionScreen.liveTitle()
            else -> ""
        }
        homeTitle.label(if (home) 34 else 23, true)
        homeTitle.letterSpacing = -0.02f
        homeTitle.pad(if (home) 10 else 0, 0)
        homeTitle.maxLines = 2
        homeTitle.ellipsize = android.text.TextUtils.TruncateAt.END
        homeTitle.accessibilityLiveRegion = if (composer.showingSaved) View.ACCESSIBILITY_LIVE_REGION_POLITE
            else View.ACCESSIBILITY_LIVE_REGION_NONE
        if (homeTitle.text != title) homeTitle.text = title
        val sub = saved.subtitle ?: when {
            source != null -> getString(R.string.phone_session_project, sessionScreen.liveProject().substringAfterLast('/').ifEmpty { "/" }, source.agent)
            composer.showingSaved -> getString(R.string.home_on_phone)
            else -> ""
        }
        subtitle.maxLines = 1
        subtitle.ellipsize = android.text.TextUtils.TruncateAt.END
        subtitle.text = sub
        subtitle.visibility = if (sub.isEmpty()) View.GONE else View.VISIBLE
        bar.visibility = workspaceContent.visibility
        bar.minimumHeight = bar.dp(if (home) 72 else 78)
        bar.background = if (home) null else android.graphics.drawable.LayerDrawable(arrayOf(
            0xffdbe0e6.toInt().toDrawable(),
            0xfffcfcfc.toInt().toDrawable(),
        )).apply { setLayerInsetBottom(1, bar.dp(1)) }
        sessionMenuButton.visibility = if (live) View.VISIBLE else View.GONE
        sessionDock.visibility = if (live && !sessionScreen.replying) View.VISIBLE else View.GONE
        sendDock.visibility = workspaceContent.visibility
        sessionNotices.isVisible = live
        if (!live) clearSessionLayout()
        body.gravity = when {
            sessionSelection.showingSelection -> body.gravity
            live && sessionScreen.sessionPage?.queue?.entries?.isNotEmpty() == true -> Gravity.TOP
            live -> Gravity.BOTTOM
            home && sessionScreen.browsePage?.rows.isNullOrEmpty() || statusView.text == getString(R.string.notification_session_ended) -> Gravity.CENTER_VERTICAL
            else -> Gravity.TOP
        }
        body.pad(if (live) 22 else 16, if (live) 18 else 0, if (live) 22 else 16, if (live) 6 else 12)
    }

    private fun clearSessionLayout() {
        sessionNotices.visibility = View.GONE
        if (sheetVisible && sessionMenu.parent === sheetScroll) hideSheet()
        if (sessionScreen.sessionPage == null) {
            queueControls.clearStopResult()
            sessionMenu.removeAllViews()
            sessionDock.removeAllViews()
        }
        sessionDock.visibility = View.GONE
        sessionMenuButton.visibility = View.GONE
        if (!foreground || !deviceUsable()) {
            homeTitle.text = ""
            subtitle.text = ""
        }
    }

    internal fun render(message: Int? = null, preserveStatus: Boolean = false) {
        if (deviceUsable()) composer.selectDraft()
        updateSessionBack?.invoke()
        val onList = atHome() && sessionScreen.results.available()
        if (onList && message != null) sessionScreen.results.show(getString(message))
        else sessionScreen.results.render()
        authority.renderAuthorityStatus(if (onList) null else message, preserveStatus)
        if (sessionSelection.showingSelection) statusView.visibility = View.GONE
        if (composer.showingDrafts && message == null && !preserveStatus && !busy &&
            statusView.text in listOf(getString(R.string.phone_unpaired), getString(R.string.phone_disabled))) {
            statusView.visibility = View.GONE
        }
        val unlocked = deviceUsable() && authority.period?.isActive(SystemClock.elapsedRealtime()) == true
        workspaceContent.visibility = if (actionHistory.renderPreviousSend(unlocked)) View.GONE else View.VISIBLE
        val offlineAvailable = offline.offlineKey?.isAvailable() == true
        val draftAvailable = composer.draftKey?.isAvailable() == true && composer.draftsReady
        localData.renderRetry(offlineAvailable, draftAvailable)
        queueControls.renderRecovery()
        renderMenu()
        val showComposer = composer.renderComposer(unlocked, draftAvailable)
        textDrafts.render()
        answers.updateAnswerControls()
        stopControls.updateStopControl()
        settingControls.updateSettingControl()
        queueControls.updateQueueControls()
        saved.renderTool()
        voice.renderVoiceControls(showComposer)
        offline.renderOfflineControls(unlocked, offlineAvailable)
        authority.renderLockControl()
        sessionsButton.visibility = if (workspaceContent.isVisible && !atHome() && deviceUsable()) View.VISIBLE else View.GONE
        sessionsButton.isEnabled = !busy || showingSettings
        if (saved.selecting && sessionsButton.text != getString(R.string.saved_cancel)) {
            sessionsButton.tool(R.string.saved_cancel, R.drawable.ic_close)
        } else if (!saved.selecting && sessionsButton.text != getString(R.string.phone_sessions)) {
            sessionsButton.tool(R.string.phone_sessions, R.drawable.ic_back)
        }
        actionHistory.renderHistoryTool(unlocked)
        refreshButton.visibility = if (workspaceContent.isVisible && !showingSettings && authority.currentStatus is PhoneControlStatus.Granted && !offline.showingOffline && !composer.showingDrafts && !voice.showingVoice) View.VISIBLE else View.GONE
        refreshButton.isEnabled = !busy
        olderButton.visibility = if (unlocked && !offline.showingOffline && !actionHistory.showingActionHistory && (sessionScreen.sessionPage?.nextBefore ?: 0) != 0L) View.VISIBLE else View.GONE
        olderButton.isEnabled = !busy
        actionHistory.renderHistoryPaging(unlocked)
        setup.refresh(unlocked)
        renderRecovery()
        if (sessionSelection.showingSelection) sessionSelection.redisplaySelection(message)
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

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (setup.scanPermissionResult(requestCode, grantResults)) return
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
            else if (showingSettings) setup.denied() else render(R.string.local_network_denied)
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
        if (waitingReview != null) dismissReview()
        if (sessionSelection.showingSelection) closeMenu()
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
        if (outcome == PhoneControlOutcome.UNAUTHENTICATED) {
            // A restarted receiver also assigns new controller and Session identities.
            authority.clearAuthority(preserveAct = false)
            reconciliation.resetReconciliation()
            sessionScreen.clearBrowseForReview()
        }
        if (outcome == PhoneControlOutcome.REVOKED) {
            composer.clearDrafts()
            authority.lockPeriod()
            reconciliation.resetReconciliation()
            authority.markDisabled()
            sessionScreen.clearBrowseForReview()
            authority.checkDisabledPairing()
            localData.openLocalData()
        }
        render(when (outcome) {
            PhoneControlOutcome.EXPIRED -> R.string.phone_expired
            PhoneControlOutcome.REVOKED -> R.string.phone_revoked
            PhoneControlOutcome.OUT_OF_SCOPE -> R.string.phone_out_of_scope
            PhoneControlOutcome.UNSUPPORTED -> R.string.phone_unsupported
            PhoneControlOutcome.UNAUTHENTICATED -> R.string.phone_refresh_access
            PhoneControlOutcome.MALFORMED -> R.string.phone_invalid
            PhoneControlOutcome.STALE_SUBJECT -> if (ended || notification.viewingOrigin()) R.string.notification_session_ended else R.string.phone_stale
            PhoneControlOutcome.UNAVAILABLE -> if (notification.waiting || notification.viewingOrigin()) R.string.notification_offline else R.string.phone_unavailable
        })
    }

    /** Clear presentation immediately, independently of when Android reports the keyguard locked. */
    internal fun suspendScreen() {
        handler.removeCallbacks(screenResumeCheck)
        if (screenSuspended) return
        screenSuspended = true
        setup.cancelScanPermission()
        generation.incrementAndGet()
        sessionScreen.rememberHistoryForUnlock()
        offline.rememberForUnlock()
        composer.rememberForUnlock()
        if (lockedScroll == null && (sessionScreen.restoringHistory || offline.awaitingUnlock || composer.awaitingUnlock)) {
            lockedScroll = pausedScroll ?: sessionScreen.readingPosition()
        }
        composer.sealPendingDrafts()
        lockWorkspace(reopenLocal = false, screenOff = true)
    }

    internal fun restoreScrollAfterLayout() {
        val position = lockedScroll ?: return
        scroll.doOnNextLayout {
            if (!isDestroyed && foreground && deviceUsable() && lockedScroll === position) {
                sessionScreen.restorePosition(position)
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
            lockedScroll = pausedScroll ?: sessionScreen.readingPosition()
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
        blockScreenshots()
        saved.leave()
        closeMenu()
        if (showingSettings) setup.pause()
        if (!screenOff) showingSettings = false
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
        private const val LOCAL_NETWORK_REQUEST = 1
        private const val VOICE_MICROPHONE_REQUEST = 2
    }
}

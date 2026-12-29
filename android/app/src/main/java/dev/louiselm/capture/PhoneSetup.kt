package dev.louiselm.capture

import android.Manifest
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Typeface
import android.os.Build
import android.os.SystemClock
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.camera.view.PreviewView
import androidx.core.view.isNotEmpty
import androidx.core.view.isVisible

/** Protected Activity content. Only a navigation hint survives recreation. */
internal class PhoneSetup(private val activity: PhoneControlActivity) {
    private companion object {
        const val CAMERA = 61
        const val NETWORK = 62
    }

    private var camera: LiveQrCamera? = null
    private var scanPermission: Int? = null
    private var permissionGranted: Boolean? = null
    private var shownAlerts: PhoneAlerts? = null
    private val shortScreen = activity.resources.configuration.screenHeightDp < 700
    val compactControls = shortScreen && activity.resources.configuration.fontScale >= 1.5f
    private val compact get() = compactControls || (shortScreen && page == R.string.setup_start)
    private val authority get() = activity.authority
    private val capture get() = activity.capture
    private val status get() = authority.currentStatus
    private val visible get() = activity.showingSettings && activity.foreground && activity.deviceUsable() &&
        !activity.isDestroyed && !activity.isFinishing
    private val check = Runnable { checkApproval() }
    private var fromHome = false
    private var checking = false
    private var mismatch = false
    private var deadline = 0L
    private var countdown: TextView? = null
    private var uploadHeading: TextView? = null
    private var checkingOffer: String? = null
    private var confirm: ((PairingTransition) -> Unit)? = null
    private var cancel: (() -> Unit)? = null
    private var page = R.string.home_settings
    var access = false
        private set
    val title get() = if (access) R.string.phone_enable else page

    private fun column() = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL }
    private val menu = column()
    private val details = column()
    private val progress = column()
    private val actions = column().apply { pad(0, 10, 0, 16) }
    private val section = column()
    private val content = ScrollView(activity).apply {
        isFillViewport = true
        addView(section)
    }
    val panel = column().apply {
        pad(if (compact) 16 else 20, 0)
        addView(progress)
        addView(content, LinearLayout.LayoutParams(-1, 0, 1f))
        addView(actions)
        visibility = View.GONE
        isSaveFromParentEnabled = false
    }
    private val pairing = Button(activity).apply {
        setText(R.string.setup_pairing)
        setOnClickListener { pairing() }
    }
    private val uploads = Button(activity).apply {
        setText(R.string.setup_uploads)
        setOnClickListener { uploads() }
    }
    private val notifications = Button(activity).apply {
        setText(R.string.setup_notify)
        setOnClickListener { notifications() }
    }
    private val phone = Button(activity).apply {
        setText(R.string.phone_enable)
        setOnClickListener { begin() }
    }
    private val storage = Button(activity).apply {
        setText(R.string.setup_storage)
        setOnClickListener { storage() }
    }
    private val screenshots = Button(activity).apply {
        setText(R.string.setup_screenshots)
        setOnClickListener {
            if (activity.screenshotsAllowed) activity.blockScreenshots() else screenshotWarning()
        }
    }
    private lateinit var history: Button
    private val summaries = mutableMapOf<Button, TextView>()

    private fun text(id: Int) = activity.getString(id)

    private fun LinearLayout.label(value: CharSequence, size: Int = 18, bold: Boolean = false, centered: Boolean = false): TextView {
        val label = TextView(activity).apply {
            text = value
            label(size, bold, if (bold) INK else MUTED)
            if (centered) gravity = Gravity.CENTER
            pad(0, if (compact) 2 else 5)
        }
        addView(label, -1, -2)
        return label
    }

    private fun LinearLayout.row(button: Button, note: String, first: Boolean = true, last: Boolean = true) {
        val row = column()
        row.settingsRow(first, last)
        row.gravity = Gravity.CENTER_VERTICAL
        button.apply {
            label(19, true)
            isAllCaps = false
            gravity = Gravity.START
            minHeight = 0
            minimumHeight = 0
            background = null
            setPadding(0, 0, 0, 0)
            setCompoundDrawablesRelativeWithIntrinsicBounds(0, 0, R.drawable.ic_disclosure, 0)
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            isFocusable = false
        }
        row.addView(button, -1, -2)
        val sub = row.label(note, 16).apply {
            pad(0, 2, 0, 0)
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        if (this === menu) summaries[button] = sub
        row.contentDescription = activity.getString(R.string.setup_row, button.text, note)
        row.isFocusable = true
        row.setOnClickListener { if (button.isEnabled) button.performClick() }
        addView(row, LinearLayout.LayoutParams(-1, -2).apply { bottomMargin = dp(3) })
    }

    fun addHistory(button: Button) {
        history = button
        menu.section(R.string.home_laptop)
        menu.row(pairing, "", last = false)
        menu.row(uploads, "", false, false)
        menu.row(notifications, "", first = false)
        menu.section(R.string.phone_sessions)
        menu.row(phone, "", last = false)
        menu.row(button, "", false, false)
        menu.row(storage, text(R.string.setup_copies), first = false)
        // Earlier Android versions cannot protect Recents separately from screenshots.
        if (Build.VERSION.SDK_INT >= 33) {
            menu.section(R.string.setup_phone)
            menu.row(screenshots, "")
        }
        menu.label(activity.getString(R.string.setup_version, BuildConfig.VERSION_NAME), 16).pad(0, 12, 0, 0)
        section.addView(menu)
        section.addView(details)
    }

    fun refresh(unlocked: Boolean) {
        if (!visible) return
        val paired = status != PhoneControlStatus.Unpaired && status !is PhoneControlStatus.Forgotten
        history.visibility = View.VISIBLE
        history.isEnabled = unlocked && !activity.busy
        uploadHeading?.text = capture.uploadSummary
        val states = mapOf(
            pairing to text(if (paired) R.string.setup_paired else R.string.setup_not_paired),
            uploads to capture.uploadSummary,
            notifications to text(when (capture.alerts) {
                PhoneAlerts.ON -> R.string.setup_on
                PhoneAlerts.STARTING -> R.string.setup_alerts_wait
                PhoneAlerts.BLOCKED -> R.string.setup_alerts_blocked
                PhoneAlerts.UNCONFIGURED -> R.string.setup_alerts_laptop
                PhoneAlerts.OFF -> R.string.setup_off
            }),
            phone to text(when {
                !paired -> R.string.setup_pair_first
                unlocked -> R.string.setup_read
                else -> R.string.home_setup
            }),
            history to text(if (unlocked) R.string.setup_history else R.string.setup_need_read),
            screenshots to text(if (activity.screenshotsAllowed) R.string.setup_screenshots_enabled else R.string.setup_screenshots_disabled),
        )
        for ((key, note) in states) {
            val summary = summaries[key] ?: continue
            summary.text = note
            (key.parent as View).contentDescription = activity.getString(R.string.setup_row, key.text, note)
        }
    }

    fun restore(resume: Boolean) {
        access = resume
    }

    private fun reset(id: Int, step: Int = 0) {
        // Pairing and approval can also arrive from a camera, permission or network callback.
        if (id != R.string.home_settings) activity.blockScreenshots()
        stopCamera()
        countdown = null
        uploadHeading = null
        page = id
        access = step > 0
        progress.removeAllViews()
        actions.removeAllViews()
        details.removeAllViews()
        content.scrollTo(0, 0)
        menu.isVisible = id == R.string.home_settings
        details.isVisible = !menu.isVisible
        section.gravity = if (access) Gravity.CENTER_VERTICAL else Gravity.TOP
        if (step > 0) {
            progress.pad(0, if (compact) 4 else 8)
            progress.label(activity.getString(R.string.setup_progress, step), 16, true)
            val bars = LinearLayout(activity)
            repeat(4) { i ->
                bars.addView(View(activity).apply {
                    background = shape(if (i < step) INK else 0xDCE2E7, 2)
                }, LinearLayout.LayoutParams(0, bars.dp(4), 1f).apply { marginEnd = bars.dp(4) })
            }
            progress.addView(bars)
        }
        activity.render(preserveStatus = true)
    }

    private fun attach(parent: LinearLayout, view: View) {
        (view.parent as? ViewGroup)?.removeView(view)
        parent.addView(view, -1, -2)
    }

    private fun action(name: CharSequence, outline: Boolean = false, click: (() -> Unit)? = null) {
        actions.addView(Button(activity).apply {
            text = name
            isAllCaps = false
            pill(outline)
            if (!compactControls && click != null) {
                val glyph = when (name) {
                    text(R.string.setup_open) -> R.drawable.ic_disclosure
                    text(R.string.setup_pair) -> R.drawable.ic_scan
                    text(R.string.setup_app_settings) -> R.drawable.ic_settings
                    text(R.string.setup_continue) -> if (access) R.drawable.ic_session_key else null
                    text(R.string.setup_retry), text(R.string.setup_again) -> R.drawable.ic_refresh
                    text(R.string.setup_back), text(R.string.setup_return),
                    text(R.string.setup_review), text(R.string.setup_back_pair) -> R.drawable.ic_back
                    else -> null
                }
                if (glyph != null) buttonGlyph(glyph, ink = if (outline) INK else 0xffffff)
            }
            isEnabled = click != null
            setOnClickListener { if (visible && isShown && isEnabled) click?.invoke() }
        }, -1, -2)
    }

    private fun hero(icon: Int, heading: Int, note: Int, chip: String? = null, hint: String? = null) {
        section.gravity = Gravity.CENTER_VERTICAL
        if (icon != 0 && !compact) {
            val badge = android.widget.ImageView(activity).apply {
                setImageResource(icon)
                val (ink, fill) = when (heading) {
                    R.string.setup_ready -> 0x087654 to 0xDAF6E8
                    R.string.setup_differ, R.string.setup_unverified -> 0xA41025 to 0xFFDEDE
                    R.string.setup_pair_busy, R.string.setup_sending, R.string.setup_opening -> 0x004CD3 to 0xDDEBFF
                    else -> MUTED to PALE
                }
                setColorFilter(Color.BLACK or ink)
                background = shape(fill, 30)
                pad(18, 18)
            }
            details.addView(badge, LinearLayout.LayoutParams(badge.dp(90), badge.dp(90)).apply {
                gravity = Gravity.CENTER_HORIZONTAL
                bottomMargin = badge.dp(18)
            })
        }
        details.label(text(heading), if (compact) 22 else 26, true, true).isAccessibilityHeading = true
        details.label(text(note), if (compact) 16 else 18, centered = true)
        if (chip != null) command(chip)
        if (hint != null) details.label(hint, 16, centered = true)
    }

    private fun command(value: String) {
        details.label(value, if (compact) 15 else 18, centered = true).apply {
            typeface = Typeface.MONOSPACE
            background = shape(PALE, 16)
            pad(14, if (compact) 6 else 11)
            layoutParams = LinearLayout.LayoutParams(-2, -2).apply {
                gravity = Gravity.CENTER_HORIZONTAL
                topMargin = dp(if (compact) 5 else 12)
                bottomMargin = topMargin
            }
        }
    }

    fun settings() {
        fromHome = false
        reset(R.string.home_settings)
    }

    private fun screenshotWarning() {
        reset(R.string.setup_screenshots)
        banner(R.string.setup_screenshots_warning, text(R.string.setup_screenshots_risk), warning = true)
        details.label(text(R.string.setup_screenshots_lifetime))
        details.label(text(R.string.setup_screenshots_how))
        action(text(R.string.setup_screenshots_allow)) { activity.allowScreenshots() }
        action(text(android.R.string.cancel), outline = true) { settings() }
    }

    fun forgotten() {
        if (!visible || confirm != null) return
        when (page) {
            R.string.setup_start, R.string.setup_pairing, R.string.setup_unknown, R.string.phone_revoked -> scan()
        }
    }

    private fun pairing() {
        if (status is PhoneControlStatus.Forgotten) return scan()
        reset(R.string.setup_pairing)
        val address = capture.address
        if (address != null) {
            banner(R.string.setup_paired_badge, address)
            details.section(R.string.setup_connection)
            details.row(Button(activity).apply {
                setText(R.string.setup_network)
                setOnClickListener { network() }
            }, text(if (hasReceiverNetworkAccess(activity)) R.string.setup_allowed else R.string.setup_access), last = false)
            details.row(Button(activity).apply {
                setText(R.string.setup_session_access)
                setOnClickListener { begin() }
            }, text(R.string.setup_access), first = false)
            details.section(R.string.setup_change)
            details.label(text(R.string.setup_change_note))
        } else hero(R.drawable.ic_scan, R.string.setup_pair, R.string.setup_scan, text(R.string.setup_command))
        attach(actions, capture.pairButton)
    }

    private fun network() {
        reset(R.string.setup_network)
        hero(R.drawable.ic_terminal, R.string.setup_connect, R.string.setup_nearby)
        action(text(R.string.setup_continue)) { activity.withNetwork { pairing() } }
    }

    private fun banner(label: Int, note: String, warning: Boolean = false) {
        val box = column().apply {
            background = shape(if (warning) 0xFFF0B6 else 0xDAF6E8, 24)
            pad(16, 12)
            label(text(label), 17, true)
            label(note)
        }
        details.addView(box, LinearLayout.LayoutParams(-1, -2).apply { topMargin = box.dp(20) })
    }

    private fun uploads() {
        reset(R.string.setup_uploads)
        uploadHeading = details.label(capture.uploadSummary, 26, true)
        attach(details, capture.statusView.apply {
            background = shape(PALE, 18)
            label(17, ink = MUTED)
            pad(16, 14)
        })
        attach(details, capture.damagedView)
        details.label(text(R.string.setup_retry_note), 16)
        attach(actions, capture.syncButton)
    }

    private fun notifications() {
        reset(R.string.setup_notify)
        when (capture.alerts) {
            PhoneAlerts.ON -> {
                hero(R.drawable.ic_setup_mail, R.string.setup_alerts_on, R.string.setup_alerts_on_note,
                    hint = text(R.string.setup_alerts_viewing))
                alertSettings(outline = true)
            }
            PhoneAlerts.STARTING -> {
                hero(R.drawable.ic_setup_mail, R.string.setup_alerts_wait, R.string.setup_alerts_wait_note)
                action(text(R.string.setup_retry), true) { capture.enableNotifications() }
            }
            PhoneAlerts.UNCONFIGURED -> {
                hero(R.drawable.ic_setup_mail, R.string.setup_alerts_laptop, R.string.setup_alerts_laptop_note,
                    hint = text(R.string.setup_alerts_laptop_help))
                action(text(R.string.setup_retry), true) { capture.enableNotifications() }
            }
            PhoneAlerts.BLOCKED -> {
                hero(R.drawable.ic_setup_mail, R.string.setup_alerts_blocked, R.string.setup_alerts_blocked_note)
                alertSettings()
            }
            PhoneAlerts.OFF -> {
                hero(R.drawable.ic_setup_mail, R.string.setup_notifications, R.string.setup_notifications_note,
                    hint = text(R.string.setup_alerts))
                attach(details, capture.notificationStatusView)
                attach(actions, capture.notificationButton)
            }
        }
        shownAlerts = capture.alerts
    }

    /** Registration, or a visit to Android's settings, can finish while this page is open. */
    fun alertsChanged() {
        refresh(authority.period != null)
        if (visible && page == R.string.setup_notify && details.isNotEmpty() && shownAlerts != capture.alerts) notifications()
    }

    private fun alertSettings(outline: Boolean = false) = action(text(R.string.setup_alerts_settings), outline) {
        openSettings(android.content.Intent(android.provider.Settings.ACTION_APP_NOTIFICATION_SETTINGS)
            .putExtra(android.provider.Settings.EXTRA_APP_PACKAGE, activity.packageName))
    }

    fun storage(message: Int? = null) {
        if (!visible) return
        reset(R.string.setup_storage)
        val current = activity.offline.offlineKey
        val title = details.label(text(R.string.setup_loading), 26, true)
        val counts = details.label("", 16)
        if (message != null) details.label(text(message))
        if (current == null || !current.isAvailable()) {
            title.setText(R.string.phone_offline_failed)
            action(text(R.string.setup_retry)) { storage() }
            return
        }
        authority.task({ valid -> offlineResult {
            val key = current.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            if (!valid()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            PhoneControlResult.Value(activity.offlineStore.listAll(key) to activity.offline.offlineBudget())
        } }, { title.setText(R.string.phone_offline_failed) }, showBusy = false) { (listing, budget), _ ->
            if (!visible || page != R.string.setup_storage || title.parent !== details ||
                current !== activity.offline.offlineKey || !current.isAvailable()) return@task
            val used = listing.copies.sumOf { it.bytes }
            title.text = activity.getString(R.string.setup_disk, used / 1048576, budget / 1048576)
            val numbers = java.text.NumberFormat.getIntegerInstance()
            counts.text = activity.getString(R.string.setup_counts, numbers.format(listing.copies.size),
                numbers.format(listing.copies.count { it.pinned }))
            val meter = android.widget.ProgressBar(activity, null, android.R.attr.progressBarStyleHorizontal).apply {
                progress = (100.0 * used / budget).toInt().coerceIn(0, 100)
                progressTintList = android.content.res.ColorStateList.valueOf(Color.BLACK or INK)
            }
            details.addView(meter, -1, -2)
            if (listing.damaged.isNotEmpty()) details.label(text(R.string.phone_offline_failed))
            details.section(R.string.setup_phone)
            details.row(Button(activity).apply {
                setText(R.string.setup_saved)
                setOnClickListener { activity.showSavedCopies() }
            }, text(R.string.setup_individual), last = false)
            details.row(Button(activity).apply {
                setText(R.string.setup_budget)
                setOnClickListener { activity.offline.changeOfflineBudget() }
            }, activity.getString(R.string.setup_limit, budget / 1048576), first = false)
            details.label(text(R.string.setup_unpinned), 16)
            details.label(text(R.string.setup_exclusions), 16)
        }
    }

    fun budgetChanged(message: Int?) {
        if (visible && page == R.string.setup_storage) storage(message)
    }

    private fun accessDetails() {
        reset(R.string.phone_enable)
        banner(R.string.setup_read_on, text(R.string.setup_read_note))
        details.section(R.string.setup_actions)
        details.label(text(R.string.setup_actions_note))
        if (authority.actPeriod != null) {
            details.addView(Button(activity).apply {
                setText(R.string.phone_lock)
                pill(true)
                setOnClickListener { authority.lockActions(); accessDetails() }
            })
        }
        details.section(R.string.setup_laptop)
        details.label(text(R.string.setup_manage))
        command(text(R.string.setup_command))
        action(text(R.string.setup_open)) { activity.returnToSessions() }
    }

    fun begin(fromHome: Boolean = false) {
        this.fromHome = fromHome
        if (authority.period?.isActive(SystemClock.elapsedRealtime()) == true) accessDetails()
        else if (status is PhoneControlStatus.Ended) start()
        else {
            resumed()
            authority.checkDisabledPairing()
        }
    }

    fun resumed() {
        if (!visible || confirm != null || camera != null || scanPermission != null) return
        // Initial status can finish while the operator is already scanning via Settings.
        if (details.isNotEmpty() && (page == R.string.setup_camera || page == R.string.setup_qr_busy)) return
        when (val current = status) {
            PhoneControlStatus.Unpaired, is PhoneControlStatus.Forgotten -> scan()
            PhoneControlStatus.Disabled -> start()
            is PhoneControlStatus.Pending -> {
                reset(R.string.setup_checking, 3)
                hero(R.drawable.ic_refresh, R.string.setup_checking, R.string.setup_unlock)
                checkApproval()
            }
            is PhoneControlStatus.Granted -> openReading()
            is PhoneControlStatus.Ended -> ended(current.reason)
        }
    }

    private fun scan() {
        reset(R.string.setup_pair, 1)
        val note = if (status is PhoneControlStatus.Forgotten) R.string.setup_pair_again else R.string.setup_scan
        hero(R.drawable.ic_scan, R.string.setup_pair, note, text(R.string.setup_command))
        attach(actions, capture.pairButton)
    }

    fun requestScan() {
        if (!visible || scanPermission != null || camera != null) return
        when {
            !hasReceiverNetworkAccess(activity) -> {
                scanPermission = NETWORK
                activity.requestPermissions(arrayOf(Manifest.permission.ACCESS_LOCAL_NETWORK), NETWORK)
            }
            activity.checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED -> {
                scanPermission = CAMERA
                activity.requestPermissions(arrayOf(Manifest.permission.CAMERA), CAMERA)
            }
            else -> startCamera()
        }
    }

    fun cancelScanPermission() {
        scanPermission = null
        permissionGranted = null
    }

    fun scanPermissionResult(request: Int, grants: IntArray): Boolean {
        if (request != scanPermission || permissionGranted != null) return false
        permissionGranted = grants.firstOrNull() == PackageManager.PERMISSION_GRANTED
        resumeScanPermission()
        return true
    }

    // Android may return the permission result before onResume.
    fun resumeScanPermission(): Boolean {
        val request = scanPermission ?: return false
        val granted = permissionGranted ?: return true
        if (!visible) return true
        cancelScanPermission()
        if (request == NETWORK) {
            if (granted && hasReceiverNetworkAccess(activity)) requestScan()
            else {
                capture.statusView.setText(R.string.local_network_denied)
                denied()
            }
        } else if (granted && activity.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            startCamera()
        } else {
            reset(R.string.setup_camera, 1)
            val retry = activity.shouldShowRequestPermissionRationale(Manifest.permission.CAMERA)
            hero(R.drawable.ic_scan, R.string.setup_camera_access,
                if (retry) R.string.setup_camera_retry else R.string.setup_camera_settings)
            if (retry) attach(actions, capture.pairButton) else appSettings()
        }
        return true
    }

    private fun stopCamera() {
        camera?.close()
        camera = null
    }

    private fun startCamera() {
        reset(R.string.setup_qr_busy, 1)
        val message = details.label("", if (compact) 16 else 18, true, true).apply {
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
            setText(R.string.setup_point)
        }
        val preview = PreviewView(activity).apply {
            // TextureView stays inside the secure Activity window.
            implementationMode = PreviewView.ImplementationMode.COMPATIBLE
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            background = shape(INK, 24)
            clipToOutline = true
        }
        val side = preview.dp((activity.resources.configuration.screenWidthDp - 40).coerceIn(180, if (shortScreen) 206 else 400))
        details.addView(preview, LinearLayout.LayoutParams(side, side).apply {
            gravity = Gravity.CENTER_HORIZONTAL
            topMargin = preview.dp(12)
        })
        action(text(R.string.setup_cancel_scan), true) { scan() }
        val attempt = LiveQrCamera()
        camera = attempt
        attempt.start(preview) { codes ->
            if (camera !== attempt || !visible) return@start
            if (codes == null) return@start pairingError(R.string.setup_camera)
            for (code in codes) {
                val offer = try {
                    PairingOffer.parse(code)
                } catch (_: ExpiredPairingOffer) {
                    return@start pairingError(R.string.setup_old_code)
                } catch (_: IllegalArgumentException) {
                    continue
                }
                pairingBusy(R.string.setup_qr_busy)
                capture.preparePairing(offer)
                return@start
            }
            if (message.text != text(R.string.setup_wrong_code)) message.setText(R.string.setup_wrong_code)
        }
    }

    fun pairingBusy(message: Int) {
        reset(message, 1)
        hero(R.drawable.ic_refresh, message, R.string.setup_unlock)
        action(text(R.string.setup_loading))
    }

    fun pairingError(message: Int) {
        if (!visible) return
        reset(message, 1)
        when (message) {
            R.string.setup_camera -> hero(R.drawable.ic_scan, message, R.string.setup_camera_busy)
            R.string.setup_old_code -> hero(R.drawable.ic_clock, message, R.string.setup_fresh)
            R.string.setup_unverified -> {
                hero(R.drawable.ic_session_warning, message, R.string.setup_verify)
                action(text(R.string.setup_back_pair)) { pairing() }
                return
            }
            R.string.receiver_too_old, R.string.app_too_old ->
                hero(R.drawable.ic_session_warning, R.string.setup_update, message)
            R.string.local_network_denied -> return blocked()
            else -> hero(R.drawable.ic_scan, message, R.string.setup_scan_again)
        }
        attach(actions, capture.pairButton)
    }

    fun confirmPairing(transition: PairingTransition, count: Int, url: String,
        accept: (PairingTransition) -> Unit, decline: () -> Unit) {
        if (!visible) {
            decline()
            return
        }
        confirm = accept
        cancel = decline
        val address = url.removePrefix("https://")
        fun amount(id: Int) = activity.resources.getQuantityString(id, count, count)
        fun finish(choice: PairingTransition) {
            if (!visible || confirm !== accept) return
            confirm = null
            cancel = null
            pairingBusy(R.string.setup_pair_busy)
            accept(choice)
        }
        when (transition) {
            PairingTransition.FIRST_PAIR -> {
                reset(R.string.setup_confirm, 1)
                hero(R.drawable.ic_terminal, R.string.setup_confirm, R.string.setup_address, address,
                    if (count == 0) text(R.string.setup_empty) else amount(R.plurals.setup_destination))
                action(if (count == 0) text(R.string.setup_pair) else amount(R.plurals.setup_upload)) { finish(transition) }
            }
            PairingTransition.ENDPOINT_UPDATE -> {
                reset(R.string.setup_pairing)
                details.label(text(R.string.setup_same), 16, true)
                details.label(text(R.string.setup_new), 28, true)
                details.label(address)
                details.section(R.string.setup_choose)
                details.row(Button(activity).apply {
                    setText(R.string.setup_address_update)
                    setOnClickListener { finish(transition) }
                }, text(R.string.keep_pairing), last = false)
                details.row(Button(activity).apply {
                    setText(R.string.renew_pairing)
                    setOnClickListener { confirmPairing(PairingTransition.CREDENTIAL_RENEWAL, count, url, accept, decline) }
                }, text(R.string.setup_forgot), first = false)
                details.label(text(R.string.setup_original), 16)
            }
            PairingTransition.CREDENTIAL_RENEWAL -> {
                reset(R.string.setup_pairing, 1)
                hero(R.drawable.ic_session_key, R.string.setup_renew, R.string.setup_renew_note, address, text(R.string.setup_reapprove))
                action(text(R.string.renew_pairing)) { finish(transition) }
            }
            PairingTransition.RECEIVER_MIGRATION -> {
                reset(R.string.setup_move)
                banner(R.string.setup_different, address, warning = true)
                details.section(R.string.setup_changes)
                details.label(amount(R.plurals.setup_destination))
                details.label(text(R.string.setup_removed))
                details.label(text(R.string.setup_original))
                details.label(text(R.string.setup_reapprove), 16)
                action(amount(R.plurals.setup_transfer)) { finish(transition) }
            }
        }
    }

    private fun start(waiting: Boolean = false) {
        reset(R.string.setup_start, 2)
        hero(R.drawable.ic_session_key,
            if (waiting) R.string.setup_wait_offer else R.string.setup_start,
            R.string.setup_start_note, text(R.string.setup_command))
        details.label(text(R.string.setup_laptop_steps), 17)
        details.label(text(R.string.setup_minutes), 16, true, true)
        action(text(if (waiting) R.string.setup_retry else R.string.setup_continue)) {
            activity.withNetwork { submit() }
        }
    }

    private fun submit() {
        if (!visible || checking || !access) return
        checking = true
        reset(R.string.setup_sending, 2)
        hero(R.drawable.ic_refresh, R.string.setup_sending, R.string.setup_unlock)
        action(text(R.string.setup_busy))
        authority.task({ maySend -> activity.client.enroll { activity.foreground && maySend() } }, { failure ->
            // The request may have arrived even when the response did not.
            authority.task({ activity.client.status() }, { unknown() }, showBusy = false) { saved, _ ->
                checking = false
                authority.updateStatus(saved)
                when {
                    saved is PhoneControlStatus.Forgotten -> scan()
                    saved is PhoneControlStatus.Pending -> checkApproval()
                    failure == PhoneControlOutcome.UNAUTHENTICATED -> start(waiting = true)
                    failure == PhoneControlOutcome.UNAVAILABLE -> offline()
                    else -> unknown()
                }
            }
        }, showBusy = false) { pending, _ ->
            checking = false
            authority.updateStatus(PhoneControlStatus.Pending(pending.copy(matchingCode = null)))
            compare(pending, justSubmitted = true)
        }
    }

    private fun compare(pending: PhoneControlPending, justSubmitted: Boolean = false) {
        val code = pending.matchingCode ?: return unknown()
        val now = SystemClock.elapsedRealtime()
        if (checkingOffer != pending.enrollmentId) {
            checkingOffer = pending.enrollmentId
            mismatch = false
            deadline = now + (pending.expiresAtMs - System.currentTimeMillis()).coerceIn(0, 120_000)
        }
        if (deadline <= now) {
            // A skewed phone clock can put even the first response at zero.
            if (justSubmitted) checkApproval() else unknown()
            return
        }
        // Preserve accessibility focus on the comparison while polling this offer.
        if (page != R.string.setup_compare || countdown == null && !mismatch) showComparison(code)
        val left = (deadline - now + 999) / 1000
        val time = String.format(java.util.Locale.ROOT, "%d:%02d", left / 60, left % 60)
        countdown?.text = activity.getString(R.string.setup_left, time)
        activity.handler.removeCallbacks(check)
        activity.handler.postDelayed(check, minOf(2000L, deadline - now))
    }

    private fun showComparison(code: String) {
        reset(R.string.setup_compare, 3)
        if (mismatch) {
            hero(R.drawable.ic_session_warning, R.string.setup_differ, R.string.setup_refuse, hint = text(R.string.setup_stop))
            action(text(R.string.setup_return), true) { mismatch = false; checkApproval() }
        } else {
            hero(0, R.string.setup_compare, R.string.setup_match)
            details.label(code.chunked(4).joinToString(" "), 52, true, true).apply {
                contentDescription = code.toList().joinToString(" ")
                isSingleLine = true
                setAutoSizeTextTypeUniformWithConfiguration(22, 52, 1, android.util.TypedValue.COMPLEX_UNIT_DIP)
                pad(0, if (compact) 5 else 15, 0, 6)
            }
            val timer = details.label("", 16, true, true)
            countdown = timer
            val waiting = if (compact) timer else details.label(text(R.string.setup_wait), 16, true, true)
            waiting.setTextColor(0xff004bd0.toInt())
            action(text(R.string.setup_differ), true) {
                mismatch = true
                showComparison(code)
            }
        }
    }

    private fun checkApproval() {
        activity.handler.removeCallbacks(check)
        if (!visible || !access || checking) return
        if (!hasReceiverNetworkAccess(activity)) return denied()
        checking = true
        authority.task({ maySend -> activity.client.checkEnrollment { activity.foreground && maySend() } }, { failure ->
            checking = false
            when (failure) {
                PhoneControlOutcome.UNAVAILABLE -> offline()
                PhoneControlOutcome.UNAUTHENTICATED -> {
                    authority.markDisabled()
                    unknown()
                    authority.checkDisabledPairing()
                }
                else -> unknown()
            }
        }, showBusy = false) { next, _ ->
            checking = false
            authority.updateStatus(if (next is PhoneControlStatus.Pending) {
                PhoneControlStatus.Pending(next.value.copy(matchingCode = null))
            } else next)
            when (next) {
                is PhoneControlStatus.Pending -> compare(next.value)
                is PhoneControlStatus.Granted -> openReading()
                is PhoneControlStatus.Ended -> ended(next.reason)
                else -> unknown()
            }
        }
    }

    private fun openReading() {
        if (!hasReceiverNetworkAccess(activity)) return denied()
        reset(R.string.setup_opening, 4)
        hero(R.drawable.ic_refresh, R.string.setup_opening, R.string.setup_unlock)
        action(text(R.string.setup_checking))
        authority.openReadIfNeeded()
    }

    fun ready() {
        if (!visible || authority.period?.isActive(SystemClock.elapsedRealtime()) != true) return
        reset(R.string.setup_ready, 4)
        hero(R.drawable.ic_session_idle, R.string.setup_ready, R.string.setup_approved)
        action(text(R.string.setup_open)) { activity.returnToSessions() }
    }

    fun denied() {
        val step = when {
            !access -> 0
            status == PhoneControlStatus.Unpaired || status is PhoneControlStatus.Forgotten -> 1
            status is PhoneControlStatus.Pending -> 3
            else -> 2
        }
        reset(R.string.setup_network, step)
        blocked()
    }

    private fun blocked() {
        hero(R.drawable.ic_unreachable, R.string.setup_blocked, R.string.setup_nearby_settings)
        appSettings()
    }

    private fun appSettings() {
        action(text(R.string.setup_app_settings)) {
            openSettings(android.content.Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                android.net.Uri.fromParts("package", activity.packageName, null)))
        }
    }

    private fun openSettings(intent: android.content.Intent) {
        try {
            activity.startActivity(intent)
        } catch (_: android.content.ActivityNotFoundException) {
            details.label(text(R.string.setup_settings_missing))
        }
    }

    private fun readingPaused(message: Int) {
        reset(R.string.phone_locked, 4)
        hero(R.drawable.ic_lock, R.string.phone_locked, message)
        action(text(R.string.phone_refresh)) { authority.initializeStatus() }
    }

    fun readFailed(outcome: PhoneControlOutcome, readKeyLocked: Boolean = false) {
        if (readKeyLocked) return readingPaused(R.string.phone_read_key_locked)
        when (outcome) {
            PhoneControlOutcome.UNAUTHENTICATED -> {
                activity.showFailure(outcome)
                readingPaused(R.string.phone_refresh_access)
            }
            PhoneControlOutcome.REVOKED -> {
                activity.showFailure(outcome)
                reset(R.string.phone_revoked, 2)
                hero(R.drawable.ic_lock, R.string.phone_revoked, R.string.setup_inspect)
                action(text(R.string.setup_review)) { authority.initializeStatus() }
            }
            PhoneControlOutcome.UNAVAILABLE -> offline()
            else -> unknown()
        }
    }

    private fun offline() {
        reset(R.string.setup_offline, if (status is PhoneControlStatus.Pending) 3 else 2)
        hero(R.drawable.ic_unreachable, R.string.setup_offline, R.string.setup_reconnect,
            hint = if (status is PhoneControlStatus.Pending) text(R.string.setup_same_request) else null)
        action(text(R.string.setup_retry)) { resumed() }
    }

    private fun unknown() {
        checking = false
        reset(R.string.setup_unknown, 3)
        hero(R.drawable.ic_lock, R.string.setup_unknown, R.string.setup_inspect, text(R.string.setup_command))
        action(text(R.string.setup_review)) { start() }
    }

    private fun ended(reason: EnrollmentEnd) {
        val message = when (reason) {
            EnrollmentEnd.EXPIRED -> R.string.setup_expired
            EnrollmentEnd.CANCELLED -> R.string.setup_cancelled
            EnrollmentEnd.REFUSED -> R.string.setup_refused
        }
        reset(message, 3)
        hero(if (reason == EnrollmentEnd.EXPIRED) R.drawable.ic_clock else R.drawable.ic_lock, message, R.string.setup_restart)
        if (reason == EnrollmentEnd.REFUSED) action(text(R.string.setup_back)) { activity.returnToSessions() }
        else action(text(R.string.setup_again)) { start() }
    }

    fun pause() {
        stopCamera()
        capture.cancelScan()
        panel.visibility = View.GONE
        activity.handler.removeCallbacks(check)
        if (page == R.string.setup_screenshots || cancel != null && !access) {
            actions.removeAllViews()
            details.removeAllViews()
            page = R.string.home_settings
            menu.isVisible = true
            details.isVisible = false
        }
        if (access) {
            countdown = null
            activity.generation.incrementAndGet()
            activity.busy = false
            checking = false
            actions.removeAllViews()
            details.removeAllViews()
        }
        cancel?.invoke()
        cancel = null
        confirm = null
    }

    fun leave() {
        cancelScanPermission()
        pause()
        access = false
        mismatch = false
        checkingOffer = null
    }

    fun back(): Boolean {
        if (page == R.string.home_settings) return false
        leave()
        if (fromHome) return false
        settings()
        return true
    }
}
